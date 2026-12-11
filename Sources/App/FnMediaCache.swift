import Foundation

/// 原画档「缓存到手机」。
///
/// 目标（用户定的规矩）：
/// 1. 浅灰 = 已经落在本机磁盘上的区间，**只增不减**，拖动 / 快进都不动它；
/// 2. 后台按顺序一路读到片尾，浅灰就会一直加长到 100%；
/// 3. 浅灰区间里的位置直接从磁盘读，不碰 NAS，所以能立即播放；
/// 4. 退出这个视频才清缓存。
///
/// 实现：一条「稀疏文件」按字节区间存放（写到哪、哪就有），区间表记录哪些字节可读。
/// 顺序预读线程负责把片子从头往尾灌；播放器临时跳到的位置会单独补一块。
final class FnSMBByteCache {

    static let shared = FnSMBByteCache()

    /// 一次预读多大：8MB 一块，局域网上一块几十毫秒，进度条看起来是连续长的
    static let chunk: Int64 = 8 * 1024 * 1024
    /// 播放器要的数据没命中时最多等多久（本地磁盘命中是瞬时的，只有补洞才等）
    static let waitSeconds: Double = 10

    final class Entry {
        let key: String
        let total: Int64
        let fileURL: URL
        let server: ServerConfig
        let password: String
        let path: String
        var segments: [Range<Int64>] = []
        /// 顺序预读读到哪了
        var next: Int64 = 0
        /// 当前预读起点（用户最近一次划到的时间点，秒）：只从这里往后读
        var anchorSec: Double = 0
        /// 原片时长，用来把「秒」换算成字节偏移
        var durationSec: Double = 0
        var closed = false

        init(key: String, total: Int64, fileURL: URL,
             server: ServerConfig, password: String, path: String) {
            self.key = key
            self.total = total
            self.fileURL = fileURL
            self.server = server
            self.password = password
            self.path = path
        }
    }

    private let q = DispatchQueue(label: "fn.bytecache")
    private let pQ = DispatchQueue(label: "fn.bytecache.prefetch")
    private var entries: [String: Entry] = [:]
    private var handles: [String: (write: FileHandle, read: FileHandle)] = [:]
    private var prefetching = false
    private let dir: URL

    init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("fnvideo", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    // MARK: - 键

    /// 同一个文件 = 同一个缓存（换分辨率档不影响原画档；带上大小是为了同一路径换文件时不串）
    static func key(server: ServerConfig, path: String, size: Int64) -> String {
        let raw = "\(server.host)|\(server.share)|\(path)|\(size)"
        var h: UInt64 = 0xcbf29ce484222325
        for b in raw.utf8 {
            h ^= UInt64(b)
            h = h &* 0x100000001b3
        }
        return String(format: "%016llx", h)
    }

    // MARK: - 注册 / 清理

    /// 开始给一个文件做本机缓存（重复调用无副作用）。返回缓存键
    @discardableResult
    func register(server: ServerConfig, password: String, path: String, size: Int64) -> String {
        let k = Self.key(server: server, path: path, size: size)
        q.sync {
            if entries[k] != nil { return }
            let e = Entry(key: k, total: max(0, size),
                          fileURL: dir.appendingPathComponent("\(k).dat"),
                          server: server, password: password, path: path)
            // 新片：清掉同名残留（上次可能被系统清理打断）
            try? FileManager.default.removeItem(at: e.fileURL)
            FileManager.default.createFile(atPath: e.fileURL.path, contents: nil)
            if let w = try? FileHandle(forWritingTo: e.fileURL),
               let r = try? FileHandle(forReadingFrom: e.fileURL) {
                handles[k] = (w, r)
            } else {
                return
            }
            entries[k] = e
        }
        startPrefetchIfNeeded()
        return k
    }

    /// 退出视频：断预读、关文件、删缓存
    func reset() {
        let list: [Entry] = q.sync {
            let l = Array(entries.values)
            entries.removeAll()
            return l
        }
        for e in list { e.closed = true }
        q.sync {
            for (k, h) in handles {
                try? h.write.close()
                try? h.read.close()
                if let e = list.first(where: { $0.key == k }) {
                    try? FileManager.default.removeItem(at: e.fileURL)
                }
            }
            handles.removeAll()
        }
        // 兜底：目录里没被登记的文件也删掉
        if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in files { try? FileManager.default.removeItem(at: f) }
        }
    }

