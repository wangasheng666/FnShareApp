import Foundation
import Libmpv
import QuartzCore
import UIKit
import AVFoundation
import Metal

/// 崩溃追踪：每行立刻落盘（Documents/fn_mpv_trace.txt）。
/// 闪退时上一行就是最后执行到的位置，重开 App 后能直接定位。
enum FnTrace {
    private static let q = DispatchQueue(label: "fn.trace")
    private static var fh: FileHandle?
    private static var url: URL = {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return d.appendingPathComponent("fn_mpv_trace.txt")
    }()
    private static let fmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f
    }()

    static func write(_ s: String) {
        file(s)
        FnPlayLog.shared.add("[mpv] " + s)
    }

    /// 只落盘、不进内存日志（mpv 的 info 日志很吵，界面里不需要）
    static func file(_ s: String) {
        let line = "\(fmt.string(from: Date())) \(s)\n"
        q.async {
            if fh == nil {
                if !FileManager.default.fileExists(atPath: url.path) {
                    FileManager.default.createFile(atPath: url.path, contents: nil)
                }
                fh = try? FileHandle(forWritingTo: url)
                fh?.seekToEndOfFile()
            }
            if let d = line.data(using: .utf8) { fh?.write(d) }
            try? fh?.synchronize()
        }
    }

    static func path() -> String { url.path }
    static func fileURL() -> URL { url }

    static func clear() {
        q.sync {
            try? fh?.close()
            fh = nil
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func text() -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    // MARK: 会话存活追踪
    //
    // 崩溃时内存日志全丢，信号捕获也不一定抓得到（mpv 内部 exit() 就抓不到）。
    // 所以用两个小文件做「现场快照」：
    //  - fn_session.lock：本次启动时写，正常退出才删。存在 = 上次是闪退/被系统杀掉。
    //  - fn_last_play.txt：播放中每秒覆盖写一次（位置 + 状态 + 解码方式）。闪退后它就是最后活着的时刻。
    private static let doc = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    static var lockURL: URL { doc.appendingPathComponent("fn_session.lock") }
    static var playURL: URL { doc.appendingPathComponent("fn_last_play.txt") }

    private static let stamp: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss"; return f
    }()

    private static var lastBeat: TimeInterval = 0

    /// App 启动时调用：判断上次是不是没正常收尾，并把上一次的播放现场写进追踪
    static func boot() {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let last = (try? String(contentsOf: playURL, encoding: .utf8)) ?? ""
        let hadLock = FileManager.default.fileExists(atPath: lockURL.path)

        write("========== 新会话 ==========")
        write("设备 \(UIDevice.current.model) · iOS \(UIDevice.current.systemVersion) · v\(ver)")
        if hadLock || !last.isEmpty {
            write("⚠️ 上次没有正常收尾（闪退 / 被系统终止 / mpv 自己 exit）")
            if !last.isEmpty {
                write("上次播放现场: " + last.replacingOccurrences(of: "\n", with: " | "))
            }
        }
        // 上次是在 mpv_initialize 之前就没了的 → 这个 VO 方案在这台机器上跑不起来，降一档
        let stg = lastStage()
        write("上次卡在阶段: " + (stg.isEmpty ? "（无）" : stg))
        write("当前 mpv 方案: " + MPVPlan.current.name)
        if stg.hasPrefix("before_init") {
            MPVPlan.advance()
        }
        // 同一轮只降一次：把阶段标记清成 boot，避免反复强杀 App 时一路降到停用
        try? "boot".write(to: stageURL, atomically: true, encoding: .utf8)
        // 本次会话锁
        try? ("启动于 " + stamp.string(from: Date())).write(to: lockURL, atomically: true, encoding: .utf8)
        // 上一轮的播放现场留着给诊断页展示（本轮开始播放后会被覆盖）
        lastBeat = 0
    }

    /// 播放中每秒覆盖一次现场快照（闪退后这一行就是答案）
    static func heartbeat(_ s: String) {
        let now = Date().timeIntervalSince1970
        if now - lastBeat < 1.0 { return }
        lastBeat = now
        let body = "\(stamp.string(from: Date())) | \(s)"
        try? body.write(to: playURL, atomically: true, encoding: .utf8)
    }

    /// 播放正常收尾（关掉播放页 / 换片源）时调用
    static func playEnded(_ s: String) {
        write("播放收尾: " + s)
        try? FileManager.default.removeItem(at: playURL)
        lastBeat = 0
    }

    /// 上次播放现场（诊断页展示用）
    static func lastPlayScene() -> String {
        (try? String(contentsOf: playURL, encoding: .utf8)) ?? ""
    }

    /// 阶段标记：每次写 mpv 初始化前后各打一次，崩在哪一步一眼就能看出
    static var stageURL: URL { doc.appendingPathComponent("fn_mpv_stage.txt") }

    static func stage(_ s: String) {
        file("STAGE " + s)
        try? s.write(to: stageURL, atomically: true, encoding: .utf8)
    }

    static func lastStage() -> String {
        (try? String(contentsOf: stageURL, encoding: .utf8)) ?? ""
    }
}

