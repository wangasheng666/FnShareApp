import SwiftUI
import UIKit
import WebKit
import Darwin

// MARK: - 漫画爬取（通用网页版）

/// 输入框用的几个定位代码，全部持久化，换网站只要改这里
struct ComicCrawlConfig {
    var page = ""       // 漫画详情页网址
    var close = ""      // 弹窗退出按钮
    var cover = ""      // 封面
    var title = ""      // 标题
    var chapter = ""    // 章节列表
    var image = ""      // 章节里的图片区块
    var directHTML = false  // 直接 HTML 直读（跳过网页导航）
}

private enum CrawlError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let m): return m
        }
    }
}

// MARK: - 爬取引擎

@MainActor
final class ComicPageCrawler: NSObject, ObservableObject {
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
    private var okCount = 0
    private var badCount = 0

    // 日志
    private func say(_ s: String) {
        status = s
        logText += (logText.isEmpty ? "" : "\n") + s
        if logText.count > 6000 { logText = String(logText.suffix(4000)) }
        // 同时写一份到 App 文档/漫画爬取/运行日志.txt：万一闪退，日志还在，能看出卡在哪一步
        Self.appendLogFile(s)
    }

    func cancel() {
        task?.cancel()
        task = nil
        web?.stopLoading()
        waiter = nil
        running = false
        UIApplication.shared.isIdleTimerDisabled = false
        say("已停止")
    }

