import QtQuick
import QtQml.Models
import Quickshell
import Quickshell.Wayland
import Quickshell.Hyprland
import Quickshell.Widgets
import Quickshell.Io

import qs.Window as Window
import qs.Utils as Utils

// mpd 音樂播放器面板。
// 歌曲清單與播放順序由本地維護 (songList),mpd playlist 僅保存目前播放的一首。
// 按鍵處理見 handleKey,面板區域設定見檔案末端的 IpcHandler。
Scope {
    id: root

    // ==================================================================
    // 常數設定
    // ==================================================================
    readonly property string mpdSocketPath: "/run/mpd/socket"
    readonly property string musicRoot: "/home/niiixkz/Music"
    readonly property string confirmWord: "Yes"     // 刪除確認字串,區分大小寫
    readonly property int defaultVolume: 44         // 播放與恢復播放時設定的音量 (0-100)

    // 播放清單每列高度 (px),列數 = 容器高度 / rowHeight
    readonly property int rowHeight: 22

    // 播放清單顯示列數,恆為奇數,由 playlistColumn.fitRows 寫入。
    // 游標固定於 centerIndex,清單不捲動。
    property int windowSize: 1
    readonly property int centerIndex: Math.floor(windowSize / 2)

    // listallinfo 回傳的 tag 名稱 -> 本地歌曲欄位名稱
    readonly property var tagFields: ({
        "Title": "title",
        "Artist": "artist",
        "AlbumArtist": "albumartist",
        "Album": "album"
    })

    // 純修飾鍵:在刪除確認模式下不算輸入
    readonly property var modifierKeys: [
        Qt.Key_Shift, Qt.Key_Control, Qt.Key_Alt, Qt.Key_AltGr,
        Qt.Key_Meta, Qt.Key_Super_L, Qt.Key_Super_R, Qt.Key_CapsLock
    ]

    // ==================================================================
    // 資料狀態
    // ==================================================================
    // 本地完整歌曲清單,來源為 mpd listallinfo,載入時洗牌。
    // 陣列順序即播放順序,song.id 等於陣列 index (assignIds)。
    // 欄位: id / title / artist / albumartist / album / file / searchText
    property var songList: []
    property string filterText: ""      // 搜尋字串,以空白分隔多個關鍵字
    property int currentSongId: -1      // 播放中的歌曲 id,-1 表示無
    property int selectedSongId: -1     // 游標所在的歌曲 id,-1 表示無
    readonly property var currentSong: songById(currentSongId) || null

    // 操作模式: "normal" | "search" | "confirm"
    property string mode: "normal"

    property var windowList: []         // 顯示中的歌曲,長度為 windowSize,空位為 null

    // 播放進度 (秒),由 statusSocket 更新
    property real elapsedTime: 0
    property real durationTime: 0
    property bool isPlaying: false

    // 頻譜資料:barCount 為 bar 數量,audioData 由 nixVisualizerProcess 更新
    readonly property int barCount: 130
    property var audioData: []

    // ==================================================================
    // 流程旗標
    // ==================================================================
    // mpd playlist 僅保存目前播放的一首,切歌流程為 clear + add + play。
    // 切歌期間 mpd 會短暫進入 stop,switchingTrack 為 true 時 idleSocket 不視為播完。
    property bool switchingTrack: false
    property bool updatingDb: false         // mpd 資料庫更新中,期間不接受再次更新
    property bool deleting: false           // 檔案刪除進行中
    property bool resumeAfterDelete: false  // 刪除範圍包含播放中的歌且原為播放狀態,刪除完成後播放游標所在的歌曲

    // ---- 搜尋列右側狀態區 (資料庫更新提示 / 刪除確認) ----
    //   statusLabel  : 前綴文字,空字串時不顯示
    //   statusTarget : 需逐字輸入的字串,可為空
    //   statusTyped  : statusTarget 已正確輸入的字元數
    property int statusTyped: 0
    readonly property string statusTarget: mode === "confirm" ? confirmWord : ""
    readonly property string statusLabel: {
        if (mode === "confirm")
            return "Confirm deletion : "
        if (deleting)
            return "Deleting…"
        if (updatingDb)
            return "Song Database is updating…"
        return ""
    }

    Component.onCompleted: {
        Window.Backend.registerKeyHandler("musicPlayer", root.handleKey)
    }

    // ==================================================================
    // 小工具
    // ==================================================================

    // 將 index 取模至 [0, length),支援負數
    function wrapIndex(index, length) {
        return ((index % length) + length) % length
    }

    function songById(id) {
        return songList[id]
    }

    // 以雙引號包住字串,並跳脫反斜線與雙引號 (mpd 指令引數格式)
    function mpdQuote(str) {
        return '"' + String(str).replace(/\\/g, "\\\\").replace(/"/g, '\\"') + '"'
    }

    // 是否為 mpd 回應的結束行 (OK / ACK)
    function isResponseEnd(line) {
        return line.startsWith("OK") || line.startsWith("ACK")
    }

    function isOk(status) {
        return status.startsWith("OK")
    }

    // 解析 "key: value" 行,格式不符時回傳 null
    function parseField(line) {
        const sep = line.indexOf(":")
        if (sep === -1)
            return null
        return { key: line.slice(0, sep), value: line.slice(sep + 1).trim() }
    }

    // Fisher-Yates 洗牌,回傳新陣列,不修改輸入
    function shuffleList(list) {
        const arr = list.slice()
        for (let i = arr.length - 1; i > 0; i--) {
            const j = Math.floor(Math.random() * (i + 1))
            const tmp = arr[i]
            arr[i] = arr[j]
            arr[j] = tmp
        }
        return arr
    }

    // 回傳新陣列,各歌曲的 id 設為其陣列 index
    function assignIds(list) {
        return list.map((song, index) => Object.assign({}, song, { id: index }))
    }

    // ---- 篩選 ----

    // 搜尋結果。filterText 以空白切成關鍵字,每個關鍵字都須包含於 song.searchText。
    // filterText 為空時等於 songList。

    readonly property var filteredList: {
        const keywords = filterText.toLowerCase().split(/\s+/).filter(k => k.length > 0)
        return keywords.length === 0
            ? songList
            : songList.filter(song => keywords.every(k => song.searchText.includes(k)))
    }

    function getFilteredList() { return filteredList }

    // ==================================================================
    // MPD socket
    // ==================================================================

    // mpd socket 基底:斷線自動重連,記錄 banner 是否已讀取,提供 sendLine()
    component MpdSocket: Socket {
        property bool bannerConsumed: false

        connected: true
        onConnectedChanged: {
            if (!connected)
                connected = true
        }

        function sendLine(text) {
            write(text + "\n")
            flush()
        }
    }

    // 指令 socket:一次性指令的唯一出口。
    // mpd 同一連線同時只能有一個指令在途,故以 queue 排隊,
    // 收到上一個指令的 OK / ACK 後才送出下一個。
    MpdSocket {
        id: commandSocket
        path: root.mpdSocketPath

        property var queue: []              // 等待送出的 { command, callback }
        property var inFlight: null         // 已送出、尚未收到 OK / ACK 的指令,無則 null
        property var responseLines: []      // 在途指令已收到的回應行,不含結尾的 OK / ACK

        function enqueue(command, callback) {
            queue.push({ command: command, callback: callback })
            processQueue()
        }

        function processQueue() {
            if (!bannerConsumed || inFlight !== null || queue.length === 0)
                return

            inFlight = queue.shift()
            sendLine(inFlight.command)
        }

        parser: SplitParser {
            splitMarker: "\n"
            onRead: function(line) {
                // 連線後第一行為 banner,例如 "OK MPD 0.23.x"
                if (!commandSocket.bannerConsumed) {
                    commandSocket.bannerConsumed = true
                    root.fetchLibrary()
                    commandSocket.processQueue()
                    return
                }

                if (!root.isResponseEnd(line)) {
                    commandSocket.responseLines.push(line)
                    return
                }

                const finished = commandSocket.inFlight
                const lines = commandSocket.responseLines
                commandSocket.inFlight = null
                commandSocket.responseLines = []

                if (finished && finished.callback)
                    finished.callback(lines, line)
                commandSocket.processQueue()
            }
        }
    }

    // 排入單一指令。callback(lines, status) 可省略,lines 為回應行,status 為結尾的 OK / ACK 行
    function sendMpdCommand(command, callback) {
        commandSocket.enqueue(command, callback)
    }

    // 以 command_list 送出多個指令,整批只回傳一個 OK / ACK
    function sendMpdCommandList(commands, callback) {
        sendMpdCommand("command_list_begin\n" + commands.join("\n") + "\ncommand_list_end", callback)
    }

    // 狀態 socket:每 500 ms 送出 "status",更新 elapsedTime / durationTime / isPlaying。
    MpdSocket {
        id: statusSocket
        path: root.mpdSocketPath

        property bool busy: false           // 已送出 "status"、尚未收到結尾的 OK / ACK

        parser: SplitParser {
            splitMarker: "\n"
            onRead: function(line) {
                if (!statusSocket.bannerConsumed) {
                    statusSocket.bannerConsumed = true
                    return
                }

                if (root.isResponseEnd(line)) {
                    statusSocket.busy = false
                    return
                }

                const field = root.parseField(line)
                if (!field)
                    return

                switch (field.key) {
                case "elapsed":
                    root.elapsedTime = parseFloat(field.value) || 0
                    break
                case "duration":
                    root.durationTime = parseFloat(field.value) || 0
                    break
                case "state":
                    root.isPlaying = field.value === "play"
                    break
                }
            }
        }
    }

    Timer {
        interval: 500
        running: true
        repeat: true
        onTriggered: {
            if (statusSocket.connected && statusSocket.bannerConsumed && !statusSocket.busy) {
                statusSocket.busy = true
                statusSocket.sendLine("status")
            }
        }
    }

    // idle socket:偵測歌曲自然播完。
    // 流程:"idle player" 阻塞至播放狀態變化 -> 送出 "status" ->
    // state 為 stop 且 switchingTrack 為 false 時呼叫 advanceTrack(1) -> 重新 "idle player"。
    MpdSocket {
        id: idleSocket
        path: root.mpdSocketPath

        property string awaiting: "idle"    // 在途指令: "idle" | "status"

        function sendIdle() {
            awaiting = "idle"
            sendLine("idle player")
        }

        parser: SplitParser {
            splitMarker: "\n"
            onRead: function(line) {
                if (!idleSocket.bannerConsumed) {
                    idleSocket.bannerConsumed = true
                    idleSocket.sendIdle()
                    return
                }

                if (idleSocket.awaiting === "idle") {
                    // "changed: player" 等行忽略,收到結尾後改送 "status"
                    if (root.isResponseEnd(line)) {
                        idleSocket.awaiting = "status"
                        idleSocket.sendLine("status")
                    }
                    return
                }

                if (root.isResponseEnd(line)) {
                    idleSocket.sendIdle()
                    return
                }

                const field = root.parseField(line)
                if (field && field.key === "state" && field.value === "stop" && !root.switchingTrack)
                    root.advanceTrack(1)
            }
        }
    }

    // ==================================================================
    // 歌曲庫載入
    // ==================================================================

    // 解析 listallinfo 回應,回傳歌曲陣列 (未洗牌、未指定 id)
    function parseLibrary(lines) {
        const songs = []
        let song = null

        for (const line of lines) {
            const sep = line.indexOf(": ")
            if (sep === -1)
                continue

            const key = line.slice(0, sep)
            const value = line.slice(sep + 2)

            if (key === "file") {
                song = { title: "", artist: "", albumartist: "", album: "", file: value }
                songs.push(song)
            } else if (song && tagFields[key]) {
                song[tagFields[key]] = value
            }
        }

        // searchText:title / artist / album 以空白串接並轉小寫,供篩選使用
        songs.forEach(s => {
            s.searchText = (s.title + " " + s.artist + " " + s.album).toLowerCase()
        })
        return songs
    }

    // 查詢 mpd 目前的 file / elapsed / duration,以 callback(file, elapsed, duration) 回傳。
    // 無目前歌曲或查詢失敗時 file 為 null。
    function fetchPlaybackState(callback) {
        sendMpdCommandList(["currentsong", "status"], (lines, status) => {
            if (!isOk(status)) {
                callback(null, 0, 0)
                return
            }

            let file = null
            let elapsed = 0
            let duration = 0

            for (const line of lines) {
                const field = parseField(line)
                if (!field)
                    continue

                if (field.key === "file" && file === null)
                    file = field.value
                else if (field.key === "elapsed")
                    elapsed = parseFloat(field.value) || 0
                else if (field.key === "duration")
                    duration = parseFloat(field.value) || 0
            }

            callback(file, elapsed, duration)
        })
    }

    // 載入歌曲庫:洗牌並指定 id。
    // mpd 目前歌曲存在於清單內時沿用該歌曲與進度,否則 currentSongId / selectedSongId 設為 0。
    function fetchLibrary() {
        sendMpdCommand("listallinfo", (lines, status) => {
            if (!isOk(status)) {
                console.warn("listallinfo failed:", status)
                return
            }

            const songs = assignIds(shuffleList(parseLibrary(lines)))
            songList = songs

            if (songs.length === 0)
                return

            fetchPlaybackState((file, elapsed, duration) => {
                const playing = file ? songs.find(s => s.file === file) : null

                if (playing) {
                    currentSongId = playing.id
                    selectedSongId = playing.id
                    elapsedTime = elapsed
                    durationTime = duration
                } else {
                    currentSongId = 0
                    selectedSongId = 0
                }
            })
        })
    }

    // 以 list 取代 songList (reshuffle / finishDelete 共用)。
    // id 依新順序重新指定,currentSongId / selectedSongId 以 file 對回新 id;
    // file 為 null 或不在新清單中時為 -1,游標由 ensureSelection() 補上。
    // 先更新兩個 id 再更新 songList,避免出現指向錯誤歌曲的中間狀態。
    function applySongList(list, playingFile, selectedFile) {
        const songs = assignIds(list)
        const idOfFile = file => {
            const song = file ? songs.find(s => s.file === file) : null
            return song ? song.id : -1
        }

        currentSongId = idOfFile(playingFile)
        selectedSongId = idOfFile(selectedFile)
        songList = songs
    }

    // 重新洗牌 songList,不中斷 mpd 播放,游標移至播放中的歌曲
    function reshuffle() {
        if (songList.length === 0)
            return

        const playingFile = currentSong ? currentSong.file : null
        applySongList(shuffleList(songList), playingFile, playingFile)
    }

    // ==================================================================
    // 播放控制
    // ==================================================================

    // 清空 mpd playlist,加入 song 並播放,同時設定 defaultVolume
    function playSong(song) {
        if (!song)
            return

        switchingTrack = true
        sendMpdCommandList(
            ["setvol " + defaultVolume, "clear", "add " + mpdQuote(song.file), "play"],
            () => {
                currentSongId = song.id
                selectedSongId = song.id
                switchingTrack = false
            }
        )
    }

    function playSelected() {
        playSong(songById(selectedSongId))
    }

    // 切換歌曲 (H / L 與自然播完共用),direction: -1 上一首,+1 下一首。
    //   播放中的歌在 filteredList 內 -> 播放其前 / 後一首 (循環)
    //   不在 filteredList 內         -> 不分方向,播放游標所在的歌曲
    function advanceTrack(direction) {
        const filtered = getFilteredList()
        if (filtered.length === 0)
            return

        const currentIndex = filtered.findIndex(s => s.id === currentSongId)
        if (currentIndex === -1) {
            playSelected()
            return
        }

        playSong(filtered[wrapIndex(currentIndex + direction, filtered.length)])
    }

    // ==================================================================
    // 資料庫更新 (u)
    // ==================================================================

    function startLibraryUpdate() {
        if (updatingDb)
            return

        updatingDb = true
        sendMpdCommand("update", (lines, status) => {
            if (!isOk(status)) {
                console.warn("update failed:", status)
                updatingDb = false
                return
            }
            pollUpdateStatus()
        })
    }

    // 每 300 ms 查詢 status,updating_db 消失後呼叫 fetchLibrary()
    function pollUpdateStatus() {
        sendMpdCommand("status", (lines, status) => {
            if (!isOk(status)) {
                console.warn("status (update poll) failed:", status)
                updatingDb = false
                return
            }

            if (lines.some(l => l.startsWith("updating_db:"))) {
                updatePollTimer.start()
            } else {
                updatingDb = false
                fetchLibrary()
            }
        })
    }

    Timer {
        id: updatePollTimer
        interval: 300
        repeat: false
        onTriggered: root.pollUpdateStatus()
    }

    // ==================================================================
    // 刪除歌曲 (d)
    // ==================================================================

    // 刪除腳本。參數: $1 = musicRoot,其餘為歌曲相對路徑 ("專輯資料夾/檔名")。
    // 檔案與專輯資料夾皆設有 immutable 屬性 (+i),步驟:
    //   1. 解除涉及的專輯資料夾 +i
    //   2. 逐檔解除 +i 並刪除,刪除成功者輸出至 stdout,一行一個
    //   3. 逐個資料夾檢查:除 cover.avif 外無其他檔案 -> 刪除 cover.avif 與資料夾;
    //      否則恢復資料夾 +i
    // chattr 以 `sudo -n` 執行,需 sudoers 設定 NOPASSWD。
    readonly property string deleteScript: [
        'root="$1"; shift',
        'declare -A dirs',
        'for f in "$@"; do dirs["${f%%/*}"]=1; done',
        'for d in "${!dirs[@]}"; do sudo -n chattr -i "$root/$d"; done',
        'for f in "$@"; do',
        '  sudo -n chattr -i "$root/$f"',
        '  rm -f -- "$root/$f"',
        '  if [ ! -e "$root/$f" ]; then echo "$f"; fi',
        'done',
        'for d in "${!dirs[@]}"; do',
        '  p="$root/$d"',
        '  if [ -z "$(find "$p" -mindepth 1 -maxdepth 1 ! -name cover.avif -print -quit)" ]; then',
        '    sudo -n chattr -i "$p/cover.avif" 2>/dev/null',
        '    rm -f -- "$p/cover.avif"',
        '    rmdir -- "$p" 2>/dev/null || sudo -n chattr +i "$p"',
        '  else',
        '    sudo -n chattr +i "$p"',
        '  fi',
        'done'
    ].join("\n")

    Process {
        id: deleteProcess

        stdout: StdioCollector {
            onStreamFinished: {
                root.finishDelete(this.text.split("\n").filter(l => l !== ""))
            }
        }
    }

    // 僅接受 "專輯資料夾/檔名" 兩層路徑,排除 ".." 等跳出 musicRoot 的路徑
    function isSafeSongPath(file) {
        const parts = String(file).split("/")
        return parts.length === 2
            && parts[0] !== "" && parts[0] !== "." && parts[0] !== ".."
            && parts[1] !== ""
    }

    // 進入刪除確認模式。以下情況不動作:filterText 為空 (防止刪除整個歌曲庫)、
    // 資料庫更新中、刪除中、搜尋結果中無合法路徑。
    function requestDelete() {
        if (filterText.trim() === "" || updatingDb || deleting)
            return
        if (!getFilteredList().some(s => isSafeSongPath(s.file)))
            return

        statusTyped = 0
        mode = "confirm"
    }

    function cancelDelete() {
        statusTyped = 0
        mode = "normal"
    }

    // 刪除 filteredList 中路徑合法的所有歌曲
    function executeDelete() {
        const targets = getFilteredList().filter(s => isSafeSongPath(s.file))

        statusTyped = 0
        mode = "normal"

        if (targets.length === 0)
            return

        deleting = true

        // 播放中的歌在刪除範圍內:清空 mpd playlist,並以 switchingTrack
        // 暫停 idleSocket 的播完判斷,避免自動播放同樣待刪除的下一首
        resumeAfterDelete = false
        if (targets.some(s => s.id === currentSongId)) {
            resumeAfterDelete = isPlaying
            switchingTrack = true
            sendMpdCommand("clear")
        }

        deleteProcess.command = ["bash", "-c", deleteScript, "_", musicRoot].concat(targets.map(s => s.file))
        deleteProcess.running = true
    }

    // 回傳刪除後游標應停留的歌曲:從播放中的歌 (無則游標所在的歌) 起循環往後,
    // 第一首不在 deleted (file 的 Set) 內者;全部被刪除時回傳 null
    function findNextSurvivor(deleted) {
        let start = songList.findIndex(s => s.id === currentSongId)
        if (start === -1)
            start = songList.findIndex(s => s.id === selectedSongId)
        if (start === -1)
            return null

        for (let i = 0; i < songList.length; i++) {
            const song = songList[(start + i) % songList.length]
            if (!deleted.has(song.file))
                return song
        }
        return null
    }

    // 依腳本回報已刪除的檔案 (deletedFiles) 更新 songList
    function finishDelete(deletedFiles) {
        const deleted = new Set(deletedFiles)
        const survivors = songList.filter(s => !deleted.has(s.file))
        const playingFile = currentSong ? currentSong.file : null    // 播放中的歌已被刪除時,applySongList 將其 id 設為 -1
        const next = findNextSurvivor(deleted)

        // 清除搜尋,使游標在完整清單中定位
        filterText = ""
        applySongList(survivors, playingFile, next ? next.file : null)

        switchingTrack = false
        deleting = false

        // 通知 mpd 更新資料庫。不呼叫 fetchLibrary,故不重新洗牌
        sendMpdCommand("update")

        // 播放中的歌被刪除且原為播放狀態時,播放游標所在的歌曲
        if (resumeAfterDelete)
            playSelected()
        resumeAfterDelete = false
    }

    // ==================================================================
    // 頻譜視覺化
    // ==================================================================

    Process {
        id: nixVisualizerProcess
        command: [
            "nix-visualizer",
            "--sink", "nix-visualizer_sink.monitor",
            "--num-bars", String(barCount),
            "--bar-max", "281",
            "--fft-size", "8192",
            "--fps", "120"
        ]
        running: true

        stdout: SplitParser {
            splitMarker: "\n"
            onRead: data => {
                // 每行輸出為逗號分隔的各 bar 高度
                root.audioData = data.trim().split(",").map(Number)
            }
        }
    }

    // ==================================================================
    // 游標(選取)與顯示視窗
    // ==================================================================

    // 確保 selectedSongId 位於 filteredList 內。
    // 不在時依序退回播放中的歌、第一首,filteredList 為空時設為 -1。最後重算 windowList。
    function ensureSelection() {
        const filtered = getFilteredList()

        if (filtered.length === 0) {
            selectedSongId = -1
        } else if (!filtered.some(s => s.id === selectedSongId)) {
            const playing = filtered.find(s => s.id === currentSongId)
            selectedSongId = (playing || filtered[0]).id
        }

        computeWindow()
    }

    // 游標在 filteredList 內循環移動 delta 格
    function moveSelection(delta) {
        const filtered = getFilteredList()
        if (filtered.length === 0)
            return

        const selectedIndex = filtered.findIndex(s => s.id === selectedSongId)
        selectedSongId = filtered[wrapIndex(selectedIndex + delta, filtered.length)].id
    }

    // 重算 windowList:長度 windowSize,游標所在的歌曲位於 centerIndex。
    //   歌曲數 < windowSize  -> 僅填中央 visibleCount 格,其餘為 null
    //   歌曲數 >= windowSize -> 填滿,首尾循環銜接
    function computeWindow() {
        const filtered = getFilteredList()
        const total = filtered.length
        const size = windowSize
        // 不使用 centerIndex:onWindowSizeChanged 可能先於 centerIndex 的 binding 執行,會讀到舊值
        const center = Math.floor(size / 2)
        const slots = new Array(size).fill(null)

        if (total > 0) {
            const anchor = Math.max(0, filtered.findIndex(s => s.id === selectedSongId))
            const visibleCount = Math.min(total, size)
            const firstSlot = center - Math.floor((visibleCount - 1) / 2)

            for (let i = 0; i < visibleCount; i++) {
                const slot = firstSlot + i
                slots[slot] = filtered[wrapIndex(anchor + slot - center, total)]
            }
        }

        windowList = slots
    }

    onFilteredListChanged: ensureSelection()
    onSelectedSongIdChanged: computeWindow()
    onWindowSizeChanged: computeWindow()

    // ==================================================================
    // 剪貼簿
    // ==================================================================

    Process {
        id: pasteProcess
        command: ["wl-paste", "-n"]

        stdout: StdioCollector {
            onStreamFinished: {
                root.filterText += this.text.replace("\n", "")
            }
        }
    }

    Process {
        id: copyProcess
    }

    function copyToClipboard(text) {
        if (!text)
            return

        copyProcess.command = ["wl-copy", "--", text]
        copyProcess.running = true
    }

    // 複製游標所在歌曲的欄位,field: "title" | "artist" | "album"
    function copySelectedField(field) {
        const song = songById(selectedSongId)
        if (!song)
            return

        let value = song[field]

        // artist 為空時改用 albumartist
        if (field === "artist" && !value)
            value = song.albumartist

        copyToClipboard(value)
    }

    // ==================================================================
    // 鍵盤分派
    // ==================================================================

    function handleKey(event) {
        if (mode === "search")
            handleSearchKey(event)
        else if (mode === "confirm")
            handleConfirmKey(event)
        else
            handleNormalKey(event)

        event.accepted = true
    }

    // ---- NORMAL MODE ----
    function handleNormalKey(event) {
        const shift = (event.modifiers & Qt.ShiftModifier) !== 0

        switch (event.key) {
        case Qt.Key_H:
            // h:倒退 5 秒 / H:上一首
            if (shift)
                advanceTrack(-1)
            else
                sendMpdCommand("seekcur -5")
            break

        case Qt.Key_L:
            // l:快轉 5 秒 / L:下一首
            if (shift)
                advanceTrack(1)
            else
                sendMpdCommand("seekcur +5")
            break

        case Qt.Key_J:
            // j:游標下移一格 / J:下翻一頁
            moveSelection(shift ? windowSize : 1)
            break

        case Qt.Key_K:
            // k:游標上移一格 / K:上翻一頁
            moveSelection(shift ? -windowSize : -1)
            break

        case Qt.Key_Return:
        case Qt.Key_Enter:
            // Enter:播放游標所在的歌曲
            playSelected()
            break

        case Qt.Key_S:
            // s:重新洗牌(不中斷目前播放)
            reshuffle()
            break

        case Qt.Key_C:
            // c:游標移至播放中的歌曲
            if (currentSongId !== -1)
                selectedSongId = currentSongId
            break

        case Qt.Key_P:
            // p:播放 / 暫停切換
            if (isPlaying)
                sendMpdCommand("pause 1")
            else
                sendMpdCommandList(["setvol " + defaultVolume, "pause 0"])
            break

        case Qt.Key_U:
            // u:更新歌曲資料庫
            startLibraryUpdate()
            break

        case Qt.Key_D:
            // d:刪除搜尋結果中的所有歌曲 (需 filterText 非空,並輸入確認字串)
            if (!shift)
                requestDelete()
            break

        case Qt.Key_T:
            // t:複製游標所在歌曲的歌名
            if (!shift)
                copySelectedField("title")
            break

        case Qt.Key_A:
            // a:複製演出者 / A:複製專輯
            copySelectedField(shift ? "album" : "artist")
            break

        case Qt.Key_Slash:
            // /:進入 SEARCH MODE
            mode = "search"
            break

        case Qt.Key_Escape:
            // esc:清空 filterText,游標移至播放中的歌曲
            filterText = ""
            selectedSongId = currentSongId
            break
        }
    }

    // ---- SEARCH MODE ----
    function handleSearchKey(event) {
        if ((event.modifiers & Qt.ControlModifier) && event.key === Qt.Key_V) {
            pasteProcess.running = true
            return
        }

        switch (event.key) {
        case Qt.Key_Escape:
            // esc:清空搜尋字串並回到 NORMAL MODE
            filterText = ""
            mode = "normal"
            break

        case Qt.Key_Return:
        case Qt.Key_Enter:
            // enter:保留搜尋字串並回到 NORMAL MODE
            mode = "normal"
            break

        case Qt.Key_Backspace:
            filterText = filterText.slice(0, -1)
            break

        default:
            // 可見字元 (>= 0x20) 附加至 filterText
            if (event.text && event.text.charCodeAt(0) >= 0x20)
                filterText += event.text
            break
        }
    }

    // ---- CONFIRM MODE ----
    // 依序輸入 confirmWord,輸入錯誤即取消;輸入完成後按 Enter 執行刪除。
    // 單獨的修飾鍵不計入輸入 (輸入大寫字母時會先收到 Shift)。
    function handleConfirmKey(event) {
        if (modifierKeys.indexOf(event.key) !== -1)
            return

        const isEnter = event.key === Qt.Key_Enter || event.key === Qt.Key_Return
        if (isEnter && statusTyped >= confirmWord.length) {
            executeDelete()
            return
        }

        if (event.text !== confirmWord[statusTyped]) {
            cancelDelete()
            return
        }

        statusTyped++
    }

    Window.Content {
        id: panelVariants

        widgetName: "musicPlayer"  // 與 registerKeyHandler / pushWindow 使用的名稱一致

        content: Item {
            Rectangle {
                id: playlist
                radius: 20
                objectName: "playlist"
                color: "transparent"
                visible: true

                clip: true

                // 固定 windowSize 列,不捲動。
                // 最後一列在搜尋模式、filterText 非空或 statusLabel 非空時為搜尋列,否則為一般歌曲列。
                Column {
                    id: playlistColumn

                    anchors.fill: parent
                    anchors.margins: 12

                    spacing: 0   // 列間距為 0,避免總高度超出容器

                    // 容器可容納的列數,取奇數 (最小 1),寫入 root.windowSize
                    readonly property int fitRows: {
                        const n = Math.floor(height / root.rowHeight)
                        return Math.max(1, n % 2 === 0 ? n - 1 : n)
                    }
                    onFitRowsChanged: root.windowSize = fitRows

                    Repeater {
                        // 整數 model:delegate 數量固定為 windowSize,內容變更時不重建
                        model: root.windowSize
                        delegate: Rectangle {
                            id: delegateItem
                            width: playlistColumn.width
                            height: root.rowHeight
                            radius: 20

                            // 此列對應的歌曲,空位為 null
                            readonly property var song: root.windowList[index] ?? null

                            readonly property bool isSearchBarSlot: index === (root.windowSize - 1) && (root.mode === "search" || root.filterText !== "" || root.statusLabel !== "")
                            readonly property bool isSelected: !isSearchBarSlot && index === root.centerIndex && song !== null
                            readonly property bool isPlaying: !isSearchBarSlot && song !== null && song.id === root.currentSongId

                            color: isSelected ? Utils.Colors.color15 : "transparent"

                            // ---- 標題 / 演出者寬度分配 ----
                            readonly property real rowMargin: 12
                            readonly property real minGap: 10 // 標題與演出者之間的最小間距
                            readonly property real availableRowWidth: Math.max(delegateItem.width - rowMargin * 2 - minGap, 0)
                            readonly property real titleNaturalWidth: titleText.implicitWidth
                            readonly property real artistNaturalWidth: artistText.implicitWidth

                            // 回傳 { title, artist } 的顯示寬度
                            readonly property var rowWidths: {
                                var avail = availableRowWidth
                                var tW = titleNaturalWidth
                                var aW = artistNaturalWidth

                                // 兩者皆放得下:不截斷
                                if (tW + aW <= avail) {
                                    return { title: tW, artist: aW }
                                }

                                var titleQuota = avail * 0.7
                                var artistQuota = avail * 0.3

                                // 僅標題過長:演出者維持原寬,標題取剩餘寬度
                                if (aW <= artistQuota) {
                                    return { title: Math.max(avail - aW, 0), artist: aW }
                                }
                                // 僅演出者過長:標題維持原寬,演出者取剩餘寬度
                                if (tW <= titleQuota) {
                                    return { title: tW, artist: Math.max(avail - tW, 0) }
                                }
                                // 兩者皆過長:標題 : 演出者 = 7 : 3
                                return { title: titleQuota, artist: artistQuota }
                            }

                            // 歌曲列:標題
                            Text {
                                id: titleText
                                visible: !delegateItem.isSearchBarSlot
                                anchors.left: parent.left
                                anchors.leftMargin: delegateItem.rowMargin
                                anchors.verticalCenter: parent.verticalCenter
                                width: delegateItem.rowWidths.title
                                text: delegateItem.song ? ((delegateItem.isPlaying ? "󰐊 " : "") + delegateItem.song.title) : ""
                                font.family: "DejaVu Sans Mono"
                                font.pixelSize: 20
                                font.bold: delegateItem.isPlaying
                                color: delegateItem.isSelected ? Utils.Colors.color0 : Utils.Colors.color15
                                elide: Text.ElideRight
                            }

                            // 歌曲列:演出者
                            Text {
                                id: artistText
                                visible: !delegateItem.isSearchBarSlot
                                anchors.right: parent.right
                                anchors.rightMargin: delegateItem.rowMargin
                                anchors.verticalCenter: parent.verticalCenter
                                width: delegateItem.rowWidths.artist
                                text: delegateItem.song ? delegateItem.song.artist : ""
                                font.family: "DejaVu Sans Mono"
                                font.pixelSize: 20
                                color: delegateItem.isSelected ? Utils.Colors.color0 : Utils.Colors.color15
                                horizontalAlignment: Text.AlignRight
                                elide: Text.ElideRight
                            }

                            // 搜尋列:搜尋字串 (左側)
                            Text {
                                visible: delegateItem.isSearchBarSlot && (root.mode === "search" || root.filterText !== "")
                                anchors.left: parent.left
                                anchors.leftMargin: 16
                                anchors.verticalCenter: parent.verticalCenter
                                text: (root.mode === "search" ? "/ " : "Search: ") + root.filterText
                                + (root.mode === "search" ? "▏" : "")
                                font.family: "DejaVu Sans Mono"
                                font.pixelSize: 20
                                color: Utils.Colors.color15
                            }

                            // 搜尋列:狀態區 (右側)。
                            // statusLabel 為 color15;statusTarget 的字元未輸入時為 color1,已輸入時為 color15。
                            Row {
                                visible: delegateItem.isSearchBarSlot && root.statusLabel !== ""
                                anchors.right: parent.right
                                anchors.rightMargin: 16
                                anchors.verticalCenter: parent.verticalCenter

                                Text {
                                    text: root.statusLabel
                                    font.family: "DejaVu Sans Mono"
                                    font.pixelSize: 20
                                    color: Utils.Colors.color15
                                }

                                Repeater {
                                    model: root.statusTarget.length

                                    Text {
                                        text: root.statusTarget[index]
                                        font.family: "DejaVu Sans Mono"
                                        font.pixelSize: 20
                                        color: index < root.statusTyped ? Utils.Colors.color15 : Utils.Colors.color1
                                    }
                                }
                            }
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
            Rectangle {
                id: cover
                objectName: "cover"
                color: "transparent"
                visible: true

                ClippingRectangle {
                    anchors.fill: parent
                    anchors.margins: 2
                    radius: 20
                    color: "transparent"
                    visible: true

                    Image {
                        anchors.fill: parent

                        source: currentSong ? `/home/niiixkz/Music/${currentSong.file.split("/")[0]}/cover.avif` : ""
                        asynchronous: true
                        sourceSize.width: parent.width
                        sourceSize.height: parent.height

                        fillMode: Image.PreserveAspectFit
                        horizontalAlignment: Image.AlignHCenter
                        verticalAlignment: Image.AlignVCenter

                        smooth: true
                        antialiasing: true
                    }

                    Behavior on opacity {
                        NumberAnimation {
                            duration: 250
                            easing.type: Easing.OutQuint
                        }
                    }
                }
            }
            Rectangle {
                id: nixVisualizer
                radius: 20
                objectName: "nixVisualizer"
                color: "transparent"
                visible: true

                // 每個 bar 寬 4 px,高度取自 root.audioData[index]
                Row {
                    anchors.fill: parent
                    anchors.margins: 20
                    anchors.centerIn: parent

                    Repeater {
                        model: root.barCount

                        Rectangle {
                            width: 4
                            height: root.audioData[index] ?? 0
                            color: Utils.Colors.color15
                            anchors.bottom: parent.bottom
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
            Rectangle {
                id: playback
                radius: 20
                objectName: "playback"
                color: "transparent"
                visible: true

                readonly property real progress: root.durationTime > 0
                ? root.elapsedTime / root.durationTime
                : 0

                function formatTime(sec) {
                    const s = Math.max(0, Math.floor(sec))
                    const m = Math.floor(s / 60)
                    const r = s % 60
                    return m + ":" + (r < 10 ? "0" : "") + r
                }

                Column {
                    anchors.fill: parent
                    anchors.margins: 20
                    anchors.leftMargin: 20
                    anchors.rightMargin: 20

                    spacing: 8

                    // 第 1 行:標題 (超出寬度時跑馬燈)
                    Item {
                        id: titleMarquee
                        width: parent.width
                        height: titleFontMetrics.height + 4
                        clip: true

                        property string fullText: root.currentSong ? root.currentSong.title : ""
                        readonly property string separator: "   ‧   "  // 跑馬燈首尾相接處的分隔字串
                        property bool needsScroll: titleMeasure.implicitWidth > width
                        property int charIndex: 0

                        onFullTextChanged: charIndex = 0   // 文字變更時重置捲動位置

                        FontMetrics {
                            id: titleFontMetrics
                            font.family: "DejaVu Sans Mono"
                            font.pixelSize: 22
                            font.bold: true
                        }

                        // 不顯示,僅用於量測單份文字寬度 (needsScroll)
                        Text {
                            id: titleMeasure
                            visible: false
                            text: titleMarquee.fullText
                            font: titleFontMetrics.font
                        }

                        Text {
                            id: titleDisplay
                            text: titleMarquee.needsScroll
                            ? (titleMarquee.fullText + titleMarquee.separator + titleMarquee.fullText)
                            : titleMarquee.fullText
                            font: titleFontMetrics.font
                            color: Utils.Colors.color15
                            x: titleMarquee.needsScroll
                            ? -titleMarquee.charIndex * titleFontMetrics.averageCharacterWidth
                            : (titleMarquee.width - titleMeasure.implicitWidth) / 2
                        }

                        // 每秒前進一個字元寬度,走完 fullText + separator 後歸零
                        Timer {
                            interval: 1000
                            running: titleMarquee.needsScroll
                            repeat: true
                            onTriggered: {
                                titleMarquee.charIndex++
                                if (titleMarquee.charIndex >= titleMarquee.fullText.length + titleMarquee.separator.length)
                                titleMarquee.charIndex = 0
                            }
                        }
                    }

                    // 第 2 行:artist | albumartist | album (超出寬度時跑馬燈)
                    Item {
                        id: infoMarquee
                        width: parent.width
                        height: infoFontMetrics.height + 4
                        clip: true

                        property string fullText: root.currentSong
                        ? (root.currentSong.artist + "  |  "  + (root.currentSong.albumartist == "" ? "" : `${root.currentSong.albumartist}  |  `) + root.currentSong.album)
                        : ""
                        readonly property string separator: "   ‧   "
                        property bool needsScroll: infoMeasure.implicitWidth > width
                        property int charIndex: 0

                        onFullTextChanged: charIndex = 0

                        FontMetrics {
                            id: infoFontMetrics
                            font.family: "DejaVu Sans Mono"
                            font.pixelSize: 16
                        }

                        Text {
                            id: infoMeasure
                            visible: false
                            text: infoMarquee.fullText
                            font: infoFontMetrics.font
                        }

                        Text {
                            id: infoDisplay
                            text: infoMarquee.needsScroll
                            ? (infoMarquee.fullText + infoMarquee.separator + infoMarquee.fullText)
                            : infoMarquee.fullText
                            font: infoFontMetrics.font
                            color: Utils.Colors.color15
                            x: infoMarquee.needsScroll
                            ? -infoMarquee.charIndex * infoFontMetrics.averageCharacterWidth
                            : (infoMarquee.width - infoMeasure.implicitWidth) / 2
                        }

                        // 每秒前進一個字元寬度,走完 fullText + separator 後歸零
                        Timer {
                            interval: 1000
                            running: infoMarquee.needsScroll
                            repeat: true
                            onTriggered: {
                                infoMarquee.charIndex++
                                if (infoMarquee.charIndex >= infoMarquee.fullText.length + infoMarquee.separator.length)
                                infoMarquee.charIndex = 0
                            }
                        }
                    }

                    // 第 3 行:進度條
                    Rectangle {
                        width: parent.width
                        height: 6
                        radius: 3
                        color: Utils.Colors.color1
                        clip: true
                        Rectangle {
                            height: parent.height
                            radius: 3
                            width: parent.width * Math.min(1, Math.max(0, playback.progress))
                            color: Utils.Colors.color15
                            Behavior on width {
                                NumberAnimation { duration: 200; easing.type: Easing.OutQuad }
                            }
                        }
                    }

                    // 第 4 行:已播放時間 / 歌曲時長
                    Item {
                        width: parent.width
                        height: 24
                        Text {
                            anchors.left: parent.left
                            anchors.verticalCenter: parent.verticalCenter
                            text: playback.formatTime(root.elapsedTime)
                            font.family: "DejaVu Sans Mono"
                            font.pixelSize: 20
                            color: Utils.Colors.color15
                        }
                        Text {
                            anchors.right: parent.right
                            anchors.verticalCenter: parent.verticalCenter
                            text: playback.formatTime(root.durationTime)
                            font.family: "DejaVu Sans Mono"
                            font.pixelSize: 20
                            color: Utils.Colors.color15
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

    IpcHandler {
        target: `musicPlayer`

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

            if(Window.Backend.isOpen("musicPlayer", targetPanel.screenName)) {
                Window.Backend.popWindow("musicPlayer")
                // SIGUSR2:視窗關閉時送出
                nixVisualizerProcess.signal(12)
                return
            }

            // SIGUSR1:視窗開啟時送出
            nixVisualizerProcess.signal(10)
            Window.Backend.pushWindow({
                    "screenName": targetPanel.screenName,
                    "name": "musicPlayer",
                    "keyboard": true,
                    "regions": {
                        "playlist": [0, 1310, 890, 0],
                        "cover": [2, 560, 560, 0],
                        "playback": [5, 1880, 140, 0],
                        "nixVisualizer": [3, 560, 320, 210]
                    },
                    "callback": targetPanel.callback
            })
        }
    }
}
