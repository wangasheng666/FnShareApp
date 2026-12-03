import Foundation
import SwiftUI
import UIKit
import KSPlayerDep

// MARK: - 画面宿主

/// 专门用来装 KSPlayer 的视频画面：任何挂上来的子视图都铺满自己
final class KSPlayerHostView: UIView {
    override func layoutSubviews() {
        super.layoutSubviews()
        for sub in subviews {
            sub.frame = bounds
        }
    }

    func attach(_ v: UIView) {
        v.frame = bounds
        if v.superview === self { return }
        subviews.forEach { $0.removeFromSuperview() }
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(v)
        setNeedsLayout()
    }
}

/// SwiftUI 里的视频画面容器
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

// MARK: - KSPlayer 控制层

/// 用 KSPlayer（FFmpeg 内核 + VideoToolbox 硬解）替换 VLC。
/// 对外保持和原 VLCController 一样的接口，播放页的 UI 基本不用改。
@MainActor
final class KSController: NSObject, ObservableObject {
    /// 当前播放器（每次换片重建）
    private(set) var playerLayer: KSPlayerLayer?
    /// 字幕模型（内嵌字幕与外挂字幕都挂到它上面）
    let subtitleModel = SubtitleModel()

    private weak var host: KSPlayerHostView?

    @Published var isPlaying = false
    /// 播放位置 0...1
    @Published var position: Double = 0
    /// 已缓存比例 0...1（时间条上那条灰的）
    @Published var buffered: Double = 0
    @Published var currentText = "00:00"
    @Published var totalText = "00:00"
    @Published var stateText = "准备中"
    @Published var finished = false
    /// 播放失败的原因（界面会弹出来给用户看）
    @Published var errorText: String?
    /// 当前应显示的字幕文字（我们自己画在画面上）
    @Published var subtitleText = ""
    /// 轨道解析完成的信号（+1 表示可以刷新音轨/字幕菜单了）
    @Published var trackToken = 0

    /// 用户在拖进度条：这段时间不跟着播放器时间跑
    var isUserSeeking = false
    /// 飞牛直出打不开时自动换共享直连（只触发一次，由播放页设置）
    var fallbackHandler: (() -> Void)?
    /// 当前这条是不是飞牛直出（只有直出失败才走兜底）
    private var usingHTTP = false
    /// 硬件解码开关（个别 10bit/H.265 硬解会黑屏，关掉即可）
    var hwDecode = true
    /// 兼容旧界面：KSPlayer 自己会把字幕解成文字，不需要再指定编码
    var subtitleEncoding = "自动"

    private var duration: Double = 0
    private var lastTick: CFTimeInterval = 0

    // MARK: 打开片源

    /// 飞牛影视 HTTP 直出：http://host:5666/v/api/v1/media/range/<media_guid>，带 Authorization 头
    func openHTTP(_ url: URL, token: String, size: Int64 = 0, autoplay: Bool = true) {
        usingHTTP = true
        start(url: url, token: token, autoplay: autoplay)
    }

    /// 兜底：直接把 SMB 地址交给 FFmpeg（服务端支持 smb 协议时可用）
    func open(_ url: URL, autoplay: Bool = true, size: Int64 = 0) {
        usingHTTP = false
        start(url: url, token: "", autoplay: autoplay)
    }