    func start(cfg: ComicCrawlConfig, server: ServerConfig?, password: String, folder: String,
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
        okCount = 0
        badCount = 0
        finishedNote = ""
        // 写「_进行中」标记：万一是闪退，下次启动就不清这里的中间文件
        FnCrawlTempClean.begin(FnCrawlTempClean.comicRoot)
        // 爬取期间别锁屏：一锁屏系统会把后台的下载/上传掐掉，看起来就像「闪退，什么都没存」
        UIApplication.shared.isIdleTimerDisabled = true
        FnCrashTrace.install()
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.run(url: url, cfg: cfg, server: server, password: password,
                                   folder: folder, onFinish: onFinish)
            } catch {
                FnCrashTrace.step("run 抛出：\(error.localizedDescription)")
                self.say("失败：\(error.localizedDescription)")
            }
            FnCrashTrace.step("run 结束")
            FnCrawlTempClean.end(FnCrawlTempClean.comicRoot)
            UIApplication.shared.isIdleTimerDisabled = false
            self.running = false
            self.task = nil
        }
    }

    // MARK: 主流程

    private func run(url: URL, cfg: ComicCrawlConfig, server: ServerConfig?, password: String,
                     folder: String, onFinish: @escaping () -> Void) async throws {
        say("v226 开始 · 直读 \(cfg.directHTML ? "开" : "关") · \(cfg.page)")
        FnCrashTrace.step("run 开始")
        say(cfg.directHTML ? "打开详情页…（直接 HTML 直读）" : "打开详情页…")
        try await loadPage(url, direct: cfg.directHTML)

        // 1. 关弹窗（没有就跳过）
        let closeSel = cfg.close.trimmingCharacters(in: .whitespacesAndNewlines)
        if !closeSel.isEmpty {
            let n = (try? await runJS("""
            (function(){var s=\(jsString(closeSel));var n=0;
            try{document.querySelectorAll(s).forEach(function(e){try{e.click();n++}catch(_){}})}catch(_){}
            return n;})()
            """).flatMap { $0 as? NSNumber }?.intValue) ?? 0
            say(n > 0 ? "已关掉 \(n) 个弹窗" : "没找到弹窗，继续")
        } else {
            say("没有填弹窗按钮，跳过")
        }

        // 2. 标题 + 封面 + 章节列表
        let metaScript = """
        (function(){
          var o={title:'',cover:'',chapters:[]};
          try{var t=document.querySelector(\(jsString(cfg.title)));if(t){o.title=(t.innerText||t.textContent||'').trim();}}catch(_){}
          if(!o.title){o.title=(document.title||'').trim();}
          try{var c=document.querySelector(\(jsString(cfg.cover)));if(c){o.cover=c.getAttribute('fn-src')||c.getAttribute('data-src')||c.getAttribute('src')||c.currentSrc||'';}}catch(_){}
          try{document.querySelectorAll(\(jsString(cfg.chapter))).forEach(function(e){
              var h=e.getAttribute('href')||''; 
              var t=(e.innerText||e.textContent||'').trim();
              // 章节行里常带一个日期 span（如 10-18），去掉它，章名就不会变成「开始浏览 10-18」
              try{var d=e.querySelector('.chapter-date, .chapter-time, .update-time');
                  if(d&&d.textContent){t=t.replace(d.textContent,'');}}catch(_){}
              t=t.replace(/\\s+/g,' ').trim();
              if(h) o.chapters.push({t:t,h:e.href||h});
          });}catch(_){}
          return JSON.stringify(o);
        })()
        """
        guard let metaStr = try await runJS(metaScript) as? String,
              let metaData = metaStr.data(using: .utf8),
              let meta = (try? JSONSerialization.jsonObject(with: metaData)) as? [String: Any] else {
            throw CrawlError.message("解析详情页失败")
        }

        var rawTitle = (meta["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        rawTitle = rawTitle.replacingOccurrences(of: "《", with: "")
            .replacingOccurrences(of: "》", with: "")
            .replacingOccurrences(of: " - 鸟鸟韩漫", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // 标题进文件名前先洗一遍：\ / : * ? " < > | 这些会让 SMB 存盘直接失败
        rawTitle = cleanName(rawTitle)
        if rawTitle.isEmpty { rawTitle = "未命名漫画" }
        title = rawTitle
        say("标题：\(rawTitle)")

        let chapters = (meta["chapters"] as? [[String: Any]] ?? []).compactMap { c -> (String, URL)? in
            guard let h = c["h"] as? String, let u = URL(string: h) else { return nil }
            return ((c["t"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines), u)
        }
        guard !chapters.isEmpty else { throw CrawlError.message("章节列表是空的：检查「章节列表」定位代码") }

        // 章节按「第N话」里的数字从小到大排；解析不出数字就按原顺序
        let sorted = chapters.sorted { a, b in
            let na = chapterNumber(a.0), nb = chapterNumber(b.0)
            if na != nil || nb != nil { return (na ?? 9999) < (nb ?? 9999) }
            return false
        }
        say("共 \(sorted.count) 章")

        // 3. 本地只留一个「边下边写」的 zip：图片不再散落成文件，下载完直接进包
        say("准备本地包…")
        FnCrashTrace.step("3 zip: 准备本地包")
        let base = localBase(title: rawTitle)
        let zipURL = base.appendingPathComponent("\(rawTitle).zip")
        say("包路径：\(zipURL.path)")
        FnCrashTrace.step("3 zip: 路径 \(zipURL.lastPathComponent)")
        var zipOpt: FnZipWriter?
        if FileManager.default.fileExists(atPath: zipURL.path) {
            do {
                say("正在读已有包的目录…")
                FnCrashTrace.step("3 zip: 读目录")
                zipOpt = try FnZipWriter.resume(at: zipURL)
                FnCrashTrace.step("3 zip: 读目录成功")
            } catch {
                say("旧包不能用（\(errText(error))），删掉重建，这轮从第 1 章重下")
                FnCrashTrace.step("3 zip: 读目录失败 \(errText(error))")
                try? FileManager.default.removeItem(at: zipURL)
                FnCrashTrace.step("3 zip: 已删除旧包")
            }
        }
        FnCrashTrace.step("3 zip: 开始建包")
        let zip = try zipOpt ?? FnZipWriter.create(at: zipURL)
        FnCrashTrace.step("3 zip: 建包完成")
        say("包已就绪：\(zip.count) 个条目，正文 \(byteText(Int(zip.dataEnd)))")
        FnCrashTrace.step("3 zip: 包已就绪 \(zip.count)")
        if zip.count > 0 {
            say("续抓：本地已有包，只补缺的")
        }

        // 4. 封面：先下载，名字用（清洗过的）标题，然后立刻传到 NAS 当前目录/图片/ 并马上提示成功
        // 封面统一存 JPEG（列表面板、NAS 目录、Windows 看图、飞牛相册都认）；解码失败才退回原始格式
        var coverFinalName = "\(rawTitle).jpeg"
        var coverSavedPath: String?
        if let cs = meta["cover"] as? String, !cs.isEmpty, let cu = Self.absURL(cs, base: url) {
            var coverRaw: Data?
            do {
                FnCrashTrace.step("4 封面: 开始下载")
                let d = try await Self.fetchData(cu, referer: url.absoluteString)
                FnCrashTrace.step("4 封面: 下载完 \(d.count) 字节")
                if isImageData(d) { coverRaw = d }
            } catch {
                FnCrashTrace.step("4 封面: 直连失败 \(error.localizedDescription)，走网页")
                if let d = try? await fetchViaWeb(cu, web: web), isImageData(d) { coverRaw = d }
            }
            if let raw = coverRaw {
                // 转 JPEG：质量 0.92，漫画封面尺寸不大，画质损失可接受
                var coverBytes = raw
                if Self.imageExt(raw, url: cu) != "jpeg" {
                    if let ui = UIImage(data: raw), let j = ui.jpegData(compressionQuality: 0.92) {
                        coverBytes = j
                        FnCrashTrace.step("4 封面: 已转 JPEG \(raw.count)→\(j.count) 字节")
                    } else {
                        coverFinalName = "\(rawTitle).\(Self.imageExt(raw, url: cu))"
                        FnCrashTrace.step("4 封面: 转 JPEG 失败，保留原格式 \(coverFinalName)")
                    }
                }
                let coverName = coverFinalName
                let d = coverBytes
                if zip.contains(coverName) {
                    say("封面已在包里，跳过：\(coverName)")
                } else if (try? zip.append(name: coverName, data: d)) == true {
                    say("封面已写进包，正在封口…")
                    do { try zip.seal(); say("封面封口完成") }
                    catch { say("封面封口失败：\(errText(error))") }
                } else {
                    say("封面写进 ZIP 失败，继续抓正文")
                }
                say("封面已下载：\(coverName)（\(byteText(d.count))）")
                if let server, !folder.isEmpty {
                    let picFolder = folder + "/图片"
                    say("当前目录：\(folder)")
                    var coverDone = false
                    // 封面不大，直接用内存字节写 SMB，不依赖本地文件句柄（FileHandle 在文件缺失时会报 POSIX 2）
                    if await SMBStore.shared.ensureFolder(server: server, password: password, path: picFolder) {
                        say("图片/ 目录已就绪：\(picFolder)")
                        do {
                            try await SMBStore.shared.writeOverwrite(server: server, password: password,
                                                                     data: d,
                                                                     to: picFolder + "/" + coverName)
                            coverDone = true
                            // 封面同时镜像到手机 备份/ 里：本地能秒开，也能在「文件」App 里看到
                            _ = CoverStore.shared.save(d, share: server.share,
                                                       path: picFolder + "/" + coverName)
                            say("✅ 封面已保存：图片/\(coverName)")
                            coverSavedPath = "\(folder)/图片/\(coverName)"
                            finishedNote = "封面已保存：当前目录/图片/\(coverName)"
                        } catch {
                            say("封面存到 图片/ 失败：\(errText(error))，改存当前目录")
                        }
                    } else {
                        say("图片/ 目录建不出来，封面改存当前目录")
                    }
                    // 兜底：图片/ 不行就直接放当前目录根下，别让封面白下
                    if !coverDone {
                        do {
                            try await SMBStore.shared.writeOverwrite(server: server, password: password,
                                                                     data: d,
                                                                     to: folder + "/" + coverName)
                            _ = CoverStore.shared.save(d, share: server.share, path: folder + "/" + coverName)
                            say("✅ 封面已保存：当前目录/\(coverName)")
                            coverSavedPath = "\(folder)/\(coverName)"
                            finishedNote = "封面已保存：当前目录/\(coverName)"
                        } catch {
                            say("封面最终没存上：\(errText(error))")
                        }
                    }
                } else {
                    say("封面已写进 ZIP：\(coverName)")
                }
            } else {
                say("封面下载失败，继续抓正文")
            }
        } else {
            say("没有解析到封面地址，跳过封面")
        }

        // 5. 逐章抓图
        var totalImages = 0
        for (ci, ch) in sorted.enumerated() {
            if Task.isCancelled { throw CrawlError.message("已取消") }
            let chapterName = ch.0.isEmpty ? "第\(ci + 1)話" : ch.0
            say("[\(ci + 1)/\(sorted.count)] \(chapterName)")
            FnCrashTrace.step("章 \(ci + 1) 开始")
            // 一章可能被站点拆成多组页（第1组 /read/3180.html，第2组 /read/3180-2.html…）：
            // 每组只放 40 张，只抓第一组会少一大半，所以按「同章分组」循环，直到没有下一组
            var pageURL = ch.1
            let chapterPath = Self.chapterPathPrefix(ch.1)
            var visitedPages: Set<String> = []
            var pageNo = 1
            var offset = 0
            var chapterOK = false
            while pageNo <= 60 {
                if Task.isCancelled { throw CrawlError.message("已取消") }
                if visitedPages.contains(pageURL.absoluteString) { break }
                visitedPages.insert(pageURL.absoluteString)
                if pageNo > 1 { say("  第 \(pageNo) 组：\(pageURL.path)") }
                do {
                    try await loadPage(pageURL, direct: cfg.directHTML)
                    FnCrashTrace.step("章 \(ci + 1) 第\(pageNo)组 页面已加载")
                } catch {
                    say("  章节页打不开：\(error.localizedDescription)")
                    break
                }
            var imgs = await listImages(cfg.image)
            if imgs.isEmpty {
                if pageNo == 1 {
                    say("  这章没抓到图片：检查「图片区块」定位代码")
                    break
                }
                // 分组页偶尔会拿到半截 HTML（空骨架/广告页），重新打开一次再取
                say("  第 \(pageNo) 组没读到图，重新打开一次")
                try? await Task.sleep(nanoseconds: 800_000_000)
                try? await loadPage(pageURL, direct: cfg.directHTML)
                imgs = await listImages(cfg.image)
            }
            if imgs.isEmpty {
                say("  第 \(pageNo) 组还是没有图，当成本章结束")
                break
            }
            chapterOK = true
            totalImages += imgs.count
            say("  共 \(imgs.count) 张")

            let jobs: [(URL, String)] = imgs.enumerated().compactMap { (i, it) in
                guard let s = it["s"] as? String, let u = Self.absURL(s, base: pageURL) else { return nil }
                // 多组页里 data-index 会从 1 重来，加上前面几组已抓的张数，名字才不会撞
                let idx = Int(it["i"] as? String ?? "") ?? (i + 1)
                // 先只给名字，扩展名等图片下回来按真实字节决定（存原格式，不再一律转 JPEG）
                let base = "\(rawTitle)_\(cleanName(chapterName, limit: 40))_\(offset + idx)"
                return (u, base)
            }

            // 每 6 张一批并发下载（网络部分在自己的线程，落盘回到主线程）
            for chunk in stride(from: 0, to: jobs.count, by: 6) {
                if Task.isCancelled { throw CrawlError.message("已取消") }
                let slice = Array(jobs[chunk..<min(chunk + 6, jobs.count)])
                let referer = pageURL.absoluteString
                var got: [(name: String, data: Data?, url: URL)] = []
                await withTaskGroup(of: (String, Data?, URL).self) { group in
                    for job in slice {
                        group.addTask {
                            let d = try? await Self.fetchData(job.0, referer: referer)
                            return (job.1, d, job.0)
                        }
                    }
                    for await r in group { got.append((r.0, r.1, r.2)) }
                }

                // 直接写进 ZIP；直连失败的再走网页 fetch；包里已有的跳过（闪退后续抓）
                for item in got {
                    if Task.isCancelled { throw CrawlError.message("已取消") }
                    // 扩展名还没定，先把可能的几种名字都查一遍（含旧版 .JPEG 命名，续抓不重下）
                    if Self.anyNameInZip(zip, base: item.name, url: item.url) {
                        okCount += 1
                        continue
                    }
                    var data: Data?
                    if let d = item.data, isImageData(d) { data = d }
                    if data == nil, let d = try? await fetchViaWeb(item.url, web: web), isImageData(d) {
                        data = d
                    }
                    guard let d = data else {
                        badCount += 1
                        continue
                    }
                    // 存原格式：字节是什么就给什么扩展名（webp 就 .webp，gif 还是 gif）
                    let name = item.name + "." + Self.imageExt(d, url: item.url)
                    do {
                        try zip.append(name: name, data: d)
                        okCount += 1
                    } catch {
                        badCount += 1
                        say("  写包失败 \(name)：\(error.localizedDescription)")
                    }
                }
                let done = min(chunk + 6, jobs.count)
                progress = ((Double(ci) + Double(done) / Double(max(1, jobs.count))) / Double(sorted.count)) * 0.5
                status = "[\(ci + 1)/\(sorted.count)] \(chapterName) · \(done)/\(jobs.count)"
                FnCrashTrace.step("章 \(ci + 1) 进度 \(done)/\(jobs.count)")
            }
                // 这一组抓完：找同章的下一组页（/read/3180-2.html 这类），有就接着抓，序号继续往后排
                offset += imgs.count
                if let next = await nextGroupURL(from: pageURL, chapterPath: chapterPath, visited: visitedPages) {
                    pageURL = next
                    pageNo += 1
                    continue
                }
                break
            }
            if !chapterOK { badCount += 1 }
            FnCrashTrace.step("章 \(ci + 1) 图片下完，准备回收 WebView")
            // 这一章的图下完，把网页容器整个拆掉重建：不清的话 29 章下来的图片会被 WebKit 一路缓存，
            // 收尾时内存爆掉就是「第 29 章完成瞬间闪退、什么都没有」
            await recycleWeb()
            // 每章封口一次：此刻磁盘上的 zip 是能被解压软件正常打开的，被杀也只少这一章
            try? zip.seal()
            say("  内存占用：\(Self.memText())，包内 \(zip.count) 个条目 / \(byteText(Int(zip.dataEnd)))")
        }

        say("图片下载完成：成功 \(okCount)，失败 \(badCount)")

        // 6. 收尾封口（没有“整包打包”这一步了：图片早就在包里）
        teardownWeb()
        URLCache.shared.removeAllCachedResponses()
        progress = 0.5
        do {
            try zip.seal()
        } catch {
            throw CrawlError.message("封口失败：\(error.localizedDescription)")
        }
        zip.close()
        let attrs = try? FileManager.default.attributesOfItem(atPath: zipURL.path)
        let zipSize = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        say("ZIP 已封口：\(rawTitle).zip（\(byteText(zipSize))，\(zip.count) 个条目）")

        // 7. 回传到 NAS 当前文件夹（手机本地不留备份）
        var uploaded = false
        if let server = server, !folder.isEmpty {
            do {
                say("上传 ZIP 到 \(folder)…（\(byteText(zipSize))）")
                _ = await SMBStore.shared.ensureFolder(server: server, password: password, path: folder)
                var upErr: Error?
                for round in 1...2 {
                    upErr = nil
                    do {
                        try await SMBStore.shared.uploadChunked(server: server, password: password,
                                                                from: zipURL,
                                                                to: folder + "/" + rawTitle + ".zip",
                                                                chunk: 512 * 1024,
                                                                progress: { done, total in
                                                                    Task { @MainActor in
                                                                        guard total > 0 else { return }
                                                                        let p = Double(done) / Double(total)
                                                                        self.status = "上传 ZIP \(Int(p * 100))%（\(self.byteText(Int(done)))/\(self.byteText(Int(total)))）"
                                                                        self.progress = 0.5 + p * 0.48
                                                                    }
                                                                })
                        upErr = nil
                        break
                    } catch {
                        upErr = error
                        say("上传第 \(round) 次失败（\(errText(error))），重试…")
                        _ = await SMBStore.shared.ensureFolder(server: server, password: password, path: folder)
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                    }
                }
                if let upErr { throw upErr }
                say("✅ ZIP 已保存：\(folder)/\(rawTitle).zip")
                uploaded = true
            } catch {
                say("上传失败：\(error.localizedDescription)")
            }
        }

        if uploaded {
            // 上传成功就把本地这个包删掉，不占手机空间
            try? FileManager.default.removeItem(at: base)
            let coverLine = coverSavedPath.map { "\n封面：\($0)" } ?? "\n封面：没存上"
            finishedNote = "完成：\(totalImages) 张图，\(sorted.count) 章\nZIP：\(folder)/\(rawTitle).zip\(coverLine)"
        } else {
            // 没连 NAS 或上传失败：包留在本地（不再复制一份），下次重跑同一条目会接着续抓
            finishedNote = "完成：\(totalImages) 张图，\(sorted.count) 章\n没传上 NAS，包在 App 文档/漫画爬取/ComicCrawl/\(rawTitle)/\(rawTitle).zip"
        }
        progress = 1
        say(finishedNote)
        onFinish()
    }

    // MARK: 网页

    private func ensureWeb() -> WKWebView? {
        if let web { return web }
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        // 无痕数据存储：图片和网页缓存不落盘、也不在进程里长期驻留
        cfg.websiteDataStore = .nonPersistent()
        // 平板上有站点按「桌面版」给页面直接白屏，强制走手机版排版
        cfg.defaultWebpagePreferences.preferredContentMode = .mobile
        // 爬取页同样掐掉广告/劫持域名，少下几十张垃圾图，也省内存
        FnAdBlock.attach(to: cfg)
        let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: cfg)
        w.navigationDelegate = self
        w.customUserAgent = Self.ua
        // 挂到窗口上看不见的位置：不上屏的 WKWebView 容易被系统降频，JS 会卡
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

    /// 每章读完把网页容器整个拆掉重建：光清空内容不够，WebKit 内部还攥着这章的图和缓存，
    /// 一章约一百多张图攒十几章，进程内存就被顶到系统强杀（表现就是「突然闪退」）。
    private func recycleWeb() async {
        teardownWeb()
        _ = ensureWeb()
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    /// 当前进程内存占用，写进日志好判断是不是内存被顶爆
    nonisolated static func memText() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return "?" }
        return "\(Int(Double(info.phys_footprint) / 1024 / 1024))MB"
    }

    /// 每章读完把网页内容清空，别让 WebKit 一直攒图片
    private func blankWeb() async {
        guard let web else { return }
        web.stopLoading()
        web.loadHTMLString("<html><head><meta name=\"viewport\" content=\"width=device-width\"></head><body></body></html>",
                           baseURL: nil)
        URLCache.shared.removeAllCachedResponses()
        try? await Task.sleep(nanoseconds: 250_000_000)
    }

    /// 收尾打包前彻底拆掉网页容器，把内存还给系统
    private func teardownWeb() {
        guard let web else { return }
        web.stopLoading()
        web.navigationDelegate = nil
        web.removeFromSuperview()
        web.loadHTMLString("<html><body></body></html>", baseURL: nil)
        self.web = nil
        waiter = nil
        URLCache.shared.removeAllCachedResponses()
    }

    /// 打开网页：先正常导航（脚本型站点最完整）；导航失败/超时就退回「直接抓 HTML 再灌进网页容器」。
    /// 很多韩漫站对 App 内的 WKWebView 导航会卡在挑战页或重定向，但它的正文 HTML 是服务端直出的，
    /// 用 URLSession 抓一份、loadHTMLString 灌进去，querySelector 一样能用。
    private func loadPage(_ url: URL, direct: Bool = false) async throws {
        // 预设里开了「直接 HTML 直读」就直接抓 HTML，不再白等导航超时
        if direct {
            say("  直接 HTML 直读（已开启）")
            do {
                let html = try await Self.fetchHTML(url)
                try await loadHTML(html, base: url)
                say("  已用 HTML 直读方式打开")
                return
            } catch {
                say("  HTML 直读没成功（\(error.localizedDescription)），改走网页导航")
            }
        }
        do {
            try await navigate(url)
            // 页面确实有内容才继续
            let len = (try? await runJS("(document.body&&document.body.innerText?document.body.innerText.length:0)")) as? NSNumber
            if (len?.intValue ?? 0) > 200 { return }
        } catch {
            say("  正常加载没成功（\(error.localizedDescription)），改抓 HTML")
        }
        let html = try await Self.fetchHTML(url)
        try await loadHTML(html, base: url)
        say("  已用 HTML 直读方式打开")
    }

    private func navigate(_ url: URL) async throws {
        guard let web = ensureWeb() else { throw CrawlError.message("网页容器创建失败") }
        for cand in Self.candidateURLs(url) {
            for attempt in 1...2 {
                do {
                    try await navigateOnce(web, url: cand)
                } catch {
                    let msg = error.localizedDescription
                    say("  \(cand.scheme ?? "") 打开失败：\(msg)")
                    // TLS / ATS 这类错误换一次也不会好，直接跳出重试，交给「抓 HTML 直读」
                    if msg.contains("安全连接") || msg.contains("App Transport") || msg.contains("-999") {
                        break
                    }
                    continue
                }
                try? await Task.sleep(nanoseconds: 800_000_000)
                let len = (try? await runJS("(document.body&&document.body.innerText?document.body.innerText.length:0)")) as? NSNumber
                if (len?.intValue ?? 0) > 200 { return }
                if attempt == 1 { say("  页面像是空的，重试一次…") }
            }
            if cand.scheme == "https" { say("  换成 http 再试一次…") }
        }
        throw CrawlError.message("页面加载超时：\(url.host ?? "")")
    }

    private func navigateOnce(_ web: WKWebView, url: URL) async throws {
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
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
                w.resume(throwing: CrawlError.message("页面加载超时：\(url.host ?? "")"))
                self.web?.stopLoading()
            }
        }
    }

    private func loadHTML(_ html: String, base: URL) async throws {
        guard let web = ensureWeb() else { throw CrawlError.message("网页容器创建失败") }
        let token = UUID()
        timeoutToken = token
        // 关键：把 <img> 里的 src 改名成 fn-src，网页容器就不会真去下载/渲染这 100 多张图。
        // 之前每章灌进 113 张原图，WebKit 全解码进内存，十几章就被系统因内存爆掉直接杀进程（闪退）。
        let safe = Self.stripImageSrc(html)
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

    /// 把 <img> 标签里的 src / srcset 改名成 fn-src / fn-srcset：
    /// 网页容器就不会去拉这些图（省内存、省流量、也省一遍重复下载），
    /// 而定位脚本把 fn-src 当作 src 的备选，照样能读出图片地址。
    nonisolated static func stripImageSrc(_ html: String) -> String {
        guard let re = try? NSRegularExpression(pattern: "<img[^>]*>", options: [.caseInsensitive]) else { return html }
        let ns = html as NSString
        var out = ""
        out.reserveCapacity(html.count)
        var last = 0
        re.enumerateMatches(in: html, options: [], range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let m else { return }
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            var tag = ns.substring(with: m.range)
            for attr in ["src", "srcset"] {
                for sep in [" ", "\t", "\n", "\r"] {
                    tag = tag.replacingOccurrences(of: "\(sep)\(attr)=", with: "\(sep)fn-\(attr)=")
                    tag = tag.replacingOccurrences(of: "\(sep)\(attr) =", with: "\(sep)fn-\(attr)=")
                }
            }
            out += tag
            last = m.range.location + m.range.length
        }
        if last < ns.length { out += ns.substring(from: last) }
        return out
    }

    nonisolated static func fetchHTML(_ url: URL) async throws -> String {        var lastErr: Error?
        for (cand, session) in candidateRequests(url) {
            do {
                var req = URLRequest(url: cand)
                req.timeoutInterval = 30
                req.setValue(ua, forHTTPHeaderField: "User-Agent")
                req.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                             forHTTPHeaderField: "Accept")
                req.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
                let (data, resp) = try await session.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200, data.count > 512 else {
                    throw CrawlError.message("HTTP \(code)")
                }
                if let s = String(data: data, encoding: .utf8) { return s }
                if let s = String(data: data, encoding: .isoLatin1) { return s }
                throw CrawlError.message("HTML 解码失败")
            } catch {
                lastErr = error
            }
        }
        throw CrawlError.message("抓 HTML 失败：\(lastErr?.localizedDescription ?? "未知")")
    }

    /// https 握手被拒（TLS 错误）时自动换 http 再试一次；反过来也一样。
    /// 再不行就用「放行证书」的会话再试 —— 不少小站证书链不全，桌面浏览器点了继续能看，iOS 直接拒。
    nonisolated static func candidateURLs(_ url: URL) -> [URL] {
        var list = [url]
        if var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            c.scheme = (url.scheme == "https") ? "http" : "https"
            if let alt = c.url, alt != url { list.append(alt) }
        }
        return list
    }

    nonisolated static func candidateRequests(_ url: URL) -> [(URL, URLSession)] {
        var out: [(URL, URLSession)] = []
        for u in candidateURLs(url) {
            out.append((u, URLSession.shared))
            out.append((u, fnTrustSession))
        }
        return out
    }

    nonisolated static let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    /// 把页面里的相对地址（/uploads/xx.webp、//host/xx、xx.webp）拼成绝对地址。
    /// 这一步不能省：URL(string: "/uploads/x.webp") 出来的是「没有域名」的 URL，
    /// 请求时会被系统翻成「未能找到使用指定主机名的服务器」，整章图片就全成了 0 张。
    nonisolated static func absURL(_ raw: String, base: URL?) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        s = s.replacingOccurrences(of: "&amp;", with: "&")
        if s.hasPrefix("//") {
            return URL(string: (base?.scheme ?? "https") + ":" + s)
        }
        let low = s.lowercased()
        if low.hasPrefix("http://") || low.hasPrefix("https://") { return URL(string: s) }
        if low.hasPrefix("data:") { return nil }   // 内联占位图，别当图去下
        guard let base else { return URL(string: s) }
        return URL(string: s, relativeTo: base)?.absoluteURL
    }

    /// /read/3180.html → /read/3180：用来判断「这一页和下一组页是不是同一章」
    nonisolated static func chapterPathPrefix(_ u: URL) -> String {
        var p = u.path
        if let dot = p.range(of: ".", options: .backwards), dot.lowerBound > p.startIndex {
            let ext = p[dot.upperBound...].lowercased()
            if ["html", "htm", "php", "shtml"].contains(ext) { p = String(p[..<dot.lowerBound]) }
        }
        return p
    }

    private func runJS(_ script: String) async throws -> Any? {
        guard let web = ensureWeb() else { throw CrawlError.message("网页容器创建失败") }
        return try await web.evaluateJavaScript(script)
    }

    private func finishLoad(_ error: Error?) {
        guard let w = waiter else { return }
        waiter = nil
        timeoutToken = nil
        if let error { w.resume(throwing: error) } else { w.resume() }
    }

    // MARK: 下载

    /// 直连取图（不带任何 UI 状态，可以在任意线程跑）；https 握手失败会自动换 http
    nonisolated static func fetchData(_ url: URL, referer: String) async throws -> Data {
        var lastErr: Error?
        for (cand, session) in candidateRequests(url) {
            do {
                var req = URLRequest(url: cand)
                req.timeoutInterval = 40
                req.setValue(ua, forHTTPHeaderField: "User-Agent")
                req.setValue(referer, forHTTPHeaderField: "Referer")
                req.setValue("image/avif,image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
                let (data, resp) = try await session.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200, data.count > 512, looksLikeImage(data) else {
                    throw CrawlError.message("HTTP \(code)，\(data.count) B")
                }
                return data
            } catch {
                lastErr = error
            }
        }
        throw CrawlError.message(lastErr?.localizedDescription ?? "取图失败")
    }

    private func fetchViaWeb(_ url: URL, web: WKWebView?) async throws -> Data {
        guard let web else { throw CrawlError.message("没有网页容器") }
        let js = """
        (function(){return new Promise(function(res,rej){
          fetch(\(jsString(url.absoluteString)),{credentials:'include'}).then(function(r){return r.blob()})
          .then(function(b){var fr=new FileReader();fr.onload=function(){res(fr.result)};fr.onerror=function(){rej('read')};fr.readAsDataURL(b)})
          .catch(function(e){rej(String(e))});
        });})()
        """
        let v = try await web.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page)
        guard let s = v as? String, let range = s.range(of: "base64,") else {
            throw CrawlError.message("网页里取图失败")
        }
        let b64 = String(s[range.upperBound...])
        guard let d = Data(base64Encoded: b64) else { throw CrawlError.message("图片解码失败") }
        return d
    }

    /// 从当前页面里把「图片区块」下的图片地址全部读出来（src / data-src / 直读改名的 fn-src 都认）
    private func listImages(_ imageSelector: String) async -> [[String: Any]] {
        let script = """
        (function(){var a=[];document.querySelectorAll(\(jsString(imageSelector))).forEach(function(e,i){
          var s=e.getAttribute('data-src')||e.getAttribute('data-original')||e.getAttribute('data-lazy-src')||e.getAttribute('fn-src')||e.getAttribute('src')||'';
          if(!s) return;
          var idx=e.getAttribute('data-index');
          if(idx===null||idx==='') idx=String(i);
          a.push({s:s,i:String(idx),alt:(e.getAttribute('alt')||'').trim()});
        });return JSON.stringify(a);})()
        """
        return (try? await runJS(script)).flatMap { $0 as? String }
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [[String: Any]] ?? []
    }

    /// 同一章被站点拆成多组页时，从当前页找「下一组」链接。
    /// 只认同域名、且路径是同章前缀的（/read/3180 → /read/3180-2.html），不会误跳到下一章；
    /// 页码条里同时列着「上一组」的地址，所以必须跳过已经抓过的页，否则会在第 2 组就回头、直接结束
    private func nextGroupURL(from page: URL, chapterPath: String, visited: Set<String>) async -> URL? {
        let script = """
        (function(){var out=[];
        try{document.querySelectorAll('.img-page-numbers a, .img-page-btn-next, .img-page-nav a, .page-next').forEach(function(e){
          var h=e.getAttribute('href')||''; if(h) out.push(e.href||h);
        });}catch(_){}
        return JSON.stringify(out);})()
        """
        guard let s = try? await runJS(script) as? String,
              let d = s.data(using: .utf8),
              let list = (try? JSONSerialization.jsonObject(with: d)) as? [String] else { return nil }
        for raw in list {
            guard let u = Self.absURL(raw, base: page) else { continue }
            guard (u.host ?? "").lowercased() == (page.host ?? "").lowercased() else { continue }
            let p = u.path
            guard p != page.path, p.hasPrefix(chapterPath) else { continue }
            // 前缀后面紧跟数字说明是另一章（3180 vs 31801），跳过
            if let first = p.dropFirst(chapterPath.count).first, first.isNumber { continue }
            guard !visited.contains(u.absoluteString) else { continue }
            return u
        }
        return nil
    }

    nonisolated static func looksLikeImage(_ d: Data) -> Bool {
        guard d.count >= 4 else { return false }
        let b = [UInt8](d.prefix(4))
        if b[0] == 0xFF, b[1] == 0xD8 { return true }                    // jpg
        if b[0] == 0x89, b[1] == 0x50 { return true }                    // png
        if b[0] == 0x47, b[1] == 0x49 { return true }                    // gif
        if b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46 { return true } // webp
        return false
    }

    private func isImageData(_ d: Data) -> Bool { Self.looksLikeImage(d) }

    /// 按字节头判断真实图片格式，返回小写扩展名（不带头点）。
    /// 源站给什么就存什么：不看 URL 后缀，避免「webp 的字节名叫 .JPEG」这种名实不符。
    nonisolated static func imageExt(_ d: Data, url: URL? = nil) -> String {
        if d.count >= 3 {
            let b = [UInt8](d.prefix(4))
            if b[0] == 0xFF, b[1] == 0xD8, b[2] == 0xFF { return "jpeg" }
            if b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E, b[3] == 0x47 { return "png" }
            if b[0] == 0x47, b[1] == 0x49, b[2] == 0x46 { return "gif" }
            if b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46 {
                // RIFF....WEBP
                if d.count >= 12, String(data: d.subdata(in: 8..<12), encoding: .ascii)?.uppercased() == "WEBP" {
                    return "webp"
                }
                return "webp"
            }
            if b[0] == 0x42, b[1] == 0x4D { return "bmp" }
            if b[0] == 0x00, b[1] == 0x00, b[2] == 0x01, b[3] == 0x00 { return "ico" }
        }
        // 兜底：URL 后缀，只认这几种，其他一律当 jpg
        let e = url?.pathExtension.lowercased() ?? ""
        if e == "webp" || e == "png" || e == "gif" || e == "jpeg" { return e }
        if e == "jpg" { return "jpeg" }
        return "jpeg"
    }

    /// 扩展名还没确定时，把可能的几种名字都查一遍：
    /// 兼容旧版「一律 .JPEG」的包，续抓时不会因为改名而重下整本
    nonisolated static func anyNameInZip(_ zip: FnZipWriter, base: String, url: URL?) -> Bool {
        if zip.contains(base + ".JPEG") { return true }
        let guess = url?.pathExtension.lowercased() ?? ""
        if !guess.isEmpty, zip.contains(base + "." + guess) { return true }
        for e in ["webp", "jpeg", "jpg", "png", "gif"] where zip.contains(base + "." + e) {
            return true
        }
        return false
    }

    // MARK: 小工具

    private func jsString(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
        let arr = String(data: data, encoding: .utf8) ?? "[\"\"]"
        return String(arr.dropFirst().dropLast())
    }

    /// 每一步都往 App 文档/漫画爬取/运行日志.txt 追一行：万一中途闪退，日志还在，能看出停在哪一步
    nonisolated static func appendLogFile(_ line: String) {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let dir = docs.appendingPathComponent("漫画爬取", isDirectory: true)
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
        if let attrs = try? fm.attributesOfItem(atPath: f.path),
           let sz = attrs[.size] as? NSNumber, sz.intValue > 262144,
           let t = try? String(contentsOf: f, encoding: .utf8) {
            try? String(t.suffix(130000)).write(to: f, atomically: true, encoding: .utf8)
        }
    }

    /// 把错误打成「描述 [domain code]」，报错时能判断是路径不存在还是权限问题
    private func errText(_ e: Error) -> String {
        let n = e as NSError
        return "\(n.localizedDescription) [\(n.domain) \(n.code)]"
    }

    private func sanitize(_ s: String) -> String {
        cleanName(s, limit: 200)
    }

    /// 文件名清洗：\ / : * ? " < > | 以及各种全角写法、控制字符全部剔掉，
    /// 结尾的点和空格也去掉（SMB/iOS 存盘都会因为这些符号失败）
    private func cleanName(_ s: String, limit: Int = 80) -> String {
        let forbidden = Set<Character>("/\\:*?\"<>|／＼：＊？“”‘’＜＞｜\n\r\t\u{0000}\u{0001}\u{0002}")
        var out = String(s.filter { !forbidden.contains($0) })
        out = out.replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while out.hasSuffix(".") || out.hasSuffix(" ") {
            out.removeLast()
        }
        if out.count > limit { out = String(out.prefix(limit)) }
        return out
    }

    private func chapterNumber(_ s: String) -> Int? {
        let digits = s.filter { $0.isNumber }
        return Int(digits)
    }

    /// 中间文件放 App 文档/漫画爬取/ComicCrawl/<书名>：只有正在爬的那一本，
    /// 上传成功立刻删。放 Documents（不用 tmp）是因为 tmp 会被系统随时清掉，闪退后就续不上了。
    private func localBase(title: String) -> URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("漫画爬取", isDirectory: true)
            .appendingPathComponent("ComicCrawl", isDirectory: true)
            .appendingPathComponent(sanitize(title), isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func byteText(_ n: Int) -> String {
        if n > 1024 * 1024 { return String(format: "%.1f MB", Double(n) / 1048576) }
        return "\(max(1, n / 1024)) KB"
    }
}

