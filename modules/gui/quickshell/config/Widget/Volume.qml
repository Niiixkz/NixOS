import QtQuick
import QtQml.Models
import Quickshell
import Quickshell.Wayland
import Quickshell.Hyprland
import Quickshell.Widgets
import Quickshell.Io
import Quickshell.Services.Pipewire

import qs.Window as Window
import qs.Utils as Utils

// 音量控制面板。
// 小面板:由 up / down / mute 觸發,顯示 3 秒後關閉。
// 大面板:由 toggle 觸發,可用鍵盤操作各裝置。IPC 介面見檔案末端的 IpcHandler。
Scope {
    id: root

    // 面板模式:true 為大面板 (toggle),false 為小面板 (up / down / mute)
    property bool isAdvanceSetting: false

    // 每次調整的音量幅度 (0-1 比例)
    readonly property real volumeStep: 0.05

    // ==================================================================
    // 尺寸常數
    // ==================================================================

    // 尺寸皆以數值計算,不依賴 Layout。
    readonly property int padding: 20      // 內容與 panel 四邊的間距 (px)
    readonly property int gap: 12          // 元素之間的間距 (px)
    readonly property int iconW: 28        // 圖示欄寬 (px)
    readonly property int barH: 8          // 音量條高 (px)
    readonly property int rowH: 36         // 大面板每列高 (px)
    readonly property int nameMax: 428     // 名稱欄最大寬 (px)

    // 小面板內容:圖示 + 音量條 + 百分比
    readonly property int miniBarW: 200    // 音量條寬 (px)
    readonly property int miniPctW: 40     // 百分比欄寬 (px)
    readonly property int miniH: 28        // 內容高 (px)
    readonly property int miniContentW: iconW + gap + miniBarW + gap + miniPctW

    // 大面板內容:圖示 + 音量條 + 名稱
    readonly property int fullBarW: 220    // 音量條寬 (px)
    readonly property int nameX: iconW + gap + fullBarW + gap  // 名稱欄起點 x (px)
    property real fullContentW: nameX      // 內容寬,由 recalcSize 更新
    property real fullContentH: rowH       // 內容高,由 recalcSize 更新

    // panel 尺寸 = 目前模式的內容尺寸 + 四邊 padding
    readonly property real panelW: (isAdvanceSetting ? fullContentW : miniContentW) + padding * 2
    readonly property real panelH: (isAdvanceSetting ? fullContentH : miniH) + padding * 2

    TextMetrics {
        id: nameMetrics
        font.pixelSize: 14
        font.bold: true     // 以粗體量測,取寬度上限
    }

    // 依 entries 重算大面板內容尺寸。
    // 寬度為 nameX 加最長名稱寬 (上限 nameMax),高度依列數決定,無裝置時為單列高。
    function recalcSize() {
        const n = entries.length
        let maxName = 0
        entries.forEach(e => {
            nameMetrics.text = nodeName(e)
            maxName = Math.max(maxName, Math.min(Math.ceil(nameMetrics.advanceWidth), nameMax))
        })
        fullContentW = nameX + maxName 
        fullContentH = n > 0 ? n * rowH + (n - 1) : rowH
    }

    // ==================================================================
    // 圖示
    // ==================================================================
    // 依節點類型與狀態回傳圖示字元。node 為 null 時回傳預設圖示。
    // 輸出裝置依音量分段 (靜音或 0 / < 0.34 / < 0.67 / 其餘),輸入裝置依靜音狀態。
    function iconFor(node, isSink) {
        const a = node ? node.audio : null
        if (!a) return isSink ? "" : ""
        if (isSink) {
            if (a.muted || a.volume <= 0) return ""
            if (a.volume < 0.34) return ""
            if (a.volume < 0.67) return ""
            return ""
        }
        return a.muted ? "󰍮" : "󰍬"
    }

    function nodeName(n) {
        return n.description || n.nickname || n.name
    }

    // ==================================================================
    // 裝置清單
    // ==================================================================

    // 排序:預設輸出 -> 預設輸入 -> 其他輸出 -> 其他輸入。排除串流節點與無 audio 的節點。
    function buildEntries() {
        const nodes = Pipewire.nodes.values.filter(n => n.audio && !n.isStream)
        const defSink = Pipewire.defaultAudioSink
        const defSrc = Pipewire.defaultAudioSource

        const sinks = nodes.filter(n => n.isSink)
        const sources = nodes.filter(n => !n.isSink)

        const result = []
        if (defSink && sinks.indexOf(defSink) >= 0) result.push(defSink)
        if (defSrc && sources.indexOf(defSrc) >= 0) result.push(defSrc)
        sinks.forEach(n => { if (n !== defSink) result.push(n) })
        sources.forEach(n => { if (n !== defSrc) result.push(n) })
        return result
    }

    property var entries: buildEntries()
    onEntriesChanged: recalcSize()
    Component.onCompleted: {
        recalcSize()
        Window.Backend.registerKeyHandler("volume", root.handleKey)
    }

    // 以 node id 記錄游標所在的裝置,使清單重排 (如設為預設) 後仍指向同一裝置。
    // -1 或不在 entries 內時 selectedIndex 為 0。
    property int selectedId: -1
    readonly property int selectedIndex: {
        const i = entries.findIndex(n => n.id === selectedId)
        return i < 0 ? 0 : i
    }
    readonly property var selectedNode: entries.length > 0 ? entries[selectedIndex] : null

    // 讀寫 audio.volume / muted 前須先 bind 節點
    PwObjectTracker {
        objects: Pipewire.nodes.values
    }

    // ==================================================================
    // 音量操作
    // ==================================================================
    // 調整音量 delta (比例),結果限制於 [0, 1];delta > 0 時同時解除靜音
    function adjustVolume(node, delta) {
        if (!node || !node.audio) return
        node.audio.volume = Math.max(0, Math.min(1, node.audio.volume + delta))
        if (delta > 0 && node.audio.muted) node.audio.muted = false
    }

    function toggleMute(node) {
        if (!node || !node.audio) return
        node.audio.muted = !node.audio.muted
    }

    // 游標移動 d 格,於首尾停止,不循環
    function moveSelection(d) {
        if (entries.length === 0) return
        const i = Math.max(0, Math.min(entries.length - 1, selectedIndex + d))
        selectedId = entries[i].id
    }

    // 將 node 設為所屬類型 (輸出 / 輸入) 的預設裝置
    function setAsDefault(node) {
        if (!node) return
        if (node.isSink) Pipewire.preferredDefaultAudioSink = node
        else Pipewire.preferredDefaultAudioSource = node
    }

    // ==================================================================
    // 按鍵
    // ==================================================================
    function handleKey(event) {
        handleControlKey(event)
        // 所有按鍵一律標記為已處理
        event.accepted = true
    }

    function handleControlKey(event) {
        switch (event.key) {
            case Qt.Key_Escape:
            // Esc:關閉面板
            root.isAdvanceSetting = false
            Window.Backend.popWindow("volume")
            break

            case Qt.Key_H:
            case Qt.Key_Left:
            // h / ←:音量 -volumeStep
            adjustVolume(selectedNode, -volumeStep)
            break

            case Qt.Key_L:
            case Qt.Key_Right:
            // l / →:音量 +volumeStep
            adjustVolume(selectedNode, volumeStep)
            break

            case Qt.Key_J:
            case Qt.Key_Down:
            // j / ↓:游標下移
            moveSelection(1)
            break

            case Qt.Key_K:
            case Qt.Key_Up:
            // k / ↑:游標上移
            moveSelection(-1)
            break

            case Qt.Key_Return:
            case Qt.Key_Enter:
            // Enter:設為預設裝置
            setAsDefault(selectedNode)
            break

            case Qt.Key_M:
            // m:切換靜音
            toggleMute(selectedNode)
            break

            default:
            break
        }
    }

    // ==================================================================
    // 視窗開關
    // ==================================================================
    // 回傳 focusedMonitor 對應的 PanelWindow,找不到時回傳 null
    function findPanel() {
        if (!Hyprland.focusedMonitor) return null
        const p = panelVariants.instances.find(
            p => p.screenName === Hyprland.focusedMonitor.name
        )
        if (!p) console.warn("找不到對應螢幕的 panel:", Hyprland.focusedMonitor.name)
        return p ?? null
    }

    // 推入視窗,尺寸使用 root.panelW / panelH。
    // 不讀 panel.width:視窗尚未顯示時 Item 未完成排版,首次會讀到舊值。
    function pushRegion(targetPanel) {
        Window.Backend.pushWindow({
            "screenName": targetPanel.screenName,
            "name": "volume",
            "keyboard": root.isAdvanceSetting,
            // 小面板 region 名稱為 "panel",大面板為 "fullpanel"。
            // region 名稱不同時,Backend 依序執行 隱藏 -> 調整大小 -> 顯示。
            "regions": root.isAdvanceSetting
                ? { "fullpanel": [1, root.panelW, root.panelH, 0] }
                : { "panel": [1, root.panelW, root.panelH, 0] },
            "callback": targetPanel.callback
        })
    }

    // 小面板顯示 3 秒後關閉,大面板模式下不關閉
    Timer {
        id: hideTimer
        interval: 3000
        repeat: false
        onTriggered: {
            if (!root.isAdvanceSetting)
                Window.Backend.popWindow("volume")
        }
    }

    // 顯示小面板並重新計時 hideTimer,大面板模式下不動作
    function showMiniPanel() {
        if (root.isAdvanceSetting) return   // 大面板模式優先於小面板

        const p = findPanel()
        if (!p) return

        if (!Window.Backend.isOpen("volume", p.screenName))
            pushRegion(p)

        hideTimer.restart()
    }

    // 調整預設輸出的音量並顯示小面板 (IPC up / down)
    function nudgeDefaultSink(delta) {
        adjustVolume(Pipewire.defaultAudioSink, delta)
        showMiniPanel()
    }

    // 切換預設輸出的靜音並顯示小面板 (IPC mute)
    function muteDefaultSink() {
        toggleMute(Pipewire.defaultAudioSink)
        showMiniPanel()
    }

    // ==================================================================
    // 共用音量條
    // ==================================================================
    // 音量條:外層為底色,內層寬度依 node 音量 (0-1) 而定,靜音時內層透明度為 0.4
    component VolumeBar: Rectangle {
        property var node: null
        readonly property real value: node && node.audio ? node.audio.volume : 0
        readonly property bool muted: node && node.audio ? node.audio.muted : false

        radius: height / 2
        color: Utils.Colors.color15
        property color innerColor: Utils.Colors.color1

        Rectangle {
            id: inner
            width: parent.width * Math.max(0, Math.min(1, parent.value))
            height: parent.height
            radius: parent.radius
            color: parent.innerColor
            opacity: parent.muted ? 0.4 : 1.0

            Behavior on width {
                NumberAnimation { duration: 80; easing.type: Easing.OutQuad }
            }
        }
    }

    // ==================================================================
    // 視窗
    // ==================================================================
    Window.Content {
        id: panelVariants          // findPanel 以此 id 取得 instances

        widgetName: "volume"

        content: Item {
            Rectangle {
                id: panel
                objectName: "panel"
                radius: 20
                color: "transparent"
                visible: true
                opacity: 0

                Behavior on opacity {
                    NumberAnimation {
                        duration: 250
                        easing.type: Easing.OutQuint
                    }
                }

                // ---- 小面板 ----
                Item {
                    id: miniView
                    x: root.padding
                    y: root.padding
                    width: root.miniContentW
                    height: root.miniH

                    Text {
                        x: 0
                        width: root.iconW
                        height: root.miniH
                        text: root.iconFor(Pipewire.defaultAudioSink, true)
                        font.pixelSize: 22
                        color: Utils.Colors.color15
                        horizontalAlignment: Text.AlignHCenter
                        verticalAlignment: Text.AlignVCenter
                    }

                    VolumeBar {
                        x: root.iconW + root.gap
                        y: (root.miniH - root.barH) / 2
                        width: root.miniBarW
                        height: root.barH
                        node: Pipewire.defaultAudioSink
                    }

                    Text {
                        readonly property var a: Pipewire.defaultAudioSink
                                                 ? Pipewire.defaultAudioSink.audio : null
                        x: root.iconW + root.gap + root.miniBarW + root.gap
                        width: root.miniPctW
                        height: root.miniH
                        text: a ? Math.round(a.volume * 100) + "%" : "--"
                        color: Utils.Colors.color15
                        font.pixelSize: 14
                        horizontalAlignment: Text.AlignRight
                        verticalAlignment: Text.AlignVCenter
                    }
                }

            }

            Rectangle {
                id: fullpanel
                objectName: "fullpanel"
                radius: 20
                color: "transparent"
                visible: true
                opacity: 0

                Behavior on opacity {
                    NumberAnimation {
                        duration: 250
                        easing.type: Easing.OutQuint
                    }
                }

                // ---- 大面板 ----
                Item {
                    id: fullView
                    x: root.padding
                    y: root.padding
                    width: root.fullContentW
                    height: root.fullContentH

                    Repeater {
                        model: root.entries

                        Rectangle {
                            id: row
                            required property var modelData
                            required property int index

                            readonly property bool isDefault: modelData.isSink
                                ? modelData === Pipewire.defaultAudioSink
                                : modelData === Pipewire.defaultAudioSource
                            readonly property bool selected: index === root.selectedIndex

                            x: 0
                            y: index * root.rowH
                            width: root.fullContentW
                            height: root.rowH
                            radius: 10
                            color: selected ? Utils.Colors.color15 : "transparent"

                            Text {
                                x: 0
                                width: root.iconW
                                height: root.rowH
                                text: root.iconFor(row.modelData, row.modelData.isSink)
                                font.pixelSize: 20
                                color: selected ? Utils.Colors.color0 : Utils.Colors.color15
                                horizontalAlignment: Text.AlignHCenter
                                verticalAlignment: Text.AlignVCenter
                            }

                            VolumeBar {
                                x: root.iconW + root.gap
                                y: (root.rowH - root.barH) / 2
                                width: root.fullBarW
                                height: root.barH
                                node: row.modelData
                                color: selected ? Utils.Colors.color0 : Utils.Colors.color15
                            }

                            Text {
                                x: root.nameX
                                width: row.width - root.nameX
                                height: root.rowH
                                text: root.nodeName(row.modelData)
                                color: selected ? Utils.Colors.color0 : Utils.Colors.color15
                                opacity: row.isDefault ? 1.0 : 0.7
                                font.pixelSize: 14
                                font.bold: row.isDefault
                                elide: Text.ElideRight
                                verticalAlignment: Text.AlignVCenter
                            }
                        }
                    }
                }
            }
        }
    }

    // ==================================================================
    // IPC
    // ==================================================================
    // 介面:toggle 開關大面板,up / down 調整預設輸出音量,mute 切換預設輸出靜音
    IpcHandler {
        target: `volume`

        function toggle() {
            const targetPanel = root.findPanel()
            if (!targetPanel) return

            hideTimer.stop()

            // 大面板已開啟時:關閉
            if (Window.Backend.isOpen("volume", targetPanel.screenName) && root.isAdvanceSetting) {
                root.isAdvanceSetting = false
                Window.Backend.popWindow("volume")
                return
            }

            // 其他情況:開啟大面板 (小面板顯示中也直接切換),游標移至預設輸出
            root.selectedId = Pipewire.defaultAudioSink ? Pipewire.defaultAudioSink.id : -1
            root.recalcSize()
            root.isAdvanceSetting = true      // 須先切換模式,panelW / panelH 才會取大面板的值
            root.pushRegion(targetPanel)
        }

        function up() {
            root.nudgeDefaultSink(root.volumeStep)
        }

        function down() {
            root.nudgeDefaultSink(-root.volumeStep)
        }

        function mute() {
            root.muteDefaultSink()
        }
    }
}
