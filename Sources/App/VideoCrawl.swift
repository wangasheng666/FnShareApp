import SwiftUI
import UIKit
import WebKit
import AVFoundation
import CommonCrypto

// MARK: - 视频爬取（网页视频 → mp4 → NAS 当前目录/<标题>/）

/// 视频爬取的定位代码（跟漫画爬取各存各的，换站互不影响）
struct VideoCrawlConfig {
    var page = ""        // 视频详情页（或播放页）
    var close = ""       // 弹窗退出按钮
    var cover = ""       // 封面
    var title = ""       // 标题
    var episodes = ""    // 剧集列表（每条一个链接）
    var video = ""       // 视频区块：player_aaaa / 选择器 / m3u8 直链
    var directHTML = false
}

private enum VideoCrawlError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let m) = self { return m }
        return nil
    }
}

/// 视频站常用广告位（实测这个站：`.block_app_item` 一堆站外 APP 下载块、
/// 站长说滚动外链 `.swiper-slide`、顶部/底部广告位）
enum VideoAdDefaults {
    static let selectors: [String] = [
        ".block_app_item",
        ".swiper-container .swiper-slide",
        ".ad-spot.ad-header",
        ".ad-spot.ad-footer"
    ]
}

// MARK: - 爬取引擎

@MainActor
final class VideoPageCrawler: NSObject, ObservableObject {
    @Published var running = false
    @Published var status = ""
    @Published var logText = ""
    @Published var progress: Double = 0
    @Published var title = ""
    @Published var finishedNote = ""

    private var web: WKWebView?
    private var waiter: CheckedContinuation<Void, Error>?
    private var timeoutToken: UUID?
    private var task: Task<Void, Never>?
    private var loadedURL = ""

    private func say(_ s: String) {
        status = s
        logText += (logText.isEmpty ? "" : "\n") + s
        if logText.count > 6000 { logText = String(logText.suffix(4000)) }
        // 面板里的日志只留最近一段；完整的一份落盘（闪退也能回溯到卡在哪一步）
        Self.appendLog(s)
    }

