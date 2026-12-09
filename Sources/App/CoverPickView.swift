import SwiftUI
import ObjectiveC
import MobileVLCKit

// MARK: - 自绘时间轴滑条

/// 比系统 Slider 更适合「抠帧」的滑条：
/// - 热区高（30pt）、按下即定位，不会因为手指偏一点就没反应；
/// - 只有手指左右移动才算拖动（上下滑不会被当成拖时间轴），离开手指才提交，误触率低；
/// - 画面跟手靠外部节流，本身不做任何耗时的事情。
struct FnScrubber: View {
    var value: Double
    var enabled: Bool
    var onScrub: (Double) -> Void
    var onEnd: (Double) -> Void

    @State private var dragging = false
    @State private var lastFrac: Double = 0

    var body: some View {
        GeometryReader { g in
            let w = max(1, g.size.width)
            let frac = min(max(value, 0), 1)
            let x = CGFloat(frac) * w
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color(hex: 0xDDE3EC))
                    .frame(height: 4)
                Capsule()
                    .fill(FnColor.blue)
                    .frame(width: x, height: 4)
                Circle()
                    .fill(Color.white)
                    .frame(width: dragging ? 22 : 18, height: dragging ? 22 : 18)
                    .overlay(Circle().stroke(FnColor.blue, lineWidth: 2))
                    .shadow(color: .black.opacity(0.16), radius: 2, y: 1)
                    .offset(x: min(max(x - (dragging ? 11 : 9), 0), w - (dragging ? 22 : 18)))
            }
            .frame(width: w, height: g.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        guard enabled else { return }
                        // 上下位移明显比左右大时，认为不是想拖时间轴（防误触）
                        if !dragging {
                            if abs(v.translation.height) > 14 && abs(v.translation.height) > abs(v.translation.width) {
                                return
                            }
                            dragging = true
                        }
                        let f = min(max(v.location.x / w, 0), 1)
                        lastFrac = Double(f)
                        onScrub(lastFrac)
                    }
                    .onEnded { v in
                        guard enabled else { return }
                        if dragging {
                            let f = min(max(v.location.x / w, 0), 1)
                            lastFrac = Double(f)
                        }
                        dragging = false
                        onEnd(lastFrac)
                    }
            )
            .animation(.easeOut(duration: 0.12), value: dragging)
        }
    }
}

// MARK: - 抽帧工具

/// 让播放器把当前画面存成 JPEG。
/// 用运行时调用 `saveVideoSnapshotAt:withWidth:andHeight:`，不依赖具体版本的 Swift 签名，
/// 这样不同版本的 MobileVLCKit 都不会编译不过。
/// width/height 传 0 表示「按视频原始尺寸出图」，这样抽出来的图比例和视频完全一致
/// （之前传 1600×1600 会被压成方图，卡片上再裁就变形了）。
func fnSnapshotFrame(_ player: VLCMediaPlayer, to path: String,
                     width: Int = 0, height: Int = 0) -> Bool {
    let sel = NSSelectorFromString("saveVideoSnapshotAt:withWidth:andHeight:")
    guard let cls = object_getClass(player),
          let m = class_getInstanceMethod(cls, sel) else { return false }
    typealias Fn = @convention(c) (AnyObject, Selector, NSString, UInt32, UInt32) -> Void
    let fn = unsafeBitCast(method_getImplementation(m), to: Fn.self)
    try? FileManager.default.removeItem(atPath: path)
    fn(player, sel, path as NSString, UInt32(width), UInt32(height))
    return true
}

/// 等播放器把快照文件写出来（最多 timeout 秒），读到就返回图片
func fnWaitImage(_ path: String, timeout: Double = 2.5) -> UIImage? {
    let fm = FileManager.default
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if fm.fileExists(atPath: path),
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let img = UIImage(data: data) {
            return img
        }
        Thread.sleep(forTimeInterval: 0.05)
    }
    return nil
}

// MARK: - 抽帧定位引擎（串行 + 合并请求 + 看门狗）