extension ComicPageCrawler: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in self.finishLoad(nil) }
    }
    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finishLoad(error) }
    }
    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finishLoad(error) }
    }
}

// MARK: - ZIP 打包（store，不压缩；边读边写，不占内存）

enum FnZipStore {
    static let crcTable: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) == 1 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1) }
            t[i] = c
        }
        return t
    }()

    /// folder 里的这些文件（相对名）打进 zip
    static func write(folder: URL, files: [String], to out: URL) throws {
        FileManager.default.createFile(atPath: out.path, contents: nil)
        let fh = try FileHandle(forWritingTo: out)
        defer { try? fh.close() }

        var central: [Data] = []
        var offset: UInt32 = 0
        let dos = dosStamp(Date())

        for name in files {
            let src = folder.appendingPathComponent(name)
            guard let size = (try? FileManager.default.attributesOfItem(atPath: src.path)[.size] as? NSNumber)?.uint32Value else { continue }
            let nameData = Data(name.utf8)
            let localOffset = offset

            var local = Data()
            local.append(u32: 0x04034b50)
            local.append(u16: 20)            // version
            local.append(u16: 0x0808)        // utf8 + data descriptor
            local.append(u16: 0)             // store
            local.append(u16: dos.time)
            local.append(u16: dos.date)
            local.append(u32: 0)             // crc（写在数据后面）
            local.append(u32: 0)
            local.append(u32: 0)
            local.append(u16: UInt16(nameData.count))
            local.append(u16: 0)
            local.append(nameData)
            try fh.write(contentsOf: local)
            offset += UInt32(local.count)

            // 流式复制文件内容 + 算 CRC（每 512KB 一个自动释放池，峰值内存压住）
            var crc: UInt32 = 0xFFFFFFFF
            let inFh = try FileHandle(forReadingFrom: src)
            while true {
                var done = false
                try autoreleasepool {
                    let chunk = try inFh.read(upToCount: 512 * 1024) ?? Data()
                    if chunk.isEmpty { done = true; return }
                    chunk.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                        var c = crc
                        for byte in buf {
                            c = Self.crcTable[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8)
                        }
                        crc = c
                    }
                    try fh.write(contentsOf: chunk)
                    offset += UInt32(chunk.count)
                }
                if done { break }
            }
            try? inFh.close()
            let finalCRC = crc ^ 0xFFFFFFFF

            var desc = Data()
            desc.append(u32: 0x08074b50)
            desc.append(u32: finalCRC)
            desc.append(u32: size)
            desc.append(u32: size)
            try fh.write(contentsOf: desc)
            offset += UInt32(desc.count)

            var cd = Data()
            cd.append(u32: 0x02014b50)
            cd.append(u16: 20)
            cd.append(u16: 20)
            cd.append(u16: 0x0808)
            cd.append(u16: 0)
            cd.append(u16: dos.time)
            cd.append(u16: dos.date)
            cd.append(u32: finalCRC)
            cd.append(u32: size)
            cd.append(u32: size)
            cd.append(u16: UInt16(nameData.count))
            cd.append(u16: 0)
            cd.append(u16: 0)
            cd.append(u16: 0)
            cd.append(u16: 0)
            cd.append(u32: 0)
            cd.append(u32: localOffset)
            cd.append(nameData)
            central.append(cd)
        }

        let cdOffset = offset
        for cd in central {
            try fh.write(contentsOf: cd)
            offset += UInt32(cd.count)
        }
        var end = Data()
        end.append(u32: 0x06054b50)
        end.append(u16: 0)
        end.append(u16: 0)
        end.append(u16: UInt16(central.count))
        end.append(u16: UInt16(central.count))
        end.append(u32: offset - cdOffset)
        end.append(u32: cdOffset)
        end.append(u16: 0)
        try fh.write(contentsOf: end)
    }

    /// ZIP 里的 DOS 时间戳：所有分量先夹到合法区间，再做位运算。
    /// （旧版直接 UInt16(位运算结果)，Calendar 给出的分量只要偏出范围，UInt16 转换就会触发 Swift 运行时陷阱、进程当场崩）
    private static func dosStamp(_ d: Date) -> (time: UInt16, date: UInt16) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
        let yr = min(127, max(0, (c.year ?? 2026) - 1980))
        let mo = min(12, max(1, c.month ?? 1))
        let da = min(31, max(1, c.day ?? 1))
        let hh = min(23, max(0, c.hour ?? 0))
        let mm = min(59, max(0, c.minute ?? 0))
        let ss = min(59, max(0, c.second ?? 0))
        let time = UInt16(truncatingIfNeeded: (hh << 11) | (mm << 5) | (ss >> 1))
        let date = UInt16(truncatingIfNeeded: (yr << 9) | (mo << 5) | da)
        return (time, date)
    }
}

