import QtQuick
import QtQml.Models
import Quickshell
import Quickshell.Wayland
import Quickshell.Hyprland
import Quickshell.Widgets
import Quickshell.Io

import qs.Window as Window
import qs.Utils as Utils

// 程式啟動器面板。
// 輸入字元以模糊比對 programs,最佳匹配以拉霸滾輪動畫顯示。Enter 啟動最佳匹配並關閉面板。
// IPC 介面見檔案末端的 IpcHandler。
Scope {
    id: root

    // 使用者輸入的搜尋字串
    property string filterText: ""

    // ==================================================================
    // 程式清單與模糊比對
    // ==================================================================

    // 可啟動的程式名稱,啟動指令見 commandFor
    readonly property var programs: ["firefox", "osu!", "obs"]

    // 子序列模糊比對:pattern 的字元須依序出現在 text 中,不分大小寫。pattern 為空時視為比對成功。
    // 回傳 { matched, firstIndex, matchedIndices }
    //   firstIndex     : pattern 第一個字元在 text 中的位置,用於排序,未比對到時為 -1
    //   matchedIndices : pattern 各字元比對到的 text 索引,用於上色
    // 例:pattern = "ff"、text = "firefox" -> matched = true、firstIndex = 0、matchedIndices = [0, 4]
    function fuzzyMatchInfo(pattern, text) {
        if (pattern.length === 0) return { matched: true, firstIndex: 0, matchedIndices: [] }
        var p = pattern.toLowerCase()
        var t = text.toLowerCase()
        var pi = 0
        var firstIndex = -1
        var matchedIndices = []
        for (var ti = 0; ti < t.length && pi < p.length; ti++) {
            if (t[ti] === p[pi]) {
                if (pi === 0) firstIndex = ti
                matchedIndices.push(ti)
                pi++
            }
        }
        return { matched: pi === p.length, firstIndex: firstIndex, matchedIndices: matchedIndices }
    }

    // 字元分類權重,數值小者排前:數字 0 < 大寫字母 1 < 小寫字母 2 < 符號 3
    function charRank(ch) {
        if (ch >= "0" && ch <= "9") return 0
        if (ch >= "A" && ch <= "Z") return 1
        if (ch >= "a" && ch <= "z") return 2
        return 3
    }

    // 逐字比較兩字串:先比 charRank,同分再比字元碼,較短者在前。回傳負數 / 0 / 正數
    function compareByCharOrder(a, b) {
        var len = Math.max(a.length, b.length)
        for (var i = 0; i < len; i++) {
            if (i >= a.length) return -1
            if (i >= b.length) return 1
            var ra = charRank(a[i])
            var rb = charRank(b[i])
            if (ra !== rb) return ra - rb
            if (a[i] !== b[i]) return a[i] < b[i] ? -1 : 1
        }
        return 0
    }

    // 符合 filterText 的程式 (含比對資訊),filterText 為空時為空陣列。
    // 排序:firstIndex 小者在前,相同時依 compareByCharOrder。
    // 例:輸入 "o" 時 obs、osu! 的 firstIndex 為 0,firefox 為 5;
    // obs 與 osu! 相同,比較第二個字元 'b' 與 's',obs 在前。
    readonly property var matches: {
        if (filterText.length === 0) return []

        var candidates = []
        for (var i = 0; i < programs.length; i++) {
            var info = fuzzyMatchInfo(filterText, programs[i])
            if (info.matched) {
                candidates.push({
                    name: programs[i],
                    firstIndex: info.firstIndex,
                    matchedIndices: info.matchedIndices
                })
            }
        }

        candidates.sort(function(a, b) {
            if (a.firstIndex !== b.firstIndex) return a.firstIndex - b.firstIndex
            return compareByCharOrder(a.name, b.name)
        })

        return candidates
    }

    // 目前只顯示最佳匹配 (matches 的第一筆)
    readonly property string bestMatch: matches.length > 0 ? matches[0].name : ""
    readonly property bool isMatch: matches.length > 0

    // 要顯示的字串:有匹配時為最佳匹配的程式名稱,否則為 filterText。
    // 直接讀 matches,不使用 isMatch / bestMatch 組合:兩者為獨立 binding,
    // 更新時可能出現 isMatch 為舊值、bestMatch 已為空字串的瞬間,
    // 使 displayText 短暫為 "" -> columnCount 降為 1 -> syncColumns 移除欄位,之後重建並重新滾動。
    readonly property string displayText: matches.length > 0 ? matches[0].name : filterText

    // 最佳匹配中被輸入字元比對到的索引 (例:"ff" 對 "firefox" -> [0, 4])。
    // 僅這些位置以 color15 顯示,其餘字元 (含上下裝飾列) 為 color1。
    readonly property var matchedIndices: matches.length > 0 ? matches[0].matchedIndices : []

    // 欄數,至少 1 (輸入為空時為空白佔位欄)
    readonly property int columnCount: Math.max(1, displayText.length)

    // ==================================================================
    // 版面
    // ==================================================================

    // 尺寸由 root 計算,panel 僅套用 Backend 算出的結果。

    // ---- 版面參數 ----
    readonly property int rowHeight: 30     // 每列高 (px)
    readonly property int charWidth: 20     // 每欄寬 (px)
    readonly property int margin: 20        // Row 四周的留白 (px)
    property font slotFont: Qt.font({ family: "monospace", pixelSize: 20 })

    // panel 所需尺寸 = Row 大小 + margin * 2,Row 以 centerIn 置於 panel 中央。高度固定為三列。
    readonly property int wantedWidth: columnCount * charWidth + margin * 2
    readonly property int wantedHeight: 3 * rowHeight + margin * 2

    // 回傳 Backend 的 region 需求。以函式提供,確保每次呼叫都取得最新的 wanted 值
    function panelRegions() {
        return { panel: [5, wantedWidth, wantedHeight, 0] }
    }

    // 需求寬度變動 (欄數改變) 時通知 Backend 重算
    onWantedWidthChanged: Window.Backend.updateWindow({
        name: "launcher",
        regions: panelRegions()
    })

    // 欄位 model。以 ListModel 逐格 append / remove,不使用整數 model:
    // Repeater 的整數 model 變動時會銷毀並重建全部 delegate,已輸入的欄位會重新滾動。
    // ListModel 增減項目時,既有 delegate 保持不變 (含上下鄰近的隨機字元)。
    ListModel { id: columnModel }

    // 各欄已落定的上 / 中 / 下三格,保存於 root 而非 delegate。
    // delegate 被重建時 (視窗重新顯示、model 重設等) 由此還原畫面,字元未變則不重新滾動。
    property var columnState: []

    // 使 columnModel 與 columnState 的長度符合 columnCount
    function syncColumns() {
        while (columnModel.count < columnCount) columnModel.append({ slot: columnModel.count })
        while (columnModel.count > columnCount) columnModel.remove(columnModel.count - 1)
        if (columnState.length > columnCount) columnState.length = columnCount
    }
    onColumnCountChanged: syncColumns()
    Component.onCompleted: {
        syncColumns()
        Window.Backend.registerKeyHandler("launcher", root.handleKey)
    }

    // ==================================================================
    // 執行程式
    // ==================================================================

    // 回傳啟動程式的指令。預設為與程式同名的指令,例外如下:
    //   osu! -> nvidia-offload osu!
    function commandFor(name) {
        switch (name) {
            case "osu!": return "nvidia-offload osu!"
            default: return name
        }
    }

    // 以 sh 在背景啟動並 disown,使程式不受 launcher 生命週期影響
    function launchProgram(name) {
        if (!name) return
        launchProcess.command = ["sh", "-c", commandFor(name) + " & disown"]
        launchProcess.running = true
    }

    Process {
        id: launchProcess
        running: false
    }

    // ==================================================================
    // 鍵盤分派
    // ==================================================================

    function handleKey(event) {
        handleSearchKey(event)
        event.accepted = true
    }

    function handleSearchKey(event) {
        switch (event.key) {
            case Qt.Key_Return:
            case Qt.Key_Enter:
            // Enter:有最佳匹配時啟動該程式,並關閉面板
            if (root.isMatch) {
                root.launchProgram(root.bestMatch)
            }
            Window.Backend.popWindow("launcher")
            break

            // Space:忽略
            case Qt.Key_Space:
            break

            case Qt.Key_Backspace:
            root.filterText = root.filterText.slice(0, -1)
            break

            default:
            // 可見字元 (> 0x20) 附加至 filterText
            if (event.text && event.text.length > 0 && event.text.charCodeAt(0) > 0x20) {
                root.filterText += event.text
            }
            break
        }
    }

    Window.Content {
        id: panelVariants          // IpcHandler 以此 id 取得 instances

        widgetName: "launcher"

        content: Item {
            Rectangle {
                id: panel
                objectName: "panel"   // Window.Content 依 objectName 尋找此元件,並設定 x / y / width / height / opacity
                radius: 20
                color: "transparent"
                visible: true

                // 一排滾輪:每欄貫穿上 / 中 / 下三列,目標字元從上方或下方滾入,落定於中間列。
                // 四周留白 root.margin:panel 尺寸為 root.wantedWidth / wantedHeight (Row 大小 + margin * 2),Row 以 centerIn 置中。
                Row {
                    id: reelRow
                    anchors.centerIn: parent
                    spacing: 0

                    Repeater {
                        model: columnModel

                        // ---- 單欄滾輪 ----
                        // 三列為同一條帶子上相鄰的三格,目標字元滾入時先經過上 / 下格,再捲到中間列落定。
                        delegate: Item {
                            id: cell
                            required property int index

                            // 此欄應落定的字元,超出 displayText 長度時為空白
                            readonly property string ch: (index >= 0 && index < root.displayText.length)
                                ? root.displayText[index]
                                : " "
                            // 此位置是否為輸入字元實際比對到的位置。僅比對到的目標格使用 highlightColor,
                            // 其餘格 (含上下鄰近格、其他欄) 使用 baseColor。
                            readonly property bool isMatched: root.matchedIndices.indexOf(index) !== -1

                            readonly property color baseColor: Utils.Colors.color1
                            readonly property color highlightColor: Utils.Colors.color15
                            readonly property int rowHeight: root.rowHeight
                            readonly property int charWidth: root.charWidth
                            readonly property font targetFont: root.slotFont

                            readonly property var charset: "abcdefghijklmnopqrstuvwxyz0123456789!@#$%".split("")

                            // 目前顯示的整條帶子,每格為 { ch, isTarget }。
                            // isTarget 標記該格是否為落定後的目標字元格;僅 isTarget 且 isMatched 時使用 highlightColor,
                            // 其餘 (含上下鄰近格、滾動過場的隨機字元) 使用 baseColor。
                            // 空白狀態:上 / 下為隨機字元,中間為空白。新增的欄位從此畫面開始滾動。
                            readonly property var _blank: [
                                { ch: _randomChar(), isTarget: false },
                                { ch: " ", isTarget: false },
                                { ch: _randomChar(), isTarget: false }
                            ]
                            // 上一次落定的三格 (上 / 中 / 下)。下次滾動以此為起點,舊字元會被捲走而非瞬間消失。
                            property var _settled: _blank
                            property var _sequence: _blank

                            width: charWidth
                            height: rowHeight * 3 // 固定顯示三格 (上 / 中 / 下)
                            clip: true

                            Column {
                                id: reel
                                width: cell.width

                                Repeater {
                                    model: cell._sequence
                                    delegate: Text {
                                        required property var modelData
                                        text: modelData.ch
                                        font: cell.targetFont
                                        width: cell.width
                                        height: cell.rowHeight
                                        horizontalAlignment: Text.AlignHCenter
                                        verticalAlignment: Text.AlignVCenter
                                        color: (modelData.isTarget && cell.isMatched) ? cell.highlightColor : cell.baseColor
                                    }
                                }
                            }

                            NumberAnimation {
                                id: anim
                                target: reel
                                property: "y"
                                easing.type: Easing.OutCubic
                            }

                            function _randomChar() {
                                return charset[Math.floor(Math.random() * charset.length)]
                            }

                            // 滾動到 cell.ch。direction:
                            //   "bottom" -> 新字從下方滾入,帶子向上移動
                            //   "top"    -> 新字從上方滾入,帶子向下移動
                            // 帶子結構:[舊畫面][隨機過場格 x padding][新三格],"top" 時順序相反。起點為目前畫面上的舊字元,終點為新字元。
                            function roll(direction) {
                                // 過場格數,各欄獨立隨機
                                var padding = 2 + Math.floor(Math.random() * 10) // 2 ~ 11 格

                                // 起點取目前畫面上實際可見的內容。動畫進行中時 reel.y 為中途位置,
                                // 若直接以落定的字為起點,畫面會瞬間跳到該字 (連續輸入 / 刪除時可見)。
                                // 以 reel.y 算出畫面最上方為帶子第 k 格、小數偏移 frac,取第 k..k+3 共 4 格 (多 1 格涵蓋偏移),並保留偏移使動畫接續。
                                var oldSeq = cell._sequence
                                var pos = Math.max(0, -reel.y / rowHeight)
                                var k = Math.min(oldSeq.length - 1, Math.floor(pos + 0.0001))
                                var frac = Math.max(0, pos - k)
                                var from = []
                                for (var j = 0; j < 4; j++) {
                                    var src = oldSeq[k + j]
                                    from.push({ ch: src ? src.ch : _randomChar(), isTarget: false })
                                }

                                var settled = [
                                    { ch: _randomChar(), isTarget: false },
                                    { ch: cell.ch, isTarget: true },
                                    { ch: _randomChar(), isTarget: false }
                                ]

                                var padCells = []
                                for (var i = 0; i < padding; i++) padCells.push({ ch: _randomChar(), isTarget: false })

                                var startY, endY
                                if (direction === "bottom") {
                                    // [舊 4 格][過場][新 3 格]:向上捲,終點使新 3 格位於視窗內
                                    cell._sequence = from.concat(padCells, settled)
                                    startY = -frac * rowHeight
                                    endY = -(4 + padding) * rowHeight
                                } else {
                                    // [新 3 格][過場][舊 4 格]:向下捲,起點使舊畫面 (含偏移) 位於視窗內
                                    cell._sequence = settled.concat(padCells, from)
                                    startY = -((3 + padding) + frac) * rowHeight
                                    endY = 0
                                }
                                cell._settled = settled
                                root.columnState[cell.index] = settled

                                anim.stop()
                                reel.y = startY
                                anim.from = startY
                                anim.to = endY
                                // 時長隨 padding 增加 (使各欄速度接近),另加 0-100 ms 隨機量
                                anim.duration = 300 + padding * 30 + Math.random() * 100
                                anim.restart()
                            }

                            // 僅當目標字與上一次落定的字不同時才滾動。
                            // 以 Qt.callLater 延後到本輪事件處理完再比對,避免 displayText 連鎖更新時的暫時值
                            // (例如短暫變成別的字再變回來) 使未變動的欄位誤滾。
                            function _sync() {
                                if (cell.index < 0) return // 此欄正在被移除
                                if (cell.ch === cell._settled[1].ch) return
                                roll(Math.random() < 0.5 ? "top" : "bottom")
                            }

                            // 新增的欄位從空白滾到目標字;之後僅在此欄的字改變時再滾。
                            // 例:obs -> osu!:o 不動,b -> s、s -> u 滾動,新增的 "!" 也滾動。
                            Component.onCompleted: {
                                var st = root.columnState[cell.index]
                                if (st) {
                                    // 此欄已有落定紀錄:直接還原畫面,不重新滾動
                                    cell._settled = st
                                    cell._sequence = st
                                    reel.y = 0
                                } else {
                                    // 首次出現的欄位:記錄初始畫面 (空白欄為 隨機字元 / 空白 / 隨機字元)
                                    root.columnState[cell.index] = cell._settled
                                }
                                Qt.callLater(cell._sync)
                            }
                            onChChanged: Qt.callLater(cell._sync)
                        }
                    }
                }

                Behavior on opacity {
                    NumberAnimation {
                        duration: 250
                        easing.type: Easing.OutQuint
                    }
                }
            }
        }
    }
    
    // 介面:toggle 開關面板
    IpcHandler {
        target: `launcher`

        function toggle() {
            const monitor = Hyprland.focusedMonitor
            if (!monitor)
                return

            // 取得 focusedMonitor 對應的 PanelWindow
            const targetPanel = panelVariants.instances.find(
                p => p.screenName === monitor.name
            )

            if (!targetPanel) {
                console.warn("找不到對應螢幕的 panel:", monitor.name)
                return
            }

            if(Window.Backend.isOpen("launcher", targetPanel.screenName)) {
                Window.Backend.popWindow("launcher")
                return
            }

            // 清空輸入,columnCount 回到 1,wantedWidth / wantedHeight 為初始大小。
            // 之後輸入文字時僅寬度改變,由 root.onWantedWidthChanged 通知 Backend。
            root.filterText = ""

            Window.Backend.pushWindow({
                "screenName": targetPanel.screenName,
                "name": "launcher",
                "keyboard": true,
                "regions": root.panelRegions(),
                "callback": targetPanel.callback
            })
        }
    }
}
