import Foundation
import Network

/// 本地缓存代理（飞牛 HTTP 直出 + 独立下载线程 + 多段区间缓存）。
/// 本地服务用 BSD socket 手搓 HTTP（不用 NWListener，真机上那个起不来）。
final class FnLocalProxy {

    static let shared = FnLocalProxy()

    struct Route {
        let host: String
        let token: String
        let guid: String
        let total: Int64
        /// 走内置 SMB 读取时用。这时播放器拿到的地址里完全不含文件名，
        /// 所以文件名带 ～ ○ ー 全角符号、超长、怪编码都不影响播放。
        var smb: SMBSource? = nil
    }

    struct SMBSource {
        let server: ServerConfig
        let password: String
        let path: String
    }

    static let block: Int64 = 2 * 1024 * 1024
    static let chunk: Int64 = 4 * 1024 * 1024
    static let ahead: Int64 = 128 * 1024 * 1024
    static let workers = 1

    let queue = DispatchQueue(label: "fn.localproxy")

    private var routes: [String: Route] = [:]
    private var server: BSDHttpServer?
    private(set) var port: Int = 0

    private(set) var cachedFraction: Double = 0
    private(set) var statusText = "未启用"
    private(set) var connCount = 0
    private(set) var localURL: URL?

    private var cache: MediaCache?
    private var cacheKey: String?

    /// 由外部写入状态
    func note(_ s: String) {
        queue.async { self.statusText = s }
    }

    private func countConnection() {
        queue.async {
            self.connCount += 1
            if self.statusText.hasPrefix("代理"), self.statusText.contains("等播放器") {
                self.statusText = "播放器已连入（第 \(self.connCount) 次）"
            }
        }
    }

    /// 换成 localhost / 网卡 IP 的地址
    var altURL: URL? {
        guard let u = localURL else { return nil }
        return URL(string: u.absoluteString.replacingOccurrences(of: "127.0.0.1", with: "localhost"))
    }

    // MARK: - 启动 / 停止

    func start(host: String, token: String, guid: String, total: Int64) async -> URL? {
        await startRoute(Route(host: host, token: token, guid: guid, total: total))
    }

    /// 用内置 SMB 读取起代理：地址是 http://127.0.0.1:端口/m/随机key，文件名不出现在任何地方。
    /// 给「smb:// 拼不对、VLC 打不开」的怪名字文件用，播放器只管按字节区间要数据。
    func startSMB(server: ServerConfig, password: String, path: String, total: Int64) async -> URL? {
        await startRoute(Route(host: "", token: "", guid: "", total: total,
                               smb: SMBSource(server: server, password: password, path: path)))
    }

