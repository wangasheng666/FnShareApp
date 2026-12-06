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
/// 下载走两条通道：
///   ① 直下：URLSession 带网页 UA + Referer + 网页 Cookie；
///   ② 兜底：把封面地址单独当网页打开（同源），用 canvas 取原始像素再转 base64。
/// 图床反爬掐连接时，第 ② 条靠 WebKit 自己的网络栈，成功率明显高于直下。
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
    @Published var fatal = ""

    /// 完成一轮后回调（BrowseView 用它刷新卡片）
    var onFinish: (() -> Void)?

    let webView: WKWebView
    private let offscreen: WKWebView
    private var ua = ""
    private var cancelled = false
    private var job: Task<Void, Never>?

    private var server: ServerConfig?
    private var password = ""
    private var folder = ""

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
               archives: [FileItem], home: String, skipDone: Bool) {
        guard !running else { return }
        self.server = server
        self.password = password
        self.folder = folder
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
        running = true

        let doneSet = skipDone ? loadDone(server: server, folder: folder) : []
        job = Task { @MainActor in
            await self.run(archives: archives, home: home, doneSet: doneSet)
        }
    }

    func stop() {
        cancelled = true
        job?.cancel()
    }

    // MARK: - 主循环

    @MainActor
    private func run(archives: [FileItem], home: String, doneSet: Set<String>) async {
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

        if (await js("(\(Self.inputFindJS)) !== null") as? Bool) != true {
            let diag = await pageDiag()
            fatal = "首页没找到搜索框。\(diag)"
            return
        }

        for (i, item) in archives.enumerated() {
            if cancelled { break }
            current = item.name
            doneCount = i

            if doneSet.contains(item.name) {
                skipCount += 1
                continue
            }

            let keyword = (item.name as NSString).deletingPathExtension
            let outcome = await crawl(keyword: keyword, item: item, home: homeURL)

            switch outcome {
            case .ok:
                okCount += 1
                markDone(item.name, server: srv, folder: folder)
                append(name: item.name, ok: true, msg: "已保存")
            case .notFound(let why):
                notFoundCount += 1
                append(name: item.name, ok: false, msg: why)
            case .failed(let why):
                failCount += 1
                append(name: item.name, ok: false, msg: why)
            }
            doneCount = i + 1

            if cancelled { break }
            try? await Task.sleep(nanoseconds: 900_000_000)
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
        return .failed(why)
    }

    // MARK: - 页面操作

    @MainActor
    private func loadHome(_ url: URL) async {
        webView.load(URLRequest(url: url))
        _ = await waitJS("document.readyState === 'complete'", timeout: 30)
        _ = await waitJS("(\(Self.inputFindJS)) !== null", timeout: 12)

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
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            _ = await waitJS("(\(Self.inputFindJS)) !== null", timeout: 6)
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
            if v == 1 { try? await Task.sleep(nanoseconds: 350_000_000) } else { break }
        }
    }

    /// 分几段滚到底再回顶部
    @MainActor
    private func scrollThrough() async {
        _ = await js("window.scrollTo(0,0)")
        try? await Task.sleep(nanoseconds: 200_000_000)
        for _ in 0..<14 {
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
            try? await Task.sleep(nanoseconds: 320_000_000)
            if moved == 0 { break }
        }
        _ = await js("window.scrollTo(0,0)")
        try? await Task.sleep(nanoseconds: 300_000_000)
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
        req.timeoutInterval = 20
        req.setValue(ua.isEmpty ? uaFallback : ua, forHTTPHeaderField: "User-Agent")
        if let referer { req.setValue(referer.absoluteString, forHTTPHeaderField: "Referer") }
        req.setValue("image/avif,image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")

        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        for (k, v) in HTTPCookie.requestHeaderFields(with: cookies) {
            req.setValue(v, forHTTPHeaderField: k)
        }

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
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
                              timeout: 20, on: offscreen)
        guard ok else { return (nil, "图片单独打开后 20 秒还没加载完") }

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
        return .ok
    }

    // MARK: - 断点续跑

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
            try? await Task.sleep(nanoseconds: 280_000_000)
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