    private func start(url: URL, token: String, autoplay: Bool) {
        // 清掉上一部
        playerLayer?.delegate = nil
        playerLayer?.pause()
        playerLayer = nil
        position = 0
        buffered = 0
        duration = 0
        finished = false
        errorText = nil
        subtitleText = ""
        subtitleModel.selectedSubtitleInfo = nil
        currentText = "00:00"
        totalText = "00:00"
        stateText = "正在打开"
        isPlaying = false

        // 强制用 FFmpeg 内核（KSMEPlayer），不要先走 AVPlayer 再回落，
        // MKV / H.265 / 多音轨这些 AVPlayer 解不了，回落会白白多等好几秒。
        KSOptions.firstPlayerType = KSMEPlayer.self
        KSOptions.secondPlayerType = nil
        KSOptions.isSecondOpen = false
        // 关键修复：KSPlayer 默认会把 iPhone 的系统 HTTP 代理写进 http_proxy 环境变量，
        // FFmpeg 就会绕去代理连局域网 NAS，结果直接 avformat can't open input。
        // 这里是局域网直连，永远不要走代理。
        KSOptions.useSystemHTTPProxy = false
        for k in ["http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"] {
            unsetenv(k)
        }

        let options = KSOptions()
        // 关键：飞牛影视的取流接口必须带 Authorization 头
        if !token.isEmpty {
            options.appendHeader([
                "Authorization": token,
                "User-Agent": "FnShare/1.0 (iPhone; iOS)",
            ])
        }
        options.hardwareDecode = hwDecode
        options.autoSelectEmbedSubtitle = true
        // 局域网直连：缓冲 3 秒就开播，最多往后预读 120 秒，拖动更跟手
        options.preferredForwardBufferDuration = 3
        options.maxBufferDuration = 120
        options.isSeekedAutoPlay = true
        options.isAccurateSeek = false
        options.isLoopPlay = false

        let layer = KSPlayerLayer(url: url, isAutoPlay: autoplay, options: options, delegate: self)
        playerLayer = layer
        attachIfPossible()

        // 让字幕模型知道当前片源（之后好挂内嵌字幕与外挂字幕）
        Task { @MainActor [weak self] in
            self?.subtitleModel.url = url
        }
    }

    func stop() {
        playerLayer?.delegate = nil
        playerLayer?.pause()
        playerLayer?.stop()
        playerLayer = nil
    }

    // MARK: 画面挂载

    func attach(to host: KSPlayerHostView) {
        self.host = host
        attachIfPossible()
    }

    private var aspectFill = false

    private func attachIfPossible() {
        guard let host, let v = playerLayer?.player.view else { return }
        v.contentMode = aspectFill ? .scaleAspectFill : .scaleAspectFit
        host.attach(v)
    }

    // MARK: 播放控制

    func toggle() {
        guard let layer = playerLayer else { return }
        if layer.player.isPlaying {
            layer.pause()
        } else {
            layer.play()
        }
    }

    /// 按比例定位（0...1），松手后继续播
    func seek(_ p: Double) {
        guard let layer = playerLayer, duration > 0 else { return }
        let t = max(0, min(1, p)) * duration
        layer.seek(time: t, autoPlay: true, completion: { _ in })
    }

    /// 拖动过程中的跟手跳（不自动播放，减少黑屏闪烁）
    func scrubTo(_ p: Double) {
        guard let layer = playerLayer, duration > 0 else { return }
        let t = max(0, min(1, p)) * duration
        layer.seek(time: t, autoPlay: false, completion: { _ in })
    }

    func seekFinal(_ p: Double) {
        guard let layer = playerLayer, duration > 0 else { return }
        let t = max(0, min(1, p)) * duration
        layer.seek(time: t, autoPlay: true, completion: { _ in })
    }

    func setRate(_ r: Float) {
        playerLayer?.player.playbackRate = r
    }

    /// 画面比例：铺满 = 填充；其它按原始比例
    func setAspect(_ ratio: String?) {
        guard let v = playerLayer?.player.view else { return }
        if ratio == "-1" {
            v.contentMode = .scaleAspectFill
        } else {
            v.contentMode = .scaleAspectFit
        }
    }

    func durationSeconds() -> Double { max(0, duration) }

    // MARK: 音轨

    func audioTrackList() -> [(id: Int, name: String)] {
        guard let player = playerLayer?.player else { return [] }
        let tracks = player.tracks(mediaType: .audio)
        return tracks.map { t in
            let name = t.name.isEmpty ? (t.languageCode ?? "") : t.name
            return (id: Int(t.trackID), name: name)
        }
    }

    func setAudioTrackID(_ id: Int) {
        guard let player = playerLayer?.player else { return }
        let tracks = player.tracks(mediaType: .audio)
        guard let t = tracks.first(where: { Int($0.trackID) == id }) else { return }
        player.select(track: t)
        trackToken += 1
    }

    func currentAudio() -> Int {
        guard let player = playerLayer?.player else { return -1 }
        let tracks = player.tracks(mediaType: .audio)
        if let t = tracks.first(where: { $0.isEnabled }) { return Int(t.trackID) }
        return -1
    }

    // MARK: 字幕

    func subtitleTrackList() -> [(id: Int, name: String)] {
        return subtitleModel.subtitleInfos.enumerated().map { i, info in
            (id: i, name: info.name)
        }
    }