/// 之前卡死的根源：拖动时每秒往 VLC 塞 6～12 次定位请求，旧的还没完成新的就到了，
/// 再叠加 `network-caching=4000`（每次定位都要等 4 秒缓冲），VLC 的输入线程就永远停在
/// 「正在定位」的状态里，画面再也刷不出来。
///
/// 这里的做法：
/// 1. 所有定位只在一条串行队列上跑，同一时刻最多一个定位在路上；
/// 2. 拖动过程中只保留「最新目标」，中间那些直接丢掉（合并），不会堆积；
/// 3. 每个定位都等到时间码真的对上目标才放行，并「播一小下再停」保证画面重画；
/// 4. 超过 2.5 秒没有任何进展就判定卡死，自动重建输入并跳回目标位置（硬恢复，绝不无限卡着）。
final class FnScrubEngine: ObservableObject {
    private let queue = DispatchQueue(label: "fn.cover.scrub", qos: .userInitiated)
    private let lock = NSLock()
    private weak var player: VLCMediaPlayer?
    private var url: URL?

    /// 下面这些只在 queue 上读写
    private var recovering = false
    private var lastGood = Date()
    private var missCount = 0
    private var target: Double = 0

    /// 下面这些跨线程，用 lock 保护
    private var latest: Double?          // 最新想要的进度（0…1），只保留一个
    private var scheduled = false        // 是否已经排了一次定位任务
    private var finalWaiting = false     // 松手后要抓图
    private var finalCallback: (() -> Void)?
    private var lastActivity = Date.distantPast

    func attach(_ player: VLCMediaPlayer, url: URL) {
        queue.async {
            self.player = player
            self.url = url
            self.lastGood = Date()
            self.missCount = 0
        }
    }

    /// 拖动中：只覆盖「最新目标」，立刻返回；一串拖动最多排一次定位任务
    func request(_ pos: Double) {
        push(pos, isFinal: false, done: nil)
    }

    /// 松手 / 微调：定位到这一帧后回调（回调一定对应最后一次目标）
    func settle(_ pos: Double, done: @escaping () -> Void) {
        push(pos, isFinal: true, done: done)
    }

    private func push(_ pos: Double, isFinal: Bool, done: (() -> Void)?) {
        lock.lock()
        latest = min(max(pos, 0), 1)
        lastActivity = Date()
        if isFinal {
            finalWaiting = true
            finalCallback = done
        }
        let needSchedule = !scheduled
        if needSchedule { scheduled = true }
        lock.unlock()
        if needSchedule {
            queue.async { self.drain() }
        }
    }

    /// 一条串行任务：一直取「当前最新目标」定位，直到没有新目标为止
    private func drain() {
        while true {
            lock.lock()
            let p = latest
            latest = nil
            let wantFinal = finalWaiting
            if p == nil && wantFinal { finalWaiting = false }
            lock.unlock()

            if let p {
                target = p
                seekOnce(p)
                continue
            }
            if wantFinal {
                lock.lock()
                let cb = finalCallback
                finalCallback = nil
                lock.unlock()
                if let cb { DispatchQueue.main.async { cb() } }
            }
            break
        }

        lock.lock()
        scheduled = false
        let more = latest != nil
        if more { scheduled = true }
        lock.unlock()
        if more { queue.async { self.drain() } }
    }

