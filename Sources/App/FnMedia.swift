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
    /// 最近一次取流接口的原始响应（前 1400 字），播不出来时贴出来看字段
    var lastRawTail: String = ""

    static let shared = FnMedia()

    /// 服务端端口（fnOS 网页端口）
    let servicePort = 5666
    private let salt = "NDzZTVxnRKP8Z0jXg1VAMonaG8akvh"
    private let apiKey = "16CCEB3D-AB42-077D-36A1-F355324E4237"

    private var tokens: [String: String] = [:]
    private var mediaCache: [String: FnStreamInfo] = [:]
    private let lock = NSLock()
    /// 上一次匹配失败的原因（界面上直接显示，方便定位）
    private(set) var lastReason = ""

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
        var season: Int = 0
        var episode: Int = 0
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
                 fileName: o["file_name"] as? String ?? "",
                 season: (o["season_number"] as? NSNumber)?.intValue ?? Int(o["season_number"] as? String ?? "") ?? 0,
                 episode: (o["episode_number"] as? NSNumber)?.intValue ?? Int(o["episode_number"] as? String ?? "") ?? 0)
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

    /// 拉全部顶层条目（分页，最多 6 页各 500 条）
    private func allTopItems(host: String, token: String) async -> [Item] {
        var out: [Item] = []
        var page = 1
        while page <= 6 {
            let batch = (try? await itemList(host: host, token: token,
                                             body: "{\"page\":\(page),\"page_size\":500}")) ?? []
            if batch.isEmpty { break }
            out += batch
            if batch.count < 500 { break }
            page += 1
        }
        return out
    }

    /// 归一化：小写、去掉括号/点/横杠等噪声，空格压成一个
    private func norm(_ s: String) -> String {
        var t = s.lowercased()
        for ch in ["[", "]", "(", ")", "{", "}", "【", "】", "（", "）", "-", "_", ".", "、", "，", ","] {
            t = t.replacingOccurrences(of: ch, with: " ")
        }
        return t.components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// 从文件名里解析 S01E05 / 第5集 这类集号
    private func parseSE(_ name: String) -> (Int, Int)? {
        let up = name.uppercased()
        let ns = up as NSString
        if let re = try? NSRegularExpression(pattern: "S([0-9]{1,2})[ ._-]*E([0-9]{1,4})"),
           let m = re.firstMatch(in: up, range: NSRange(location: 0, length: ns.length)),
           m.numberOfRanges >= 3 {
            let s = Int(ns.substring(with: m.range(at: 1))) ?? 0
            let e = Int(ns.substring(with: m.range(at: 2))) ?? 0
            if e > 0 { return (s, e) }
        }
        if let re = try? NSRegularExpression(pattern: "第[ ]*([0-9]{1,4})[ ]*[集话話回]"),
           let m = re.firstMatch(in: up, range: NSRange(location: 0, length: ns.length)),
           m.numberOfRanges >= 2 {
            let e = Int(ns.substring(with: m.range(at: 1))) ?? 0
            if e > 0 { return (1, e) }
        }
        return nil
    }

    /// 从方括号里拆出每一段（[超能查派][2015][国英双语] → 超能查派 / 2015 / 国英双语）
    private func bracketTokens(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var inside = false
        for ch in s {
            switch ch {
            case "[", "【", "(":
                if inside { out.append(cur); cur = "" }
                inside = true
            case "]", "】", ")":
                if inside { out.append(cur); cur = "" }
                inside = false
            default:
                if inside { cur.append(ch) }
            }
        }
        if inside { out.append(cur) }
        return out.filter { !$0.isEmpty }
    }

    /// 候选条目（按可信度打分）
    private struct Cand {
        let guid: String
        let type: String
        let score: Int
    }

    private func candidates(from items: [Item], fileName: String, smbPath: String) -> [Cand] {
        var parts = smbPath.split(separator: "/").map(String.init)
        if !parts.isEmpty { parts.removeLast() }
        let target = fileName.lowercased()
        let stemNorm = norm((fileName as NSString).deletingPathExtension)
        let fileNorm = norm(fileName)
        var out: [Cand] = []
        for it in items {
            guard !it.guid.isEmpty else { continue }
            // 1. 库里直接记了同一个文件名
            if !it.fileName.isEmpty && it.fileName.lowercased() == target {
                out.append(Cand(guid: it.guid, type: it.type, score: 1000)); continue
            }
            // 2. 目录条目 + 路径尾部匹配（越深越可信）
            if it.type == "Directory", !it.path.isEmpty, !parts.isEmpty {
                if let k = tailMatch(it.path, parts), k >= 1 {
                    out.append(Cand(guid: it.guid, type: it.type, score: 600 + k)); continue
                }
            }
            // 3. 标题命中（「超能查派」这种 Movie/TV 条目 path 是空的，只能靠标题）
            let tn = norm(it.title)
            if tn.count >= 2, fileNorm.contains(tn) || stemNorm == tn {
                out.append(Cand(guid: it.guid, type: it.type, score: 400 + tn.count)); continue
            }
            // 3b. 方括号里那一段就是标题（[超能查派][2015][国英双语]… 这种最常见）
            if tn.count >= 2, bracketTokens(fileName).contains(where: { norm($0) == tn }) {
                out.append(Cand(guid: it.guid, type: it.type, score: 460 + tn.count)); continue
            }
        }
        return out.sorted { $0.score > $1.score }
    }

    /// 条目 → 真正的媒体文件（电影一步到位；剧集走 季 → 集）
    private func mediaInfo(host: String, token: String, guid: String, fileName: String) async -> FnStreamInfo? {
        if let info = await streamInfo(host: host, token: token, itemGUID: guid, fileName: fileName) {
            return info
        }
        let kids = (try? await children(host: host, token: token, parent: guid)) ?? []
        let seasons = kids.filter { $0.type == "Season" }
        let levels = seasons.isEmpty ? kids : seasons
        let se = parseSE(fileName)
        let fn = norm(fileName)
        for s in levels {
            let eps = (try? await children(host: host, token: token, parent: s.guid)) ?? []
            for e in eps {
                guard e.type != "Directory", e.type != "Season" else { continue }
                if let se = se {
                    if se.0 > 0, e.season > 0, e.season != se.0 { continue }
                    if e.episode > 0, e.episode != se.1 { continue }
                } else {
                    let tn = norm(e.title)
                    guard tn.count >= 2, fn.contains(tn) else { continue }
                }
                if let info = await streamInfo(host: host, token: token, itemGUID: e.guid, fileName: fileName) {
                    return info
                }
                if se != nil { return nil }   // 集号对上了但取流失败，别再往下瞎猜
            }
        }
        return nil
    }

    /// 从 files 里挑出与文件名最匹配的那个
    private func bestFile(_ files: [[String: Any]], fileName: String) -> [String: Any]? {
        guard !files.isEmpty else { return nil }
        if files.count == 1 { return files[0] }
        let target = fileName.lowercased()
        if let f = files.first(where: { ($0["file_name"] as? String ?? "").lowercased() == target }) { return f }
        let stem = norm((fileName as NSString).deletingPathExtension)
        if let f = files.first(where: { norm(($0["file_name"] as? String ?? "")).hasPrefix(stem) }) { return f }
        if let se = parseSE(fileName) {
            if let f = files.first(where: { f in
                guard let se2 = parseSE(f["file_name"] as? String ?? "") else { return false }
                return se2.0 == se.0 && se2.1 == se.1
            }) { return f }
        }
        return files.first
    }

    /// 把 SMB 里的文件找到对应的影视条目 guid（老路径式匹配，作最后兜底）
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

    private func streamInfo(host: String, token: String, itemGUID: String, fileName: String = "") async -> FnStreamInfo? {
        guard let url = URL(string: "http://\(host):\(servicePort)/v/api/v1/stream/list/\(itemGUID)") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue(authValue(path: "/v/api/v1/stream/list/\(itemGUID)", body: nil), forHTTPHeaderField: "authx")
        req.setValue(token, forHTTPHeaderField: "Authorization")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = obj["data"] as? [String: Any] else { return nil }

        // 诊断：把取流接口的原始响应落一份，用来确认有没有「网盘直链」地址
        if let raw = String(data: data, encoding: .utf8) {
            lastRawTail = String(raw.prefix(1400))
        }
        if let raw = String(data: data, encoding: .utf8),
           let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? raw.write(to: docs.appendingPathComponent("stream_raw.json"), atomically: true, encoding: .utf8)
        }

        let files = d["files"] as? [[String: Any]] ?? []
        guard let first = bestFile(files, fileName: fileName),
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

        // 登录偶发失败（服务端限流或上一轮 token 带脏），重试一次再判死
        var token: String = ""
        if let t = try? await login(host: host, user: server.user, password: password) {
            token = t
        } else {
            invalidate(host: host, user: server.user)
            try? await Task.sleep(nanoseconds: 800_000_000)
            if let t = try? await login(host: host, user: server.user, password: password) {
                token = t
            }
        }
        guard !token.isEmpty else {
            lastReason = "登录飞牛影视失败（账号或密码不对）"
            return nil
        }

        // 1. 先按「文件名 / 标题」在全库里找条目（飞牛里 Movie/TV 条目的 path 是空的，只能这样对）
        let items = await allTopItems(host: host, token: token)
        if items.isEmpty { lastReason = "影视库列表为空" }
        let cands = candidates(from: items, fileName: item.name, smbPath: item.path)
        for c in cands.prefix(8) {
            if let info = await mediaInfo(host: host, token: token, guid: c.guid, fileName: item.name) {
                lock.lock(); mediaCache[key] = info; lock.unlock()
                lastReason = ""
                return info
            }
        }

        // 2. 兜底：老的「目录逐层往下走」匹配
        if let itemGUID = await findItemGUID(host: host, token: token, smbPath: item.path, fileName: item.name),
           let info = await mediaInfo(host: host, token: token, guid: itemGUID, fileName: item.name) {
            lock.lock(); mediaCache[key] = info; lock.unlock()
            lastReason = ""
            return info
        }

        if cands.isEmpty {
            lastReason = "库里没这号条目：\(item.name)"
        } else {
            lastReason = "命中 \(cands.count) 条候选但取不到文件：\(item.name)"
        }
        return nil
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
