import Foundation
import SwiftUI
import UIKit
import MobileVLCKit
import QuartzCore

// MARK: - 画面宿主

final class KSPlayerHostView: UIView {
    override func layoutSubviews() {
        super.layoutSubviews()
        for sub in subviews { sub.frame = bounds }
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
    var fallbackHandler: (() -> Void)?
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
        usingHTTP = false
        let media = VLCMedia(url: url)
        media.addOption(":network-caching=1500")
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
        lastBufferingSince = 0
        player.media = media
        attachIfPossible()
        if autoplay { player.play() }
    }

    func stop() {
        player.stop()
        player.media = nil
    }

    // MARK: 画面挂载

    func attach(to view: KSPlayerHostView) {
        host = view
        view.backgroundColor = .black
        if (player.drawable as? UIView) !== view { player.drawable = view }
    }

    private func attachIfPossible() {
        guard let host else { return }
        attach(to: host)
    }

    // MARK: 播放控制

    func toggle() {
        if player.isPlaying { player.pause() } else { player.play() }
    }

    func seek(_ p: Double) {
        player.position = Float(max(0, min(1, p)))
        if !player.isPlaying && !finished { player.play() }
    }

    func scrubTo(_ p: Double) {
        let t = Float(max(0, min(1, p)))
        if abs(t - player.position) > 0.0015 { player.position = t }
    }

    func seekFinal(_ p: Double) {
        player.position = Float(max(0, min(1, p)))
        if !player.isPlaying { player.play() }
    }

    func setRate(_ r: Float) {
        if r > 0 { player.rate = r }
    }

    func setAspect(_ ratio: String?) {
        guard let v = player.drawable as? UIView else { return }
        v.contentMode = (ratio == "-1") ? .scaleAspectFill : .scaleAspectFit
    }

    func durationSeconds() -> Double {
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
        guard player.responds(to: NSSelectorFromString("currentVideoSubTitlesIndex")) else { return -1 }
        return (player.value(forKey: "currentVideoSubTitlesIndex") as? NSNumber)?.intValue ?? -1
    }

    func setSubtitleTrackID(_ id: Int) {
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
                    fb()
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