/// mpv 输出方案的试验阶梯（0 → 3，越往后越保守）
enum MPVPlan: Int, CaseIterable {
    case metalHW = 0    // 目标形态：gpu-next + Vulkan(MoltenVK) + VideoToolbox
    case metalSW        // 同上，纯软解
    case nullVo         // 不输出画面，验证解码/SMB/音轨字幕主干
    case disabled       // mpv 整体停用，退回原来的 VLC 路径

    private static let key = "fn_mpv_plan"

    static var current: MPVPlan {
        get { MPVPlan(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .metalHW }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    var name: String {
        switch self {
        case .metalHW: return "0 Metal硬解"
        case .metalSW:  return "1 Metal软解"
        case .nullVo:   return "2 无画面(vo=null)"
        case .disabled: return "3 停用mpv"
        }
    }

    /// 上一次初始化直接把进程带走了 → 自动降一档
    static func advance() {
        let cur = current
        guard let next = MPVPlan(rawValue: min(cur.rawValue + 1, MPVPlan.disabled.rawValue)) else { return }
        if next != cur {
            current = next
            FnTrace.write("⚠️ 上次挂在 mpv initialize，自动降档 -> \(next.name)")
        }
    }

    static func reset() {
        current = .metalHW
        FnTrace.write("手动重置 mpv 档位 -> \(MPVPlan.metalHW.name)")
    }
}

/// MoltenVK 会把 drawableSize 强写成 1×1 来收尾，之后可能一直卡在 1×1 → 画面闪/黑。
/// 官方 demo 用这个子类把 1×1 直接拦掉。
final class MPVMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { return super.drawableSize }
        set {
            if Int(newValue.width) > 1 && Int(newValue.height) > 1 {
                super.drawableSize = newValue
            }
        }
    }
}

/// libmpv 的一层薄封装：只做「建实例 → 出画面 → 属性/事件回传 → 命令下发」。
/// 渲染走官方 Demo-iOS 同款路线：wid 给 CAMetalLayer，vo=gpu-next + Vulkan(MoltenVK)。
final class MPVEngine {

    private(set) var handle: OpaquePointer?
    private weak var layer: CAMetalLayer?
    private let queue = DispatchQueue(label: "fn.mpv.events", qos: .userInitiated)
    private var started = false
    private var dead = false

    private(set) var time: Double = 0
    private(set) var duration: Double = 0
    private(set) var cacheSeconds: Double = 0
    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var reachedEOF = false
    private(set) var hwdecActive = ""
    private var pendingStart: Double?
    private var pendingURL: (String, Double)?

    var onTick: (() -> Void)?
    var onTracksChanged: (() -> Void)?
    var onEOF: (() -> Void)?
    var onFailed: ((String) -> Void)?
    var onLoaded: (() -> Void)?

    var hardware = true

