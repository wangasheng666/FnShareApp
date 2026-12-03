import Foundation
import Network

/// 本地缓存代理（飞牛 HTTP 直出 + 以播放位置为起点的滚动预读窗口）。
///
/// 行为：
/// 1. VLC 播 `http://127.0.0.1:<port>/m/<key>`，这个地址由本机代理提供；
/// 2. 代理收到 VLC 的 `Range: bytes=A-` 请求，就从 A 开始向 NAS 顺序读，边读边写进沙盒缓存文件，
///    同时把读到的数据回给 VLC。所以「缓存条从白点往前长」，拖动进度条后是**从新位置重新开始**，
///    不会从文件头重下；
/// 3. 预读不跟着 VLC 停下来：VLC 断开后代理继续往前读（最多 aheadLimit 字节），
///    播放头前面始终有一段已经落在本地磁盘的数据；
/// 4. 后续请求若落在已缓存区间，直接从缓存文件回，不再走 NAS（本地秒开）；
/// 5. 退出播放页时 `stop()` 把缓存文件删掉，不占空间。
final class FnLocalProxy {

    static let shared = FnLocalProxy()

    struct Route {
        let host: String
        let token: String
        let guid: String
        let total: Int64
    }

    /// 每次回给 VLC 的最大块（太小请求太频繁，太大起播等待变长）
    static let block: Int64 = 4 * 1024 * 1024
    /// 播放头前方最多预读到多少字节
    static let aheadLimit: Int64 = 320 * 1024 * 1024

    fileprivate let queue = DispatchQueue(label: "fn.localproxy")
    fileprivate var routes: [String: Route] = [:]
    private var listener: NWListener?
    private var port: Int = 0

    /// 当前窗口已缓存到的位置（相对整片的 0–1），给进度条灰条用
    private(set) var cachedFraction: Double = 0

    fileprivate var activeKey: String?
    fileprivate var activeWindow: CacheWindow?

    // MARK: - 启停

