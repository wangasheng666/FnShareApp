import Foundation
import CryptoKit

/// 飞牛影视（fnOS 5666 里的 /video/ 服务）客户端。
///
/// 作用：把 App 里看到的 SMB 文件，映射到飞牛影视索引里的同一条 media 记录，
/// 然后用飞牛影视的 HTTP 直出地址来播放，替掉原来走 SMB 的播放源。
///
/// 鉴权：每个请求都要带 `authx: nonce=..&timestamp=..&sign=md5(salt_path_nonce_ts_bodyHash_apiKey)`，
/// 登录后还要带 `Authorization: <token>`。
final class FnMedia {

    static let shared = FnMedia()

    /// 服务端端口（fnOS 网页端口）
    let servicePort = 5666
    private let salt = "NDzZTVxnRKP8Z0jXg1VAMonaG8akvh"
    private let apiKey = "16CCEB3D-AB42-077D-36A1-F355324E4237"

    private var tokens: [String: String] = [:]
    private var mediaCache: [String: FnStreamInfo] = [:]
    private let lock = NSLock()

    // MARK: - 数据结构

    struct FnStreamInfo {
        var itemGUID: String
        var fileGUID: String          // media guid，直出地址就是 /media/range/<这个>
        var fileName: String
        var size: Int64
        var token: String
        var host: String
        var audios: [FnAudioTrack]
        var subtitles: [FnSubtitle]
        var duration: Double

        var playURL: URL? {
            URL(string: "http://\(host):\(5666)/v/api/v1/media/range/\(fileGUID)")
        }
    }

    struct FnAudioTrack {
        var index: Int
        var language: String
        var codec: String
        var channels: Int
    }

    struct FnSubtitle {
        var guid: String
        var language: String
        var title: String
        var isExternal: Bool
        var isBitmap: Bool
    }

    enum FnError: Error {
        case login, sign, notFound
    }

    // MARK: - 签名 / 请求

    private func md5(_ s: String) -> String {
        Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func authValue(path: String, body: String?) -> String {
        let nonce = String(Int.random(in: 100000...999999))
        let ts = String(Int(Date().timeIntervalSince1970 * 1000))
        let bodyHash = md5(body ?? "")
        let raw = [salt, path, nonce, ts, bodyHash, apiKey].joined(separator: "_")
        return "nonce=\(nonce)&timestamp=\(ts)&sign=\(md5(raw))"
    }

    private func jsonEscape(_ s: String) -> String {
        var out = ""
        for ch in s {
            switch ch {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            default: out.append(ch)
            }
        }
        return out
    }

    private func send(host: String, method: String, path: String, body: String?, token: String?) async throws -> Data {
        guard let url = URL(string: "http://\(host):\(servicePort)\(path)") else { throw FnError.notFound }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 20
        req.setValue(authValue(path: path, body: body), forHTTPHeaderField: "authx")
        if let t = token, !t.isEmpty { req.setValue(t, forHTTPHeaderField: "Authorization") }
        if let b = body {
            req.httpBody = Data(b.utf8)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, _) = try await URLSession.shared.data(for: req)
        return data
    }

    /// 登录（带缓存；token 失效会自动重登一次）
    func login(host: String, user: String, password: String) async throws -> String {
        let key = "\(host)|\(user)"
        lock.lock()
        let cached = tokens[key]
        lock.unlock()
        if let c = cached, !c.isEmpty { return c }

        let body = "{\"username\":\"\(jsonEscape(user))\",\"password\":\"\(jsonEscape(password))\"}"
        let data = try await send(host: host, method: "POST", path: "/v/api/v1/login", body: body, token: nil)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = obj["data"] as? [String: Any],
              let t = d["token"] as? String else { throw FnError.login }
        lock.lock(); tokens[key] = t; lock.unlock()
        return t
    }

    private func dropToken(host: String, user: String) {
        lock.lock(); tokens.removeValue(forKey: "\(host)|\(user)"); lock.unlock()
    }

    /// token 失效时清掉这台服务器的 token 和已缓存片源，下次重新登录重新解析
    func invalidate(host: String, user: String) {
        lock.lock()
        tokens.removeValue(forKey: "\(host)|\(user)")
        mediaCache = mediaCache.filter { !$0.key.hasPrefix(host + "|") }
        lock.unlock()
    }

    /// 探测直出地址是否可用：返回 HTTP 状态码（200/206 表示能播，401/403 表示 token 不行）
    func probe(url: URL, token: String) async -> Int {
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        req.setValue(token, forHTTPHeaderField: "Authorization")
        req.setValue("FnShare/1.0 (iPhone; iOS)", forHTTPHeaderField: "User-Agent")
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode ?? -1
        } catch {
            return -1
        }
    }

