import SwiftUI
import MobileVLCKit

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

    override init() {
        super.init()
        player.delegate = self
    }

    func open(_ url: URL, autoplay: Bool = true) {
        let media = VLCMedia(url: url)
        // SMB 直连播放：给够缓存才不卡；clock-jitter/synchro=0 在 SMB 上反而更容易抖
        media.addOption(":network-caching=2000")
        media.addOption(":file-caching=2000")
        // 开硬件解码（GPU），软解 4K/H.265 会明显卡顿
        media.addOption(":avcodec-hw=any")
        media.addOption(":no-video-title-show")
        // 内嵌字幕用系统字体，避免中文变成一串方块
        media.addOption(":freetype-font=PingFang SC")
        player.media = media
        finished = false
        buffered = 0
        if autoplay { player.play() }
    }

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
            case .buffering: self.stateText = "缓冲中"
            case .playing: self.stateText = "播放中"
            case .paused: self.stateText = "已暂停"
            case .ended: self.stateText = "已结束"; self.finished = true
            case .error: self.stateText = "播放出错"
            case .stopped: self.stateText = "已停止"
            default: self.stateText = ""
            }
        }
    }

    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        let pos = Double(player.position)
        let cur = player.time.stringValue
        let len = player.media?.length.stringValue ?? "00:00"
        var buf: Double = 0
        if player.responds(to: NSSelectorFromString("bufferingLevel")) {
            buf = Double((player.value(forKey: "bufferingLevel") as? NSNumber)?.floatValue ?? 0)
        }
        DispatchQueue.main.async {
            if !self.isUserSeeking { self.position = pos }
            self.currentText = cur
            self.totalText = len
            // VLC 的 bufferingLevel 是 0–100 的百分比，有少数版本给 0–1
            let b = buf > 1.0 ? buf / 100.0 : buf
            self.buffered = max(self.buffered, min(1, max(0, b)))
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

    func setAudioTrackID(_ id: Int) {
        guard player.responds(to: NSSelectorFromString("setCurrentAudioTrackIndex:")) else { return }
        player.perform(NSSelectorFromString("setCurrentAudioTrackIndex:"), with: NSNumber(value: id))
        // VLC 切音轨要等下一个关键帧才生效，重新定位一下立刻刷新
        nudgeAfterTrackSwitch()
    }

    func setSubtitleTrackID(_ id: Int) {
        guard player.responds(to: NSSelectorFromString("setCurrentVideoSubTitlesIndex:")) else { return }
        player.perform(NSSelectorFromString("setCurrentVideoSubTitlesIndex:"), with: NSNumber(value: id))
        nudgeAfterTrackSwitch()
    }

    private func nudgeAfterTrackSwitch() {
        let t = player.currentTime
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            self.player.currentTime = t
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
                    if seekStartPos == nil { seekStartPos = Double(controller.player.position) }
                    let base = seekStartPos ?? 0
                    let delta = Double(w) / Double(max(1, UIScreen.main.bounds.width)) * 240.0
                    seekTarget = min(1, max(0, base + delta / dur))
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

                // 横向快进：松手才真正跳过去
                if let t = seekTarget {
                    controller.seek(t)
                    seekValue = t
                    seekTarget = nil
                    seekStartPos = nil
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
                        controller.isUserSeeking = editing
                        if !editing { controller.seek(seekValue) }
                    })
                    .tint(.white)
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

                textItem("语言") { panel = .audio }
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
                    panelRow(text: tr.name.isEmpty ? "音轨 \(i + 1)" : cleanName(tr.name),
                             active: audioIndex == tr.id) {
                        controller.setAudioTrackID(tr.id)
                        audioIndex = tr.id
                        panel = .none
                        model.toast("已切换音轨：\(tr.name.isEmpty ? "音轨 \(i + 1)" : cleanName(tr.name))")
                    }
                }
            }
        }
        .padding(.bottom, 8)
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
        }
        .padding(.bottom, 8)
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
            toggleRow("投屏", isOn: $castOn)
            toggleRow("后台音频", isOn: $bgAudio)
            toggleRow("超级解码", isOn: $superDecode)
            toggleRow("长按倍速", isOn: $longPressBoost)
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
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(episodes.enumerated()), id: \.element.id) { i, ep in
                    panelRow(text: "\(i + 1). \(ep.name)", active: i == index) {
                        play(at: i)
                        panel = .none
                    }
                }
            }
        }
        .frame(maxHeight: 320)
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
        guard let url = FnUtils.smbURL(server: server,
                                       path: episodes[i].path,
                                       password: model.password(for: server)) else { return }
        controller.open(url)
        controller.setRate(rate)
        // 换清晰度时保持原来看到的位置
        if resume > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                controller.seek(resume)
            }
        }
        loadSubtitle(for: episodes[i])
    }

    private func playNext() {
        if index + 1 < episodes.count {
            play(at: index + 1)
        } else {
            controller.stateText = "最后一集"
        }
    }

    /// 加载同名外挂字幕：从 SMB 读出来 → 自动识别 UTF-8 / GBK(GB18030) → 转成 UTF-8 存本地 → 再挂给播放器
    /// 原来直接把 SMB 地址丢给 VLC，GBK 的字幕会被当 UTF-8 解，中文全变成一串方块
    private func loadSubtitle(for item: FileItem) {
        let stem = (item.path as NSString).deletingPathExtension
        let cands = ["srt", "ass", "ssa", "vtt"].map { stem + "." + $0 }
        let pwd = model.password(for: server)
        Task {
            for p in cands {
                let ok = await SMBStore.shared.exists(server: server, password: pwd, path: p)
                guard ok == true else { continue }
                do {
                    let data = try await SMBStore.shared.readData(server: server, password: pwd, path: p, maxSize: 20 * 1024 * 1024)
                    let text = PlayerView.decodeSubtitle(data)
                    let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                        .appendingPathComponent("字幕缓存", isDirectory: true)
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let dest = dir.appendingPathComponent((p as NSString).lastPathComponent)
                    if let d = text.data(using: .utf8) {
                        try? d.write(to: dest, options: .atomic)
                        await MainActor.run { controller.addExternalSubtitle(dest) }
                    }
                } catch { }
                return
            }
        }
    }

    static func decodeSubtitle(_ data: Data) -> String {
        if let s = String(data: data, encoding: .utf8), !s.contains("\u{FFFD}") { return s }
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let s = String(data: data, encoding: String.Encoding(rawValue: gb)) { return s }
        if let s = String(data: data, encoding: .utf16) { return s }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }

    private func close() {
        controller.stop()
        dismiss()
    }
}