// MARK: - 边下边写的 ZIP（可追加 / 可封口 / 可续抓）

/// store（不压缩）的可追加 ZIP 写入器。
/// 图片一下完就 append 进包，不再等全部章节下完再整包打包；
/// 每章结束 seal() 把中央目录重写一遍 —— 所以任何时刻进程被杀，磁盘上的 zip 都是能打开的完整包。
final class FnZipWriter {
    struct Entry {
        let name: String
        let crc: UInt32
        let size: UInt32
        let offset: UInt32
    }

    private let fh: FileHandle
    private(set) var entries: [Entry] = []
    /// 已入包的名字索引：续抓时每张图都要查一次，线性扫 2000 多条太慢
    private(set) var names: Set<String> = []
    /// 正文写到的位置 = 中央目录该写的起点
    private(set) var dataEnd: UInt32 = 0
    private let dos: (time: UInt16, date: UInt16)

    private init(fh: FileHandle) {
        self.fh = fh
        let stamp = FnZipWriter.dosStamp(Date())
        self.dos = stamp
        FnCrashTrace.step("create 4b: 时间戳 \(stamp.time)/\(stamp.date)")
    }

    var count: Int { entries.count }
    func contains(_ name: String) -> Bool { names.contains(name) }

    static func create(at url: URL) throws -> FnZipWriter {
        FnCrashTrace.step("create 1: createFile 开始")
        let made = FileManager.default.createFile(atPath: url.path, contents: nil)
        FnCrashTrace.step("create 2: createFile=\(made)")
        let fh = try FileHandle(forUpdating: url)
        FnCrashTrace.step("create 3: 句柄已打开")
        let w = FnZipWriter(fh: fh)
        FnCrashTrace.step("create 4: 对象已建好")
        return w
    }

