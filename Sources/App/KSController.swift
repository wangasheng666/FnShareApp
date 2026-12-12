import Foundation
import SwiftUI
import UIKit
import MobileVLCKit
import QuartzCore
import Metal
import AVFoundation

// MARK: - 画面宿主

final class KSPlayerHostView: UIView {
    override func layoutSubviews() {
        super.layoutSubviews()
        for sub in subviews { sub.frame = bounds }
        for l in (layer.sublayers ?? []) where l is AVPlayerLayer { l.frame = bounds }
    }
}

struct KSVideoView: UIViewRepresentable {
    let controller: KSController
    func makeUIView(context: Context) -> KSPlayerHostView {
        let v = KSPlayerHostView()
        v.backgroundColor = .black
        v.clipsToBounds = true
        controller.attach(to: v)
        return v
    }
    func updateUIView(_ uiView: KSPlayerHostView, context: Context) {
        controller.attach(to: uiView)
    }
}

// MARK: - 播放控制层（VLC 内核）

/// KSPlayer 那条路走不通：打出来的包里它依赖的 Libav* 是 33KB 的空壳框架，
/// 运行时 avformat 调用会被 VLCKit 里另一份 FFmpeg 顶替，ABI 对不上，任何地址都打不开。
/// 所以最终回到 MobileVLCKit（包里自带完整 FFmpeg + smb2 + http），并把历史坑全修掉。
@MainActor
final class KSController: NSObject, ObservableObject {
    let player = VLCMediaPlayer()

    @Published var isPlaying = false
    @Published var position: Double = 0
    @Published var buffered: Double = 0
    @Published var currentText = "00:00"
    @Published var totalText = "00:00"
    @Published var stateText = "准备中"
    @Published var finished = false
    @Published var errorText: String?
    @Published var subtitleText = ""
    @Published var trackToken = 0
    /// 已经缓存到手机的时间区间（给进度条画浅灰）：只增不减，跳转/拖动都不动它
    @Published var cachedRanges: [ClosedRange<Double>] = []
    /// 由当前片源提供「本机已缓存区间」；原画档读字节缓存，转码档读分片缓存
    var cacheRangesProvider: (() -> [ClosedRange<Double>])?
    private var cacheTicker: DispatchSourceTimer?
    private var logTicker: DispatchSourceTimer?

    var isUserSeeking = false

    /// 跳转保护：SMB 随机定位偶尔失败时播放器会从头读，进度看上去“跳回 0”
    /// 这里在跳转后的 2.5s 内忽略「比目标位置明显靠前」的进度回调，并把真实跳转用毫秒时间重下
    private var seekGuardUntil: CFTimeInterval = 0
    private var seekTargetPos: Double = 0

    /// 切档 / 续播用的「绝对秒」定位：片源还没就绪时先记下来，每 0.6 秒重试，直到真的落位
    private var pendingSeekSeconds: Double = 0
    private var pendingSeekTries: Int = 0
    /// 上一次「位置真的往前走」的时刻：VLC 在 SMB 上会反复报 buffering，用它压住状态文字
    private var lastAdvanceAt: CFTimeInterval = 0
    /// 转码档位置：不信播放器时间轴的绝对值（分片自带的时间戳可能从任意位置起算），
    /// 改用「第一次读到的播放器时间」当基准，只取它走了多少秒，再叠回请求的起播秒
    private var hlsAnchorSeconds: Double = 0
    private var hlsRawBase: Double?
    /// 最近一次播放器原始时间（只做日志，出问题时能对得上）
    private var lastRawSeconds: Double = 0
    /// 转码档卡死探测：位置多久没动、是否已经触发过一次重连
    private var hlsStallRaw: Double = 0
    private var hlsStallSince: CFTimeInterval = 0
    private var hlsStallHandled = false
    /// 硬解首帧不做读速计算（第一次 tick 的缓冲增量一定是旧缓存，会算出几百 MB/s）
    private var avBufInitDone = false

    /// 跳转保护期内、且新进度明显落后于目标时，不采纳这个进度（防止进度条被打回 0）
    private func shouldSkipPosition(_ p: Double) -> Bool {
        guard CACurrentMediaTime() < seekGuardUntil else { return false }
        return p < seekTargetPos - 0.03
    }
    var fallbackHandler: ((String) -> Void)?
    /// 软解连「打开」都做不到时（名字太长/编码怪异），交给外层用应用内 SMB 读 + 硬解兜底
    var onVLCGiveUp: (() -> Void)?
    /// 走本地缓存代理时，由代理直接给「已缓存到整片哪」的比例（比 statistics 准，也能看到预读窗口）
    var cacheFraction: (() -> Double)?
    private var usingHTTP = false
    var hwDecode = true
    var subtitleEncoding = "自动"

    // MARK: 转码档（服务端实时 HLS）
    /// 当前播的是服务端转码流：时长由服务端给（m3u8 是 event 列表，会一直变长，不能信 AVPlayer 报的 duration）
    var hlsMode = false
    /// 本次会话是从原片第几秒开始转的（ss）：AVPlayer 的时间轴从 0 起，界面要加上这个偏移
    var hlsBaseSeconds: Double = 0
    /// 原片总时长（服务端 resolve 给的）
    var hlsTotalSeconds: Double = 0
    /// 转码流跳到还没生成的位置时，直接 seek 会一直等不到分片：交给外层重开会话
    var hlsSeekHandler: ((Double) -> Void)?

    /// AVPlayer 向前缓冲多少秒：原画档 20 秒（进度条浅灰＝已缓存，拖进去就能秒跳），
    /// 转码档 30 秒（让服务端尽量往前转，浅灰才拉得长）
    var forwardBufferSeconds: Double = 20

    private var expectedBytes: Int64 = 0
    private var duration: Double = 0
    private var lastUIPush: CFTimeInterval = 0
    private var lastBufferingSince: CFTimeInterval = 0
    private weak var host: KSPlayerHostView?

    // MARK: 播放内核
    // av   = 系统播放器（硬解，苹果原生管线）
    // vlc  = VLCKit（软解，全音轨/内嵌字幕，双引擎时代的老路）
    // mpv  = libmpv 单内核：硬解开关只是换一个解码器，全音轨和内嵌字幕一直都在
    enum Backend { case vlc, av, mpv }
    var backend: Backend = .vlc

    private var mpv: MPVEngine?
    private var mpvLayer: CAMetalLayer?
    private var mpvLastPush: CFTimeInterval = 0