    // MARK: - 查询

    /// 已缓存区间（占整片比例），给进度条画浅灰
    func ranges(key: String) -> [ClosedRange<Double>] {
        q.sync { () -> [ClosedRange<Double>] in
            guard let e = entries[key], e.total > 0 else { return [] }
            return e.segments.map {
                let lo = min(1, max(0, Double($0.lowerBound) / Double(e.total)))
                let hi = min(1, max(0, Double($0.upperBound) / Double(e.total)))
                return lo...hi
            }
        }
    }

    func cachedBytes(key: String) -> Int64 {
        let v: Int64 = q.sync { () -> Int64 in
            guard let e = entries[key] else { return Int64(0) }
            return e.segments.reduce(Int64(0)) { $0 + Int64($1.count) }
        }
        return v
    }

    private func coveredOnQ(_ e: Entry, _ at: Int64) -> Range<Int64>? {
        e.segments.first(where: { $0.contains(at) })
    }

    // MARK: - 读（命中磁盘就直接给，不碰 NAS）

    /// 只读已缓存部分；没命中返回 nil（调用方可以等或直接读 NAS）
    func readCached(key: String, at: Int64, want: Int64) -> Data? {
        q.sync { () -> Data? in
            guard let e = entries[key], let h = handles[key], let seg = coveredOnQ(e, at) else { return nil }
            let len = min(want, seg.upperBound - at)
            guard len > 0 else { return nil }
            do {
                try h.read.seek(toOffset: UInt64(at))
                let d = h.read.readData(ofLength: Int(len))
                return d.isEmpty ? nil : d
            } catch {
                return nil
            }
        }
    }

    /// 阻塞式读：先看磁盘，没有就让预读补，最多等 waitSeconds
    func waitCached(key: String, at: Int64, want: Int64) -> Data? {
        if let d = readCached(key: key, at: at, want: want) { return d }
        let deadline = Date().addingTimeInterval(Self.waitSeconds)
        while Date() < deadline {
            usleep(30000)
            if let d = readCached(key: key, at: at, want: want) { return d }
        }
        return nil
    }

    /// 把从 NAS 刚读到的一块也存进缓存（AVPlayer / VLC 直接读 SMB 时用）
    func store(key: String, at: Int64, data: Data) {
        guard !data.isEmpty else { return }
        q.sync {
            guard let e = entries[key], let h = handles[key] else { return }
            guard at >= 0, e.total <= 0 || at < e.total else { return }
            do {
                try h.write.seek(toOffset: UInt64(at))
                h.write.write(data)
                addSegmentOnQ(e, at..<(at + Int64(data.count)))
            } catch {
                return
            }
        }
    }

