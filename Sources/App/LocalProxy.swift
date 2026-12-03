import Foundation
import Network

/// 本地缓存代理（飞牛 HTTP 直出 + 独立下载线程 + 多段区间缓存）。
/// 与飞牛/夸克播放器同一思路：独立下载线程把播放头前方的数据灌进沙盒缓存文件，
/// 区间表记录已下载段（永久保留），VLC 请求命中区间就直接读本地，未命中就从播放头重新下。
final class FnLocalProxy {

    static let shared = FnLocalProxy()

    struct Route {
        let host: String
        let token: String
        let guid: String
        let total: Int64
    }

    static let block: Int64 = 2 * 1024 * 1024
    static let chunk: Int64 = 8 * 1024 * 1024
    static let ahead: Int64 = 1200 * 1024 * 1024
    static let workers = 4

    fileprivate let queue = DispatchQueue(label: "fn.localproxy")
    fileprivate var routes: [String: Route] = [:]
    private var listener: NWListener?
    private var port: Int = 0

    private(set) var cachedFraction: Double = 0
    private(set) var statusText = "未启用"
    private(set) var connCount = 0

    /// 由外部写入状态（失败原因、回退原因都能直接看到）
    func note(_ s: String) {
        queue.async { self.statusText = s }
    }

    fileprivate func countConnection() {
        connCount += 1
        if statusText.hasPrefix("代理已起") || statusText.hasPrefix("代理启动中") || statusText.hasPrefix("localhost") {
            statusText = "VLC 已连入（第 \(connCount) 次），正在响应…"
        }
    }

    private(set) var localURL: URL?

    /// 同样的地址换成 localhost（有些播放内核不吃 127.0.0.1 字面量）
    var altURL: URL? {
        guard let u = localURL else { return nil }
        return URL(string: u.absoluteString.replacingOccurrences(of: "127.0.0.1", with: "localhost"))
    }

    /// 逐个回环/网卡地址自连测试，挑一个真能通的给 VLC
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

    fileprivate var cache: MediaCache?
    private var cacheKey: String?

    func start(host: String, token: String, guid: String, total: Int64) async -> URL? {
        await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            queue.async {
                self.statusText = "代理启动中…"
                self.connCount = 0
                if self.routes.count > 40 { self.routes.removeAll() }
                let k = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(10))
                self.routes[k] = Route(host: host, token: token, guid: guid, total: total)
                if self.port > 0, self.listener != nil {
                    let u = URL(string: "http://127.0.0.1:\(self.port)/m/\(k)")
                    self.localURL = u
                    cont.resume(returning: u)
                    return
                }
                self.boot(attempt: 0, cont: cont, key: k)
            }
        }
    }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            self.port = 0
            self.routes.removeAll()
            self.cache?.shutdown(delete: true)
            self.cache = nil
            self.cacheKey = nil
            self.cachedFraction = 0
            self.localURL = nil
            self.statusText = "未启用"
        }
    }

    fileprivate func ensure(route: Route, key: String, at a: Int64) -> MediaCache {
        if let c = cache, cacheKey == key {
            c.touchPlayhead(a)
            refresh()
            return c
        }
        cache?.shutdown(delete: true)
        let c = MediaCache(key: key, route: route)
        c.openFile()
        cache = c
        cacheKey = key
        c.touchPlayhead(a)
        refresh()
        return c
    }

    fileprivate func refresh() {
        guard let c = cache else { return }
        cachedFraction = c.fraction
        statusText = c.status
    }

    private final class BootState { var settled = false }

    private func boot(attempt: Int, cont: CheckedContinuation<URL?, Never>, key: String) {
        if attempt > 6 {
            cont.resume(returning: nil)
            return
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = false

        let l: NWListener
        do { l = try NWListener(using: params, on: .any) } catch {
            cont.resume(returning: nil); return
        }
        l.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            ProxyConnection(client: conn, proxy: self).start()
        }
        let st = BootState()
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self, let l, !st.settled else { return }
            switch state {
            case .ready:
                st.settled = true
                self.listener = l
                self.port = Int(l.port?.rawValue ?? 0)
                guard self.port > 0 else { cont.resume(returning: nil); return }
                self.statusText = "代理已起(\(self.port))，等播放器连入"
                let u = URL(string: "http://127.0.0.1:\(self.port)/m/\(key)")
                self.localURL = u
                cont.resume(returning: u)
            case .failed:
                st.settled = true
                l.cancel()
                self.boot(attempt: attempt + 1, cont: cont, key: key)
            default: break
            }
        }
        queue.asyncAfter(deadline: .now() + 1.5) { [weak self, weak l] in
            guard let self, let l, !st.settled else { return }
            st.settled = true
            l.cancel()
            self.boot(attempt: attempt + 1, cont: cont, key: key)
        }
        l.start(queue: queue)
    }
}