    /// 每 0.7 秒问一次当前片源的缓存区间，变了才推给界面（浅灰一直长，但不能每次都重绘）
    private func startCacheTicker() {
        cacheTicker?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 0.7, repeating: 0.7)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            guard let p = self.cacheRangesProvider else { return }
            let r = p()
            if r != self.cachedRanges { self.cachedRanges = r }
        }
        t.resume()
        cacheTicker = t
        startLogTicker()
    }

    /// 播放日志：每秒记一条当前位置/状态/缓冲，卡顿和跳档时能对上时间线
    private func startLogTicker() {
        logTicker?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 1.0, repeating: 1.0)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let cur = self.timeSeconds()
            let total = self.durationSeconds()
            let buffered = self.bufferedValue()
            FnPlayLog.shared.add(String(format: "tick %.2f/%.2f buf %.2f raw %.2f state=%@ play=%@ backend=%@ hls=%@",
                                        cur, total, buffered, self.lastRawSeconds, self.stateText,
                                        (self.backend == .vlc ? self.player.isPlaying : self.isPlaying) ? "Y" : "N",
                                        self.backend == .av ? "av" : (self.backend == .mpv ? "mpv" : "vlc"),
                                        self.hlsMode ? "Y" : "N"))
        }
        t.resume()
        logTicker = t
    }

    /// 已缓存位置，统一返回 0~1 的比例（和 buffered / 时间条同一套单位，
    /// 以前这里一会儿是秒、一会儿是比例，日志读起来完全对不上）
    private func bufferedValue() -> Double {
        if hlsMode { return min(1, max(0, buffered)) }
        if backend == .mpv, let m = mpv, m.duration > 0 {
            return min(1, max(0, (m.time + max(0, m.cacheSeconds)) / m.duration))
        }
        if let hi = cachedRanges.map({ $0.upperBound }).max(), hi > 0 { return min(1, max(0, hi)) }
        if backend == .av, let item = avItem, let v = item.loadedTimeRanges.first?.timeRangeValue {
            let total = durationSeconds()
            guard total > 0 else { return 0 }
            // 自建 loader 会报成整片，最多认 2 分钟
            return min(1, max(0, min(v.start.seconds + v.duration.seconds, 120) / total))
        }
        return min(1, max(0, position))
    }

    func stopCacheTicker() {
        cacheTicker?.cancel()
        cacheTicker = nil
        logTicker?.cancel()
        logTicker = nil
    }

    private var avPlayer: AVPlayer?
    private var avItem: AVPlayerItem?
    private var avLayer: AVPlayerLayer?
    private var avTimeObserver: Any?
    private var avStatusObs: NSKeyValueObservation?
    private var avEndObs: NSObjectProtocol?
    private var avRateMemory: Float = 1
    private var avFallbackFired = false
    private var avSpeed: Double = 0
    private var avLastTick: CFTimeInterval = 0
    private var avLastBufSec: Double = 0
    private var avLoader: FnCancelableLoader?
    private var avLastError: String = ""
    /// 系统播放器读不出音轨的片子（同一次启动内记住，直接走软解，不再试硬解）
    private var softOnlyPaths = Set<String>()
    private var lastOpenPath: String = ""
    /// 软解失败时自动重试一次用的现场（SMB 偶发握手失败很常见，重开一次就好）
    private var lastURL: URL?
    private var vlcRetryUsed = false
    /// 同一个文件的多种 URL 写法，逐个试
    private var openCandidates: [URL] = []
    private var candidateIndex = 0
    /// 当前这一组候选共用的播放参数（换写法、重开一次都要带上，否则凭据会丢）
    private var currentOptions: [String] = []

    /// 这一集是否已知“硬解会无声”，需要直接软解
    func needsSoftDecode(path: String) -> Bool { softOnlyPaths.contains(path) }

    override init() {
        super.init()
        player.delegate = self
        // 音频会话只在启动时配一次：默认的 .soloAmbient 会跟着侧边静音开关一起静音，
        // 表现就是「同一个片子有时有声、有时一点声音都没有」。
        // 播放过程中绝不再重复激活（重复激活反而会把 AVPlayer 的音频打断）。
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .moviePlayback, options: [])
        try? s.setActive(true)
    }

    /// 兜底：不管视图是从哪条路径离开的（点 ×、被父视图替换、覆盖层被系统回收），
    /// 只要这个控制器被释放就必须把播放器停掉，否则 VLC 还攥着已经释放的画面视图 = 闪退
    deinit {
        if player.isPlaying || player.media != nil {
            player.stop()
            player.media = nil
        }
        if let o = avTimeObserver, let p = avPlayer { p.removeTimeObserver(o) }
        avTimeObserver = nil
        if let e = avEndObs { NotificationCenter.default.removeObserver(e) }
        avEndObs = nil
        avStatusObs?.invalidate()
        avStatusObs = nil
        avPlayer?.pause()
        avLayer?.player = nil
        avPlayer = nil
        avItem = nil
    }

    /// 连续切集合并：0.15 秒内只放最后一次，避免「stop 还没停干净就挂新流」
    private var lastStartAt: CFTimeInterval = 0
    private var pendingStart: (VLCMedia, Int64, Bool)?
    private var pendingStartScheduled = false
    /// 上下滑切集专用：跳过 0.15 秒合并，立刻开（旧流已被 hardStopForSwitch 硬停）
    var bypassMergeOnce = false

    static let subtitleFont: String = {
        let cands = [
            "/System/Library/Fonts/LanguageSupport/PingFang.ttc",
            "/System/Library/Fonts/PingFang.ttc",
            "/System/Library/Fonts/Supplemental/PingFang.ttc",
            "/System/Library/Fonts/STHeiti Light.ttc",
        ]
        for p in cands where FileManager.default.fileExists(atPath: p) { return p }
        return "PingFang SC"
    }()

    // MARK: 打开片源

    /// 每开一次片源 +1。异步回调（看门狗 / AV 失败兜底 / 续播定位）先比对它，
    /// 不是最新那一次就什么都不做，避免快速切集时把上一条又拉回来
    var openToken: Int = 0

    @discardableResult
    func beginOpen() -> Int {
        openToken += 1
        return openToken
    }

    func openHTTP(_ url: URL, token: String, size: Int64 = 0, autoplay: Bool = true) {
        if backend == .av {
            openWithAV(url, token: token, size: size, autoplay: autoplay)
            return
        }
        usingHTTP = true
        let media = VLCMedia(url: url)
        media.addOption(":network-caching=1500")
        media.addOption(":file-caching=1500")
        media.addOption(":http-reconnect")
        media.addOption(":http-user-agent=Mozilla/5.0 (iPhone; iOS)")
        applyCommon(media)
        start(media, size: size, autoplay: autoplay)
    }

    func open(_ url: URL, autoplay: Bool = true, size: Int64 = 0, retry: Bool = false) {
        open(urls: [url], autoplay: autoplay, size: size, retry: retry)
    }

    /// 同一个文件可能有几种 URL 写法（名字里的特殊字符各有各的坑），打不开就自动换下一种
    /// - Parameter options: 额外的播放参数，例如把账号密码单独传给 VLC（`:smb-user=` / `:smb-pwd=`），
    ///   这样网址里就不必出现密码，避免解析器把中文共享名和密码切错段。
    func open(urls: [URL], autoplay: Bool = true, size: Int64 = 0, retry: Bool = false,
              options: [String] = []) {
        guard let first = urls.first else { return }
        openCandidates = urls
        currentOptions = options
        candidateIndex = 0
        if !retry { vlcRetryUsed = false }
        startVLCOpen(first, size: size, autoplay: autoplay, options: options)
    }

    private func startVLCOpen(_ url: URL, size: Int64, autoplay: Bool, options: [String] = []) {
        teardownMPV()
        backend = .vlc
        teardownAV()
        usingHTTP = false
        lastURL = url
        let media = VLCMedia(url: url)
        for o in options { media.addOption(o) }
        // 起播速度就卡在这个缓存量上：4 秒缓存 = 必须先攒够 4 秒的码流才出画面。
        // 局域网 / CloudDrive 缓存命中时完全没必要等这么久，收到 1.5 秒就出画，
        // 卡顿了 VLC 自己会接着缓冲，表现只会「少等几秒」而不是「没缓冲」。
        media.addOption(":network-caching=1500")
        media.addOption(":file-caching=1500")
        applyCommon(media)
        start(media, size: size, autoplay: autoplay)
    }

    private func applyCommon(_ media: VLCMedia) {
        media.addOption(":avcodec-hw=\(hwDecode ? "any" : "none")")
        media.addOption(":avcodec-threads=0")
        media.addOption(":drop-late-frames")
        media.addOption(":no-video-title-show")
        media.addOption(":freetype-font=\(KSController.subtitleFont)")
        media.addOption(":freetype-fontsize=26")
        media.addOption(":freetype-rel-fontsize=16")
        if subtitleEncoding != "自动" {
            media.addOption(":subsdec-encoding=\(subtitleEncoding)")
        } else {
            media.addOption(":subsdec-autodetect-utf8")
        }
        // 不要开 clock-synchro=0 / clock-jitter=0：时钟一跑偏就永久等不到对帧，画面定格声音照走
    }

    private func start(_ media: VLCMedia, size: Int64, autoplay: Bool) {
        // 快速连点上一集/下一集时，VLC 的 stop 往往还没走完就被挂了新流。
        // 这里 0.15 秒内的连续请求合并成「最后一次」，等上一条停干净了再开。
        // 但「上下滑切集」不走这条：那时候旧流已经被 hardStopForSwitch 硬停了，
        // 再排队 0.15 秒只会多黑一段，所以那边把 bypassMergeOnce 置 true 直接开
        let now = CACurrentMediaTime()
        let gap = now - lastStartAt
        // 新片源：作废上一条没落地的续播定位，状态栏的「前进时钟」也重新起算
        pendingSeekSeconds = 0
        pendingSeekTries = 0
        lastAdvanceAt = now
        lastBufferingSince = 0
        if !bypassMergeOnce && gap < 0.15 {
            pendingStart = (media, size, autoplay)
            if !pendingStartScheduled {
                pendingStartScheduled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + (0.15 - gap)) { [weak self] in
                    guard let self else { return }
                    self.pendingStartScheduled = false
                    guard let p = self.pendingStart else { return }
                    self.pendingStart = nil
                    self.start(p.0, size: p.1, autoplay: p.2)
                }
            }
            return
        }
        bypassMergeOnce = false
        lastStartAt = now

        // 换片前先把上一条彻底停掉：否则快速连续切集时 VLC 容易继续吐上一条的流，标题换了画面没换
        if player.isPlaying || player.media != nil {
            player.stop()
        }
        expectedBytes = size
        position = 0
        buffered = 0
        duration = 0
        finished = false
        errorText = nil
        stateText = "正在打开"
        isPlaying = false
        currentText = "00:00"
        totalText = "00:00"
        avSpeed = 0
        avLastTick = CACurrentMediaTime()
        avLastBufSec = 0
        avBufInitDone = false
        lastBufferingSince = 0
        player.media = media
        startCacheTicker()
        // 上一集切走时为了「立刻没声」把音量压到 0 了，新集必须先把音量还原，否则会一直静音
        player.audio?.volume = KSController.volumeGain
        attachIfPossible()
        if autoplay { player.play() }
        applyAudioTuning()
    }

    // MARK: 声音

    /// VLC 音量默认 100，稍微抬一点让人声更清楚（不猛拉，避免破音）
    static let volumeGain: Int32 = 118

    /// 开播后补齐音量和音轨：只在「根本选不到音轨」时补一次。
    /// 千万别在已经正常出声时再切一次音轨 —— 切轨会让解码器重启，画面就会「卡一下再继续」。
    private func applyAudioTuning() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.backend == .vlc else { return }
            self.player.audio?.volume = KSController.volumeGain
            guard self.currentAudio() < 0 else { return }
            let ids = self.audioTrackIDs()
            guard let first = ids.first else { return }
            _ = self.callIntSetter("setCurrentAudioTrackIndex:", value: first)
        }
    }

    func stop() {
        onVLCGiveUp = nil
        pendingStart = nil
        stopCacheTicker()
        cacheRangesProvider = nil
        cachedRanges = []
        teardownAV()
        teardownMPV()
        if player.isPlaying || player.media != nil { player.stop() }
        player.media = nil
    }

    /// 上下滑切集专用：把这一集「立刻」停掉，不等任何异步流程。
    /// 顺序有意义：先静音（声音当场没有）→ pause（解码器立刻不再消费数据、不再读盘）→ stop（异步收尾）
    /// → 摘掉 AV 那层（AV 路径要同时取消加载器里的读）
    func hardStopForSwitch() {
        onVLCGiveUp = nil
        pendingStart = nil
        // 1) 声音立刻断，不依赖 stop 的异步完成
        player.audio?.volume = 0
        if player.isPlaying { player.pause() }
        // 2) AV 路径：摘层 + 取消加载器
        teardownAV()
        // 2.5) mpv 路径：直接销毁实例，画面层一起摘掉（单内核，不留后台解码）
        teardownMPV()
        // 3) VLC 路径：真正 stop
        if player.isPlaying || player.media != nil { player.stop() }
        player.media = nil
        isPlaying = false
        finished = false
        stateText = "切换中"
        errorText = nil
    }

    // MARK: 画面挂载

    func attach(to view: KSPlayerHostView) {
        host = view
        view.backgroundColor = .black
        if backend == .mpv {
            // mpv 只认 CAMetalLayer：自己建一层铺满，绝不和 VLC 的 drawable 混在一起
            if mpvLayer == nil || mpvLayer?.superlayer == nil {
                let l = MPVMetalLayer()
                l.device = MTLCreateSystemDefaultDevice()
                l.frame = view.bounds
                l.contentsScale = UIScreen.main.nativeScale
                l.framebufferOnly = true
                l.backgroundColor = UIColor.black.cgColor
                l.isOpaque = true
                view.layer.addSublayer(l)
                mpvLayer = l
            }
            mpvLayer?.frame = view.bounds
            if let l = mpvLayer {
                mpv?.attach(layer: l)
                // 视图比引擎晚挂上来时在这里补一次启动（已启动就直接返回）
                mpv?.start()
            }
            return
        }
        // 切到别的内核：把 mpv 的层摘掉，免得盖住画面
        mpvLayer?.removeFromSuperlayer()
        mpvLayer = nil
        if backend == .av {
            if avLayer == nil || avLayer?.superlayer == nil {
                view.layer.sublayers?.forEach { if $0 is AVPlayerLayer { $0.removeFromSuperlayer() } }
                let l = AVPlayerLayer()
                l.videoGravity = .resizeAspect
                l.frame = view.bounds
                view.layer.addSublayer(l)
                avLayer = l
            }
            avLayer?.frame = view.bounds
            avLayer?.player = avPlayer
            return
        }
        if (player.drawable as? UIView) !== view { player.drawable = view }
    }

    private func attachIfPossible() {
        guard let host else { return }
        attach(to: host)
    }

    // MARK: libmpv 单内核

    /// 打开一个片源交给 libmpv：HTTP/HLS/smb:// 都能直接吃（GPL 版带 libsmbclient）
    func openMPV(url: String, startSeconds: Double, size: Int64 = 0, hardware: Bool = true) {
        teardownAV()
        if player.isPlaying || player.media != nil { player.stop() }
        player.media = nil
        teardownMPV()

        backend = .mpv
        hlsMode = false
        expectedBytes = size
        position = 0
        buffered = 0
        duration = 0
        finished = false
        errorText = nil
        isPlaying = false
        stateText = "正在打开"
        currentText = "00:00"
        totalText = "00:00"

        let e = MPVEngine(hardware: hardware)
        e.onTick = { [weak self] in self?.mpvTick() }
        e.onTracksChanged = { [weak self] in
            guard let self else { return }
            self.trackToken += 1
        }
        e.onEOF = { [weak self] in
            guard let self, self.backend == .mpv else { return }
            self.finished = true
            self.isPlaying = false
            self.stateText = "播放结束"
        }
        e.onLoaded = { [weak self] in
            guard let self else { return }
            self.stateText = "播放中"
        }
        e.onFailed = { [weak self] msg in
            guard let self else { return }
            self.errorText = msg
            FnPlayLog.shared.add("mpv 错误: \(msg)")
        }
        mpv = e
        // 先建层再起引擎：mpv 初始化时就要拿到 wid，晚给会黑屏
        if let h = host { attach(to: h) }
        e.start()
        if let l = mpvLayer { e.attach(layer: l) }
        e.load(url: url, startSeconds: startSeconds)
        startCacheTicker()
    }

    /// 运行时切硬解/软解（仅 mpv）：换解码器，不重开片源
    func setMPVHardware(_ hard: Bool) {
        mpv?.setHardware(hard)
        FnPlayLog.shared.add("mpv 切换解码 -> \(hard ? "videotoolbox" : "纯软解")")
    }

    private func teardownMPV() {
        if mpv != nil { FnTrace.playEnded("mpv 实例关闭") }
        mpv?.terminate()
        mpv = nil
        mpvLayer?.removeFromSuperlayer()
        mpvLayer = nil
    }

    /// mpv 的进度回调：节流到 5Hz，只更新界面状态，不重开任何东西
    private func mpvTick() {
        guard let m = mpv, backend == .mpv else { return }
        // 画面层尺寸跟着宿主视图走（横竖屏 / 分屏切换后 mpv 需要新的 drawableSize）
        if let host { m.resize(to: host.bounds) }
        let now = CACurrentMediaTime()
        if now - mpvLastPush < 0.2 { return }
        mpvLastPush = now

        let total = m.duration
        if total > 0 { duration = total }
        let cur = m.time
        if !isUserSeeking, total > 0, !shouldSkipPosition(cur / total) {
            position = max(0, min(1, cur / total))
        }
        let c = fmt(cur)
        if currentText != c { currentText = c }
        let t = fmt(total)
        if totalText != t { totalText = t }
        isPlaying = m.isPlaying
        let nb = bufferedValue()
        if abs(nb - buffered) > 0.02 { buffered = nb }
        guard !isUserSeeking else { return }
        let st: String
        if m.isBuffering {
            st = String(format: "缓冲中 · 已缓存 %.1fs", max(0, m.cacheSeconds))
        } else if !m.isPlaying {
            st = "已暂停"
        } else {
            let hw = m.hardware ? (m.hwdecActive.isEmpty ? "硬解" : "硬解 · \(m.hwdecActive)") : "软解"
            st = "播放中 · \(hw)"
        }
        if stateText != st { stateText = st }
        // 每秒一个现场快照：闪退后这就是「最后活着的时刻」
        FnTrace.heartbeat(String(format: "mpv %@ %@ t=%.1f/%.0f 缓存=%.1fs",
                                 st, m.hardware ? "硬解" : "软解", cur, total, m.cacheSeconds))
    }

    // MARK: 播放控制

    func toggle() {
        if backend == .mpv {
            guard let m = mpv else { return }
            if m.paused { m.play(); isPlaying = true } else { m.pause(); isPlaying = false }
            return
        }
        if backend == .av {
            guard let p = avPlayer else { return }
            if p.rate > 0 { p.pause(); isPlaying = false } else { p.play(); isPlaying = true }
            return
        }
        if player.isPlaying { player.pause() } else { player.play() }
    }

    func seek(_ p: Double) {
        // 转码流：任何跳转都只能靠服务端重新从目标秒起转，直接 seek 会卡在没生成的分片
        if hlsMode { hlsJump(toRatio: p); return }
        if backend == .mpv {
            mpv?.seekByRatio(max(0, min(1, p)))
            position = max(0, min(1, p))
            return
        }
        if backend == .av {
            let ratio = max(0, min(1, p))
            if let item = avItem, item.duration.isNumeric, item.duration.seconds > 0 {
                let t = CMTime(seconds: item.duration.seconds * ratio, preferredTimescale: 1000)
                avPlayer?.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    self?.avPlayer?.play()
                }
            }
            return
        }
        player.position = Float(max(0, min(1, p)))
        if !player.isPlaying && !finished { player.play() }
    }

    func scrubTo(_ p: Double) {
        // 拖动预览在转码档不发请求：每动一下都重开一次 ffmpeg 会把 NAS 拖死
        if hlsMode { return }
        if backend == .mpv {
            // 拖动时只挪进度条，不动播放器，松手才真跳（mpv 每次 seek 都是重开 demux 窗口）
            position = max(0, min(1, p))
            return
        }
        if backend == .av {
            let ratio = max(0, min(1, p))
            if let item = avItem, item.duration.isNumeric, item.duration.seconds > 0 {
                let t = CMTime(seconds: item.duration.seconds * ratio, preferredTimescale: 1000)
                avPlayer?.seek(to: t, toleranceBefore: CMTime(seconds: 0.2, preferredTimescale: 1000),
                               toleranceAfter: CMTime(seconds: 0.2, preferredTimescale: 1000))
            }
            return
        }
        let t = Float(max(0, min(1, p)))
        if abs(t - player.position) > 0.0015 { player.position = t }
    }

    func seekFinal(_ p: Double) {
        if hlsMode { hlsJump(toRatio: p); return }
        if backend == .mpv {
            let ratio = max(0, min(1, p))
            seekTargetPos = ratio
            seekGuardUntil = CACurrentMediaTime() + 2.5
            let total = durationSeconds()
            if total > 0 { mpv?.seek(toSeconds: ratio * total) }
            position = ratio
            if let m = mpv, m.paused { m.play() }
            return
        }
        if backend == .av {
            seek(p)
            return
        }
        let ratio = max(0, min(1, p))
        seekTargetPos = ratio
        seekGuardUntil = CACurrentMediaTime() + 2.5
        // 用毫秒时间定位比 0~1 比例稳：比例定位在 SMB 上经常落到 0
        let total = durationSeconds()
        if total > 0 {
            player.time = VLCTime(int: Int32(ratio * total * 1000))
        } else {
            player.position = Float(ratio)
        }
        if !player.isPlaying { player.play() }
        // 2 秒后还在开头附近，说明这次定位没生效，用比例再补一次
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, ratio > 0.05 else { return }
            if self.timeSeconds() < ratio * total - 5 {
                self.player.position = Float(ratio)
                self.seekGuardUntil = CACurrentMediaTime() + 2.5
            }
        }
    }

    /// 按绝对秒数定位（左右滑快进用）：一律直接下毫秒，不再经过 0~1 比例换算，
    /// 避免比例在 SMB 流上被算成 0，表现成「一跳就回到片头」
    func seek(seconds: Double) {
        if hlsMode {
            guard hlsTotalSeconds > 0 else { return }
            let s = min(max(0, hlsTotalSeconds - 0.3), max(0, seconds))
            seekTargetPos = s / hlsTotalSeconds
            seekGuardUntil = CACurrentMediaTime() + 3.0
            hlsJump(toAbsolute: s)
            return
        }
        let total = durationSeconds()
        guard total > 0 else { return }
        let s = min(max(0, total - 0.2), max(0, seconds))
        let ratio = s / total
        seekTargetPos = ratio
        seekGuardUntil = CACurrentMediaTime() + 3.0
        if backend == .mpv {
            mpv?.seek(toSeconds: s)
            position = ratio
            if let m = mpv, m.paused { m.play() }
            return
        }
        if backend == .av {
            avPlayer?.seek(to: CMTime(seconds: s, preferredTimescale: 1000),
                            toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                self?.avPlayer?.play()
            }
            position = ratio
            return
        }
        player.time = VLCTime(int: Int32(s * 1000))
        position = ratio
        if !player.isPlaying { player.play() }
        // 1.5 秒后校对：确实没落到目标（还差 5 秒以上），用比例再补一次；不再有「回 0」的补跳
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            if self.timeSeconds() < s - 5 {
                self.player.position = Float(ratio)
                self.seekGuardUntil = CACurrentMediaTime() + 3.0
            }
        }
    }

    /// 切档 / 续播专用：按绝对秒数定位，VLC 和 AVPlayer 都适用。
    /// 和上面那个 seek(_:) 的「0~1 比例」接口区分开——秒值直接塞给比例接口会被夹成 1（跳片尾）。
    /// 片源刚建好时通常还不能定位（时长是 NaN、VLC 还没 demux），先记下来每 0.6 秒重试，直到真落位
    func seekToSeconds(_ seconds: Double) {
        guard seconds > 0.5 else { return }
        if hlsMode { seek(seconds: seconds); return }
        pendingSeekSeconds = seconds
        pendingSeekTries = 0
        seekGuardUntil = CACurrentMediaTime() + 4.0
        let total = durationSeconds()
        if total > 0 { seekTargetPos = min(1, seconds / total) }
        applyPendingSeek()
    }

    private func applyPendingSeek() {
        let s = pendingSeekSeconds
        guard s > 0 else { return }
        if backend == .av {
            guard let p = avPlayer else { retryPendingSeek(); return }
            p.seek(to: CMTime(seconds: s, preferredTimescale: 1000),
                   toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                self?.avPlayer?.play()
            }
        } else {
            guard player.media != nil else { retryPendingSeek(); return }
            player.time = VLCTime(int: Int32(s * 1000))
            if !player.isPlaying { player.play() }
        }
        retryPendingSeek()
    }

    private func retryPendingSeek() {
        guard pendingSeekTries < 8 else { pendingSeekSeconds = 0; return }
        pendingSeekTries += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.pendingSeekSeconds > 0 else { return }
            if abs(self.timeSeconds() - self.pendingSeekSeconds) <= 3 {
                self.pendingSeekSeconds = 0
                return
            }
            self.applyPendingSeek()
        }
    }

    /// 拖动过程中的跟手预览：同样按绝对秒数下跳，松手再用 seek(seconds:) 精确定
    func previewSeek(seconds: Double) {
        // 转码档拖动只改界面，松手才重开会话
        if hlsMode { return }
        let total = durationSeconds()
        guard total > 0 else { return }
        let s = min(max(0, total - 0.2), max(0, seconds))
        if backend == .av {
            avPlayer?.seek(to: CMTime(seconds: s, preferredTimescale: 1000),
                            toleranceBefore: CMTime(seconds: 0.5, preferredTimescale: 1000),
                            toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 1000))
            return
        }
        let targetMs = s * 1000
        if abs(targetMs - Double(player.time.intValue)) > 800 {
            player.time = VLCTime(int: Int32(targetMs))
        }
    }

    /// 当前位置（秒），给跳转校验用
    /// 转码档：播放器原始时间 → 原片绝对秒。第一次读到的值当基准，只算增量，
    /// 这样分片时间戳无论从 0 还是从几百秒起算，界面都落在正确的起播位置
    private func hlsSeconds(raw: Double) -> Double {
        if hlsRawBase == nil, raw > 0.05 {
            // 分片时间轴的起点不一定是 0：新起一条转码是从 0 算，但复用「从中间起转的缓存段」
            // 时，第一片的时间戳可能已经是几百上千秒。所以不能拿起播位置去硬加原始秒，
            // 用「请求的起播秒 − 第一帧原始秒」把两条时间轴对齐，之后只跟增量走
            hlsRawBase = hlsAnchorSeconds - raw
        }
        let base = hlsRawBase ?? (hlsAnchorSeconds - raw)
        let s = max(0, base + raw)
        return hlsTotalSeconds > 0 ? min(hlsTotalSeconds, s) : s
    }

    func timeSeconds() -> Double {
        if backend == .mpv { return max(0, mpv?.time ?? 0) }
        if backend == .av {
            let raw = avPlayer?.currentTime().seconds ?? 0
            if !hlsMode { return max(0, raw) }
            return hlsSeconds(raw: max(0, raw))
        }
        return Double(player.time.intValue) / 1000.0
    }

    func setRate(_ r: Float) {
        if backend == .mpv {
            mpv?.setSpeed(r > 0 ? r : 1)
            return
        }
        if backend == .av {
            avRateMemory = r > 0 ? r : 1
            avPlayer?.defaultRate = avRateMemory
            if avRateMemory == 1 { avItem?.audioTimePitchAlgorithm = .timeDomain }
            if (avPlayer?.rate ?? 0) > 0 { avPlayer?.rate = avRateMemory }
            return
        }
        if r > 0 { player.rate = r }
    }

    func setAspect(_ ratio: String?) {
        if backend == .mpv {
            // mpv 的画面比例由它自己排版；这里只处理「铺满 / 保持比例」两种
            mpv?.setAspect(ratio == "-1" ? "16:9" : nil)
            mpvLayer?.contentsGravity = (ratio == "-1") ? .resizeAspectFill : .resizeAspect
            return
        }
        if backend == .av {
            avLayer?.videoGravity = (ratio == "-1") ? .resizeAspectFill : .resizeAspect
            return
        }
        guard let v = player.drawable as? UIView else { return }
        v.contentMode = (ratio == "-1") ? .scaleAspectFill : .scaleAspectFit
    }

    func durationSeconds() -> Double {
        if hlsMode, hlsTotalSeconds > 0 { return hlsTotalSeconds }
        if backend == .mpv {
            let d = mpv?.duration ?? 0
            return max(0, d > 0 ? d : duration)
        }
        if backend == .av {
            if let item = avItem, item.duration.isNumeric, item.duration.seconds > 0 { return item.duration.seconds }
            return max(0, duration)
        }
        let s = Double(player.media?.length.intValue ?? 0) / 1000.0
        return max(0, duration > 0 ? duration : s)
    }

    // MARK: 音轨

    func audioTrackIDs() -> [Int] {
        guard player.responds(to: NSSelectorFromString("audioTrackIndexes")) else { return [] }
        return ((player.value(forKey: "audioTrackIndexes") as? [NSNumber]) ?? []).map { $0.intValue }
    }

    func audioTitles() -> [String] {
        guard player.responds(to: NSSelectorFromString("audioTrackNames")) else { return [] }
        return (player.value(forKey: "audioTrackNames") as? [String]) ?? []
    }

    func audioTrackList() -> [(id: Int, name: String)] {
        if backend == .mpv, let m = mpv {
            return m.tracks(type: "audio").map { ($0.id, $0.display) }
        }
        if backend == .av {
            guard let g = avAudibleGroup else { return [] }
            return g.options.enumerated().map { (i, o) in
                (i, o.displayName.isEmpty ? "音轨 \(i + 1)" : o.displayName)
            }
        }
        let ids = audioTrackIDs()
        let names = audioTitles()
        var out: [(Int, String)] = []
        for (i, id) in ids.enumerated() where id >= 0 {
            let nm = names.indices.contains(i) ? names[i] : ""
            out.append((id, nm.isEmpty ? "音轨 \(id)" : nm))
        }
        return out
    }

    func currentAudio() -> Int {
        if backend == .mpv { return mpv?.currentAudioID() ?? -1 }
        if backend == .av {
            guard let g = avAudibleGroup, let sel = avItem?.currentMediaSelection.selectedMediaOption(in: g),
                  let idx = g.options.firstIndex(of: sel) else { return -1 }
            return idx
        }
        guard player.responds(to: NSSelectorFromString("currentAudioTrackIndex")) else { return -1 }
        return (player.value(forKey: "currentAudioTrackIndex") as? NSNumber)?.intValue ?? -1
    }

    /// 按 int 原始类型传参（perform(with:NSNumber) 传对象不生效，这是「切换了但没换」的老坑）
    private func callIntSetter(_ name: String, value: Int) -> Bool {
        let sel = NSSelectorFromString(name)
        guard player.responds(to: sel), let imp = player.method(for: sel) else { return false }
        typealias Fn = @convention(c) (AnyObject, Selector, Int32) -> Void
        let fn = unsafeBitCast(imp, to: Fn.self)
        fn(player, sel, Int32(value))
        return true
    }

    func setAudioTrackID(_ id: Int) {
        if backend == .mpv {
            mpv?.setAudio(id: id)
            trackToken += 1
            return
        }
        if backend == .av {
            if let g = avAudibleGroup, g.options.indices.contains(id), let item = avItem {
                item.select(g.options[id], in: g)
                trackToken += 1
            }
            return
        }
        _ = callIntSetter("setCurrentAudioTrackIndex:", value: id)
        nudgeAfterTrackSwitch()
        retryAudioSwitch(target: id, tries: 2)
        trackToken += 1
    }

    private func retryAudioSwitch(target: Int, tries: Int) {
        guard tries > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            if self.currentAudio() != target {
                _ = self.callIntSetter("setCurrentAudioTrackIndex:", value: target)
                self.nudgeAfterTrackSwitch()
                self.retryAudioSwitch(target: target, tries: tries - 1)
            }
        }
    }

    private func nudgeAfterTrackSwitch() {
        let p = player.position
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.player.position = p
        }
    }

    // MARK: 字幕

    func subtitleTrackIDs() -> [Int] {
        guard player.responds(to: NSSelectorFromString("videoSubTitlesIndexes")) else { return [] }
        return ((player.value(forKey: "videoSubTitlesIndexes") as? [NSNumber]) ?? []).map { $0.intValue }
    }

    func subtitleTitles() -> [String] {
        guard player.responds(to: NSSelectorFromString("videoSubTitlesNames")) else { return [] }
        return (player.value(forKey: "videoSubTitlesNames") as? [String]) ?? []
    }

    func subtitleTrackList() -> [(id: Int, name: String)] {
        if backend == .mpv, let m = mpv {
            return m.tracks(type: "sub").map { ($0.id, $0.display) }
        }
        if backend == .av {
            guard let g = avLegibleGroup else { return [] }
            return g.options.enumerated().map { (i, o) in
                (i, o.displayName.isEmpty ? "字幕 \(i + 1)" : o.displayName)
            }
        }
        let ids = subtitleTrackIDs()
        let names = subtitleTitles()
        var out: [(Int, String)] = []
        for (i, id) in ids.enumerated() where id >= 0 {
            let nm = names.indices.contains(i) ? names[i] : ""
            out.append((id, nm.isEmpty ? "字幕 \(id)" : nm))
        }
        return out
    }

    func currentSubtitle() -> Int {
        if backend == .mpv { return mpv?.currentSubID() ?? -1 }
        if backend == .av {
            guard let g = avLegibleGroup, let sel = avItem?.currentMediaSelection.selectedMediaOption(in: g),
                  let idx = g.options.firstIndex(of: sel) else { return -1 }
            return idx
        }
        guard player.responds(to: NSSelectorFromString("currentVideoSubTitlesIndex")) else { return -1 }
        return (player.value(forKey: "currentVideoSubTitlesIndex") as? NSNumber)?.intValue ?? -1
    }

    func setSubtitleTrackID(_ id: Int) {
        if backend == .mpv {
            mpv?.setSubtitle(id: id)
            // mpv 自己把字幕烧在画面上（ASS 样式也是它渲染），界面这层文本就不再叠字
            subtitleText = ""
            trackToken += 1
            return
        }
        if backend == .av {
            guard let g = avLegibleGroup, let item = avItem else { return }
            if id < 0 {
                item.select(nil, in: g)
            } else if g.options.indices.contains(id) {
                item.select(g.options[id], in: g)
            }
            trackToken += 1
            return
        }
        _ = callIntSetter("setCurrentVideoSubTitlesIndex:", value: id)
        if id < 0 {
            // 真正关掉：VLC 在关字幕这一下会把 SPU 重新自动选回来，所以不重定位、再补一次 -1
            subtitleText = ""
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self else { return }
                _ = self.callIntSetter("setCurrentVideoSubTitlesIndex:", value: -1)
            }
            trackToken += 1
            return
        }
        nudgeAfterTrackSwitch()
        trackToken += 1
    }

    func addExternalSubtitle(_ url: URL) {
        if backend == .mpv {
            mpv?.addSubtitle(url.path)
            trackToken += 1
            return
        }
        let sel = NSSelectorFromString("addPlaybackSlave:type:isSubtitle:")
        guard player.responds(to: sel), let imp = player.method(for: sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, NSURL, Int32, Bool) -> Void
        let fn = unsafeBitCast(imp, to: Fn.self)
        fn(player, sel, url as NSURL, 1, true)
        trackToken += 1
    }

    // MARK: - AVPlayer 内核实现（系统硬解，直连 HTTP）

    private func openWithAV(_ url: URL, token: String, size: Int64, autoplay: Bool) {
        teardownMPV()
        teardownAV()
        avFallbackFired = false
        expectedBytes = size
        // 换了片源，上一条没落地的续播定位一律作废，否则会把新片跳到旧位置
        pendingSeekSeconds = 0
        pendingSeekTries = 0
        position = 0
        buffered = 0
        duration = 0
        finished = false
        errorText = nil
        stateText = "正在打开"
        isPlaying = false
        currentText = "00:00"
        totalText = "00:00"
        avSpeed = 0
        avLastTick = CACurrentMediaTime()
        avLastBufSec = 0

        // 系统播放器自己不带鉴权头：换成自定义 scheme + 拦截器，逐段加 Authorization 后喂回去
        let pair = FnDirectLoader.makeAsset(remote: url, token: token, size: size)
        avLoader = pair.1
        startAV(asset: pair.0, size: size, autoplay: autoplay)
    }

    /// 服务端实时转码流（HLS）：分片地址里已经带了 tk，不需要拦截器补鉴权头，
    /// 所以这里故意用「裸 AVURLAsset」，一进 fnstream:// 自定义 scheme 相对分片就解析不出来。
    func openHLS(_ url: URL, totalSeconds: Double, baseSeconds: Double, autoplay: Bool = true) {
        // 单内核原则：切进转码档之前先把 mpv 实例销毁，绝不两个引擎并行
        teardownMPV()
        backend = .av
        hlsMode = true
        hlsTotalSeconds = max(0, totalSeconds)
        hlsBaseSeconds = max(0, baseSeconds)
        hlsAnchorSeconds = hlsBaseSeconds
        hlsRawBase = nil
        hlsStallRaw = 0
        hlsStallSince = 0
        hlsStallHandled = false
        // 转码档往前多缓一点：浅灰才拉得长，拖进去也真能秒跳
        forwardBufferSeconds = 30
        teardownAV()
        avLoader = nil
        let asset = AVURLAsset(url: url)
        startAV(asset: asset, size: 0, autoplay: autoplay)
        // startAV 会把时长清零，这里立刻用服务端的原片时长顶上，进度条一开始就是对的
        if hlsTotalSeconds > 0 {
            duration = hlsTotalSeconds
            totalText = fmt(hlsTotalSeconds)
        }
    }

    /// 从转码档切回原画 / 换片源：把 HLS 的状态彻底清掉，别让旧的偏移和跳转回调残留
    func exitHLS() {
        hlsMode = false
        hlsBaseSeconds = 0
        hlsTotalSeconds = 0
        hlsAnchorSeconds = 0
        hlsRawBase = nil
        hlsStallSince = 0
        hlsStallHandled = false
        hlsSeekHandler = nil
        forwardBufferSeconds = 20
    }

    /// HLS 里跳转 = 重开会话（新地址带 ss=目标秒）。先按比例把进度条挪到目标，避免界面回跳
    private func hlsJump(toRatio p: Double) {
        guard hlsTotalSeconds > 0 else { return }
        let s = min(max(0, hlsTotalSeconds - 0.3), max(0, p * hlsTotalSeconds))
        hlsJump(toAbsolute: s)
    }

    private func hlsJump(toAbsolute s: Double) {
        guard hlsTotalSeconds > 0 else { return }
        position = min(1, max(0, s / hlsTotalSeconds))
        isUserSeeking = false
        // 重开会话要 1~3 秒（云端片源还要加 resolve + ffmpeg 定位）：这段时间把目标进度锁住，
        // 别让旧流的回调把进度条拽回原位。给 10 秒，足够覆盖最慢的那次起播
        seekTargetPos = min(1, max(0, s / hlsTotalSeconds))
        seekGuardUntil = CACurrentMediaTime() + 10
        // 跳转回调还没装上（刚换集、还在 resolve）时，至少把状态文字换掉，别让用户以为没反应
        if hlsSeekHandler == nil { stateText = "跳转中…" }
        hlsSeekHandler?(s)
    }

    /// SMB 直连 + 系统播放器硬解：不用 HTTP 直链，拦截器直接用 AMSMB2 按区间读
    func openSMBAV(server: ServerConfig, password: String, path: String,
                   size: Int64, autoplay: Bool = true) {
        teardownMPV()
        backend = .av
        lastOpenPath = path
        // 先拆旧层/旧 loader，再造新 asset（顺序反了会把新 loader 一起 cancel 掉）
        teardownAV()
        let pair = FnSMBLoader.makeAsset(server: server, password: password,
                                         path: path, size: size)
        avLoader = pair.1
        startAV(asset: pair.0, size: size, autoplay: autoplay)
    }

    private func startAV(asset: AVURLAsset, size: Int64, autoplay: Bool) {
        // 注意：不要在这里 teardownAV()——刚装上的 loader 会被一起 cancel 掉。
        // 旧层/旧 loader 已由调用方 openWithAV / openSMBAV 在造新 asset 之前拆干净。
        avFallbackFired = false
        expectedBytes = size
        // 换了片源，上一条没落地的续播定位一律作废
        pendingSeekSeconds = 0
        pendingSeekTries = 0
        lastAdvanceAt = CACurrentMediaTime()
        lastBufferingSince = 0
        // 转码档是从 ss 那一秒起的新会话：进度条一开始就要落在目标位置上，
        // 不能先清 0 再等观察者拉回来，否则用户看到「拖到一半又跳回片头」
        if hlsMode, hlsTotalSeconds > 0 {
            position = min(1, max(0, hlsBaseSeconds / hlsTotalSeconds))
            buffered = position
        } else {
            position = 0
            buffered = 0
        }
        duration = 0
        finished = false
        errorText = nil
        stateText = "正在打开"
        isPlaying = false
        currentText = "00:00"
        totalText = "00:00"
        avSpeed = 0
        avLastTick = CACurrentMediaTime()
        avLastBufSec = 0
        avBufInitDone = false
        lastRawSeconds = 0

        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = forwardBufferSeconds
        item.audioTimePitchAlgorithm = .timeDomain
        let p = AVPlayer(playerItem: item)
        p.automaticallyWaitsToMinimizeStalling = true
        p.isMuted = false
        p.volume = 1
        avPlayer = p
        avItem = item
        attachIfPossible()
        observeAV(item: item, player: p)
        startCacheTicker()
        if autoplay { p.play(); isPlaying = true }
        if avRateMemory != 1 { p.defaultRate = avRateMemory }
    }

    private func observeAV(item: AVPlayerItem, player p: AVPlayer) {
        avStatusObs = item.observe(\.status, options: [.initial, .new]) { [weak self] it, _ in
            Task { @MainActor in
                guard let self else { return }
                switch it.status {
                case .readyToPlay:
                    // 转码档的 m3u8 是 event 列表，AVPlayer 报的时长会一直变长，一律用服务端给的原片时长
                    if self.hlsMode {
                        if self.hlsTotalSeconds > 0 { self.duration = self.hlsTotalSeconds }
                    } else if it.duration.isNumeric, it.duration.seconds > 0 {
                        self.duration = it.duration.seconds
                    }
                    self.ensureAVAudio(it)
                    self.stateText = self.isPlaying ? "播放中" : "已就绪"
                    self.trackToken += 1
                case .failed:
                    self.avFailed(it.error?.localizedDescription)
                default:
                    break
                }
            }
        }
        // 0.2s 刷一次界面就够：0.1s 会让整个播放页每秒重建 10 次，画面跟着掉帧
        avTimeObserver = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.2, preferredTimescale: 1000),
                                                   queue: .main) { [weak self] t in
            guard let self else { return }
            let raw = t.seconds
            guard raw.isFinite else { return }
            // 转码档：分片自带的时间戳不一定从 0 起算（哪一秒开始转，第一片的 tfdt 就落在那附近），
            // 直接当「第几秒」用会莫名其妙跳到几十分钟。这里只取「播放器走了多少秒」，叠回请求的起播秒。
            self.lastRawSeconds = max(0, raw)
            let secs = self.hlsMode ? self.hlsSeconds(raw: max(0, raw)) : max(0, raw)
            let total: Double
            if self.hlsMode {
                total = self.hlsTotalSeconds
            } else if let d = self.avItem?.duration, d.isNumeric, d.seconds > 0 {
                total = d.seconds
            } else {
                total = self.duration
            }
            if total > 0 { self.duration = total }
            self.isPlaying = p.rate > 0
            // 卡死探测：转码档 rate 归零、位置连着 5 秒纹丝不动，基本就是 NAS 没接着出分片
            // （或者被系统挂起）。自动从当前位置重开一次，别让用户对着冻住的画面等
            if self.hlsMode, !self.finished, !self.isUserSeeking, !self.hlsStallHandled {
                if p.rate == 0 {
                    if self.hlsStallSince == 0 {
                        self.hlsStallSince = CACurrentMediaTime()
                        self.hlsStallRaw = raw
                    } else if abs(raw - self.hlsStallRaw) < 0.05,
                              CACurrentMediaTime() - self.hlsStallSince > 5 {
                        self.hlsStallHandled = true
                        self.stateText = "转码卡住，正在重连…"
                        FnPlayLog.shared.add(String(format: "转码卡住 @%.1fs，自动重连", secs))
                        self.hlsSeekHandler?(secs)
                    }
                } else {
                    self.hlsStallSince = 0
                    self.hlsStallRaw = raw
                }
            }
            if !self.isUserSeeking, total > 0, !self.shouldSkipPosition(secs / total) {
                self.position = max(0, min(1, secs / total))
            }
            let c = self.fmt(secs)
            if self.currentText != c { self.currentText = c }
            let tt = self.fmt(total)
            if self.totalText != tt { self.totalText = tt }
            // 「缓冲到第几秒」：三条路各信各的数据源，别再把整片算成已缓冲
            let end: Double
            if self.hlsMode {
                var endRaw = max(0, raw)
                if let r = self.avItem?.loadedTimeRanges.last?.timeRangeValue {
                    endRaw = max(endRaw, r.start.seconds + r.duration.seconds)
                }
                end = self.hlsSeconds(raw: endRaw)
            } else if total > 0, let hi = self.cachedRanges.map({ $0.upperBound }).max(), hi > 0 {
                // 原画硬解走的是自建 SMB loader：它会把「请求到片尾」报成整片已缓冲，
                // loadedTimeRanges 不可信，改看手机字节缓存真正覆盖到哪（比例 → 秒）
                end = hi * total
            } else {
                // 没有字节缓存可参考（内置读取兜底）时，最多认当前点往后 2 分钟
                var endRaw = max(0, raw)
                if let r = self.avItem?.loadedTimeRanges.last?.timeRangeValue {
                    endRaw = max(endRaw, r.start.seconds + r.duration.seconds)
                }
                end = max(0, raw) + min(max(0, endRaw - max(0, raw)), 120)
            }
            let b = total > 0 ? min(1, max(0, end / total)) : 0
            // 转码档：浅灰只增不减（新会话刚起时 loadedTimeRanges 还是空的，否则会先掉成 0 再长回来，
            // 看着就像「拖一下浅灰就没了」）。原画档照旧按系统缓冲实时变化，往回跳时能真缩回去。
            if self.hlsMode {
                self.buffered = max(self.buffered, max(b, self.position))
            } else if abs(b - self.buffered) > 0.002 {
                self.buffered = b
            }

            // 读速与缓冲秒数：用来判断卡顿是「网速不够」还是「解码跟不上」
            let now = CACurrentMediaTime()
            let bufSec = end - secs
            let dt = now - self.avLastTick
            if !self.avBufInitDone {
                // 第一帧只校准：此时「已缓冲」里可能含上一次会话缓存下来的几百上千秒，
                // 拿它算读速会得出 1500MB/s 这种假数
                self.avBufInitDone = true
                self.avLastTick = now
                self.avLastBufSec = bufSec
            } else if dt >= 0.5, total > 0, self.expectedBytes > 0 {
                let dBuf = bufSec - self.avLastBufSec
                if dBuf > 0.5 {
                    let bytesPerSec = dBuf / dt * (Double(self.expectedBytes) / total)
                    self.avSpeed = bytesPerSec
                } else if self.avSpeed > 0 {
                    self.avSpeed = self.avSpeed * 0.8   // 缓冲没涨（被吃空），速度快速衰减
                }
                self.avLastTick = now
                self.avLastBufSec = bufSec
            }
            if !self.isUserSeeking {
                let mb = self.avSpeed / 1_048_576
                let sp = self.avSpeed > 0 ? String(format: "%.1fMB/s", mb) : "—"
                let st = self.hlsMode && p.rate == 0
                    ? String(format: "等分片… · 缓冲 %.1fs", max(0, bufSec))
                    : String(format: "播放中 · 缓冲 %.1fs · %@", max(0, bufSec), sp)
                if self.stateText != st { self.stateText = st }
            }
        }
        avEndObs = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                                          object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.finished = true
                self?.stateText = "已结束"
                self?.isPlaying = false
            }
        }
    }

    /// 系统播放器 + SMB 直读时，MP4 里的 AAC 音轨偶尔解析不全：画面正常、声音全无。
    /// 这里补选音轨；实在选不上就转软解 —— 宁可软解，也不要「有画面没声音」。
    private func ensureAVAudio(_ it: AVPlayerItem) {
        // 音轨/分组要读 asset，网络片源下这几个调用会同步等服务器回包。
        // 先在后台把它们「焐热」，主线程再来读就是命中缓存，不会卡住画面
        let asset = it.asset
        Task.detached(priority: .utility) {
            _ = asset.tracks(withMediaType: .audio)
            _ = asset.mediaSelectionGroup(forMediaCharacteristic: .audible)
            await MainActor.run { [weak self, weak it] in
                guard let self, let it else { return }
                self.decideAVAudio(it)
            }
        }
    }

    private func decideAVAudio(_ it: AVPlayerItem) {
        // 转码流的音轨是服务端按 a= 参数单路封装的，这里没有可选轨，
        // 更不能因为「读不到音轨」就退回 SMB（那就等于退回软解了）
        if hlsMode { return }
        let audioTracks = it.asset.tracks(withMediaType: .audio)
        if let g = it.asset.mediaSelectionGroup(forMediaCharacteristic: .audible), !g.options.isEmpty {
            if let cur = it.currentMediaSelection.selectedMediaOption(in: g), cur.isPlayable { return }
            if let opt = g.options.first(where: { $0.isPlayable }) { it.select(opt, in: g) }
            if it.currentMediaSelection.selectedMediaOption(in: g)?.isPlayable == true { return }
        } else if !audioTracks.isEmpty {
            // 有音轨、只是没有语言分组：系统播放器会默认播第一条，不用管
            return
        }
        // 走到这里：系统播放器一条音轨都看不见（这些片子飞牛/VLC 能读出 2~3 条 AAC）
        // → 把这集记为“只能软解”，并立刻转软解，别再让用户看无声画面
        if !lastOpenPath.isEmpty { softOnlyPaths.insert(lastOpenPath) }
        guard !avFallbackFired else { return }
        avFallbackFired = true
        avLastError = "系统播放器读不出该文件的音轨（文件里是 AAC），已转软解"
        avFailedToSMB()
    }

    private func avFailed(_ msg: String?) {
        let d = [FnDirectLoader.diag, FnSMBLoader.diag].filter { !$0.isEmpty }.joined(separator: " / ")
        avLastError = (msg ?? "未知原因") + (d.isEmpty ? "" : "（\(d)）")
        guard !avFallbackFired else { return }
        avFallbackFired = true
        avFailedToSMB()
    }

    private func avFailedToSMB() {
        if let fb = fallbackHandler {
            fallbackHandler = nil
            errorText = nil
            stateText = "切换片源…"
            teardownAV()
            fb(avLastError)
        } else {
            stateText = "播放失败"
            errorText = avLastError.isEmpty ? "打不开片源" : avLastError
        }
    }

    private func teardownAV() {
        // 先取消加载器：让 FnSMBLoader 别再继续向 SMB 要数据（以前要等手上那块 1MB 读完）
        avLoader?.cancel()
        avLoader = nil
        if let o = avTimeObserver, let p = avPlayer { p.removeTimeObserver(o) }
        avTimeObserver = nil
        if let e = avEndObs { NotificationCenter.default.removeObserver(e) }
        avEndObs = nil
        avStatusObs?.invalidate()
        avStatusObs = nil
        avPlayer?.pause()
        avLayer?.player = nil
        avLayer?.removeFromSuperlayer()
        avLayer = nil
        avPlayer = nil
        avItem = nil
    }

    private var avAudibleGroup: AVMediaSelectionGroup? {
        avItem?.asset.mediaSelectionGroup(forMediaCharacteristic: .audible)
    }

    private var avLegibleGroup: AVMediaSelectionGroup? {
        avItem?.asset.mediaSelectionGroup(forMediaCharacteristic: .legible)
    }

    private func fmt(_ t: Double) -> String {
        let s = max(0, Int(t))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }
}

