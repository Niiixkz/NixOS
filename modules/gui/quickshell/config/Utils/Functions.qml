pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io

// 全域工具函式，依序為 setTimeout、fetchWithDelayRetry、currentPath、imeEnable。
// timerPool 為 setTimeout 使用的 Timer 重用池，各區段彼此獨立。

Singleton {
    id: root

    // ==================================================================
    // 延遲執行
    // ==================================================================

    property var timerPool: []      // 已建立的 Timer，running 為 false 者可重用

    // 回傳 timerPool 中 running 為 false 的 Timer，無則建立新的並加入 timerPool。
    // Timer 的 _callback 存放待執行的函式，閒置時為 null。
    function getTimer() {
        for (var i = 0; i < timerPool.length; i++) {
            if (!timerPool[i].running) return timerPool[i]
        }
        var t = Qt.createQmlObject(
            'import QtQuick 2.0; Timer { repeat: false; property var _callback: null }',
            root
        );
        // triggered 的處理順序：
        //   1. 取出 _callback
        //   2. 清空 _callback，使此 Timer 可被下一次重用
        //   3. 執行 callback。callback 內可能取得同一個 Timer，須在清空之後執行，否則新設定的 _callback 會被清除
        t.triggered.connect(function() {
            var cb = t._callback
            t._callback = null
            if (cb) cb()
        });
        timerPool.push(t)
        return t
    }

    // delayTime 單位為 ms，回傳所用的 Timer。
    function setTimeout(cb, delayTime) {
        var t = getTimer()
        t._callback = cb
        t.interval = delayTime
        t.start()
        return t
    }

    // ==================================================================
    // HTTP 讀取與重試
    // ==================================================================

    // 以 GET 讀取 url，回傳 Promise，resolve 值為 req.response。
    // status 不為 200 時等待 delay (ms) 後重試，不會 reject，持續重試直到成功。
    function fetchWithDelayRetry(url, delay) {
        return new Promise(function(resolve) {
            let req = new XMLHttpRequest();

            function attempt() {
                req.onreadystatechange = function() {
                    if (req.readyState === XMLHttpRequest.DONE) {
                        if (req.status === 200) {
                            resolve(req.response);
                        } else {
                            setTimeout(attempt, delay);
                        }
                    }
                }
                req.open("GET", url);
                req.send();
            }

            attempt();
        });
    }

    // ==================================================================
    // 路徑解析
    // ==================================================================

    // 回傳 function(dir)，結果為 baseUrl 去除 "file://" 前綴後直接接上 dir 的路徑字串。
    // Qt.resolvedUrl(".") 以 "/" 結尾，dir 不需另加分隔符。
    // 用法：property var currentPath: Functions.currentPath(Qt.resolvedUrl("."))
    function currentPath(baseUrl) {
        return function (dir) {
            return baseUrl.toString().replace(/^file:\/\//, "") + dir
        }
    }

    // ==================================================================
    // 輸入法切換
    // ==================================================================

    Process {
        id: imeProcess
        running: false
    }

    // 以 fcitx5-remote 切換輸入法狀態，enable 為 true 時執行 -o（開啟），false 時執行 -c（關閉）。
    function imeEnable(enable) {
        imeProcess.command = ["fcitx5-remote", enable ? "-o" : "-c"]
        imeProcess.running = true
    }
}