    /// 视频爬取自己的运行日志：App 文档/视频爬取/运行日志.txt，每行带时间
    nonisolated static func appendLog(_ line: String) {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let dir = docs.appendingPathComponent("视频爬取", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let f = dir.appendingPathComponent("运行日志.txt")
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm:ss"
        let text = "[\(df.string(from: Date()))] \(line)\n"
        let d = Data(text.utf8)
        if let h = try? FileHandle(forWritingTo: f) {
            h.seekToEndOfFile()
            h.write(d)
            try? h.close()
        } else {
            try? d.write(to: f)
        }
        // 超过 256KB 就砍掉前半段，别让日志无限长
        if let attrs = try? fm.attributesOfItem(atPath: f.path),
           let sz = attrs[.size] as? NSNumber, sz.intValue > 262144,
           let t = try? String(contentsOf: f, encoding: .utf8) {
            try? String(t.suffix(130000)).write(to: f, atomically: true, encoding: .utf8)
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        web?.stopLoading()
        waiter = nil
        running = false
        UIApplication.shared.isIdleTimerDisabled = false
        FnCrashTrace.step("video: 用户点了停止")
        say("已停止")
    }

    func start(cfg: VideoCrawlConfig, server: ServerConfig?, password: String, folder: String,
               onFinish: @escaping () -> Void) {
        guard !running else { return }
        guard let url = URL(string: cfg.page.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.hasPrefix("http") == true else {
            say("网址不对：请填完整的 http(s) 网址")
            return
        }
        running = true
        logText = ""
        progress = 0
        finishedNote = ""
        loadedURL = ""
        UIApplication.shared.isIdleTimerDisabled = true
        FnCrashTrace.install()
        FnCrashTrace.step("video: 开始 \(cfg.page)")
        // 写「_进行中」标记：万一是闪退，下次启动就不清这里的中间文件
        FnCrawlTempClean.begin(FnCrawlTempClean.videoRoot)
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.run(url: url, cfg: cfg, server: server, password: password,
                                   folder: folder, onFinish: onFinish)
            } catch {
                FnCrashTrace.step("video run 抛出：\(error.localizedDescription)")
                self.say("失败：\(error.localizedDescription)")
            }
            FnCrashTrace.step("video run 结束")
            FnCrawlTempClean.end(FnCrawlTempClean.videoRoot)
            UIApplication.shared.isIdleTimerDisabled = false
            self.running = false
            self.task = nil
        }
    }

    // MARK: 主流程

    private func run(url: URL, cfg: VideoCrawlConfig, server: ServerConfig?, password: String,
                     folder: String, onFinish: @escaping () -> Void) async throws {
        say("v246 开始 · 直读 \(cfg.directHTML ? "开" : "关") · \(cfg.page)")
        FnCrashTrace.step("video run 开始")
        say("打开视频页…")
        try await loadPage(url, direct: cfg.directHTML)

        // 1. 关弹窗
        let closeSel = cfg.close.trimmingCharacters(in: .whitespacesAndNewlines)
        if !closeSel.isEmpty {
            let n = ((try? await runJS("""
            (function(){var s=\(jsLit(closeSel));var n=0;
            try{document.querySelectorAll(s).forEach(function(e){try{e.click();n++}catch(_){}})}catch(_){}
            return n;})()
            """)) as? NSNumber)?.intValue ?? 0
            say(n > 0 ? "已关掉 \(n) 个弹窗" : "没找到弹窗，继续")
        }

        // 2. 标题 / 封面 / 剧集列表
        let meta = try await readMeta(cfg, base: url)
        var rawTitle = meta.title
        rawTitle = rawTitle.replacingOccurrences(of: "《", with: "")
            .replacingOccurrences(of: "》", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // 标题尾部常见的「 | 站点名」「 - 站点名」砍掉
        for sep in [" | ", " - ", "｜", " — "] {
            if let r = rawTitle.range(of: sep, options: .backwards) {
                let head = String(rawTitle[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                if head.count >= 2 { rawTitle = head }
            }
        }
        rawTitle = cleanName(rawTitle)
        if rawTitle.isEmpty { rawTitle = "未命名视频" }
        title = rawTitle
        say("标题：\(rawTitle)")
        FnCrashTrace.step("video: 标题 \(rawTitle)")

        var eps = meta.episodes
        if eps.isEmpty {
            say("没有解析到剧集列表，按单集处理：只下当前这一页")
            eps = [("", url)]
        } else {
            say("共 \(eps.count) 集")
        }

        // 3. NAS 上建 当前目录/<标题>/
        let dir = folder.isEmpty ? "" : folder + "/" + rawTitle
        var nasOK = false
        if let server, !dir.isEmpty {
            if await SMBStore.shared.ensureFolder(server: server, password: password, path: dir) {
                nasOK = true
                say("目录已就绪：\(dir)")
                FnCrashTrace.step("video: 目录就绪")
            } else {
                say("目录建不出来（\(dir)），这一轮视频先留在手机")
            }
        }

        progress = 0.05

        // 4. 封面：固定命名 封面.jpg，跟视频同级
        if let cs = meta.cover, !cs.isEmpty {
            // 候选顺序：①剥壳后的原图直连 ②页面原样的同源代理地址（有些站只认自己的 media-proxy）
            var cands: [URL] = []
            if let u = ComicPageCrawler.absURL(Self.realImageURL(cs), base: url) {
                cands.append(Self.secureURL(u))
            }
            if let u = ComicPageCrawler.absURL(cs, base: url) {
                let s = Self.secureURL(u)
                if !cands.contains(where: { $0.absoluteString == s.absoluteString }) { cands.append(s) }
            }
            let cu = cands.first ?? url
            say("下载封面…（\(cands.map { $0.host ?? "?" }.joined(separator: " / "))）")
            var raw: Data?
            for cand in cands {
                do {
                    let d = try await Self.fetchExact(cand, referer: url.absoluteString)
                    if ComicPageCrawler.looksLikeImage(d) {
                        raw = d
                        say("  封面来源：\(cand.absoluteString)")
                        break
                    }
                    say("  封面不是图片：\(cand.absoluteString)（\(d.count) B，头 \(d.prefix(4).map { String(format: "%02x", $0) }.joined())）")
                } catch {
                    say("  封面直连失败：\(cand.absoluteString) → \(error.localizedDescription)")
                }
            }
            if raw == nil, !cands.isEmpty {
                say("  改在网页里取图…")
                for cand in cands {
                    if let d = try? await fetchViaWeb(cand), ComicPageCrawler.looksLikeImage(d) {
                        raw = d
                        say("  网页内取图成功：\(cand.absoluteString)")
                        break
                    }
                }
            }
            if let r = raw {
                var jpg = r
                if ComicPageCrawler.imageExt(r, url: cu) != "jpeg",
                   let ui = UIImage(data: r), let j = ui.jpegData(compressionQuality: 0.92) {
                    jpg = j
                }
                if let server, nasOK {
                    do {
                        try await SMBStore.shared.writeOverwrite(server: server, password: password,
                                                                 data: jpg, to: dir + "/封面.jpg")
                        _ = CoverStore.shared.save(jpg, share: server.share, path: dir + "/封面.jpg")
                        say("✅ 封面已保存：\(rawTitle)/封面.jpg")
                    } catch {
                        say("封面存 NAS 失败：\(errText(error))")
                    }
                } else {
                    let local = localBase(rawTitle).appendingPathComponent("封面.jpg")
                    try? jpg.write(to: local)
                    say("封面先存手机：\(local.path)")
                }
            } else {
                say("封面没取到，继续下视频")
            }
        } else {
            say("没有解析到封面地址，跳过封面")
        }

        // 5. 逐集：进剧集页 → 取视频地址 → 转 mp4 → 存 NAS
        let localDir = localBase(rawTitle)
        var okCount = 0
        var badCount = 0
        for (i, ep) in eps.enumerated() {
            if Task.isCancelled { throw VideoCrawlError.message("已取消") }
            let epName = ep.0.isEmpty ? "第 \(i + 1) 集" : ep.0
            say("[\(i + 1)/\(eps.count)] \(epName)")
            do {
                if ep.1.absoluteString != loadedURL {
                    try await loadPage(ep.1, direct: cfg.directHTML)
                }
                let src = try await readVideo(cfg.video)
                guard !src.isEmpty else {
                    throw VideoCrawlError.message("没找到视频地址：检查「视频区块」（可填 player_aaaa 或 m3u8 直链）")
                }
                guard let vuRaw = ComicPageCrawler.absURL(src, base: ep.1) else {
                    throw VideoCrawlError.message("视频地址不合法：\(src)")
                }
                let vu = Self.secureURL(vuRaw)
                say("  视频地址：\(vu.absoluteString)")

                let fileName = Self.mp4Name(title: rawTitle, episode: ep.0,
                                            fallback: i + 1, total: eps.count)
                let outURL = localDir.appendingPathComponent(fileName)
                try? FileManager.default.removeItem(at: outURL)

                if vu.pathExtension.lowercased() == "mp4" {
                    say("  直链是 mp4，直接下载…")
                    FnCrashTrace.step("第 \(i + 1) 集: 直链下载")
                    try await Self.downloadFile(vu, referer: ep.1.absoluteString, to: outURL)
                } else {
                    // 远端 m3u8 直接交给 AVAssetExportSession 会失败（站点带 referer 校验、导出器读不了远端流），
                    // 改成「先把分片全下到本地，再用本地 m3u8 导出」，网络这段完全自己控制
                    let work = localDir.appendingPathComponent("tmp_\(i + 1)")
                    try? FileManager.default.removeItem(at: work)
                    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                    defer { try? FileManager.default.removeItem(at: work) }
                    say("  下载 m3u8 与分片…")
                    FnCrashTrace.step("第 \(i + 1) 集: 拉 m3u8 与分片")
                    let localPL = try await Self.downloadHLS(vu, referer: ep.1.absoluteString, work: work) { note in
                        Task { @MainActor in
                            self.status = note
                            self.say("  \(note)")
                        }
                    }
                    say("  分片已下齐，开始转 mp4…")
                    FnCrashTrace.step("第 \(i + 1) 集: 分片下齐, 导出")
                    try await Self.exportMP4(localPL, to: outURL, onProgress: { p in
                        Task { @MainActor in
                            let baseP = 0.05 + 0.9 * (Double(i) / Double(max(1, eps.count)))
                            self.progress = baseP + 0.9 * (p / Double(max(1, eps.count)))
                            self.status = "转 mp4 \(Int(p * 100))% · \(epName)"
                        }
                    }, onNote: { note in
                        Task { @MainActor in
                            self.status = note
                            self.say("  \(note)")
                        }
                    })
                    FnCrashTrace.step("第 \(i + 1) 集: 导出完成")
                }

                let attrs = try? FileManager.default.attributesOfItem(atPath: outURL.path)
                let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
                guard size > 1024 else { throw VideoCrawlError.message("转出来的 mp4 是 0 字节") }
                say("  已转好：\(fileName)（\(byteText(size))）")

                if let server, nasOK {
                    say("  上传到 \(dir)/\(fileName)…")
                    try await SMBStore.shared.uploadChunked(server: server, password: password,
                                                            from: outURL,
                                                            to: dir + "/" + fileName,
                                                            chunk: 1024 * 1024,
                                                            progress: { done, total in
                                                                Task { @MainActor in
                                                                    guard total > 0 else { return }
                                                                    let p = Double(done) / Double(total)
                                                                    self.status = "上传 \(Int(p * 100))%（\(self.byteText(Int(done)))/\(self.byteText(Int(total)))）"
                                                                }
                                                            })
                    say("  ✅ 已保存：\(dir)/\(fileName)")
                    try? FileManager.default.removeItem(at: outURL)
                } else {
                    say("  没连 NAS，文件留在手机：\(outURL.path)")
                }
                okCount += 1
            } catch {
                badCount += 1
                say("  第 \(i + 1) 集失败：\(error.localizedDescription)")
            }
            progress = 0.05 + 0.9 * (Double(i + 1) / Double(max(1, eps.count)))
        }

        teardownWeb()
        URLCache.shared.removeAllCachedResponses()

        if okCount > 0 && nasOK {
            try? FileManager.default.removeItem(at: localDir)
        }
        progress = 1
        if nasOK {
            finishedNote = "完成：\(okCount) 集成功\(badCount > 0 ? "、\(badCount) 集失败" : "")\n目录：\(dir)\n封面：\(dir)/封面.jpg"
        } else {
            finishedNote = "完成：\(okCount) 集成功\(badCount > 0 ? "、\(badCount) 集失败" : "")\n没传上 NAS，文件在 App 文档/视频爬取/VideoCrawl/\(rawTitle)/"
        }
        say(finishedNote)
        onFinish()
    }

    // MARK: 页面解析

    /// 封面地址剥壳：Next.js 的 `/_next/image?url=…`、站点的 `/media-proxy?url=…`
    /// 都会把真地址塞进 url 参数（有时是两重百分号编码），一层层解出来才拿到原图
    /// 只请求这一个地址，不做 http/https 互换。ComicPageCrawler.fetchData 会在失败后
    /// 自动再试一次换协议的地址，结果把真正的失败原因（403/404）盖成 ATS 报错，定位时容易被带偏。
    nonisolated static func fetchExact(_ url: URL, referer: String) async throws -> Data {
        var req = URLRequest(url: url)
        req.timeoutInterval = 40
        req.setValue(ComicPageCrawler.ua, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        req.setValue("image/avif,image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw VideoCrawlError.message("HTTP \(code)") }
        return data
    }

    /// http → https。iOS 的 ATS 不允许明文 http，页面若是以 http 打开，相对路径的
    /// poster、封面会被拼成 http://，必须升到 https 再取。
    nonisolated static func secureURL(_ u: URL) -> URL {
        guard var c = URLComponents(url: u, resolvingAgainstBaseURL: false),
              c.scheme?.lowercased() == "http" else { return u }
        c.scheme = "https"
        return c.url ?? u
    }

    nonisolated static func realImageURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for _ in 0..<4 {
            guard s.contains("url="), s.contains("_next/image") || s.contains("media-proxy") || s.contains("%3A") || s.contains("%2F") else { break }
            guard let r = s.range(of: "url=") else { break }
            var v = String(s[r.upperBound...])
            if let amp = v.firstIndex(of: "&") { v = String(v[..<amp]) }
            guard let dec = v.removingPercentEncoding, !dec.isEmpty, dec != s,
                  dec.hasPrefix("/") || dec.hasPrefix("http") else { break }
            s = dec
        }
        return s
    }

    private struct VideoMeta {
        var title = ""
        var cover: String?
        var episodes: [(String, URL)] = []
    }

    private func readMeta(_ cfg: VideoCrawlConfig, base: URL) async throws -> VideoMeta {
        let script = """
        (function(){
          var o={title:'',cover:'',episodes:[]};
          try{var t=document.querySelector(\(jsLit(cfg.title)));if(t){o.title=(t.innerText||t.textContent||'').trim();}}catch(_){}
          if(!o.title){o.title=(document.title||'').trim();}
          try{var c=document.querySelector(\(jsLit(cfg.cover)));
            if(c){
              // <video> 的 src 是 m3u8，封面在 poster 里，别抓反了
              if(c.tagName==='VIDEO'||c.tagName==='SOURCE') o.cover=c.getAttribute('poster')||'';
              if(!o.cover) o.cover=c.getAttribute('fn-src')||c.getAttribute('data-src')||c.getAttribute('data-original')||c.getAttribute('src')||c.currentSrc||'';
              if(!o.cover) o.cover=c.getAttribute('poster')||'';
            }}catch(_){}
          // 选择器没命中时，退一步读页面里 video 的 poster（Next 站点的封面原图就藏在这儿）
          if(!o.cover){
            try{var v=document.querySelector('video[poster]'); if(v){ o.cover=v.getAttribute('poster')||''; }}catch(_){}
          }
          // 再退一步：站点自己写在 head 里的社交分享图
          if(!o.cover){
            try{var m=document.querySelector('meta[property="og:image"],meta[name="og:image"],meta[name="twitter:image"]');
              if(m) o.cover=m.getAttribute('content')||'';}catch(_){}
          }
          try{document.querySelectorAll(\(jsLit(cfg.episodes))).forEach(function(e){
              var h=e.getAttribute('href')||'';
              if(h) o.episodes.push({t:(e.innerText||e.textContent||'').trim(),h:e.href||h});
          });}catch(_){}
          return JSON.stringify(o);
        })()
        """
        guard let s = try await runJS(script) as? String,
              let d = s.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
            throw VideoCrawlError.message("解析视频页失败")
        }
        var m = VideoMeta()
        m.title = (o["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let c = o["cover"] as? String, !c.isEmpty { m.cover = c }
        for e in (o["episodes"] as? [[String: Any]] ?? []) {
            guard let h = e["h"] as? String, let u0 = ComicPageCrawler.absURL(h, base: base) else { continue }
            m.episodes.append(((e["t"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines), Self.secureURL(u0)))
        }
        return m
    }

    /// 取视频地址：优先 window.player_aaaa.url；其次按「视频区块」选择器抓文本；
    /// 最后整页 HTML 里正则找 .m3u8 / .mp4（脚本里的 \/ 转义会先还原）
    private func readVideo(_ rawSel: String) async throws -> String {
        let sel = rawSel.trimmingCharacters(in: .whitespacesAndNewlines)
        let low = sel.lowercased()
        if low.hasPrefix("http") && (low.contains(".m3u8") || low.contains(".mp4")) { return sel }

        let script = """
        (function(){
          var o={v:'',hit:'',txt:''};
          try{ if(window.player_aaaa && window.player_aaaa.url) o.v=window.player_aaaa.url; }catch(_){}
          var want=\(jsLit(sel));
          if(!o.v && want && want!=='player_aaaa'){
            try{ var els=document.querySelectorAll(want);
              for(var i=0;i<els.length;i++){
                var t=els[i].textContent||els[i].innerHTML||'';
                if(t && (t.indexOf('.m3u8')>=0 || t.indexOf('.mp4')>=0)){ o.hit=t; break; }
                var h=els[i].getAttribute('data-url')||els[i].getAttribute('data-video')||els[i].getAttribute('src')||'';
                if(h && (h.indexOf('.m3u8')>=0 || h.indexOf('.mp4')>=0)){ o.hit=h; break; }
              }
            }catch(_){}
          }
          if(!o.v && !o.hit){ try{ o.txt=document.documentElement.innerHTML||''; }catch(_){} }
          return JSON.stringify(o);
        })()
        """
        guard let s = try await runJS(script) as? String,
              let d = s.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
            return ""
        }
        for key in ["v", "hit", "txt"] {
            if let t = o[key] as? String, !t.isEmpty, let u = Self.firstVideoURL(in: t) { return u }
        }
        return ""
    }

    private func fetchViaWeb(_ url: URL) async throws -> Data {
        guard let web else { throw VideoCrawlError.message("没有网页容器") }
        let js = """
        (function(){return new Promise(function(res,rej){
          fetch(\(jsLit(url.absoluteString)),{credentials:'include'}).then(function(r){return r.blob()})
          .then(function(b){var fr=new FileReader();fr.onload=function(){res(fr.result)};fr.onerror=function(){rej('read')};fr.readAsDataURL(b)})
          .catch(function(e){rej(String(e))});
        });})()
        """
        let v = try await web.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page)
        guard let s = v as? String, let range = s.range(of: "base64,"),
              let d = Data(base64Encoded: String(s[range.upperBound...])) else {
            throw VideoCrawlError.message("网页里取图失败")
        }
        return d
    }

    // MARK: 网页容器

    private func ensureWeb() -> WKWebView? {
        if let web { return web }
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.websiteDataStore = .nonPersistent()
        cfg.defaultWebpagePreferences.preferredContentMode = .mobile
        FnAdBlock.attach(to: cfg)
        let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: cfg)
        w.navigationDelegate = self
        w.customUserAgent = ComicPageCrawler.ua
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
           let win = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first {
            w.alpha = 0.02
            w.isUserInteractionEnabled = false
            win.addSubview(w)
            win.sendSubviewToBack(w)
        }
        self.web = w
        return w
    }

    private func teardownWeb() {
        guard let web else { return }
        web.stopLoading()
        web.navigationDelegate = nil
        web.removeFromSuperview()
        web.loadHTMLString("<html><body></body></html>", baseURL: nil)
        self.web = nil
        waiter = nil
        loadedURL = ""
        URLCache.shared.removeAllCachedResponses()
    }

    private func loadPage(_ url: URL, direct: Bool = false) async throws {
        if direct {
            do {
                let html = try await ComicPageCrawler.fetchHTML(url)
                try await loadHTML(html, base: url)
                loadedURL = url.absoluteString
                say("  已用 HTML 直读方式打开")
                return
            } catch {
                say("  HTML 直读没成功（\(error.localizedDescription)），改走网页导航")
            }
        }
        do {
            try await navigate(url)
            let len = ((try? await runJS("(document.body&&document.body.innerText?document.body.innerText.length:0)")) as? NSNumber)?.intValue ?? 0
            if len > 200 { loadedURL = url.absoluteString; return }
        } catch {
            say("  正常加载没成功（\(error.localizedDescription)），改抓 HTML")
        }
        let html = try await ComicPageCrawler.fetchHTML(url)
        try await loadHTML(html, base: url)
        loadedURL = url.absoluteString
        say("  已用 HTML 直读方式打开")
    }

    private func navigate(_ url: URL) async throws {
        guard let web = ensureWeb() else { throw VideoCrawlError.message("网页容器创建失败") }
        for cand in ComicPageCrawler.candidateURLs(url) {
            for attempt in 1...2 {
                do {
                    try await navigateOnce(web, url: cand)
                } catch {
                    let msg = error.localizedDescription
                    say("  \(cand.scheme ?? "") 打开失败：\(msg)")
                    if msg.contains("安全连接") || msg.contains("App Transport") || msg.contains("-999") { break }
                    continue
                }
                try? await Task.sleep(nanoseconds: 800_000_000)
                let len = ((try? await runJS("(document.body&&document.body.innerText?document.body.innerText.length:0)")) as? NSNumber)?.intValue ?? 0
                if len > 200 { return }
                if attempt == 1 { say("  页面像是空的，重试一次…") }
            }
            if cand.scheme == "https" { say("  换成 http 再试一次…") }
        }
        throw VideoCrawlError.message("页面加载超时：\(url.host ?? "")")
    }

    private func navigateOnce(_ web: WKWebView, url: URL) async throws {
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue(ComicPageCrawler.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://\(url.host ?? "")/", forHTTPHeaderField: "Referer")
        let token = UUID()
        timeoutToken = token
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            waiter = c
            web.load(req)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 18_000_000_000)
                guard self.timeoutToken == token, let w = self.waiter else { return }
                self.waiter = nil
                w.resume(throwing: VideoCrawlError.message("页面加载超时：\(url.host ?? "")"))
                self.web?.stopLoading()
            }
        }
    }

    private func loadHTML(_ html: String, base: URL) async throws {
        guard let web = ensureWeb() else { throw VideoCrawlError.message("网页容器创建失败") }
        let token = UUID()
        timeoutToken = token
        // 图片不真渲染（只留 fn-src），省内存；定位脚本照样能读地址
        let safe = ComicPageCrawler.stripImageSrc(html)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            waiter = c
            web.loadHTMLString(safe, baseURL: base)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                guard self.timeoutToken == token, let w = self.waiter else { return }
                self.waiter = nil
                w.resume()
            }
        }
        try? await Task.sleep(nanoseconds: 500_000_000)
    }

