import Foundation
import UIKit
import WebKit

/// 漫画封面爬取的一条结果
struct ComicCoverLog: Identifiable {
    let id = UUID()
    let name: String
    var ok: Bool
    var message: String
}

/// 漫画封面提取：App 内嵌网页 → 逐个用压缩包名搜索 → 取结果页封面图 →
/// 存到「压缩包所在目录/图片/<包名去扩展名>.jpg」（NAS 与本地备份镜像各写一份）
///
/// 下载走三条通道：
///   ① 直下：URLSession 带网页 UA + Referer + 网页 Cookie（信任站点证书，避免证书不受信时白等）；
///   ② 兜底：直接把网页上那张封面截下来（本机渲染，不依赖网络）；
///   ③ 最后：把封面地址单独当网页打开（同源），用 canvas 取原始像素。
/// 有些图床的证书不受系统信任，用共享 URLSession 会直接失败、白等几秒；
/// 这里只给「下载封面」这一条专用会话放开证书校验（不影响网页浏览）
private final class CoverTrustDelegate: NSObject, URLSessionDelegate {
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

final class ComicCoverCrawler: ObservableObject {

    // MARK: - 界面状态
    @Published var logs: [ComicCoverLog] = []
    @Published var running = false
    @Published var current = ""
    @Published var total = 0
    @Published var doneCount = 0
    @Published var okCount = 0
    @Published var notFoundCount = 0
    @Published var failCount = 0
    @Published var skipCount = 0
    @Published var finished = false
    /// 站内搜不到的漫画名（去掉扩展名），结束后弹框展示、可复制
    @Published var notFoundNames: [String] = []
    @Published var fatal = ""

    /// 完成一轮后回调（BrowseView 用它刷新卡片）
    var onFinish: (() -> Void)?