// MARK: - VLCMediaPlayerDelegate

extension KSController: VLCMediaPlayerDelegate {
    func mediaPlayerStateChanged(_ aNotification: Notification) {
        let st = player.state
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isPlaying = (st == .playing)
            switch st {
            case .opening:
                self.stateText = "正在打开"
            case .buffering:
                // VLC 在 SMB 直读上会每隔一秒就报一次 buffering，但画面其实一直在走。
                // 只要位置最近 2 秒还在前进，就当「播放中」，别让状态栏永远停在缓冲中
                if CACurrentMediaTime() - self.lastAdvanceAt < 2.0 {
                    self.stateText = "播放中"
                    self.isPlaying = true
                } else {
                    self.stateText = "缓冲中"
                    if self.lastBufferingSince == 0 {
                        self.lastBufferingSince = CACurrentMediaTime()
                        self.scheduleKick()
                    }
                }
            case .playing:
                self.stateText = "播放中"
                self.lastBufferingSince = 0
                self.trackToken += 1
            case .paused:
                self.stateText = "已暂停"
            case .ended:
                self.stateText = "已结束"
                self.finished = true
            case .error:
                if self.usingHTTP, let fb = self.fallbackHandler {
                    self.fallbackHandler = nil
                    self.usingHTTP = false
                    self.errorText = nil
                    self.stateText = "切换片源…"
                    fb("VLC 打不开直链")
                } else {
                    let sz = self.expectedBytes
                    // ① 还有别的写法没试过：接着换下一种（名字里 ！？#%&+ 空格 括号 常常就卡在这）
                    if self.candidateIndex + 1 < self.openCandidates.count {
                        self.candidateIndex += 1
                        let next = self.openCandidates[self.candidateIndex]
                        self.stateText = "换一种方式打开…"
                        self.errorText = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                            guard let self else { return }
                            self.startVLCOpen(next, size: sz, autoplay: true, options: self.currentOptions)
                        }
                    // ② 写法都试过了：SMB 偶发握手失败，同一个再重开一次
                    } else if !self.vlcRetryUsed, let u = self.lastURL {
                        self.vlcRetryUsed = true
                        self.stateText = "重新打开…"
                        self.errorText = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                            guard let self, self.lastURL == u else { return }
                            self.startVLCOpen(u, size: sz, autoplay: true, options: self.currentOptions)
                        }
                    } else if let cb = self.onVLCGiveUp {
                        // 三种写法 + 重开一次全失败：交给应用内 SMB 读取（不经过任何字符串编码）
                        self.onVLCGiveUp = nil
                        self.stateText = "换用内置读取…"
                        self.errorText = nil
                        cb()
                    } else {
                        self.stateText = "播放失败"
                        self.errorText = "打不开片源（网络或格式不支持），可点重试"
                    }
                }
            case .stopped:
                self.stateText = "已停止"
            default:
                self.stateText = ""
            }
        }
    }

    /// 卡在 buffering 超过 8 秒：重新定位到当前点，逼解码器重新出画面（最多踢 3 次）
    private func scheduleKick(_ tries: Int = 3) {
        guard tries > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self] in
            guard let self, self.player.state == .buffering, self.lastBufferingSince > 0 else { return }
            self.player.position = self.player.position
            self.lastBufferingSince = CACurrentMediaTime()
            self.scheduleKick(tries - 1)
        }
    }

    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        // VLC 一秒回调十几次，每次写 @Published 会让整页重算、画面发抖，这里限流到 10Hz
        let now = CACurrentMediaTime()
        if now - lastUIPush < 0.1 { return }
        lastUIPush = now

        let pos = Double(player.position)
        let cur = Double(player.time.intValue) / 1000.0
        let len = Double(player.media?.length.intValue ?? 0) / 1000.0
        if len > 1 { duration = len }

        var buf: Double = 0
        if let cf = cacheFraction {
            buf = cf()
        } else if expectedBytes > 0, player.responds(to: NSSelectorFromString("statistics")),
           let st = player.value(forKey: "statistics") as? NSObject,
           let rb = st.value(forKey: "demuxReadBytes") as? NSNumber,
           rb.doubleValue > 0 {
            buf = min(1.0, rb.doubleValue / Double(expectedBytes))
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if !self.isUserSeeking, !self.shouldSkipPosition(pos), abs(pos - self.position) > 0.0005 {
                // 位置往前走就记一下时刻：状态栏靠它判断「是真在播」还是「真卡住」
                if pos > self.position + 0.02 { self.lastAdvanceAt = now }
                self.position = pos
            }
            let c = self.fmt(cur)
            if self.currentText != c { self.currentText = c }
            let t = self.fmt(len)
            if self.totalText != t { self.totalText = t }
            let nb = min(1, max(pos, max(0, buf)))
            // 阈值放大：浅色缓存条一点点抖动会让整页重绘，看起来一抽一抽的
            if abs(nb - self.buffered) > 0.02 { self.buffered = nb }
        }
    }
}