    private func runJS(_ script: String) async throws -> Any? {
        guard let web = ensureWeb() else { throw VideoCrawlError.message("网页容器创建失败") }
        return try await web.evaluateJavaScript(script)
    }

    private func finishLoad(_ error: Error?) {
        guard let w = waiter else { return }
        waiter = nil
        timeoutToken = nil
        if let error { w.resume(throwing: error) } else { w.resume() }
    }

    // MARK: 下载 / 转码

    /// 从一段页面文本里抠出第一个 m3u8 / mp4 地址（先把 JSON 里的 \/ 还原）
    nonisolated static func firstVideoURL(in text: String) -> String? {
        let t = text.replacingOccurrences(of: "\\/", with: "/")
                      .replacingOccurrences(of: "&amp;", with: "&")
        let pattern = "https?://[^\"'<>\\s\\\\)]+?\\.(?:m3u8|mp4)[^\"'<>\\s\\\\)]*"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = t as NSString
        guard let m = re.firstMatch(in: t, options: [], range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range)
    }

    nonisolated static func downloadFile(_ url: URL, referer: String, to out: URL) async throws {
        var req = URLRequest(url: url)
        req.timeoutInterval = 60
        req.setValue(ComicPageCrawler.ua, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        let (tmp, resp) = try await fnTrustSession.download(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw VideoCrawlError.message("下载视频失败 HTTP \(code)") }
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.moveItem(at: tmp, to: out)
    }

    // MARK: HLS 下载

    nonisolated static func fetchText(_ url: URL, referer: String) async throws -> String {
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        req.setValue(ComicPageCrawler.ua, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        let (data, resp) = try await fnTrustSession.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, data.count > 20 else {
            throw VideoCrawlError.message("取 m3u8 失败 HTTP \(code)")
        }
        guard let s = String(data: data, encoding: .utf8) else {
            throw VideoCrawlError.message("m3u8 不是文本")
        }
        return s
    }

    nonisolated static func fetchBytes(_ url: URL, referer: String) async throws -> Data {
        var req = URLRequest(url: url)
        req.timeoutInterval = 60
        req.setValue(ComicPageCrawler.ua, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        let (data, resp) = try await fnTrustSession.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, !data.isEmpty else {
            throw VideoCrawlError.message("取分片失败 HTTP \(code)")
        }
        return data
    }

    /// 把 m3u8（多清晰度主列表 / AES-128 加密都认）整段下到本地，生成一份只指向本地分片的 m3u8。
    /// 远端 m3u8 直接交给 AVAssetExportSession 会「操作已停止」（导出器读不了远端的带 referer 流），
    /// 所以网络这一段完全自己走 URLSession，导出只用本地文件。
    nonisolated static func downloadHLS(_ m3u8: URL, referer: String, work: URL,
                                        onNote: @escaping (String) -> Void) async throws -> URL {
        var playlistText = try await fetchText(m3u8, referer: referer)
        var playlistURL = m3u8

        // 主列表：挑带宽最高的子列表
        if playlistText.contains("#EXT-X-STREAM-INF") {
            var bestBW = -1
            var bestURI = ""
            let lines = playlistText.components(separatedBy: "\n")
            for (i, line) in lines.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF") {
                let bw = attributeInt(line, name: "BANDWIDTH") ?? 0
                var j = i + 1
                while j < lines.count {
                    let t = lines[j].trimmingCharacters(in: .whitespacesAndNewlines)
                    if t.isEmpty { j += 1; continue }
                    if t.hasPrefix("#") { j += 1; continue }
                    if bw > bestBW { bestBW = bw; bestURI = t }
                    break
                }
            }
            guard let sub = ComicPageCrawler.absURL(bestURI, base: m3u8) else {
                throw VideoCrawlError.message("主列表里没找到子播放列表")
            }
            playlistURL = sub
            playlistText = try await fetchText(sub, referer: referer)
        }

        // 解析分片 / 密钥 / fMP4 的初始化段
        var segs: [(Double, String)] = []
        var keyURI: String?
        var keyIV: String?
        var mapURI: String?
        var pendingDur = 0.0
        for raw in playlistText.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXTINF:") {
                let v = line.dropFirst("#EXTINF:".count).split(separator: ",")[0]
                pendingDur = Double(v) ?? 0
            } else if line.hasPrefix("#EXT-X-KEY") {
                if attributeText(line, name: "METHOD") == "AES-128" {
                    keyURI = attributeText(line, name: "URI")
                    keyIV = attributeText(line, name: "IV")
                } else {
                    keyURI = nil
                }
            } else if line.hasPrefix("#EXT-X-MAP") {
                mapURI = attributeText(line, name: "URI")
            } else if !line.hasPrefix("#") {
                segs.append((pendingDur, line))
                pendingDur = 0
            }
        }
        guard !segs.isEmpty else { throw VideoCrawlError.message("m3u8 里没有分片") }

        var keyData: Data?
        if let keyURI, let ku = ComicPageCrawler.absURL(keyURI, base: playlistURL) {
            let k = try await fetchBytes(ku, referer: referer)
            guard k.count >= 16 else { throw VideoCrawlError.message("密钥长度不对（\(k.count) 字节）") }
            keyData = k.prefix(16)
            onNote("AES-128 加密：已取到密钥，逐片解密")
        }

        var initName: String?
        if let mapURI, let mu = ComicPageCrawler.absURL(mapURI, base: playlistURL) {
            let d = try await fetchBytes(mu, referer: referer)
            let name = "init_00000.mp4"
            try d.write(to: work.appendingPathComponent(name))
            initName = name
        }

        var totalBytes = 0
        // 4 路并发拉分片：单片 ~5MB、纯网络耗时，串行拉 49 片就是 49 个往返。
        // 并发后仍按 k 顺序落盘，文件名 / 顺序 / 解密索引都不变。
        let batchSize = 4
        var i = 0
        while i < segs.count {
            if Task.isCancelled { throw VideoCrawlError.message("已取消") }
            let end = min(i + batchSize, segs.count)
            let idxs = Array(i..<end)
            var got: [(Int, Data)] = []
            try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                for k in idxs {
                    let segURLText = segs[k].1
                    group.addTask {
                        guard let su = ComicPageCrawler.absURL(segURLText, base: playlistURL) else {
                            throw VideoCrawlError.message("分片地址不合法：\(segURLText)")
                        }
                        return (k, try await Self.fetchBytes(su, referer: referer))
                    }
                }
                for try await r in group { got.append(r) }
            }
            got.sort { $0.0 < $1.0 }
            for (k, raw) in got {
                var data = raw
                if let keyData {
                    guard let dec = aes128Decrypt(data, key: keyData, iv: aesIV(keyIV, index: k)) else {
                        throw VideoCrawlError.message("分片解密失败（第 \(k + 1) 片）：检查密钥地址是否需要 Referer")
                    }
                    data = dec
                }
                if k == 0 {
                    // 验一下：MPEG-TS 每 188 字节一个 0x47 同步字节；解不开就会对不上
                    let ok = data.count > 376 && data[0] == 0x47 && data[188] == 0x47
                    let head = data.prefix(8).map { String(format: "%02x", $0) }.joined()
                    onNote("首片校验：\(ok ? "TS 正常" : "不是 TS")（\(head)）")
                }
                let name = String(format: "seg_%05d.ts", k)
                try data.write(to: work.appendingPathComponent(name))
                totalBytes += data.count
            }
            i = end
            if i % 15 == 0 || i >= segs.count {
                onNote("下载分片 \(i)/\(segs.count)（\(totalBytes / 1024) KB）")
            }
        }