    /// 有旧包就续上（旧包坏了就重建），没有就新建
    static func openOrCreate(at url: URL) throws -> FnZipWriter {
        if FileManager.default.fileExists(atPath: url.path) {
            if let w = try? resume(at: url) { return w }
            try? FileManager.default.removeItem(at: url)
        }
        return try create(at: url)
    }

    /// 从已有的包恢复：读中央目录 → 截掉旧目录和“写到一半的残渣” → 从缺口继续追加
    static func resume(at url: URL) throws -> FnZipWriter {
        let fh = try FileHandle(forUpdating: url)
        let size = Int(try fh.seekToEnd())
        guard size > 22 else {
            try? fh.close()
            throw CrawlError.message("已有 zip 是空包")
        }
        let tailLen = min(size, 66_000)
        try fh.seek(toOffset: UInt64(size - tailLen))
        let tail = (try fh.read(upToCount: tailLen)) ?? Data()
        guard let eocd = findEOCD(tail) else {
            try? fh.close()
            throw CrawlError.message("已有 zip 没有有效目录（上次没封口）")
        }
        let cdOffset = Int(eocd.cdOffset)
        let cdSize = Int(eocd.cdSize)
        // 目录必须落在文件范围内、大小合理：否则宁可当坏包重建，也不能去读几百 MB（那会直接被系统杀掉）
        guard cdOffset > 0, cdSize > 0, cdSize <= 16 * 1024 * 1024, cdOffset + cdSize <= size else {
            try? fh.close()
            throw CrawlError.message("已有 zip 目录越界")
        }
        try fh.seek(toOffset: UInt64(cdOffset))
        let cd = (try fh.read(upToCount: cdSize)) ?? Data()
        guard cd.count == cdSize else {
            try? fh.close()
            throw CrawlError.message("已有 zip 目录读不全")
        }
        let list = parseCentral(cd)
        guard list.count == eocd.count else {
            try? fh.close()
            throw CrawlError.message("已有 zip 目录解析不对（\(list.count)/\(eocd.count)）")
        }
        let w = FnZipWriter(fh: fh)
        w.entries = list
        w.names = Set(list.map { $0.name })
        // 目录之后的数据（旧目录、写到一半的条目）全部截掉，保证接下来写的是干净正文
        try fh.truncate(atOffset: UInt64(cdOffset))
        w.dataEnd = UInt32(cdOffset)
        return w
    }

