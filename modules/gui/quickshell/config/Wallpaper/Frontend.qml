pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Wayland

import qs.Utils as Utils

// 桌布與時鐘的前端，每個螢幕一個 PanelWindow。
// 圖層狀態、時鐘位置與 tone 皆讀取自 Backend，文字色取自 Utils.Colors。
Variants {
    model: Quickshell.screens

    PanelWindow {
        id: win

        required property var modelData
        screen: modelData
        implicitWidth: modelData.width
        implicitHeight: modelData.height
        exclusionMode: ExclusionMode.Ignore
        WlrLayershell.layer: WlrLayer.Background
        WlrLayershell.namespace: "quickshell:background"
        color: "black"

        readonly property string orientation: modelData.width >= modelData.height ? "H" : "V"   // "H" 為 width >= height，"V" 為其餘情況

        // ==================================================================
        // 桌布圖層
        // ==================================================================

        // 兩個 Image 輪流擔任上層與下層，由 Backend.topSlot 決定。
        //   下層 : 目前桌布，opacity 恆為 1
        //   上層 : 新桌布，載入完成後 opacity 0 -> 1
        // 淡入完成後 Backend 對調兩層，原上層成為下層而不需重新載入，原下層清空後 opacity 回到 0。
        Repeater {
            model: 2

            Image {
                id: img

                required property int index
                readonly property bool isTop: Backend.topSlot === index

                anchors.fill: parent
                asynchronous: true
                fillMode: Image.PreserveAspectCrop
                source: Backend.wallpaperUrl(Backend.slots[index], win.orientation)

                z: isTop ? 1 : 0
                opacity: isTop ? 0 : 1

                // 只有上層回報載入結果。overlayReady 以螢幕名稱記錄，所有螢幕完成後 Backend 才開始淡入
                onStatusChanged: {
                    if (!isTop)
                        return;
                    if (status === Image.Ready)
                        Backend.overlayReady(win.modelData.name);
                    else if (status === Image.Error)
                        Backend.overlayFailed();
                }

                states: State {
                    name: "shown"
                    when: img.isTop && Backend.overlayVisible
                    PropertyChanges { target: img; opacity: 1 }
                }

                // 僅進入 "shown" 有動畫，離開時無 transition，opacity 立即切換
                transitions: Transition {
                    to: "shown"
                    NumberAnimation {
                        property: "opacity"
                        duration: Backend.fadeDuration
                        easing.type: Easing.InOutQuad
                    }
                }
            }
        }

        // ==================================================================
        // 時鐘
        // ==================================================================

        Item {
            id: clock
            z: 2

            // Backend.clockTone 為 "light" 時取 Utils.Colors.background，否則取 Utils.Colors.foreground
            readonly property color textColor: Backend.clockTone[win.orientation] === "light"
                                               ? Utils.Colors.background : Utils.Colors.foreground

            visible: !Backend.clockFail[win.orientation]
            // Backend.clockLeftMargin / clockTopMargin 為時鐘中心座標 (px)，減去 clockTexts 的半個寬 / 高後為左上角
            x: Backend.clockLeftMargin[win.orientation] - clockTexts.width / 2
            y: Backend.clockTopMargin[win.orientation] - clockTexts.height / 2

            // x 與 y 的位移動畫使用相同曲線
            Behavior on x {
                NumberAnimation {
                    duration: 500
                    easing.type: Easing.BezierSpline
                    easing.bezierCurve: [0.42, 1.67, 0.21, 0.90, 1, 1]
                }
            }
            Behavior on y {
                NumberAnimation {
                    duration: 500
                    easing.type: Easing.BezierSpline
                    easing.bezierCurve: [0.42, 1.67, 0.21, 0.90, 1, 1]
                }
            }

            SystemClock {
                id: systemClock
                enabled: clock.visible
                precision: SystemClock.Minutes
            }

            ColumnLayout {
                id: clockTexts

                Text {
                    Layout.fillWidth: true
                    horizontalAlignment: Text.AlignHCenter
                    font.pixelSize: 62
                    font.weight: Font.Bold
                    color: clock.textColor
                    text: Qt.formatDateTime(systemClock.date, "hh:mm")
                }
                Text {
                    Layout.fillWidth: true
                    horizontalAlignment: Text.AlignHCenter
                    font.pixelSize: 20
                    font.weight: Font.DemiBold
                    color: clock.textColor
                    text: Qt.formatDateTime(systemClock.date, "ddd, MM/dd")
                }
            }
        }
    }
}
