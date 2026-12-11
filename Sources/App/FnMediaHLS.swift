import Foundation

/// 飞牛上自建转码服务 FnMedia（8899）的客户端。
///
/// 只做两件事：
/// 1. 按「共享内的相对路径」在服务端库里找到这条片子，拿回原片时长和音轨清单；
/// 2. 拼出「从第几秒开始转、用第几条音轨」的实时 HLS 地址。
///
/// 真正的转码是 NAS 的核显（VAAPI）在做，iPhone 这边只负责 H.264 硬解，
/// 所以打开转码档以后，手机再也不用碰 DTS / TrueHD / 10bit 这些解不动的编码。

/// 服务端给的一条音轨（a = 转码时要传的序号）
struct FnHLSAudio: Identifiable {
    let index: Int
    let codec: String
    let language: String
    let title: String
    let channels: Int

    var id: Int { index }

    /// 面板上显示的名字：中文（语言）优先，其次是文件里写的标题
    var label: String {
        var text = ""
        let lang = FnHLSAudio.chineseName(language)
        let t = title.trimmingCharacters(in: .whitespaces)
        if !lang.isEmpty {
            text = lang
            if !t.isEmpty, !FnHLSAudio.containsLanguageWord(t) { text += " · " + t }
        } else if !t.isEmpty {
            text = t
        } else {
            text = "音轨 \(index + 1)"
        }
        if channels == 6 { text += " · 5.1" }
        else if channels == 8 { text += " · 7.1" }
        else if channels == 2 { text += " · 立体声" }
        if !codec.isEmpty { text += " · " + codec.uppercased() }
        return text
    }

    /// 是否国语/普通话（打分用：国语 3 分，粤语 1 分，其它 0 分）
    var mandarinScore: Int {
        let s = (title + " " + language).lowercased()
        if s.contains("普通话") || s.contains("国语") || s.contains("國語") || s.contains("国配")
            || s.contains("汉语") || s.contains("漢語") || s.contains("中文配音") || s.contains("mandarin") {
            return 3
        }
        if s.contains("粤语") || s.contains("粵語") || s.contains("cantonese") { return 1 }
        if language.lowercased().hasPrefix("chi") || language.lowercased().hasPrefix("zho")
            || language.lowercased().hasPrefix("cmn") { return 2 }
        return 0
    }

    static func chineseName(_ raw: String) -> String {
        let n = raw.lowercased()
        if n.isEmpty { return "" }
        if n.contains("chi") || n.contains("zho") || n.contains("cmn") || n.contains("mandarin")
            || n.contains("chinese") || n.contains("中文") || n.contains("国语") {
            return "中文"
        }
        if n.contains("eng") || n.contains("english") { return "英文" }
        if n.contains("jpn") || n.contains("japanese") { return "日语" }
        if n.contains("kor") || n.contains("korean") { return "韩语" }
        if n.contains("fra") || n.contains("fre") || n.contains("french") { return "法语" }
        if n.contains("deu") || n.contains("ger") || n.contains("german") { return "德语" }
        if n.contains("spa") || n.contains("spanish") { return "西班牙语" }
        return ""
    }

    static func containsLanguageWord(_ s: String) -> Bool {
        let n = s.lowercased()
        for w in ["chi", "zho", "cmn", "eng", "jpn", "kor", "中文", "国语", "粤语", "英文", "英语"] {
            if n.contains(w) { return true }
        }
        return false
    }
}

/// 服务端返回的原片信息
struct FnHLSInfo {
    let id: Int
    let name: String
    let durationSeconds: Double
    /// 例如 "hevc 3840x1592 10bit"：只用来在日志里说明「这本来就是要转的片子」
    let videoLine: String
    let audios: [FnHLSAudio]
}

final class FnMediaHLS {
    static let token = "fnshare2026"
    static let port = 8899

    /// 转码服务跟 SMB 是同一台飞牛：从共享主机名里抠出主机部分再拼端口
    static func hostOnly(_ host: String) -> String {
        var h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if let c = h.firstIndex(of: ":") { h = String(h[h.startIndex..<c]) }
        return h
    }

    static func base(_ host: String) -> String? {
        let h = hostOnly(host)
        return h.isEmpty ? nil : "http://\(h):\(port)"
    }

    static var lastError: String = ""

