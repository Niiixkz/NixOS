import QtQuick
import QtQuick.Shapes
import QtQml.Models
import Quickshell
import Quickshell.Wayland

import qs.Utils as Utils

// 每個螢幕一個全螢幕 Overlay PanelWindow，包含鍵盤入口、螢幕邊框與 popup 池 (rectModel)。
// popup 的位置來自 Backend.windowChange，由 updateRects 將既有 popup 與新 region 配對。
// 配對演算法見 hungarianSolve 與 solveAssignment。
Variants {
    model: Quickshell.screens

    // ==================================================================
    // 動畫元件
    // ==================================================================

    // 時長皆為 250 ms。Spring 的貝茲曲線控制點 y 大於 1，過程會超出目標值後回彈
    component Smooth: NumberAnimation {
        duration: 250
        easing.type: Easing.OutQuint
    }
    component SmoothColor: ColorAnimation {
        duration: 250
        easing.type: Easing.OutQuint
    }
    component Spring: NumberAnimation {
        duration: 250
        easing.type: Easing.BezierSpline
        easing.bezierCurve: [0.42, 1.67, 0.21, 0.90, 1, 1]
    }

    PanelWindow {
        id: panelWindow
        property var modelData
        screen: modelData
        readonly property string screenName: modelData.name
        anchors {
            top: true
            left: true
            right: true
            bottom: true
        }
        color: "transparent"
        // 空 Region 使 window 不接收指標輸入
        mask: Region { }
        WlrLayershell.layer: WlrLayer.Overlay

        // ==================================================================
        // 鍵盤焦點
        // ==================================================================

        // focusName 非 "" 且 focusScreen 為此螢幕時取得 Exclusive，否則為 None。
        // 按鍵由 contentItem 接收後交給 Backend.dispatchKey。
        WlrLayershell.keyboardFocus: (Backend.focusName !== "" && Backend.focusScreen === screenName)
                                     ? WlrKeyboardFocus.Exclusive
                                     : WlrKeyboardFocus.None

        contentItem {
            focus: true
            Keys.onPressed: event => Backend.dispatchKey(event)
        }

        // ==================================================================
        // popup 池與配對
        // ==================================================================

        // popup 池，項目只會新增，不會移除，以 shown 切換顯示。
        // roles:
        //   x, y, w, h : 位置與大小 (px)
        //   shown      : 是否顯示
        //   owner      : 所屬 request 名稱
        ListModel {
            id: rectModel
        }

        // ---- 匈牙利演算法 ----

        // 匈牙利演算法 (Kuhn-Munkres)，時間複雜度 O(n^3)。
        // 輸入:costMatrix[i][j] 為第 i 個 row 配對第 j 個 col 的成本，n x n 方陣。
        // 輸出:rowAssign[i] 為第 i 個 row 配對到的 col index，0-indexed。
        // 內部採用 1-indexed 的 e-maxx 實作，輸出前轉回 0-indexed。
        function hungarianSolve(costMatrix) {
            const n = costMatrix.length
            const INF = 1e15

            const u = new Array(n + 1).fill(0)
            const v = new Array(n + 1).fill(0)
            // p[j]:配對到 col j 的 row (1-indexed)，0 表示未配對
            const p = new Array(n + 1).fill(0)
            const way = new Array(n + 1).fill(0)
            const minv = new Array(n + 1)
            const used = new Array(n + 1)

            for (let i = 1; i <= n; i++) {
                p[0] = i
                let j0 = 0
                minv.fill(INF)
                used.fill(false)
                do {
                    used[j0] = true
                    const i0 = p[j0]
                    const row = costMatrix[i0 - 1]
                    const ui0 = u[i0]
                    let delta = INF
                    let j1 = -1
                    for (let j = 1; j <= n; j++) {
                        if (!used[j]) {
                            const cur = row[j - 1] - ui0 - v[j]
                            if (cur < minv[j]) {
                                minv[j] = cur
                                way[j] = j0
                            }
                            if (minv[j] < delta) {
                                delta = minv[j]
                                j1 = j
                            }
                        }
                    }
                    for (let j = 0; j <= n; j++) {
                        if (used[j]) {
                            u[p[j]] += delta
                            v[j] -= delta
                        } else {
                            minv[j] -= delta
                        }
                    }
                    j0 = j1
                } while (p[j0] !== 0)
                do {
                    const j1 = way[j0]
                    p[j0] = p[j1]
                    j0 = j1
                } while (j0)
            }

            // 轉回 0-indexed:rowAssign[row] = col
            const rowAssign = new Array(n).fill(-1)
            for (let j = 1; j <= n; j++) {
                if (p[j] > 0)
                    rowAssign[p[j] - 1] = j - 1
            }
            return rowAssign
        }

        // ---- 配對 ----

        // 求 shownItems 與 remainingOps 的最小總距離配對，距離為中心點的歐氏距離。
        // shownItems   : [{index, cx, cy}]
        // remainingOps : [{opIndex, x, y, w, h, owner, cx, cy}]
        // 回傳 [{ slot, op }]，slot 為 rectModel 的 index，依 slot 由小到大排列。
        // 配對數為 min(n, m)，n、m 任一為 0 時回傳 []。
        function solveAssignment(shownItems, remainingOps) {
            const n = shownItems.length
            const m = remainingOps.length
            if (n === 0 || m === 0)
                return []

            if (n === 1 && m === 1)
                return [{ slot: shownItems[0].index, op: remainingOps[0] }]

            const size = Math.max(n, m)
            // 虛擬 row / col 的成本，須大於任何真實距離
            const PADDING_COST = 1e6

            // n 與 m 不等時補虛擬 row / col 成 size x size 方陣，成本為 PADDING_COST，
            // 演算法只在別無選擇時才會使用
            const cost = new Array(size)
            for (let i = 0; i < size; i++) {
                const row = new Array(size).fill(PADDING_COST)
                if (i < n) {
                    const s = shownItems[i]
                    for (let j = 0; j < m; j++) {
                        const o = remainingOps[j]
                        const dx = s.cx - o.cx
                        const dy = s.cy - o.cy
                        row[j] = Math.sqrt(dx * dx + dy * dy)
                    }
                }
                cost[i] = row
            }

            const rowAssign = hungarianSolve(cost)

            const matches = []
            for (let i = 0; i < n; i++) {
                const j = rowAssign[i]
                if (j >= 0 && j < m)
                    matches.push({ slot: shownItems[i].index, op: remainingOps[j] })
            }
            return matches
        }

        // 依 operations 更新 rectModel，operations 為 Backend.windowChange 的 regions，
        // 格式 [[x, y, width, height, ownerName], ...]。
        // 流程:
        //   1. 收集 shown 為 true 的 popup (shownItems)，並將 operations 轉為 remainingOps
        //   2. 以 solveAssignment 求 shownItems 與 remainingOps 的配對
        //   3. 未配對的 shown popup 設為 shown = false
        //   4. 已配對的 popup 移動到配對 region 的位置
        //   5. 未配對的 region 優先重用 shown 為 false 的 popup
        //   6. 仍不足時才 append 新 popup
        function updateRects(operations) {
            const count = rectModel.count

            const shownItems = []
            for (let i = 0; i < count; i++) {
                const it = rectModel.get(i)
                if (it.shown) {
                    shownItems.push({
                        index: i,
                        cx: it.x + it.w / 2,
                        cy: it.y + it.h / 2
                    })
                }
            }

            const remainingOps = []
            for (let j = 0; j < operations.length; j++) {
                const op = operations[j]
                remainingOps.push({
                    opIndex: j,
                    x: op[0],
                    y: op[1],
                    w: op[2],
                    h: op[3],
                    owner: op[4],
                    cx: op[0] + op[2] / 2,
                    cy: op[1] + op[3] / 2
                })
            }

            // 不採用貪婪的最近優先:先配對到局部最近者，可能使總移動距離變大
            const matches = solveAssignment(shownItems, remainingOps)
            const usedSlots = new Set()
            const usedOps = new Set()
            for (const mt of matches) {
                usedSlots.add(mt.slot)
                usedOps.add(mt.op.opIndex)
            }

            for (const s of shownItems) {
                if (!usedSlots.has(s.index)) {
                    rectModel.setProperty(s.index, "shown", false)
                }
            }

            // 以一次 set 寫入多個 role，只發出一次 dataChanged。
            // shown 維持 true，x / y / w / h 的 Behavior 生效，呈現移動動畫
            for (const mt of matches) {
                const o = mt.op
                rectModel.set(mt.slot, { x: o.x, y: o.y, w: o.w, h: o.h, owner: o.owner })
            }

            const leftoverOps = remainingOps.filter(o => !usedOps.has(o.opIndex))
            let next = 0

            // usedSlots 以外的 slot 此時皆為 shown = false，包含步驟 3 剛設為 false 者
            for (let i = 0; i < count && next < leftoverOps.length; i++) {
                if (usedSlots.has(i))
                    continue

                const o = leftoverOps[next++]
                // shown 為 false 時 x / y / width / height 的 Behavior 停用，座標直接到位，不播放移動動畫
                rectModel.set(i, { x: o.x, y: o.y, w: o.w, h: o.h, owner: o.owner })
                // shown 由 false 變為 true 屬於屬性變化，觸發 opacity / scale 的淡入動畫
                rectModel.setProperty(i, "shown", true)
            }

            for (; next < leftoverOps.length; next++) {
                const o = leftoverOps[next]
                rectModel.append({
                    x: o.x,
                    y: o.y,
                    w: o.w,
                    h: o.h,
                    owner: o.owner,
                    shown: false
                })
                const newIndex = rectModel.count - 1
                // 延後執行，使 shown 的變化被視為屬性變化而非初始值，才會觸發淡入動畫
                Qt.callLater(function () {
                    if (newIndex < rectModel.count)
                        rectModel.setProperty(newIndex, "shown", true)
                })
            }
        }

        Connections {
            target: Backend
            function onWindowChange(screenName, operations) {
                if (screenName !== panelWindow.screenName)
                    return
                panelWindow.updateRects(operations)
            }
        }

        // ==================================================================
        // 螢幕邊框
        // ==================================================================

        // 位於 popup 之下。第一個 ShapePath 填滿整個螢幕並挖空內縮 inset 的圓角矩形，
        // 第二個 ShapePath 描繪該圓角矩形的邊。focused 為 true 表示此螢幕為 Backend.focusScreen。
        Shape {
            id: frameShape
            anchors.fill: parent
            preferredRendererType: Shape.CurveRenderer

            property real inset: 5              // 圓角矩形距螢幕邊緣 (px)
            property real cornerRadius: 20      // 圓角半徑 (px)
            // 圓角矩形各邊直線段的端點座標 (px)，ix 為水平方向，iy 為垂直方向
            property real ix1: inset + cornerRadius
            property real ix2: width - inset - cornerRadius
            property real iy1: inset + cornerRadius
            property real iy2: height - inset - cornerRadius

            readonly property bool focused: Backend.focusScreen === panelWindow.screenName
            property color frameColor: focused ? Utils.Colors.color9 : Utils.Colors.color5

            Behavior on frameColor { SmoothColor {} }

            ShapePath {
                fillRule: ShapePath.OddEvenFill
                fillColor: Utils.Colors.semiTransparentBackground
                strokeColor: "transparent"

                startX: 0; startY: 0
                PathLine { x: frameShape.width; y: 0 }
                PathLine { x: frameShape.width; y: frameShape.height }
                PathLine { x: 0; y: frameShape.height }
                PathLine { x: 0; y: 0 }

                PathMove { x: frameShape.ix1; y: frameShape.inset }
                PathLine { x: frameShape.ix2; y: frameShape.inset }
                PathArc { x: frameShape.width - frameShape.inset; y: frameShape.iy1
                          radiusX: frameShape.cornerRadius; radiusY: frameShape.cornerRadius }
                PathLine { x: frameShape.width - frameShape.inset; y: frameShape.iy2 }
                PathArc { x: frameShape.ix2; y: frameShape.height - frameShape.inset
                          radiusX: frameShape.cornerRadius; radiusY: frameShape.cornerRadius }
                PathLine { x: frameShape.ix1; y: frameShape.height - frameShape.inset }
                PathArc { x: frameShape.inset; y: frameShape.iy2
                          radiusX: frameShape.cornerRadius; radiusY: frameShape.cornerRadius }
                PathLine { x: frameShape.inset; y: frameShape.iy1 }
                PathArc { x: frameShape.ix1; y: frameShape.inset
                          radiusX: frameShape.cornerRadius; radiusY: frameShape.cornerRadius }
            }

            ShapePath {
                fillColor: "transparent"
                strokeColor: frameShape.frameColor
                strokeWidth: 2

                startX: frameShape.ix1; startY: frameShape.inset
                PathLine { x: frameShape.ix2; y: frameShape.inset }
                PathArc { x: frameShape.width - frameShape.inset; y: frameShape.iy1
                          radiusX: frameShape.cornerRadius; radiusY: frameShape.cornerRadius }
                PathLine { x: frameShape.width - frameShape.inset; y: frameShape.iy2 }
                PathArc { x: frameShape.ix2; y: frameShape.height - frameShape.inset
                          radiusX: frameShape.cornerRadius; radiusY: frameShape.cornerRadius }
                PathLine { x: frameShape.ix1; y: frameShape.height - frameShape.inset }
                PathArc { x: frameShape.inset; y: frameShape.iy2
                          radiusX: frameShape.cornerRadius; radiusY: frameShape.cornerRadius }
                PathLine { x: frameShape.inset; y: frameShape.iy1 }
                PathArc { x: frameShape.ix1; y: frameShape.inset
                          radiusX: frameShape.cornerRadius; radiusY: frameShape.cornerRadius }
                PathLine { x: frameShape.ix1; y: frameShape.inset }
            }
        }

        // ==================================================================
        // popup 呈現
        // ==================================================================

        Repeater {
            model: rectModel
            delegate: Rectangle {
                id: popup
                x: model.x
                y: model.y

                width: model.w
                height: model.h

                radius: 20

                color: Utils.Colors.semiTransparentBackground
                // active 為 true 表示此 popup 屬於 Backend.focusName，且位於 Backend.focusScreen
                readonly property bool active: model.owner === Backend.focusName
                                               && panelWindow.screenName === Backend.focusScreen
                border.color: active ? Utils.Colors.color9 : Utils.Colors.color5
                border.width: 2

                Behavior on border.color { SmoothColor {} }

                property bool shown: model.shown
                // shown 為 false 後，待 opacity 淡出至 0 才隱藏
                visible: shown || opacity > 0
                opacity: shown ? 1 : 0
                scale: shown ? 1.0 : 0.87

                transformOrigin: Item.Center

                Behavior on opacity { Smooth {} }
                Behavior on scale { Smooth {} }

                // x / y / width / height 的 Behavior 只在 shown 為 true 時啟用，
                // shown 為 false 時座標與大小直接到位
                Behavior on x {
                    enabled: popup.shown
                    Spring {}
                }

                Behavior on y {
                    enabled: popup.shown
                    Spring {}
                }

                Behavior on width {
                    enabled: popup.shown
                    Spring {}
                }

                Behavior on height {
                    enabled: popup.shown
                    Spring {}
                }
            }
        }
    }
}
