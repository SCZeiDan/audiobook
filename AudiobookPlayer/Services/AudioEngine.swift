import Foundation
import AVFoundation
import MediaPlayer
import Combine
import UIKit

/// 播放内核。单例，供 UI、App Intents、锁屏控制共用。
@MainActor
final class AudioEngine: NSObject, ObservableObject {
    static let shared = AudioEngine()

    @Published private(set) var currentBook: Audiobook?
    @Published private(set) var isPlaying = false
    @Published private(set) var rate: Float = 1.0

    /// 播放位置和总时长放在独立对象里。
    /// 它们每 0.25 秒变一次，如果留在这里，所有订阅 `engine` 的视图（包括 1500 行的
    /// 书库列表）都会被拖着重算 body —— 这就是「一播放就卡」的根因。
    let clock: PlaybackClock

    /// 只读转发，老代码 `engine.currentTime` 照常能用
    var currentTime: Double { clock.currentTime }
    var duration: Double { clock.duration }
    /// 播放失败等需要告诉用户的错误，UI 弹完记得清空
    @Published var lastError: String?

    private var player: AVAudioPlayer?
    private var ticker: Timer?
    private var tickCounter = 0
    private var isHandlingFinish = false
    private var pendingPause: DispatchWorkItem?
    private var interruptionObserver: NSObjectProtocol?
    /// 连续多少次 tick 发现「显示在播但播放器停了」
    private var stallCount = 0
    /// 上次 tick 看到的播放位置。用来识别「player 说在播、但时间不走」的假播放
    private var lastObservedTime: Double?
    private var progressStallCount = 0
    private var recoveryCount = 0

    // MARK: - 淡入淡出

    /// 播放开始 / 暂停 / 换集时的音量渐变时长。
    /// 50ms：刚好抹掉波形硬切的那声「咔哒」，又短到听不出「渐入」的拖沓。
    /// 想更柔和就把这里调大（0.15 左右能明显感到渐入），想更干脆调到 0.02。
    static let fadeDuration: Double = 0.05

    private override init() {
        clock = PlaybackClock()
        super.init()
        rate = AudioEngine.storedRate
        configureSession()
        registerRemoteCommands()
        observeInterruptions()
        loadPersistedQueue()
    }

    // MARK: - 音频会话（后台 + 锁屏）