    /// 按路径 + 大小在服务端库里定位条目
    static func resolve(host: String, rel: String, size: Int64) async -> FnHLSInfo? {
        lastError = ""
        guard let base = base(host) else {
            lastError = "这条共享没有主机地址，转码服务连不上"
            return nil
        }
        guard var comps = URLComponents(string: base + "/api/resolve") else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "tk", value: token),
            URLQueryItem(name: "rel", value: rel),
            URLQueryItem(name: "size", value: String(max(0, size))),
        ]
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 25
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                lastError = "服务端返回的不是 JSON"
                return nil
            }
            guard (o["ok"] as? Bool) == true else {
                // 服务端会带 err：区分「网络超时」和「库里没这条」
                lastError = (o["err"] as? String) ?? "服务端库里找不到这条片源"
                return nil
            }
            let id = (o["id"] as? NSNumber)?.intValue ?? 0
            guard id > 0 else {
                lastError = "服务端没给出条目 id"
                return nil
            }
            let name = (o["name"] as? String) ?? ""
            let duration = (o["duration"] as? NSNumber)?.doubleValue ?? 0
            var videoLine = ""
            if let v = o["video"] as? [String: Any] {
                let codec = (v["codec"] as? String) ?? ""
                let w = (v["w"] as? NSNumber)?.intValue ?? 0
                let h = (v["h"] as? NSNumber)?.intValue ?? 0
                let pix = (v["pix"] as? String) ?? ""
                videoLine = "\(codec) \(w)x\(h) \(pix)".trimmingCharacters(in: .whitespaces)
            }
            var audios: [FnHLSAudio] = []
            if let arr = o["audios"] as? [[String: Any]] {
                for (k, a) in arr.enumerated() {
                    let idx = (a["a"] as? NSNumber)?.intValue ?? k
                    audios.append(FnHLSAudio(index: idx,
                                             codec: (a["codec"] as? String) ?? "",
                                             language: (a["lang"] as? String) ?? "",
                                             title: (a["title"] as? String) ?? "",
                                             channels: (a["ch"] as? NSNumber)?.intValue ?? 0))
                }
            }
            return FnHLSInfo(id: id, name: name, durationSeconds: max(0, duration),
                             videoLine: videoLine, audios: audios)
        } catch {
            lastError = "连不上转码服务：\(error.localizedDescription)"
            return nil
        }
    }

    /// 转码缓存档：NAS 1T 盘上持续转好并存着，ss 落在已缓存区间时直接就出，不用再等 ffmpeg
    static func cacheURL(host: String, id: Int, quality: Int, start: Double, audio: Int) -> URL? {
        guard let base = base(host) else { return nil }
        let q = quality == 0 ? "1080" : (quality == 1 ? "720" : "480")
        let ss = Int(max(0, start).rounded(.down))
        var s = base + "/api/tc/master.m3u8?id=\(id)&q=\(q)&ss=\(ss)&a=\(max(0, audio))&tk=\(token)"
        s = s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
        return URL(string: s)
    }

    /// 看一眼 ss 这一秒的播放列表到底有没有分片：NAS 还没转到这里时服务端会回 503
    /// 返回 true=有分片，false=还没转出来，nil=连不上
    static func playlistReady(host: String, id: Int, quality: Int, start: Double, audio: Int) async -> Bool? {
        guard let url = cacheURL(host: host, id: id, quality: quality, start: start, audio: audio) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 25
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return nil }
        if http.statusCode != 200 { return false }
        let body = String(data: data, encoding: .utf8) ?? ""
        return body.contains("#EXTINF:")
    }

    /// 已转好（落在 1T 盘上）的时间段，毫秒 → 秒区间；浅灰就用它
    static func cacheRanges(host: String, id: Int, quality: Int, audio: Int) async -> [ClosedRange<Double>]? {
        guard let base = base(host) else { return nil }
        let q = quality == 0 ? "1080" : (quality == 1 ? "720" : "480")
        let s = base + "/api/tc/ranges?id=\(id)&q=\(q)&a=\(max(0, audio))&tk=\(token)"
        guard let u = URL(string: s) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = 6
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = j["ranges"] as? [[Double]] else { return nil }
        return raw.compactMap { pair in
            guard pair.count >= 2, pair[1] > pair[0] else { return nil }
            return (pair[0] / 1000.0)...(pair[1] / 1000.0)
        }
    }

    /// 退出视频：把 NAS 上这条片的转码缓存删掉
    static func clearCache(host: String, id: Int) {
        guard let base = base(host) else { return }
        let s = base + "/api/tc/clear?id=\(id)&tk=\(token)"
        guard let u = URL(string: s) else { return }
        var req = URLRequest(url: u)
        req.timeoutInterval = 6
        URLSession.shared.dataTask(with: req).resume()
    }

    /// 实时转码流：q = 1080/720/480，start 秒起转（精确 seek），a = 第几条音轨
    static func streamURL(host: String, id: Int, quality: Int, start: Double, audio: Int) -> URL? {
        guard let base = base(host) else { return nil }
        let q = quality == 0 ? "1080" : (quality == 1 ? "720" : "480")
        let ss = Int(max(0, start).rounded(.down))
        var s = base + "/api/play/\(id)/master.m3u8?q=\(q)&ss=\(ss)&a=\(max(0, audio))&tk=\(token)"
        s = s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
        // 文件名不在地址里，这里不会有中文，直接转 URL 即可
        return URL(string: s)
    }
}
