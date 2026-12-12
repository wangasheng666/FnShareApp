import SwiftUI
import UIKit
import QuartzCore
import AVKit
// MARK: - 播放器界面

extension Notification.Name {
    /// 从外接 VLC 跳回来（由 FnShareApp 的 onOpenURL 广播）
    static let fnVLCReturn = Notification.Name("FnVLCReturn")
}

enum PlayerPanel: Equatable {
    case none, audio, subtitle, quality, settings, episodes, speed
}

/// 投屏按钮：直接上系统的 AirPlay 选设备面板，点了真能投到支持的电视/盒子
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .white
        v.activeTintColor = .white
        v.prioritizesVideoDevices = true
        return v
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

struct PlayerView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    let server: ServerConfig
    let episodes: [FileItem]
    @State private var index: Int

    @StateObject private var controller = KSController()
    @State private var seekValue: Double = 0
    /// 左右滑一格跳多少秒（在「播放设置」里改，2/4/5/10/15/30/60 任选，记住上次的选择）
    @AppStorage("fn.seekStep") private var seekStep: Int = 10
    @State private var rate: Float = 1
    @State private var started = false
    @State private var locked = false
    @State private var showControls = true
    /// 锁屏后：整层控制条隐藏，只留一颗锁按钮；点画面再让锁按钮出现 / 消失
    @State private var lockButtonVisible = true
    @State private var panel: PlayerPanel = .none
    /// 播放日志弹层：把整场播放的每一瞬间都记下来，方便排查卡顿 / 跳档 / 转码失败
    @State private var showPlayLog = false
    /// 原画档当前这条片的字节缓存 key（划动时用来重新定位预读起点）
    @State private var smbCacheKey: String = ""
    @State private var subtitleOn = false
    /// 从文件头读出来的真实编码参数：H264 High10 · 10bit · 4:2:0 · L4.1 · 1920×1080
    @State private var decodeLine = ""
    @State private var decodeReason = ""
    /// 退回共享时记下真实原因（直连超时 / 容器不支持…），面板里要显示出来
    @State private var fallbackWhy = ""
    @State private var subIndex = -1
    /// 字幕字号（画面底部字幕用）
    @State private var subFontSize: Double = 18
    @State private var audioIndex = -1
    @State private var quality = "无损 原片"
    /// 转码档：-1 = 原画（SMB 直连），0 = 1080P，1 = 720P，2 = 480P（NAS 核显转完手机只解 H.264）
    @State private var hlsQ = -1
    /// 服务端解析到的原片时长（HLS 的进度条以它为准，不能信 m3u8 自己报的时长）
    @State private var hlsDuration: Double = 0
    /// 服务端给的音轨清单（转码档切国语/粤语全靠它）
    @State private var hlsAudios: [FnHLSAudio] = []
    @State private var hlsAudioIdx = 0
    /// 用户手选的音轨序号：为空 = 还没选过，按国语优先自动挑；
    /// 一旦用户点过某一轨就记住，跳转/换档重开流时也必须用它，不能被自动打分改回去
    @State private var hlsAudioChoice: Int? = nil
    /// 自动重连一次用的标记：同一个目标秒只重连一次，第二次还不出画面才提示换档
    @State private var hlsRetryFor: Double = -1
    /// 退出视频时要清的 NAS 转码缓存（片子 + NAS 主机）
    @State private var hlsClearHost: String = ""
    @State private var hlsClearID: Int = 0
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
    /// 开始横向拖动时的位置（秒，绝对时间；快进/快退一律用它当基准，不再用 0~1 比例倒算）
    @State private var seekStartSec: Double = 0
    /// 横向拖动预览的目标位置（秒，绝对时间）
    @State private var seekTargetSec: Double?
    /// 上一次「边拖边跳」的时间（限流 6Hz）
    @State private var lastScrubSeek: CFTimeInterval = 0
    /// 底栏滑条是否正在拖动
    @State private var sliderEditing = false
    /// 滑条拖动期间屏蔽画面手势：同一个 DragGesture 会同时落到子视图的滑条和父视图的「单击/上下滑」，
    /// 不挡住就会出现「拖进度条 → 控制层又弹出来又消失」、以及拖完莫名跳回片头
    @State private var barDragging = false
    /// 内嵌字幕编码（自动 / UTF-8 / GB18030 / Big5），改了会重开片源
    @State private var subEncoding = "自动"
    /// 硬件解码开关（个别片源硬解会画面定格，关掉改软解）
    @State private var hwDecode = true
    /// 原画档解码方式：true=VLC 硬解（VideoToolbox），false=VLC 软解
    /// 两者是同一套 VLC 内核，只差 :avcodec-hw 参数（any / none），
    /// 所以全音轨、内嵌字幕、音画同步在两种模式下都一样在
    /// 存进 UserDefaults，下次进来还是上次选的那个
    @AppStorage("fn_hard_decode") private var hardDecode = true
    /// 由「硬解/软解」按钮同步设置面板开关时置位，避免 onChange 又触发一次重开
    @State private var suppressHwOnChange = false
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
    /// 切集后淡入（抖音式：滑走 → 换片 → 淡回来）
    @State private var fadeIn: Double = 1
    /// 切集动画进行中：这段时间不接新手势，避免连滑时状态错乱
    @State private var isSwitching = false
    /// 切集黑幕：0 = 透明，1 = 全黑。
    /// 松手那一刻立刻盖黑（旧流的最后一帧、旧声音都被挡住），新片出第一帧再淡出。
    @State private var veil: Double = 0
    /// 切集时才写入的「这一集已经成功开播」路径：首帧出来才提交，打不开就保持上一集，退出后列表不会定位错
    @State private var pendingPlayingPath: String?
    /// 下一集片头预热的任务（切集时直接取消，别跟新集抢云端线程）
    @State private var warmTask: Task<Void, Never>?
    /// 已经真正播出来过的那一集（打不开时退回它）
    @State private var committedIndex: Int?
    /// 退回只做一次，防止两集都坏时来回弹
    @State private var rollbackTried = false
    /// 软解彻底打不开时，是否已经兜底过一次（防止硬解失败又跳回软解的死循环）
    @State private var vlcGiveUpUsed = false
    /// 刚把这一集交给外部 VLC 未回：用来判断"是回调回来的"还是"自己切回来的"
    @State private var vlcHandoff = false
    /// 铺满画面（点顶栏那个「全屏」按钮切换原始比例 / 铺满）
    @State private var fillScreen = false
    /// 真实安全区（刘海 / 底部横条）：整页忽略安全区后 GeometryProxy 里拿到的是 0，
    /// 只能从窗口取，顶栏底栏靠它让位，以及横竖屏切换后重新取一次
    @State private var chromeInsets: UIEdgeInsets = .zero
    /// 每次转屏/换尺寸 +1，选集面板靠它重新把当前集滚到中间
    @State private var layoutEpoch = 0
    /// 面板 / 选集列表的真实内容高度（让面板贴着内容长，别空一大块）
    @State private var panelContentH: CGFloat = 0
    @State private var episodesContentH: CGFloat = 0

    init(server: ServerConfig, episodes: [FileItem], startIndex: Int) {
        self.server = server
        self.episodes = episodes
        _index = State(initialValue: max(0, min(startIndex, max(0, episodes.count - 1))))
    }

    private var current: FileItem? { episodes.indices.contains(index) ? episodes[index] : nil }

    var body: some View {
        // 固定用整屏尺寸当画布：面板开合只影响覆盖层，不会让播放层被重新量一次而抖一下
        GeometryReader { geo in
        ZStack {
            Color.black.ignoresSafeArea()

            // 滑动切集时，画面滑走露出来的这层（固定不动）
            swipeHintUnderlay

            ZStack {

            KSVideoView(controller: controller)
                .frame(width: geo.size.width, height: geo.size.height)
                .ignoresSafeArea()
                .scaleEffect(videoScale)

            // 字幕：自己画在画面下方（KSPlayer 只负责解码成文字，不负责渲染）
            if subtitleOn, !controller.subtitleText.isEmpty {
                VStack {
                    Spacer()
                    Text(controller.subtitleText)
                        .font(.system(size: subFontSize, weight: .medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .shadow(color: .black, radius: 2, x: 1, y: 1)
                        .padding(.horizontal, 24)
                        .padding(.bottom, showControls ? 110 : 50)
                }
                .allowsHitTesting(false)
            }

            // 切集黑幕：盖在画面上、交互层之下，不影响手势
            Color.black
                .opacity(veil)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            // 交互层：整屏铺满，永远压在画面之上、控制条之下
            // 单击 = 显隐控制层（锁屏时显隐锁按钮）；控制层隐藏时上下滑动 = 切上一集 / 下一集
            Color.clear
                .contentShape(Rectangle())
                .gesture(playGesture)

            if showControls && !locked {
                VStack(spacing: 0) {
                    topBar(topInset: max(chromeInsets.top, geo.safeAreaInsets.top))
                    if panel != .none { panelArea }
                    Spacer(minLength: 0)
                    bottomBar(bottomInset: max(chromeInsets.bottom, geo.safeAreaInsets.bottom))
                }
                // 左右不再贴满屏：横屏多留一点、竖屏少留一点
                .padding(.horizontal, isLandscapeNow ? 18 : 10)
                sideLock
            }

            if locked && lockButtonVisible {
                HStack {
                    Spacer()
                    Button {
                        locked = false
                        lockButtonVisible = false
                        showControls = true
                    } label: {
                        ZStack {
                            Circle().fill(Color.black.opacity(0.55)).frame(width: 44, height: 44)
                            Image(systemName: "lock.fill")
                                .font(.system(size: 18))
                                .foregroundStyle(.white)
                        }
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 14)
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
            if let sec = seekTargetSec {
                let dur = max(1, controller.durationSeconds())
                let diff = Int((sec - seekStartSec).rounded())
                VStack(spacing: 4) {
                    Text(diff >= 0 ? "快进 \(diff) 秒" : "快退 \(-diff) 秒")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                    Text(timeText(sec / dur))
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
            // 播放失败：把真实原因摆出来，别让用户面对一片黑
            if let err = controller.errorText {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(.orange)
                    Text("播放失败")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(err)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                    HStack(spacing: 12) {
                        Button("重试") {
                            controller.errorText = nil
                            reopenCurrent()
                        }
                        .buttonStyle(.borderedProminent)
                        Button("关闭") { controller.errorText = nil }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(18)
                .frame(width: 280)
                .background(Color(hex: 0x161618).opacity(0.95), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
            // 跟手：上下拖动时整页跟随；切集后淡入
            .offset(y: dragOffset.height)
            .opacity(fadeIn)
        }
        .statusBarHidden(true)
        .task {
            startIfNeeded()
            refreshChrome()
        }
        // 旋转完窗口尺寸会变，这时候重新取一次安全区（刘海高度、底部横条高度都会变）
        .onChange(of: geo.size) { _, _ in refreshChrome() }
        // 轨道解析完成（音轨/字幕菜单可以刷新了）
        .onChange(of: controller.trackToken) { _, _ in
            if !controller.audioTrackList().isEmpty {
                audioIndex = controller.currentAudio()
            }
            let cur = controller.currentSubtitle()
            if cur >= 0 {
                subIndex = cur
                subtitleOn = true
            }
        }
        .onChange(of: firstFrame) { _, ok in
            guard ok else { return }
            // 新片的第一帧真的出来了：这时才撤黑幕、解锁手势，并把「正在看哪一集」落盘
            if let p = pendingPlayingPath {
                FnPlayMode.playingPath = p
                committedIndex = index
                pendingPlayingPath = nil
            }
            if veil > 0 {
                withAnimation(.easeOut(duration: 0.14)) { veil = 0 }
            }
            // 0.1 秒后再解锁，避免撤黑那一帧的手势被吞掉
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { [self] in
                isSwitching = false
            }
        }
        .onChange(of: controller.stateText) { _, s in
            // 这一集打不开：不把「正在看」写到它头上；能退回上一集就退回去，退不回去就停在这里
            // 只看「播放失败」这种明确判定，不信 stop 异步回来的「已停止/暂停」
            guard pendingPlayingPath != nil, s == "播放失败" else { return }
            pendingPlayingPath = nil
            isSwitching = false
            if veil > 0 { withAnimation(.easeOut(duration: 0.18)) { veil = 0 } }
            if !rollbackTried, let back = committedIndex, back != index,
               episodes.indices.contains(back) {
                rollbackTried = true
                model.toast("这一集打不开，已退回上一集")
                play(at: back)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [self] in rollbackTried = false }
            } else {
                model.toast("这一集打不开")
            }
        }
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
        // 从 VLC 跳回来了：暂停着留在这儿，等用户按播放继续
        .onReceive(NotificationCenter.default.publisher(for: .fnVLCReturn)) { note in
            vlcHandoff = false
            showControls = true
            let u = note.object as? URL
            let path = (u?.host ?? "") + (u?.path ?? "")
            if path.contains("error") {
                model.toast("VLC 打不开这一集，已回到播放页")
            } else {
                model.toast("VLC 播完了，已跳回来，按播放继续")
            }
        }
        // VLC 只有「播放结束」才回调；用户中途手动关掉 VLC 是不会回调的，
        // 这时只能靠我们自己在回到前台时收尾，别让人以为卡住了
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, vlcHandoff else { return }
            vlcHandoff = false
            showControls = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                model.toast("已回到播放页（VLC 中途关掉不会自动回调）")
            }
        }
        .onChange(of: hwDecode) { _, v in
            // 由「硬解/软解」按钮同步过来时，重开已经由那个按钮做了，这里只吞掉
            if suppressHwOnChange { suppressHwOnChange = false; return }
            controller.hwDecode = v
            reopenCurrent()
            model.toast(v ? "已改用硬件解码" : "已改用软件解码")
        }
        } // GeometryReader
        // 关键：整页忽略安全区，GeometryReader 才会量到「整块屏幕」而不是被安全区切掉一块。
        // 之前画面在横屏往左偏、竖屏往上偏，就是因为取景框被安全区挤小了、左上角又从安全区原点起算
        .ignoresSafeArea()
        .sheet(isPresented: $showPlayLog) { PlayLogSheet() }
        // 兜底：不管从哪条路离开播放页（点 × / 被父视图替换 / 覆盖层被系统回收），
        // 都要把播放器停掉，绝不能让它攥着一个已经释放的画面视图
        .onDisappear {
            // 退出播放：先掐预热，再停流。预热还在读盘会拖慢紧接着的列表加载
            warmTask?.cancel()
            warmTask = nil
            controller.stop()
            FnLocalProxy.shared.stop()
            // 退出这个视频：本机缓存（原画档字节缓存）和 NAS 上的转码缓存一起清掉
            FnSMBByteCache.shared.reset()
            FnHlsCache.shared.reset()
            if hlsClearID > 0, !hlsClearHost.isEmpty {
                FnMediaHLS.clearCache(host: hlsClearHost, id: hlsClearID)
            }
            hlsClearID = 0
            hlsClearHost = ""
            // 不管从哪条路离开（点返回 / 下滑关掉 / 被系统回收），都把方向交还系统
            FnOrientation.followDevice()
        }
    }

    private func timeText(_ p: Double) -> String {
        let dur = controller.durationSeconds()
        let s = max(0, Int(p * dur))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    // MARK: 滑动切集提示层

    /// 内容滑走时露出的底：上滑显示下一集，下滑显示上一集
    @ViewBuilder
    private var swipeHintUnderlay: some View {
        if dragOffset.height != 0 {
            let up = dragOffset.height < 0
            let target = up ? index + 1 : index - 1
            let name = episodes.indices.contains(target) ? episodes[target].name : "没有更多了"
            let prog = min(1, abs(dragOffset.height) / 110)

            VStack(spacing: 8) {
                Image(systemName: up ? "chevron.up" : "chevron.down")
                    .font(.system(size: 20, weight: .semibold))
                Text(up ? "下一集" : "上一集")
                    .font(.system(size: 13, weight: .medium))
                Text(name)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: up ? .bottom : .top)
            .padding(.bottom, up ? 90 : 0)
            .padding(.top, up ? 0 : 120)
            .opacity(Double(prog))
            .allowsHitTesting(false)
        }
    }

    // MARK: 手势（单击显隐控制层 / 上下滑动切换上一集下一集，像短视频那样）

    /// 一个手势同时管「单击」和「上下滑」：
    /// minimumDistance 用 0，位移小于 12 就当单击，避免两套手势互相抢导致点击没反应
    private var playGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                // 正在拖底栏进度条：这次手势归滑条，别当成单击/横滑快进
                if barDragging { return }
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
                // 切集动画进行中先不接新手势，免得两次滑动叠在一起卡住
                guard !isSwitching else { return }

                if abs(w) > abs(h) {
                    // 横向滑动 = 按「格」快进 / 快退，一格多少秒在播放设置里定（默认 10 秒）
                    let dur = controller.durationSeconds()
                    guard dur > 1 else { return }
                    if seekTargetSec == nil {
                        // 基准位置取真实的毫秒播放头；取不到再退回进度比例，避免基准变 0
                        let ms = controller.timeSeconds()
                        let base = ms > 0.3 ? ms : controller.position * dur
                        seekStartSec = max(0, base)
                        seekStartPos = dur > 0 ? seekStartSec / dur : 0
                        // 一开始拖就标记为「用户在定位」，进度条别跟播放头抢
                        controller.isUserSeeking = true
                        lastScrubSeek = 0
                    }
                    let step = Double(max(1, seekStep))
                    // 一格的位移距离：屏幕宽的三分之一（约 130pt），短促一划也算一格
                    let unit = max(80, UIScreen.main.bounds.width / 3)
                    let cells = max(1, Int((abs(w) / unit).rounded()))
                    let delta = step * Double(cells) * (w > 0 ? 1 : -1)
                    let targetSec = min(dur - 0.2, max(0, seekStartSec + delta))
                    let t = max(0, targetSec / dur)
                    seekTargetSec = targetSec
                    seekTarget = t
                    seekValue = t
                    // 跟手预览：最多 6Hz 真跳一次，画面跟着手指走又不至于把 SMB 拖死
                    let now = CACurrentMediaTime()
                    if now - lastScrubSeek > 0.16 {
                        lastScrubSeek = now
                        controller.previewSeek(seconds: targetSec)
                    }
                } else if !showControls && !locked {
                    // 控制层隐藏：画面 1:1 跟手（抖音式），松手再看滑没滑够（横竖屏都可用）
                    dragOffset = CGSize(width: 0, height: h)
                }
            }
            .onEnded { v in
                // 滑条自己会把这次手势处理完（含 seekFinal），这里绝不能再当成单击去翻控制层
                if barDragging { return }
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
                if seekTargetSec == nil, controller.isUserSeeking {
                    controller.isUserSeeking = false
                    seekStartPos = nil
                    seekStartSec = 0
                }

                // 横向快进：松手做最终精确定位（按绝对秒数下跳，不再走 0~1 比例）
                if let sec = seekTargetSec {
                    controller.seek(seconds: sec)
                    seekValue = max(0, min(1, sec / max(1, controller.durationSeconds())))
                    seekTargetSec = nil
                    seekTarget = nil
                    seekStartPos = nil
                    seekStartSec = 0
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

                // 拖动：只有「控制层隐藏、未锁屏」才允许上下切换（横竖屏都可用）
                guard !showControls, !locked else {
                    withAnimation(.easeOut(duration: 0.15)) { dragOffset = .zero }
                    return
                }

                let predicted = v.predictedEndTranslation.height
                let up = h < 0
                let target = up ? index + 1 : index - 1

                // 抖音式轻推：位移超过 32pt 或甩手预测量超过 64pt 就换集
                let flicked = abs(h) > 32 || abs(predicted) > 64

                // 没滑够 / 没有相邻集：弹回原位，同时把临时状态清干净，下一次滑动照样能用
                guard flicked, episodes.indices.contains(target) else {
                    if abs(h) > 40, !episodes.indices.contains(target) {
                        model.toast(up ? "已经是最后一集" : "已经是第一集")
                    }
                    withAnimation(.interpolatingSpring(stiffness: 240, damping: 26)) { dragOffset = .zero }
                    return
                }

                // 滑够了：立刻盖黑 → 硬停旧流 → 起新流 → 首帧出来再淡出黑幕
                // 不再「先把画面推出屏幕再等 0.12 秒」：那时候旧流还活着，旧声音还在响
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                isSwitching = true
                // 预热任务先取消：新集要独占云端那几条下载线程
                warmTask?.cancel()
                dragOffset = .zero
                fadeIn = 1
                // 1) 黑幕先盖上（0.06 秒），旧画面旧声音立刻看不见/听不见
                withAnimation(.linear(duration: 0.06)) { veil = 1 }
                // 2) 同一帧硬停旧流：先静音，再 pause/stop，顺手摘掉 AV 的层
                controller.hardStopForSwitch()
                // 3) 黑已盖住再开新流（不再走 0.15 秒合并队列）
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [self] in
                    controller.bypassMergeOnce = true
                    if up { playNext() } else { playPrevious() }
                }
                // 兜底：8 秒还没出首帧就撤黑，显示加载/错误，别一直黑着
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [self] in
                    if isSwitching, veil > 0.5 {
                        withAnimation(.easeOut(duration: 0.2)) { veil = 0 }
                    }
                }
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

    /// 常显的通道标签：让你一眼看到这片是从哪条路取流、什么解码
    private var channelBadge: String {
        let tag = fnFallbackTag.isEmpty ? "共享 · VLC 软解" : fnFallbackTag
        var extra = controller.stateText
        if extra == "播放中" || extra == "准备中" || extra.isEmpty { extra = "" }
        return extra.isEmpty ? tag : "\(tag) · \(extra)"
    }

    /// 为什么是软解：优先说参数级原因，参数没问题就说卡在哪条路上
    private var softReasonText: String {
        if !decodeReason.isEmpty { return decodeReason }
        if fnFallbackTag.contains("硬解") { return "" }
        if !fallbackWhy.isEmpty {
            return "这套参数（8bit 4:2:0 H264）系统播放器本来能硬解，是直连没跑通（\(fallbackWhy)），退回共享后 VLC 只能软解"
        }
        return "没走进系统播放器（容器或取流不支持），VLC 只剩软解这条路"
    }

    // MARK: 横竖屏

    private var activeScene: UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
    }

    private var isLandscapeNow: Bool {
        if let s = activeScene { return s.interfaceOrientation.isLandscape }
        return UIScreen.main.bounds.width > UIScreen.main.bounds.height
    }

    /// 从窗口拿真实安全区（整页忽略安全区后 GeometryProxy 里是 0）
    private func refreshChrome() {
        layoutEpoch += 1
        guard let scene = activeScene else { return }
        let win = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first
        guard let w = win else { return }
        let ins = w.safeAreaInsets
        if ins != chromeInsets { chromeInsets = ins }
    }

    /// 真的把窗口转过去（iOS 16+ 只能走 requestGeometryUpdate，老办法 setValue 已经失效）
    private func toggleOrientation() {
        guard let scene = activeScene else { return }
        let target: UIInterfaceOrientationMask = scene.interfaceOrientation.isLandscape ? .portrait : .landscapeRight
        FnOrientation.rotate(to: target)
    }

    private func topBar(topInset: CGFloat) -> some View {
        HStack(spacing: 2) {
            Button { close() } label: {
                Image(systemName: "arrow.left")
                    .font(.system(size: 19, weight: .regular))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 1) {
                Text(current?.name ?? "—")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(channelBadge)
                    .font(.system(size: 10, weight: .medium)).monospacedDigit()
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            // 投屏（AirPlay 真实选设备）
            AirPlayButton()
                .frame(width: 34, height: 34)

            // 横竖屏切换（真的会转，不是摆设）
            Button { toggleOrientation() } label: {
                Image(systemName: isLandscapeNow
                      ? "rectangle.portrait.rotate"
                      : "rectangle.landscape.rotate")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // 更多（播放设置 / 下载 / 硬解…）
            Button { panel = (panel == .settings ? .none : .settings) } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 6)
        // 整页忽略安全区后，顶栏自己让开刘海/灵动岛，再往下一点点
        .padding(.top, 6 + topInset)
        .background(
            LinearGradient(colors: [.black.opacity(0.62), .clear], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
        )
    }

    /// 画面右侧居中的那颗「锁」
    private var sideLock: some View {
        HStack {
            Spacer()
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    locked = true
                    showControls = false
                    lockButtonVisible = false
                }
            } label: {
                ZStack {
                    Circle().fill(Color.black.opacity(0.55)).frame(width: 44, height: 44)
                    Image(systemName: "lock.open.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.white)
                }
            }
            .buttonStyle(.plain)
            .padding(.trailing, isLandscapeNow ? 24 : 18)
        }
    }

    // MARK: 底栏

    private func bottomBar(bottomInset: CGFloat) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text(unifiedTime)
                    .font(.system(size: 13, weight: .medium)).monospacedDigit()
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
                    .fixedSize()

                blueProgressBar

                Button { panel = (panel == .episodes ? .none : .episodes) } label: {
                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 17))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)

            HStack(spacing: 0) {
                Button { controller.toggle() } label: {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(.white)
                        .frame(width: 46, height: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 8)

                textItem(rate == 1 ? "1X" : "\(fmtRate(rate))X") { togglePanel(.speed) }
                textItem("音频") { togglePanel(.audio) }
                textItem("字幕") { togglePanel(.subtitle) }
                textItem(hlsQualityName) { togglePanel(.quality) }
            }
            .padding(.horizontal, 14)
        }
        .padding(.top, 6)
        // 横屏时底栏贴到最下边（横屏 Home 条在正中，两边文字不受影响）；竖屏让开底部横条
        .padding(.bottom, isLandscapeNow ? 6 : 16 + bottomInset)
    }

    /// 飞牛那种细长蓝条：底色是总时长，浅色是已缓存，蓝条是播放进度，白点是播放头
    private var blueProgressBar: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let x = max(0, min(w, w * seekValue))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.22)).frame(height: 3)
                // 浅灰＝已经缓存到手机上的区间（可能不止一段：跳着看过的都算），只增不减
                if controller.cachedRanges.isEmpty {
                    Capsule().fill(Color.white.opacity(0.5))
                        .frame(width: max(0, w * controller.buffered), height: 3)
                } else {
                    ForEach(Array(controller.cachedRanges.enumerated()), id: \.offset) { item in
                        // 区间统一夹在 0~1 里再换算成宽度：脏数据也不会画到轨道外面
                        let lo = min(1, max(0, item.element.lowerBound))
                        let hi = min(1, max(lo, item.element.upperBound))
                        Rectangle().fill(Color.white.opacity(0.5))
                            .frame(width: max(1, w * (hi - lo)),
                                   height: 3)
                            .offset(x: w * lo)
                    }
                }
                Capsule().fill(FnColor.blue)
                    .frame(width: x, height: 3)
                Circle()
                    .fill(Color.white)
                    .frame(width: 14, height: 14)
                    .offset(x: max(0, min(w - 14, x - 7)))
            }
            .frame(height: 16)
            // 兜底：以后不管从哪来什么数据，超出轨道的一律裁掉
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        let p = max(0, min(1, v.location.x / w))
                        barDragging = true
                        sliderEditing = true
                        controller.isUserSeeking = true
                        seekValue = p
                        // 跟手：最多 6Hz 真跳一次，画面跟着手指走又不把 SMB 拖死
                        let now = CACurrentMediaTime()
                        if now - lastScrubSeek > 0.16 {
                            lastScrubSeek = now
                            controller.scrubTo(p)
                        }
                    }
                    .onEnded { v in
                        let p = max(0, min(1, v.location.x / w))
                        seekValue = p
                        controller.seekFinal(p)
                        sliderEditing = false
                        // 父视图的 onEnded 可能比这里晚到几十毫秒，标记要多留一会儿，否则又会被当成单击
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            barDragging = false
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            controller.isUserSeeking = false
                        }
                    }
            )
        }
        .frame(height: 16)
    }

    /// 播放器里统一用 时:分:秒，和飞牛一样显示成 00:28:26/01:50:00
    private func hms(_ t: String) -> String {
        let parts = t.split(separator: ":")
        if parts.count == 2 { return "00:\(t)" }
        if parts.count == 1 { return "00:00:\(t)" }
        return t
    }

    private var unifiedTime: String {
        "\(hms(controller.currentText))/\(hms(controller.totalText))"
    }

    private func textItem(_ t: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(0.95))
                .padding(.horizontal, 10)
                .frame(height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 同一个按钮再点一次就收起；换成别的按钮就切过去
    private func togglePanel(_ p: PlayerPanel) {
        panel = (panel == p) ? .none : p
    }

    // MARK: 面板

    @ViewBuilder
    private var panelArea: some View {
        // 面板高度封顶在可用空间内，列表超出就滚动：
        // 之前 14 条音轨直接把整块撑到全屏，把视频挤没了
        GeometryReader { g in
            HStack(alignment: .top, spacing: 0) {
                Spacer(minLength: 0)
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
                                        let id = subIndex >= 0 ? subIndex : (controller.subtitleTrackList().first?.id ?? -1)
                                        guard id >= 0 else { subtitleOn = false; return }
                                        controller.setSubtitleTrackID(id)
                                        subIndex = id
                                    } else {
                                        controller.setSubtitleTrackID(-1)
                                        subIndex = -1
                                    }
                                }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)

                    ScrollView(showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 0) {
                            switch panel {
                            case .audio: audioPanel
                            case .subtitle: subtitlePanel
                            case .quality: qualityPanel
                            case .settings: settingsPanel
                            case .episodes: episodesPanel
                            case .speed: speedPanel
                            case .none: EmptyView()
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        // 量出这一屏真实内容有多高，面板就长多高，不再留一大块空底
                        .background(
                            GeometryReader { gg in
                                Color.clear.preference(key: PanelContentHKey.self, value: gg.size.height)
                            }
                        )
                    }
                    .frame(height: min(max(panelContentH, 44), max(120, g.size.height - 100)))
                    .onPreferenceChange(PanelContentHKey.self) { h in
                        if abs(h - panelContentH) > 0.5 { panelContentH = h }
                    }
                }
                .frame(width: FnPad.isPad
                       ? min(420, max(260, g.size.width * 0.38))
                       : min(300, max(190, g.size.width - 56)))
                .background(Color(hex: 0x161618).opacity(0.94), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.trailing, 10)
                .padding(.top, 8)
            }
        }
    }

    private var panelTitle: String {
        switch panel {
        case .audio: return "音频"
        case .subtitle: return "字幕"
        case .quality: return "画质"
        case .settings: return "播放设置"
        case .episodes: return "选集"
        case .speed: return "倍速"
        case .none: return ""
        }
    }

    /// 倍速面板：1X / 1.25X / 1.5X / 2X …（和飞牛一样点 1X 弹出）
    private var speedPanel: some View {
        VStack(spacing: 0) {
            ForEach(speedOptions, id: \.self) { r in
                panelRow(text: r == 1 ? "1X（正常）" : "\(fmtRate(r))X", active: rate == r) {
                    rate = r
                    controller.setRate(r)
                    panel = .none
                    model.toast("\(fmtRate(r)) 倍速")
                }
            }
            Text("长按画面可以临时 2 倍速，松开恢复")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .padding(.horizontal, 14)
                .padding(.top, 6)
        }
        .padding(.bottom, 8)
    }

    private let speedOptions: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2, 3]

    private var audioPanel: some View {
        VStack(spacing: 0) {
            if hlsQ >= 0, !hlsAudios.isEmpty {
                // 转码档：音轨清单来自服务端 ffprobe（DTS/TrueHD/14 条多音轨都能列出来），
                // 手机不用自己解，选哪条就让服务端按 a= 重新封装哪条
                ForEach(hlsAudios) { a in
                    panelRow(text: a.label, active: hlsAudioIdx == a.index) {
                        chooseHLSAudio(a)
                    }
                }
                Text("硬解档的音轨由 NAS 打包下发，切换会从当前位置重开约 1–2 秒")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                let list = controller.audioTrackList()
                if list.isEmpty {
                    panelRow(text: "这个文件没有可解码的音轨", active: false) { panel = .none }
                    Text("常见原因是音频用了 DTS-HD MA / TrueHD / Atmos 这类 iPhone 解不了的编码，画面能播但没声音。换一条带 AAC/AC3 音轨的片源才行。")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                        .padding(.horizontal, 14)
                        .padding(.top, 4)
                        .fixedSize(horizontal: false, vertical: true)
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
                    .fixedSize(horizontal: false, vertical: true)
            }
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

            if !FnMedia.shared.lastRawTail.isEmpty {
                Text("取流JSON：" + FnMedia.shared.lastRawTail)
                    .font(.system(size: 9)).foregroundStyle(.white.opacity(0.35))
                    .lineLimit(10).frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider().background(Color.white.opacity(0.1)).padding(.vertical, 4)
            Text("字幕大小")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.5))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.bottom, 4)
            ForEach([("小", 14.0), ("标准", 18.0), ("大", 22.0)], id: \.0) { item in
                panelRow(text: item.0, active: subFontSize == item.1) {
                    subFontSize = item.1
                    panel = .none
                    model.toast("字幕大小：\(item.0)")
                }
            }
            Text("字幕由播放器直接解成文字显示，不再需要手动选编码，中文不会再出现一串「口」")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .padding(.horizontal, 14)
                .padding(.top, 6)
        }
        .padding(.bottom, 8)
    }

    /// 按当前进度重开片源（切字幕编码、需要重新初始化解码器时用）
    private func reopenCurrent() {
        let p = controller.position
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
            panelRow(text: "原画（文件原始画质）", active: hlsQ < 0) { chooseQuality(-1) }
            // 原画档的解码方式：硬解 / 软解，两个按钮互斥，随时切换（同一时刻只开一个播放器）
            if hlsQ < 0 {
                HStack(spacing: 8) {
                    decodeChip("硬解", on: hardDecode) { chooseDecode(hard: true) }
                    decodeChip("软解", on: !hardDecode) { chooseDecode(hard: false) }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 6)
            }
            panelRow(text: "超清 1080P", active: hlsQ == 0) { chooseQuality(0) }
            panelRow(text: "高清 720P", active: hlsQ == 1) { chooseQuality(1) }
            panelRow(text: "流畅 480P", active: hlsQ == 2) { chooseQuality(2) }
            Text(hlsQ < 0
                 ? (hardDecode
                    ? "硬解：系统播放器解码，快、省电；读不到多音轨和内嵌字幕，解不了的片源会自动退回软解"
                    : "软解：VLC 解码，MP4/MKV/10bit 通吃，全部音轨和内嵌字幕可选，音画同步最稳")
                 : "当前由 NAS 实时转成 \(hlsQualityName) 推过来，手机只做 H.264 硬解；切档会从当前位置接着播")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .padding(.horizontal, 14)
                .padding(.top, 6)
                .fixedSize(horizontal: false, vertical: true)
            if hlsQ < 0 {
                Text("转码需要 NAS 上的 FnMedia 服务在运行（端口 8899）")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.35))
                    .padding(.horizontal, 14)
                    .padding(.top, 4)
            }
        }
        .padding(.bottom, 10)
    }

    private let qualityOptions = ["无损 原片", "超清 1080P", "高清 720P", "流畅 480P"]

    /// 画质面板上的解码按钮：选中的那个高亮，两个互斥
    private func decodeChip(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: on ? .semibold : .regular))
                .foregroundStyle(on ? Color.white : Color.white.opacity(0.6))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 10)
                    .fill(on ? Color.white.opacity(0.16) : Color.white.opacity(0.05)))
                .overlay(RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.white.opacity(on ? 0.35 : 0.12), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    /// 手动切软解/硬解：先停掉正在用的那个播放器，再按新模式从当前位置重开
    private func chooseDecode(hard: Bool) {
        guard hardDecode != hard else { panel = .none; return }
        let sec = currentAbsSec()
        hardDecode = hard
        panel = .none
        controller.errorText = nil
        FnPlayLog.shared.add(String(format: "手动切换解码 -> %@ @%.1fs",
                                    hard ? "硬解" : "软解", sec))
        model.toast(hard ? "已切换到硬解（VLC · VideoToolbox）"
                         : "已切换到软解（VLC · 全部音轨/内嵌字幕）")
        // 同一套 VLC 内核：只改 avcodec-hw 后从当前位置重开，音轨/字幕随片源重新认一遍
        controller.hwDecode = hard
        // 设置面板里那个「硬件解码」开关跟这里是一件事，同步过去但不要再触发一次重开
        suppressHwOnChange = true
        hwDecode = hard
        play(at: index, resume: sec)
    }

    private var settingsPanel: some View {
        VStack(spacing: 0) {
            Button {
                panel = .none
                downloadCurrent()
            } label: {
                HStack {
                    Text(downloading ? "下载中 \(Int(dlProgress * 100))%" : "下载当前视频")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.9))
                    Spacer()
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.7))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .buttonStyle(.plain)

            toggleRow("后台音频", isOn: $bgAudio)
            toggleRow("超级解码", isOn: $superDecode)
            toggleRow("硬件解码", isOn: $hwDecode)
            toggleRow("长按倍速", isOn: $longPressBoost)

            // 左右滑一格跳多少秒：滑一下就是这个数，滑得远按格数累加
            VStack(alignment: .leading, spacing: 8) {
                Text("左右滑动快进/快退：一格 = \(seekStep) 秒")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.9))
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach([2, 4, 5, 10, 15, 30, 60], id: \.self) { s in
                            Button {
                                seekStep = s
                                model.toast("滑动一格 = \(s) 秒")
                            } label: {
                                Text("\(s)秒")
                                    .font(.system(size: 12, weight: seekStep == s ? .semibold : .regular))
                                    .foregroundStyle(seekStep == s ? .white : .white.opacity(0.7))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(seekStep == s ? FnColor.blue : Color.white.opacity(0.10),
                                                in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Text("向左滑 = 快退，向右滑 = 快进；拖得越长按格数累加（比如一格 10 秒，拖两格就是 20 秒）。进度条上拖动仍然是精确定位。")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            // 外接 VLC：内置播放器打不开 / 没声音时，把这一集整个交给 VLC 去放
            Button {
                panel = .none
                openInVLC()
            } label: {
                HStack {
                    Text("用 VLC 播放这一集")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.9))
                    Spacer()
                    Image(systemName: "arrow.up.forward.app")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.7))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .buttonStyle(.plain)

            Text("跳到 VLC 后画面由它接管：播完会自动跳回这里；中途手动关掉 VLC 时 iOS 不允许它强制拉起我们（这是系统限制），切回来时这一集和进度都还在。需要先在 App Store 装 VLC（免费），账号密码已带在链接里。")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.bottom, 6)

            if !decodeLine.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("编码参数（从文件头实测）")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                    Text(decodeLine)
                        .font(.system(size: 12, weight: .medium)).monospacedDigit()
                        .foregroundStyle(.white.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(channelBadge)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.5))
                    if !softReasonText.isEmpty {
                        Text("为什么软解：\(softReasonText)")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange.opacity(0.9))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }

            // 实时缓存状态（能直接看出到底有没有在下载）
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                HStack(spacing: 8) {
                    Text(FnLocalProxy.shared.statusText)
                        .font(.system(size: 11, weight: .medium)).monospacedDigit()
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("自检") {
                        Task {
                            let r = await FnLocalProxy.shared.selfTest()
                            FnLocalProxy.shared.note(r)
                        }
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(FnColor.blue)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 4)
            }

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

            Button {
                panel = .none
                showPlayLog = true
            } label: {
                HStack {
                    Text("播放日志（可复制）")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.9))
                    Spacer()
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.7))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .buttonStyle(.plain)

            if !FnMedia.shared.lastRawTail.isEmpty {
                Text("取流JSON：" + FnMedia.shared.lastRawTail)
                    .font(.system(size: 9)).foregroundStyle(.white.opacity(0.35))
                    .lineLimit(10).frame(maxWidth: .infinity, alignment: .leading)
            }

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
                // 量出全部剧集真实高度，面板只占这么多（超上限才滚动）
                .background(
                    GeometryReader { gg in
                        Color.clear.preference(key: EpisodesContentHKey.self, value: gg.size.height)
                    }
                )
            }
            // 平板屏幕高很多，选集能多摆好几条，这里放开高度，只有手机才掐在 320
            .frame(height: min(max(episodesContentH, 44), FnPad.isPad ? 620 : 320))
            .onPreferenceChange(EpisodesContentHKey.self) { h in
                if abs(h - episodesContentH) > 0.5 { episodesContentH = h }
            }
            .onAppear {
                scrollEpisodesToCurrent(proxy)
            }
            // 横竖屏切换、面板变高变矮后重新居中，保证一眼就看到正在播的那一集
            .onChange(of: layoutEpoch) { _, _ in
                scrollEpisodesToCurrent(proxy)
            }
        }
    }

    private func scrollEpisodesToCurrent(_ proxy: ScrollViewProxy) {
        guard episodes.indices.contains(index) else { return }
        let target = episodes[index].id
        // 等面板布局完再滚，否则算出来的位置是 0；横屏切换后尺寸要变，多次补滚
        proxy.scrollTo(target, anchor: .center)
        DispatchQueue.main.async {
            proxy.scrollTo(target, anchor: .center)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                proxy.scrollTo(target, anchor: .center)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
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

    // MARK: - 外接 VLC

    /// 把当前这一集交给 VLC：vlc-x-callback://x-callback-url/stream?url=<smb地址>&x-success=fnshare://...
    /// VLC 播完（或用户点返回）会打开 x-success，我们的 App 就被拉回来了。
    /// 拼链接的逻辑统一在 FnVLC 里，列表页那条路径用的是同一套。
    private func openInVLC() {
        guard let item = current else { return }

        guard FnVLC.installed else {
            model.toast("还没装 VLC：去 App Store 搜「VLC」免费装一个，再回来点这里")
            return
        }

        // 走之前先把内置播放器暂停，回来时不会两路声音叠在一起
        if controller.isPlaying { controller.toggle() }
        vlcHandoff = true

        if FnVLC.play(server: server, path: item.path, password: model.password(for: server)) {
            model.toast("正在用 VLC 打开：\(item.name)")
        } else {
            vlcHandoff = false
            model.toast("跳转 VLC 失败，确认已安装并更新到最新版")
        }
    }

    private func play(at i: Int, resume: Double = 0) {
        guard episodes.indices.contains(i) else { return }
        FnPlayLog.shared.add(String(format: "play(i=%d, resume=%.2f) hlsQ=%d hlsMode=%@ backend=%@",
                                    i, resume, hlsQ, controller.hlsMode ? "Y" : "N",
                                    controller.backend == .av ? "av" : "vlc"))
        // 划到新位置：原画档的手机缓存起点同步挪到这个点，从这里往后读到片尾
        if !smbCacheKey.isEmpty {
            let dur = controller.durationSeconds()
            if dur > 0 {
                FnSMBByteCache.shared.seekAnchor(key: smbCacheKey, seconds: resume, duration: dur)
                FnPlayLog.shared.add(String(format: "缓存起点 -> %.1fs", resume))
            }
        }
        // 每换一次片源领一个新 token：老的异步回调（8 秒看门狗、AV 失败兜底）看到 token 变了就不再动播放器
        let tok = controller.beginOpen()
        // 换片时把跟手/淡入这些临时状态归位，避免上一轮的动画残留把新画面挡住
        dragOffset = .zero
        if fadeIn < 1 { fadeIn = 1 }
        // 真的换了一集才把「手选音轨」清掉；同集跳转/换档必须保留
        if i != index { hlsAudioChoice = nil }
        index = i
        // resume 是「秒」，进度条要的是 0~1 比例：转码档按原片时长换算，
        // 不然 seekValue 会被写成几百倍的绝对值，滑条直接画到屏幕外（看着像没跳）
        if hlsQ >= 0, hlsDuration > 0 {
            seekValue = max(0, min(1, resume / hlsDuration))
        } else {
            seekValue = hlsQ >= 0 ? 0 : resume
        }
        firstFrame = false
        fnAudios = []
        fnSubs = []
        // 换集要把上一集的转码解析结果清掉；hlsQ 保留，用户选的画质档要延续到下一集
        hlsDuration = 0
        hlsAudios = []
        hlsAudioIdx = 0
        // 只有真的要离开转码档（回原画）才把 HLS 状态清掉；
        // 同档跳转/换音轨要留着 hlsMode 和跳转回调，否则 resolve 那 1~2 秒里再拖一次进度条会被静默吞掉
        if hlsQ < 0 { controller.exitHLS() }
        let item = episodes[i]
        // 「当前正在放的是哪一集」先挂起：等这一集真的出了第一帧才落盘（见 onChange(firstFrame)）。
        // 打不开的集不写，退出播放器后列表就不会定位到一个没看成的视频上
        pendingPlayingPath = item.path
        // 切集等同于「重新打开一个视频」：把上一集残留的面板 / 锁屏 / 拖动 / 倍速状态清干净
        panel = .none
        locked = false
        seekStartPos = nil
        seekStartSec = 0
        sliderEditing = false
        seekTarget = nil
        seekTargetSec = nil
        boosting = false
        boostRate = nil
        cancelLongPressTimer()

        // 优先走「本地代理 + 飞牛 HTTP 直出」，和飞牛播放器同一条路：
        // 代理补 Authorization 头，VLC 拿到的是纯 http 直链，顺序读能跑满局域网，4K 更稳。
        // 直出不通（token 过期、条目没索引到、代理起不来）自动退回 smb:// 直连，不影响能播。
        controller.stateText = "准备中"
        controller.fallbackHandler = nil
        controller.onVLCGiveUp = nil
        vlcGiveUpUsed = false
        if hlsQ >= 0 {
            // 转码档：先问服务端要时长和音轨，再从 resume 那一秒起边转边播
            startHLS(item: item, resume: resume, token: tok)
        } else {
            // 原画：VLC 单内核。硬解 / 软解都是同一个 VLC 引擎，
            // 只差 media 上的一个 :avcodec-hw 参数（any / none），
            // 全部音轨和内嵌字幕本来就在这一套里，不存在两个播放器抢画面
            openViaSMB(item: item, resume: resume, reason: nil, token: tok)
        }
        controller.setRate(rate)
        loadSubtitle(for: item)
        // 提前把「下一集 / 上一集」的片头喂给 NAS：CloudDrive 会把它落到本地缓存，
        // 上下滑切集时 VLC 一打开就有数据可读，不用再等云端现拉（这是切集那几秒等待的主因）
        warmNeighbors(around: i)
    }

    /// 播放器报出来的总时长（VLC 打开后才有；用来把「秒」换算成缓存字节起点）
    private func itemDurationGuess(_ item: FileItem) -> Double? {
        let d = controller.durationSeconds()
        return d > 0 ? d : nil
    }

    /// 给「下一集」的片头点火（读 6MB，走专用连接）。
    /// 故意等 15 秒再开始：刚起播那一会儿不跟正在播的这条流抢云端下载线程
    private func warmNeighbors(around i: Int) {
        warmTask?.cancel()
        guard episodes.indices.contains(i + 1) else { return }
        let srv = server
        let pwd = model.password(for: server)
        let nextPath = episodes[i + 1].path
        warmTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            if Task.isCancelled { return }
            await SMBStore.shared.warmHead(server: srv, password: pwd, path: nextPath)
        }
    }

    // MARK: 转码档（NAS 实时 HLS）

    /// 当前播放位置（秒）：统一走播放控制器的绝对秒，别再拿 position × 时长另一套算法，
    /// 否则「屏幕显示的位置」和「切档时带过去的位置」会对不上
    private func currentAbsSec() -> Double {
        let t = controller.durationSeconds() > 0 ? controller.durationSeconds() : hlsDuration
        let s = controller.timeSeconds()
        guard t > 0 else { return max(0, s) }
        return max(0, min(t - 0.2, s))
    }

    private var hlsQualityName: String {
        switch hlsQ {
        case 0: return "1080P"
        case 1: return "720P"
        case 2: return "480P"
        default: return "原画"
        }
    }

    /// 有国语/普通话的音轨优先，其次是标了中文的，最后才用第一条（避免默认落到粤语 DTS）
    private static func bestAudioIndex(_ audios: [FnHLSAudio]) -> Int {
        guard let first = audios.first else { return 0 }
        var best = first
        for a in audios where a.mandarinScore > best.mandarinScore { best = a }
        return best.index
    }

    /// 转码档起播：先解析（时长 + 音轨），再从 resume 那一秒起边转边播
    private func startHLS(item: FileItem, resume: Double, token: Int) {
        fnFallbackTag = "转码 \(hlsQualityName) · 硬解"
        fallbackWhy = ""
        controller.backend = .av
        controller.cacheFraction = nil
        controller.stateText = "准备中"
        let host = server.host
        let rel = item.path
        let size = item.size
        let q = hlsQ
        let at = max(0, resume)
        let idx = index
        Task {
            let info = await FnMediaHLS.resolve(host: host, rel: rel, size: size)
            await MainActor.run {
                guard controller.openToken == token else { return }
                guard let info else {
                    // 网络连不上 / 库里没这条，两种都要说清楚，别再笼统报「打不开」
                    hlsFail(reason: FnMediaHLS.lastError, at: at)
                    return
                }
                hlsDuration = info.durationSeconds
                hlsAudios = info.audios
                // 有手选音轨就用它；只有从没选过才按国语优先自动挑
                let audio = hlsAudioChoice ?? Self.bestAudioIndex(info.audios)
                hlsAudioIdx = audio
                guard FnMediaHLS.streamURL(host: host, id: info.id,
                                           quality: q, start: at, audio: audio) != nil else {
                    hlsFail(reason: "这条共享没有 NAS 主机地址，转码服务连不上", at: at)
                    return
                }
                // 跳到还没转出来的位置：重开会话（服务端从目标秒精确起转）
                controller.hlsSeekHandler = { [self] sec in
                    // 让用户看得见「在跳」，不然黑屏那几秒会以为按了没反应
                    controller.stateText = "跳转中…"
                    play(at: idx, resume: sec)
                }
                // 转码流自己挂了：不自动降档，弹面板让用户手动选
                controller.fallbackHandler = { [self] err in
                    hlsFail(reason: err, at: at)
                }
        FnPlayLog.shared.add("转码档打开 q=\(q) a=\(hlsAudioIdx) @\(String(format: "%.1f", at))s")
        // 浅灰＝NAS 1T 盘上已经转好的时间段（只增不减，重开会话不丢）
                let total = info.durationSeconds
                FnHlsCache.shared.track(host: host, id: info.id, quality: q, audio: audio, total: total)
                hlsClearHost = host
                hlsClearID = info.id
                controller.cacheRangesProvider = { FnHlsCache.shared.snapshot }
                // 转码分片落在 NAS 的 1T 盘上，播放器直接读 NAS 的缓存播放列表：
                // 起点落在已缓存区间时立刻出画面，没缓存的位置由 NAS 起新转码并继续往片尾存
                Task.detached(priority: .userInitiated) {
                    // NAS 从 at 秒起还没转出第一片时，服务端回 503「还没转出来」：
                    // 这不算失败，原地等它出分片；等太久才判死
                    var waited = 0.0
                    var ready = false
                    var down = false
                    while waited < 90 {
                        if Task.isCancelled { return }
                        let st = await FnMediaHLS.playlistReady(host: host, id: info.id,
                                                               quality: q, start: at, audio: audio)
                        if st == true { ready = true; break }
                        if st == nil { down = true; break }
                        if waited == 0 {
                            await MainActor.run { [self] in
                                guard controller.openToken == token else { return }
                                controller.stateText = "转码较慢…（等 NAS 转出这一段）"
                                FnPlayLog.shared.add("等 NAS 转出 \(Int(at))s 处的分片…")
                            }
                        }
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        waited += 1.5
                        if Int(waited) % 6 == 0 {
                            FnPlayLog.shared.add("等分片 \(Int(waited))s…")
                        }
                    }
                    await MainActor.run { [self] in
                        guard controller.openToken == token else { return }
                        if down {
                            hlsFail(reason: "连不上 NAS 的转码服务", at: at)
                            return
                        }
                        guard ready, let url = FnMediaHLS.cacheURL(host: host, id: info.id,
                                                                   quality: q, start: at, audio: audio) else {
                            hlsFail(reason: "NAS 从 \(Int(at)) 秒起 90 秒还没转出分片", at: at)
                            return
                        }
                        controller.openHLS(url, totalSeconds: total, baseSeconds: at)
                        controller.setRate(rate)
                        // 看门狗：首次 40 秒、跳转 60 秒（大电影精确定位本来就慢）；
                        // 到点没出画面先自动重连一次，还不行才提示换档，绝不自动降档
                        let limit: Double = at > 1 ? 60 : 40
                        DispatchQueue.main.asyncAfter(deadline: .now() + limit) { [self] in
                            guard controller.openToken == token, controller.hlsMode else { return }
                            let stuck = controller.stateText == "正在打开"
                                || controller.stateText == "准备中"
                                || controller.stateText.hasPrefix("跳转中")
                                || controller.stateText.hasPrefix("转码较慢")
                            guard stuck, controller.timeSeconds() <= at + 1 else { return }
                            if hlsRetryFor != at {
                                hlsRetryFor = at
                                controller.stateText = "转码较慢，重新连接…"
                                play(at: idx, resume: at)
                            } else {
                                hlsFail(reason: "转码流 \(Int(limit)) 秒没出画面", at: at)
                            }
                        }
                    }
                }
            }
        }
    }

    /// 转码流失败：停在这里 + 主动弹画质面板，绝不偷偷降档
    private func hlsFail(reason: String?, at sec: Double) {
        FnPlayLog.shared.add("转码失败 @\(String(format: "%.1f", sec))s: \(reason ?? "nil")")
        FnPlayLog.shared.add("  缓存区间=\(FnHlsCache.shared.snapshot.map { "\(Int($0.lowerBound))-\(Int($0.upperBound))" }.joined(separator: ","))")
        let msg = (reason?.isEmpty == false) ? reason! : "这条转码流没起来"
        controller.stateText = "转码失败 · 请换档"
        controller.isPlaying = false
        model.toast("转码 \(hlsQualityName) 失败：\(msg)")
        panel = .quality
    }

    /// 选画质：从当前位置换档（原画 = 退回 SMB 直连）
    private func chooseQuality(_ q: Int) {
        let sec = currentAbsSec()
        hlsQ = q
        hlsRetryFor = -1
        panel = .none
        controller.errorText = nil
        if q < 0 {
            model.toast("已切回原画（SMB 直连）")
        } else {
            model.toast("已切到 \(hlsQualityName)（NAS 实时转码）")
        }
        play(at: index, resume: sec)
    }

    /// 转码档切音轨 = 服务端按 a= 重新封装一条流，所以会从当前位置重开 1~2 秒
    private func chooseHLSAudio(_ a: FnHLSAudio) {
        let sec = currentAbsSec()
        // 记住手选的那一轨：重开流时 startHLS 必须按它来，否则又会被「国语优先」改回去
        hlsAudioChoice = a.index
        hlsAudioIdx = a.index
        hlsRetryFor = -1
        panel = .none
        model.toast("已切换音轨：\(a.label)")
        play(at: index, resume: sec)
    }

    /// 飞牛影视 HTTP 直出 + 系统播放器（AVPlayer）硬解，和飞牛「网盘直连播放」同一条路
    private func openViaProxy(item: FileItem, resume: Double) async {
        FnLocalProxy.shared.note("正在解析影视条目…")
        var info = await FnMedia.shared.stream(for: item, server: server,
                                               password: model.password(for: server))
        guard var ok = info, let play = ok.playURL else {
            await MainActor.run {
                openViaSMB(item: item, resume: resume,
                           reason: "影视条目没匹配到（\(FnMedia.shared.lastReason)）")
            }
            return
        }
        // 先用 1KB Range 探一下，确认服务端认这个 token（200/206 才继续）
        FnLocalProxy.shared.note("正在探测直出地址…")
        var code = await FnMedia.shared.probe(url: play, token: ok.token)
        if code != 200 && code != 206 {
            // token 可能过期：清缓存重登一次再探
            FnMedia.shared.invalidate(host: ok.host, user: server.user)
            info = await FnMedia.shared.stream(for: item, server: server,
                                               password: model.password(for: server))
            if let again = info, let p2 = again.playURL {
                ok = again
                code = await FnMedia.shared.probe(url: p2, token: again.token)
            }
        }
        // 苹果系统播放器不支持 MKV 等容器，这类只能走 VLC 软解
        let ext = (ok.fileName as NSString).pathExtension.lowercased()
        if !["mp4", "m4v", "mov"].contains(ext) {
            await MainActor.run {
                openViaSMB(item: item, resume: resume, reason: "容器不支持：\(ext.uppercased())")
            }
            return
        }
        guard code == 200 || code == 206 else {
            await MainActor.run { openViaSMB(item: item, resume: resume, reason: "直出探测 \(code)") }
            return
        }
        await MainActor.run {
            fnFallbackTag = "直连 · 硬解"
            controller.cacheFraction = nil
            controller.backend = .av
            controller.fallbackHandler = { [self] err in
                openViaSMB(item: item, resume: resume, reason: "系统播放器打不开：\(err)")
            }
            FnLocalProxy.shared.note("系统播放器直连（硬解）")
            controller.openHTTP(play, token: ok.token, size: ok.size)
            if resume > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { controller.seekToSeconds(resume) }
            }
        }
    }

    /// 系统播放器连「解复用」都做不到的容器：点硬解只会黑屏等看门狗，直接秒退软解
    private static let avUnsupportedExts: Set<String> = [
        "mkv", "avi", "rmvb", "rm", "flv", "wmv", "ts", "m2ts", "mts",
        "vob", "mpg", "mpeg", "iso", "ogv", "webm"
    ]

    /// SMB 直读 + 系统播放器（AVPlayer）硬解：不走 HTTP、不依赖飞牛影视
    private func openViaSMBHard(item: FileItem, resume: Double, token: Int? = nil) {
        let tok = token ?? controller.openToken
        hardDecode = true
        // 这集已经验证过“系统播放器读不出音轨”，直接软解，不要再来一次无声播放
        if controller.needsSoftDecode(path: item.path) {
            openViaSMB(item: item, resume: resume, reason: "该片音轨系统播放器读不到，固定软解", token: tok)
            return
        }
        // MKV / AVI / TS 这些容器 AVPlayer 根本不认：以前要黑屏等 3 秒看门狗才回落，这里直接判掉
        let ext = (item.path as NSString).pathExtension.lowercased()
        if Self.avUnsupportedExts.contains(ext) {
            openViaSMB(item: item, resume: resume, reason: "\(ext.uppercased()) 容器系统播放器打不开", token: tok)
            return
        }
        fnFallbackTag = "共享 · 硬解"
        fallbackWhy = ""
        controller.cacheFraction = nil
        controller.backend = .av
        // 硬解走 SMB 区间读，读到的每一块都顺手存到手机上：浅灰只增不减
        let cacheKey = FnSMBByteCache.shared.register(server: server,
                                                      password: model.password(for: server),
                                                      path: item.path, size: item.size)
        controller.cacheRangesProvider = { FnSMBByteCache.shared.ranges(key: cacheKey) }
        controller.fallbackHandler = { [self] err in
            // 已经被新的切集取代就不管了，否则会把上一个视频又拉回来
            guard controller.openToken == tok else { return }
            openViaSMB(item: item, resume: resume, reason: "系统播放器打不开：\(err)", token: tok)
        }
        controller.openSMBAV(server: server,
                             password: model.password(for: server),
                             path: item.path,
                             size: item.size)
        probeDecodeInfo(item: item)
        if resume > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                guard controller.openToken == tok else { return }
                controller.seekToSeconds(resume)
            }
        }
        // 和 VLC 一样按「真实编码」判断，不看后缀：读文件头拿到 codec/位深/色度，
        // 芯片判死（RV40、MPEG-4 Part 2、10bit 4:2:2 之类）就立刻换软解，不陪着等看门狗。
        let srv = server
        let pw = model.password(for: server)
        let p = item.path
        let sz = item.size
        Task {
            guard let info = await VideoProbe.inspect(server: srv, password: pw, path: p, size: sz) else { return }
            guard !info.hardSupported else { return }
            guard controller.openToken == tok, controller.backend == .av else { return }
            openViaSMB(item: item, resume: resume,
                       reason: "编码 \(info.line) 硬解不支持", token: tok)
        }
        // 看门狗：3 秒还没出画面就退回 VLC。硬解真能解的片子 1 秒内就出画，
        // 超过 3 秒基本就是这条路走不通了，没必要让用户干等 8 秒。
        let file = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
            guard controller.openToken == tok else { return }
            if controller.backend == .av,
               controller.stateText == "正在打开" || controller.stateText == "准备中" {
                openViaSMB(item: file, resume: resume, reason: "SMB 直读 3 秒没出画面", token: tok)
            }
        }
    }

    /// 原画档统一走 libmpv（单内核）：smb:// 直连，GPL 版自带 libsmbclient，不用经过本机代理。
    /// 硬解/软解由 hardDecode 决定，切换时只换解码器、不重开文件。
    private func openViaMPV(item: FileItem, resume: Double, token: Int) {
        let pwd = model.password(for: server)
        guard let url = FnUtils.smbURL(server: server, path: item.path, password: pwd) else {
            controller.errorText = "拼不出 smb 地址"
            return
        }
        fnFallbackTag = hardDecode ? "共享 · mpv 硬解" : "共享 · mpv 软解"
        fallbackWhy = ""
        controller.cacheFraction = nil
        controller.cacheRangesProvider = nil
        controller.fallbackHandler = nil
        controller.onVLCGiveUp = nil
        controller.openMPV(url: url.absoluteString,
                           startSeconds: resume,
                           size: item.size,
                           hardware: hardDecode)
        FnPlayLog.shared.add("打开 mpv \(hardDecode ? "硬解" : "软解") @ \(String(format: "%.1f", resume))s：\(url.absoluteString)")
        FnTrace.write("PLAY 请求 \(hardDecode ? "硬解" : "软解") @\(String(format: "%.0f", resume))s \((item.path as NSString).lastPathComponent)")
        probeDecodeInfo(item: item)
        // 兜底：8 秒还没出画面就当这条路走不通，退回原来的 VLC 直连，别让用户对着黑屏等
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [self] in
            guard controller.openToken == token else { return }
            if controller.stateText == "正在打开" {
                FnPlayLog.shared.add("mpv 8 秒没出画面，退回 VLC")
                openViaSMB(item: item, resume: resume, reason: "mpv 打不开", token: token)
            }
        }
    }

    /// SMB 直连（VLC 软解）
    /// 网址里只有「主机/共享/路径」，不带 user:pass@；凭据改成播放参数单独传给 VLC，
    /// 和 VLC app 内部做法一致。旧版「密码拼进网址」的写法已删除。
    private func openViaSMB(item: FileItem, resume: Double, reason: String?, token: Int? = nil,
                            useCache: Bool = true) {
        // 单内核：硬解/软解的区别只有 avcodec-hw 这一个参数，
        // 先把控制器上的开关对齐按钮状态，applyCommon 建 media 时才会用对值
        controller.hwDecode = hardDecode
        let pwd = model.password(for: server)
        if useCache {
            // 原画档「缓存到手机」：后台按字节把整片顺序读到手机，浅灰＝已经落在手机的区间。
            // 播放本身还是走 smb:// 直连——VLC 直接读原始容器才认得全音轨和内嵌字幕，
            // 经过本机 HTTP 中转反而会把音轨/字幕列表读丢。
            let key = FnSMBByteCache.shared.register(server: server, password: pwd,
                                                     path: item.path, size: item.size)
            smbCacheKey = key
            controller.cacheRangesProvider = { FnSMBByteCache.shared.ranges(key: key) }
            FnLocalProxy.shared.note("SMB 直连（后台读进手机缓存，浅灰＝已缓存）")
        }
        FnLocalProxy.shared.note(reason == nil ? "SMB 直连中（不走缓存）" : "回退 SMB：\(reason ?? "")")
        let urls = FnUtils.smbURLCandidates(server: server, path: item.path, password: pwd,
                                            includeCredentials: false)
        guard !urls.isEmpty else { return }
        fnFallbackTag = hardDecode ? "共享 · VLC 硬解" : "共享 · VLC 软解"
        fallbackWhy = reason ?? ""
        controller.cacheFraction = nil
        if !useCache { controller.cacheRangesProvider = nil }
        controller.fallbackHandler = nil
        controller.backend = .vlc
        let curTok = token ?? controller.openToken
        // 软解连打开都失败：最后一道是内置 SMB 读取（硬解）
        controller.onVLCGiveUp = { [self] in
            guard controller.openToken == curTok else { return }
            openViaRawSMB(item: item, resume: resume, token: curTok)
        }
        // 凭据单独传：VLC 的 smb 模块认 smb-user / smb-pwd / smb-domain
        var opts: [String] = []
        if !server.user.isEmpty {
            opts.append(":smb-user=\(server.user)")
            if !pwd.isEmpty { opts.append(":smb-pwd=\(pwd)") }
            opts.append(":smb-domain=WORKGROUP")
        }
        controller.open(urls: urls, size: item.size, options: opts)
        FnPlayLog.shared.add("打开 smb:// \(item.path) @ \(String(format: "%.1f", resume))s")
        probeDecodeInfo(item: item)
        let tok = token ?? controller.openToken
        // 从上次位置接着播时，缓存起点也直接落在那一秒（不停在前面的空档）
        if useCache, !smbCacheKey.isEmpty, let dur = itemDurationGuess(item), dur > 0, resume > 0 {
            FnSMBByteCache.shared.seekAnchor(key: smbCacheKey, seconds: resume, duration: dur)
        }
        if resume > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                guard controller.openToken == tok else { return }
                controller.seekToSeconds(resume)
            }
        }
        if let r = reason { model.toast("\(r)，已退回共享直连") }
    }

    /// 最后一道兜底：用应用内 SMB（AMSMB2）按**原始名字**读，完全不经过 URL 编码和地址解析。
    /// 这条路只能用系统播放器（硬解），所以只在前面的软解彻底打不开时才启用。
    private func openViaRawSMB(item: FileItem, resume: Double, token: Int) {
        fnFallbackTag = "共享 · 硬解（内置读取）"
        fallbackWhy = "软解打不开，改用内置 SMB 读取"
        controller.cacheFraction = nil
        controller.onVLCGiveUp = nil
        controller.backend = .av
        // 硬解也失败就直接报错，不再跳回软解，否则会来回死循环
        controller.fallbackHandler = nil
        controller.openSMBAV(server: server,
                             password: model.password(for: server),
                             path: item.path,
                             size: item.size)
        probeDecodeInfo(item: item)
        if resume > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                guard controller.openToken == token else { return }
                controller.seekToSeconds(resume)
            }
        }
    }

    private func probeDecodeInfo(item: FileItem) {
        decodeLine = "读取编码参数…"
        decodeReason = ""
        let pwd = model.password(for: server)
        let path = item.path
        let size = item.size
        Task {
            guard let r = await VideoProbe.describe(server: server, password: pwd, path: path, size: size) else {
                decodeLine = "容器里没读到 avcC（可能是 MKV/封装不规范）"
                return
            }
            decodeLine = r.0
            decodeReason = r.1 ?? ""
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
                            let cur = controller.currentSubtitle()
                            if cur >= 0 { subIndex = cur; subtitleOn = true }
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
                let cur = controller.currentSubtitle()
                if cur >= 0 { subIndex = cur }
                subtitleOn = true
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
        FnLocalProxy.shared.stop()
        dismiss()
        // 播放页可能被手动转过屏（requestGeometryUpdate），退出时把方向控制交还系统：
        // 手机横着拿 → 列表就是横屏；竖着拿 → 竖屏；开了旋转锁就保持锁定方向
        FnOrientation.followDevice()
    }
}