    init(hardware: Bool) {
        self.hardware = hardware
    }

    // MARK: 生命周期

    func attach(layer: CAMetalLayer) {
        self.layer = layer
        FnTrace.write("attach layer \(Unmanaged.passUnretained(layer).toOpaque()) bounds=\(layer.bounds)")
        if started { pushWid() }
    }

    /// 视图大小变了（横竖屏切换 / 分屏）时同步给 mpv
    func resize(to bounds: CGRect) {
        guard let l = layer else { return }
        if l.frame.size != bounds.size {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            l.frame = CGRect(origin: .zero, size: bounds.size)
            CATransaction.commit()
            FnTrace.write("resize \(bounds.size)")
        }
    }

    func start() {
        guard !started else { return }
        guard let l = layer else {
            FnTrace.write("start 跳过：还没有 layer")
            return
        }
        started = true
        dead = false

        FnTrace.write("start 开始，layer=\(Unmanaged.passUnretained(l).toOpaque()) size=\(l.bounds.size)")

        activateAudioSession()

        guard let h = mpv_create() else {
            FnTrace.write("mpv_create 失败")
            onFailed?("libmpv 创建失败")
            return
        }
        handle = h
        FnTrace.write("mpv_create 成功")

        // —— 以下选项严格按官方 Demo-iOS(Metal) 的最小集合，多余的一个都不加 ——
        var wid = Int64(bitPattern: UInt64(UInt(bitPattern: Unmanaged.passUnretained(l).toOpaque())))
        let st = mpv_set_option(h, "wid", MPV_FORMAT_INT64, &wid)
        FnTrace.write("set wid=\(wid) -> \(st)")

        // —— 输出方案按「试验档」走：Metal/Vulkan 这条路 MPVKit 自己都标注是非官方支持，
        //    所以做成阶梯，崩一次自动降一档，直到能跑或整体退回 VLC ——
        let plan = MPVPlan.current
        FnTrace.write("VO 方案 = \(plan.name)")
        setOpt("subs-match-os-language", "yes")
        setOpt("subs-fallback", "yes")
        switch plan {
        case .metalHW, .metalSW:
            setOpt("vo", "gpu-next")
            setOpt("gpu-api", "vulkan")
            setOpt("gpu-context", "moltenvk")
            setOpt("hwdec", (plan == .metalHW && hardware) ? "videotoolbox" : "no")
        case .nullVo:
            // 只验证「解码 + 读 SMB + 音轨/字幕」这条主干，不碰任何图形输出
            setOpt("vo", "null")
            setOpt("hwdec", hardware ? "videotoolbox" : "no")
        case .disabled:
            setOpt("vo", "null")
            setOpt("hwdec", "no")
        }
        setOpt("video-rotate", "no")

        // 播放体验相关（都是运行期也能改的软选项）
        setOpt("video-sync", "audio")
        setOpt("audio-pitch-correction", "yes")
        setOpt("cache", "yes")
        setOpt("demuxer-max-bytes", "256MiB")
        setOpt("demuxer-max-back-bytes", "64MiB")
        setOpt("demuxer-readahead-secs", "30")
        setOpt("alang", "chi,zh,zh-hans,zh-cn,chs,eng,en")
        setOpt("slang", "chi,zh,zh-hans,zh-cn,chs,eng,en")
        setOpt("sub-auto", "fuzzy")
        setOpt("audio-display", "no")

        FnTrace.write("options 全部设完，准备 initialize")
        FnTrace.stage("before_init plan=\(plan.rawValue)")

        let ir = mpv_initialize(h)
        FnTrace.stage("after_init \(ir)")
        FnTrace.write("mpv_initialize -> \(ir) \(String(cString: mpv_error_string(ir)))")

        guard ir >= 0 else {
            // 初始化失败就别再往下碰这个句柄，避免二次崩溃
            dead = true
            handle = nil
            started = false
            mpv_terminate_destroy(h)
            FnTrace.write("initialize 失败，已销毁实例")
            onFailed?("libmpv 初始化失败：\(String(cString: mpv_error_string(ir)))")
            return
        }

        mpv_request_log_messages(h, "info")
        FnTrace.write("request_log_messages 完成")

        mpv_set_wakeup_callback(h, { ctx in
            guard let ctx else { return }
            let me = Unmanaged<MPVEngine>.fromOpaque(ctx).takeUnretainedValue()
            me.drainEvents()
        }, UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()))

