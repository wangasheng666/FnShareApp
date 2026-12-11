import SwiftUI
import MobileVLCKit
import QuartzCore

// MARK: - VLC 控制层

final class VLCController: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    let player = VLCMediaPlayer()

    @Published var isPlaying = false
    @Published var position: Double = 0
    @Published var currentText: String = "00:00"
    @Published var totalText: String = "00:00"
    @Published var finished = false
    @Published var stateText: String = "准备中"
    /// 已缓存百分比（时间条上那条灰色）
    @Published var buffered: Double = 0

    var isUserSeeking = false
    /// 上一次往 UI 推时间的时间戳（限流用）
    private var lastUIPush: CFTimeInterval = 0
    /// 当前文件大小（用来算时间条上的「已缓存」灰条）
    var expectedBytes: Int64 = 0
    /// 内嵌字幕编码：自动 / UTF-8 / GB18030 / Big5
    var subtitleEncoding: String = "自动"
    /// 硬件解码（VideoToolbox）。某些 10bit/H.265 片子硬解会「只出声不出画」，关掉用软解
    var hwDecode = true
    /// 进入 buffering 状态的时刻，用来做卡死自救
    private var lastBufferingSince: CFTimeInterval = 0

    override init() {
        super.init()
        player.delegate = self
    }

    func open(_ url: URL, autoplay: Bool = true, size: Int64 = 0) {
        let media = VLCMedia(url: url)
        expectedBytes = size
        // SMB 直连播放：缓存要够（防断流），但也不能过大，否则每次定位都要等很久才出画面
        media.addOption(":network-caching=1200")
        media.addOption(":file-caching=1200")
        // 注意：别再开 clock-synchro=0 / clock-jitter=0。
        // 关掉时钟校正后，视频时钟一旦跑偏就永久等不到对帧，表现为「画面定格、声音照走」。
        media.addOption(":avcodec-hw=\(hwDecode ? "any" : "none")")
        // 只丢晚到的帧，保留正常节奏
        media.addOption(":drop-late-frames")
        media.addOption(":no-video-title-show")
        // 内嵌字幕字体：优先给绝对字体文件路径，光给家族名 freetype 有时找不到，中文就渲成一串「口」
        media.addOption(":freetype-font=\(VLCController.subtitleFont)")
        media.addOption(":freetype-fontsize=26")
        media.addOption(":freetype-rel-fontsize=16")
        // 内嵌字幕编码：自动之外的选项由用户在字幕面板里选，重开片源生效
        if subtitleEncoding != "自动" {
            media.addOption(":subsdec-encoding=\(subtitleEncoding)")
        } else {
            // 自动模式：让 VLC 先按 UTF-8 试解，失败再按系统编码
            media.addOption(":subsdec-autodetect-utf8")
        }
        player.media = media
        finished = false
        buffered = 0
        lastBufferingSince = 0
        if autoplay { player.play() }
    }

    /// 飞牛影视 HTTP 直出播放（替掉 SMB）：地址形如
    /// http://<NAS 局域网 IP>:5666/v/api/v1/media/range/<media_guid>，必须带 Authorization 头。
    func openHTTP(_ url: URL, token: String, size: Int64 = 0, autoplay: Bool = true) {
        let media = VLCMedia(url: url)
        expectedBytes = size
        // 局域网 HTTP 比 SMB 快且支持 Range，缓存可以放大一点，拖动更顺
        media.addOption(":network-caching=3000")
        media.addOption(":file-caching=3000")
        // 带鉴权头（libvlc 的 http 访问支持 http-header-fields 输入选项）
        media.addOption(":http-header-fields=Authorization: \(token)")
        media.addOption(":http-user-agent=Mozilla/5.0 (iPhone; iOS)")
        media.addOption(":http-reconnect")
        media.addOption(":avcodec-hw=\(hwDecode ? "any" : "none")")
        media.addOption(":drop-late-frames")
        media.addOption(":no-video-title-show")
        media.addOption(":freetype-font=\(VLCController.subtitleFont)")
        media.addOption(":freetype-fontsize=26")
        media.addOption(":freetype-rel-fontsize=16")
        if subtitleEncoding != "自动" {
            media.addOption(":subsdec-encoding=\(subtitleEncoding)")
        } else {
            media.addOption(":subsdec-autodetect-utf8")
        }
        player.media = media
        finished = false
        buffered = 0
        lastBufferingSince = 0
        if autoplay { player.play() }
    }

    /// 内嵌字幕字体：优先用系统字体文件（VLC 的 freetype 认文件路径最稳）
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

    func toggle() {
        if player.isPlaying { player.pause() } else { player.play() }
    }

    /// 抽帧预览专用：小缓存 + 关音频。
    /// 原来的 :network-caching=4000 意味着每次定位都要等 4 秒缓冲，SMB 上根本等不到，
    /// 表现出来就是「拖到某一帧画面卡住不动」。
    func openForScrub(_ url: URL, autoplay: Bool = true) {
        let media = VLCMedia(url: url)
        media.addOption(":network-caching=320")
        media.addOption(":file-caching=320")
        media.addOption(":no-audio")
        media.addOption(":clock-jitter=0")
        media.addOption(":clock-synchro=0")
        media.addOption(":no-video-title-show")
        player.media = media
        finished = false
        if autoplay { player.play() }
    }

    func stop() { player.stop() }

    func seek(_ p: Double) { player.position = Float(max(0, min(1, p))) }

    /// 边拖边跟手：拖动过程中低频真跳（由调用方限流），画面才会跟着手指走
    func scrubTo(_ p: Double) {
        let t = Float(max(0, min(1, p)))
        // 位置差别太小就不跳，省掉一次无意义的 SMB 重新读
        if abs(t - player.position) > 0.0015 { player.position = t }
    }

    /// 松手后的最终定位：先跳到目标点，再微调一下让解码器重新出图
    func seekFinal(_ p: Double) {
        let t = Float(max(0, min(1, p)))
        player.position = t
        if !player.isPlaying { player.play() }
    }

    func setRate(_ r: Float) { player.rate = r }

    func setAspect(_ ratio: String?) {
        guard player.responds(to: NSSelectorFromString("setVideoAspectRatio:")) else { return }
        player.perform(NSSelectorFromString("setVideoAspectRatio:"), with: ratio)
    }

    // MARK: VLCMediaPlayerDelegate

    func mediaPlayerStateChanged(_ aNotification: Notification) {
        let st = player.state
        DispatchQueue.main.async {
            self.isPlaying = (st == .playing)
            switch st {
            case .opening: self.stateText = "正在打开"
            case .buffering:
                self.stateText = "缓冲中"
                // 卡在缓冲里超过 8 秒就自己踢一脚，避免画面永久定格、声音还在走
                if self.lastBufferingSince == 0 {
                    self.lastBufferingSince = CACurrentMediaTime()
                    self.scheduleKick()
                }
            case .playing: self.stateText = "播放中"; self.lastBufferingSince = 0
            case .paused: self.stateText = "已暂停"
            case .ended: self.stateText = "已结束"; self.finished = true
            case .error: self.stateText = "播放出错"
            case .stopped: self.stateText = "已停止"
            default: self.stateText = ""
            }
        }
    }

    /// 缓冲卡死自救：还停在 buffering 就重新定位到当前点，逼解码器重新出画面（最多连踢 3 次）
    private func scheduleKick(_ tries: Int = 3) {
        guard tries > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) {
            guard self.player.state == .buffering, self.lastBufferingSince > 0 else { return }
            let p = self.player.position
            self.player.position = p
            self.lastBufferingSince = CACurrentMediaTime()
            self.scheduleKick(tries - 1)
        }
    }

    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        // VLC 这个回调一秒能来十几次，每次都往 @Published 里塞会让整个播放页重算，画面就一顿一顿。
        // 限流到 10Hz，且值没变就不发布。
        let now = CACurrentMediaTime()
        if now - lastUIPush < 0.1 { return }
        lastUIPush = now

        let pos = Double(player.position)
        let cur = player.time.stringValue
        let len = player.media?.length.stringValue ?? "00:00"
        var buf: Double = 0
        // 灰条 = 已经读到哪儿了。VLC 的 bufferingLevel 在 iOS 上基本不更新（永远是 0），
        // 所以改用「已解复用字节数 / 文件总大小」来算，直连播放时这个值跟缓存进度是同步的。
        // 注意：部分 MobileVLCKit 版本没把 statistics 暴露给 Swift，这里用 responds 保护着取。
        if expectedBytes > 0, player.responds(to: NSSelectorFromString("statistics")),
           let st = player.value(forKey: "statistics") as? NSObject,
           let rb = st.value(forKey: "demuxReadBytes") as? NSNumber,
           rb.doubleValue > 0 {
            buf = min(1.0, rb.doubleValue / Double(expectedBytes))
        }
        if buf <= 0, player.responds(to: NSSelectorFromString("bufferingLevel")) {
            let raw = Double((player.value(forKey: "bufferingLevel") as? NSNumber)?.floatValue ?? 0)
            buf = raw > 1.0 ? raw / 100.0 : raw
        }
        // 位置真的在往前走：说明是边播边缓冲，别让状态栏一直卡在「缓冲中」骗人
        if player.state == .buffering, !isUserSeeking, pos > Double(position) + 0.05 {
            DispatchQueue.main.async {
                self.stateText = "播放中"
                self.isPlaying = true
                self.lastBufferingSince = 0
            }
        }
        DispatchQueue.main.async {
            if self.currentText != cur { self.currentText = cur }
            if self.totalText != len { self.totalText = len }
            // 灰条至少要盖住播放头
            let nb = min(1, max(pos, max(0, buf)))
            if abs(nb - self.buffered) > 0.002 { self.buffered = nb }
        }
    }

    // MARK: 字幕 / 音轨（用 ObjC 选择子做兼容）

    func subtitleCount() -> Int {
        guard player.responds(to: NSSelectorFromString("videoSubTitlesIndexes")) else { return 0 }
        return (player.value(forKey: "videoSubTitlesIndexes") as? [Any])?.count ?? 0
    }

    func subtitleTitles() -> [String] {
        guard player.responds(to: NSSelectorFromString("videoSubTitlesNames")) else { return [] }
        return (player.value(forKey: "videoSubTitlesNames") as? [String]) ?? []
    }

    func currentSubtitle() -> Int {
        guard player.responds(to: NSSelectorFromString("currentVideoSubTitlesIndex")) else { return -1 }
        return (player.value(forKey: "currentVideoSubTitlesIndex") as? NSNumber)?.intValue ?? -1
    }

    func setSubtitle(_ index: Int) {
        guard player.responds(to: NSSelectorFromString("setCurrentVideoSubTitlesIndex:")) else { return }
        player.perform(NSSelectorFromString("setCurrentVideoSubTitlesIndex:"), with: NSNumber(value: index))
    }

    func audioCount() -> Int {
        guard player.responds(to: NSSelectorFromString("audioTrackIndexes")) else { return 0 }
        return (player.value(forKey: "audioTrackIndexes") as? [Any])?.count ?? 0
    }

    /// 真正的音轨 id 列表：菜单里的第几项 ≠ 音轨 id，切音轨必须传 id
    func audioTrackIDs() -> [Int] {
        guard player.responds(to: NSSelectorFromString("audioTrackIndexes")) else { return [] }
        let raw = player.value(forKey: "audioTrackIndexes") as? [NSNumber] ?? []
        return raw.map { $0.intValue }
    }

    /// 可切换的音轨（过滤掉 id = -1 的「Disable」项，那一项就是没声音）
    func audioTrackList() -> [(id: Int, name: String)] {
        let ids = audioTrackIDs()
        let names = audioTitles()
        var out: [(Int, String)] = []
        for (i, id) in ids.enumerated() where id >= 0 {
            let nm = names.indices.contains(i) ? names[i] : ""
            out.append((id, nm))
        }
        return out
    }

    func subtitleTrackIDs() -> [Int] {
        guard player.responds(to: NSSelectorFromString("videoSubTitlesIndexes")) else { return [] }
        let raw = player.value(forKey: "videoSubTitlesIndexes") as? [NSNumber] ?? []
        return raw.map { $0.intValue }
    }

    /// 可切换的字幕（同样过滤 -1 = 关闭）
    func subtitleTrackList() -> [(id: Int, name: String)] {
        let ids = subtitleTrackIDs()
        let names = subtitleTitles()
        var out: [(Int, String)] = []
        for (i, id) in ids.enumerated() where id >= 0 {
            let nm = names.indices.contains(i) ? names[i] : ""
            out.append((id, nm))
        }
        return out
    }

    /// 调 ObjC 的 `setXxx:(int)` 方法。注意参数是 int（原始类型），
    /// 之前用 perform(with: NSNumber) 传对象是错的——参数根本没被正确传进去，
    /// 所以菜单显示「已切换」，声音却一点没变。这里按 int ABI 直接调。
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
        // 切音轨 VLC 有时要等下一次解码边界才生效，重新定位一下让它立刻换
        nudgeAfterTrackSwitch()
        // 校验 + 重试：0.5s / 1.2s 各查一次，没换成再设一次
        retryAudioSwitch(target: id, tries: 2)
    }

    private func retryAudioSwitch(target: Int, tries: Int) {
        guard tries > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if self.currentAudio() != target {
                _ = self.callIntSetter("setCurrentAudioTrackIndex:", value: target)
                self.nudgeAfterTrackSwitch()
                self.retryAudioSwitch(target: target, tries: tries - 1)
            }
        }
    }

    func setSubtitleTrackID(_ id: Int) {
        _ = callIntSetter("setCurrentVideoSubTitlesIndex:", value: id)
        nudgeAfterTrackSwitch()
    }

    private func nudgeAfterTrackSwitch() {
        let p = player.position
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            self.player.position = p
        }
    }

    /// 当前片源时长（秒）
    func durationSeconds() -> Double {
        let ms = player.media?.length.intValue ?? 0
        return max(0, Double(ms) / 1000.0)
    }

    func audioTitles() -> [String] {
        guard player.responds(to: NSSelectorFromString("audioTrackNames")) else { return [] }
        return (player.value(forKey: "audioTrackNames") as? [String]) ?? []
    }

    func currentAudio() -> Int {
        guard player.responds(to: NSSelectorFromString("currentAudioTrackIndex")) else { return -1 }
        return (player.value(forKey: "currentAudioTrackIndex") as? NSNumber)?.intValue ?? -1
    }

    func setAudio(_ index: Int) {
        guard player.responds(to: NSSelectorFromString("setCurrentAudioTrackIndex:")) else { return }
        player.perform(NSSelectorFromString("setCurrentAudioTrackIndex:"), with: NSNumber(value: index))
    }

    func addExternalSubtitle(_ url: URL) {
        if player.responds(to: NSSelectorFromString("addPlaybackSlave:type:isSubtitle:")) {
            let sel = NSSelectorFromString("addPlaybackSlave:type:isSubtitle:")
            typealias Fn = @convention(c) (AnyObject, Selector, NSURL, Int32, Bool) -> Void
            guard let imp = player.method(for: sel) else { return }
            let fn = unsafeBitCast(imp, to: Fn.self)
            fn(player, sel, url as NSURL, 1, true)
        }
    }
}

// MARK: - 视频画面

struct VLCVideoView: UIViewRepresentable {
    let player: VLCMediaPlayer

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
        view.clipsToBounds = true
        player.drawable = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if (player.drawable as? UIView) !== uiView {
            player.drawable = uiView
        }
    }
}