    func start(host: String, token: String, guid: String, total: Int64) async -> URL? {
        await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            queue.async {
                if self.routes.count > 40 { self.routes.removeAll() }
                let k = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(10))
                self.routes[k] = Route(host: host, token: token, guid: guid, total: total)
                if self.port > 0, self.listener != nil {
                    cont.resume(returning: URL(string: "http://127.0.0.1:\(self.port)/m/\(k)"))
                    return
                }
                self.boot(attempt: 0, cont: cont, key: k)
            }
        }
    }

    /// 精确通知灰条变化（预读每推进一块就刷一次）
    fileprivate func refreshFraction() {
        guard let w = activeWindow else { return }
        cachedFraction = w.fraction
    }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            self.port = 0
            self.routes.removeAll()
            self.activeWindow?.teardown(deleteFile: true)
            self.activeWindow = nil
            self.activeKey = nil
            self.cachedFraction = 0
        }
    }

    // MARK: - 缓存窗口

    /// 取（必要时新建 / 重定位）当前缓存窗口。a 不在已缓存区间就从 a 重新开始读
    fileprivate func window(key: String, route: Route, from a: Int64) -> CacheWindow {
        if let w = activeWindow, activeKey == key, w.pending(a) {
            w.touch()
            return w
        }
        activeWindow?.teardown(deleteFile: true)
        let w = CacheWindow(key: key, route: route)
        w.startReader(from: a)
        activeWindow = w
        activeKey = key
        cachedFraction = w.fraction
        return w
    }

    // MARK: - 监听

    private final class BootState { var settled = false }

    private func boot(attempt: Int, cont: CheckedContinuation<URL?, Never>, key: String) {
        if attempt > 6 {
            cont.resume(returning: nil)
            return
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredInterfaceType = .loopback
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
                cont.resume(returning: URL(string: "http://127.0.0.1:\(self.port)/m/\(key)"))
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

// MARK: - 一个缓存窗口：从 start 开始顺序读 NAS，写本地文件

fileprivate final class CacheWindow {

    let key: String
    let route: FnLocalProxy.Route
    let fileURL: URL
    private var writeHandle: FileHandle?
    private var readHandle: FileHandle?
    /// 窗口起点（字节）
    private(set) var start: Int64 = 0
    /// 从 start 开始已经写进文件的字节数
    private(set) var filled: Int64 = 0
    private(set) var eof = false

    private var reader: NWConnection?
    private var headDone = false
    private var headBuf = Data()
    private var lastTouch = Date()

    /// 已缓存到整片的哪个位置（0–1）
    var fraction: Double {
        guard route.total > 0 else { return 0 }
        return min(1, Double(start + filled) / Double(route.total))
    }

    private var aheadLimit: Int64 {
        // 总大小未知时按默认上限走，否则窗口会是 0 字节、一个字节都读不进来
        if route.total <= 0 { return FnLocalProxy.aheadLimit }
        return min(FnLocalProxy.aheadLimit, max(0, route.total - start))
    }

    init(key: String, route: FnLocalProxy.Route) {
        self.key = key
        self.route = route
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("fnproxy", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("\(key).cache")
    }

    func touch() { lastTouch = Date() }

    /// a 是否落在已缓存区间内（可读）
    func covers(_ a: Int64) -> Bool {
        a >= start && a < start + filled
    }

    /// a 是否落在窗口里（含正被预读填进来的尾部），顺序播放时不要重置窗口
    func pending(_ a: Int64) -> Bool {
        a >= start && a <= start + filled
    }

    // MARK: 起预读

    func startReader(from a: Int64) {
        stopReader()
        try? FileManager.default.removeItem(at: fileURL)
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        writeHandle = try? FileHandle(forWritingTo: fileURL)
        readHandle = nil
        start = a
        filled = 0
        eof = false
        headDone = false
        headBuf = Data()
        touch()

        guard let port = NWEndpoint.Port(rawValue: 5666) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(route.host), port: port, using: .tcp)
        reader = conn
        var req = "GET /v/api/v1/media/range/\(route.guid) HTTP/1.1\r\n"
        req += "Host: \(route.host):5666\r\n"
        req += "Authorization: \(route.token)\r\n"
        req += "User-Agent: FnShare/1.0 (iPhone; iOS)\r\n"
        req += "Accept: */*\r\n"
        req += "Range: bytes=\(a)-\r\n"
        req += "Connection: close\r\n\r\n"

        conn.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            switch s {
            case .ready:
                conn.send(content: Data(req.utf8), completion: .contentProcessed { err in
                    if err != nil { self.eof = true; self.stopReader() } else { self.readMore() }
                })
            case .failed, .cancelled:
                self.eof = true
            default: break
            }
        }
        conn.start(queue: FnLocalProxy.shared.queue)
    }

    func stopReader() {
        reader?.cancel()
        reader = nil
    }

    func teardown(deleteFile: Bool) {
        stopReader()
        try? writeHandle?.close()
        try? readHandle?.close()
        writeHandle = nil
        readHandle = nil
        if deleteFile { try? FileManager.default.removeItem(at: fileURL) }
    }

    // MARK: 读 NAS 并写盘

    private func readMore() {
        guard let reader else { return }
        if filled >= aheadLimit { stopReader(); return }

        reader.receive(minimumIncompleteLength: 1, maximumLength: 128 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let d = data, !d.isEmpty {
                if self.headDone {
                    self.append(d)
                } else {
                    self.headBuf.append(d)
                    if let sep = self.headBuf.range(of: Data([13, 10, 13, 10])) {
                        let head = self.headBuf.subdata(in: 0..<sep.lowerBound)
                        let body = self.headBuf.subdata(in: sep.upperBound..<self.headBuf.count)
                        self.headBuf.removeAll()
                        let text = String(decoding: head, as: UTF8.self)
                        // 401/403/404 之类直接停，交给上层回退 SMB
                        if !(text.hasPrefix("HTTP/1.1 206") || text.hasPrefix("HTTP/1.1 200")
                             || text.hasPrefix("HTTP/1.0 206") || text.hasPrefix("HTTP/1.0 200")) {
                            self.eof = true
                            self.stopReader()
                            return
                        }
                        self.headDone = true
                        if !body.isEmpty { self.append(body) }
                    } else if self.headBuf.count > 32 * 1024 {
                        self.eof = true
                        self.stopReader()
                        return
                    }
                }
            }
            if isComplete || error != nil {
                self.eof = true
                self.stopReader()
                return
            }
            if self.filled >= self.aheadLimit { self.stopReader(); return }
            self.readMore()
        }
    }

    private func append(_ d: Data) {
        let room = aheadLimit - filled
        guard room > 0 else { stopReader(); return }
        let chunk = d.count > Int(room) ? d.prefix(Int(room)) : d
        writeHandle?.write(Data(chunk))
        filled += Int64(chunk.count)
        FnLocalProxy.shared.refreshFraction()
        if filled >= aheadLimit { stopReader() }
    }

    // MARK: 从缓存文件里取数据

    func readBlock(from a: Int64, max len: Int64) -> Data? {
        guard covers(a) else { return nil }
        let rel = a - start
        if readHandle == nil { readHandle = try? FileHandle(forReadingFrom: fileURL) }
        guard let rh = readHandle else { return nil }
        let available = filled - rel
        do {
            try rh.seek(toOffset: UInt64(rel))
            return rh.readData(ofLength: Int(min(len, available)))
        } catch {
            return nil
        }
    }
}

// MARK: - 单条 VLC 连接：解析 Range → 等窗口填够 → 从本地缓存回一块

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
        guard let route = proxy.routes[k] else {
            sendPlain(status: "404 Not Found", text: "no route")
            return
        }

        // Range: bytes=A- / bytes=A-B，没有就当成从头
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

    /// VLC 有时先发 HEAD 探长度，只回头、不回 body
    private func sendHead(from a: Int64, want: Int64, total: Int64) {
        let remaining = total > 0 ? max(0, total - a) : want
        let len = min(want, remaining)
        var head = "HTTP/1.1 206 Partial Content\r\n"
        head += "Content-Type: application/octet-stream\r\n"
        head += "Content-Length: \(len)\r\n"
        if total > 0 {
            head += "Content-Range: bytes \(a)-\(a + max(0, len - 1))/\(total)\r\n"
        }
        head += "Accept-Ranges: bytes\r\n"
        head += "Connection: close\r\n\r\n"
        closing = true
        client.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] _ in
            self?.client.cancel()
        })
    }

    /// 等窗口把 [a, a+want) 填够，再从缓存文件回一块（206）
    private func serve(route: FnLocalProxy.Route, key: String, from a: Int64, want: Int64, tries: Int = 0) {
        if route.total > 0 && a >= route.total {
            sendPlain(status: "416 Range Not Satisfiable", text: "eof")
            return
        }
        let w = proxy.window(key: key, route: route, from: a)
        let filledTo = w.start + w.filled
        let needTo = (route.total > 0) ? min(a + want, route.total) : a + want

        if filledTo >= needTo || (w.eof && filledTo > a) {
            guard let data = w.readBlock(from: a, max: min(want, max(1, filledTo - a))) else {
                if tries > 2 { sendPlain(status: "503 Service Unavailable", text: "window moved"); return }
                serve(route: route, key: key, from: a, want: want, tries: tries + 1)
                return
            }
            sendData(data, from: a, total: route.total)
            return
        }
        // 还没填够：等预读追上（50ms 一次，最多 8 秒）
        guard tries < 160 else { sendPlain(status: "504 Gateway Timeout", text: "preload slow"); return }
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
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

