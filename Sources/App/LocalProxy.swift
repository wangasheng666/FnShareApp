import Foundation
import Network

/// 本地 HTTP 反向代理。
///
/// 飞牛播放器能那么顺，靠的是「HTTP Range 直出 + Authorization 头」：
/// 服务端在 NAS 上读本地盘，客户端只按需取当前这一段，协议开销小、顺序读能跑满局域网。
/// 我们的 VLCKit 3.6 没有 `http-header-fields`，自己不会带 token，所以只能退回 SMB，
/// 吞吐被 SMB 协议拖住。
///
/// 这里在 iPhone 上开一个只监听 127.0.0.1 的小代理：VLC 播 `http://127.0.0.1:<port>/m/<key>`，
/// 代理收到请求就转给 `http://<NAS>:5666/v/api/v1/media/range/<mediaGuid>`，顺手补上
/// `Authorization: <token>`，再把 206 分段原样流回给 VLC。
/// 对 VLC 来说这就是一条普通的 HTTP 直链，拖动进度条时它照常发新的 Range 请求。
final class FnLocalProxy {

    static let shared = FnLocalProxy()

    struct Route {
        let host: String
        let token: String
        let guid: String
    }

    fileprivate let queue = DispatchQueue(label: "fn.localproxy")
    fileprivate var routes: [String: Route] = [:]
    private var listener: NWListener?
    private var port: Int = 0

    /// 起代理并登记一条片源，返回 VLC 能直接播的本地地址；返回 nil 就由调用方退回 SMB
    func start(host: String, token: String, guid: String) async -> URL? {
        await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            queue.async {
                // 路由表别无限长：播放一集登记一条，超过 40 条就清空重来
                if self.routes.count > 40 { self.routes.removeAll() }
                let key = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                let k = String(key.prefix(10))
                self.routes[k] = Route(host: host, token: token, guid: guid)
                if self.port > 0, self.listener != nil {
                    cont.resume(returning: URL(string: "http://127.0.0.1:\(self.port)/m/\(k)"))
                    return
                }
                self.boot(attempt: 0, cont: cont, key: k)
            }
        }
    }

    /// 关掉代理（退出播放页时调用）
    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            self.port = 0
            self.routes.removeAll()
        }
    }

    // MARK: - 起监听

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
        do {
            l = try NWListener(using: params, on: .any)
        } catch {
            cont.resume(returning: nil)
            return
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
            default:
                break
            }
        }
        // 端口起不来（比如 1.5 秒内既没 ready 也没 failed）就换一个再来
        queue.asyncAfter(deadline: .now() + 1.5) { [weak self, weak l] in
            guard let self, let l, !st.settled else { return }
            st.settled = true
            l.cancel()
            self.boot(attempt: attempt + 1, cont: cont, key: key)
        }
        l.start(queue: queue)
    }
}

// MARK: - 单条连接：客户端请求 → NAS 直出 → 原样流回

private final class ProxyConnection {

    private let client: NWConnection
    private let proxy: FnLocalProxy
    private let queue: DispatchQueue
    private var upstream: NWConnection?
    private var reqBuf = Data()
    private var headBuf = Data()
    private var headForwarded = false
    private var closing = false

    init(client: NWConnection, proxy: FnLocalProxy) {
        self.client = client
        self.proxy = proxy
        self.queue = proxy.queue
    }

    func start() {
        client.stateUpdateHandler = { [weak self] s in
            switch s {
            case .failed, .cancelled: self?.shutdown()
            default: break
            }
        }
        client.start(queue: queue)
        readRequest()
    }

    private func shutdown() {
        guard !closing else { return }
        closing = true
        upstream?.cancel()
        client.cancel()
    }

    // MARK: 读客户端请求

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

        // 本地路径是 /m/<key>，key 对应哪条片源
        let key = path.split(separator: "/").last.map(String.init) ?? ""
        guard let route = proxy.routes[key] else {
            sendPlain(status: "404 Not Found", text: "no route")
            return
        }

