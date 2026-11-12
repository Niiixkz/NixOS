pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io

import qs.Utils as Utils

// 桌布輪替與時鐘位置的核心資料：圖層狀態（phase、slots、topSlot）、themeJson、各方向的時鐘位置（clock*）。
// Frontend.qml 讀取這些屬性並回報載入結果，Utils.Colors 於淡入開始時依 themeJson 更新。
// 流程見「流程」區段，時鐘位置的抽點演算法見「時鐘位置」區段。
Singleton {
    id: root

    // ==================================================================
    // 設定
    // ==================================================================

    // 每個桌布目錄 wallpaperRoot/<三位數編號>/ 含：
    //   H.avif / V.avif   : 橫向 / 直向桌布
    //   _H.json / _V.json : 時鐘可放置區域，{ polys: [{ points: [[x, y], ...] (px), ratio, tone }] }，tone 為 "light" 或 "dark"
    //   theme.json        : 色碼，鍵為 "0" 至 "15"
    readonly property string wallpaperRoot: Quickshell.env("HOME") + "/Wallpaper"
    readonly property int changeInterval: 5 * 60 * 1000   // 換桌布間隔 (ms)
    readonly property int fadeDuration: 500               // 淡入時間 (ms)，Frontend 的淡入動畫與 fadeTimer 共用
    readonly property int clockDelay: 500                 // 淡入完成後到更新時鐘位置的延遲 (ms)

    // ==================================================================
    // 狀態
    // ==================================================================

    // 兩個圖層（slot 0 / 1）輪流擔任上層與下層。
    // phase 的值與對應狀態：
    //   idle    -> 下層為目前桌布，上層為 ""，不顯示
    //   loading -> 新桌布載入到上層，opacity 0
    //   fading  -> 上層 opacity 0 -> 1
    // 淡入結束後兩層對調：原上層成為下層而不需重新載入，原下層清空成為新的上層。
    property string phase: "idle"
    readonly property bool overlayVisible: phase === "fading"

    property var slots: ["", ""]           // 各圖層載入的桌布編號，"" 表示空
    property int topSlot: 0                // 擔任上層的圖層索引（0 或 1）
    property string currentWallpaper: ""   // 下層顯示中的桌布編號，"" 表示尚未顯示任何桌布
    property string pendingIndex: ""       // 已挑選但尚未成為 currentWallpaper 的桌布編號，"" 表示尚未挑選
    readonly property string pendingDir: wallpaperRoot + "/" + pendingIndex

    property int wallpaperTotal: 0         // 名稱符合 [0-9][0-9][0-9] 的桌布目錄數量
    property var themeJson: ({})           // pendingIndex 的 theme.json，於 startFade 套用到 Utils.Colors

    // ---- 時鐘（Frontend 使用），以方向 "H" / "V" 為鍵 ----
    property var clockFail: ({ "H": true, "V": true })           // true 表示該方向無可放置的位置，時鐘隱藏；初始為 true
    property var clockLeftMargin: ({ "H": 0, "V": 0 })           // 時鐘中心的 x (px)
    property var clockTopMargin: ({ "H": 0, "V": 0 })            // 時鐘中心的 y (px)
    property var clockTone: ({ "H": "dark", "V": "dark" })       // 時鐘所在區域的 tone，"light" 或 "dark"

    // ---- 區域與回報狀態 ----
    // prepareRegions 的結果，對應 pendingIndex。結構：{ regions: [{ ratio, tone, tris, area }], totalRatio }
    property var _hRegions: ({ regions: [], totalRatio: 0 })
    property var _vRegions: ({ regions: [], totalRatio: 0 })

    property var _ready: ({})              // 上層已載入完成的螢幕名稱 -> true

    readonly property var _fallback: ({ fail: true, x: 0, y: 0, tone: "dark" })   // pickPoint 無可用區域時的回傳值

    Component.onCompleted: listProcess.running = true

    // 回傳 index 對應的桌布路徑，orientation 為 "H" 或 "V"。index 為 "" 時回傳 ""。
    function wallpaperUrl(index, orientation) {
        return index === "" ? "" : `${wallpaperRoot}/${index}/${orientation}.avif`;
    }

    // ==================================================================
    // 流程
    // ==================================================================

    // 流程：1. 計算桌布數量（僅啟動時）-> 2. 挑選桌布並讀取資料 -> 3. 檢查是否可換桌布
    //       -> 4. 載入到上層 -> 5. 淡入 -> 6. 對調圖層 -> 更新時鐘位置 -> 回到 2。

    // 1. 僅計入 wallpaperRoot 下名稱符合 [0-9][0-9][0-9] 的直接子目錄，完成後呼叫 fetchWallpaperData
    Process {
        id: listProcess
        command: [
            "find", root.wallpaperRoot,
            "-mindepth", "1", "-maxdepth", "1",
            "-type", "d", "-name", "[0-9][0-9][0-9]"
        ]
        stdout: StdioCollector {
            onStreamFinished: {
                root.wallpaperTotal = text.split("\n").filter(l => l.length > 0).length;
                root.fetchWallpaperData();
            }
        }
    }

    // 2. 隨機挑選桌布編號存入 pendingIndex，再由 dataProcess 讀取其 json。
    //    wallpaperTotal 大於 1 時排除 currentWallpaper。wallpaperTotal 為 0 時不動作（無桌布可挑）。
    function fetchWallpaperData() {
        if (wallpaperTotal <= 0)
            return;

        let index;
        do {
            index = Math.floor(Math.random() * wallpaperTotal).toString().padStart(3, "0");
        } while (wallpaperTotal > 1 && index === currentWallpaper);

        pendingIndex = index;
        dataProcess.running = true;
    }

    // 以 jq 合併 _H.json、_V.json、theme.json，輸出 { h, v, theme }。
    // 輸出無法解析為 JSON 時重新挑選桌布。
    Process {
        id: dataProcess
        command: [
            "jq", "-n",
            "--slurpfile", "h", `${root.pendingDir}/_H.json`,
            "--slurpfile", "v", `${root.pendingDir}/_V.json`,
            "--slurpfile", "t", `${root.pendingDir}/theme.json`,
            "{h:$h[0],v:$v[0],theme:$t[0]}"
        ]
        stdout: StdioCollector {
            onStreamFinished: {
                let obj;
                try {
                    obj = JSON.parse(text);
                } catch (e) {
                    console.warn("Wallpaper: failed to read data of", root.pendingIndex);
                    root.fetchWallpaperData();
                    return;
                }

                root.themeJson = obj.theme;
                root._hRegions = root.prepareRegions(obj.h);
                root._vRegions = root.prepareRegions(obj.v);

                // currentWallpaper 為 ""（首次）：立即進入 checkProcess。否則等待 wallpaperTimer 到期
                if (root.currentWallpaper === "")
                    checkProcess.running = true;
                else
                    wallpaperTimer.restart();
            }
        }
    }

    // 於資料讀取完成與 checkProcess 擋下換桌布時重新計時，到期後進入 checkProcess
    Timer {
        id: wallpaperTimer
        interval: root.changeInterval
        onTriggered: checkProcess.running = true
    }

    // 3. 不應被打斷的程式 (osu!) 執行中時，結束碼為非 0。
    //    pgrep 使用 '[o]su!' 的寫法，避免比對到 bash -c 自身的命令列。
    Process {
        id: checkProcess
        command: ["bash", "-c", "! pgrep -f '[o]su!' >/dev/null"]
        onExited: function (exitCode, exitStatus) {
            // 以下情況不換桌布並重新計時：exitCode 非 0（osu! 執行中）、
            // pendingIndex 與 currentWallpaper 相同（僅有一張桌布時）
            if (exitCode !== 0 || root.pendingIndex === root.currentWallpaper) {
                wallpaperTimer.restart();
                return;
            }
            root.startLoading();
        }
    }

    // 將 slots[i] 設為 index。以複本整體賦值，就地修改陣列不會觸發 slots 的 binding 更新
    function _setSlot(i, index) {
        const s = slots.slice();
        s[i] = index;
        slots = s;
    }

    // 4. 將 pendingIndex 放入上層 slot，上層 opacity 維持 0。_ready 清空，等待各螢幕回報
    function startLoading() {
        _ready = ({});
        phase = "loading";
        _setSlot(topSlot, pendingIndex);
    }

    function _allReady() {
        return Quickshell.screens.every(s => _ready[s.name] === true);
    }

    // 上層載入完成，每個螢幕各呼叫一次，所有螢幕完成後呼叫 startFade。
    // phase 不是 "loading" 時不動作。
    function overlayReady(name) {
        if (phase !== "loading")
            return;

        _ready[name] = true;
        if (_allReady())
            startFade();
    }

    // 上層載入失敗：phase 回到 "idle"，清空上層 slot 並重新挑選桌布。
    // phase 不是 "loading" 時不動作。
    function overlayFailed() {
        if (phase !== "loading")
            return;

        console.warn("Wallpaper: failed to load", pendingIndex);
        phase = "idle";
        _setSlot(topSlot, "");
        fetchWallpaperData();
    }

    // 5. 上層 opacity 0 -> 1，同時以 themeJson 更新 Utils.Colors。fadeTimer 於 fadeDuration 後呼叫 finishFade
    function startFade() {
        _ready = ({});
        phase = "fading";
        Utils.Colors.updateInternalColor(themeJson);
        fadeTimer.restart();
    }

    Timer {
        id: fadeTimer
        interval: root.fadeDuration
        onTriggered: root.finishFade()
    }

    // 6. 淡入完成後的對調：
    //   1. currentWallpaper 取上層的桌布編號
    //   2. 清空原下層的 slot
    //   3. topSlot 指向原下層，原上層成為下層而不需重新載入
    //   4. phase 回到 "idle"，啟動 clockTimer
    function finishFade() {
        const oldBase = 1 - topSlot;

        currentWallpaper = slots[topSlot];
        _setSlot(oldBase, "");
        topSlot = oldBase;
        phase = "idle";

        clockTimer.restart();
    }

    // finishFade 後延遲 clockDelay，更新時鐘位置並開始挑選下一張桌布
    Timer {
        id: clockTimer
        interval: root.clockDelay
        onTriggered: {
            root.updateClockPosition();
            root.fetchWallpaperData();
        }
    }

    // ==================================================================
    // 時鐘位置
    // ==================================================================

    // 從 _hRegions / _vRegions 各抽一個點並更新 clock* 屬性（整個物件重新賦值以觸發 binding）
    function updateClockPosition() {
        const H = pickPoint(_hRegions);
        const V = pickPoint(_vRegions);

        clockFail       = { H: H.fail, V: V.fail };
        clockLeftMargin = { H: H.x,    V: V.x    };
        clockTopMargin  = { H: H.y,    V: V.y    };
        clockTone       = { H: H.tone, V: V.tone };
    }

    // 將 json.polys 的每個多邊形剖成三角形並計算面積，
    // 回傳 { regions: [{ ratio, tone, tris, area }], totalRatio }，area 為該多邊形的三角形面積總和。
    // poly.ratio 缺省為 1。triangulate 回傳空陣列的多邊形略過。
    function prepareRegions(json) {
        const regions = [];
        let totalRatio = 0;

        for (const poly of (json?.polys ?? [])) {
            const tris = triangulate(poly.points);
            if (!tris.length)
                continue;

            let area = 0;
            for (const t of tris) {
                t.area = Math.abs((t.bx - t.ax) * (t.cy - t.ay)
                                - (t.cx - t.ax) * (t.by - t.ay)) / 2;
                area += t.area;
            }

            const ratio = Number(poly.ratio ?? 1);
            regions.push({ ratio: ratio, tone: poly.tone, tris: tris, area: area });
            totalRatio += ratio;
        }

        return { regions: regions, totalRatio: totalRatio };
    }

    // 抽出一個點，回傳 { fail, x, y, tone }，x、y 取整 (px)。regions 為空時回傳 _fallback。
    //   1. 以 ratio 為權重抽出多邊形
    //   2. 以面積為權重抽出該多邊形內的三角形
    //   3. 以 sqrt 變換在三角形內均勻取點
    // 步驟 1、2 的迴圈未選中時（累減的浮點誤差）取最後一項。
    function pickPoint(prepared) {
        const regions = prepared.regions;
        if (!regions.length)
            return _fallback;

        let r = Math.random() * prepared.totalRatio;
        let region = regions[regions.length - 1];
        for (const g of regions) {
            r -= g.ratio;
            if (r <= 0) { region = g; break; }
        }

        let t = Math.random() * region.area;
        let tri = region.tris[region.tris.length - 1];
        for (const tr of region.tris) {
            t -= tr.area;
            if (t <= 0) { tri = tr; break; }
        }

        const r1 = Math.sqrt(Math.random());
        const r2 = Math.random();
        const u = 1 - r1;
        const v = r1 * (1 - r2);
        const w = r1 * r2;

        return {
            fail: false,
            x: Math.floor(u * tri.ax + v * tri.bx + w * tri.cx),
            y: Math.floor(u * tri.ay + v * tri.by + w * tri.cy),
            tone: region.tone
        };
    }

    // Ear clipping 三角剖分，支援凹多邊形。points 為 [[x, y], ...]。
    // 回傳 { ax, ay, bx, by, cx, cy, area } 的陣列，area 初始為 0，由 prepareRegions 計算。
    // 少於 3 個點時回傳 []。找不到 ear 時中止，回傳已剖出的三角形。
    function triangulate(points) {
        if (!points || points.length < 3)
            return [];

        let pts = points;

        // 轉為逆時針：isEar 以 cross > 0 判定凸頂點，以此頂點順序為前提
        let signedArea = 0;
        for (let i = 0; i < pts.length; i++) {
            const j = (i + 1) % pts.length;
            signedArea += pts[i][0] * pts[j][1] - pts[j][0] * pts[i][1];
        }
        if (signedArea < 0)
            pts = pts.slice().reverse();

        const cross = (a, b, c) =>
            (pts[b][0] - pts[a][0]) * (pts[c][1] - pts[a][1])
          - (pts[c][0] - pts[a][0]) * (pts[b][1] - pts[a][1]);

        const inside = (a, b, c, p) => {
            const [ax, ay] = pts[a], [bx, by] = pts[b], [cx, cy] = pts[c], [px, py] = pts[p];
            const d1 = (px - bx) * (ay - by) - (ax - bx) * (py - by);
            const d2 = (px - cx) * (by - cy) - (bx - cx) * (py - cy);
            const d3 = (px - ax) * (cy - ay) - (cx - ax) * (py - ay);
            const hasNeg = d1 < 0 || d2 < 0 || d3 < 0;
            const hasPos = d1 > 0 || d2 > 0 || d3 > 0;
            return !(hasNeg && hasPos);
        };

        const makeTri = (a, b, c) => ({
            ax: pts[a][0], ay: pts[a][1],
            bx: pts[b][0], by: pts[b][1],
            cx: pts[c][0], cy: pts[c][1],
            area: 0
        });

        const indices = Array.from({ length: pts.length }, (_, i) => i);
        const triangles = [];

        // 頂點 i 為 ear 的條件：凸頂點 (cross > 0)，且其餘頂點皆不在三角形內（含邊界）
        const isEar = (i) => {
            const n = indices.length;
            const a = indices[(i - 1 + n) % n];
            const b = indices[i];
            const c = indices[(i + 1) % n];
            if (cross(a, b, c) <= 0)
                return false;
            for (let j = 0; j < n; j++) {
                const p = indices[j];
                if (p === a || p === b || p === c)
                    continue;
                if (inside(a, b, c, p))
                    return false;
            }
            return true;
        };

        while (indices.length > 3) {
            let clipped = false;
            for (let i = 0; i < indices.length; i++) {
                if (!isEar(i))
                    continue;
                const n = indices.length;
                triangles.push(makeTri(indices[(i - 1 + n) % n], indices[i], indices[(i + 1) % n]));
                indices.splice(i, 1);
                clipped = true;
                break;
            }
            if (!clipped)
                break;
        }

        if (indices.length === 3)
            triangles.push(makeTri(indices[0], indices[1], indices[2]));

        return triangles;
    }
}
