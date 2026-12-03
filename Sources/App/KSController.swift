import Foundation
import SwiftUI
import UIKit
import MobileVLCKit
import QuartzCore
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

    var isUserSeeking = false
    var fallbackHandler: ((String) -> Void)?
    /// 走本地缓存代理时，由代理直接给「已缓存到整片哪」的比例（比 statistics 准，也能看到预读窗口）
    var cacheFraction: (() -> Double)?
    private var usingHTTP = false
    var hwDecode = true
    var subtitleEncoding = "自动"

    private var expectedBytes: Int64 = 0
    private var duration: Double = 0
    private var lastUIPush: CFTimeInterval = 0
    private var lastBufferingSince: CFTimeInterval = 0
    private weak var host: KSPlayerHostView?

    // MARK: AVPlayer 内核（系统硬解，和飞牛「网盘直连播放」同一条路）
    enum Backend { case vlc, av }
    var backend: Backend = .vlc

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
    private var avLoader: FnDirectLoader?
    private var avRetried = false
    private var retryingAV = false
    private var avURL: URL?
    private var avToken: String = ""
    private var avSize: Int64 = 0
    private var avLastError: String = ""

    override init() {
        super.init()
        player.delegate = self
    }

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

    func openHTTP(_ url: URL, token: String, size: Int64 = 0, autoplay: Bool = true) {
        if backend == .av {
            avRetried = false
            openWithAV(url, token: token, size: size, autoplay: autoplay)
            return
        }
        usingHTTP = true
        let media = VLCMedia(url: url)
        media.addOption(":network-caching=2000")
        media.addOption(":file-caching=2000")
        media.addOption(":http-reconnect")
        media.addOption(":http-user-agent=Mozilla/5.0 (iPhone; iOS)")
        applyCommon(media)
        start(media, size: size, autoplay: autoplay)
    }

    func open(_ url: URL, autoplay: Bool = true, size: Int64 = 0) {
        backend = .vlc
        teardownAV()
        usingHTTP = false
        let media = VLCMedia(url: url)
        media.addOption(":network-caching=4000")
        media.addOption(":file-caching=1500")
        applyCommon(media)
        start(media, size: size, autoplay: autoplay)
    }

    private func applyCommon(_ media: VLCMedia) {
        media.addOption(":avcodec-hw=\(hwDecode ? "any" : "none")")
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
        lastBufferingSince = 0
        player.media = media
        attachIfPossible()
        if autoplay { player.play() }
    }

    func stop() {
        teardownAV()
        player.stop()
        player.media = nil
    }

    // MARK: 画面挂载

    func attach(to view: KSPlayerHostView) {
        host = view
        view.backgroundColor = .black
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

    // MARK: 播放控制

    func toggle() {
        if backend == .av {
            guard let p = avPlayer else { return }
            if p.rate > 0 { p.pause(); isPlaying = false } else { p.play(); isPlaying = true }
            return
        }
        if player.isPlaying { player.pause() } else { player.play() }
    }

    func seek(_ p: Double) {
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
        if backend == .av {
            seek(p)
            return
        }
        player.position = Float(max(0, min(1, p)))
        if !player.isPlaying { player.play() }
    }

    func setRate(_ r: Float) {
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
        if backend == .av {
            avLayer?.videoGravity = (ratio == "-1") ? .resizeAspectFill : .resizeAspect
            return
        }
        guard let v = player.drawable as? UIView else { return }
        v.contentMode = (ratio == "-1") ? .scaleAspectFill : .scaleAspectFit
    }

    func durationSeconds() -> Double {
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
        if backend == .av {
            guard let g = avLegibleGroup, let sel = avItem?.currentMediaSelection.selectedMediaOption(in: g),
                  let idx = g.options.firstIndex(of: sel) else { return -1 }
            return idx
        }
        guard player.responds(to: NSSelectorFromString("currentVideoSubTitlesIndex")) else { return -1 }
        return (player.value(forKey: "currentVideoSubTitlesIndex") as? NSNumber)?.intValue ?? -1
    }

    func setSubtitleTrackID(_ id: Int) {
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
        nudgeAfterTrackSwitch()
        trackToken += 1
    }

    func addExternalSubtitle(_ url: URL) {
        let sel = NSSelectorFromString("addPlaybackSlave:type:isSubtitle:")
        guard player.responds(to: sel), let imp = player.method(for: sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, NSURL, Int32, Bool) -> Void
        let fn = unsafeBitCast(imp, to: Fn.self)
        fn(player, sel, url as NSURL, 1, true)
        trackToken += 1
    }

    // MARK: - AVPlayer 内核实现（系统硬解，直连 HTTP）

    private func openWithAV(_ url: URL, token: String, size: Int64, autoplay: Bool) {
        teardownAV()
        avFallbackFired = false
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

        avURL = url
        avToken = token
        avSize = size

        // 系统播放器自己不带鉴权头。
        // 第一手：给 AVURLAsset 塞私有但稳定的 header 注入键，URL 保持原生 http（兼容性最好）
        // 第二手：换成自定义 scheme + 拦截器，替它逐段加 Authorization（第一手失败才用）
        let asset: AVURLAsset
        if avRetried {
            let pair = FnDirectLoader.makeAsset(remote: url, token: token)
            asset = pair.0
            avLoader = pair.1
        } else {
            var h: [String: String] = ["User-Agent": "FnShare/1.0 (iPhone; iOS)"]
            if !token.isEmpty { h["Authorization"] = token }
            asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": h])
            avLoader = nil
        }
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 25
        item.audioTimePitchAlgorithm = .timeDomain
        let p = AVPlayer(playerItem: item)
        p.automaticallyWaitsToMinimizeStalling = true
        avPlayer = p
        avItem = item
        attachIfPossible()
        observeAV(item: item, player: p)
        if autoplay { p.play(); isPlaying = true }
        if avRateMemory != 1 { p.defaultRate = avRateMemory }
    }

    private func observeAV(item: AVPlayerItem, player p: AVPlayer) {
        avStatusObs = item.observe(\.status, options: [.initial, .new]) { [weak self] it, _ in
            Task { @MainActor in
                guard let self else { return }
                switch it.status {
                case .readyToPlay:
                    if it.duration.isNumeric, it.duration.seconds > 0 { self.duration = it.duration.seconds }
                    self.stateText = self.isPlaying ? "播放中" : "已就绪"
                    self.trackToken += 1
                case .failed:
                    self.avFailed(it.error?.localizedDescription)
                default:
                    break
                }
            }
        }
        avTimeObserver = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 1000),
                                                   queue: .main) { [weak self] t in
            guard let self else { return }
            let secs = t.seconds
            guard secs.isFinite else { return }
            let total = (self.avItem?.duration.isNumeric == true) ? (self.avItem?.duration.seconds ?? 0) : self.duration
            if total > 0 { self.duration = total }
            self.isPlaying = p.rate > 0
            if !self.isUserSeeking, total > 0 { self.position = max(0, min(1, secs / total)) }
            let c = self.fmt(secs)
            if self.currentText != c { self.currentText = c }
            let tt = self.fmt(total)
            if self.totalText != tt { self.totalText = tt }
            var end = secs
            if let r = self.avItem?.loadedTimeRanges.last?.timeRangeValue {
                end = max(end, r.start.seconds + r.duration.seconds)
            }
            let b = total > 0 ? min(1, max(0, end / total)) : 0
            if abs(b - self.buffered) > 0.002 { self.buffered = b }

            // 读速与缓冲秒数：用来判断卡顿是「网速不够」还是「解码跟不上」
            let now = CACurrentMediaTime()
            let bufSec = end - secs
            let dt = now - self.avLastTick
            if dt >= 0.5, total > 0, self.expectedBytes > 0 {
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
                let st = String(format: "播放中 · 缓冲 %.1fs · %@", max(0, bufSec), sp)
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

    private func avFailed(_ msg: String?) {
        avLastError = msg ?? "未知原因"
        guard !avFallbackFired else { return }
        avFallbackFired = true
        // 第一手（原生 http + header 注入键）失败，先换第二手（自定义 scheme 拦截器）再试一次，
        // 两次都失败才退回 SMB，并把系统播放器给的真实原因带出去
        if !avRetried, !retryingAV {
            retryingAV = true
            let u = avURL, t = avToken, s = avSize
            teardownAV()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self else { return }
                self.avRetried = true
                self.retryingAV = false
                guard let u else { self.avFailedToSMB(); return }
                self.openWithAV(u, token: t, size: s, autoplay: true)
            }
            return
        }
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
                self.stateText = "缓冲中"
                if self.lastBufferingSince == 0 {
                    self.lastBufferingSince = CACurrentMediaTime()
                    self.scheduleKick()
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
                    self.stateText = "播放失败"
                    self.errorText = "打不开片源（网络或格式不支持），可点重试"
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
            if !self.isUserSeeking, abs(pos - self.position) > 0.0005 { self.position = pos }
            let c = self.fmt(cur)
            if self.currentText != c { self.currentText = c }
            let t = self.fmt(len)
            if self.totalText != t { self.totalText = t }
            let nb = min(1, max(pos, max(0, buf)))
            if abs(nb - self.buffered) > 0.002 { self.buffered = nb }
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
final class FnDirectLoader: NSObject, AVAssetResourceLoaderDelegate {

    static let scheme = "fnstream"

    private let remote: URL
    private let headers: [String: String]
    private let session: URLSession

    init(remote: URL, token: String) {
        self.remote = remote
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
    static func makeAsset(remote: URL, token: String) -> (AVURLAsset, FnDirectLoader) {
        var comps = URLComponents(url: remote, resolvingAgainstBaseURL: false)
        comps?.scheme = scheme
        let fake = comps?.url ?? remote
        let asset = AVURLAsset(url: fake)
        let loader = FnDirectLoader(remote: remote, token: token)
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "fn.direct.loader"))
        return (asset, loader)
    }

    private func headRequest() -> URLRequest {
        var req = URLRequest(url: remote)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        return req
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

        if let info = loadingRequest.contentInformationRequest {
            let task = session.dataTask(with: headRequest()) { data, resp, err in
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                    loadingRequest.finishLoading(with: NSError(domain: "fn.direct", code: code,
                                                               userInfo: [NSLocalizedDescriptionKey: "直链不可用 \(code)"]))
                    return
                }
                _ = data
                _ = err
                info.contentLength = FnDirectLoader.totalLength(http)
                info.isByteRangeAccessSupported = true
                let mime = http.mimeType ?? ""
                let type = mime.isEmpty || mime == "application/octet-stream"
                    ? FnDirectLoader.guessMime(self.remote)
                    : mime
                if let ut = UTType(mimeType: type) { info.contentType = ut.identifier }
                loadingRequest.finishLoading()
            }
            task.resume()
            return true
        }

        if let dr = loadingRequest.dataRequest {
            let offset = dr.requestedOffset
            let length = Int64(dr.requestedLength)
            let task = session.dataTask(with: rangeRequest(offset, length)) { data, resp, err in
                if let err {
                    loadingRequest.finishLoading(with: err)
                    return
                }
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                      let d = data, !d.isEmpty else {
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                    loadingRequest.finishLoading(with: NSError(domain: "fn.direct", code: code,
                                                               userInfo: [NSLocalizedDescriptionKey: "取流失败 \(code)"]))
                    return
                }
                dr.respond(with: d)
                loadingRequest.finishLoading()
            }
            task.resume()
            return true
        }

        loadingRequest.finishLoading()
        return true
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