    private func addSegmentOnQ(_ e: Entry, _ r: Range<Int64>) {
        guard !r.isEmpty else { return }
        e.segments.append(r)
        e.segments.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int64>] = []
        for s in e.segments {
            if let last = merged.last, s.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, s.upperBound)
            } else {
                merged.append(s)
            }
        }
        e.segments = merged.filter { $0.count > 0 }
    }

    /// 用户划到某个时间点：预读起点立刻挪到这里，从这里一路读到片尾。
    /// 新节点前面还没缓完的空档不再补（不影响往后读的进度）；已经缓好的区间仍然保留。
    func seekAnchor(key: String, seconds: Double, duration: Double) {
        q.sync {
            guard let e = entries[key] else { return }
            if duration > 0 { e.durationSec = duration }
            let at = Self.byteOffset(seconds: seconds, duration: e.durationSec, total: e.total)
            e.anchorSec = max(0, seconds)
            e.next = at
        }
        startPrefetchIfNeeded()
    }

    static func byteOffset(seconds: Double, duration: Double, total: Int64) -> Int64 {
        guard duration > 0, total > 0 else { return 0 }
        let frac = min(1.0, max(0.0, seconds / duration))
        return Int64(Double(total) * frac)
    }

    // MARK: - 顺序预读（一路读到片尾，浅灰才会一直长）

    private func startPrefetchIfNeeded() {
        q.sync {
            if prefetching { return }
            prefetching = true
        }
        pQ.async { [weak self] in
            guard let self else { return }
            while true {
                let target: Entry? = self.q.sync { () -> Entry? in
                    guard let e = self.entries.values.first(where: { !$0.closed }) else { return nil }
                    return e
                }
                guard let e = target else { break }
                if e.closed { break }
                if e.total > 0, e.next >= e.total { break }
                // 这一块已经在缓存里（播放器先读到了），跳过
                let skip: Bool = self.q.sync {
                    if let seg = self.coveredOnQ(e, e.next) {
                        e.next = seg.upperBound
                        return true
                    }
                    return false
                }
                if skip { continue }
                let at = e.next
                let want = Int(min(Self.chunk, e.total > 0 ? e.total - at : Self.chunk))
                guard want > 0 else { break }
                var data: Data?
                for _ in 0..<3 {
                    if e.closed { break }
                    let sem = DispatchSemaphore(value: 0)
                    Task {
                        // 预读走单独一条连接（.browse），别和正在播的那条（.play）抢
                        data = try? await SMBStore.shared.readRange(server: e.server, password: e.password,
                                                                    path: e.path, offset: UInt64(at),
                                                                    length: want, lane: .browse)
                        sem.signal()
                    }
                    _ = sem.wait(timeout: .now() + 25)
                    if let d = data, !d.isEmpty { break }
                    Thread.sleep(forTimeInterval: 0.4)
                }
                guard let d = data, !d.isEmpty else { break }
                self.store(key: e.key, at: at, data: d)
                self.q.sync { e.next = max(e.next, at + Int64(d.count)) }
                // 别把 NAS 打满影响正在播的那条流
                Thread.sleep(forTimeInterval: 0.03)
            }
            self.q.sync { self.prefetching = false }
        }
    }
}

// MARK: - 本机缓存 HTTP 服务（VLC 播的就是它）

/// 把本机缓存当成本地视频服务：`/v/<key>` 支持 Range，命中磁盘立刻返回，
/// 没命中就让缓存补，再不行直接走 SMB 读一块（顺手也存进缓存）。
/// 转码档的分片服务（`/p/...`）交给 FnHlsCache。
final class FnCacheHttpServer {
    static let shared = FnCacheHttpServer()

    private var server: BSDHttpServer?
    private(set) var port: Int = 0
    private let lock = NSLock()

    /// 拿一个可以直接喂播放器的本地地址
    func url(for key: String) -> URL? {
        guard start() else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/v/\(key)")
    }