import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// 让系统播放器（AVPlayer）能播飞牛的受保护直链。
/// 做法：给 AVURLAsset 换一个自定义 scheme（fnstream://），
/// 播放器发出的每个取流请求都被这里拦下来，换成真正带 `Authorization` 的 HTTP Range 请求，
/// 再把字节原样喂回去。系统播放器拿不到 token 的问题就绕过去了。
final class FnDirectLoader: NSObject, AVAssetResourceLoaderDelegate, FnCancelableLoader {

    static let scheme = "fnstream"
    static var diag = ""

    private var _cancelled = false
    private let cancelLock = NSLock()
    var cancelled: Bool {
        cancelLock.lock(); defer { cancelLock.unlock() }
        return _cancelled
    }
    /// 切集/退出时把还挂着的 HTTP 取流全部掐掉
    func cancel() {
        cancelLock.lock()
        _cancelled = true
        cancelLock.unlock()
        session.invalidateAndCancel()
    }

    private let remote: URL
    private let headers: [String: String]
    private let session: URLSession
    private let work = DispatchQueue(label: "fn.direct.serve")
    private let fileSize: Int64

    init(remote: URL, token: String, size: Int64) {
        self.remote = remote
        self.fileSize = size
        var h: [String: String] = ["User-Agent": "FnShare/1.0 (iPhone; iOS)"]
        if !token.isEmpty { h["Authorization"] = token }
        self.headers = h
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.httpMaximumConnectionsPerHost = 3
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: cfg)
        super.init()
    }

    /// 造一个带拦截器的 AVURLAsset，同时把 loader 返回给调用方持有（不持有会被释放掉）
    static func makeAsset(remote: URL, token: String, size: Int64) -> (AVURLAsset, FnDirectLoader) {
        var comps = URLComponents(url: remote, resolvingAgainstBaseURL: false)
        comps?.scheme = scheme
        let fake = comps?.url ?? remote
        let asset = AVURLAsset(url: fake)
        let loader = FnDirectLoader(remote: remote, token: token, size: size)
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "fn.direct.loader"))
        return (asset, loader)
    }

    private func rangeRequest(_ offset: Int64, _ length: Int64) -> URLRequest {
        var req = URLRequest(url: remote)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let end = offset + max(1, length) - 1
        req.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
        return req
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        // 放到独立串行队列里做阻塞式取数，不拖住系统回调线程
        work.async { [weak self] in
            self?.serve(loadingRequest)
        }
        return true
    }

    /// 一条 loadingRequest 可能同时要 contentInformation 和 data，两个都要处理，只填其中一个系统会一直等
    private func serve(_ req: AVAssetResourceLoadingRequest) {
        if let info = req.contentInformationRequest {
            info.contentLength = fileSize > 0 ? fileSize : 0
            if let ut = UTType(mimeType: FnDirectLoader.guessMime(remote)) { info.contentType = ut.identifier }
            info.isByteRangeAccessSupported = true
        }

        guard let dr = req.dataRequest else {
            if !req.isFinished && !req.isCancelled { req.finishLoading() }
            return
        }
        var offset = dr.requestedOffset
        var remaining = dr.requestsAllDataToEndOfResource ? Int64.max : Int64(dr.requestedLength)
        while remaining > 0 && !req.isCancelled && !req.isFinished && !cancelled {
            let chunk = min(remaining, Int64(4_194_304))
            let piece = fetchBytes(offset: offset, length: chunk)
            if piece.isEmpty {
                req.finishLoading(with: NSError(domain: "fn.direct", code: -1,
                                                userInfo: [NSLocalizedDescriptionKey: "取流失败"]))
                return
            }
            dr.respond(with: piece)
            offset += Int64(piece.count)
            remaining -= Int64(piece.count)
            if Int64(piece.count) < chunk { break }
        }
        if !req.isCancelled && !req.isFinished { req.finishLoading() }
    }

    private func fetchBytes(offset: Int64, length: Int64) -> Data {
        let sem = DispatchSemaphore(value: 0)
        var out = Data()
        session.dataTask(with: rangeRequest(offset, length)) { data, resp, _ in
            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let d = data, !d.isEmpty {
                FnDirectLoader.diag = "HTTP \(http.statusCode) \(d.count)B"
                if http.statusCode == 200, d.count > Int(length) {
                    out = Data(d.prefix(Int(length)))
                } else {
                    out = Data(d)
                }
            } else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                FnDirectLoader.diag = "取流失败 code=\(code)"
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 5)
        return out
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        // 拖动进度条时系统会取消旧请求，这里不用额外处理
    }

    static func totalLength(_ http: HTTPURLResponse) -> Int64 {
        if let cr = http.value(forHTTPHeaderField: "Content-Range"),
           let last = cr.split(separator: "/").last,
           let n = Int64(last.trimmingCharacters(in: .whitespaces)) {
            return n
        }
        return max(0, http.expectedContentLength)
    }

    static func guessMime(_ url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        default: return "video/mp4"
        }
    }
}