    // MARK: - 目录遍历

    private struct Item {
        var guid: String
        var title: String
        var type: String
        var path: String
        var fileName: String
    }

    private func itemList(host: String, token: String, body: String) async throws -> [Item] {
        let data = try await send(host: host, method: "POST", path: "/v/api/v1/item/list", body: body, token: token)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = obj["data"] as? [String: Any],
              let arr = d["list"] as? [[String: Any]] else { return [] }
        return arr.map { o in
            Item(guid: o["guid"] as? String ?? "",
                 title: o["title"] as? String ?? "",
                 type: o["type"] as? String ?? "",
                 path: o["path"] as? String ?? "",
                 fileName: o["file_name"] as? String ?? "")
        }
    }

    private func children(host: String, token: String, parent: String) async throws -> [Item] {
        try await itemList(host: host, token: token,
                           body: "{\"parent_guid\":\"\(jsonEscape(parent))\",\"page\":1,\"page_size\":300}")
    }

    /// 顶层条目（5 个库目录 + 库里的电影/剧集）
    private func topItems(host: String, token: String) async throws -> [Item] {
        try await itemList(host: host, token: token, body: "{\"page\":1,\"page_size\":500}")
    }

    /// 用「路径尾部」匹配：飞牛里的 path 形如 /vol1/1000/xunlei/Video/xunlei/非硬盘影音库/电影，
     /// 我们在 App 里只拿到共享内的 /非硬盘影音库/电影/xxx.mkv，所以从尾部往前比。
    private func tailMatch(_ itemPath: String, _ parts: [String]) -> Int? {
        let comps = itemPath.split(separator: "/").map(String.init)
        let maxK = min(comps.count, parts.count)
        var k = maxK
        while k > 0 {
            let tail = Array(comps.suffix(k)).map { $0.lowercased() }
            let head = Array(parts.prefix(k)).map { $0.lowercased() }
            if tail == head { return k }
            k -= 1
        }
        return nil
    }

    /// 把 SMB 里的文件找到对应的影视条目 guid
    private func findItemGUID(host: String, token: String, smbPath: String, fileName: String) async -> String? {
        var parts = smbPath.split(separator: "/").map(String.init)
        if !parts.isEmpty { parts.removeLast() }          // 去掉文件名
        if parts.isEmpty { return nil }

        let tops = (try? await topItems(host: host, token: token)) ?? []
        var queue: [(String, Int)] = []                    // (guid, 已消耗的段数)
        for it in tops where it.type == "Directory" && !it.path.isEmpty {
            if let k = tailMatch(it.path, parts) {
                queue.append((it.guid, k))
            }
        }

        // 最多往下走 4 层，广度有限，避免把整个库爬一遍
        var depth = 0
        while !queue.isEmpty && depth < 4 {
            var next: [(String, Int)] = []
            for (guid, used) in queue {
                if used >= parts.count {
                    // 已经走到目标目录，找文件
                    let kids = (try? await children(host: host, token: token, parent: guid)) ?? []
                    if let hit = matchFile(kids, fileName: fileName) { return hit.guid }
                    continue
                }
                let want = parts[used]
                let kids = (try? await children(host: host, token: token, parent: guid)) ?? []
                for k in kids {
                    if k.type == "Directory" {
                        if k.title.lowercased() == want.lowercased() || k.path.split(separator: "/").last.map(String.init)?.lowercased() == want.lowercased() {
                            next.append((k.guid, used + 1))
                        }
                    } else if let hit = matchFile([k], fileName: fileName) {
                        return hit.guid
                    }
                }
                // 目标目录里如果直接就是文件（目录段数是最后一段）
                if used == parts.count - 1 {
                    if let hit = matchFile(kids, fileName: fileName) { return hit.guid }
                }
            }
            queue = next
            depth += 1
        }
        return nil
    }

    private func matchFile(_ items: [Item], fileName: String) -> Item? {
        let target = fileName.lowercased()
        let stem = (fileName as NSString).deletingPathExtension.lowercased()
        if let exact = items.first(where: { $0.fileName.lowercased() == target }) { return exact }
        // 名字对不上就按「同前缀 + 同扩展名」兜一下（有些库会改名加后缀）
        let ext = (fileName as NSString).pathExtension.lowercased()
        return items.first { it in
            guard !it.fileName.isEmpty else { return false }
            let n = it.fileName.lowercased()
            return n.hasPrefix(stem) && (it.fileName as NSString).pathExtension.lowercased() == ext
        }
    }