    private func seekOnce(_ p: Double) {
        guard let player else { return }
        let before = Double(player.time.intValue) / 1000.0
        player.position = Float(p)

        // 等时间码真的走到目标附近（1.2 秒封顶；太短会把「慢但正常」的定位误判成卡死）
        var landed = false
        let deadline = Date().addingTimeInterval(1.2)
        while Date() < deadline {
            lock.lock()
            let hasNewer = latest != nil
            lock.unlock()
            if hasNewer { break }
            let st = player.state
            if st == .buffering || st == .opening { usleep(20_000); continue }
            if let ms = player.media?.length.intValue, ms > 0 {
                let cur = Double(player.time.intValue) / 1000.0
                if abs(cur / (Double(ms) / 1000.0) - p) < 0.06 { landed = true; break }
            }
            usleep(20_000)
        }

        // 暂停态很多片源不会重画：短播一下再停。
        // v239：90ms 实测太短，画布还没换就暂停，截出来的还是旧帧 —— 加到 900ms（实测 20s/45s 都能换到目标帧）
        if !player.isPlaying {
            player.play()
            usleep(900_000)
        }
        player.pause()
        let after = Double(player.time.intValue) / 1000.0
        let lengthSec = Double(player.media?.length.intValue ?? 0) / 1000.0
        FnLog.log("手动", String(format: "定位 %.4f：%.2fs → %.2fs（时长 %.2fs）landed=%@",
                                p, before, after, lengthSec, landed ? "是" : "否"))

        if landed {
            missCount = 0
            lastGood = Date()
        } else {
            missCount += 1
        }
    }

    /// 看门狗：连续多次定位没落到目标（或 5 秒没有任何一帧成功）= VLC 内部堵住，
    /// 直接重建输入并跳回目标位置硬恢复。恢复期间会临时占用 isUserSeeking，
    /// 免得播放器重新打开时回报的 0 把滑条拉回原点。
    /// - Parameters:
    ///   - currentPos: 界面当前滑条位置（0…1）
    ///   - willRecover: 即将重建输入（主线程，用于锁住滑条）
    ///   - recovered: 恢复完成，回传最终的滑条位置
    func healthCheck(_ currentPos: Double,
                     willRecover: @escaping () -> Void,
                     recovered: @escaping (Double) -> Void) {
        lock.lock()
        let busy = scheduled || latest != nil
        let active = Date().timeIntervalSince(lastActivity) < 5
        lock.unlock()
        guard !busy, active else { return }

        queue.async {
            guard !self.recovering else { return }
            let stalled = self.missCount >= 3 || Date().timeIntervalSince(self.lastGood) > 5
            guard stalled else { return }
            guard let player = self.player, let url = self.url else { return }
            self.recovering = true
            self.missCount = 0
            let pos = min(max(self.target, Double(currentPos)), 1)
            DispatchQueue.main.async { willRecover() }
            player.stop()
            let media = VLCMedia(url: url)
            media.addOption(":network-caching=320")
            media.addOption(":file-caching=320")
            media.addOption(":no-audio")
            media.addOption(":clock-jitter=0")
            media.addOption(":clock-synchro=0")
            media.addOption(":no-video-title-show")
            player.media = media
            player.play()

            // 重新打开后要一直重试到时间码真的落在目标附近，否则位置会停在 0
            var ok = false
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                usleep(180_000)
                player.position = Float(pos)
                usleep(140_000)
                if let ms = player.media?.length.intValue, ms > 0 {
                    let cur = Double(player.time.intValue) / 1000.0 / (Double(ms) / 1000.0)
                    if abs(cur - pos) < 0.05 { ok = true; break }
                }
            }
            player.pause()
            self.recovering = false
            self.target = pos
            self.lastGood = Date()
            DispatchQueue.main.async { recovered(ok ? pos : pos) }
        }
    }
}

// MARK: - 手动提取封面面板

/// 打开某个视频 → 暂停画面 + 时间轴；拖到哪一帧，卡片封面就临时显示哪一帧；
/// 点「提取」把当前帧写成 JPEG：一份上传到共享目录的 `图片/`，一份镜像到手机 Documents/备份
struct CoverPickView: View {
    let server: ServerConfig
    let password: String
    let item: FileItem
    /// 同一目录里的视频名（列表页直接给，清理杂图用，不依赖再连一次 SMB）
    var siblingVideos: [String] = []
    /// 拖动松手后的临时预览（卡片封面实时看效果）
    var onPreview: (UIImage?) -> Void = { _ in }
    /// 提取完成（保存到共享盘 + 手机备份）
    var onSaved: (UIImage) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller = VLCController()
    /// 定位引擎：串行 + 合并 + 看门狗，避免连续拖动把 VLC 喂死
    @StateObject private var scrub = FnScrubEngine()

