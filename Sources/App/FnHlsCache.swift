import Foundation

/// 转码档「缓存到手机」。
///
/// AVPlayer 播 HLS 时我们插了一层本机服务：播放器拿到的 m3u8 和分片地址都指向 127.0.0.1，
/// 分片第一次要就从 NAS 取、同时存到手机上，之后再要（哪怕重开了会话、跳到同一时间点）
/// 直接从磁盘给，不碰 NAS。
///
/// 于是：
/// 1. 浅灰 = 本机已经有分片的那段时间，**只增不减**，跳转 / 重开会话都不会掉；
/// 2. 后台按顺序把后面的分片一路抓到片尾，浅灰会长到最后；
/// 3. 浅灰区间里拖动是本地磁盘给数据，立刻出画面；
/// 4. 退出这个视频才清。
final class FnHlsCache {

    static let shared = FnHlsCache()

    /// 一个视频 + 一个档位 + 一条音轨 = 一份缓存
    final class Bucket {
        let key: String
        let dir: URL
        var segs: [Range<Double>] = []
        var total: Double = 0
        var endSeen = false
        init(key: String, dir: URL) {
            self.key = key
            self.dir = dir
        }
    }

    final class Session {
        let sid: String
        let nas: URL
        let ss: Double
        let bucket: Bucket
        var cancelled = false
        var prefetching = false
        init(sid: String, nas: URL, ss: Double, bucket: Bucket) {
            self.sid = sid
            self.nas = nas
            self.ss = ss
            self.bucket = bucket
        }
    }

    struct Seg {
        let t: Double      // 原片绝对秒
        let d: Double      // 时长
        let url: URL
    }

    private let q = DispatchQueue(label: "fn.hlscache")
    private var sessions: [String: Session] = [:]
    private var buckets: [String: Bucket] = [:]
    private let dir: URL

    init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("fnhls", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    // MARK: - 对外

    /// 打开一条转码流：返回播放器该用的本地 m3u8 地址（拿不到播放列表就返回 nil）
    func open(key: String, nas: URL, ss: Double, total: Double) async -> URL? {
        guard FnCacheHttpServer.shared.start() else { return nil }
        let b = ensureBucket(key: key, total: total)
        let sid = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let s = Session(sid: sid, nas: nas, ss: ss, bucket: b)
        q.sync {
            // 旧会话全清：同一时间只放一条流
            for (_, old) in self.sessions { old.cancelled = true }
            self.sessions.removeAll()
            self.sessions[sid] = s
        }
        // 首份播放列表要在交给 AVPlayer 之前拿到：NAS 首次生成要好几秒，播放器的请求等不了
        if (try? await Self.fetchText(nas, timeout: 30)) == nil {
            q.sync { self.sessions.removeValue(forKey: sid) }
            return nil
        }
        kickPrefetch(s)
        return URL(string: "http://127.0.0.1:\(FnCacheHttpServer.shared.port)/p/\(sid)/master.m3u8")
    }

    /// 已缓存的时间区间（占整片比例），给进度条画浅灰
    func ranges(key: String) -> [ClosedRange<Double>] {
        q.sync { () -> [ClosedRange<Double>] in
            guard let b = buckets[key], b.total > 0 else { return [] }
            return b.segs.map {
                let lo = min(1, max(0, $0.lowerBound / b.total))
                let hi = min(1, max(0, $0.upperBound / b.total))
                return lo...hi
            }
        }
    }

    /// 退出视频：停预读、删分片
    func reset() {
        q.sync {
            for (_, s) in self.sessions { s.cancelled = true }
            self.sessions.removeAll()
            self.buckets.removeAll()
        }
        if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in files { try? FileManager.default.removeItem(at: f) }
        }
    }

    // MARK: - HTTP 处理（socket 线程上调用）

