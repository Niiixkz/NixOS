import QtQuick
import Quickshell
import Quickshell.Wayland

// 每個螢幕建立一個全螢幕 Overlay PanelWindow，載入 widget 的 content。
// region 的座標與可見性由 Backend 計算，經 callback 套用到 content 中 objectName 對應的子項目。
Variants {
    id: root
    model: Quickshell.screens

    // ==================================================================
    // 注入屬性
    // ==================================================================

    required property string widgetName   // 與 Backend.registerKeyHandler / Backend.pushWindow 使用的 request 名稱一致

    // widget 的內容。root item 的直接子項目中 objectName 非空者視為 region，
    // objectName 與 Backend request 的 regions key 一致。
    property Component content

    delegate: PanelWindow {
        id: win

        property var modelData
        screen: modelData
        readonly property string screenName: modelData ? modelData.name : ""

        anchors { top: true; left: true; right: true; bottom: true }
        color: "transparent"
        visible: false
        // 空 Region 使 window 不接收指標輸入
        mask: Region {}
        WlrLayershell.layer: WlrLayer.Overlay

        // 鍵盤焦點與按鍵由 Frontend 的 window 接收，再交給 Backend.dispatchKey 派發

        Loader {
            id: loader
            anchors.fill: parent
            sourceComponent: root.content
            onLoaded: win._buildRegionMap()
        }

        property var _regions: ({})     // objectName -> region item，載入完成後由 _buildRegionMap 建立

        // 收集 loader.item 的直接子項目中 objectName 非空者
        function _buildRegionMap() {
            const map = {};
            for (const child of loader.item.children) {
                if (child.objectName) map[child.objectName] = child;
            }
            _regions = map;
        }

        // 回傳 name 對應的 region item，不存在時為 null
        function region(name) {
            return _regions[name] ?? null;
        }

        // 由 Backend 呼叫。str 為以 "," 連接的可見 region 名稱，"" 表示全部不可見；
        // rects 為 { regionName: [x, y, width, height] }，缺少的 region 不更新座標與大小。
        // win.visible 在 str 非 "" 時為 true。各 region 的 opacity 在可見時為 1，否則為 0。
        function callback(str, rects) {
            const keys = str === "" ? [] : str.split(",");
            win.visible = keys.length > 0;

            for (const key in win._regions) {
                const item = win._regions[key];

                const rect = rects?.[key];
                if (rect) {
                    item.x = rect[0];
                    item.y = rect[1];
                    item.width = rect[2];
                    item.height = rect[3];
                }
                item.opacity = keys.includes(key) ? 1 : 0;
            }
        }
    }
}