        // 本地 m3u8：分片顺序、时长、初始化段全部保留
        var out = ["#EXTM3U", "#EXT-X-VERSION:3"]
        let maxDur = segs.map { $0.0 }.max() ?? 10
        out.append("#EXT-X-TARGETDURATION:\(Int(ceil(maxDur)) + 1)")
        out.append("#EXT-X-MEDIA-SEQUENCE:0")
        out.append("#EXT-X-PLAYLIST-TYPE:VOD")
        if let initName { out.append("#EXT-X-MAP:URI=\"\(initName)\"") }
        for (i, seg) in segs.enumerated() {
            out.append("#EXTINF:\(seg.0),")
            out.append(String(format: "seg_%05d.ts", i))
        }
        out.append("#EXT-X-ENDLIST")
        let localPL = work.appendingPathComponent("local.m3u8")
        try out.joined(separator: "\n").write(to: localPL, atomically: true, encoding: .utf8)
        return localPL
    }

    /// HLS 属性解析：值可能带引号也可能不带（METHOD=AES-128 就是不带的），两种都要认
    nonisolated static func attributeText(_ line: String, name: String) -> String? {
        let pattern = "\\b\(name)=(?:\"([^\"]*)\"|([^,\\s]*))"
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = line as NSString
        guard let m = re.firstMatch(in: line, options: [], range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        for i in 1..<m.numberOfRanges where m.range(at: i).location != NSNotFound {
            return ns.substring(with: m.range(at: i))
        }
        return nil
    }

    nonisolated static func attributeInt(_ line: String, name: String) -> Int? {
        guard let s = attributeText(line, name: name) else { return nil }
        return Int(s)
    }

    /// HLS 的 AES-128：IV 写在 EXT-X-KEY 里就用它，没写就用分片序号（16 字节大端）
    nonisolated static func aesIV(_ hex: String?, index: Int) -> Data {
        if var h = hex, h.lowercased().hasPrefix("0x") {
            h = String(h.dropFirst(2))
            var d = Data()
            var i = h.startIndex
            while i < h.endIndex {
                guard let j = h.index(i, offsetBy: 2, limitedBy: h.endIndex) else { break }
                if let b = UInt8(h[i..<j], radix: 16) { d.append(b) }
                i = j
            }
            if d.count >= 16 { return d.prefix(16) }
        }
        var d = Data(count: 16)
        var v = UInt64(index)
        for k in (8..<16).reversed() {
            d[k] = UInt8(v & 0xFF)
            v >>= 8
        }
        return d
    }

    nonisolated static func aes128Decrypt(_ data: Data, key: Data, iv: Data) -> Data? {
        guard key.count == 16, iv.count == 16, data.count > 0 else { return nil }
        var out = Data(count: data.count + 16)
        var outLen = 0
        let inLen = data.count
        let cap = out.count
        let status = out.withUnsafeMutableBytes { outPtr -> Int32 in
            data.withUnsafeBytes { dataPtr -> Int32 in
                key.withUnsafeBytes { keyPtr -> Int32 in
                    iv.withUnsafeBytes { ivPtr -> Int32 in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyPtr.baseAddress, kCCKeySizeAES128,
                                ivPtr.baseAddress,
                                dataPtr.baseAddress, inLen,
                                outPtr.baseAddress, cap, &outLen)
                    }
                }
            }
        }
        guard status == kCCSuccess, outLen > 0 else { return nil }
        return Data(out.prefix(outLen))
    }

    // MARK: 转 mp4

    /// 本地 m3u8 → mp4。先按本地播放列表导；导不出来再把分片拼成 composition 兜底。
    nonisolated static func exportMP4(_ playlist: URL, to out: URL,
                                      onProgress: @escaping (Double) -> Void,
                                      onNote: @escaping (String) -> Void = { _ in }) async throws {
        try? FileManager.default.removeItem(at: out)
        var errs: [String] = []

        let dir = playlist.deletingLastPathComponent()
        let tsList = (try? FileManager.default.contentsOfDirectory(at: dir,
                                                                  includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension.lowercased() == "ts" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []

        // 先探一下：AVFoundation 认不认这个 .ts。iOS 没有 TS 解复用器，读出来是 0 条轨道，
        // 这时别再浪费时间去试导出，直接走自己拆 TS 的路。
        var avCanRead = true
        if let f = tsList.first {
            let tracks = (try? await AVURLAsset(url: f).load(.tracks)) ?? []
            let kinds = tracks.map { $0.mediaType.rawValue }.joined(separator: ",")
            onNote("首片可读轨道：\(tracks.count) 条\(kinds.isEmpty ? "" : "（\(kinds)）")")
            avCanRead = !tracks.isEmpty
        }

        if avCanRead {
            do {
                try await exportAsset(AVURLAsset(url: playlist), to: out, onProgress: onProgress)
                return
            } catch {
                errs.append("本地 m3u8：\(error.localizedDescription)")
            }

            do {
                guard !tsList.isEmpty else { throw VideoCrawlError.message("本地没有分片文件") }
                let comp = try await makeComposition(tsList)
                try await exportAsset(comp, to: out, onProgress: onProgress)
                return
            } catch {
                errs.append("分片拼接：\(error.localizedDescription)")
            }
        }

        // 自己拆 TS、自己写 mp4 盒子（不用 AVAssetWriter：真机上它对手搓样本一直不放行）
        do {
            guard !tsList.isEmpty else { throw VideoCrawlError.message("本地没有分片文件") }
            onNote("开始自建封装：\(tsList.count) 个分片")
            try await MP4Writer.write(segments: tsList, to: out, onProgress: onProgress, onNote: onNote)
            return
        } catch {
            errs.append("自建封装：\(error.localizedDescription)")
        }
        throw VideoCrawlError.message("转 mp4 失败：\(errs.joined(separator: "；"))")
    }

    nonisolated static func exportAsset(_ asset: AVAsset, to out: URL,
                                        onProgress: @escaping (Double) -> Void) async throws {
        var errs: [String] = []
        for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality] {
            do {
                try await runExport(asset, preset: preset, to: out, onProgress: onProgress)
                return
            } catch {
                errs.append("\(preset)：\(error.localizedDescription)")
            }
            try? FileManager.default.removeItem(at: out)
        }
        throw VideoCrawlError.message(errs.joined(separator: "；"))
    }

    nonisolated static func runExport(_ asset: AVAsset, preset: String, to out: URL,
                                      onProgress: @escaping (Double) -> Void) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw VideoCrawlError.message("\(preset) 不可用")
        }
        guard session.supportedFileTypes.contains(.mp4) else {
            throw VideoCrawlError.message("\(preset) 不支持 mp4")
        }
        session.outputURL = out
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = false

        let poll = Task {
            while !Task.isCancelled {
                onProgress(Double(session.progress))
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        do {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                session.exportAsynchronously {
                    switch session.status {
                    case .completed:
                        c.resume()
                    case .cancelled:
                        c.resume(throwing: VideoCrawlError.message("导出被取消"))
                    default:
                        c.resume(throwing: session.error ?? VideoCrawlError.message("导出失败"))
                    }
                }
            }
        } catch {
            poll.cancel()
            throw error
        }
        poll.cancel()

        let attrs = try? FileManager.default.attributesOfItem(atPath: out.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        guard size > 1024 else { throw VideoCrawlError.message("导出 0 字节") }
        onProgress(1.0)
    }

    /// 兜底：把每个分片当独立资产读进来，按顺序接成一条时间线
    nonisolated static func makeComposition(_ segs: [URL]) async throws -> AVMutableComposition {
        let comp = AVMutableComposition()
        let vTrack = comp.addMutableTrack(withMediaType: .video,
                                          preferredTrackID: kCMPersistentTrackID_Invalid)
        let aTrack = comp.addMutableTrack(withMediaType: .audio,
                                          preferredTrackID: kCMPersistentTrackID_Invalid)
        var cursor = CMTime.zero
        for s in segs {
            let asset = AVURLAsset(url: s)
            guard let dur = try? await asset.load(.duration), dur.seconds > 0 else { continue }
            let vts = (try? await asset.loadTracks(withMediaType: .video)) ?? []
            if let vt = vts.first, let vTrack {
                try? vTrack.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: vt, at: cursor)
            }
            let ats = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
            if let at = ats.first, let aTrack {
                try? aTrack.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: at, at: cursor)
            }
            cursor = CMTimeAdd(cursor, dur)
        }
        guard cursor.seconds > 0 else { throw VideoCrawlError.message("分片里读不出视频轨") }
        return comp
    }

    nonisolated static func mp4Name(title: String, episode: String, fallback: Int, total: Int) -> String {
        if total <= 1 { return title + ".mp4" }
        let digits = episode.filter { $0.isNumber }
        let n = Int(digits) ?? fallback
        return title + String(format: "_第%02d集.mp4", n)
    }

    // MARK: 小工具

    private func jsLit(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
        let arr = String(data: data, encoding: .utf8) ?? "[\"\"]"
        return String(arr.dropFirst().dropLast())
    }

    private func errText(_ e: Error) -> String {
        let n = e as NSError
        return "\(n.localizedDescription) [\(n.domain) \(n.code)]"
    }

    private func cleanName(_ s: String, limit: Int = 80) -> String {
        let forbidden = Set<Character>("/\\:*?\"<>|／＼：＊？“”‘’＜＞｜\n\r\t\u{0000}\u{0001}\u{0002}")
        var out = String(s.filter { !forbidden.contains($0) })
        out = out.replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while out.hasSuffix(".") || out.hasSuffix(" ") { out.removeLast() }
        if out.count > limit { out = String(out.prefix(limit)) }
        return out
    }

    private func localBase(_ t: String) -> URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("视频爬取", isDirectory: true)
            .appendingPathComponent("VideoCrawl", isDirectory: true)
            .appendingPathComponent(cleanName(t), isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func byteText(_ n: Int) -> String {
        if n > 1024 * 1024 { return String(format: "%.1f MB", Double(n) / 1048576) }
        return "\(max(1, n / 1024)) KB"
    }
}

extension VideoPageCrawler: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishLoad(nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishLoad(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishLoad(error)
    }
}