    /// 追加一个条目；同名已存在就跳过（续抓时用）
    @discardableResult
    func append(name: String, data: Data) throws -> Bool {
        if contains(name) { return false }
        guard data.count <= Int(UInt32.max) else { throw CrawlError.message("单张图超过 4GB") }
        let nameData = Data(name.utf8)
        let crc = FnZipWriter.crc32(data)
        let offset = dataEnd

        var local = Data()
        local.append(u32: 0x04034b50)
        local.append(u16: 20)            // version
        local.append(u16: 0x0800)        // 只标 utf-8，不用 data descriptor（兼容性最好）
        local.append(u16: 0)             // store
        local.append(u16: dos.time)
        local.append(u16: dos.date)
        local.append(u32: 0)             // crc，写完再回填
        local.append(u32: 0)             // 大小，写完再回填
        local.append(u32: 0)
        local.append(u16: UInt16(nameData.count))
        local.append(u16: 0)
        local.append(nameData)

        try fh.seek(toOffset: UInt64(offset))
        try fh.write(contentsOf: local)
        try fh.write(contentsOf: data)

        // 回填 crc 和压缩/原始大小，做成一个最普通的 zip 条目（解压库全都认）
        var patch = Data()
        patch.append(u32: crc)
        patch.append(u32: UInt32(data.count))
        patch.append(u32: UInt32(data.count))
        try fh.seek(toOffset: UInt64(offset + 14))
        try fh.write(contentsOf: patch)

        dataEnd = offset + UInt32(local.count) + UInt32(data.count)
        entries.append(Entry(name: name, crc: crc, size: UInt32(data.count), offset: offset))
        names.insert(name)
        return true
    }

    /// 封口：把中央目录 + EOCD 重写在正文之后，此刻文件就是一个能被解压软件打开的有效 zip
    func seal() throws {
        var cd = Data()
        for e in entries {
            let nameData = Data(e.name.utf8)
            cd.append(u32: 0x02014b50)
            cd.append(u16: 20)           // version made by
            cd.append(u16: 20)           // version needed
            cd.append(u16: 0x0800)
            cd.append(u16: 0)
            cd.append(u16: dos.time)
            cd.append(u16: dos.date)
            cd.append(u32: e.crc)
            cd.append(u32: e.size)
            cd.append(u32: e.size)
            cd.append(u16: UInt16(nameData.count))
            cd.append(u16: 0)            // extra
            cd.append(u16: 0)            // comment
            cd.append(u16: 0)            // disk
            cd.append(u16: 0)            // internal attr
            cd.append(u32: 0)            // external attr
            cd.append(u32: e.offset)
            cd.append(nameData)
        }
        var end = Data()
        end.append(u32: 0x06054b50)
        end.append(u16: 0)
        end.append(u16: 0)
        end.append(u16: UInt16(min(entries.count, 65535)))
        end.append(u16: UInt16(min(entries.count, 65535)))
        end.append(u32: UInt32(cd.count))
        end.append(u32: dataEnd)
        end.append(u16: 0)
        try fh.seek(toOffset: UInt64(dataEnd))
        try fh.write(contentsOf: cd)
        try fh.write(contentsOf: end)
        // 立刻刷到磁盘：闪退/被杀时保证这一章的数据真的落地
        try? fh.synchronize()
    }

    func close() {
        try? seal()
        try? fh.close()
    }

    // MARK: 解析

    private static func findEOCD(_ tail: Data) -> (cdSize: UInt32, cdOffset: UInt32, count: Int)? {
        guard tail.count > 22 else { return nil }
        var i = tail.count - 22
        while i >= 0 {
            if tail.u32(at: i) == 0x06054b50 {
                let commentLen = Int(tail.u16(at: i + 20))
                let count = Int(tail.u16(at: i + 10))
                let cdSize = tail.u32(at: i + 12)
                let cdOffset = tail.u32(at: i + 16)
                // 只做粗筛：单卷、有条目、目录大小合理。真假再靠"解析出来的条目数是否对得上"确认，
                // 因为图片数据里也可能偶然出现 0x06054b50，旧代码就把它当目录去读几百 MB，被系统杀掉
                if i + 22 + commentLen <= tail.count, count > 0,
                   cdSize > 0, cdSize <= 16 * 1024 * 1024,
                   tail.u16(at: i + 4) == 0, tail.u16(at: i + 6) == 0,
                   tail.u16(at: i + 8) == UInt16(count) {
                    return (cdSize, cdOffset, count)
                }
            }
            i -= 1
        }
        return nil
    }

    private static func parseCentral(_ cd: Data) -> [Entry] {
        var list: [Entry] = []
        var i = 0
        while i + 46 <= cd.count, cd.u32(at: i) == 0x02014b50 {
            let crc = cd.u32(at: i + 16)
            let size = cd.u32(at: i + 24)
            let nameLen = Int(cd.u16(at: i + 28))
            let extraLen = Int(cd.u16(at: i + 30))
            let commentLen = Int(cd.u16(at: i + 32))
            let localOffset = cd.u32(at: i + 42)
            let nameStart = i + 46
            guard nameStart + nameLen <= cd.count else { break }
            let name = String(data: cd.subdata(in: nameStart..<(nameStart + nameLen)), encoding: .utf8) ?? ""
            if !name.isEmpty {
                list.append(Entry(name: name, crc: crc, size: size, offset: localOffset))
            }
            i = nameStart + nameLen + extraLen + commentLen
        }
        return list
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFFFFFF
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            for byte in buf {
                c = FnZipStore.crcTable[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8)
            }
        }
        return c ^ 0xFFFFFFFF
    }

    /// ZIP 里的 DOS 时间戳：所有分量先夹到合法区间，再做位运算。
    /// （旧版直接 UInt16(位运算结果)，Calendar 给出的分量只要偏出范围，UInt16 转换就会触发 Swift 运行时陷阱、进程当场崩）
    private static func dosStamp(_ d: Date) -> (time: UInt16, date: UInt16) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
        let yr = min(127, max(0, (c.year ?? 2026) - 1980))
        let mo = min(12, max(1, c.month ?? 1))
        let da = min(31, max(1, c.day ?? 1))
        let hh = min(23, max(0, c.hour ?? 0))
        let mm = min(59, max(0, c.minute ?? 0))
        let ss = min(59, max(0, c.second ?? 0))
        let time = UInt16(truncatingIfNeeded: (hh << 11) | (mm << 5) | (ss >> 1))
        let date = UInt16(truncatingIfNeeded: (yr << 9) | (mo << 5) | da)
        return (time, date)
    }
}

private extension Data {
    func u16(at i: Int) -> UInt16 {
        guard i >= 0, i + 2 <= count else { return 0 }
        let a = self[index(startIndex, offsetBy: i)]
        let b = self[index(startIndex, offsetBy: i + 1)]
        return UInt16(a) | (UInt16(b) << 8)
    }
    func u32(at i: Int) -> UInt32 {
        guard i >= 0, i + 4 <= count else { return 0 }
        let a = self[index(startIndex, offsetBy: i)]
        let b = self[index(startIndex, offsetBy: i + 1)]
        let c = self[index(startIndex, offsetBy: i + 2)]
        let d = self[index(startIndex, offsetBy: i + 3)]
        return UInt32(a) | (UInt32(b) << 8) | (UInt32(c) << 16) | (UInt32(d) << 24)
    }
}

private extension Data {
    mutating func append(u16 v: UInt16) {
        append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)])
    }
    mutating func append(u32 v: UInt32) {
        append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF),
                            UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
    }
}

// MARK: - 界面