        var rangeLine: String?
        for l in lines where l.lowercased().hasPrefix("range:") {
            rangeLine = l
        }

        // 给 NAS 的请求：带上 token，Range 原样透传，一次一条连接
        var req = "\(method) /v/api/v1/media/range/\(route.guid) HTTP/1.1\r\n"
        req += "Host: \(route.host):5666\r\n"
        req += "Authorization: \(route.token)\r\n"
        req += "User-Agent: FnShare/1.0 (iPhone; iOS)\r\n"
        req += "Accept: */*\r\n"
        if let r = rangeLine { req += r + "\r\n" }
        req += "Connection: close\r\n\r\n"

        openUpstream(route: route, request: req)
    }

    private func sendPlain(status: String, text: String) {
        let body = Data(text.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        client.send(content: Data(head.utf8) + body, completion: .contentProcessed { [weak self] _ in
            self?.finish()
        })
    }

    // MARK: 连 NAS

    private func openUpstream(route: FnLocalProxy.Route, request: String) {
        guard let port = NWEndpoint.Port(rawValue: 5666) else { sendPlain(status: "502 Bad Gateway", text: "bad port"); return }
        let conn = NWConnection(host: NWEndpoint.Host(route.host), port: port, using: .tcp)
        upstream = conn
        conn.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            switch s {
            case .ready:
                conn.send(content: Data(request.utf8), completion: .contentProcessed { err in
                    if err != nil { self.sendPlain(status: "502 Bad Gateway", text: "nas send fail"); return }
                    self.readUpstream()
                })
            case .failed, .cancelled:
                if !self.headForwarded { self.sendPlain(status: "502 Bad Gateway", text: "nas unreachable") }
                else { self.shutdown() }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    // MARK: 读 NAS 响应并流回客户端

    private func readUpstream() {
        upstream?.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closing else { return }
            if let d = data, !d.isEmpty {
                let done = isComplete || (error != nil)
                self.pump(d, complete: done)
                return
            }
            if isComplete || error != nil { self.finish() }
            else { self.readUpstream() }
        }
    }

    private func pump(_ chunk: Data, complete: Bool) {
        if !headForwarded {
            headBuf.append(chunk)
            guard let sep = headBuf.range(of: Data([13, 10, 13, 10])) else {
                if headBuf.count > 32 * 1024 { sendPlain(status: "502 Bad Gateway", text: "bad nas response") }
                return
            }
            let head = headBuf.subdata(in: 0..<sep.lowerBound)
            let body = headBuf.subdata(in: sep.upperBound..<headBuf.count)
            headBuf.removeAll()
            headForwarded = true
            let rewritten = rewriteHead(head)
            client.send(content: rewritten + body, completion: .contentProcessed { [weak self] err in
                guard let self else { return }
                if err != nil { self.shutdown(); return }
                if complete { self.finish() } else { self.readUpstream() }
            })
            return
        }
        client.send(content: chunk, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            if err != nil { self.shutdown(); return }
            if complete { self.finish() } else { self.readUpstream() }
        })
    }

    /// 把 NAS 回的头改写成给 VLC 的头：去掉 keep-alive / 连接复用，其余（206、Content-Range、
    /// Content-Length、Transfer-Encoding）原样保留，VLC 照样能解。
    private func rewriteHead(_ head: Data) -> Data {
        let text = String(decoding: head, as: UTF8.self)
        var out: [String] = []
        for (i, line) in text.components(separatedBy: "\r\n").enumerated() {
            if line.isEmpty { continue }
            let low = line.lowercased()
            if i > 0 && (low.hasPrefix("connection:") || low.hasPrefix("keep-alive:") || low.hasPrefix("proxy-connection:")) {
                continue
            }
            out.append(line)
        }
        out.append("Connection: close")
        return Data((out.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    /// 正常结束：先把已发出的数据 flush 完，再关连接
    private func finish() {
        guard !closing else { return }
        closing = true
        upstream?.cancel()
        client.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.client.cancel()
        })
    }
}