    @State private var slider: Double = 0
    @State private var dragging = false
    @State private var ready = false
    @State private var busy = false
    /// 定位刚结束的这段时间里忽略播放器回报的旧位置（避免滑条往回跳、画面抖）
    @State private var ignorePosUntil = Date.distantPast
    @State private var note = "正在打开视频…"
    /// 只用来触发重绘：视频尺寸解码出来以后靠它刷新预览比例
    @State private var aspectTick = 0
    /// 微调步长（可改）：毫秒步长 1…2000，秒步长 0.1…600
    @State private var msStep: Int = 40
    @State private var secStep: Double = 1

    /// 视频总时长（秒）
    private var durationSeconds: Double {
        guard let ms = controller.player.media?.length.intValue, ms > 0 else { return 0 }
        return Double(ms) / 1000.0
    }

    private var tmpPath: String {
        NSTemporaryDirectory() + "fn_cover_pick.jpg"
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            preview
            timeline
            Spacer(minLength: 0)
        }
        .background(FnColor.bg.ignoresSafeArea())
        .onAppear(perform: start)
        .onDisappear { controller.stop() }
        .onReceive(controller.$position) { p in
            // 定位刚结束的一小段时间里不接收播放器回报（旧位置会晚到，滑条就会往回跳一下）
            guard Date() > ignorePosUntil else { return }
            if !dragging && !controller.isUserSeeking { slider = p }
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("手动提取封面")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(FnColor.ink)
                Text(item.name)
                    .font(.system(size: 11))
                    .foregroundStyle(FnColor.meta)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            FnLogButton()
            Button("关闭") { dismiss() }
                .font(.system(size: 15))
                .foregroundStyle(FnColor.blueLight)
                .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.white)
    }

    /// 预览区的高度上限：横屏视频占满宽度也不会太扁，竖屏视频按比例缩小居中
    private let previewMaxHeight: CGFloat = 300

    /// 预览画面：预览区的比例 = 视频自己的比例（横屏横着、竖屏竖着，绝不裁切、绝不加黑边），
    /// 这块预览区再按「填充」方式放进卡片封面（多出卡片的部分裁掉），和图片封面加载到卡片上一个道理
    private var preview: some View {
        GeometryReader { g in
            let _ = aspectTick
            let vs = controller.player.videoSize
            let vw = vs.width > 1 ? vs.width : 16
            let vh = vs.height > 1 ? vs.height : 9
            // 等比缩放，取宽高能同时放下的那个比例：预览框比例恒等于视频比例
            let scale = min(g.size.width / vw, g.size.height / vh)
            let pw = max(1, vw * scale)
            let ph = max(1, vh * scale)
            ZStack {
                FnColor.bg
                ZStack {
                    Color.black
                    VLCVideoView(player: controller.player)
                    if !ready {
                        ProgressView().tint(.white)
                    }
                }
                .frame(width: pw, height: ph)
                .clipped()
                .overlay(alignment: .bottomLeading) {
                    Text(note)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.42), in: RoundedRectangle(cornerRadius: 6))
                        .padding(8)
                }
            }
            .frame(width: g.size.width, height: g.size.height)
        }
        .frame(height: previewMaxHeight)
    }

    private var timeline: some View {
        VStack(spacing: 10) {
            // 第一行：当前时间 + 自绘滑条 + 总时长
            HStack(spacing: 8) {
                Text(currentTimeText)
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(FnColor.ink)
                    .frame(width: 78, alignment: .leading)

                FnScrubber(value: slider,
                           enabled: ready,
                           onScrub: { v in
                               // 拖动中：只记最新目标，定位由串行引擎合并下发（同一时刻只有一个）
                               slider = v
                               if !dragging {
                                   dragging = true
                                   controller.isUserSeeking = true
                               }
                               scrub.request(v)
                           },
                           onEnd: { v in
                               slider = v
                               dragging = false
                               scrub.settle(v) {
                                   ignorePosUntil = Date().addingTimeInterval(0.4)
                                   slider = v
                                   controller.isUserSeeking = false
                                   capturePreview()
                               }
                           })
                    .frame(height: 30)

                Text(totalTimeText)
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(FnColor.meta)
                    .frame(width: 62, alignment: .trailing)
            }

            // 第二行：毫秒微调（数值可改，点多少次就加减多少次）
            HStack(spacing: 8) {
                stepButton("−\(msStep)毫秒") { stepBy(-Double(msStep) / 1000) }
                stepField(text: Binding(
                    get: { String(msStep) },
                    set: { msStep = max(1, min(2000, Int($0.filter { $0.isNumber }) ?? msStep)) }
                ), unit: "毫秒")
                stepButton("+\(msStep)毫秒") { stepBy(Double(msStep) / 1000) }
                Spacer(minLength: 0)
            }

            // 第三行：秒微调 + 提取
            HStack(spacing: 8) {
                stepButton("−\(secText)秒") { stepBy(-secStep) }
                stepField(text: Binding(
                    get: { secText },
                    set: { t in
                        let v = Double(t.filter { $0.isNumber || $0 == "." }) ?? secStep
                        secStep = min(600, max(0.1, v))
                    }
                ), unit: "秒")
                stepButton("+\(secText)秒") { stepBy(secStep) }
                Spacer(minLength: 0)
                Button { extract() } label: {
                    Text("提取")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 66, height: 32)
                        .background(FnColor.blue, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!ready || busy)
                .opacity((!ready || busy) ? 0.45 : 1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
    }

    private func stepButton(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(ready ? FnColor.ink : FnColor.meta)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(Color(hex: 0xEFF3F9), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!ready)
        .opacity(ready ? 1 : 0.5)
    }

    /// 步长输入框：点进去改数字，改完立刻生效
    private func stepField(text: Binding<String>, unit: String) -> some View {
        HStack(spacing: 2) {
            TextField("", text: text)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.center)
                .font(.system(size: 12).monospacedDigit())
                .frame(width: 40, height: 28)
            Text(unit)
                .font(.system(size: 10))
                .foregroundStyle(FnColor.meta)
        }
        .padding(.horizontal, 6)
        .frame(height: 28)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(FnColor.border, lineWidth: 1))
        .disabled(!ready)
        .opacity(ready ? 1 : 0.5)
    }

    // MARK: - 动作

    private func start() {
        guard let url = FnUtils.smbURL(server: server, path: item.path, password: password) else {
            note = "路径无效"
            FnLog.log("手动", "打开失败：路径无效 \(item.path)")
            return
        }
        FnLog.log("手动", "打开：\(item.name) · \(item.path)")
        // 抽帧专用参数：小缓存 + 关音频 —— 定位不会因为等缓冲而卡住
        controller.openForScrub(url, autoplay: true)
        scrub.attach(controller.player, url: url)
        // 先让它跑起来（VLC 只有解码后才出画面），随即暂停到开头
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            controller.player.pause()
            controller.player.position = 0
            slider = 0
            ready = true
            note = "拖动时间轴选画面，点「提取」保存"
            // 视频尺寸要等解码后才有值，这里补几次刷新，让预览框尽快变成视频自己的比例
            bumpAspect()
        }
    }

    private func bumpAspect() {
        for t in [0.25, 0.6, 1.2, 2.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { aspectTick += 1 }
        }
    }

    // MARK: - 定位（拖动 / 微调）

    /// 微调：以滑条当前值（而不是播放器回报的旧位置）为基准累加，连点多少次就精确加减多少次
    private func stepBy(_ seconds: Double) {
        let d = durationSeconds
        guard ready, d > 0 else { return }
        let cur = Double(slider) * d
        let next = min(max(cur + seconds, 0), max(0, d - 0.02))
        let pos = next / d
        slider = pos
        controller.isUserSeeking = true
        // 连点时也只有一个定位在跑，中间目标自动合并，不会把播放器塞死
        scrub.settle(pos) {
            ignorePosUntil = Date().addingTimeInterval(0.4)
            slider = pos
            controller.isUserSeeking = false
            capturePreview()
        }
    }

    /// 当前时间码：直接由滑条位置 × 总时长换算，拖动 / 连点时和画面一一对应，不等播放器回报
    private var currentTimeText: String {
        let d = durationSeconds
        guard d > 0 else { return controller.currentText }
        return Self.timeText(Double(slider) * d)
    }

    private var totalTimeText: String {
        let d = durationSeconds
        guard d > 0 else { return controller.totalText }
        return Self.timeText(d)
    }

    private var secText: String {
        secStep == secStep.rounded() ? String(Int(secStep)) : String(format: "%.1f", secStep)
    }

    private static func timeText(_ t: Double) -> String {
        let v = max(0, t)
        let total = Int(v)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        let ms = Int(((v - Double(total)) * 1000).rounded())
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d.%03d", m, s, ms)
    }

    /// 预览帧 = 「滑条当前位置对应的那一帧」。
    /// v240：不再另开播放器（v239 那样会和面板播放器抢硬件解码器，拖一下就卡住、还会闪退），
    /// 直接截面板里正在显示的画面；如果截出来和上一张一模一样（说明画布没重绘），
    /// 就再播 600ms 让它刷新后重截，最多 3 次。每一步都写日志。
    private func capturePreview() {
        let path = tmpPath
        let player = controller.player
        let sec = max(0, Double(slider) * durationSeconds)
        let frac = Double(slider)
        let dur = durationSeconds
        DispatchQueue.global(qos: .userInitiated).async {
            FnLog.log("手动", "预览：滑条 \(String(format: "%.4f", frac)) · 时长 \(String(format: "%.2f", dur))s · 目标 \(String(format: "%.2f", sec))s")
            guard let r = fnPanelSnapshot(player, path: path, target: sec, tag: "预览") else { return }
            DispatchQueue.main.async { onPreview(r.0) }
        }
    }

    private func extract() {
        guard ready, !busy else { return }
        let total = durationSeconds
        guard total > 0 else {
            note = "还没读到视频时长，稍等一下再点"
            FnLog.log("手动", "提取中止：时长读到 0")
            return
        }
        busy = true
        note = "正在提取画面…"
        let path = tmpPath
        let player = controller.player
        let sec = max(0, Double(slider) * durationSeconds)
        let frac = Double(slider)
        FnLog.log("手动", "提取：滑条 \(String(format: "%.4f", frac)) · 目标 \(String(format: "%.2f", sec))s · 时长 \(String(format: "%.2f", durationSeconds))s · 播放器 time=\(String(format: "%.2f", Double(player.time.intValue) / 1000))s")
        DispatchQueue.global(qos: .userInitiated).async {
            guard let r = fnPanelSnapshot(player, path: path, target: sec, tag: "提取") else {
                DispatchQueue.main.async {
                    busy = false
                    note = "提取失败（日志里能看到每一步）"
                    FnLog.log("手动", "提取失败：截图没拿到")
                }
                return
            }
            DispatchQueue.main.async {
                onPreview(r.0)
                Task { await save(r.0) }
            }
        }
    }

    private func save(_ img: UIImage) async {
        guard let data = img.jpegData(compressionQuality: 0.92) else {
            busy = false
            note = "图片编码失败"
            return
        }
        let dir = FnUtils.parentPath(item.path)
        let framesDir = (dir == "/" || dir.isEmpty) ? "/图片" : FnUtils.join(dir, "图片")
        let base = (FnUtils.fileName(item.path) as NSString).deletingPathExtension
        let target = FnUtils.join(framesDir, base + ".jpg")

        var msg = "已保存：图片/\(base).jpg"

        // 两份一起写：手机备份（秒开、文件 App 能翻到） + NAS（和视频同目录的 图片/，
        // 换设备 / 飞牛相册 / 电脑上看都能跟视频对上）。NAS 失败不影响手机那份
        CoverStore.shared.save(data, share: server.share, path: target)
        ImageCache.shared.store(img, for: ImageCache.shared.coverKey(share: server.share, path: item.path))
        let nasOK = await SMBStore.shared.writeImage(server: server, password: password,
                                                     data: data, to: target)
        msg += nasOK ? "（手机 + NAS）" : "（NAS 没写上，已存手机）"

        // 存好后扫一遍当前视频目录，把「图片」里对不上任何视频的图清掉
        note = "正在清理多余封面图…"
        var names = siblingVideos
        if names.isEmpty,
           let list = try? await SMBStore.shared.list(server: server, password: password, path: dir) {
            names = list.filter { !$0.isDirectory && $0.isVideo }.map { $0.name }
        }
        if names.isEmpty { names = [item.name] }
        let r = CoverStore.shared.pruneFrames(share: server.share, videoDir: dir, videoNames: names)
        msg += "，清理 \(r.removed) 张（扫 \(r.scanned) 剩 \(r.left)）"

        note = msg
        busy = false
        onSaved(img)
        FnLog.log("手动", "已保存：\(target) · 手机 ok · NAS \(nasOK ? "ok" : "失败")")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { dismiss() }
    }
}