    // MARK: - 取流信息

    private func streamInfo(host: String, token: String, itemGUID: String) async -> FnStreamInfo? {
        guard let url = URL(string: "http://\(host):\(servicePort)/v/api/v1/stream/list/\(itemGUID)") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue(authValue(path: "/v/api/v1/stream/list/\(itemGUID)", body: nil), forHTTPHeaderField: "authx")
        req.setValue(token, forHTTPHeaderField: "Authorization")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = obj["data"] as? [String: Any] else { return nil }

        let files = d["files"] as? [[String: Any]] ?? []
        guard let first = files.first,
              let fileGUID = first["guid"] as? String else { return nil }
        let size = (first["size"] as? NSNumber)?.int64Value ?? 0
        let name = first["file_name"] as? String ?? ""

        let audios = (d["audio_streams"] as? [[String: Any]] ?? []).map { o in
            FnAudioTrack(index: (o["index"] as? NSNumber)?.intValue ?? 0,
                         language: o["language"] as? String ?? "",
                         codec: o["codec_name"] as? String ?? "",
                         channels: (o["channels"] as? NSNumber)?.intValue ?? 0)
        }
        let subs = (d["subtitle_streams"] as? [[String: Any]] ?? []).map { o in
            FnSubtitle(guid: o["guid"] as? String ?? "",
                       language: o["language"] as? String ?? "",
                       title: o["title"] as? String ?? "",
                       isExternal: ((o["is_external"] as? NSNumber)?.intValue ?? 0) == 1,
                       isBitmap: ((o["is_bitmap"] as? NSNumber)?.intValue ?? 0) == 1)
        }
        let duration = (d["file_stream"] as? [String: Any]).flatMap { ($0["duration"] as? NSNumber)?.doubleValue } ?? 0
        return FnStreamInfo(itemGUID: itemGUID, fileGUID: fileGUID, fileName: name, size: size,
                            token: token, host: host, audios: audios, subtitles: subs, duration: duration)
    }

    /// 对外入口：给一个 SMB 文件，换飞牛影视的播放流
    func stream(for item: FileItem, server: ServerConfig, password: String) async -> FnStreamInfo? {
        let host = server.host
        let key = "\(host)|\(item.path)"
        lock.lock()
        let cached = mediaCache[key]
        lock.unlock()
        if let c = cached { return c }

        guard let token = try? await login(host: host, user: server.user, password: password) else { return nil }
        guard let itemGUID = await findItemGUID(host: host, token: token, smbPath: item.path, fileName: item.name) else { return nil }
        guard let info = await streamInfo(host: host, token: token, itemGUID: itemGUID) else { return nil }
        lock.lock(); mediaCache[key] = info; lock.unlock()
        return info
    }

    /// 拉飞牛影视里的字幕（vtt 文本），转成 srt 给 VLC 用
    func subtitleSRT(host: String, token: String, guid: String) async -> String? {
        guard let url = URL(string: "http://\(host):\(servicePort)/v/api/v1/subtitle/dl/\(guid)") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue(authValue(path: "/v/api/v1/subtitle/dl/\(guid)", body: nil), forHTTPHeaderField: "authx")
        req.setValue(token, forHTTPHeaderField: "Authorization")
        guard let (data, _) = try? await URLSession.shared.data(for: req), !data.isEmpty else { return nil }
        let text = PlayerView.decodeSubtitle(data)
        guard !text.isEmpty else { return nil }
        return FnMedia.vttToSRT(text)
    }

    /// vtt → srt（VLC 对 srt 最稳；vtt 里的 WEBVTT 头和 cue 设置有时会被当成字幕内容显示出来）
    static func vttToSRT(_ text: String) -> String {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        lines.removeAll { $0.hasPrefix("WEBVTT") || $0.hasPrefix("NOTE") || $0.hasPrefix("X-TIMESTAMP-MAP") }
        var out = ""
        var idx = 1
        var i = 0
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.contains("-->") {
                let fixed = line.replacingOccurrences(of: ".", with: ",")
                out += "\(idx)\n\(fixed)\n"
                idx += 1
                i += 1
                while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    out += lines[i] + "\n"
                    i += 1
                }
                out += "\n"
            }
            i += 1
        }
        return out
    }
}
