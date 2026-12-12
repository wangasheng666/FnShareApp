import Foundation
import Libmpv
import QuartzCore
import UIKit
import AVFoundation

/// libmpv 的一层薄封装：只做「建实例 → 出画面 → 属性/事件回传 → 命令下发」。
/// 渲染直接用 mpv 自己的 gpu-next + MoltenVK 画进 CAMetalLayer（官方 Demo 同款路线），
/// 所以客户端不再需要第二个播放器、也不需要自己搭渲染循环。
final class MPVEngine {

    private(set) var handle: OpaquePointer?
    private weak var layer: CAMetalLayer?
    private let queue = DispatchQueue(label: "fn.mpv.events", qos: .userInitiated)
    private var started = false
    private var dead = false

    // 播放状态（主线程可同步读，避免每帧去问 C 层）
    private(set) var time: Double = 0
    private(set) var duration: Double = 0
    private(set) var cacheSeconds: Double = 0
    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var reachedEOF = false
    private(set) var hwdecActive = ""
    private var pendingStart: Double?
    private var pendingURL: (String, Double)?

    // 主线程回调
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
        if started { pushWid() }
    }

    /// 建 mpv 实例并挂到 layer 上。重复调用是安全的（已经在跑就直接返回）
    func start() {
        guard !started else { return }
        guard let l = layer else { return }
        started = true
        dead = false

        activateAudioSession()

        guard let h = mpv_create() else {
            onFailed?("libmpv 创建失败")
            return
        }
        handle = h

        // 输出：走 gpu-next + Vulkan(MoltenVK)，画面直接进 CAMetalLayer
        setOpt("vo", "gpu-next")
        setOpt("gpu-api", "vulkan")
        setOpt("gpu-context", "moltenvk")
        setOpt("hwdec", hardware ? "videotoolbox" : "no")
        setOpt("hwdec-extra-frames", "6")
        // 音画同步交给 mpv 自己的时钟：视频对音频，音频不追帧，快进/慢放都不会错位
        setOpt("video-sync", "audio")
        setOpt("audio-pitch-correction", "yes")
        setOpt("cache", "yes")
        setOpt("demuxer-max-bytes", "256MiB")
        setOpt("demuxer-max-back-bytes", "64MiB")
        setOpt("demuxer-readahead-secs", "30")
        setOpt("alang", "chi,zh,zh-hans,zh-cn,chs,eng,en")
        setOpt("slang", "chi,zh,zh-hans,zh-cn,chs,eng,en")
        setOpt("subs-match-os-language", "yes")
        setOpt("subs-fallback", "yes")
        setOpt("sub-auto", "fuzzy")
        setOpt("audio-display", "no")
        setOpt("keep-open", "no")
        setOpt("input-default-bindings", "no")
        setOpt("input-vo-keyboard", "no")
        setOpt("osc", "no")
        setOpt("osd-level", "0")
        setOpt("terminal", "no")
        setOpt("msg-level", "all=no")
        setOpt("idle", "yes")
        setOpt("force-window", "yes")
        setOpt("stop-screensaver", "no")
        // 局域网/自建服务：不要因为 TLS 或 UA 卡住
        setOpt("user-agent", "FnShare/1.0")

        // wid 必须是 Int64 的 layer 指针
        var wid = Int64(bitPattern: UInt64(UInt(bitPattern: Unmanaged.passUnretained(l).toOpaque())))
        check(mpv_set_option(h, "wid", MPV_FORMAT_INT64, &wid))

        check(mpv_initialize(h))

        mpv_set_wakeup_callback(h, { ctx in
            guard let ctx else { return }
            let me = Unmanaged<MPVEngine>.fromOpaque(ctx).takeUnretainedValue()
            me.drainEvents()
        }, UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()))

        observeAll()

        if let p = pendingURL {
            pendingURL = nil
            load(url: p.0, startSeconds: p.1)
        }
    }

    func terminate() {
        guard let h = handle else { return }
        dead = true
        handle = nil
        started = false
        mpv_set_wakeup_callback(h, nil, nil)
        mpv_terminate_destroy(h)
        time = 0
        duration = 0
        cacheSeconds = 0
        isPlaying = false
        isBuffering = false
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
    }

    // MARK: 打开 / 控制

    func load(url: String, startSeconds: Double) {
        guard handle != nil else {
            // 视图还没挂上来：先记下要播什么，等 start() 建好实例再补
            pendingURL = (url, startSeconds)
            return
        }
        pendingStart = startSeconds > 1 ? startSeconds : nil
        reachedEOF = false
        time = max(0, startSeconds)
        duration = 0
        cacheSeconds = 0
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

    /// 运行时切硬解/软解：不重开文件，mpv 自己重配解码器（画面会抖一下，但位置和音轨都保留）
    func setHardware(_ hard: Bool) {
        hardware = hard
        setString("hwdec", hard ? "videotoolbox" : "no")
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

    private func setOpt(_ name: String, _ value: String) {
        guard let h = handle else { return }
        check(mpv_set_option_string(h, name, value))
    }

    private func check(_ status: CInt) {
        if status < 0 {
            let msg = String(cString: mpv_error_string(status))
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
        guard mpv_observe_property(h, 0, "time-pos", MPV_FORMAT_DOUBLE) >= 0,
              mpv_observe_property(h, 0, "duration", MPV_FORMAT_DOUBLE) >= 0,
              mpv_observe_property(h, 0, "pause", MPV_FORMAT_FLAG) >= 0,
              mpv_observe_property(h, 0, "paused-for-cache", MPV_FORMAT_FLAG) >= 0,
              mpv_observe_property(h, 0, "demuxer-cache-time", MPV_FORMAT_DOUBLE) >= 0,
              mpv_observe_property(h, 0, "eof-reached", MPV_FORMAT_FLAG) >= 0,
              mpv_observe_property(h, 0, "hwdec-current", MPV_FORMAT_STRING) >= 0,
              mpv_observe_property(h, 0, "track-list/count", MPV_FORMAT_INT64) >= 0 else {
            return
        }
    }

    private func drainEvents() {
        queue.async { [weak self] in
            guard let self, let h = self.handle else { return }
            while !self.dead {
                guard let ev = mpv_wait_event(h, 0) else { break }
                let id = ev.pointee.event_id
                if id == MPV_EVENT_NONE { break }

                switch id {
                case MPV_EVENT_FILE_LOADED:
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
                    let name = String(cString: prop.name)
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
                        self.hwdecActive = s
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
                    self.dead = true
                    return

                default:
                    break
                }
            }
        }
    }
}