// MARK: - 面板截图（v240）

/// 等截图文件写出来（返回原始字节，用来判断「两次截图是否完全一样」）
func fnWaitData(_ path: String, timeout: Double = 2.0) -> Data? {
    let fm = FileManager.default
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if let d = try? Data(contentsOf: URL(fileURLWithPath: path)), !d.isEmpty { return d }
        Thread.sleep(forTimeInterval: 0.05)
    }
    return nil
}

/// 记住上一张截图的内容，用来判断这次截的是不是同一帧（画布没重绘时字节完全相同）
final class FnSnapMemo {
    static let shared = FnSnapMemo()
    private let lock = NSLock()
    private var last: Data?
    func isSame(_ d: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return last == d
    }
    func store(_ d: Data) {
        lock.lock(); last = d; lock.unlock()
    }
    func clear() {
        lock.lock(); last = nil; lock.unlock()
    }
}

/// 截面板里当前那一帧：拿到图 → 和上一张比较 → 一样（没重绘）就播一小段再截，最多 3 次。
/// 只碰面板自己的播放器，不另开实例，避免抢解码器导致卡顿/闪退。
func fnPanelSnapshot(_ player: VLCMediaPlayer, path: String, target: Double,
                     tag: String) -> (UIImage, Data)? {
    for attempt in 1...3 {
        let now = Double(player.time.intValue) / 1000.0
        FnLog.log("手动", "\(tag) 第 \(attempt) 次 · 目标 \(String(format: "%.2f", target))s · 播放器 time=\(String(format: "%.2f", now))s · \(player.isPlaying ? "播放中" : "暂停")")
        try? FileManager.default.removeItem(atPath: path)
        guard fnSnapshotFrame(player, to: path) else {
            FnLog.log("手动", "\(tag)：saveVideoSnapshot 调不到")
            return nil
        }
        guard let data = fnWaitData(path), let img = UIImage(data: data) else {
            FnLog.log("手动", "\(tag)：截图文件没写出来")
            return nil
        }
        if attempt < 3, FnSnapMemo.shared.isSame(data) {
            FnLog.log("手动", "\(tag)：和上一张完全相同（画面没刷新），播 600ms 后重截")
            player.play()
            usleep(600_000)
            player.pause()
            usleep(150_000)
            continue
        }
        FnSnapMemo.shared.store(data)
        let black = fnIsNearlyBlack(img)
        FnLog.log("手动", "\(tag)：截图 \(data.count)B · \(Int(img.size.width))x\(Int(img.size.height)) · 黑帧=\(black ? "是" : "否")")
        return (img, data)
    }
    return nil
}