/// 一组定位代码的预设：站点名 + 五个选择器，可存多组、随时改名套用
struct CrawlPreset: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String = ""
    var page: String = ""
    var close: String = ""
    var cover: String = ""
    var title: String = ""
    var chapter: String = ""
    var image: String = ""
    /// true = 跳过 WKWebView 导航，直接用 URLSession 抓 HTML 灌进网页容器（快，但只对服务端直出 HTML 的站有效）
    var directHTML: Bool = false
    /// 广告定位所属的网站（「添加链接」打开的就是这个地址）
    var adSite: String = ""
    /// 这个网站的广告定位代码，一条一行
    var ads: String = ""

    init() {}

    private enum CodingKeys: String, CodingKey {
        case id, name, page, close, cover, title, chapter, image, directHTML, adSite, ads
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        page = (try? c.decodeIfPresent(String.self, forKey: .page)) ?? ""
        close = (try? c.decodeIfPresent(String.self, forKey: .close)) ?? ""
        cover = (try? c.decodeIfPresent(String.self, forKey: .cover)) ?? ""
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        chapter = (try? c.decodeIfPresent(String.self, forKey: .chapter)) ?? ""
        image = (try? c.decodeIfPresent(String.self, forKey: .image)) ?? ""
        // 老版本存的预设没有这个字段，解不出来就给 false，别让整组预设解码失败
        directHTML = (try? c.decodeIfPresent(Bool.self, forKey: .directHTML)) ?? false
        // 同理：老预设没有广告定位，解不出来就留空
        adSite = (try? c.decodeIfPresent(String.self, forKey: .adSite)) ?? ""
        ads = (try? c.decodeIfPresent(String.self, forKey: .ads)) ?? ""
    }
}

/// 面板里的一条「广告定位」输入框
struct CrawlAdField: Identifiable, Equatable {
    let id = UUID()
    var text: String = ""
}

enum CrawlAdDefaults {
    /// 首次打开时预置的常用广告位（精选3D彩漫首页实测有效：悬浮按钮组、顶部横幅、
    /// 底部广告位、友链整块，以及那层「透明度 0.01 的触摸陷阱方块」）
    static let selectors: [String] = [
        ".float-wrap",
        ".ad-spot.ad-header",
        ".ad-row .ad-item",
        ".ad-spot.ad-footer",
        ".fl-wrap",
        ".elnujhul_b"
    ]
}

struct ComicCrawlSheet: View {
    let server: ServerConfig?
    let password: String
    let folder: String
    let onClose: () -> Void

    @StateObject private var crawler = ComicPageCrawler()
    @AppStorage("fn.crawl.page") private var page = ""
    @AppStorage("fn.crawl.close") private var closeSel = ""
    @AppStorage("fn.crawl.cover") private var coverSel = ""
    @AppStorage("fn.crawl.title") private var titleSel = ""
    @AppStorage("fn.crawl.chapter") private var chapterSel = ""
    @AppStorage("fn.crawl.image") private var imageSel = ""
    @AppStorage("fn.crawl.directHTML") private var directHTML = false
    @AppStorage("fn.crawl.directMigrated") private var directMigrated = false
    @AppStorage("fn.crawl.presets") private var presetsData = ""

    @State private var presets: [CrawlPreset] = []
    @State private var showPresets = false
    @State private var showNamePrompt = false
    @State private var draftName = ""
    /// 「添加链接」全屏内置浏览器
    @State private var showBrowser = false
    /// 广告定位：每条一个 CSS 选择器，命中就屏蔽（会带进「添加链接」打开的网页）
    @State private var ads: [CrawlAdField] = []
    @AppStorage("fn.crawl.ads") private var adsRaw = ""
    /// 这组广告定位属于哪个网站：点子「添加链接」打开的就是它
    @AppStorage("fn.crawl.adsite") private var adSite = ""

    private let bg = Color(red: 0.06, green: 0.06, blue: 0.07)