    func handle(method: String, path: String) -> Data {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        // /p/<sid>/master.m3u8 | /p/<sid>/s?... | /p/<sid>/init?...
        guard parts.count >= 3 else { return BSDHttpServer.plain("404 Not Found", "bad hls path") }
        let sid = parts[1]
        guard let s = q.sync(execute: { self.sessions[sid] }) else {
            return BSDHttpServer.plain("404 Not Found", "no session")
        }
        let tail = parts[2]
        if tail.hasPrefix("master.m3u8") {
            let text: String
            if let t = try? Self.fetchText(s.nas, timeout: 25) {
                text = t
            } else {
                return BSDHttpServer.plain("504 Gateway Timeout", "playlist")
            }
            let rewritten = rewrite(text, sid: sid, ss: s.ss)
            return Self.textResponse(rewritten, type: "application/vnd.apple.mpegurl")
        }
        if tail.hasPrefix("v") {
            // 服务端给的是 master（带 EXT-X-STREAM-INF）时，变体播放列表也走本机
            let query = Self.query(of: path)
            guard let u = query["u"].flatMap(Self.unb64), let url = URL(string: u),
                  let t = try? Self.fetchText(url, timeout: 20) else {
                return BSDHttpServer.plain("504 Gateway Timeout", "variant")
            }
            return Self.textResponse(rewrite(t, sid: sid, ss: s.ss), type: "application/vnd.apple.mpegurl")
        }
        if tail.hasPrefix("init") {
            let query = Self.query(of: path)
            guard let u = query["u"].flatMap(Self.unb64), let url = URL(string: u) else {
                return BSDHttpServer.plain("400 Bad Request", "init url")
            }
            let f = s.bucket.dir.appendingPathComponent("init.mp4")
            if let d = try? Data(contentsOf: f) {
                return Self.binResponse(d, type: "video/mp4")
            }
            guard let d = Self.fetchData(url, timeout: 20) else {
                return BSDHttpServer.plain("504 Gateway Timeout", "init")
            }
            try? d.write(to: f, options: .atomic)
            return Self.binResponse(d, type: "video/mp4")
        }
        // 分片
        let query = Self.query(of: path)
        guard let u = query["u"].flatMap(Self.unb64), let url = URL(string: u),
              let tms = query["t"].flatMap({ Int64($0) }),
              let dms = query["d"].flatMap({ Double($0) }) else {
            return BSDHttpServer.plain("400 Bad Request", "seg args")
        }
        let t = Double(tms) / 1000.0
        let d = dms / 1000.0
        let f = segFile(bucket: s.bucket, t: t)
        if let data = try? Data(contentsOf: f) {
            return Self.binResponse(data, type: "video/mp4")
        }
        guard let data = Self.fetchData(url, timeout: 30) else {
            return BSDHttpServer.plain("504 Gateway Timeout", "seg")
        }
        try? data.write(to: f, options: .atomic)
        addRange(bucket: s.bucket, t: t, d: d)
        return Self.binResponse(data, type: "video/mp4")
    }

    // MARK: - 播放列表改写

