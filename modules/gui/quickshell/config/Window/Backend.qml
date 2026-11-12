pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Hyprland

import qs.Utils as Utils

// 管理各螢幕上 request 的堆疊 (requestStack)、region 的可見性與座標，以及鍵盤焦點歸屬。
// request 的任何變動都經 recompute 處理，結果以 windowChange 通知 Frontend，以 callback 通知 request 的提交者。
// 鍵盤焦點與按鍵派發見「鍵盤焦點與按鍵派發」區段，衝突與座標計算見「可見性與座標計算」區段。
Singleton {
    // ==================================================================
    // 請求狀態
    // ==================================================================

    // 目前所有的 request，索引 0 的優先權最高 (pushWindow 以 unshift 插入)。
    // 欄位:
    //   screenName : 所屬螢幕名稱
    //   name       : request 名稱，堆疊內唯一
    //   regions    : { regionName: [index, width, height, offset] }
    //   callback   : callback(visibleStr, rects)
    //   keyboard   : 是否需要鍵盤
    //   visible    : 目前可見的 region 名稱，由 calcVisibility 更新
    property var requestStack: []

    // 上一次 recompute 完成時各 request 的狀態，key 為 "screenName::name"，
    // 值為 { list, rects, callback }，list 為可見的 region 名稱。
    // request 被 popWindow 移除後仍可由此取得 callback，用於清空畫面。
    property var previousStateMap: ({})

    // ==================================================================
    // 鍵盤焦點與按鍵派發
    // ==================================================================

    // ---- 焦點狀態 ----

    // focusScreen : compositor 的焦點螢幕名稱，只有此螢幕的 Frontend window 會取得 Exclusive 鍵盤焦點
    // focusName   : focusScreen 上最後開啟、需要鍵盤且可見的 request 名稱，無則為 ""。
    //               為 "" 時不取得任何輸入。同時為邊框高亮的對象
    property string focusName: ""
    property string focusScreen: ""

    // compositor 的焦點螢幕名稱，取自 Hyprland，取不到時為 ""
    readonly property string focusedMonitorName: Hyprland.focusedMonitor ? Hyprland.focusedMonitor.name : ""
    onFocusedMonitorNameChanged: updateFocus()

    // ---- 按鍵派發 ----

    property var keyHandlers: ({})     // request 名稱 -> function(event, screenName)

    function registerKeyHandler(name, fn) {
        keyHandlers[name] = fn;
    }

    // 按鍵入口，Frontend 的 window 收到按鍵後呼叫。
    // 派發對象:focusScreen 上堆疊最上層、keyboard 為 true 且 visible 非空的 request。
    // 無派發對象或該 request 未註冊 handler 時不處理，event.accepted 恆設為 true。
    function dispatchKey(event) {
        const target = requestStack.find(r =>
            r.screenName === focusScreen && r.keyboard && r.visible.length > 0);
        const h = target ? keyHandlers[target.name] : null;
        if (h) h(event, target.screenName);
        event.accepted = true;
    }

    // ---- 查詢 ----

    function isOpen(name, screenName) {
        return requestStack.some(r => r.name === name && r.screenName === screenName);
    }

    // ---- 焦點更新 ----

    // 重新決定 focusScreen 與 focusName。
    //   focusScreen -> focusedMonitorName
    //   focusName   -> focusScreen 上堆疊最上層、keyboard 為 true 且 visible 非空的 request，無則 ""
    // 兩者皆未變時不動作。有變化且 focusName 非 "" 時呼叫 Utils.Functions.imeEnable(false)。
    function updateFocus() {
        const hasKb = r => r.keyboard && r.visible.length > 0;

        let screen = focusedMonitorName;
        if (screen === "") {
            // focusedMonitorName 為 "" 時的後備:取 requestStack 中最上層符合 hasKb 的 request 所在螢幕
            const top = requestStack.find(hasKb);
            screen = top ? top.screenName : "";
        }

        const owner = requestStack.find(r => r.screenName === screen && hasKb(r));
        const name = owner ? owner.name : "";

        if (name === focusName && screen === focusScreen) return;

        focusName = name;
        focusScreen = screen;
        if (owner) Utils.Functions.imeEnable(false);
    }

    // ==================================================================
    // 請求操作與狀態同步
    // ==================================================================

    // 螢幕上目前所有可見 region 的實際座標 (px)。
    // regions 格式:[[x, y, width, height, ownerName], ...]，ownerName 為 request 名稱。
    // 空陣列表示該螢幕沒有可見的 region。
    signal windowChange(var screenName, var regions)

    // 加入 request 並置於 requestStack 索引 0，同名 request 先移除。
    // request 欄位:screenName、name、regions、callback、keyboard (選填，預設 false)。
    function pushWindow(request) {
        requestStack = requestStack.filter(r => r.name !== request.name);

        requestStack.unshift({
                screenName: request.screenName,
                name: request.name,
                regions: request.regions,
                callback: request.callback,
                keyboard: request.keyboard ?? false,
                visible: []
        });

        recompute();
    }

    // 將 request.regions 的各項合併至同名 request 的 regions，keyboard 有提供時一併更新。
    // 找不到同名 request 時不動作。
    function updateWindow(request) {
        const target = requestStack.find(r => r.name === request.name);

        if (!target) {
            return;
        }

        if (request.keyboard !== undefined) target.keyboard = request.keyboard;
        for (const key in request.regions) {
            target.regions[key] = request.regions[key];
        }

        recompute();
    }

    function popWindow(name) {
        requestStack = requestStack.filter(r => r.name !== name);
        recompute();
    }

    // 比較 previousStateMap 與目前狀態，有變化的 request 依下列三類處理:
    //   move :visible 不變，座標或大小改變 -> 立即呼叫 callback
    //   hide :有 region 消失             -> 立即呼叫 callback，visibleStr 只含仍可見的 region
    //   show :有 region 出現             -> 延遲到 notifyRegionResize 之後再呼叫 callback
    // 執行順序:
    //   1. move 的 callback
    //   2. 有 hide 時，執行 hide 的 callback，延遲 250 ms 後進入第 3 步；無 hide 時直接進入第 3 步
    //   3. notifyRegionResize
    //   4. 延遲 250 ms 後執行 show 的 callback
    // callback 簽名為 callback(visibleStr, rects)，visibleStr 為以 "," 連接的 region 名稱，
    // rects 為 { regionName: [x, y, width, height] }，只含目前可見的 region。
    function recompute() {
        // screens 在整個流程中共用，只查詢一次
        const screens = screenMap();

        calcVisibility(screens);
        // 先於 notifyRegionResize 更新焦點，使 windowChange 送出時 focusName 已確定
        updateFocus();

        const currentStateMap = {};
        for (const r of requestStack) {
            const key = r.screenName + "::" + r.name;
            currentStateMap[key] = {
                list: r.visible,
                rects: computeRects(r, screens),
                callback: r.callback
            };
        }

        const allKeys = new Set([...Object.keys(previousStateMap), ...Object.keys(currentStateMap)]);

        const hideCalls = [];
        const showCalls = [];
        const moveCalls = [];

        allKeys.forEach(key => {
                const prev = previousStateMap[key];
                const curr = currentStateMap[key];

                const prevList = prev ? prev.list : [];
                const currList = curr ? curr.list : [];
                const currRects = curr ? curr.rects : {};

                const listSame = arraysEqual(prevList, currList);
                if (listSame && rectsEqual(prev ? prev.rects : {}, currRects)) {
                    return;
                }

                const callback = curr ? curr.callback : prev.callback;

                // visible 不變而座標或大小改變:歸為 move
                if (listSame) {
                    moveCalls.push({ callback, list: currList, rects: currRects });
                    return;
                }

                const surviving = currList.filter(c => prevList.includes(c));

                if (surviving.length < prevList.length) {
                    hideCalls.push({ callback, list: surviving, rects: currRects });
                }

                if (surviving.length < currList.length) {
                    showCalls.push({ key, callback });
                }
        });

        // show 延遲執行，期間 rects 可能被 move 更新，
        // 因此執行時改取 previousStateMap 中最新的 rects，避免以舊座標覆蓋。
        const show = () => {
            showCalls.forEach(({ key, callback }) => {
                const latest = previousStateMap[key];
                // 等待期間 request 已不在 previousStateMap 中:其 hide 已處理，不再呼叫 callback
                if (!latest) return;
                callback(latest.list.join(","), latest.rects);
            });
        };

        const resizeAndShow = () => {
            notifyRegionResize();
            Utils.Functions.setTimeout(show, 250);
        };

        moveCalls.forEach(({ callback, list, rects }) => callback(list.join(","), rects));

        if (hideCalls.length) {
            hideCalls.forEach(({ callback, list, rects }) => callback(list.join(","), rects));
            Utils.Functions.setTimeout(resizeAndShow, 250);
        } else {
            resizeAndShow();
        }

        previousStateMap = currentStateMap;
    }

    // ==================================================================
    // 可見性與座標計算
    // ==================================================================

    // screenName -> screen 物件
    function screenMap() {
        const map = {};
        Quickshell.screens.forEach(s => map[s.name] = s);
        return map;
    }

    // 計算 request 中每個可見 region 的實際座標，回傳 { regionName: [x, y, width, height] }。
    // 找不到 request 所屬螢幕時回傳 {}。
    function computeRects(r, screens = screenMap()) {
        const rects = {};
        const screen = screens[r.screenName];

        if (!screen) {
            return rects;
        }

        for (const name of r.visible) {
            const [index, width, height, offset] = r.regions[name];
            const [x, y] = regionToCoordinate(screen, index, width, height, offset);
            rects[name] = [x, y, width, height];
        }

        return rects;
    }

    // 依 requestStack 順序決定各 request 的 visible。
    // 優先權高的 (索引小的) 先決定，再從優先權較低的 request 的 visible 移除與其衝突的 region。
    // 只比較同一螢幕上的 region。
    function calcVisibility(screens = screenMap()) {
        const stack = requestStack;

        for (const r of stack) {
            r.visible = Object.keys(r.regions);
        }

        for (let i = 0; i < stack.length - 1; i++) {
            const upper = stack[i];
            if (upper.visible.length === 0) continue;

            const screen = screens[upper.screenName];
            const upperBoxes = upper.visible.map(n => regionBox(screen, upper.regions[n]));

            for (let j = i + 1; j < stack.length; j++) {
                const lower = stack[j];
                if (upper.screenName !== lower.screenName || lower.visible.length === 0) continue;

                lower.visible = lower.visible.filter(name => {
                    const box = regionBox(screen, lower.regions[name]);
                    return !upperBoxes.some(u => boxesConflict(u, box));
                });
            }
        }
    }

    // 對每個螢幕發出 windowChange，regions 為該螢幕上所有 request 的可見 region。
    // 每個 region 末端附上 request 名稱，Frontend 以此與 focusName 比對，判斷是否為焦點視窗。
    function notifyRegionResize() {
        const screens = Quickshell.screens;
        const screenMapByName = {};
        const perScreen = {};

        screens.forEach(s => {
                screenMapByName[s.name] = s;
                perScreen[s.name] = [];
        });

        for (const r of requestStack) {
            const bucket = perScreen[r.screenName];
            if (!bucket) continue;

            const rects = computeRects(r, screenMapByName);
            for (const name in rects) {
                bucket.push([...rects[name], r.name]);
            }
        }

        screens.forEach(s => windowChange(s.name, perScreen[s.name]));
    }

    // ==================================================================
    // 比較與幾何工具
    // ==================================================================

    function arraysEqual(a, b) {
        return a.length === b.length && a.every((v, i) => v === b[i]);
    }

    // rects 格式:{ regionName: [x, y, width, height] }
    function rectsEqual(a, b) {
        const keys = Object.keys(a);
        if (keys.length !== Object.keys(b).length) return false;

        for (const k of keys) {
            const p = a[k];
            const q = b[k];
            if (!q || p[0] !== q[0] || p[1] !== q[1] || p[2] !== q[2] || p[3] !== q[3]) {
                return false;
            }
        }
        return true;
    }

    // region -> { index, x, y, w, h }，screen 不存在時 x、y 為 NaN
    function regionBox(screen, region) {
        const [index, w, h, offset] = region;
        if (!screen) return { index, x: NaN, y: NaN, w, h };
        const [x, y] = regionToCoordinate(screen, index, w, h, offset);
        return { index, x, y, w, h };
    }

    // 衝突判斷:
    //   index 相同 -> 衝突
    //   x 為 NaN   -> 不衝突 (找不到螢幕，無法計算座標)
    //   其餘       -> 矩形相交即衝突，邊界相接視為相交
    function boxesConflict(a, b) {
        if (a.index === b.index) {
            return true;
        }

        if (isNaN(a.x) || isNaN(b.x)) {
            return false;
        }

        return !(
            a.x + a.w < b.x ||
            a.x > b.x + b.w ||
            a.y + a.h < b.y ||
            a.y > b.y + b.h
        );
    }

    function isRegionConflict(screen, r0, r1) {
        return boxesConflict(regionBox(screen, r0), regionBox(screen, r1));
    }

    // 依 index 算出 region 左上角的座標 [x, y] (px)，與螢幕邊緣保留 20 px。
    // index 對應的位置:
    //   0 左上   1 上中   2 右上   3 右中
    //   4 右下   5 下中   6 左下   7 左中
    // offset 只作用於 1、3、5、7，沿邊緣順時針為正 (1 向右、3 向下、5 向左、7 向上)。
    // index 不在 0-7 時回傳 undefined。
    function regionToCoordinate(screen, index, width, height, offset) {
        const W = screen.width;
        const H = screen.height;
        const CX = W / 2;
        const CY = H / 2;
        const padding = 20;

        switch (index) {
            case 0: return [0 + padding, 0 + padding];
            case 1: return [CX - width / 2 + offset, 0 + padding];
            case 2: return [W - width - padding, 0 + padding];
            case 3: return [W - width - padding, CY - height / 2 + offset];
            case 4: return [W - width - padding, H - height - padding];
            case 5: return [CX - width / 2 - offset, H - height - padding];
            case 6: return [0 + padding, H - height - padding];
            case 7: return [0 + padding, CY - height / 2 - offset];
        }
    }
}
