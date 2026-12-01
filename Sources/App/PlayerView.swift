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

    var isUserSeeking = false

    override init() {
        super.init()
        player.delegate = self
    }

    func open(_ url: URL, autoplay: Bool = true) {
        let media = VLCMedia(url: url)
        media.addOption(":network-caching=4000")
        media.addOption(":file-caching=4000")
        media.addOption(":clock-jitter=0")
        media.addOption(":clock-synchro=0")
        media.addOption(":no-video-title-show")
        player.media = media
        finished = false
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
        DispatchQueue.main.async {
            if !self.isUserSeeking { self.position = pos }
            self.currentText = cur
            self.totalText = len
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
    @State private var quality = "超清 1080P"
    @State private var sound = "标准音效"
    @State private var aspect = "原始比例"
    @State private var videoScale: Double = 1.0
    @State private var longPressBoost = true
    @State private var castOn = false
    @State private var bgAudio = true
    @State private var superDecode = true
    @State private var boostRate: Float?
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
                .onTapGesture {
                    if locked {
                        // 锁屏时不弹控制条，只让锁按钮出现 / 消失
                        withAnimation(.easeInOut(duration: 0.18)) { lockButtonVisible.toggle() }
                        return
                    }
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showControls.toggle()
                        panel = .none
                    }
                }
                .onLongPressGesture(minimumDuration: 0.4, pressing: { pressing in
                    guard longPressBoost else { return }
                    if pressing {
                        boostRate = rate
                        controller.setRate(2)
                    } else if let old = boostRate {
                        controller.setRate(old)
                        boostRate = nil
                    }
                }, perform: {})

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

            if controller.stateText == "缓冲中" || controller.stateText == "正在打开" {
                ProgressView().tint(.white).scaleEffect(1.3)
            }

            // 手势层：只有「控制层隐藏、未锁屏」时整屏生效，上下滑动切换上一集 / 下一集
            if !showControls && !locked && panel == .none {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(switchGesture)
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.18)) { showControls = true }
                    }
                    // 隐藏控制条时也保留「长按倍速」，不让手势层吃掉它
                    .onLongPressGesture(minimumDuration: 0.4, pressing: { pressing in
                        guard longPressBoost else { return }
                        if pressing {
                            boostRate = rate
                            controller.setRate(2)
                        } else if let old = boostRate {
                            controller.setRate(old)
                            boostRate = nil
                        }
                    }, perform: {})
            }
        }
        // 跟手：上下拖动时整页轻微跟随
        .offset(y: dragOffset.height)
        .statusBarHidden(true)
        .task { startIfNeeded() }
        .onChange(of: controller.position) { _, newValue in
            if !controller.isUserSeeking { seekValue = newValue }
        }
        .onChange(of: controller.finished) { _, finished in
            if finished { playNext() }
        }
        .onAppear { controller.setRate(rate) }
    }

    // MARK: 手势（上下滑动切换上一集 / 下一集，像短视频那样）

    private var switchGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { v in
                let h = v.translation.height
                // 只取纵向，拖动时整页跟着走一点点，手感更顺
                dragOffset = CGSize(width: 0, height: h * 0.35)
            }
            .onEnded { v in
                let h = v.translation.height
                let predicted = v.predictedEndTranslation.height
                if h < -80 || predicted < -220 {
                    // 上滑：下一集
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { dragOffset = .zero }
                    playNext()
                } else if h > 80 || predicted > 220 {
                    // 下滑：上一集
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { dragOffset = .zero }
                    playPrevious()
                } else {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) { dragOffset = .zero }
                }
            }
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
            railButton(icon: "arrow.down.circle", title: "下载") {
                model.toast("iOS 端暂不支持离线缓存")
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
                Slider(value: $seekValue, in: 0...1, onEditingChanged: { editing in
                    controller.isUserSeeking = editing
                    if !editing { controller.seek(seekValue) }
                })
                .tint(.white)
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
                textItem(quality.contains("1080") ? "超清" : quality) { panel = .quality }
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
                                controller.setSubtitle(on ? max(0, subIndex) : -1)
                                subIndex = on ? max(0, subIndex) : -1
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
            let titles = controller.audioTitles()
            let names = titles.isEmpty ? ["音轨 1"] : titles
            ForEach(Array(names.enumerated()), id: \.offset) { i, name in
                panelRow(text: name.isEmpty ? "音轨 \(i + 1)" : cleanName(name),
                         active: audioIndex == i || (audioIndex < 0 && i == 0)) {
                    controller.setAudio(i)
                    audioIndex = i
                    panel = .none
                }
            }
        }
        .padding(.bottom, 8)
    }

    private var subtitlePanel: some View {
        VStack(spacing: 0) {
            panelRow(text: "关闭字幕", active: subIndex < 0) {
                controller.setSubtitle(-1)
                subIndex = -1
                subtitleOn = false
                panel = .none
            }
            let titles = controller.subtitleTitles()
            if titles.isEmpty {
                panelRow(text: "内嵌字幕", active: subIndex >= 0) {
                    controller.setSubtitle(0)
                    subIndex = 0
                    subtitleOn = true
                    panel = .none
                }
            } else {
                ForEach(Array(titles.enumerated()), id: \.offset) { i, name in
                    panelRow(text: name.isEmpty ? "字幕 \(i + 1)" : cleanName(name), active: subIndex == i) {
                        controller.setSubtitle(i)
                        subIndex = i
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
            ForEach(["超清 1080P", "高清 720P", "标清 480P", "流畅 360P"], id: \.self) { q in
                panelRow(text: q, active: quality == q) { quality = q }
            }
            Divider().background(Color.white.opacity(0.1)).padding(.vertical, 4)
            ForEach(["标准音效", "至臻影音", "清晰人声", "超重低音", "立体环绕"], id: \.self) { s in
                panelRow(text: s, active: sound == s) { sound = s }
            }
            Text("画质/音效为界面选项，实际清晰度取决于片源")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .padding(.horizontal, 14)
                .padding(.top, 6)
        }
        .padding(.bottom, 10)
    }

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
    }

    private func play(at i: Int) {
        guard episodes.indices.contains(i) else { return }
        index = i
        seekValue = 0
        guard let url = FnUtils.smbURL(server: server,
                                       path: episodes[i].path,
                                       password: model.password(for: server)) else { return }
        controller.open(url)
        controller.setRate(rate)
        if let sub = subtitleURL(for: episodes[i]) {
            controller.addExternalSubtitle(sub)
        }
    }

    private func playNext() {
        if index + 1 < episodes.count {
            play(at: index + 1)
        } else {
            controller.stateText = "最后一集"
        }
    }

    private func subtitleURL(for item: FileItem) -> URL? {
        let stem = (item.path as NSString).deletingPathExtension
        for ext in ["srt", "ass", "ssa", "vtt"] {
            let p = stem + "." + ext
            if let u = FnUtils.smbURL(server: server, path: p, password: model.password(for: server)) { return u }
        }
        return nil
    }

    private func close() {
        controller.stop()
        dismiss()
    }
}