    private func configureSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            // .spokenAudio 让系统对人声做优化，有声书场景更合适
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
        } catch {
            print("[AudioEngine] session category error: \(error)")
        }
    }

    /// 后台被 AppIntent / Siri 唤醒时的前置动作。
    /// 冷启动路径上 `init` 里那次 setCategory 可能在没有 UI 场景时失败，
    /// 所以这里重新设一次类别再激活，返回是否真的激活成功。
    @discardableResult
    func prepareForBackgroundStart() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category != .playback || session.mode != .spokenAudio {
                try session.setCategory(.playback, mode: .spokenAudio, options: [])
            }
        } catch {
            print("[AudioEngine] session category error: \(error)")
        }
        do {
            try session.setActive(true)
            return true
        } catch {
            print("[AudioEngine] session activate error: \(error)")
            return false
        }
    }

    /// 真正让播放器出声。
    ///
    /// 必须看 `play()` 的返回值：后台（快捷指令 / Siri）拉起时它有可能返回 false。
    /// 旧写法忽略返回值、直接把 isPlaying 置 true，于是界面显示在播放、
    /// 实际进度条不动也没有声音 —— 就是那个「定时在跑但没声」的现象。
    /// 这里失败会重新激活会话、重新 prepare 再试一次；仍失败就把状态退回，
    /// 让界面和真实情况一致，而不是假装在播。
    @discardableResult
    private func startPlayback(_ player: AVAudioPlayer) -> Bool {
        // 必须先确认音频会话真的激活了。后台（Siri / 快捷指令）拉起时
        // setActive 可能失败；这时 play() 仍可能返回 true，但系统不出声、
        // 进度也不走 —— 旧写法正好制造了「界面在播、没声、定时还在跑」的假象。
        guard prepareForBackgroundStart() else {
            isPlaying = false
            lastError = "没能激活音频会话，暂时播不了。请打开雅拉马喜点一下播放键重试。"
            return false
        }

        player.enableRate = true
        player.rate = rate
        player.prepareToPlay()
        player.volume = 0
        if player.play() {
            fadeIn(player)
            resetStallTracking(for: player)
            return true
        }

        _ = prepareForBackgroundStart()
        player.prepareToPlay()
        if player.play() {
            fadeIn(player)
            resetStallTracking(for: player)
            return true
        }

        isPlaying = false
        lastError = "音频没能开始播放（后台启动时偶发）。打开雅拉马喜点一下播放键即可。"
        return false
    }

    private func resetStallTracking(for player: AVAudioPlayer) {
        lastObservedTime = player.currentTime
        progressStallCount = 0
        recoveryCount = 0
    }

    /// 重新激活会话并把播放器从当前位置拉起来。
    @discardableResult
    private func restartPlayer(_ player: AVAudioPlayer) -> Bool {
        guard prepareForBackgroundStart() else { return false }
        player.pause()
        player.enableRate = true
        player.rate = rate
        player.prepareToPlay()
        player.volume = 0
        guard player.play() else { return false }
        fadeIn(player)
        isPlaying = true
        lastObservedTime = player.currentTime
        progressStallCount = 0
        return true
    }

    @discardableResult
    private func recoverPlayback(_ player: AVAudioPlayer) -> Bool {
        guard restartPlayer(player) else {
            markPlaybackFailed("播放中断了，回到 App 点一下播放键继续。")
            return false
        }
        if ticker == nil { startTicker() }
        return true
    }

    private func markPlaybackFailed(_ message: String) {
        isPlaying = false
        lastError = message
        stopTicker()
        SleepTimer.shared.cancel()
        updateNowPlaying()
    }

    /// 给 App Intent 用：确认进度真的在走，而不是 `play()` 返回了 true 就算数。
    /// 后台被 Siri / 快捷指令唤醒时，先等一小段看进度是否推进；
    /// 不推进就重新激活会话再试一次，仍不行就把状态退回并返回 false。
    @discardableResult
    func startPlaybackAndVerify() async -> Bool {
        if !isPlaying {
            guard resume() else { return false }
        }
        guard isPlaying, let player = self.player else { return false }

        if player.isPlaying {
            if await waitForProgress(of: player, timeout: 0.9) {
                return true
            }
        }

        let current = player.currentTime
        if restartPlayer(player) {
            player.currentTime = current
            if await waitForProgress(of: player, timeout: 0.9) {
                return true
            }
        }

        markPlaybackFailed("后台启动后播放没有真正开始。打开雅拉马喜点一下播放键即可。")
        return false
    }

    private func waitForProgress(of player: AVAudioPlayer, timeout: TimeInterval) async -> Bool {
        let baseline = player.currentTime
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard isPlaying, let current = self.player, current.isPlaying else { return false }
            if abs(current.currentTime - baseline) > 0.03 { return true }
            if current.currentTime < baseline - 0.5 { return true } // 已自动切到下一集
        }
        return false
    }

    /// 50ms 淡入。极短的 fade 在刚 play 的那一下偶尔不推进，
    /// 0.15 秒后再兜一次，避免音量停在 0 上「假装在播」。
    private func fadeIn(_ player: AVAudioPlayer) {
        player.setVolume(1, fadeDuration: AudioEngine.fadeDuration)
        DispatchQueue.main.asyncAfter(deadline: .now() + AudioEngine.fadeDuration + 0.1) { [weak player] in
            guard let player = player, player.isPlaying else { return }
            if player.volume < 0.99 {
                player.volume = 1
            }
        }
    }

    /// 来电、其他 App 抢音频时保住进度，恢复后自动续播
    private func observeInterruptions() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let info = note.userInfo
            let typeRaw = (info?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
            let optionRaw = (info?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
            Task { @MainActor in
                self?.handleInterruption(typeRaw: typeRaw, optionRaw: optionRaw)
            }
        }
    }

    private func handleInterruption(typeRaw: UInt, optionRaw: UInt) {
        guard let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        switch type {
        case .began:
            if isPlaying { pause() }
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: optionRaw)
            if options.contains(.shouldResume), currentBook != nil {
                resume()
            }
        @unknown default:
            break
        }
    }

    // MARK: - 播放控制

    func play(_ book: Audiobook, from position: Double? = nil) {
        // 手动点单本 = 离开歌单连播
        clearQueue()
        playTrack(book, from: position)
    }

    /// 不清空连播队列的底层播放，供歌单连播使用
    @discardableResult
    private func playTrack(_ book: Audiobook, from position: Double? = nil) -> Bool {
        cancelPendingPause()
        lastError = nil

        let url = LibraryStore.shared.fileURL(for: book)
        guard FileManager.default.fileExists(atPath: url.path) else {
            lastError = "《\(book.title)》的音频文件不见了，重新导入一次就好。"
            return false
        }

        let isSameBook = currentBook?.id == book.id
        if !isSameBook || player == nil {
            // 换集时先让旧的一集淡出 50ms 再停，否则波形硬切会「咔」一声
            if let old = player, old.isPlaying {
                old.setVolume(0, fadeDuration: AudioEngine.fadeDuration)
                DispatchQueue.main.asyncAfter(deadline: .now() + AudioEngine.fadeDuration + 0.01) {
                    old.stop()
                }
            }
            stopTicker()
            player = nil
            do {
                let fresh = try AVAudioPlayer(contentsOf: url)
                fresh.delegate = self
                fresh.enableRate = true
                fresh.volume = 0          // 淡入起点
                fresh.prepareToPlay()
                player = fresh
            } catch {
                lastError = "《\(book.title)》播放失败：\(error.localizedDescription)"
                return false
            }
        }

        guard let player = self.player else { return false }

        let start = position ?? AudioEngine.resumePosition(book: book, duration: player.duration)
        // position 可能是 0（「从头播放」）。旧写法 `if start > 0` 会把这个请求整个忽略，
        // 表现就是播放页左上角的重播按钮点了没反应。
        player.currentTime = min(max(0, start), max(0, player.duration - 0.2))

        currentBook = book
        clock.reset(time: player.currentTime, duration: player.duration)

        player.volume = 0
        player.enableRate = true
        player.rate = rate
        guard startPlayback(player) else { return false }
        isPlaying = true

        startTicker()
        updateNowPlaying()
        syncDurationIfNeeded(book: book, actual: player.duration)
        return true
    }

    /// 导入后 / 想重头听：忽略历史进度，直接从片头之后开始（保留当前连播队列）
    func startFresh(_ book: Audiobook) {
        playTrack(book, from: max(0, book.skipIntro))
    }

    func pause() {
        guard let player = self.player else {
            isPlaying = false
            stopTicker()
            persistProgress()
            updateNowPlaying()
            return
        }

        // 先淡出再停：50ms 内音量降到 0，真正的 pause 放在淡出之后，
        // 这样既没有爆音，UI 也是立刻响应（isPlaying 马上置 false）。
        // 淡出期间又按了播放的话，resume() 的 cancelPendingPause() 会撤掉这次暂停，
        // 音量从当前位置平滑升回 1，不会闪一下。
        if player.isPlaying {
            player.setVolume(0, fadeDuration: AudioEngine.fadeDuration)
        }
        isPlaying = false
        stopTicker()
        persistProgress()
        updateNowPlaying()

        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.player?.pause()
            }
        }
        pendingPause = work
        DispatchQueue.main.asyncAfter(deadline: .now() + AudioEngine.fadeDuration + 0.01, execute: work)
    }

    @discardableResult
    func resume() -> Bool {
        cancelPendingPause()
        guard let book = currentBook else {
            // 冷启动时用 playTrack 而不是 play()：play() 会 clearQueue()，
            // 把快捷指令唤起时刚恢复的播放列表清掉
            if let first = LibraryStore.shared.books.first {
                return playTrack(first)
            } else {
                lastError = "书库还没加载出来，稍等一下再点播放。"
                return false
            }
        }
        guard let player = self.player else {
            return playTrack(book, from: book.lastPosition)
        }
        player.enableRate = true
        player.rate = rate
        guard startPlayback(player) else { return false }
        isPlaying = true
        startTicker()
        updateNowPlaying()
        return true
    }

    func toggle() {
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    func stop() {
        cancelPendingPause()
        player?.stop()
        player = nil
        isPlaying = false
        clock.reset(time: 0, duration: 0)
        currentBook = nil
        stopTicker()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func seek(to time: Double) {
        guard let player = self.player else { return }
        let upper = max(0, player.duration - 0.25)
        let clamped = min(max(0, time), upper)
        player.currentTime = clamped
        clock.reset(time: clamped, duration: player.duration)
        persistProgress()
        updateNowPlaying()
    }

    func skip(by delta: Double) {
        guard let player = self.player else { return }
        seek(to: player.currentTime + delta)
    }

    func setRate(_ value: Float) {
        let clamped = min(max(value, 0.5), 2.5)
        rate = clamped
        AudioEngine.storedRate = clamped
        player?.enableRate = true
        if isPlaying {
            player?.rate = clamped
        }
        updateNowPlaying()
    }

    /// 定时到点时用：3 秒音量渐弱再暂停，避免突然静音吓一跳
    func fadeOutAndPause(fadeDuration: Double = 3.0) {
        guard let player = self.player, player.isPlaying else {
            pause()
            return
        }
        cancelPendingPause()
        player.setVolume(0, fadeDuration: fadeDuration)

        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                // 音量已经是 0，pause() 内部再淡出一次也无害；不要把音量拨回 1，
                // 否则下次 resume 又会从满音量起播，淡入就白做了
                self?.pause()
            }
        }
        pendingPause = work
        DispatchQueue.main.asyncAfter(deadline: .now() + fadeDuration + 0.1, execute: work)
    }

    private func cancelPendingPause() {
        pendingPause?.cancel()
        pendingPause = nil
    }

    // MARK: - 队列

    /// 当前连播队列（来自歌单）；为空时按书库顺序播放
    @Published private(set) var queue: [UUID] = [] {
        didSet { persistQueue() }
    }
    /// 正在连播的歌单名，用于界面提示
    @Published private(set) var queueName: String? {
        didSet { persistQueue() }
    }

    private static let queueIDsKey = "engine.queueIDs"
    private static let queueNameKey = "engine.queueName"

    /// 队列要跨冷启动保留，否则「继续播放」会掉回书库顺序
    private func persistQueue() {
        let defaults = UserDefaults.standard
        if queue.isEmpty {
            defaults.removeObject(forKey: AudioEngine.queueIDsKey)
        } else {
            defaults.set(queue.map { $0.uuidString }, forKey: AudioEngine.queueIDsKey)
        }
        if let name = queueName {
            defaults.set(name, forKey: AudioEngine.queueNameKey)
        } else {
            defaults.removeObject(forKey: AudioEngine.queueNameKey)
        }
    }

    private func loadPersistedQueue() {
        let defaults = UserDefaults.standard
        if let raw = defaults.stringArray(forKey: AudioEngine.queueIDsKey), !raw.isEmpty {
            queue = raw.compactMap { UUID(uuidString: $0) }
        }
        queueName = defaults.string(forKey: AudioEngine.queueNameKey)
    }

    func clearQueue() {
        if !queue.isEmpty { queue = [] }
        if queueName != nil { queueName = nil }
    }

    /// 从歌单开始连播：优先从还没听完的那本开始
    func playPlaylist(_ playlist: Playlist) {
        let list = LibraryStore.shared.books(in: playlist)
        guard !list.isEmpty else {
            lastError = "「\(playlist.name)」里还没有音频。"
            return
        }
        let start = list.first(where: { !$0.isFinished }) ?? list[0]
        queue = list.map { $0.id }
        queueName = playlist.name
        playTrack(start)
    }

    /// 连播顺序：有队列走队列，否则走书库
    private var orderedBooks: [Audiobook] {
        if !queue.isEmpty {
            let store = LibraryStore.shared
            let list = queue.compactMap { store.book(id: $0) }
            if !list.isEmpty { return list }
        }
        return LibraryStore.shared.books
    }

    /// 播放列表界面用：有队列走队列，没有队列就是书库全部（与自动连播顺序一致）
    var queueBooks: [Audiobook] { orderedBooks }

    /// 在播放列表里点某一集：沿用当前队列，从这一集开始播
    func playFromQueue(_ book: Audiobook) {
        if currentBook?.id == book.id {
            if !isPlaying { resume() }
            return
        }
        playTrack(book)
    }

    func playNext() {
        let books = orderedBooks
        guard let current = currentBook,
              let index = books.firstIndex(where: { $0.id == current.id }) else { return }
        guard index + 1 < books.count else {
            pause()
            return
        }
        playTrack(books[index + 1])
    }

    /// 返回上一集。
    /// 旧实现有个「播过 3 秒就先回本集开头」的分支，等于把按钮变成了第二颗回退键 ——
    /// 一本 40 分钟的书永远播过 3 秒，所以这个按钮再也切不到上一集。
    /// 回退有专门的 gobackward.15 按钮负责，这里只做一件事：切上一集。
    func playPrevious() {
        let books = orderedBooks
        guard let current = currentBook,
              let index = books.firstIndex(where: { $0.id == current.id }) else { return }
        if index > 0 {
            playTrack(books[index - 1])
        } else {
            // 已经是第一集：回本集开头（跳片头），别让按钮白点
            seek(to: max(0, current.skipIntro))
        }
    }

    // MARK: - 冷启动恢复

    /// App 启动后把「上次听的那本」装进播放器（不自动出声），迷你播放条立刻可用
    func restoreLastSession() {
        guard currentBook == nil, player == nil else { return }
        let books = LibraryStore.shared.books
        guard !books.isEmpty else { return }
        let latest = books.max { a, b in
            (a.lastPlayedAt ?? .distantPast) < (b.lastPlayedAt ?? .distantPast)
        }
        guard let book = latest else { return }
        prepare(book)
    }

    private func prepare(_ book: Audiobook) {
        let url = LibraryStore.shared.fileURL(for: book)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let fresh = try AVAudioPlayer(contentsOf: url)
            fresh.delegate = self
            fresh.enableRate = true
            fresh.prepareToPlay()
            player = fresh
            currentBook = book
            let position = AudioEngine.resumePosition(book: book, duration: fresh.duration)
            fresh.currentTime = min(position, max(0, fresh.duration - 1))
            clock.reset(time: fresh.currentTime, duration: fresh.duration)
            isPlaying = false
            updateNowPlaying()
        } catch {
            // 启动阶段静默失败，别一开 App 就弹窗
            print("[AudioEngine] restore error: \(error)")
        }
    }

    // MARK: - 片头片尾 / 计时

    private static func resumePosition(book: Audiobook, duration: Double) -> Double {
        // 防御：片头设得比整本书还长（比如 600 秒片头配 5 分钟的短音频），
        // 起点会被推到末尾、立刻触发片尾跳集，看着就像「一开播就跳」。片头最多吃一半。
        let introCap = duration > 0 ? duration * 0.5 : Double.greatestFiniteMagnitude
        let intro = min(max(0, book.skipIntro), introCap)
        let outroCap = duration > 0 ? duration * 0.5 : 0
        let outro = min(max(0, book.skipOutro), outroCap)

        var pos = max(book.lastPosition, intro)
        // 上次停在尾部（≈已被片尾逻辑吃掉），从片头重新开始
        if duration > 0, pos >= duration - outro - 0.5 {
            pos = intro
        }
        return pos
    }

    private func startTicker() {
        stopTicker()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    private func tick() {
        guard let player = self.player, let book = currentBook else { return }

        // 自愈：界面显示在播，但播放器其实没走（后台被快捷指令拉起时见过）。
        // 连续 3 次（0.75 秒）都这样，就重新激活会话再拉一次；
        // 还是不行就把状态退回 false，避免出现「显示在播、进度不动、没有声音」的假播放。
        if isPlaying && !player.isPlaying {
            stallCount += 1
            if stallCount >= 3 {
                stallCount = 0
                if !recoverPlayback(player) { return }
            }
        } else {
            stallCount = 0
        }

        // 另一种假播放：player.isPlaying 是 true，但 currentTime 不动。
        // 连续 4 个 tick（约 1 秒）位置不变就重拉；重试 2 次仍不动则退回停止状态。
        if isPlaying {
            if let last = lastObservedTime, abs(player.currentTime - last) < 0.02 {
                progressStallCount += 1
                if progressStallCount >= 4 {
                    progressStallCount = 0
                    if recoveryCount < 2 {
                        recoveryCount += 1
                        if !recoverPlayback(player) { return }
                    } else {
                        markPlaybackFailed("播放没有真正开始（进度不动）。回到 App 点一下播放键即可。")
                        return
                    }
                }
            } else {
                lastObservedTime = player.currentTime
                progressStallCount = 0
                recoveryCount = 0
            }
        }

        // 只喂给时钟对象，不碰 engine 自己的 @Published，列表不会跟着重算
        clock.ticking(time: player.currentTime, duration: player.duration)

        // 片尾跳过：剩余时长 <= skipOutro 时直接结算。
        // 同样要防误设：片尾值不超过总时长的一半，且至少播过半秒，
        // 否则一本 5 分钟的短音频配上 600 秒片尾会「一开播就跳下一集」。
        let outroCap = player.duration > 0 ? player.duration * 0.5 : 0
        let outro = min(max(0, book.skipOutro), outroCap)
        if outro > 0, player.currentTime > 0.5, player.duration - player.currentTime <= outro {
            handleFinish(autoAdvance: true)
            return
        }

        tickCounter += 1
        // 锁屏进度条每 5 秒对齐一次（只写字典，很便宜）
        if tickCounter % 20 == 0 {
            updateNowPlaying()
        }
        // 落盘每 30 秒一次：够防丢进度，又不会让 1500 条的 JSON 编码反复打扰主线程
        if tickCounter >= 120 {
            tickCounter = 0
            persistProgress(notifyUI: false)
        }
    }

    private func handleFinish(autoAdvance: Bool) {
        guard !isHandlingFinish else { return }
        isHandlingFinish = true
        defer { isHandlingFinish = false }

        cancelPendingPause()
        let finishedDuration = player?.duration ?? duration

        if var book = currentBook {
            book.duration = finishedDuration
            book.lastPosition = 0
            book.lastPlayedAt = Date()
            LibraryStore.shared.update(book)
            currentBook = book
        }

        stopTicker()
        isPlaying = false

        // 「本章结束后停止」
        if SleepTimer.shared.stopAtEndOfTrack {
            SleepTimer.shared.cancel()
            clock.reset(time: finishedDuration, duration: finishedDuration)
            updateNowPlaying()
            return
        }

        if autoAdvance {
            playNext()
        } else {
            clock.reset(time: finishedDuration, duration: finishedDuration)
            updateNowPlaying()
        }
    }

    /// 片头片尾或标题在外部被改动后，把内存里的 currentBook 同步成最新
    func refreshCurrentBookFromStore() {
        guard let current = currentBook,
              let latest = LibraryStore.shared.books.first(where: { $0.id == current.id }) else { return }
        currentBook = latest
    }

    func persistProgress(notifyUI: Bool = true) {
        guard let player = self.player, var book = currentBook else { return }
        book.lastPosition = player.currentTime
        book.lastPlayedAt = Date()
        if book.duration <= 0 {
            book.duration = player.duration
        }
        LibraryStore.shared.recordProgress(book, notifyUI: notifyUI)
        if notifyUI {
            currentBook = book
        }
    }

    /// 索引里的时长和真实时长对不上（导入时读失败过）就修正
    private func syncDurationIfNeeded(book: Audiobook, actual: Double) {
        guard actual > 0, abs(book.duration - actual) > 1 else { return }
        var copy = book
        copy.duration = actual
        LibraryStore.shared.update(copy)
        currentBook = copy
    }

    // MARK: - 倍速持久化

    private static let rateKey = "audiobook.playbackRate"

    private static var storedRate: Float {
        get {
            let value = UserDefaults.standard.float(forKey: rateKey)
            return value > 0 ? value : 1.0
        }
        set {
            UserDefaults.standard.set(newValue, forKey: rateKey)
        }
    }
}

