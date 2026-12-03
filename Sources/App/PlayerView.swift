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
    /// http://192.168.31.162:5666/v/api/v1/media/range/<media_guid>，必须带 Authorization 头。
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
        DispatchQueue.main.async {
            if !self.isUserSeeking, abs(pos - self.position) > 0.0005 { self.position = pos }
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

// MARK: - 播放器界面

enum PlayerPanel: Equatable {
    case none, audio, subtitle, quality, settings, episodes
}

struct PlayerView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    let server: ServerConfig
    let episodes: [FileItem]
    @State private var index: Int

    @StateObject private var controller = VLCController()
    @State private var seekValue: Double = 0
    @State private var rate: Float = 1
    @State private var started = false
    @State private var locked = false
    @State private var showControls = true
    /// 锁屏后：整层控制条隐藏，只留一颗锁按钮；点画面再让锁按钮出现 / 消失
    @State private var lockButtonVisible = true
    @State private var panel: PlayerPanel = .none
    @State private var subtitleOn = false
    @State private var subIndex = -1
    @State private var audioIndex = -1
    @State private var quality = "无损 原片"
    @State private var sound = "标准音效"
    @State private var aspect = "原始比例"
    @State private var videoScale: Double = 1.0
    @State private var longPressBoost = true
    @State private var castOn = false
    @State private var bgAudio = true
    @State private var superDecode = true
    @State private var boostRate: Float?
    /// 是否已经出过第一帧画面（出了就不再显示缓冲圈，避免一直挡住画面中间）
    @State private var firstFrame = false
    /// 横向拖动快进时预览的目标位置（0...1），松手才真正跳
    @State private var seekTarget: Double?
    /// 开始横向拖动时的位置
    @State private var seekStartPos: Double?
    /// 上一次「边拖边跳」的时间（限流 6Hz）
    @State private var lastScrubSeek: CFTimeInterval = 0
    /// 底栏滑条是否正在拖动
    @State private var sliderEditing = false
    /// 内嵌字幕编码（自动 / UTF-8 / GB18030 / Big5），改了会重开片源
    @State private var subEncoding = "自动"
    /// 硬件解码开关（个别片源硬解会画面定格，关掉改软解）
    @State private var hwDecode = true
    /// 走飞牛影视 HTTP 直出（局域网可用时更稳，MKV/H.265/多音轨都交给同一套解析）
    @State private var useFnPlay = true
    /// 当前片子的飞牛影视音轨（用于把「音轨 1/2」换成真实语言）
    @State private var fnAudios: [FnMedia.FnAudioTrack] = []
    /// 当前片子的飞牛影视字幕
    @State private var fnSubs: [FnMedia.FnSubtitle] = []
    /// 影视直出兜底标记（8 秒未出画面就退回 SMB）
    @State private var fnFallbackTag: String = ""
    /// 长按倍速：真的按住多久倍速多久，松手才恢复
    @State private var boosting = false
    @State private var longPressTimer: Timer?
    @State private var downloading = false
    @State private var dlProgress: Double = 0
    @State private var dlSpeed: String = ""
    /// 上下滑动切集时画面的跟手位移
    @State private var dragOffset: CGSize = .zero

    init(server: ServerConfig, episodes: [FileItem], startIndex: Int) {
        self.server = server
        self.episodes = episodes
        _index = State(initialValue: max(0, min(startIndex, max(0, episodes.count - 1))))
    }

    private var current: FileItem? { episodes.indices.contains(index) ? episodes[index] : nil }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VLCVideoView(player: controller.player)
                .ignoresSafeArea()
                .scaleEffect(videoScale)

            // 交互层：整屏铺满，永远压在画面之上、控制条之下
            // 单击 = 显隐控制层（锁屏时显隐锁按钮）；控制层隐藏时上下滑动 = 切上一集 / 下一集
            Color.clear
                .contentShape(Rectangle())
                .gesture(playGesture)

            if showControls && !locked {
                leftRail
                VStack(spacing: 0) {
                    topBar
                    if panel != .none { panelArea }
                    Spacer()
                    bottomBar
                }
            }

            if locked && lockButtonVisible {
                VStack {
                    Spacer()
                    Button {
                        locked = false
                        lockButtonVisible = false
                        showControls = true
                    } label: {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.white)
                            .padding(12)
                            .background(.black.opacity(0.5), in: Circle())
                    }
                    .padding(.bottom, 40)
                }
            }

            // 还没出第一帧时给个小缓冲圈，放在画面上方，不挡中间
            if !firstFrame && (controller.stateText == "缓冲中" || controller.stateText == "正在打开") {
                ProgressView().tint(.white).scaleEffect(0.9)
                    .padding(8)
                    .background(.black.opacity(0.35), in: Circle())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 100)
                    .allowsHitTesting(false)
            }

            // 横向拖动快进时的目标时间提示
            if let t = seekTarget {
                VStack(spacing: 4) {
                    Text(t >= controller.position ? "快进" : "快退")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.8))
                    Text(timeText(t))
                        .font(.system(size: 18, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .allowsHitTesting(false)
            }

            // 下载进度
            if downloading {
                VStack(alignment: .leading, spacing: 6) {
                    Text("正在下载 \(current?.name ?? "")")
                        .font(.system(size: 12))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.22))
                            Capsule().fill(FnColor.blue)
                                .frame(width: max(0, g.size.width * dlProgress))
                        }
                    }
                    .frame(height: 6)
                    HStack {
                        Text("\(Int(dlProgress * 100))%")
                        Spacer()
                        Text(dlSpeed)
                    }
                    .font(.system(size: 11)).monospacedDigit()
                    .foregroundStyle(.white.opacity(0.75))
                }
                .padding(12)
                .frame(width: 270)
                .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 90)
                .allowsHitTesting(false)
            }
        }
        // 跟手：上下拖动时整页轻微跟随
        .offset(y: dragOffset.height)
        .statusBarHidden(true)
        .task { startIfNeeded() }
        .onChange(of: controller.position) { _, newValue in
            if !controller.isUserSeeking { seekValue = newValue }
            if newValue > 0.0001 { firstFrame = true }
        }
        .onChange(of: controller.stateText) { _, st in
            if st == "播放中" { firstFrame = true }
            if st == "正在打开" { firstFrame = false }
        }
        .onChange(of: controller.finished) { _, finished in
            if finished { playNext() }
        }
        .onAppear { controller.setRate(rate) }
        .onChange(of: hwDecode) { _, v in
            controller.hwDecode = v
            reopenCurrent()
            model.toast(v ? "已改用硬件解码" : "已改用软件解码")
        }
    }

    private func timeText(_ p: Double) -> String {
        let dur = controller.durationSeconds()
        let s = max(0, Int(p * dur))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    // MARK: 手势（单击显隐控制层 / 上下滑动切换上一集下一集，像短视频那样）

    /// 一个手势同时管「单击」和「上下滑」：
    /// minimumDistance 用 0，位移小于 12 就当单击，避免两套手势互相抢导致点击没反应
    private var playGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                let w = v.translation.width
                let h = v.translation.height
                // 手指基本没动：开始计时，按住 0.4 秒进入长按倍速
                if abs(w) < 12 && abs(h) < 12 {
                    if longPressBoost && !boosting && longPressTimer == nil {
                        longPressTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { _ in
                            DispatchQueue.main.async {
                                guard longPressBoost else { return }
                                boosting = true
                                boostRate = rate
                                controller.setRate(2)
                                model.toast("2 倍速播放中，松开手指恢复")
                            }
                        }
                    }
                    return
                }
                cancelLongPressTimer()
                guard !locked else { return }

                if abs(w) > abs(h) {
                    // 横向滑动 = 快进 / 快退（全宽约 4 分钟）
                    let dur = controller.durationSeconds()
                    guard dur > 1 else { return }
                    if seekStartPos == nil {
                        seekStartPos = Double(controller.player.position)
                        // 一开始拖就标记为「用户在定位」，进度条别跟播放头抢
                        controller.isUserSeeking = true
                    }
                    let base = seekStartPos ?? 0
                    let delta = Double(w) / Double(max(1, UIScreen.main.bounds.width)) * 240.0
                    let t = min(1, max(0, base + delta / dur))
                    seekTarget = t
                    seekValue = t
                    // 跟手预览：最多 6Hz 真跳一次，画面跟着手指走又不至于把 SMB 拖死
                    let now = CACurrentMediaTime()
                    if now - lastScrubSeek > 0.16 {
                        lastScrubSeek = now
                        controller.scrubTo(t)
                    }
                } else if !showControls {
                    dragOffset = CGSize(width: 0, height: h * 0.35)
                }
            }
            .onEnded { v in
                cancelLongPressTimer()
                if boosting {
                    controller.setRate(boostRate ?? rate)
                    boosting = false
                    boostRate = nil
                }

                let h = v.translation.height
                let w = v.translation.width
                let moved = max(abs(h), abs(w)) > 12

                // 拖了但没形成定位（比如时长还没解析出来），把定位标记清掉，进度条恢复跟随
                if seekTarget == nil, controller.isUserSeeking {
                    controller.isUserSeeking = false
                    seekStartPos = nil
                }

                // 横向快进：松手做最终精确定位
                if let t = seekTarget {
                    controller.seekFinal(t)
                    seekValue = t
                    seekTarget = nil
                    seekStartPos = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        controller.isUserSeeking = false
                    }
                    return
                }

                if !moved {
                    // 单击画面
                    withAnimation(.easeInOut(duration: 0.18)) {
                        if locked {
                            lockButtonVisible.toggle()
                        } else {
                            showControls.toggle()
                            panel = .none
                        }
                    }
                    dragOffset = .zero
                    return
                }

                // 拖动：只有「控制层隐藏且未锁屏」才允许上下切换
                guard !showControls, !locked else {
                    withAnimation(.easeOut(duration: 0.15)) { dragOffset = .zero }
                    return
                }

                let predicted = v.predictedEndTranslation.height
                if h < -80 || predicted < -220 {
                    playNext()
                } else if h > 80 || predicted > 220 {
                    playPrevious()
                }
                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { dragOffset = .zero }
            }
    }

    private func cancelLongPressTimer() {
        longPressTimer?.invalidate()
        longPressTimer = nil
    }

    private func playPrevious() {
        if index > 0 {
            play(at: index - 1)
        } else {
            controller.stateText = "第一集"
        }
    }

    // MARK: 顶栏

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { close() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 1) {
                Text(current?.name ?? "—")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("第 \(index + 1) / \(episodes.count) 集")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.6))
            }

            Spacer()

            Button { panel = (panel == .episodes ? .none : .episodes) } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 17))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .background(
            LinearGradient(colors: [.black.opacity(0.72), .clear], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .top)
        )
    }

    // MARK: 左侧竖排

    private var leftRail: some View {
        VStack(spacing: 14) {
            railButton(icon: "bolt.fill", title: "流畅播") {
                model.toast("已切到流畅模式，重新进入播放器生效")
            }
            railButton(icon: "lock.fill", title: "锁屏") {
                withAnimation(.easeInOut(duration: 0.18)) {
                    locked = true
                    showControls = false
                    // 锁上后锁按钮一起隐藏，点画面才会再出现
                    lockButtonVisible = false
                }
            }
            railButton(icon: "arrow.down.circle", title: downloading ? "下载中" : "下载") {
                downloadCurrent()
            }
            Spacer()
        }
        .padding(.top, 70)
        .padding(.leading, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .allowsHitTesting(showControls)
    }

    private func railButton(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 16))
                Text(title).font(.system(size: 10))
            }
            .foregroundStyle(.white.opacity(0.92))
            .frame(width: 46, height: 46)
            .background(.black.opacity(0.34), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: 底栏

    private var bottomBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Text(controller.currentText)
                    .font(.system(size: 11)).monospacedDigit()
                    .foregroundStyle(.white.opacity(0.85))
                VStack(spacing: 2) {
                    // 已缓存进度（灰色那条）
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.16))
                            Capsule().fill(Color.white.opacity(0.45))
                                .frame(width: max(0, g.size.width * controller.buffered))
                        }
                    }
                    .frame(height: 3)
                    .padding(.horizontal, 14)

                    Slider(value: $seekValue, in: 0...1, onEditingChanged: { editing in
                        sliderEditing = editing
                        controller.isUserSeeking = editing
                        if !editing { controller.seekFinal(seekValue) }
                    })
                    .tint(.white)
                    .onChange(of: seekValue) { _, v in
                        // 拖滑条时也跟手出画面（限流，别把 SMB 拖垮）
                        guard sliderEditing else { return }
                        let now = CACurrentMediaTime()
                        if now - lastScrubSeek > 0.16 {
                            lastScrubSeek = now
                            controller.scrubTo(v)
                        }
                    }
                }
                Text(controller.totalText)
                    .font(.system(size: 11)).monospacedDigit()
                    .foregroundStyle(.white.opacity(0.85))
            }

            HStack(spacing: 0) {
                Button { play(at: index - 1) } label: {
                    Image(systemName: "backward.end.fill").font(.system(size: 18))
                }
                .disabled(index <= 0)
                .opacity(index <= 0 ? 0.4 : 1)
                .frame(width: 54)

                Button { controller.toggle() } label: {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 26))
                        .frame(width: 64, height: 44)
                }
                .frame(width: 64)

                Button { play(at: index + 1) } label: {
                    Image(systemName: "forward.end.fill").font(.system(size: 18))
                }
                .disabled(index >= episodes.count - 1)
                .opacity(index >= episodes.count - 1 ? 0.4 : 1)
                .frame(width: 54)

                Spacer(minLength: 4)

                textItem(currentLanguageLabel.isEmpty ? "语言" : currentLanguageLabel) { panel = .audio }
                textItem(rate == 1 ? "倍速" : "\(fmtRate(rate))x") { cycleRate() }
                textItem("字幕") { panel = .subtitle }
                textItem(quality) { panel = .quality }
                Button { panel = .settings } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 16))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
            }
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 22)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.86)], startPoint: .top, endPoint: .bottom))
    }

    private func textItem(_ t: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 7)
                .frame(height: 32)
        }
        .buttonStyle(.plain)
    }

    // MARK: 面板

    @ViewBuilder
    private var panelArea: some View {
        HStack {
            Spacer()
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(panelTitle)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.white)
                    Spacer()
                    if panel == .subtitle {
                        Toggle("", isOn: $subtitleOn)
                            .labelsHidden()
                            .tint(FnColor.blue)
                            .onChange(of: subtitleOn) { _, on in
                                if on {
                                    let id = subIndex >= 0 ? subIndex : (controller.subtitleTrackIDs().first ?? 0)
                                    controller.setSubtitleTrackID(id)
                                    subIndex = id
                                } else {
                                    controller.setSubtitleTrackID(-1)
                                    subIndex = -1
                                }
                            }
                    }
                    Button { panel = .none } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                switch panel {
                case .audio: audioPanel
                case .subtitle: subtitlePanel
                case .quality: qualityPanel
                case .settings: settingsPanel
                case .episodes: episodesPanel
                case .none: EmptyView()
                }
            }
            .frame(width: 300)
            .background(Color(hex: 0x161618).opacity(0.94), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.trailing, 10)
            .padding(.top, 8)
        }
    }

    private var panelTitle: String {
        switch panel {
        case .audio: return "请选择当前视频"
        case .subtitle: return "字幕"
        case .quality: return "画质与音效"
        case .settings: return "播放设置"
        case .episodes: return "选集"
        case .none: return ""
        }
    }

    private var audioPanel: some View {
        VStack(spacing: 0) {
            let list = controller.audioTrackList()
            if list.isEmpty {
                panelRow(text: "暂无可切换音轨", active: false) { panel = .none }
            } else {
                ForEach(Array(list.enumerated()), id: \.offset) { i, tr in
                    let label = audioLabel(i, tr)
                    panelRow(text: label,
                             active: audioIndex == tr.id) {
                        controller.setAudioTrackID(tr.id)
                        audioIndex = tr.id
                        panel = .none
                        model.toast("已切换音轨：\(label)")
                    }
                }
            }
            Text("音轨语言来自视频文件的语言标签；若显示「音轨 1/2」，说明该文件没写语言信息，请按顺序试听切换")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .padding(.horizontal, 14)
                .padding(.top, 6)
        }
        .padding(.bottom, 8)
    }

    /// 把 VLC 给的音轨名翻成看得懂的中文：Chinese/Mandarin/中文 → 中文
    static func languageLabel(_ raw: String) -> String {
        let n = raw.lowercased()
        if n.isEmpty || n == "track" || n.hasPrefix("track ") { return "" }
        if n.contains("chinese") || n.contains("mandarin") || n.contains("cantonese")
            || n.hasPrefix("chi") || n.hasPrefix("zho") || n.contains("中文") || n.contains("国语")
            || n.contains("普通话") || n.contains("粤语") || n.contains("國語") { return "中文" }
        if n.contains("english") || n.hasPrefix("eng") || n.contains("英文") || n.contains("英语") { return "英文" }
        if n.contains("japanese") || n.hasPrefix("jpn") || n.contains("日语") || n.contains("日語") { return "日语" }
        if n.contains("korean") || n.hasPrefix("kor") || n.contains("韩语") || n.contains("韓語") { return "韩语" }
        if n.contains("french") || n.hasPrefix("fra") || n.hasPrefix("fre") { return "法语" }
        if n.contains("german") || n.hasPrefix("deu") || n.hasPrefix("ger") { return "德语" }
        if n.contains("spanish") || n.hasPrefix("spa") { return "西班牙语" }
        return ""
    }

    func trackLabel(_ raw: String, index: Int) -> String {
        let lang = Self.languageLabel(raw)
        let cleaned = cleanName(raw)
        if !lang.isEmpty {
            let extra = cleaned.isEmpty ? "" : " · \(cleaned)"
            return "\(lang)\(extra)"
        }
        return cleaned.isEmpty ? "音轨 \(index)" : cleaned
    }

    /// 优先用飞牛影视解出的音轨语言（kor / chi / eng …），比 VLC 自己猜的准
    private func audioLabel(_ i: Int, _ tr: (id: Int, name: String)) -> String {
        if i < fnAudios.count {
            let a = fnAudios[i]
            let lang = Self.languageLabel(a.language)
            if !lang.isEmpty {
                var text = lang
                if a.channels == 6 { text += " · 5.1" }
                else if a.channels == 8 { text += " · 7.1" }
                else if a.channels == 2 { text += " · 立体声" }
                if !a.codec.isEmpty { text += " · \(a.codec.uppercased())" }
                return text
            }
        }
        return trackLabel(tr.name, index: i + 1)
    }

    /// 当前正在用的音轨语言名，没有就返回空
    private var currentLanguageLabel: String {
        let list = controller.audioTrackList()
        let cur = audioIndex >= 0 ? audioIndex : controller.currentAudio()
        if let tr = list.first(where: { $0.id == cur }) {
            let lang = Self.languageLabel(tr.name)
            if !lang.isEmpty { return lang }
        }
        return ""
    }

    private var subtitlePanel: some View {
        VStack(spacing: 0) {
            panelRow(text: "关闭字幕", active: subIndex < 0) {
                controller.setSubtitleTrackID(-1)
                subIndex = -1
                subtitleOn = false
                panel = .none
            }
            let list = controller.subtitleTrackList()
            if list.isEmpty {
                panelRow(text: "暂无字幕（同名字幕文件会自动加载）", active: false) { panel = .none }
            } else {
                ForEach(Array(list.enumerated()), id: \.offset) { i, tr in
                    panelRow(text: tr.name.isEmpty ? "字幕 \(i + 1)" : cleanName(tr.name), active: subIndex == tr.id) {
                        controller.setSubtitleTrackID(tr.id)
                        subIndex = tr.id
                        subtitleOn = true
                        panel = .none
                    }
                }
            }

            Divider().background(Color.white.opacity(0.1)).padding(.vertical, 4)
            Text("内嵌字幕编码")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.5))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.bottom, 4)
            ForEach(["自动", "UTF-8", "GB18030", "Big5"], id: \.self) { enc in
                panelRow(text: "编码：\(enc)", active: subEncoding == enc) {
                    panel = .none
                    guard subEncoding != enc else { return }
                    subEncoding = enc
                    controller.subtitleEncoding = enc
                    reopenCurrent()
                    model.toast("字幕编码：\(enc)，已按当前进度重开")
                }
            }
            Text("内嵌字幕出现一串「口」就是编码认错了，逐个别试一下；外挂字幕程序会自动识别，不用调这里")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .padding(.horizontal, 14)
                .padding(.top, 6)
        }
        .padding(.bottom, 8)
    }

    /// 按当前进度重开片源（切字幕编码、需要重新初始化解码器时用）
    private func reopenCurrent() {
        let p = Double(controller.player.position)
        // 走统一的取流逻辑（飞牛影视直出优先，失败退回 SMB）
        play(at: index, resume: p)
        seekValue = p
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            let cur = controller.currentSubtitle()
            if subtitleOn, cur >= 0 { subIndex = cur }
        }
    }

    private var qualityPanel: some View {
        VStack(spacing: 0) {
            ForEach(qualityOptions, id: \.self) { q in
                panelRow(text: q, active: quality == q) {
                    quality = q
                    panel = .none
                    model.toast("原片无损直连播放，不切换片源")
                }
            }
            Divider().background(Color.white.opacity(0.1)).padding(.vertical, 4)
            ForEach(["标准音效", "至臻影音", "清晰人声", "超重低音", "立体环绕"], id: \.self) { s in
                panelRow(text: s, active: sound == s) { sound = s }
            }
            Text("始终按原始文件直链播放，清晰度就是片源本身的清晰度")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .padding(.horizontal, 14)
                .padding(.top, 6)
        }
        .padding(.bottom, 10)
    }

    private let qualityOptions = ["无损 原片", "超清 1080P", "高清 720P", "流畅 480P"]

    private var settingsPanel: some View {
        VStack(spacing: 0) {
            toggleRow("飞牛影视直出", isOn: $useFnPlay)
            toggleRow("投屏", isOn: $castOn)
            toggleRow("后台音频", isOn: $bgAudio)
            toggleRow("超级解码", isOn: $superDecode)
            toggleRow("硬件解码", isOn: $hwDecode)
            toggleRow("长按倍速", isOn: $longPressBoost)

            Button {
                panel = .none
                reopenCurrent()
                model.toast("已重载画面，回到原进度继续播")
            } label: {
                HStack {
                    Text("画面卡住？重载画面")
                        .font(.system(size: 14))
                        .foregroundStyle(FnColor.blue)
                    Spacer()
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13))
                        .foregroundStyle(FnColor.blue)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .buttonStyle(.plain)

            Text("硬解在个别 10bit/H.265 片源上会「只出声不出画」，关掉它改用软解即可")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .padding(.horizontal, 14)
                .padding(.bottom, 6)

            Divider().background(Color.white.opacity(0.1)).padding(.vertical, 4)
            HStack {
                Text("画面比例").font(.system(size: 14)).foregroundStyle(.white.opacity(0.85))
                Spacer()
                Menu {
                    ForEach(["原始比例", "16:9", "4:3", "铺满"], id: \.self) { a in
                        Button(a) {
                            aspect = a
                            switch a {
                            case "16:9": controller.setAspect("16:9")
                            case "4:3": controller.setAspect("4:3")
                            case "铺满": controller.setAspect("-1")
                            default: controller.setAspect(nil)
                            }
                        }
                    }
                } label: {
                    Text(aspect).font(.system(size: 13)).foregroundStyle(.white.opacity(0.7))
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)

            HStack {
                Text("画面大小").font(.system(size: 14)).foregroundStyle(.white.opacity(0.85))
                Slider(value: $videoScale, in: 0.8...1.8)
                    .tint(.white)
            }
            .padding(.horizontal, 14)
        }
        .padding(.bottom, 10)
    }

    private var episodesPanel: some View {
        // 打开选集时直接把正在播的那一集滚到面板正中间
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(episodes.enumerated()), id: \.element.id) { i, ep in
                        panelRow(text: "\(i + 1). \(ep.name)", active: i == index) {
                            play(at: i)
                            panel = .none
                        }
                        .id(ep.id)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 320)
            .onAppear {
                scrollEpisodesToCurrent(proxy)
            }
        }
    }

    private func scrollEpisodesToCurrent(_ proxy: ScrollViewProxy) {
        guard episodes.indices.contains(index) else { return }
        let target = episodes[index].id
        // 等面板布局完再滚，否则算出来的位置是 0
        DispatchQueue.main.async {
            proxy.scrollTo(target, anchor: .center)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                proxy.scrollTo(target, anchor: .center)
            }
        }
    }

    private func panelRow(text: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(text)
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
                Spacer()
                if active {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(FnColor.blue)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(active ? Color.white.opacity(0.10) : Color.white.opacity(0.04),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
        }
        .buttonStyle(.plain)
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title).font(.system(size: 14)).foregroundStyle(.white.opacity(0.85))
            Spacer()
            Toggle("", isOn: isOn).labelsHidden().tint(FnColor.blue)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: 动作

    private func cleanName(_ s: String) -> String {
        s.replacingOccurrences(of: " (", with: " ")
    }

    private func fmtRate(_ r: Float) -> String {
        r == r.rounded() ? String(Int(r)) : String(format: "%.1f", r)
    }

    private func cycleRate() {
        let rates: [Float] = [1, 1.25, 1.5, 2, 3, 0.5, 0.75]
        let i = rates.firstIndex(of: rate) ?? 0
        rate = rates[(i + 1) % rates.count]
        controller.setRate(rate)
        model.toast("\(fmtRate(rate)) 倍速")
    }

    private func startIfNeeded() {
        guard !started else { return }
        started = true
        play(at: index)
        // 等轨道解析出来后，把当前音轨/字幕的 id 对上下拉菜单
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            audioIndex = controller.currentAudio()
            subIndex = controller.currentSubtitle()
            if subIndex >= 0 { subtitleOn = true }
        }
    }

    /// 下载当前视频到 App 的 Documents/下载/（文件 App 里能看到），带进度和速度，不限大小
    private func downloadCurrent() {
        guard let cur = current, !downloading else { return }
        downloading = true
        dlProgress = 0
        dlSpeed = ""
        model.toast("开始下载：\(cur.name)")

        let pwd = model.password(for: server)
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("下载", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(cur.name)

        var lastTime = Date().timeIntervalSince1970
        var lastBytes: Int64 = 0

        Task {
            do {
                try await SMBStore.shared.download(
                    server: server,
                    password: pwd,
                    path: cur.path,
                    to: dest
                ) { received, total in
                    DispatchQueue.main.async {
                        if total > 0 { self.dlProgress = min(0.999, Double(received) / Double(total)) }
                        let now = Date().timeIntervalSince1970
                        if now - lastTime >= 0.5 {
                            let bps = Double(received - lastBytes) / max(0.001, now - lastTime)
                            self.dlSpeed = ByteCountFormatter.string(fromByteCount: Int64(bps), countStyle: .file) + "/s"
                            lastTime = now
                            lastBytes = received
                        }
                    }
                }
                await MainActor.run {
                    self.downloading = false
                    self.dlProgress = 1
                    model.toast("已下载到「下载/\(cur.name)」")
                }
            } catch {
                await MainActor.run {
                    self.downloading = false
                    model.toast("下载失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func play(at i: Int, resume: Double = 0) {
        guard episodes.indices.contains(i) else { return }
        index = i
        seekValue = resume
        firstFrame = false
        fnAudios = []
        fnSubs = []
        let item = episodes[i]

        // 先按飞牛影视直出解析（局域网直连 HTTP + Range，比 SMB 稳），拿不到再退回 SMB
        controller.stateText = useFnPlay ? "正在解析片源" : "准备中"
        Task {
            var info: FnMedia.FnStreamInfo? = nil
            if useFnPlay {
                info = await FnMedia.shared.stream(for: item, server: server, password: model.password(for: server))
            }
            await MainActor.run {
                if let st = info, let u = st.playURL, !st.token.isEmpty {
                    fnAudios = st.audios
                    fnSubs = st.subtitles
                    controller.openHTTP(u, token: st.token, size: st.size)
                    if resume > 0 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                            controller.seek(resume)
                        }
                    }
                    // 飞牛这条路 8 秒还没出画面，就自动退回 SMB，避免「点了没反应」
                    let playingTag = "fn|\(item.path)"
                    fnFallbackTag = playingTag
                    DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                        guard fnFallbackTag == playingTag, !firstFrame else { return }
                        openViaSMB(item: item, resume: resume, reason: "影视直出超时")
                    }
                } else {
                    openViaSMB(item: item, resume: resume, reason: nil)
                }
                controller.setRate(rate)
                loadSubtitle(for: item)
            }
        }
    }

    /// SMB 直连兜底（原来的路径）
    private func openViaSMB(item: FileItem, resume: Double, reason: String?) {
        guard let url = FnUtils.smbURL(server: server,
                                       path: item.path,
                                       password: model.password(for: server)) else { return }
        fnFallbackTag = ""
        controller.open(url, size: item.size)
        if resume > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                controller.seek(resume)
            }
        }
        if let r = reason {
            model.toast("\(r)，已退回共享直连")
        }
    }

    private func playNext() {
        if index + 1 < episodes.count {
            play(at: index + 1)
        } else {
            controller.stateText = "最后一集"
        }
    }

    /// 加载外挂字幕：
    /// 1) 在视频同目录里找「同名前缀」的字幕（支持 xxx.srt / xxx.chs.srt / xxx.中文.srt / xxx.zh-CN.srt）
    /// 2) 从 SMB 读出来，多编码试解（UTF-8 / GB18030 / Big5 / UTF-16）挑最像中文的
    /// 3) 统一存成本地 UTF-8 再挂给 VLC，避免 GBK 被当 UTF-8 解出一串方块
    private func loadSubtitle(for item: FileItem) {
        let parent = (item.path as NSString).deletingLastPathComponent
        let file = (item.path as NSString).lastPathComponent
        let stem = (file as NSString).deletingPathExtension
        let pwd = model.password(for: server)
        Task {
            // 先试飞牛影视自带的字幕（服务端已解好，不会出现「口」字乱码）
            if await loadFnSubtitle(for: item) { return }
            let files = (try? await SMBStore.shared.list(server: server, password: pwd, path: parent)) ?? []
            let exts = ["srt", "ass", "ssa", "vtt"]
            var cands = files.filter { it in
                guard !it.isDirectory else { return false }
                let n = it.name.lowercased()
                guard exts.contains((it.name as NSString).pathExtension.lowercased()) else { return false }
                return n.hasPrefix(stem.lowercased())
            }
            // 中文优先：chs / chi / zh / 中文 / sc / 简体
            func zhScore(_ n: String) -> Int {
                let l = n.lowercased()
                if l.contains("chs") || l.contains("chi") || l.contains("zh") || l.contains("中文") || l.contains("简体") || l.contains("简中") { return 2 }
                if l.contains("eng") || l.contains("英文") { return 0 }
                return 1
            }
            cands.sort { zhScore($0.name) > zhScore($1.name) }

            for f in cands {
                do {
                    let data = try await SMBStore.shared.readData(server: server, password: pwd, path: f.path, maxSize: 20 * 1024 * 1024)
                    let text = PlayerView.decodeSubtitle(data)
                    guard !text.isEmpty else { continue }
                    let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                        .appendingPathComponent("字幕缓存", isDirectory: true)
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let dest = dir.appendingPathComponent(f.name)
                    if let d = text.data(using: .utf8) {
                        try? d.write(to: dest, options: .atomic)
                        await MainActor.run {
                            controller.addExternalSubtitle(dest)
                            subtitleOn = true
                            // 外挂字幕挂上去后 VLC 会自动选中，把面板的勾对到真实字幕 id 上
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                                let cur = controller.currentSubtitle()
                                if cur >= 0 {
                                    subIndex = cur
                                } else if let first = controller.subtitleTrackList().first {
                                    subIndex = first.id
                                }
                            }
                        }
                    }
                } catch { }
                return
            }
        }
    }

    /// 用飞牛影视里已有的字幕（服务端已解成 vtt，转 srt 再挂给 VLC），中文优先
    private func loadFnSubtitle(for item: FileItem) async -> Bool {
        guard useFnPlay else { return false }
        guard let info = await FnMedia.shared.stream(for: item, server: server,
                                                    password: model.password(for: server)),
              !info.subtitles.isEmpty else { return false }
        func score(_ s: FnMedia.FnSubtitle) -> Int {
            var v = 0
            let l = (s.language + " " + s.title).lowercased()
            if l.contains("chi") || l.contains("zho") || l.contains("zh") || l.contains("中文")
                || l.contains("chs") || l.contains("简") { v += 3 }
            if l.contains("eng") || l.contains("english") { v -= 2 }
            if s.isExternal { v += 1 }
            if s.isBitmap { v -= 5 }        // PGS 图形字幕转不出文字
            return v
        }
        let sorted = info.subtitles.sorted { score($0) > score($1) }
        for s in sorted {
            guard !s.isBitmap, !s.guid.isEmpty else { continue }
            guard let srt = await FnMedia.shared.subtitleSRT(host: info.host, token: info.token, guid: s.guid),
                  !srt.isEmpty else { continue }
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("字幕缓存", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent("fn_\((item.name as NSString).deletingPathExtension).srt")
            try? Data(srt.utf8).write(to: dest, options: .atomic)
            await MainActor.run {
                controller.addExternalSubtitle(dest)
                subtitleOn = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    if let first = controller.subtitleTrackList().first { subIndex = first.id }
                }
            }
            return true
        }
        return false
    }

    /// 多编码试解 + 打分，挑最像正常中文的那一份（GBK/GB18030、Big5、UTF-16 都试）
    static func decodeSubtitle(_ data: Data) -> String {
        var body = data
        // 去掉 UTF-8 BOM
        if body.count >= 3 && body[0] == 0xEF && body[1] == 0xBB && body[2] == 0xBF {
            body = body.subdata(in: 3..<body.count)
        }
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        let gbEnc = String.Encoding(rawValue: gb)

        var candidates: [String] = []
        if let s = String(data: body, encoding: .utf8) { candidates.append(s) }
        if let s = String(data: body, encoding: gbEnc) { candidates.append(s) }
        if let s = String(data: body, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))) { candidates.append(s) }
        if let s = String(data: body, encoding: .utf16LittleEndian) { candidates.append(s) }
        if let s = String(data: body, encoding: .utf16) { candidates.append(s) }

        var best = ""
        var bestScore = -Double.greatestFiniteMagnitude
        for c in candidates {
            let score = subtitleScore(c)
            if score > bestScore {
                bestScore = score
                best = c
            }
        }
        if best.isEmpty { best = String(data: body, encoding: .isoLatin1) ?? "" }
        return best
    }

    /// 中文越多分越高，替换符/控制字符越多分越低
    static func subtitleScore(_ s: String) -> Double {
        if s.isEmpty { return -1e9 }
        var score = 0.0
        for ch in s {
            if ch == "\u{FFFD}" { score -= 8; continue }
            guard let v = ch.unicodeScalars.first?.value else { continue }
            if ch == "\n" || ch == "\r" || ch == "\t" { continue }
            if v < 0x20 { score -= 6; continue }
            if (0x4E00...0x9FFF).contains(v) { score += 3 }        // 汉字
            else if (0x3000...0x303F).contains(v) { score += 2 }    // 中文标点
            else if (0xFF00...0xFFEF).contains(v) { score += 1 }    // 全角字符
            else if v < 0x80 { score += 1 }                          // ASCII
            else { score += 0.5 }
        }
        return score
    }

    private func close() {
        controller.stop()
        dismiss()
    }
}