    private func startRoute(_ route: Route) async -> URL? {
        await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            queue.async {
                self.statusText = self.statusText.hasPrefix("代理") ? self.statusText : "代理启动中…"
                if self.routes.count > 40 { self.routes.removeAll() }
                let k = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(10))
                self.routes[k] = route
                if self.port > 0, self.server != nil {
                    let u = URL(string: "http://127.0.0.1:\(self.port)/m/\(k)")
                    self.localURL = u
                    cont.resume(returning: u)
                    return
                }
                // 旧服务清掉
                self.server?.stop()
                self.server = nil
                self.port = 0

                let srv = BSDHttpServer()
                srv.handler = { [weak self] method, path, range in
                    guard let self else { return BSDHttpServer.plain("503 Service Unavailable", "down") }
                    return self.response(method: method, path: path, range: range)
                }
                if srv.start() {
                    self.server = srv
                    self.port = srv.port
                    let u = URL(string: "http://127.0.0.1:\(srv.port)/m/\(k)")
                    self.localURL = u
                    self.statusText = "代理已起(\(srv.port))，等播放器连入"
                    cont.resume(returning: u)
                } else {
                    self.statusText = "本地端口监听失败"
                    cont.resume(returning: nil)
                }
            }
        }
    }

    func stop() {
        queue.async {
            self.server?.stop()
            self.server = nil
            self.port = 0
            self.routes.removeAll()
            self.cache?.shutdown(delete: true)
            self.cache = nil
            self.cacheKey = nil
            self.cachedFraction = 0
            self.localURL = nil
            self.statusText = "未启用"
            self.connCount = 0
        }
    }

    // MARK: - 请求处理（在 socket 后台线程调用，所有缓存操作回队列串行）

    private func response(method: String, path: String, range: String?) -> Data {
        let k = path.split(separator: "/").last.map(String.init) ?? ""
        countConnection()
        guard let route = queue.sync(execute: { self.routes[k] }) else {
            return BSDHttpServer.plain("404 Not Found", "no route")
        }

        var a: Int64 = 0
        var end: Int64 = -1
        if let r = range {
            let v = r.split(separator: "=").last.map(String.init) ?? ""
            let comps = v.split(separator: "-", omittingEmptySubsequences: false)
            if let f = comps.first, let s = Int64(f.trimmingCharacters(in: .whitespaces)) { a = max(0, s) }
            if comps.count > 1, let e = Int64(comps[1].trimmingCharacters(in: .whitespaces)) { end = e }
        }
        let want = (end >= a && end > 0) ? min(end - a + 1, FnLocalProxy.block) : FnLocalProxy.block
        let total = route.total

        if method.uppercased() == "HEAD" {
            var head = "HTTP/1.1 206 Partial Content\r\n"
            head += "Content-Type: video/x-matroska\r\n"
            head += "Content-Length: \(want)\r\n"
            if total > 0 { head += "Content-Range: bytes \(a)-\(a + want - 1)/\(total)\r\n" }
            head += "Accept-Ranges: bytes\r\nConnection: close\r\n\r\n"
            return Data(head.utf8)
        }

        if total > 0 && a >= total { return BSDHttpServer.plain("416 Range Not Satisfiable", "eof") }

        // 命中就直接读；没命中就等下载线程补上（最多 10 秒）
        var data: Data?
        let deadline = Date().addingTimeInterval(10)
        while data == nil && Date() < deadline {
            data = queue.sync { [self] in
                let c = self.ensureOnQueue(route: route, key: k, at: a)
                return c.read(at: a, want: want)
            }
            if data == nil { usleep(25000) }
        }
        guard let body = data else {
            return BSDHttpServer.plain("504 Gateway Timeout", "download slow")
        }
        let last = a + Int64(body.count) - 1
        let rangeStr = total > 0 ? "bytes \(a)-\(last)/\(total)" : "bytes \(a)-\(last)/*"
        var head = "HTTP/1.1 206 Partial Content\r\n"
        head += "Content-Type: video/x-matroska\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Content-Range: \(rangeStr)\r\n"
        head += "Accept-Ranges: bytes\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }

    // MARK: - 缓存对象

    private func ensureOnQueue(route: Route, key: String, at a: Int64) -> MediaCache {
        if let c = cache, cacheKey == key {
            c.touchPlayhead(a)
            refreshOnQueue()
            return c
        }
        cache?.shutdown(delete: true)
        let c = MediaCache(key: key, route: route)
        c.openFile()
        cache = c
        cacheKey = key
        c.touchPlayhead(a)
        refreshOnQueue()
        return c
    }

    func refreshOnQueue() {
        guard let c = cache else { return }
        cachedFraction = c.fraction
        statusText = c.status
    }

    // MARK: - 自检

    /// 逐个地址自连，返回第一个能通的
    func probeCandidates() async -> (URL, String)? {
        guard let base = localURL else { return nil }
        var list: [(String, URL)] = [("127", base)]
        if let alt = altURL { list.append(("localhost", alt)) }
        if let ip = LocalProxyHelpers.lanIP(),
           let u = URL(string: base.absoluteString.replacingOccurrences(of: "127.0.0.1", with: ip)) {
            list.append((ip, u))
        }
        var report = ""
        for (name, url) in list {
            let code = await selfProbe(url)
            report += "\(name)=\(code == -1 ? "失败" : "\(code)") "
            if code == 200 || code == 206 {
                note("代理自检 \(report)")
                return (url, report)
            }
        }
        note("代理自检全不通：\(report)")
        return nil
    }

    private func selfProbe(_ u: URL) async -> Int {
        var req = URLRequest(url: u)
        req.timeoutInterval = 6
        req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        do {
            let (_, r) = try await URLSession.shared.data(for: req)
            return (r as? HTTPURLResponse)?.statusCode ?? -1
        } catch {
            return -1
        }
    }

    func selfTest() async -> String {
        guard let u = localURL else { return "自检：没有本地地址" }
        var req = URLRequest(url: u)
        req.timeoutInterval = 10
        req.setValue("bytes=0-1048575", forHTTPHeaderField: "Range")
        do {
            let (d, r) = try await URLSession.shared.data(for: req)
            let code = (r as? HTTPURLResponse)?.statusCode ?? -1
            return "自检：HTTP \(code)，返回 \(d.count) 字节"
        } catch {
            return "自检失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - BSD socket HTTP 服务

final class BSDHttpServer {

    private var listenFD: Int32 = -1
    private(set) var port: Int = 0
    private var running = false
    /// (method, path, rangeHeader) -> 完整 HTTP 响应字节
    var handler: ((String, String, String?) -> Data)?

    static func plain(_ status: String, _ text: String) -> Data {
        let body = Data(text.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }

    func start() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = 0          // INADDR_ANY：回环和网卡都能连

        let rc = withUnsafePointer(to: &addr) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { close(fd); return false }
        guard listen(fd, 32) == 0 else { close(fd); return false }

        var got = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let grc = withUnsafeMutablePointer(to: &got) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard grc == 0 else { close(fd); return false }
        port = Int(UInt16(bigEndian: got.sin_port))
        listenFD = fd
        running = true

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop(fd)
        }
        return true
    }

    func stop() {
        running = false
        if listenFD >= 0 { close(listenFD); listenFD = -1 }
    }

    private func acceptLoop(_ fd: Int32) {
        while running {
            var cli = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let c = withUnsafeMutablePointer(to: &cli) { p -> Int32 in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &len) }
            }
            if c < 0 {
                if !running { break }
                usleep(50000)
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handle(c)
            }
        }
    }

    private func handle(_ fd: Int32) {
        defer { close(fd) }
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while buf.count < 65536 {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            buf.append(contentsOf: chunk[0..<n])
            if buf.range(of: Data([13, 10, 13, 10])) != nil { break }
        }
        guard let sep = buf.range(of: Data([13, 10, 13, 10])) else { return }
        let headData = buf.subdata(in: 0..<sep.lowerBound)
        let text = String(decoding: headData, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1])
        let range = lines.first(where: { $0.lowercased().hasPrefix("range:") })
            .map { $0.split(separator: ":", maxSplits: 1).last.map(String.init) ?? "" }?
            .trimmingCharacters(in: .whitespaces)

        let resp = handler?(method, path, range) ?? BSDHttpServer.plain("500 Internal", "no handler")
        resp.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            let total = raw.count
            while sent < total {
                let n = send(fd, base.advanced(by: sent), total - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}

// MARK: - 一路区间下载

final class Fetch {
    let start: Int64
    let len: Int64
    var written: Int64 = 0
    var conn: NWConnection?
    var headDone = false
    var headBuf = Data()
    var finished = false

    init(start: Int64, len: Int64) {
        self.start = start
        self.len = len
    }
}

// MARK: - 区间缓存（只允许在 FnLocalProxy.queue 上操作）

final class MediaCache {

    let key: String
    let route: FnLocalProxy.Route
    let fileURL: URL
    private var writeHandle: FileHandle?
    private var readHandle: FileHandle?

    private(set) var segments: [Range<Int64>] = []
    private var playhead: Int64 = 0
    private var fetchPos: Int64 = 0
    private var eof = false
    private var fetches: [Fetch] = []
    private var hits = 0
    private var misses = 0

    var maxCachedEnd: Int64 { segments.map(\.upperBound).max() ?? 0 }

    var fraction: Double {
        guard route.total > 0 else { return 0 }
        return min(1, Double(maxCachedEnd) / Double(route.total))
    }

    var status: String {
        let mb = { (v: Int64) -> String in String(format: "%.0f", Double(v) / 1048576.0) }
        let total = route.total > 0 ? mb(route.total) : "?"
        let req = hits + misses
        let rate = req > 0 ? Int(Double(hits) / Double(req) * 100) : 0
        return "缓存 \(mb(maxCachedEnd))MB / \(total)MB · 命中 \(rate)% · 并发 \(fetches.count)"
    }

    init(key: String, route: FnLocalProxy.Route) {
        self.key = key
        self.route = route
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("fnproxy", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("\(key).cache")
    }

    func openFile() {
        try? FileManager.default.removeItem(at: fileURL)
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        writeHandle = try? FileHandle(forUpdating: fileURL)
        readHandle = try? FileHandle(forReadingFrom: fileURL)
    }

    func shutdown(delete: Bool) {
        fetches.forEach { $0.conn?.cancel() }
        fetches.removeAll()
        try? writeHandle?.close()
        try? readHandle?.close()
        writeHandle = nil
        readHandle = nil
        if delete { try? FileManager.default.removeItem(at: fileURL) }
    }

    func touchPlayhead(_ a: Int64) {
        playhead = a
        if !covered(a) { fetchPos = a }
        pump()
    }

    private func covered(_ a: Int64) -> Bool {
        segments.contains { $0.contains(a) }
    }

    private func pump() {
        guard writeHandle != nil else { return }
        let limit: Int64 = route.total > 0
            ? min(route.total, playhead + FnLocalProxy.ahead)
            : playhead + FnLocalProxy.ahead
        while fetches.count < FnLocalProxy.workers, fetchPos < limit, !eof {
            if let seg = segments.first(where: { $0.contains(fetchPos) }) {
                fetchPos = seg.upperBound
                continue
            }
            startFetch(at: fetchPos, len: FnLocalProxy.chunk)
            fetchPos += FnLocalProxy.chunk
        }
    }

    private func startFetch(at s: Int64, len: Int64) {
        guard let port = NWEndpoint.Port(rawValue: 5666) else { return }
        var realLen = len
        if route.total > 0 { realLen = min(len, max(1, route.total - s)) }

        let f = Fetch(start: s, len: realLen)
        fetches.append(f)

        // 内置 SMB 读取：不建 HTTP 连接，直接按区间向 NAS 要数据
        if let src = route.smb {
            startFetchSMB(f, src: src)
            return
        }

        let conn = NWConnection(host: NWEndpoint.Host(route.host), port: port, using: .tcp)
        f.conn = conn
        var req = "GET /v/api/v1/media/range/\(route.guid) HTTP/1.1\r\n"
        req += "Host: \(route.host):5666\r\n"
        req += "Authorization: \(route.token)\r\n"
        req += "User-Agent: FnShare/1.0 (iPhone; iOS)\r\n"
        req += "Accept: */*\r\n"
        req += "Range: bytes=\(s)-\(s + realLen - 1)\r\n"
        req += "Connection: close\r\n\r\n"

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                conn.send(content: Data(req.utf8), completion: .contentProcessed { err in
                    if err != nil { self.finishFetch(f) } else { self.readFetch(f) }
                })
            case .failed, .cancelled:
                self.finishFetch(f)
            default: break
            }
        }
        conn.start(queue: FnLocalProxy.shared.queue)
    }

    /// 走应用内 SMB（AMSMB2）分段读：每次 1MB，按顺序填进缓存文件。
    /// 完全按「字节偏移 + 原始路径」取数，播放器地址里没有文件名，所以怪名字也能播。
    private func startFetchSMB(_ f: Fetch, src: FnLocalProxy.SMBSource) {
        let q = FnLocalProxy.shared.queue
        Task.detached(priority: .userInitiated) { [weak self] in
            var off = f.start
            let end = f.start + f.len
            while off < end {
                if f.finished || f.written >= f.len { break }
                let n = min(Int64(1024 * 1024), end - off)
                var got: Data?
                do {
                    got = try await SMBStore.shared.readRange(server: src.server, password: src.password,
                                                              path: src.path, offset: UInt64(off),
                                                              length: Int(n), lane: .play)
                } catch {
                    got = nil
                }
                guard let d = got, !d.isEmpty else { break }
                off += Int64(d.count)
                q.sync { self?.append(f, d) }
            }
            q.sync { self?.finishFetch(f) }
        }
    }

    private func readFetch(_ f: Fetch) {
        guard let conn = f.conn, !f.finished else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 128 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !f.finished else { return }
            if let d = data, !d.isEmpty {
                if f.headDone {
                    self.append(f, d)
                } else {
                    f.headBuf.append(d)
                    if let sep = f.headBuf.range(of: Data([13, 10, 13, 10])) {
                        let head = f.headBuf.subdata(in: 0..<sep.lowerBound)
                        let body = f.headBuf.subdata(in: sep.upperBound..<f.headBuf.count)
                        f.headBuf.removeAll()
                        let txt = String(decoding: head, as: UTF8.self)
                        guard txt.hasPrefix("HTTP/1.1 206") || txt.hasPrefix("HTTP/1.1 200")
                                || txt.hasPrefix("HTTP/1.0 206") || txt.hasPrefix("HTTP/1.0 200") else {
                            self.finishFetch(f)
                            return
                        }
                        f.headDone = true
                        if !body.isEmpty { self.append(f, body) }
                    } else if f.headBuf.count > 32 * 1024 {
                        self.finishFetch(f)
                        return
                    }
                }
            }
            if isComplete || error != nil { self.finishFetch(f); return }
            if f.written >= f.len { self.finishFetch(f); return }
            self.readFetch(f)
        }
    }

    private func append(_ f: Fetch, _ d: Data) {
        guard let wh = writeHandle else { return }
        var data = d
        let room = f.len - f.written
        if room <= 0 { return }
        if Int64(data.count) > room { data = data.prefix(Int(room)) }
        let at = f.start + f.written
        do {
            try wh.seek(toOffset: UInt64(at))
            wh.write(data)
        } catch {
            finishFetch(f)
            return
        }
        f.written += Int64(data.count)
        addSegment(at..<(at + Int64(data.count)))
        FnLocalProxy.shared.refreshOnQueue()
        if f.written >= f.len { finishFetch(f) }
    }

    private func finishFetch(_ f: Fetch) {
        guard !f.finished else { return }
        f.finished = true
        f.conn?.cancel()
        fetches.removeAll { $0 === f }
        if route.total > 0, maxCachedEnd >= route.total { eof = true }
        FnLocalProxy.shared.refreshOnQueue()
        pump()
    }

    private func addSegment(_ r: Range<Int64>) {
        guard !r.isEmpty else { return }
        segments.append(r)
        segments.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int64>] = []
        for s in segments {
            if let last = merged.last, s.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, s.upperBound)
            } else {
                merged.append(s)
            }
        }
        segments = merged
    }

    func read(at a: Int64, want: Int64) -> Data? {
        guard let seg = segments.first(where: { $0.contains(a) }), seg.upperBound > a else {
            misses += 1
            return nil
        }
        let len = min(want, seg.upperBound - a)
        guard len > 0, let rh = readHandle else { misses += 1; return nil }
        do {
            try rh.seek(toOffset: UInt64(a))
            let d = rh.readData(ofLength: Int(len))
            if d.isEmpty { misses += 1; return nil }
            hits += 1
            return d
        } catch {
            misses += 1
            return nil
        }
    }
}

enum LocalProxyHelpers {
    /// 取本机网卡的 IPv4（回环连不上时的备选）
    static func lanIP() -> String? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return nil }
        defer { freeifaddrs(first) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        var fallback: String?
        while let cur = ptr {
            let info = cur.pointee
            ptr = info.ifa_next
            guard let addrPtr = info.ifa_addr else { continue }
            guard addrPtr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: info.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let rc = getnameinfo(addrPtr, socklen_t(addrPtr.pointee.sa_len),
                                 &host, socklen_t(NI_MAXHOST), nil, 0, NI_NUMERICHOST)
            guard rc == 0 else { continue }
            let ip = String(cString: host)
            if name == "en0" { return ip }
            if name.hasPrefix("en") { fallback = fallback ?? ip }
        }
        return fallback
    }
}