// MARK: - AVAudioPlayerDelegate

extension AudioEngine: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.handleFinish(autoAdvance: true)
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            self.lastError = "解码失败，这个文件可能损坏了。"
            self.pause()
        }
    }
}

// MARK: - 锁屏 / 耳机线控 / 车机

extension AudioEngine {
    func registerRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.toggle() }
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.playNext() }
            return .success
        }

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.playPrevious() }
            return .success
        }

        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(by: 15) }
            return .success
        }

        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(by: -15) }
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in self?.seek(to: positionEvent.positionTime) }
            return .success
        }
    }

    func updateNowPlaying() {
        guard let book = currentBook else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: book.title,
            MPMediaItemPropertyArtist: "有声书",
            MPMediaItemPropertyAlbumTitle: "本地书库",
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue
        ]

        if let artwork = artwork(for: book) {
            info[MPMediaItemPropertyArtwork] = artwork
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// 有内嵌封面就用封面，没有就退回 App 图标。锁屏图不需要 1200px，降到 600px 省内存
    private func artwork(for book: Audiobook) -> MPMediaItemArtwork? {
        if let name = book.coverFileName,
           let image = CoverService.thumbnail(
                named: name,
                directory: LibraryStore.shared.coverDirectory,
                maxPixel: 600
           ) {
            return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        if let icon = UIImage(named: "AppIcon") {
            return MPMediaItemArtwork(boundsSize: icon.size) { _ in icon }
        }
        return nil
    }
}