fileprivate final class Fetch {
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

fileprivate final class MediaCache {

    let key: String
    let route: FnLocalProxy.Route
    let fileURL: URL
    private var writeHandle: FileHandle?
    private var readHandle: FileHandle?

    private(set) var segments: [Range<Int64>] = []
    private(set) var playhead: Int64 = 0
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
        return "缓存 \(mb(maxCachedEnd))MB / \(total)MB · 命中 \(rate)% · 并发 \(fetches.count) · 连接 \(FnLocalProxy.shared.connCount)"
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
        FnLocalProxy.shared.refresh()
        if f.written >= f.len { finishFetch(f) }
    }

    private func finishFetch(_ f: Fetch) {
        guard !f.finished else { return }
        f.finished = true
        f.conn?.cancel()
        fetches.removeAll { $0 === f }
        if route.total > 0, maxCachedEnd >= route.total { eof = true }
        FnLocalProxy.shared.refresh()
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

private final class ProxyConnection {

    private let client: NWConnection
    private let proxy: FnLocalProxy
    private let queue: DispatchQueue
    private var reqBuf = Data()
    private var closing = false

    init(client: NWConnection, proxy: FnLocalProxy) {
        self.client = client
        self.proxy = proxy
        self.queue = proxy.queue
    }

    func start() {
        client.start(queue: queue)
        readRequest()
    }

    private func readRequest() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closing else { return }
            if let d = data, !d.isEmpty {
                self.reqBuf.append(d)
                if self.reqBuf.range(of: Data([13, 10, 13, 10])) != nil {
                    self.handleRequest()
                    return
                }
                if self.reqBuf.count > 64 * 1024 { self.shutdown(); return }
            }
            if isComplete || error != nil { self.shutdown(); return }
            self.readRequest()
        }
    }

    private func handleRequest() {
        let text = String(decoding: reqBuf, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { shutdown(); return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { shutdown(); return }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1])

        let k = path.split(separator: "/").last.map(String.init) ?? ""
        proxy.countConnection()
        guard let route = proxy.routes[k] else {
            proxy.note("404 路径不认识：\(path.prefix(60))")
            sendPlain(status: "404 Not Found", text: "no route")
            return
        }

        var a: Int64 = 0
        var end: Int64 = -1
        if let rl = lines.first(where: { $0.lowercased().hasPrefix("range:") }) {
            let v = rl.split(separator: "=").last.map(String.init) ?? ""
            let comps = v.split(separator: "-", omittingEmptySubsequences: false)
            if let f = comps.first, let s = Int64(f.trimmingCharacters(in: .whitespaces)) {
                a = max(0, s)
            }
            if comps.count > 1, let e = Int64(comps[1].trimmingCharacters(in: .whitespaces)) {
                end = e
            }
        }
        let want = (end > 0 && end >= a) ? min(end - a + 1, FnLocalProxy.block) : FnLocalProxy.block

        if method == "HEAD" {
            sendHead(from: a, want: want, total: route.total)
            return
        }
        serve(route: route, key: k, from: a, want: want)
    }

    private func sendHead(from a: Int64, want: Int64, total: Int64) {
        let remaining = total > 0 ? max(0, total - a) : want
        let len = min(want, remaining)
        var head = "HTTP/1.1 206 Partial Content\r\n"
        head += "Content-Type: application/octet-stream\r\n"
        head += "Content-Length: \(len)\r\n"
        if total > 0 { head += "Content-Range: bytes \(a)-\(a + max(0, len - 1))/\(total)\r\n" }
        head += "Accept-Ranges: bytes\r\n"
        head += "Connection: close\r\n\r\n"
        closing = true
        client.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] _ in
            self?.client.cancel()
        })
    }

    private func serve(route: FnLocalProxy.Route, key: String, from a: Int64, want: Int64, tries: Int = 0) {
        if route.total > 0 && a >= route.total {
            sendPlain(status: "416 Range Not Satisfiable", text: "eof")
            return
        }
        let c = proxy.ensure(route: route, key: key, at: a)
        if let data = c.read(at: a, want: want) {
            sendData(data, from: a, total: route.total)
            return
        }
        guard tries < 320 else {
            sendPlain(status: "504 Gateway Timeout", text: "download slow")
            return
        }
        queue.asyncAfter(deadline: .now() + 0.025) { [weak self] in
            self?.serve(route: route, key: key, from: a, want: want, tries: tries + 1)
        }
    }

    private func sendData(_ data: Data, from a: Int64, total: Int64) {
        let last = a + Int64(data.count) - 1
        let range = total > 0 ? "bytes \(a)-\(last)/\(total)" : "bytes \(a)-\(last)/*"
        var head = "HTTP/1.1 206 Partial Content\r\n"
        head += "Content-Type: application/octet-stream\r\n"
        head += "Content-Length: \(data.count)\r\n"
        head += "Content-Range: \(range)\r\n"
        head += "Accept-Ranges: bytes\r\n"
        head += "Connection: close\r\n\r\n"
        closing = true
        client.send(content: Data(head.utf8) + data, completion: .contentProcessed { [weak self] _ in
            self?.client.cancel()
        })
    }

    private func sendPlain(status: String, text: String) {
        let body = Data(text.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        closing = true
        client.send(content: Data(head.utf8) + body, completion: .contentProcessed { [weak self] _ in
            self?.client.cancel()
        })
    }

    private func shutdown() {
        guard !closing else { return }
        closing = true
        client.cancel()
    }
}

enum LocalProxyHelpers {
    /// 取本机 en0 的 IPv4（连不上回环时的备选地址）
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