    func currentSubtitle() -> Int {
        guard let sel = subtitleModel.selectedSubtitleInfo else { return -1 }
        return subtitleModel.subtitleInfos.firstIndex(where: { $0.subtitleID == sel.subtitleID }) ?? -1
    }

    func setSubtitleTrackID(_ id: Int) {
        if id < 0 {
            subtitleModel.selectedSubtitleInfo = nil
            subtitleText = ""
            return
        }
        let infos = subtitleModel.subtitleInfos
        guard infos.indices.contains(id) else { return }
        subtitleModel.selectedSubtitleInfo = infos[id]
    }

    /// 挂外挂字幕（本地 UTF-8 的 srt 文件），挂上就自动选中
    func addExternalSubtitle(_ url: URL) {
        let ds = URLSubtitleDataSouce(urls: [url])
        subtitleModel.addSubtitle(dataSouce: ds)
        if let first = ds.infos.first {
            subtitleModel.selectedSubtitleInfo = first
        }
    }

    private func refreshSubtitleText() {
        let text = subtitleModel.parts
            .compactMap { $0.text?.string }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n")
        if text != subtitleText { subtitleText = text }
    }

    // MARK: 时间格式化

    private func fmt(_ t: Double) -> String {
        let s = max(0, Int(t))
        let h = s / 3600
        let m = (s % 3600) / 60
        let sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }
}

// MARK: - KSPlayerLayerDelegate

extension KSController: KSPlayerLayerDelegate {
    func player(layer: KSPlayerLayer, state: KSPlayerState) {
        switch state {
        case .initialized:
            stateText = "准备中"
        case .preparing:
            stateText = "正在打开"
        case .readyToPlay:
            stateText = "播放中"
            attachIfPossible()
            trackToken += 1
            loadEmbeddedSubtitles(layer)
        case .buffering:
            stateText = "缓冲中"
        case .bufferFinished:
            stateText = "播放中"
            attachIfPossible()
        case .paused:
            stateText = "已暂停"
        case .playedToTheEnd:
            stateText = "已结束"
            finished = true
        case .error:
            stateText = "播放出错"
        }
        isPlaying = layer.player.isPlaying
    }

    /// 内嵌字幕要等一会儿再挂：有些字幕是跟着视频流一起解出来的，readyToPlay 时还没准备好
    private func loadEmbeddedSubtitles(_ layer: KSPlayerLayer) {
        guard let ds = layer.player.subtitleDataSouce else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, self.playerLayer === layer else { return }
            self.subtitleModel.addSubtitle(dataSouce: ds)
            if self.subtitleModel.selectedSubtitleInfo == nil, layer.options.autoSelectEmbedSubtitle {
                self.subtitleModel.selectedSubtitleInfo = ds.infos.first { $0.isEnabled }
            }
            self.trackToken += 1
        }
    }

    func player(layer: KSPlayerLayer, currentTime: TimeInterval, totalTime: TimeInterval) {
        guard totalTime.isFinite, totalTime > 1 else { return }
        duration = totalTime
        let p = max(0, min(1, currentTime / totalTime))
        if !isUserSeeking, abs(p - position) > 0.0005 { position = p }
        let ct = fmt(currentTime)
        if ct != currentText { currentText = ct }
        let tt = fmt(totalTime)
        if tt != totalText { totalText = tt }

        // 灰色缓存条：用「已经能播到哪儿」来算，真实反映缓冲进度
        let playable = layer.player.playableTime
        var b = playable.isFinite && playable > 0 ? min(1, playable / totalTime) : p
        if !b.isFinite { b = p }
        b = max(p, b)
        if abs(b - buffered) > 0.002 { buffered = b }

        // 字幕：按当前时间取这一句
        _ = subtitleModel.subtitle(currentTime: currentTime)
        refreshSubtitleText()
    }

    func player(layer: KSPlayerLayer, finish error: Error?) {
        if let error {
            // 飞牛直出打不开（401 头没生效 / 代理 / Range 问题）时，立刻自动换共享直连，
            // 不要让用户对着一片黑看到弹窗
            if usingHTTP, let fb = fallbackHandler {
                fallbackHandler = nil
                usingHTTP = false
                errorText = nil
                stateText = "切换片源…"
                fb()
                return
            }
            errorText = error.localizedDescription
            stateText = "播放失败"
        }
    }

    func player(layer: KSPlayerLayer, bufferedCount: Int, consumeTime: TimeInterval) {
        // 缓冲统计，暂不展示
    }
}
