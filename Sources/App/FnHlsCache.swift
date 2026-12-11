import Foundation

/// 转码档的「已缓存」：现在缓存在 NAS 那块 1T 盘上（fnmedia 的 /api/tc 系列），
/// 手机这边只负责定时问 NAS「哪些时间段已经转好了」，拿去画进度条浅灰。
/// 这样拖动、重建会话、换机都不会让浅灰消失，只有退出视频才清（退出时通知 NAS 删）。
final class FnHlsCache {
    static let shared = FnHlsCache()

    private let q = DispatchQueue(label: "fn.hls.ranges")
    private var host: String = ""
    private var id: Int = 0
    private var quality: Int = 0
    private var audio: Int = 0
    private var snap: [ClosedRange<Double>] = []
    private var timer: DispatchSourceTimer?
    private var busy = false

    /// 有没有绑过片子（退出时要清）
    private(set) var bound = false

    func ranges(key: String) -> [ClosedRange<Double>] {
        q.sync { snap }
    }

    var snapshot: [ClosedRange<Double>] {
        q.sync { snap }
    }

    /// 开始盯这条片的转码缓存（换档 / 换音轨都会重新绑）
    func track(host: String, id: Int, quality: Int, audio: Int) {
        q.sync {
            self.host = host
            self.id = id
            self.quality = quality
            self.audio = audio
            self.snap = []
            self.bound = true
        }
        startTimer()
        poll()
    }

    private func startTimer() {
        if timer != nil { return }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 1.0)
        t.setEventHandler { [weak self] in self?.pollLocked() }
        timer = t
        t.resume()
    }

    private func poll() {
        q.async { [weak self] in self?.pollLocked() }
    }

    private func pollLocked() {
        guard host.isEmpty == false, id > 0, busy == false else { return }
        busy = true
        let h = host, i = id, qua = quality, a = audio
        Task { [weak self] in
            let r = await FnMediaHLS.cacheRanges(host: h, id: i, quality: qua, audio: a)
            guard let self else { return }
            self.q.async {
                self.busy = false
                guard self.host == h, self.id == i, self.quality == qua, self.audio == a else { return }
                if let r, r != self.snap { self.snap = r }
            }
        }
    }

    /// 退出视频：停掉轮询，浅灰清空（NAS 那边的清理由 PlayerView 调 clearCache 完成）
    func reset() {
        q.sync {
            self.snap = []
            self.bound = false
            self.host = ""
            self.id = 0
        }
        if timer != nil {
            timer?.cancel()
            timer = nil
        }
    }

    /// 本机 HTTP 服务收到 /p/ 前缀时统一回 404（转码分片不再经过手机本地服务）
    func handle(method: String, path: String) -> Data {
        Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
}