    func start() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let s = server, port > 0 { _ = s; return true }
        let srv = BSDHttpServer()
        srv.handler = { method, path, range in
            if path.hasPrefix("/p/") {
                return FnHlsCache.shared.handle(method: method, path: path)
            }
            return FnCacheHttpServer.shared.handleRaw(method: method, path: path, range: range)
        }
        guard srv.start() else { return false }
        server = srv
        port = srv.port
        return true
    }

    // MARK: 原画档：整文件按区间喂

    private func handleRaw(method: String, path: String, range: String?) -> Data {
        let comps = path.split(separator: "/")
        guard comps.count >= 2 else { return BSDHttpServer.plain("404 Not Found", "no key") }
        let key = String(comps[1])
        guard let e = FnSMBByteCache.shared.entryInfo(key: key) else {
            return BSDHttpServer.plain("404 Not Found", "no entry")
        }
        let total = e.total
        var a: Int64 = 0
        var end: Int64 = -1
        if let r = range {
            let v = r.split(separator: "=").last.map(String.init) ?? ""
            let parts = v.split(separator: "-", omittingEmptySubsequences: false)
            if let f = parts.first, let s = Int64(f.trimmingCharacters(in: .whitespaces)) { a = max(0, s) }
            if parts.count > 1, let t = Int64(parts[1].trimmingCharacters(in: .whitespaces)) { end = t }
        }
        // 一次最多回 2MB：VLC 的请求本来就是小块，回太大会把连接占住
        let maxChunk: Int64 = 2 * 1024 * 1024
        let want = (end >= a && end > 0) ? min(end - a + 1, maxChunk) : maxChunk

        if method.uppercased() == "HEAD" {
            var head = "HTTP/1.1 206 Partial Content\r\n"
            head += "Content-Type: \(e.mime)\r\n"
            head += "Accept-Ranges: bytes\r\n"
            if total > 0 { head += "Content-Range: bytes \(a)-\(a)/\(total)\r\n" }
            head += "Content-Length: 0\r\nConnection: close\r\n\r\n"
            return Data(head.utf8)
        }
        guard total <= 0 || a < total else { return BSDHttpServer.plain("416 Range Not Satisfiable", "eof") }

        var body = FnSMBByteCache.shared.readCached(key: key, at: a, want: want)
        if body == nil { body = FnSMBByteCache.shared.waitCached(key: key, at: a, want: want) }
        if body == nil {
            // 缓存没跟上（用户跳到还没读到的位置）：直接向 NAS 要一块，顺手存起来
            body = FnSMBByteCache.shared.directRead(key: key, at: a, want: want)
        }
        guard let data = body, !data.isEmpty else {
            return BSDHttpServer.plain("504 Gateway Timeout", "no data")
        }
        let last = a + Int64(data.count) - 1
        var head = "HTTP/1.1 206 Partial Content\r\n"
        head += "Content-Type: \(e.mime)\r\n"
        head += "Content-Length: \(data.count)\r\n"
        head += total > 0 ? "Content-Range: bytes \(a)-\(last)/\(total)\r\n" : "Content-Range: bytes \(a)-\(last)/*\r\n"
        head += "Accept-Ranges: bytes\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(data)
        return out
    }
}

extension FnSMBByteCache {
    struct EntryInfo {
        let total: Int64
        let mime: String
    }

    func entryInfo(key: String) -> EntryInfo? {
        let info: (Int64, String)? = syncInfo(key: key)
        guard let i = info else { return nil }
        return EntryInfo(total: i.0, mime: i.1)
    }

    private func syncInfo(key: String) -> (Int64, String)? {
        var r: (Int64, String)?
        q.sync {
            guard let e = entries[key] else { return }
            let ext = (e.path as NSString).pathExtension.lowercased()
            let mime: String
            switch ext {
            case "mkv", "mka", "webm": mime = "video/x-matroska"
            case "mp4", "m4v", "mov": mime = "video/mp4"
            case "avi": mime = "video/x-msvideo"
            case "ts", "m2ts", "mts": mime = "video/mp2t"
            default: mime = "application/octet-stream"
            }
            r = (e.total, mime)
        }
        return r
    }

    /// 缓存没命中时直接向 NAS 读一块（同步），读到就存进缓存，下次拖动就有浅灰兜底
    func directRead(key: String, at: Int64, want: Int64) -> Data? {
        guard let e = entry(key: key) else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var out: Data?
        Task {
            out = try? await SMBStore.shared.readRange(server: e.server, password: e.password,
                                                       path: e.path, offset: UInt64(max(0, at)),
                                                       length: Int(max(1, want)), lane: .play)
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 18)
        if let d = out, !d.isEmpty {
            store(key: key, at: at, data: d)
            return d
        }
        return nil
    }

    func entry(key: String) -> Entry? {
        q.sync { entries[key] }
    }
}