    var body: some View {
        ZStack {
            bg.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                presetBar
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        adsField
                        urlField
                        field("弹窗退出按钮", text: $closeSel, hint: "没有弹窗就留空，例如 .ad-close")
                        field("封面", text: $coverSel, hint: "指向封面图，例如 #Cover img")
                        field("标题", text: $titleSel, hint: "指向书名，例如 .sub_r h1")
                        field("章节列表", text: $chapterSel, hint: "每条章节的链接，例如 #mh-chapter-list-ol-0 li a")
                        field("漫画图片区块", text: $imageSel, hint: "章节页里的图片，例如 .img-wrap img")

                        directHTMLRow

                        if crawler.running {
                            ProgressView(value: crawler.progress)
                                .tint(.green)
                            Text(crawler.status)
                                .font(.system(size: 13))
                                .foregroundStyle(.white.opacity(0.8))
                        }

                        if !crawler.finishedNote.isEmpty {
                            Text(crawler.finishedNote)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.green)
                        }

                        if !crawler.logText.isEmpty {
                            Text(crawler.logText)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.55))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(Color.white.opacity(0.05))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }
                    .padding(16)
                }
                bottomBar
            }
        }
        .onAppear {
            loadPresets()
            loadAds()
        }
        .onChange(of: adsKey) { saveAds() }
        .sheet(isPresented: $showPresets, onDismiss: { savePresets() }) { presetManager }
        .fullScreenCover(isPresented: $showBrowser) {
            CrawlLinkBrowser(startURL: browserStartURL,
                             adSelectors: ads.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                                             .filter { !$0.isEmpty }) { url in
                page = url
            }
        }
        .alert("预设名称", isPresented: $showNamePrompt) {
            TextField("例如：鸟鸟韩漫", text: $draftName)
            Button("保存") { saveCurrentAsPreset() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("给这组定位代码起个名字，以后点一下就能套用。")
        }
    }

    // MARK: 预设

    private var presetBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(presets) { p in
                    Button {
                        apply(p)
                    } label: {
                        Text(p.name.isEmpty ? "未命名" : p.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(Color(red: 0.18, green: 0.42, blue: 0.62).opacity(0.85))
                            .clipShape(Capsule())
                    }
                }
                Button {
                    draftName = suggestedName()
                    showNamePrompt = true
                } label: {
                    Label("存为预设", systemImage: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(Color.white.opacity(0.12))
                        .clipShape(Capsule())
                }
                Button {
                    showPresets = true
                } label: {
                    Label("管理", systemImage: "slider.horizontal.3")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(Color.white.opacity(0.12))
                        .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 16)
        }
        .padding(.vertical, 8)
    }

    private var presetManager: some View {
        NavigationStack {
            List {
                Section {
                    if presets.isEmpty {
                        Text("还没有预设。把下面几个输入框填好，点「存为预设」就能存下来。")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    ForEach($presets) { $p in
                        VStack(alignment: .leading, spacing: 6) {
                            TextField("预设名称", text: $p.name)
                                .font(.system(size: 15, weight: .semibold))
                            Text(p.page)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text(adSummary(p))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            HStack(spacing: 10) {
                                Text(p.cover.isEmpty ? "封面 -" : "封面 \(p.cover)")
                                Text(p.chapter.isEmpty ? "章节 -" : "章节 \(p.chapter)")
                                Text(p.image.isEmpty ? "图片 -" : "图片 \(p.image)")
                                Text(p.directHTML ? "直读 ON" : "直读 OFF")
                            }
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            Toggle("直接 HTML 直读", isOn: $p.directHTML)
                                .font(.system(size: 12))
                                .tint(Color(red: 0.18, green: 0.62, blue: 0.35))
                        }
                        .padding(.vertical, 4)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                presets.removeAll { $0.id == p.id }
                                savePresets()
                            } label: { Label("删除", systemImage: "trash") }
                            Button {
                                apply(p)
                                savePresets()
                                showPresets = false
                            } label: { Label("套用", systemImage: "arrow.down.doc") }
                            .tint(.blue)
                        }
                    }
                } header: {
                    Text("点一条右侧滑可套用/删除，名称可以直接改")
                }

                Section {
                    Button {
                        draftName = suggestedName()
                        showNamePrompt = true
                    } label: {
                        Label("把当前输入存成新预设", systemImage: "plus.circle.fill")
                    }
                }
            }
            .navigationTitle("定位预设")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        savePresets()
                        showPresets = false
                    }
                }
            }
        }
    }

    private func loadPresets() {
        guard let d = presetsData.data(using: .utf8),
              let list = try? JSONDecoder().decode([CrawlPreset].self, from: d) else { return }
        presets = list
        // 一次性迁移：老版本存的「鸟鸟漫画」预设没有这个字段，默认给打开，省得再点一次
        if !directMigrated {
            var changed = false
            for i in presets.indices {
                let host = (URL(string: presets[i].page)?.host ?? "").lowercased()
                if host.contains("nnhm") && !presets[i].directHTML {
                    presets[i].directHTML = true
                    changed = true
                }
            }
            if changed { savePresets() }
            // 当前输入框如果是这个站（或还空着、预设里就是这个站），主开关也一并打开
            let nowHost = (URL(string: page)?.host ?? "").lowercased()
            if page.isEmpty || nowHost.contains("nnhm") {
                if presets.contains(where: { $0.directHTML }) { directHTML = true }
            }
            directMigrated = true
        }
    }

    private func savePresets() {
        if let d = try? JSONEncoder().encode(presets),
           let s = String(data: d, encoding: .utf8) {
            presetsData = s
        }
    }

    private func apply(_ p: CrawlPreset) {
        page = p.page
        closeSel = p.close
        coverSel = p.cover
        titleSel = p.title
        chapterSel = p.chapter
        imageSel = p.image
        directHTML = p.directHTML
        // 每个站点的广告定位都不一样，套用预设就整组换掉（老预设没有这一块就不动）
        adSite = p.adSite
        if !p.ads.isEmpty {
            adsRaw = p.ads
            ads = p.ads.split(separator: "\n", omittingEmptySubsequences: false)
                .map { CrawlAdField(text: String($0)) }
        }
    }

    private func suggestedName() -> String {
        if let host = URL(string: page)?.host, !host.isEmpty { return host }
        return "预设 \(presets.count + 1)"
    }

    /// 预设列表里那行小字：这个预设是哪家的网站、带了几条广告定位
    private func adSummary(_ p: CrawlPreset) -> String {
        let n = p.ads.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.count
        if p.adSite.isEmpty && n == 0 { return "广告定位：-（老预设没存）" }
        return "广告站 \(p.adSite.isEmpty ? "-" : p.adSite) · \(n) 条定位"
    }

    private func saveCurrentAsPreset() {
        let name = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        var p = CrawlPreset()
        p.name = name.isEmpty ? suggestedName() : name
        p.page = page
        p.close = closeSel
        p.cover = coverSel
        p.title = titleSel
        p.chapter = chapterSel
        p.image = imageSel
        p.directHTML = directHTML
        // 连广告定位一起存：每个网站的广告块都不一样，换站点要整组换
        p.adSite = adSite
        p.ads = ads.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                   .filter { !$0.isEmpty }
                   .joined(separator: "\n")
        presets.append(p)
        savePresets()
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("漫画爬取")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(.white)
                Text(folder.isEmpty ? "会暂存到 App 文档" : "边下边打包，直接存到 当前目录")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            }
            Spacer()
            Button {
                if crawler.running { crawler.cancel() }
                onClose()
            } label: {
                Text(crawler.running ? "停止并退出" : "退出")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Color.white.opacity(0.12))
                    .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color.white.opacity(0.04))
    }

    /// 「直接 HTML 直读」开关：按站点存进预设，套用预设就跟着变
    private var directHTMLRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: $directHTML) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("直接 HTML 直读（跳过网页导航）")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                    Text(directHTML ? "每一页都直接抓 HTML，不再等 https/http 超时（适合证书不全、正文直出的站）"
                                    : "先走网页导航，加载不出来才退回 HTML 直读（最通用）")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            .tint(Color(red: 0.18, green: 0.62, blue: 0.35))
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: 广告定位

    /// 任意一条文字变化就落盘（用分隔符拼成键，onChange 才认得出来）
    private var adsKey: String {
        ads.map { $0.text }.joined(separator: "\u{1F}")
    }

    private func loadAds() {
        guard ads.isEmpty else { return }
        // 第一次用（这个键还没落盘过）就预置一份常用广告位，打开「添加链接」就能直接屏蔽
        if UserDefaults.standard.object(forKey: "fn.crawl.ads") == nil {
            adsRaw = CrawlAdDefaults.selectors.joined(separator: "\n")
        }
        var arr = adsRaw.split(separator: "\n", omittingEmptySubsequences: false)
            .map { CrawlAdField(text: String($0)) }
        if arr.isEmpty { arr = [CrawlAdField()] }
        ads = arr
    }

    private func saveAds() {
        let lines = ads.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        adsRaw = lines.joined(separator: "\n")
    }

    /// 广告定位框：写在漫画网页网址上方，可以加多条，点「添加链接」进网页时按这些代码精确屏蔽
    private var adsField: some View {
        VStack(alignment: .leading, spacing: 8) {
            adsHeader
            adSiteRow
            ForEach($ads) { $f in
                adRow($f)
            }
            adsAddButton
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    /// 「添加链接」打开的地址：优先用广告定位里这个网站，没填才退回漫画网页网址
    private var browserStartURL: String {
        let s = adSite.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? page : s
    }

    /// 这组广告定位属于哪个网站：下面的代码只用来屏蔽这个网站的广告
    private var adSiteRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("网站网址（下面这些定位代码都属于这个网站）")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.5))
            TextField("", text: $adSite,
                      prompt: Text("例如 https://www.symh14.sbs").foregroundColor(.white.opacity(0.28)))
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(.white)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .padding(10)
                .background(Color.white.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            Text("点「添加链接」就直接打开这个网址，不需要另外输地址")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.38))
        }
    }

    private var adsHeader: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("广告定位（可加多条）")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
            Text("先填这个网站，再填要屏蔽那一块的定位代码，例如 .float-wrap、#adBox、div[class*=pop]。只屏蔽命中的元素，不会误伤导航条。")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func adRow(_ f: Binding<CrawlAdField>) -> some View {
        HStack(spacing: 8) {
            TextField("", text: f.text,
                      prompt: Text("例如 .float-wrap").foregroundColor(.white.opacity(0.28)))
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(.white)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(10)
                .background(Color.white.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            if ads.count > 1 {
                Button {
                    let target = f.wrappedValue.id
                    ads.removeAll { $0.id == target }
                    saveAds()
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.white.opacity(0.4))
                }
            }
        }
    }

    private var adsAddButton: some View {
        HStack(spacing: 8) {
            Button {
                ads.append(CrawlAdField())
            } label: {
                Label("添加一条广告定位", systemImage: "plus.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Color.white.opacity(0.10))
                    .clipShape(Capsule())
            }
            Button {
                fillDefaultAds()
            } label: {
                Label("填入常用广告位", systemImage: "wand.and.stars")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Color.white.opacity(0.10))
                    .clipShape(Capsule())
            }
        }
    }

    /// 把常用广告位补进现有清单（已经在里面的不重复加）
    private func fillDefaultAds() {
        let exist = Set(ads.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) })
        // 空行先清掉，免得白占位置
        ads.removeAll { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        for s in CrawlAdDefaults.selectors where !exist.contains(s) {
            ads.append(CrawlAdField(text: s))
        }
        if ads.isEmpty { ads = [CrawlAdField()] }
        saveAds()
    }

    /// 漫画网页网址：可以直接手输，也可以点「添加链接」用内置浏览器逛到详情页再一键提取
    private var urlField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("漫画网页网址")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
            HStack(spacing: 8) {
                TextField("", text: $page,
                          prompt: Text("详情页，例如 https://xxx.com/comic/xxx.html").foregroundColor(.white.opacity(0.28)))
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(.white)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .padding(10)
                    .background(Color.white.opacity(0.07))
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                Button {
                    showBrowser = true
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "safari")
                            .font(.system(size: 13, weight: .semibold))
                        Text("添加链接")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color(red: 0.18, green: 0.42, blue: 0.62))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func field(_ label: String, text: Binding<String>, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
            TextField("", text: text, prompt: Text(hint).foregroundColor(.white.opacity(0.28)))
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(.white)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .padding(10)
                .background(Color.white.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Button {
                crawler.start(cfg: ComicCrawlConfig(page: page, close: closeSel, cover: coverSel,
                                                    title: titleSel, chapter: chapterSel, image: imageSel,
                                                    directHTML: directHTML),
                              server: server, password: password, folder: folder,
                              onFinish: {})
            } label: {
                Text(crawler.running ? "正在爬…" : "开始爬取")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(crawler.running ? Color.gray : Color(red: 0.18, green: 0.62, blue: 0.35))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .disabled(crawler.running || page.isEmpty)

            if crawler.running {
                Button {
                    crawler.cancel()
                } label: {
                    Text("停止")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 92)
                        .padding(.vertical, 14)
                        .background(Color(red: 0.6, green: 0.2, blue: 0.2))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 24)
        .padding(.top, 10)
        .background(Color.black.opacity(0.5))
    }
}

// MARK: - 证书放行会话

/// 放行服务器证书的会话：小型漫画站经常证书链不全，桌面浏览器点了「继续」能看，iOS 的 URLSession 直接报 TLS 错误。
let fnTrustSession: URLSession = {
    let c = URLSessionConfiguration.default
    c.timeoutIntervalForRequest = 30
    c.timeoutIntervalForResource = 60
    // 不缓存：几千张图存进 URLCache 会一路攒内存和磁盘，中途被系统强杀
    c.urlCache = nil
    c.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: c, delegate: FnTrustDelegate(), delegateQueue: nil)
}()

final class FnTrustDelegate: NSObject, URLSessionDelegate {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

// MARK: - 崩溃追踪（独立文件 + 信号栈，闪退后也能定位到具体一步）

private var fnTraceFD: Int32 = -1

/// 顶层函数：信号处理器里只能调用这种不带上下文捕获的函数
private func fnTraceWrite(_ s: String) {
    guard fnTraceFD >= 0 else { return }
    let d = Data(s.utf8)
    d.withUnsafeBytes { buf in
        if let base = buf.baseAddress, buf.count > 0 {
            _ = write(fnTraceFD, base, buf.count)
        }
    }
    _ = fsync(fnTraceFD)
}

enum FnCrashTrace {
    private static let lock = NSLock()

    static func install() {
        if fnTraceFD >= 0 { return }
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let dir = docs.appendingPathComponent("漫画爬取", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        fnTraceFD = open(dir.appendingPathComponent("崩溃追踪.txt").path,
                         O_WRONLY | O_CREAT | O_APPEND, 0o644)
        if fnTraceFD < 0 { return }

        NSSetUncaughtExceptionHandler { e in
            fnTraceWrite("【OC 异常】" + e.name.rawValue + " " + (e.reason ?? "") + "\n" +
                         Thread.callStackSymbols.joined(separator: "\n") + "\n")
        }
        for sig in [SIGILL, SIGSEGV, SIGBUS, SIGABRT, SIGTRAP, SIGFPE] {
            _ = signal(sig) { s in
                fnTraceWrite("【信号 \(s)】\n" + Thread.callStackSymbols.joined(separator: "\n") + "\n")
                signal(s, SIG_DFL)
                raise(s)
            }
        }
        step("追踪已启用")
    }

    static func step(_ s: String) {
        guard fnTraceFD >= 0 else { return }
        lock.lock()
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        fnTraceWrite("[\(df.string(from: Date()))] \(s)\n")
        lock.unlock()
    }
}