        observeAll()
        FnTrace.write("wakeup + observe 挂好")

        if let p = pendingURL {
            pendingURL = nil
            FnTrace.write("补播 pendingURL")
            load(url: p.0, startSeconds: p.1)
        }
    }

    func terminate() {
        guard let h = handle else { return }
        FnTrace.write("terminate 开始")
        dead = true
        handle = nil
        started = false
        mpv_set_wakeup_callback(h, nil, nil)
        // 等事件线程真正退出 mpv_wait_event 再销毁，否则是典型的 use-after-free
        queue.sync { }
        mpv_terminate_destroy(h)
        time = 0
        duration = 0
        cacheSeconds = 0
        isPlaying = false
        isBuffering = false
        hwdecActive = ""
        FnTrace.write("terminate 完成")
    }

    private func pushWid() {
        guard let h = handle, let l = layer else { return }
        var wid = Int64(bitPattern: UInt64(UInt(bitPattern: Unmanaged.passUnretained(l).toOpaque())))
        check(mpv_set_option(h, "wid", MPV_FORMAT_INT64, &wid))
    }

    private func activateAudioSession() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .moviePlayback, options: [])
        try? s.setActive(true)
        FnTrace.write("audio session 就绪")
    }

    // MARK: 打开 / 控制

    func load(url: String, startSeconds: Double) {
        guard handle != nil else {
            pendingURL = (url, startSeconds)
            FnTrace.write("load 延后（实例还没建好）")
            return
        }
        pendingStart = startSeconds > 1 ? startSeconds : nil
        reachedEOF = false
        time = max(0, startSeconds)
        duration = 0
        cacheSeconds = 0
        FnTrace.write("loadfile \(url.prefix(120)) start=\(startSeconds)")
        command(["loadfile", url, "replace"])
        setPaused(false)
    }

    func play() { setPaused(false) }
    func pause() { setPaused(true) }

    func setPaused(_ p: Bool) {
        setFlag("pause", p)
        isPlaying = !p
    }

    var paused: Bool {
        return flag("pause")
    }

    func seek(toSeconds s: Double) {
        let target = max(0, s)
        time = target
        command(["seek", String(format: "%.3f", target), "absolute", "exact"])
    }

    func seekByRatio(_ r: Double) {
        guard duration > 0 else { return }
        seek(toSeconds: max(0, min(duration - 0.2, duration * r)))
    }

    func setSpeed(_ v: Float) {
        guard v > 0.05 else { return }
        setString("speed", String(format: "%.3f", v))
    }

    /// 运行时切硬解/软解：不重开文件，mpv 自己重配解码器（画面会抖一下，位置和音轨都保留）
    func setHardware(_ hard: Bool) {
        hardware = hard
        setString("hwdec", hard ? "videotoolbox" : "no")
        FnTrace.write("运行时切解码 -> \(hard ? "videotoolbox" : "no")")
    }

    func setAspect(_ aspect: String?) {
        setString("video-aspect-override", aspect ?? "-1")
    }

    func setSubtitleVisible(_ on: Bool) {
        setFlag("sub-visibility", on)
    }

    // MARK: 音轨 / 字幕

    struct Track {
        let id: Int
        let title: String
        let lang: String
        let codec: String
        let selected: Bool
        var display: String {
            var parts: [String] = []
            if !title.isEmpty { parts.append(title) }
            if !lang.isEmpty { parts.append(lang.uppercased()) }
            if !codec.isEmpty { parts.append(codec) }
            return parts.isEmpty ? "轨道 \(id)" : parts.joined(separator: " · ")
        }
    }

    func tracks(type: String) -> [Track] {
        guard handle != nil else { return [] }
        let n = Int(intProp("track-list/count"))
        guard n > 0 else { return [] }
        var out: [Track] = []
        for i in 0..<n {
            guard stringProp("track-list/\(i)/type") == type else { continue }
            let id = Int(intProp("track-list/\(i)/id"))
            let title = stringProp("track-list/\(i)/title") ?? ""
            let lang = stringProp("track-list/\(i)/lang") ?? ""
            let codec = stringProp("track-list/\(i)/codec") ?? ""
            let sel = intProp("track-list/\(i)/selected") > 0
            out.append(Track(id: id, title: title, lang: lang, codec: codec, selected: sel))
        }
        return out
    }

    func currentAudioID() -> Int {
        guard let s = stringProp("aid"), let v = Int(s) else { return -1 }
        return v
    }

    func currentSubID() -> Int {
        guard let s = stringProp("sid"), let v = Int(s) else { return -1 }
        return v
    }

    func setAudio(id: Int) { setString("aid", id < 0 ? "auto" : String(id)) }
    func setSubtitle(id: Int) { setString("sid", id < 0 ? "no" : String(id)) }
    func addSubtitle(_ path: String) { command(["sub-add", path, "select"]) }

    // MARK: C 层读写

    private func setOpt(_ name: String, _ value: String?) {
        guard let h = handle, let value else { return }
        let r = mpv_set_option_string(h, name, value)
        FnTrace.write("opt \(name)=\(value) -> \(r)")
    }

    private func check(_ status: CInt) {
        if status < 0 {
            let msg = String(cString: mpv_error_string(status))
            FnTrace.write("命令失败: \(msg)")
            onFailed?(msg)
        }
    }

    private func command(_ args: [String]) {
        guard let h = handle else { return }
        var parts: [String?] = args
        parts.append(nil)
        var cargs = parts.map { $0.flatMap { UnsafePointer<CChar>(strdup($0)) } }
        defer {
            for p in cargs where p != nil { free(UnsafeMutablePointer(mutating: p!)) }
        }
        check(mpv_command(h, &cargs))
    }

    private func setFlag(_ name: String, _ on: Bool) {
        guard let h = handle else { return }
        var v: Int32 = on ? 1 : 0
        check(mpv_set_property(h, name, MPV_FORMAT_FLAG, &v))
    }

    private func setString(_ name: String, _ value: String) {
        guard let h = handle else { return }
        check(mpv_set_property_string(h, name, value))
    }

    private func flag(_ name: String) -> Bool {
        guard let h = handle else { return false }
        var v: Int32 = 0
        mpv_get_property(h, name, MPV_FORMAT_FLAG, &v)
        return v > 0
    }

    private func intProp(_ name: String) -> Int64 {
        guard let h = handle else { return 0 }
        var v: Int64 = 0
        mpv_get_property(h, name, MPV_FORMAT_INT64, &v)
        return v
    }

    private func doubleProp(_ name: String) -> Double {
        guard let h = handle else { return 0 }
        var v: Double = 0
        mpv_get_property(h, name, MPV_FORMAT_DOUBLE, &v)
        return v
    }

    private func stringProp(_ name: String) -> String? {
        guard let h = handle else { return nil }
        guard let c = mpv_get_property_string(h, name) else { return nil }
        let s = String(cString: c)
        mpv_free(UnsafeMutableRawPointer(mutating: c))
        return s
    }

    // MARK: 属性观察

    private func observeAll() {
        guard let h = handle else { return }
        _ = mpv_observe_property(h, 0, "time-pos", MPV_FORMAT_DOUBLE)
        _ = mpv_observe_property(h, 0, "duration", MPV_FORMAT_DOUBLE)
        _ = mpv_observe_property(h, 0, "pause", MPV_FORMAT_FLAG)
        _ = mpv_observe_property(h, 0, "paused-for-cache", MPV_FORMAT_FLAG)
        _ = mpv_observe_property(h, 0, "demuxer-cache-time", MPV_FORMAT_DOUBLE)
        _ = mpv_observe_property(h, 0, "eof-reached", MPV_FORMAT_FLAG)
        _ = mpv_observe_property(h, 0, "hwdec-current", MPV_FORMAT_STRING)
        _ = mpv_observe_property(h, 0, "track-list/count", MPV_FORMAT_INT64)
    }

    private func drainEvents() {
        queue.async { [weak self] in
            guard let self else { return }
            while !self.dead {
                guard let h = self.handle else { return }
                guard let ev = mpv_wait_event(h, 0) else { return }
                let id = ev.pointee.event_id
                if id == MPV_EVENT_NONE { break }

                switch id {
                case MPV_EVENT_LOG_MESSAGE:
                    guard let data = ev.pointee.data else { break }
                    let m = data.assumingMemoryBound(to: mpv_event_log_message.self).pointee
                    var body = ""
                    if let t = m.text { body += String(cString: t) }
                    var lvl = ""
                    if let l = m.level { lvl = String(cString: l) }
                    FnTrace.file("mpv[\(lvl)] \(body.trimmingCharacters(in: .whitespacesAndNewlines))")

                case MPV_EVENT_FILE_LOADED:
                    FnTrace.write("FILE_LOADED")
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.duration = self.doubleProp("duration")
                        if let s = self.pendingStart {
                            self.pendingStart = nil
                            self.command(["seek", String(format: "%.3f", s), "absolute", "exact"])
                        }
                        self.onLoaded?()
                        self.onTracksChanged?()
                        self.onTick?()
                    }

                case MPV_EVENT_PROPERTY_CHANGE:
                    guard let data = ev.pointee.data else { break }
                    let prop = data.assumingMemoryBound(to: mpv_event_property.self).pointee
                    guard let nm = prop.name else { break }
                    let name = String(cString: nm)
                    switch name {
                    case "time-pos":
                        let v = prop.data.map { $0.assumingMemoryBound(to: Double.self).pointee } ?? 0
                        self.time = v.isFinite ? max(0, v) : 0
                    case "duration":
                        let v = prop.data.map { $0.assumingMemoryBound(to: Double.self).pointee } ?? 0
                        if v.isFinite, v > 0 { self.duration = v }
                    case "pause":
                        let v = prop.data.map { $0.assumingMemoryBound(to: Int32.self).pointee } ?? 0
                        self.isPlaying = v == 0
                    case "paused-for-cache":
                        let v = prop.data.map { $0.assumingMemoryBound(to: Int32.self).pointee } ?? 0
                        self.isBuffering = v != 0
                    case "demuxer-cache-time":
                        let v = prop.data.map { $0.assumingMemoryBound(to: Double.self).pointee } ?? 0
                        self.cacheSeconds = max(0, v - self.time)
                    case "eof-reached":
                        let v = prop.data.map { $0.assumingMemoryBound(to: Int32.self).pointee } ?? 0
                        if v != 0, !self.reachedEOF {
                            self.reachedEOF = true
                            DispatchQueue.main.async { self.onEOF?() }
                        } else if v == 0 {
                            self.reachedEOF = false
                        }
                    case "hwdec-current":
                        var s = ""
                        if let p = prop.data {
                            let cstr = p.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee
                            if let c = cstr { s = String(cString: c) }
                        }
                        if self.hwdecActive != s {
                            self.hwdecActive = s
                            FnTrace.write("hwdec-current=\(s)")
                        }
                    case "track-list/count":
                        DispatchQueue.main.async { self.onTracksChanged?() }
                    default:
                        break
                    }
                    DispatchQueue.main.async { self.onTick?() }

                case MPV_EVENT_END_FILE:
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.isPlaying = false
                    }

                case MPV_EVENT_SHUTDOWN:
                    FnTrace.write("EVENT_SHUTDOWN")
                    self.dead = true
                    return

                default:
                    break
                }
            }
        }
    }
}