    private func rewrite(_ text: String, sid: String, ss: Double) -> String {
        var out: [String] = []
        var cursor = ss
        var dur: Double = 2
        var expectVariant = false
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { out.append(raw); continue }
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                expectVariant = true
                out.append(raw)
                continue
            }
            if line.hasPrefix("#EXT-X-MAP:") {
                if let r = line.range(of: "URI=\"") {
                    let after = line[r.upperBound...]
                    if let q2 = after.firstIndex(of: "\"") {
                        let u = String(after[after.startIndex..<q2])
                        let local = "/p/\(sid)/init?u=\(Self.b64(u))"
                        let tail = String(after[q2...])
                        out.append(String(line[line.startIndex..<r.lowerBound]) + "URI=\"" + local + tail)
                        continue
                    }
                }
                out.append(raw)
                continue
            }
            if line.hasPrefix("#EXTINF:") {
                let v = line.dropFirst("#EXTINF:".count).split(separator: ",").first ?? ""
                dur = Double(v.trimmingCharacters(in: .whitespaces)) ?? 2
                out.append(raw)
                continue
            }
            if line.hasPrefix("#") { out.append(raw); continue }
            // 真正的分片地址
            if expectVariant {
                expectVariant = false
                out.append("/p/\(sid)/v?u=\(Self.b64(line))")
                continue
            }
            let local = "/p/\(sid)/s?t=\(Int64(cursor * 1000))&d=\(Int64(dur * 1000))&u=\(Self.b64(line))"
            out.append(local)
            cursor += max(0.4, dur)
        }
        return out.joined(separator: "\n")
    }

    /// 从播放列表文本里解析出分片（预读用，不关心改写结果）
    private func parseSegs(_ text: String, ss: Double) -> (segs: [Seg], end: Bool) {
        var segs: [Seg] = []
        var cursor = ss
        var dur: Double = 2
        var end = false
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-ENDLIST") { end = true; continue }
            if line.hasPrefix("#EXTINF:") {
                let v = line.dropFirst("#EXTINF:".count).split(separator: ",").first ?? ""
                dur = Double(v.trimmingCharacters(in: .whitespaces)) ?? 2
                continue
            }
            if line.hasPrefix("#") { continue }
            if let u = URL(string: line) {
                segs.append(Seg(t: cursor, d: dur, url: u))
            }
            cursor += max(0.4, dur)
        }
        return (segs, end)
    }

    // MARK: - 预读：一路抓到片尾

    /// master 列表里第一条变体播放列表的地址
    static func firstVariant(_ text: String, base: URL) -> URL? {
        var afterInf = false
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("#EXT-X-STREAM-INF") { afterInf = true; continue }
            guard afterInf, !line.isEmpty, !line.hasPrefix("#") else { continue }
            return URL(string: line, relativeTo: base)?.absoluteURL
        }
        return nil
    }

    private func kickPrefetch(_ s: Session) {
        if s.prefetching { return }
        s.prefetching = true
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            while !s.cancelled {
                guard var text = try? await Self.fetchText(s.nas, timeout: 25) else {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    continue
                }
                // master 列表：预读要看变体那一份
                if text.contains("#EXT-X-STREAM-INF"), let v = Self.firstVariant(text, base: s.nas),
                   let vt = try? await Self.fetchText(v, timeout: 25) {
                    text = vt
                }
                let parsed = self.parseSegs(text, ss: s.ss)
                for seg in parsed.segs {
                    if s.cancelled { break }
                    let f = self.segFile(bucket: s.bucket, t: seg.t)
                    if FileManager.default.fileExists(atPath: f.path) { continue }
                    if let d = Self.fetchData(seg.url, timeout: 30) {
                        try? d.write(to: f, options: .atomic)
                        self.addRange(bucket: s.bucket, t: seg.t, d: seg.d)
                    }
                }
                if parsed.end || s.bucket.endSeen { break }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            s.prefetching = false
        }
    }

    // MARK: - 内部工具

    private func ensureBucket(key: String, total: Double) -> Bucket {
        q.sync {
            if let b = buckets[key] {
                if total > 0 { b.total = total }
                return b
            }
            let b = Bucket(key: key, dir: dir.appendingPathComponent(key, isDirectory: true))
            try? FileManager.default.createDirectory(at: b.dir, withIntermediateDirectories: true)
            b.total = total
            buckets[key] = b
            return b
        }
    }

    private func segFile(bucket: Bucket, t: Double) -> URL {
        bucket.dir.appendingPathComponent("seg-\(Int64((t * 1000).rounded())).m4s")
    }

    private func addRange(bucket: Bucket, t: Double, d: Double) {
        guard d > 0 else { return }
        q.sync {
            var segs = bucket.segs
            segs.append(t..<(t + d))
            segs.sort { $0.lowerBound < $1.lowerBound }
            var merged: [Range<Double>] = []
            for s in segs {
                if let last = merged.last, s.lowerBound <= last.upperBound + 0.05 {
                    merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, s.upperBound)
                } else {
                    merged.append(s)
                }
            }
            bucket.segs = merged
        }
    }

    // MARK: - 网络同步读

    static func fetchText(_ url: URL, timeout: TimeInterval) throws -> String {
        guard let d = fetchData(url, timeout: timeout) else {
            throw NSError(domain: "fn.hls", code: -1, userInfo: [NSLocalizedDescriptionKey: "取不到播放列表"])
        }
        return String(decoding: d, as: UTF8.self)
    }

    static func fetchData(_ url: URL, timeout: TimeInterval) -> Data? {
        let sem = DispatchSemaphore(value: 0)
        var out: Data?
        var cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout * 2
        let session = URLSession(configuration: cfg)
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        let task = session.dataTask(with: req) { d, _, _ in
            out = d
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + timeout + 2)
        session.invalidateAndCancel()
        return out
    }

    static func query(of path: String) -> [String: String] {
        var r: [String: String] = [:]
        guard let qs = path.split(separator: "?").dropFirst().first else { return r }
        for pair in qs.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard kv.count == 2 else { continue }
            r[String(kv[0])] = String(kv[1]).removingPercentEncoding ?? String(kv[1])
        }
        return r
    }

    static func b64(_ s: String) -> String {
        let d = Data(s.utf8).base64EncodedString()
        return d.replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func unb64(_ s: String) -> String? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        guard let d = Data(base64Encoded: t) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func textResponse(_ text: String, type: String) -> Data {
        let body = Data(text.utf8)
        var head = "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: \(type)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-cache\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }

    static func binResponse(_ body: Data, type: String) -> Data {
        var head = "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: \(type)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Accept-Ranges: bytes\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }
}