    /// 专供下载封面：信任站点证书 + 8 秒超时（不通就赶紧换截屏通道，别干等）
    private static let imageSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 12
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: CoverTrustDelegate(), delegateQueue: nil)
    }()

    let webView: WKWebView
    private let offscreen: WKWebView
    private var ua = ""
    private var cancelled = false
    private var job: Task<Void, Never>?

    private var server: ServerConfig?
    private var password = ""
    private var folder = ""
    /// 「图片」文件夹内容缓存：目录路径 → 已有文件名（小写），避免每部都去列一遍 NAS
    private var coverDirCache: [String: Set<String>] = [:]
    /// 手动定位信息（有了就按用户点的元素走，没有就走自动识别）
    private var locator: FnLocator?

    private let uaFallback = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    init() {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.allowsInlineMediaPlayback = true
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 360, height: 260), configuration: cfg)
        webView.backgroundColor = .white
        webView.isOpaque = true

        let cfg2 = WKWebViewConfiguration()
        cfg2.websiteDataStore = .default()
        offscreen = WKWebView(frame: CGRect(x: -4000, y: -4000, width: 390, height: 640), configuration: cfg2)
        offscreen.isUserInteractionEnabled = false
        offscreen.alpha = 0.02
        DispatchQueue.main.async { [weak self] in
            guard let self, let w = fnKeyWindow() else { return }
            w.addSubview(self.offscreen)
        }
    }

    // MARK: - 对外

    func start(server: ServerConfig, password: String, folder: String,
               archives: [FileItem], home: String, skipDone: Bool, locator: FnLocator?,
               pinyinFallback: Bool = false) {
        guard !running else { return }
        self.server = server
        self.password = password
        self.folder = folder
        self.locator = locator
        cancelled = false
        finished = false
        fatal = ""
        logs = []
        total = archives.count
        doneCount = 0
        okCount = 0
        notFoundCount = 0
        failCount = 0
        skipCount = 0
        notFoundNames = []
        coverDirCache = [:]
        running = true

        let doneSet = skipDone ? loadDone(server: server, folder: folder) : []
        job = Task { @MainActor in
            await self.run(archives: archives, home: home, doneSet: doneSet,
                           skipDone: skipDone, pinyinFallback: pinyinFallback)
        }
    }

    func stop() {
        cancelled = true
        job?.cancel()
    }

    // MARK: - 主循环

    @MainActor
    private func run(archives: [FileItem], home: String, doneSet: Set<String>,
                     skipDone: Bool, pinyinFallback: Bool) async {
        defer {
            running = false
            finished = true
            current = ""
            onFinish?()
        }
        guard let homeURL = normalizeHome(home) else {
            fatal = "漫画站网址格式不对，请填完整（例如 https://nnhm6.com/）"
            return
        }
        guard let srv = self.server else { fatal = "共享连接丢失，请重进这个文件夹再试"; return }

        await loadHome(homeURL)
        ua = (await js("navigator.userAgent") as? String) ?? uaFallback

        if locator?.usable != true {
            if (await js("(\(Self.inputFindJS)) !== null") as? Bool) != true {
                let diag = await pageDiag()
                fatal = "首页没找到搜索框。\(diag)\n建议点「开始定位」，手动把弹窗、放大镜、封面点一遍。"
                return
            }
        }

        for (i, item) in archives.enumerated() {
            if cancelled { break }
            current = item.name
            doneCount = i

            // 跳过只看「NAS 上这个包真的有没有封面」。
            // 以前还会看「记录里跑过就算完成」，你删掉封面后仍然跳过，所以这条已经去掉

            // 已经有封面（同目录/图片/同名.jpg 已在 NAS 上）→ 直接跳过，不再搜索
            if skipDone {
                let has = await coverExists(item: item, server: srv)
                if has {
                    skipCount += 1
                    markDone(item.name, server: srv, folder: folder)
                    append(name: item.name, ok: true, msg: "已有封面，跳过")
                    doneCount = i + 1
                    continue
                }
            }

            let keyword = (item.name as NSString).deletingPathExtension
            // 站点搜索前先把包名洗干净（去掉 [韩漫]、059-、1-32话、-PDF、[242M] 这类前后缀），
            // 一次不中也按「去副标题 / 繁转简」换词再搜，最多 3 个候选
            let parentName = (FnUtils.parentPath(item.path) as NSString).lastPathComponent
            let candidates = Self.keywordCandidates(keyword, parent: parentName)
            var outcome: Outcome = .notFound("没有可用的搜索词")
            for (ci, cand) in candidates.enumerated() {
                if cancelled { break }
                if ci > 0 {
                    current = "\(item.name)  →  换词「\(cand)」"
                    append(name: item.name, ok: false, msg: "换词再搜：\(cand)")
                }
                if let loc = locator, loc.usable {
                    outcome = await crawlLocated(loc, keyword: cand, item: item, home: homeURL)
                } else {
                    outcome = await crawl(keyword: cand, item: item, home: homeURL)
                }
                if case .notFound = outcome { continue }
                break
            }

            // 鸟鸟漫画专用：搜索没有 → 按拼音网址直接进详情页再试一次（拼音用洗干净的名字）
            if pinyinFallback, case .notFound(let why1) = outcome, let loc = locator, loc.usable {
                append(name: item.name, ok: false, msg: "搜索没结果（\(why1)），改猜拼音页…")
                let cleanName = Self.cleanedKeyword(keyword)
                let slug = Self.pinyinSlug(cleanName.isEmpty ? keyword : cleanName)
                current = "\(item.name)  →  /comic/\(slug).html"
                let alt = await crawlPinyin(keyword: cleanName.isEmpty ? keyword : cleanName,
                                            item: item, home: homeURL, loc: loc)
                if case .notFound(let why2) = alt {
                    outcome = .notFound("搜索没结果；拼音页也没这部（\(why2)）")
                } else {
                    outcome = alt
                }
            }

            switch outcome {
            case .ok:
                okCount += 1
                markDone(item.name, server: srv, folder: folder)
                append(name: item.name, ok: true, msg: pinyinFallback ? "已保存（拼音页）" : "已保存")
            case .notFound(let why):
                notFoundCount += 1
                if !notFoundNames.contains(keyword) { notFoundNames.append(keyword) }
                append(name: item.name, ok: false, msg: "跳过（站内搜不到）：" + why)
            case .failed(let why):
                failCount += 1
                append(name: item.name, ok: false, msg: why)
            }
            doneCount = i + 1

            if cancelled { break }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    private enum Outcome {
        case ok
        case notFound(String)
        case failed(String)
    }

    @MainActor
    private func append(name: String, ok: Bool, msg: String) {
        logs.append(ComicCoverLog(name: name, ok: ok, message: msg))
        if logs.count > 600 { logs.removeFirst(logs.count - 600) }
    }

    // MARK: - 单个漫画

    @MainActor
    private func crawl(keyword: String, item: FileItem, home: URL) async -> Outcome {
        // 1) 保证当前页有搜索框（结果页也有，省一次加载）
        var hasInput = (await js("(\(Self.inputFindJS)) !== null") as? Bool) ?? false
        if !hasInput {
            await loadHome(home)
            hasInput = (await js("(\(Self.inputFindJS)) !== null") as? Bool) ?? false
            guard hasInput else { return .failed("搜索框不见了：\(await pageDiag())") }
        }

        await dismissPopup()

        // 记下提交前的地址：搜索是同一页换 ?key=，一定要等地址真的变了，别抓到上一次的结果
        let beforeHref = (await js("location.href") as? String) ?? ""

        // 2) 填词并提交表单（等价于输入后回车，不行再点搜索按钮）
        let code = """
        (function(){
          var i = (\(Self.inputFindJS));
          if (!i) return 'noinput';
          i.focus();
          i.value = \(jsQuote(keyword));
          i.dispatchEvent(new Event('input', {bubbles:true}));
          i.dispatchEvent(new Event('change', {bubbles:true}));
          var f = document.querySelector('#searchForm') || (i.form || null);
          if (f) { try { f.submit(); return 'submit'; } catch(e) {} }
          var b = document.querySelector('a.searBtn') || document.querySelector('.searBtn') || document.querySelector('button[type=submit]');
          if (b) { b.click(); return 'click'; }
          if (i.form) { try { i.form.submit(); return 'form'; } catch(e) {} }
          return 'nobutton';
        })()
        """
        let action = (await js(code) as? String) ?? "nil"
        if action == "noinput" { return .failed("搜索框消失了") }
        if action == "nobutton" { return .failed("找不到搜索按钮 a.searBtn") }

        // 3) 等跳到结果页（地址必须变化）
        let cond = "location.href !== \(jsQuote(beforeHref)) && document.readyState === 'complete'"
        var jumped = await waitJS(cond, timeout: 18)
        if !jumped {
            // 有的站是站内替换不换地址：再看一眼结果容器
            jumped = await waitJS("document.querySelectorAll('.col_3_1 li').length > 0", timeout: 3)
        }
        guard jumped else { return .failed("提交搜索后 18 秒没跳到结果页（可能被拦截或网络慢）") }
        _ = await waitJS("document.querySelector('picture img') !== null || document.querySelectorAll('.col_3_1 li').length > 0",
                         timeout: 10)
        try? await Task.sleep(nanoseconds: 500_000_000)
        await dismissPopup()

        // 4) 滚到底，把懒加载封面都触发出来
        await scrollThrough()

        // 5) 取封面
        let picked = await js(Self.extractJS) as? [String: Any]
        guard let src = picked?["src"] as? String,
              let imgURL = URL(string: src), imgURL.scheme?.hasPrefix("http") == true else {
            let n = (await js("document.querySelectorAll('.col_3_1 li').length") as? NSNumber)?.intValue ?? 0
            return n == 0 ? .notFound("站内没有这部（结果为空）") : .failed("结果页有 \(n) 个条目，但没取到封面图")
        }

        // 下载前核对页面标题：搜到别的漫画就不存这张图
        if let bad = await verifyTitle(keyword: keyword, item: item,
                                       coverSel: (picked?["sel"] as? String) ?? "") {
            return bad
        }

        // 6) 下载：先直下，不行再用网页同源画布取像素
        var why = ""
        let direct = await httpData(imgURL, referer: webView.url)
        if let data = direct.0 {
            if let img = UIImage(data: data), let jpg = img.jpegData(compressionQuality: 0.92) {
                return await save(jpg, item: item)
            }
            why = "直下拿到的不是图片（\(data.count) 字节）"
        } else {
            why = direct.1
        }

        let shot = await canvasData(imgURL)
        if let data = shot.0,
           let img = UIImage(data: data), let jpg = img.jpegData(compressionQuality: 0.92) {
            return await save(jpg, item: item)
        }
        why += "；网页取像素也失败：\(shot.1)"

        if let sel = picked?["sel"] as? String,
           let jpg = await snapshotCover(sel: sel, imgSrc: imgURL.absoluteString) {
            return await save(jpg, item: item)
        }
        why += "；截取网页画面也失败"
        return .failed(why)
    }

    // MARK: - 按手动定位跑

    @MainActor
    private func crawlLocated(_ loc: FnLocator, keyword: String, item: FileItem, home: URL) async -> Outcome {
        // 先试「接着上一个结果页搜」，失败（输入框/按钮不对）再老老实实回首页走一遍
        let first = await crawlLocatedPage(loc, keyword: keyword, item: item, home: home, allowReuse: true)
        if case .failed(let why) = first, why.contains("输入框") || why.contains("搜索按钮") {
            return await crawlLocatedPage(loc, keyword: keyword, item: item, home: home, allowReuse: false)
        }
        return first
    }

    @MainActor
    private func crawlLocatedPage(_ loc: FnLocator, keyword: String, item: FileItem,
                                  home: URL, allowReuse: Bool) async -> Outcome {
        // 1) 快路径：上一个搜索留下的结果页一般也带着搜索框，直接在上面再搜一次，
        //    省掉「回首页 → 关弹窗 → 点放大镜」这一整轮（这一步原来是每部漫画最耗时的部分）
        var reuse = false
        if allowReuse, !loc.input.isEmpty, webView.url?.absoluteString != home.absoluteString {
            reuse = ((await js("(function(){ var e = document.querySelector(\(jsQuote(loc.input))); return e ? 1 : 0; })()") as? Bool) ?? false)
        }

        if !reuse {
            await loadHome(home)
            try? await Task.sleep(nanoseconds: 100_000_000)

            // 2) 逐个点弹窗关闭按钮（点了就没了，页面变了也没关系）
            for sel in loc.popups {
                if cancelled { return .failed("已取消") }
                let code = """
                (function(){
                  var el = document.querySelector(\(jsQuote(sel)));
                  if (!el) return 0;
                  var r = el.getBoundingClientRect();
                  if (r.width < 1 || r.height < 1) return 0;
                  el.click();
                  return 1;
                })()
                """
                _ = await js(code)
                try? await Task.sleep(nanoseconds: 180_000_000)
            }

            // 3) 点放大镜，把搜索面板叫出来（点完只等输入框真的出现，不再固定等 1 秒）
            if !loc.toggle.isEmpty {
                let code = """
                (function(){
                  var el = document.querySelector(\(jsQuote(loc.toggle)));
                  if (!el) return 0;
                  el.click();
                  return 1;
                })()
                """
                _ = await js(code)
                let inputCond = "document.querySelector(\(jsQuote(loc.input.isEmpty ? "#searInput" : loc.input))) !== null"
                _ = await waitJS(inputCond, timeout: 2.5)
            }
        }

        // 4) 找输入框：定位的 → 自动探测 → 通用兜底
        var inputSel = loc.input
        if inputSel.isEmpty {
            inputSel = (await js(LocateHolder.probeInputJS) as? String) ?? ""
        }
        var hasInput = false
        if !inputSel.isEmpty {
            hasInput = (await js("(function(){ var e = document.querySelector(\(jsQuote(inputSel))); return e ? 1 : 0; })()") as? Bool) ?? false
        }
        if !hasInput {
            hasInput = (await js("(\(Self.inputFindJS)) !== null") as? Bool) ?? false
        }
        guard hasInput else {
            return .failed("输入框没出现（定位的放大镜点开后没弹搜索框）")
        }

        // 记下提交前地址
        let beforeHref = (await js("location.href") as? String) ?? ""

        // 5) 填词 + 提交
        let fill = """
        (function(){
          var i = \(inputSel.isEmpty ? "(\(Self.inputFindJS))" : "document.querySelector(\(jsQuote(inputSel)) || (\(Self.inputFindJS)))");
          if (!i) return 'noinput';
          var proto = (i.tagName === 'TEXTAREA') ? window.HTMLTextAreaElement.prototype : window.HTMLInputElement.prototype;
          var setter = Object.getOwnPropertyDescriptor(proto, 'value');
          if (setter && setter.set) { setter.set.call(i, \(jsQuote(keyword))); }
          else { i.value = \(jsQuote(keyword)); }
          i.dispatchEvent(new Event('input', {bubbles:true}));
          i.dispatchEvent(new Event('change', {bubbles:true}));
          i.focus();
          var b = \(loc.submit.isEmpty ? "null" : "document.querySelector(\(jsQuote(loc.submit)))");
          if (b) { b.click(); return 'btn'; }
          var f = i.form || i.closest('form');
          if (f) { try { f.submit(); return 'form'; } catch(e) {} }
          var s = document.querySelector('a.searBtn') || document.querySelector('button[type=submit]');
          if (s) { s.click(); return 'btn2'; }
          return 'nobutton';
        })()
        """
        let action = (await js(fill) as? String) ?? "nil"
        if action == "noinput" { return .failed("输入框消失了") }
        if action == "nobutton" { return .failed("输入框不在 form 里，也没找到搜索按钮") }

        // 6) 等跳转：地址变了，或者封面元素出现了
        let jumpCond = "location.href !== \(jsQuote(beforeHref))"
        var jumped = await waitJS(jumpCond, timeout: 12)
        if !jumped {
            jumped = await waitJS("(function(){ var e = document.querySelector(\(jsQuote(loc.cover))); return e ? 1 : 0; })() === 1",
                                  timeout: 5)
        }
        guard jumped else { return .failed("提交搜索后 12 秒页面没变化（可能被拦截或搜索没提交出去）") }
        try? await Task.sleep(nanoseconds: 250_000_000)

        // 7) 只滚到「封面图真的解码出来」为止，不再固定滚 14 屏
        await waitCoverReady(loc.cover)
        await dismissPopupFallback()

        // 8) 在定位的封面位置上找图
        let find = """
        (function(){
          function pickImg(root){
            if (!root) return null;
            if (root.tagName === 'IMG') return root;
            var imgs = root.querySelectorAll ? root.querySelectorAll('picture img, img') : [];
            for (var i = 0; i < imgs.length; i++) return imgs[i];
            return null;
          }
          var el = document.querySelector(\(jsQuote(loc.cover)));
          if (!el && \(jsQuote(loc.coverTag.isEmpty ? "IMG" : loc.coverTag)) === 'IMG' && \(jsQuote(loc.coverClass))) {
            var all = document.querySelectorAll('img');
            for (var k = 0; k < all.length; k++) {
              var c = (typeof all[k].className === 'string') ? all[k].className : '';
              if (c.indexOf(\(jsQuote(loc.coverClass))) >= 0 && all[k].naturalWidth > 100) { el = all[k]; break; }
            }
          }
          var img = pickImg(el);
          if (!img) return '';
          var src = img.getAttribute('src') || img.currentSrc || '';
          return src;
        })()
        """
        var src = (await js(find) as? String) ?? ""
        var imgURL: URL? = {
            guard let u = URL(string: src), u.scheme?.hasPrefix("http") == true else { return nil }
            return u
        }()

        // 定位的封面位置没取到 → 结果页里逐条比标题，挑跟包名最像的一条
        // （救别名、副标题、站内只收另一种写法的情况，比如「狂徒法则」与「悲伤的拳头」）
        if imgURL == nil, let best = await pickBestResult(keyword: keyword), best.score >= 0.65 {
            src = best.src
            imgURL = URL(string: best.src)
            append(name: item.name, ok: false,
                   msg: "按标题相似度命中「\(String(best.title.prefix(30)))」（\(Int(best.score * 100))%）")
        }

        guard let imgURL else {
            // 分不清「站内没这部」和「取不到地址」时，看页面上有没有像封面的图
            let probe = """
            (function(){
              var el = document.querySelector(\(jsQuote(loc.cover)));
              var big = 0, all = document.querySelectorAll('img');
              for (var i = 0; i < all.length; i++) {
                var r = all[i].getBoundingClientRect();
                if (all[i].naturalWidth > 120 && r.width > 80 && r.height > 100) big++;
              }
              return [el ? 1 : 0, big, all.length];
            })()
            """
            var hasCoverEl = false
            var bigCount = 0
            var allCount = 0
            if let arr = await js(probe) as? [Any], arr.count >= 3 {
                hasCoverEl = ((arr[0] as? NSNumber)?.intValue ?? 0) > 0
                bigCount = (arr[1] as? NSNumber)?.intValue ?? 0
                allCount = (arr[2] as? NSNumber)?.intValue ?? 0
            }
            if !hasCoverEl && bigCount == 0 {
                return .notFound("结果页没有这部（页面上没有任何封面图，图片总数 \(allCount)）")
            }
            return .failed("定位的封面位置没取到图片地址（封面元素\(hasCoverEl ? "在" : "不在")，大图 \(bigCount) 张）")
        }

        // 下载前核对页面标题：搜到别的漫画就不存这张图
        if let bad = await verifyTitle(keyword: keyword, item: item, coverSel: loc.cover) {
            return bad
        }

        // 9) 下载：直下 → 直接截网页上那张图（秒级，不依赖网络）→ 同源画布
        var why = ""
        let direct = await httpData(imgURL, referer: webView.url)
        if let data = direct.0,
           let img = UIImage(data: data), let jpg = img.jpegData(compressionQuality: 0.92) {
            return await save(jpg, item: item)
        }
        if direct.0 == nil { why = direct.1 } else { why = "直下拿到的不是图片" }

        if let jpg = await snapshotCover(sel: loc.cover, imgSrc: src) {
            return await save(jpg, item: item)
        }
        why += "；截取网页画面失败"

        let shot = await canvasData(imgURL)
        if let data = shot.0,
           let img = UIImage(data: data), let jpg = img.jpegData(compressionQuality: 0.92) {
            return await save(jpg, item: item)
        }
        why += "；网页取像素失败：\(shot.1)"
        return .failed(why)
    }

    // MARK: - 下载前核对标题（防止下错图）

    /// 把封面图附近（一层层往上、以及兄弟节点）的短文本 + 网页标题都抓回来
    @MainActor
    private func pageTitlesNear(coverSel: String) async -> [String] {
        let sel = coverSel.isEmpty ? "IMG" : coverSel
        let code = """
        (function(){
          var sel = \(jsQuote(sel));
          var out = [];
          function push(t){
            t = (t || '').replace(/\\s+/g, ' ').trim();
            if (t.length >= 2 && t.length <= 50 && out.indexOf(t) < 0) out.push(t);
          }
          var el = null;
          try { el = document.querySelector(sel); } catch (e) { el = null; }
          if (el) {
            var node = el;
            for (var d = 0; node && d < 4; d++, node = node.parentElement) {
              push(node.innerText);
              var kids = node.querySelectorAll ? node.querySelectorAll('h1,h2,h3,h4,.title,.book-title,.comic-title,.name,.comicName,.bookname,a') : [];
              for (var i = 0; i < kids.length && i < 15; i++) push(kids[i].innerText);
            }
            var p = el.parentElement;
            if (p) {
              for (var j = 0; j < p.children.length && j < 10; j++) {
                if (p.children[j] !== el) push(p.children[j].innerText);
              }
            }
          }
          var dt = document.title || '';
          var parts = dt.split(/[-_|｜—–]/);
          for (var k = 0; k < parts.length; k++) push(parts[k]);
          return out;
        })()
        """
        return (await js(code) as? [String]) ?? []
    }

    /// 包名和页面标题像不像（0~1）：包含关系直接满分，否则按字符重叠算
    static func titleMatchScore(key: String, title: String) -> Double {
        var t = title
        for sep in [" - ", " – ", " — ", " | ", "｜", "_", "－"] {
            if let r = t.range(of: sep), t.distance(from: t.startIndex, to: r.lowerBound) >= 2 {
                t = String(t[t.startIndex..<r.lowerBound])
                break
            }
        }
        let a = key.filter { $0.isLetter || $0.isNumber }
        let b = t.filter { $0.isLetter || $0.isNumber }
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        if b.contains(a) || a.contains(b) { return 1.0 }
        return nameSimilarity(key, t)
    }

    /// 下载前核对：大致像就放行（返回 nil），完全不像就不存这张图
    @MainActor
    private func verifyTitle(keyword: String, item: FileItem, coverSel: String) async -> Outcome? {
        let texts = await pageTitlesNear(coverSel: coverSel)
        guard !texts.isEmpty else { return nil }   // 页面上一个标题都抓不到，就不拦
        let clean = Self.cleanedKeyword(keyword)
        var best = 0.0
        var bestText = ""
        for t in texts {
            let s = Self.titleMatchScore(key: clean, title: t)
            if s > best { best = s; bestText = t }
        }
        if best >= 0.5 {
            append(name: item.name, ok: true,
                   msg: "标题核对 \(Int(best * 100))%：「\(String(bestText.prefix(24)))」")
            return nil
        }
        return .failed("标题对不上，这张图没存（页面是「\(String(bestText.prefix(24)))」，像 \(Int(best * 100))%）")
    }

    // MARK: - 结果页兜底：按标题相似度挑一条

    /// 把结果页里所有漫画条目（标题 + 封面地址）抓回来，按相似度挑最像的一条
    @MainActor
    private func pickBestResult(keyword: String) async -> (src: String, title: String, score: Double)? {
        let script = """
        (function(){
          var out = [];
          var links = document.querySelectorAll('a.ImgA, .col_3_1 li a, .comic-list a, ul li a');
          for (var i = 0; i < links.length && out.length < 40; i++) {
            var a = links[i];
            var img = a.querySelector('picture img, img');
            var src = img ? (img.getAttribute('data-src') || img.getAttribute('src') || img.currentSrc || '') : '';
            if (!src) continue;
            var t = (a.getAttribute('title') || '') + ' ' + (img.getAttribute('alt') || '') + ' ' + (a.textContent || '');
            out.push({ s: src, t: t.replace(/\\s+/g, ' ').trim() });
          }
          return out;
        })()
        """
        guard let arr = await js(script) as? [[String: Any]], !arr.isEmpty else { return nil }
        var best: (src: String, title: String, score: Double)?
        for e in arr {
            let s = (e["s"] as? String) ?? ""
            let t = (e["t"] as? String) ?? ""
            guard let u = URL(string: s), u.scheme?.hasPrefix("http") == true else { continue }
            let score = Self.nameSimilarity(keyword, t)
            if score > (best?.score ?? 0) {
                best = (s, t, score)
            }
        }
        return best
    }

    // MARK: - 拼音页兜底（鸟鸟漫画这类站，搜索结果没有时直接按拼音网址进详情页）

    /// 汉字转站点用的拼音串：「妈妈是女大学生」→ ma-ma-shi-nv-da-xue-sheng
    static func pinyinSlug(_ name: String) -> String {
        let m = NSMutableString(string: name) as CFMutableString
        CFStringTransform(m, nil, kCFStringTransformMandarinLatin, false)
        let latin = m as String
        var out: [String] = []
        for syl in latin.split(whereSeparator: { $0 == " " }) {
            var s = String(syl)
            // 女/绿 这类 ü 韵母，站点写成 nv / lv，得单独判断
            let umlaut = s.unicodeScalars.contains { "üǖǘǚǛǜ".unicodeScalars.contains($0) }
            let m2 = NSMutableString(string: s) as CFMutableString
            CFStringTransform(m2, nil, kCFStringTransformStripDiacritics, false)
            s = (m2 as String).lowercased()
            if umlaut { s = s.replacingOccurrences(of: "u", with: "v") }
            s = String(s.filter { $0.isLetter || $0.isNumber })
            if !s.isEmpty { out.append(s) }
        }
        return out.joined(separator: "-")
    }

    // MARK: - 包名清洗（网上下载的包名前后缀太多，直接拿去搜基本搜不到）

    /// 去掉站点标签、论坛楼层号、卷话区间、格式/体积尾巴等，还原成漫画原名
    /// `[韩漫]解禁01-55` → `解禁`；`代理孕母 1-54话 完 下载[242M]` → `代理孕母`
    /// `[韩漫]坏老师 01-54 END` → `坏老师`；`报告夫人 43` → `报告夫人`
    /// `[华フック] 全员失格…漫画 - 第1话在线阅读 _ 摸摸漫画.pdf` → `全员失格…`
    static func cleanedKeyword(_ raw: String) -> String {
        var s = raw

        // 0) 网页标题式尾巴：xxx漫画 - 第1话在线阅读 _ 摸摸漫画
        if let r = s.range(of: #"(漫画|漫畫)\s*[-－—–]\s*第\s*[0-9]+\s*[话話]在线阅读"#,
                           options: .regularExpression) {
            s = String(s[s.startIndex..<r.lowerBound])
        }

        for _ in 0..<10 {
            let before = s
            // 1) 开头的 [韩漫] 【完】 [AI Generated] [中文] 这类标签（可以连着好几个）
            s = s.replacingOccurrences(of: #"^[\s]*[\[【(（][^\]】)）]{0,20}[\]】)）][\s]*"#,
                                       with: "", options: .regularExpression)
            // 2) 开头的 AI Generated 636 / AI Generated
            s = s.replacingOccurrences(of: #"^[\s]*AI\s*Generated[\s]*[0-9]{0,6}[\s]*"#,
                                       with: "", options: [.regularExpression, .caseInsensitive])
            // 3) 开头的编号：059- / 174_ / X.082-
            s = s.replacingOccurrences(of: #"^[\s]*[A-Za-z]{0,2}[\.\s]?[\s]*[0-9]{2,4}[\s]*[-_.、:：][\s]*"#,
                                       with: "", options: .regularExpression)
            // 4) 尾巴上的 PDF / JPG / 下载 / 完结 / 全集 / END / 全87话 / 缺8 / 附33 文 / 英文
            s = s.replacingOccurrences(of: #"[\s]*(\(?[\s]*[Pp][Dd][Ff][\s]*\)?|\(?[\s]*[Jj][Pp][Gg][\s]*\)?|[Ee][Nn][Dd]|下载|未完结|已完结|完结|全集|连载|全[0-9]{1,3}[话話]|第?[0-9]{1,3}[话話]|缺[0-9]{1,3}([\s]*[0-9]{1,3})*|附[0-9]{1,3}[\s]*文?|英文|日文)[\s]*$"#,
                                       with: "", options: .regularExpression)
            // 5) 尾巴上的 [242M] 【571MB】 [1-3季] [中国翻訳]
            s = s.replacingOccurrences(of: #"[\s]*[\[【][^\]】]{0,20}[\]】][\s]*$"#,
                                       with: "", options: .regularExpression)
            // 6) 尾巴上的 01-17 / 1-54话 / 001-127 / 卷01-卷13 / 話076-090 / 1~48話
            s = s.replacingOccurrences(of: #"[\s]*第?[\s]*卷?[\s]*[0-9]{1,4}[\s]*[-~至][\s]*第?[\s]*卷?[\s]*[0-9]{1,4}[\s]*(话|話|集|季|卷)?[\s]*$"#,
                                       with: "", options: .regularExpression)
            // 6b) 66+677 这种连号
            s = s.replacingOccurrences(of: #"[\s]*[0-9]{1,3}[+＋][0-9]{1,3}[\s]*$"#,
                                       with: "", options: .regularExpression)
            // 6c) 脏季标：第+季 / 第季
            s = s.replacingOccurrences(of: #"[\s]*第[+＋]?季[\s]*$"#,
                                       with: "", options: .regularExpression)
            // 7) 尾巴上的 第二季 / 第3季 / 第二部（只在后面还有别的字时才去，纯「第二部」保留）
            s = s.replacingOccurrences(of: #"(.+)[\s]*第[一二三四五六七八九十0-9]+(季|部|篇)[\s]*$"#,
                                       with: "$1", options: .regularExpression)
            // 8) 尾巴上的 完 / 完结
            Self.replaceOccurrencesSafe(pattern: #"[\s]*(完|完结)[\s]*$"#, in: &s)
            // 9) 尾巴上的孤立集号：报告夫人 43 / 赤红之堂 7
            s = s.replacingOccurrences(of: #"[\s]+[0-9]{1,3}[\s]*$"#,
                                       with: "", options: .regularExpression)
            // 10) 尾巴上的长数字串（图集编号）：…3291821
            s = s.replacingOccurrences(of: #"[\s]*[0-9]{4,}[\s]*$"#,
                                       with: "", options: .regularExpression)
            // 11) 尾巴上的分隔符和括号
            s = s.replacingOccurrences(of: #"[\s\-—_·:：,，、！!?？]+$"#,
                                       with: "", options: .regularExpression)
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if s == before { break }
        }

        // 12) 首尾装饰符号（㊣↖↘ღ♥※ 这类），中间的不动
        let decorations = CharacterSet(charactersIn: "㊣↖↗↘↙♥♡ღ☆★♪♬✿❀※●○◆◇■□◎◇☆★")
            .union(.punctuationCharacters).union(.symbols).union(.whitespacesAndNewlines)
        s = s.trimmingCharacters(in: decorations)

        // 洗得太狠（只剩一两个字，或干脆空了）就不用它，退回原名
        if s.count < 2 { return raw.trimmingCharacters(in: .whitespacesAndNewlines) }
        return s
    }

    /// 搜索候选词：洗干净的名字 → 去中段卷话区间 → 去尾部集号/括号 → 只取第一个分隔符之前 → 繁转简
    static func keywordCandidates(_ raw: String, parent: String? = nil) -> [String] {
        let base = cleanedKeyword(raw)
        var out: [String] = []

        func add(_ s: String) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.count >= 2, !out.contains(t) { out.append(t) }
        }

        add(base)

        // 名字本身只是「第二部 / 番外 / 第一季」这种卷标时，用上层文件夹名去搜
        if let parent = parent {
            let pClean = cleanedKeyword(parent)
            if pClean.count >= 2, !pClean.contains(base), !base.contains(pClean) {
                add(pClean)
                add(pClean + " " + base)
            }
        }
        // 去掉夹在中间或尾巴上的卷话区间：狂徒法则1-10 悲伤的拳头 → 狂徒法则 悲伤的拳头
        var noRange = base.replacingOccurrences(of: #"[0-9]{1,4}[\s]*[-~至][\s]*[0-9]{1,4}[\s]*(话|話|集|季|卷)?"#,
                                               with: "", options: .regularExpression)
        noRange = noRange.replacingOccurrences(of: #"[\s]{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        add(noRange)

        // 去尾部一个孤立的数字（暴君会长的娇媳们2、该死的家伙8、【未】…36392）
        let noTailNum = noRange.replacingOccurrences(of: #"[0-9]{1,5}[\s]*$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        add(noTailNum)

        // 去尾部括号水印（(墨迹)、(美眸)、(不良房东)）——括号里带「季/部/篇/话」的跳过
        if let r = noTailNum.range(of: #"[\(（][^\)）]{1,12}[\)）][\s]*$"#, options: .regularExpression) {
            let inside = noTailNum[r]
            if !inside.contains("季") && !inside.contains("部") && !inside.contains("篇") && !inside.contains("话") {
                add(String(noTailNum[noTailNum.startIndex..<r.lowerBound]))
            }
        }

        // 副标题：取第一个分隔符之前那一段（傀儡-房东俏女儿：1-69话… → 傀儡）
        var head = base
        for sep in ["：", ":", " - ", "—", "-", " "] {
            if let r = head.range(of: sep), head.distance(from: head.startIndex, to: r.lowerBound) >= 2 {
                head = String(head[head.startIndex..<r.lowerBound])
                add(head)
                break
            }
        }

        // 繁体转简体再试一次（販賣機 / 結婚 / 海灘 这类站点多是简体）
        if !base.isEmpty {
            let m = NSMutableString(string: base) as CFMutableString
            if CFStringTransform(m, nil, "Hant-Hans" as CFString, false) {
                let simp = (m as String).trimmingCharacters(in: .whitespacesAndNewlines)
                if simp != base { add(simp) }
            }
        }

        return Array(out.prefix(5))
    }

    /// 小工具：有些规则要连写几遍才干净，单独拆出来方便读
    private static func replaceOccurrencesSafe(pattern: String, in s: inout String) {
        s = s.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
    }

    /// 两个名字有多像：去掉标点空格后按字符重叠算覆盖率（0~1）
    static func nameSimilarity(_ a: String, _ b: String) -> Double {
        func norm(_ s: String) -> [Character] {
            Array(s.filter { $0.isLetter || $0.isNumber })
        }
        let x = norm(cleanedKeyword(a)), y = norm(b)
        guard x.count >= 2, y.count >= 2 else { return 0 }
        var pool: [Character: Int] = [:]
        for c in x { pool[c, default: 0] += 1 }
        var common = 0
        for c in y where (pool[c] ?? 0) > 0 {
            common += 1
            pool[c]! -= 1
        }
        guard common >= 2 else { return 0 }
        let cover = Double(common) / Double(min(x.count, y.count))
        let dice = Double(2 * common) / Double(x.count + y.count)
        return max(cover, dice)
    }

    /// 用首页的域名 + /comic/<拼音>.html 直接进详情页抓封面
    @MainActor
    private func crawlPinyin(keyword: String, item: FileItem, home: URL, loc: FnLocator) async -> Outcome {
        let slug = Self.pinyinSlug(keyword)
        guard !slug.isEmpty, slug.contains("-") || slug.count > 1 else {
            return .notFound("拼音页也猜不出网址（\(keyword)）")
        }
        var comps = URLComponents(url: home, resolvingAgainstBaseURL: false)
        comps?.path = "/comic/\(slug).html"
        comps?.query = nil
        guard let pageURL = comps?.url else { return .notFound("拼音页网址拼不出来") }

        // 打开详情页（不等搜索框，这页没有）
        webView.load(URLRequest(url: pageURL))
        _ = await waitJS("document.readyState === 'complete'", timeout: 10)
        try? await Task.sleep(nanoseconds: 200_000_000)
        await dismissPopupFallback()

        // 详情页 404 会被站里重定向走，这里看地址和标题
        let finalHref = (await js("location.href") as? String) ?? ""
        if finalHref.isEmpty { return .notFound("拼音页打不开（\(pageURL.path)）") }

        await scrollThrough()

        let find = """
        (function(){
          function pickImg(root){
            if (!root) return null;
            if (root.tagName === 'IMG') return root;
            var imgs = root.querySelectorAll ? root.querySelectorAll('picture img, img') : [];
            for (var i = 0; i < imgs.length; i++) return imgs[i];
            return null;
          }
          var el = \(loc.cover.isEmpty ? "null" : "document.querySelector(\(jsQuote(loc.cover)))");
          var img = pickImg(el);
          if (!img) {
            var all = document.querySelectorAll('picture img, .comic-cover img, img');
            for (var k = 0; k < all.length; k++) {
              var r = all[k].getBoundingClientRect();
              if (all[k].naturalWidth > 120 && r.width > 80 && r.height > 100) { img = all[k]; break; }
            }
          }
          if (!img) return '';
          return img.getAttribute('src') || img.currentSrc || '';
        })()
        """
        let src = (await js(find) as? String) ?? ""
        guard let imgURL = URL(string: src), imgURL.scheme?.hasPrefix("http") == true else {
            return .notFound("拼音页没有封面（\(pageURL.lastPathComponent)）")
        }
        // 拼音页也核对标题（拼音猜错会落到别的漫画上）
        if let bad = await verifyTitle(keyword: keyword, item: item, coverSel: loc.cover) {
            return bad
        }
        var why = ""
        let direct = await httpData(imgURL, referer: pageURL)
        if let data = direct.0,
           let img = UIImage(data: data), let jpg = img.jpegData(compressionQuality: 0.92) {
            return await save(jpg, item: item)
        }
        if direct.0 == nil { why = direct.1 } else { why = "直下拿到的不是图片" }

        if let jpg = await snapshotCover(sel: loc.cover, imgSrc: src) {
            return await save(jpg, item: item)
        }
        why += "；截取网页画面失败"

        let shot = await canvasData(imgURL)
        if let data = shot.0,
           let img = UIImage(data: data), let jpg = img.jpegData(compressionQuality: 0.92) {
            return await save(jpg, item: item)
        }
        why += "；网页取像素失败：\(shot.1)"
        return .failed("拼音页找到封面但没下下来：\(why)")
    }

    /// 定位没给弹窗选择器时的兜底：点几个常见关闭按钮
    @MainActor
    private func dismissPopupFallback() async {
        let code = """
        (function(){
          var sels = ['#cancel','.dialog-footer #cancel','a.searClose','.close','.dialog-close'];
          var n = 0;
          for (var i = 0; i < sels.length; i++) {
            var el = document.querySelector(sels[i]);
            if (el) { var r = el.getBoundingClientRect(); if (r.width > 0) { el.click(); n++; } }
          }
          return n;
        })()
        """
        _ = await js(code)
    }

    /// 最后兜底：把网页上那张封面滚到屏幕中间，截整屏再裁出封面那块
    @MainActor
    private func snapshotCover(sel: String, imgSrc: String) async -> Data? {
        let pre = """
        (function(){
          var el = document.querySelector(\(jsQuote(sel)));
          if (!el) {
            var imgs = document.querySelectorAll('img');
            for (var i = 0; i < imgs.length; i++) {
              if (imgs[i].getAttribute('src') === \(jsQuote(imgSrc)) && imgs[i].naturalWidth > 100) { el = imgs[i]; break; }
            }
          }
          if (!el) return '0';
          el.scrollIntoView({block:'center', inline:'center'});
          return '1';
        })()
        """
        guard ((await js(pre) as? String) ?? "0") == "1" else { return nil }
        try? await Task.sleep(nanoseconds: 150_000_000)

        let box = """
        (function(){
          var el = document.querySelector(\(jsQuote(sel)));
          if (!el) {
            var imgs = document.querySelectorAll('img');
            for (var i = 0; i < imgs.length; i++) {
              if (imgs[i].getAttribute('src') === \(jsQuote(imgSrc)) && imgs[i].naturalWidth > 100) { el = imgs[i]; break; }
            }
          }
          if (!el) return null;
          var r = el.getBoundingClientRect();
          var W = window.innerWidth, H = window.innerHeight;
          return [r.left / W, r.top / H, r.width / W, r.height / H];
        })()
        """
        guard let arr = await js(box) as? [NSNumber], arr.count >= 4 else { return nil }

        let shot: UIImage? = await withCheckedContinuation { (cont: CheckedContinuation<UIImage?, Never>) in
            webView.takeSnapshot(with: nil) { image, _ in
                cont.resume(returning: image)
            }
        }
        guard let full = shot, let cg = full.cgImage else { return nil }

        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        let x = max(0, CGFloat(truncating: arr[0]) * W)
        let y = max(0, CGFloat(truncating: arr[1]) * H)
        let w = min(CGFloat(truncating: arr[2]) * W, W - x)
        let h = min(CGFloat(truncating: arr[3]) * H, H - y)
        guard w > 8, h > 8, W > 1, H > 1 else { return nil }

        guard let cropped = cg.cropping(to: CGRect(x: x, y: y, width: w, height: h)) else { return nil }
        return UIImage(cgImage: cropped).jpegData(compressionQuality: 0.92)
    }

    // MARK: - 页面操作

    @MainActor
    private func loadHome(_ url: URL) async {
        webView.load(URLRequest(url: url))
        _ = await waitJS("document.readyState === 'complete'", timeout: 12)
        _ = await waitJS("(\(Self.inputFindJS)) !== null", timeout: 6)

        // 有的模板是点顶部放大镜之后才把搜索框塞进 DOM
        if (await js("(\(Self.inputFindJS)) !== null") as? Bool) != true {
            let toggle = """
            (function(){
              var sels = ['a.icon.serch','a.icon.search','a.serch','.searBtn','a.searchBtn','.search-icon'];
              for (var i = 0; i < sels.length; i++) {
                var el = document.querySelector(sels[i]);
                if (el) { el.click(); return sels[i]; }
              }
              return '';
            })()
            """
            _ = await js(toggle)
            _ = await waitJS("(\(Self.inputFindJS)) !== null", timeout: 3)
        }
        await dismissPopup()
    }

    /// 页面到底加载成了什么（失败时给用户看，方便下次定位）
    @MainActor
    private func pageDiag() async -> String {
        let script = """
        (function(){
          var u = location.href || '';
          var t = document.title || '';
          var inputs = document.querySelectorAll('input').length;
          var forms = document.forms.length;
          var imgs = document.querySelectorAll('img').length;
          var body = (document.body && document.body.innerText || '').replace(/\\s+/g,' ').slice(0,60);
          return '地址=' + u + '｜标题=' + t + '｜input数=' + inputs + '｜form数=' + forms + '｜图片数=' + imgs + '｜正文=' + body;
        })()
        """
        let s = (await js(script) as? String) ?? "（取不到页面信息，可能根本没加载出来）"
        return s
    }

    /// 关掉进页面弹窗：点「回头再说」#cancel
    @MainActor
    private func dismissPopup() async {
        for _ in 0..<3 {
            let script = """
            (function(){
              var b = document.querySelector('#cancel');
              if (b) { b.click(); return 1; }
              var d = document.querySelector('.dialog-footer');
              if (d) { var c = d.querySelector('#cancel'); if (c) { c.click(); return 1; } }
              return 0;
            })()
            """
            let v = (await js(script) as? NSNumber)?.intValue ?? 0
            if v == 1 { try? await Task.sleep(nanoseconds: 150_000_000) } else { break }
        }
    }

    /// 让封面图真的加载出来：已经解码就直接返回；没解码就滚到它那儿继续等，最多 5 轮
    @MainActor
    private func waitCoverReady(_ sel: String) async {
        guard !sel.isEmpty else { return }
        let probe = """
        (function(){
          var el = document.querySelector(\(jsQuote(sel)));
          if (!el) return 1;
          var imgs = (el.tagName === 'IMG') ? [el] : el.querySelectorAll('picture img, img');
          for (var i = 0; i < imgs.length; i++) {
            if (imgs[i].complete && imgs[i].naturalWidth > 100) return 1;
          }
          el.scrollIntoView({block:'center'});
          return 0;
        })()
        """
        for _ in 0..<5 {
            if ((await js(probe) as? NSNumber)?.intValue ?? 0) == 1 { return }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
    }

    /// 分几段滚到底再回顶部
    @MainActor
    private func scrollThrough() async {
        _ = await js("window.scrollTo(0,0)")
        try? await Task.sleep(nanoseconds: 120_000_000)
        for _ in 0..<8 {
            let script = """
            (function(){
              var el = document.scrollingElement || document.documentElement;
              var before = el.scrollTop;
              window.scrollBy(0, Math.max(400, window.innerHeight * 0.85));
              var after = (document.scrollingElement || document.documentElement).scrollTop;
              return after > before ? 1 : 0;
            })()
            """
            let moved = (await js(script) as? NSNumber)?.intValue ?? 0
            try? await Task.sleep(nanoseconds: 150_000_000)
            if moved == 0 { break }
        }
        _ = await js("window.scrollTo(0,0)")
        try? await Task.sleep(nanoseconds: 150_000_000)
    }

    // MARK: - 取封面 JS

    /// 找搜索框：先认站点原来的 #searInput，再兜底几个常见写法
    static let inputFindJS = """
    (function(){
      return document.querySelector('#searInput')
          || document.querySelector('input.searInput')
          || document.querySelector('input[name="key"]')
          || document.querySelector('input[type="search"]');
    })()
    """

    private static let extractJS = """
    (function(){
      function cssPath(el){
        if (!el || el.nodeType !== 1) return '';
        if (el.id) { try { return '#' + CSS.escape(el.id); } catch(e) {} }
        var parts = [], n = 0, cur = el;
        while (cur && cur.nodeType === 1 && n < 8) {
          var s = cur.tagName.toLowerCase();
          if (cur.classList && cur.classList.length) { s += '.' + CSS.escape(cur.classList[0]); }
          var p = cur.parentElement;
          if (p) { s += ':nth-child(' + (Array.prototype.indexOf.call(p.children, cur) + 1) + ')'; }
          parts.unshift(s);
          if (cur.tagName === 'BODY') break;
          cur = p; n++;
        }
        return parts.join(' > ');
      }
      function pick(el) {
        var attrs = ['src','data-src','data-original','data-lazy','data-lazy-src','data-src-lazy','data-url'];
        for (var k = 0; k < attrs.length; k++) {
          var v = el.getAttribute && el.getAttribute(attrs[k]);
          if (v && !/blank|placeholder|loading|1px|pixel|data:image/i.test(v)) return v;
        }
        var cs = el.currentSrc || '';
        if (cs && !/blank|placeholder|loading|1px|pixel|data:image/i.test(cs)) return cs;
        var s = el.getAttribute && el.getAttribute('src');
        if (s && !/blank|placeholder|loading|1px|pixel|data:image/i.test(s)) return s;
        return '';
      }
      var sels = ['a.ImgA picture img','a.ImgA img','.col_3_1 li a.ImgA img','picture img','.col_3_1 li img','img'];
      for (var si = 0; si < sels.length; si++) {
        var list = document.querySelectorAll(sels[si]);
        for (var i = 0; i < list.length; i++) {
          var el = list[i];
          var u = pick(el);
          if (!u) continue;
          if (/logo|icon|avatar|banner/i.test(u)) continue;
          var a = el.closest ? el.closest('a') : null;
          return {
            src: new URL(u, location.href).href,
            alt: el.getAttribute('alt') || '',
            title: (a && a.getAttribute('title')) || '',
            sel: cssPath(el),
            w: el.naturalWidth || 0,
            h: el.naturalHeight || 0
          };
        }
      }
      return null;
    })()
    """

    // MARK: - 下载通道

    @MainActor
    private func httpData(_ url: URL, referer: URL?) async -> (Data?, String) {
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue(ua.isEmpty ? uaFallback : ua, forHTTPHeaderField: "User-Agent")
        if let referer { req.setValue(referer.absoluteString, forHTTPHeaderField: "Referer") }
        req.setValue("image/avif,image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")

        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        for (k, v) in HTTPCookie.requestHeaderFields(with: cookies) {
            req.setValue(v, forHTTPHeaderField: k)
        }

        do {
            let (data, resp) = try await Self.imageSession.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 && data.count > 4096 { return (data, "HTTP 200") }
            if data.count <= 4096 { return (nil, "HTTP \(code)，只回来 \(data.count) 字节（多半是占位图）") }
            return (nil, "HTTP \(code)")
        } catch {
            return (nil, "直连失败：\(error.localizedDescription)")
        }
    }

    /// 把图片地址单独当网页打开（同源），用 canvas 取原始像素
    @MainActor
    private func canvasData(_ url: URL) async -> (Data?, String) {
        // 初始化时可能还没有 key window，这里再挂一次，保证离屏网页真的被渲染、canvas 能取到像素
        if offscreen.superview == nil, let w = fnKeyWindow() {
            offscreen.frame = CGRect(x: -4000, y: -4000, width: 390, height: 640)
            w.addSubview(offscreen)
        }
        offscreen.load(URLRequest(url: url))
        let ok = await waitJS("document.images.length > 0 && document.images[0].complete && document.images[0].naturalWidth > 0",
                              timeout: 7, on: offscreen)
        guard ok else { return (nil, "图片单独打开后 7 秒还没加载完") }

        let script = """
        (function(){
          var i = document.images[0];
          if (!i) return 'NOIMG';
          if (!i.complete || !i.naturalWidth) return 'LOADING';
          var w = i.naturalWidth, h = i.naturalHeight;
          var m = Math.max(w, h), s = m > 2400 ? 2400 / m : 1;
          var c = document.createElement('canvas');
          c.width = Math.max(1, Math.round(w * s));
          c.height = Math.max(1, Math.round(h * s));
          var x = c.getContext('2d');
          x.fillStyle = '#ffffff';
          x.fillRect(0, 0, c.width, c.height);
          x.drawImage(i, 0, 0, c.width, c.height);
          try { return c.toDataURL('image/jpeg', 0.92); }
          catch (e) { return 'ERR:' + e.message; }
        })()
        """
        guard let s = await js(script, on: offscreen) as? String else { return (nil, "网页里没取到数据") }
        if s == "NOIMG" { return (nil, "图片页里没有 img 元素") }
        if s == "LOADING" { return (nil, "图片还没解码完") }
        if s.hasPrefix("ERR:") { return (nil, "画布被浏览器拦了（跨域）") }
        guard let comma = s.firstIndex(of: ",") else { return (nil, "返回的不是图片数据") }
        let b64 = String(s[s.index(after: comma)...])
        guard let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), data.count > 4096 else {
            return (nil, "取到的像素数据太小")
        }
        return (data, "ok")
    }

    // MARK: - 写盘

    @MainActor
    private func save(_ jpg: Data, item: FileItem) async -> Outcome {
        guard let srv = self.server else { return .failed("共享连接丢失") }
        let imgDir = FnUtils.join(FnUtils.parentPath(item.path), "图片")
        guard await SMBStore.shared.ensureFolder(server: srv, password: password, path: imgDir) else {
            return .failed("建不了「图片」文件夹：\(imgDir)")
        }
        let base = (item.name as NSString).deletingPathExtension
        let target = FnUtils.join(imgDir, base + ".jpg")
        do {
            try await SMBStore.shared.writeOverwrite(server: srv, password: password, data: jpg, to: target)
        } catch {
            return .failed("写 NAS 失败：\(error.localizedDescription)")
        }
        _ = CoverStore.shared.save(jpg, share: srv.share, path: target)
        coverDirCache[imgDir, default: []].insert((base + ".jpg").lowercased())
        return .ok
    }

    // MARK: - 断点续跑

    /// NAS 上「同目录/图片/<包名>.jpg」是不是已经有【能用的】封面。
    /// 不看目录清单就下结论——清单可能是旧的、文件可能是 0 字节或坏图，
    /// 所以真去读文件头：只有确是 JPG/PNG/WEBP 且大于 500 字节才算「有封面」
    private func coverExists(item: FileItem, server srv: ServerConfig) async -> Bool {
        let dir = FnUtils.join(FnUtils.parentPath(item.path), "图片")
        let base = (item.name as NSString).deletingPathExtension
        let stem = base.lowercased()

        // 清单只用来挑候选，不当结论
        let listing: [String]
        if let c = coverDirCache[dir] {
            listing = Array(c)
        } else {
            let list = (try? await SMBStore.shared.list(server: srv, password: password, path: dir)) ?? []
            let names = Set(list.filter { !$0.isDirectory }.map { $0.name.lowercased() })
            coverDirCache[dir] = names
            listing = Array(names)
        }

        var cands = listing.filter { n in
            guard ["jpg", "jpeg", "png", "webp"].contains((n as NSString).pathExtension) else { return false }
            return (n as NSString).deletingPathExtension == stem
        }
        // 清单里没有（或本来就没有这个目录）也要硬探一次 .jpg，防止清单过期
        if cands.isEmpty { cands = [(base + ".jpg").lowercased()] }

        for name in cands {
            let path = FnUtils.join(dir, name)
            if await coverFileIsImage(path: path, server: srv) { return true }
        }
        return false
    }

    /// 真读前 64KB：存在、不是 0 字节、文件头确是图片才算数
    private func coverFileIsImage(path: String, server srv: ServerConfig) async -> Bool {
        guard let data = try? await SMBStore.shared.readData(server: srv, password: password,
                                                             path: path, maxSize: 64 * 1024),
              data.count > 500 else { return false }
        if data.starts(with: [0xFF, 0xD8]) { return true }                  // jpg
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return true }      // png
        if data.count > 12, data.starts(with: [0x52, 0x49, 0x46, 0x46]),
           Array(data[8..<12]) == [0x57, 0x45, 0x42, 0x50] { return true }  // webp(RIFF....WEBP)
        return false
    }

    private func doneKey(_ server: ServerConfig, _ folder: String) -> String {
        "fn.comicCover.done.\(server.id).\(folder)"
    }

    private func loadDone(server: ServerConfig, folder: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: doneKey(server, folder)) ?? [])
    }

    private func markDone(_ name: String, server: ServerConfig, folder: String) {
        let key = doneKey(server, folder)
        var arr = UserDefaults.standard.stringArray(forKey: key) ?? []
        if !arr.contains(name) {
            arr.append(name)
            UserDefaults.standard.set(arr, forKey: key)
        }
    }

    // MARK: - 工具

    private func normalizeHome(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        if !s.hasSuffix("/") { s += "/" }
        guard let u = URL(string: s), u.host != nil else { return nil }
        return u
    }

    @MainActor
    private func waitJS(_ cond: String, timeout: Double, on view: WKWebView? = nil) async -> Bool {
        let target = view ?? webView
        let deadline = Date().addingTimeInterval(timeout)
        let wrapped = "(function(){try{return (\(cond)) ? 1 : 0;}catch(e){return 0;}})()"
        while Date() < deadline {
            if cancelled { return false }
            if let n = await js(wrapped, on: target) as? NSNumber, n.intValue == 1 { return true }
            // 轮询间隔缩短：条件一成立就立刻往下走，不再固定等
            try? await Task.sleep(nanoseconds: 110_000_000)
        }
        return false
    }

    @MainActor
    private func js(_ code: String, on view: WKWebView? = nil) async -> Any? {
        let target = view ?? webView
        return await withCheckedContinuation { (cont: CheckedContinuation<Any?, Never>) in
            target.evaluateJavaScript(code) { value, _ in
                cont.resume(returning: value)
            }
        }
    }

    /// 变成 JS 字符串字面量（带引号）
    private func jsQuote(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s], options: [])) ?? Data()
        let arr = String(data: data, encoding: .utf8) ?? "[\"\"]"
        // ["abc"] → "abc"
        return String(arr.dropFirst().dropLast())
    }
}
