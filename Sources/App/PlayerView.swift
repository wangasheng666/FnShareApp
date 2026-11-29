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
        // 局域网 + SMB 直读，缓存给足，减少卡顿与断流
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

    func stop() {
        player.stop()
    }

    func seek(_ p: Double) {
        player.position = Float(max(0, min(1, p)))
    }

    func setRate(_ r: Float) {
        player.rate = r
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
        let cur = player.time?.stringValue ?? "00:00"
        let len = player.length?.stringValue ?? "00:00"
        DispatchQueue.main.async {
            if !self.isUserSeeking { self.position = pos }
            self.currentText = cur
            self.totalText = len
        }
    }

    // MARK: 字幕 / 音轨（用 ObjC 选择子做兼容，避免不同 VLCKit 版本方法名差异）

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
        // VLC 支持运行时追加外挂字幕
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

struct PlayerView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    let server: ServerConfig
    let episodes: [FileItem]
    @State private var index: Int

    @StateObject private var controller = VLCController()
    @State private var seekValue: Double = 0
    @State private var rate: Float = 1
    @State private var showEpisodes = false
    @State private var showControls = true
    @State private var started = false
    @State private var subtitleIndex: Int = -1
    @State private var audioIndex: Int = -1
    @State private var showSubtitleMenu = false
    @State private var showAudioMenu = false

    init(server: ServerConfig, episodes: [FileItem], startIndex: Int) {
        self.server = server
        self.episodes = episodes
        _index = State(initialValue: max(0, min(startIndex, max(0, episodes.count - 1))))
    }

    private var current: FileItem? {
        episodes.indices.contains(index) ? episodes[index] : nil
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VLCVideoView(player: controller.player)
                .ignoresSafeArea()
                .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() } }

            if showControls {
                VStack {
                    topBar
                    Spacer()
                    if controller.stateText == "播放出错" {
                        Text("播放出错：片源编码可能超出本机解码范围")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    bottomBar
                }
                .transition(.opacity)
            }

            if controller.stateText == "缓冲中" {
                ProgressView().tint(.white).scaleEffect(1.4)
            }
        }
        .statusBarHidden(true)
        .task { startIfNeeded() }
        .onChange(of: controller.position) { _, newValue in
            if !controller.isUserSeeking { seekValue = newValue }
        }
        .onChange(of: controller.finished) { _, finished in
            if finished { playNext() }
        }
        .sheet(isPresented: $showEpisodes) { episodeSheet }
        .confirmationDialog("字幕", isPresented: $showSubtitleMenu, titleVisibility: .visible) {
            Button("关闭字幕") { controller.setSubtitle(-1); subtitleIndex = -1 }
            ForEach(Array(controller.subtitleTitles().enumerated()), id: \.offset) { i, name in
                Button(name.isEmpty ? "字幕 \(i + 1)" : name) {
                    controller.setSubtitle(i)
                    subtitleIndex = i
                }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("音轨", isPresented: $showAudioMenu, titleVisibility: .visible) {
            ForEach(Array(controller.audioTitles().enumerated()), id: \.offset) { i, name in
                Button(name.isEmpty ? "音轨 \(i + 1)" : name) {
                    controller.setAudio(i)
                    audioIndex = i
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: 组件

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { close() } label: {
                Image(systemName: "xmark").font(.system(size: 17, weight: .semibold))
                    .frame(width: 38, height: 38)
                    .background(.black.opacity(0.5), in: Circle())
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(current?.name ?? "—")
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Text("第 \(index + 1) / \(episodes.count) 集")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.7))
            }
            Spacer()
            Button { showEpisodes = true } label: {
                Image(systemName: "list.bullet").font(.system(size: 17))
                    .frame(width: 38, height: 38)
                    .background(.black.opacity(0.5), in: Circle())
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.top, 8)
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Text(controller.currentText).font(.system(size: 11)).monospacedDigit()
                Slider(value: $seekValue, in: 0...1, onEditingChanged: { editing in
                    controller.isUserSeeking = editing
                    if !editing { controller.seek(seekValue) }
                })
                .tint(.white)
                Text(controller.totalText).font(.system(size: 11)).monospacedDigit()
            }
            .foregroundStyle(.white)

            HStack(spacing: 18) {
                Button { play(at: index - 1) } label: { Image(systemName: "backward.end.fill") }
                    .disabled(index <= 0)
                Button { controller.toggle() } label: {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 26))
                }
                Button { play(at: index + 1) } label: { Image(systemName: "forward.end.fill") }
                    .disabled(index >= episodes.count - 1)
                Spacer()
                Menu {
                    ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0], id: \.self) { r in
                        Button(r == 1 ? "1x" : "\(r)x") {
                            rate = Float(r)
                            controller.setRate(Float(r))
                        }
                    }
                } label: { Text(rate == 1 ? "1x" : "\(rate)x").font(.system(size: 13, weight: .semibold)) }
                Button { showSubtitleMenu = true } label: { Image(systemName: "captions.bubble") }
                Button { showAudioMenu = true } label: { Image(systemName: "waveform") }
            }
            .font(.system(size: 18))
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 24)
        .padding(.top, 10)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.82)], startPoint: .top, endPoint: .bottom))
    }

    private var episodeSheet: some View {
        NavigationStack {
            List {
                ForEach(Array(episodes.enumerated()), id: \.element.id) { i, ep in
                    Button {
                        play(at: i)
                        showEpisodes = false
                    } label: {
                        HStack(spacing: 10) {
                            Text("\(i + 1)").font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit()
                                .frame(width: 26, alignment: .trailing)
                            Text(ep.name).font(.system(size: 13)).lineLimit(2)
                                .foregroundStyle(i == index ? Color.accentColor : .primary)
                            Spacer()
                            if i == index { Image(systemName: "speaker.wave.2.fill").font(.system(size: 12)) }
                        }
                    }
                }
            }
            .navigationTitle("剧集（\(episodes.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text(server.name).font(.footnote).foregroundStyle(.secondary)
                }
                ToolbarItem(placement: .topBarTrailing) { Button("关闭") { showEpisodes = false } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: 动作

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
        // 尝试自动挂同名字幕（同名 .srt/.ass）——若存在，VLC 读不到 SMB 字幕时会忽略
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
