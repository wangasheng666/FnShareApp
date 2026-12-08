import SwiftUI
import UIKit
import WebKit

/// 「添加链接」用的全屏内置浏览器：地址栏 + 打开、多网站标签（自动保存）、一键提取当前网页地址，
/// 并内置一层「净化」：去掉浮在页面上的广告层，拦掉滑动/误触时被脚本强行带去的外站跳转
final class CrawlLinkBrowserModel: NSObject, ObservableObject, WKNavigationDelegate {

    struct Tab: Identifiable {
        let id = UUID()
        var url: String = ""
        var title: String = "新标签"

        /// 标签上的文字：有网页标题就用标题，没有就退成网址 / 新标签
        var label: String {
            if !title.isEmpty { return title }
            if !url.isEmpty { return url }
            return "新标签"
        }
    }

    private struct SavedTab: Codable {
        var url: String
        var title: String
    }

    /// 网页身份：有些站只对「手机」给内容，平板上默认按桌面 UA 请求会白屏 / 403
    enum UA: String, CaseIterable {
        case iphone, ipad, desktop
        var title: String {
            switch self {
            case .iphone: return "手机（推荐）"
            case .ipad: return "平板"
            case .desktop: return "桌面电脑"
            }
        }
        var value: String {
            switch self {
            case .iphone:
                return "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
            case .ipad:
                return "Mozilla/5.0 (iPad; CPU OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
            case .desktop:
                return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
            }
        }
    }

    private static let tabsKey = "fn.crawl.browser.tabs"
    private static let selKey = "fn.crawl.browser.selected"
    private static let filterKey = "fn.crawl.browser.filter"
    private static let uaKey = "fn.crawl.browser.ua"

    @Published var tabs: [Tab] = [Tab()]
    @Published var selected: UUID = UUID()
    @Published var address: String = ""
    @Published var current: String = ""
    @Published var loading = false
    @Published var progress: Double = 0
    @Published var note: String = ""
    @Published var canGoBack = false
    /// 净化开关：默认开，关掉后网页不做任何删改，脚本跳转也全放行
    @Published var filterEnabled: Bool = true
    /// 当前网页身份（默认手机）
    @Published var uaKind: UA = .iphone

    let web: WKWebView
    /// 用户在漫画爬取面板里填的「广告定位」代码（CSS 选择器），命中即屏蔽
    let adSelectors: [String]
    private var obs: NSKeyValueObservation?
    /// https 失败时自动换 http 再试一次（不少漫画站还是 http）
    private var httpRetried = false
    /// 我们自己主动 load 的地址：判决时放行（否则会被当成脚本跳转拦掉）
    private var selfLoadTarget: String?

    init(adSelectors: [String] = []) {
        self.adSelectors = adSelectors
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        // 平板默认会按桌面版排版，这条强制回手机版（有站点桌面版直接白屏）
        cfg.defaultWebpagePreferences.preferredContentMode = .mobile
        let userScript = WKUserScript(source: CrawlLinkBrowserModel.cleanScript,
                                      injectionTime: .atDocumentStart,
                                      forMainFrameOnly: true)
        cfg.userContentController.addUserScript(userScript)
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 780), configuration: cfg)
        super.init()
        web.navigationDelegate = self
        web.allowsBackForwardNavigationGestures = true
        if let raw = UserDefaults.standard.string(forKey: Self.uaKey),
           let k = UA(rawValue: raw) {
            uaKind = k
        }
        // 用 Safari 的手机 UA，避免站点把 App 内置浏览器当成不支持的客户端
        web.customUserAgent = uaKind.value
        obs = web.observe(\.estimatedProgress, options: [.new]) { [weak self] w, _ in
            let p = w.estimatedProgress
            Task { @MainActor in self?.progress = p }
        }
        if let raw = UserDefaults.standard.object(forKey: Self.filterKey) as? Bool {
            filterEnabled = raw
        }
        restoreTabs()
    }

    deinit { obs?.invalidate() }

    // MARK: 标签（会存下来，下次点开还在）

    private func restoreTabs() {
        guard let d = UserDefaults.standard.data(forKey: Self.tabsKey),
              let arr = try? JSONDecoder().decode([SavedTab].self, from: d),
              !arr.isEmpty else {
            selected = tabs[0].id
            return
        }
        tabs = arr.map { Tab(url: $0.url, title: $0.title) }
        let idx = UserDefaults.standard.integer(forKey: Self.selKey)
        let i = (idx >= 0 && idx < tabs.count) ? idx : 0
        selected = tabs[i].id
    }

    func saveTabs() {
        let arr = tabs.map { SavedTab(url: $0.url, title: $0.title) }
        if let d = try? JSONEncoder().encode(arr) {
            UserDefaults.standard.set(d, forKey: Self.tabsKey)
        }
        let idx = tabs.firstIndex(where: { $0.id == selected }) ?? 0
        UserDefaults.standard.set(idx, forKey: Self.selKey)
    }

    var selectedTab: Tab? {
        tabs.first(where: { $0.id == selected })
    }

    /// 打开全屏时：优先回到上次看的那一页；没有再用面板里已有的网址
    func openOnAppear(_ start: String) {
        if let t = selectedTab, !t.url.isEmpty {
            load(t.url, reuseTab: t.id)
        } else if !start.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            load(start, reuseTab: tabs[0].id)
        }
    }

    func addTab() {
        let t = Tab()
        tabs.append(t)
        selected = t.id
        address = ""
        current = ""
        note = ""
        web.load(URLRequest(url: URL(string: "about:blank")!))
        saveTabs()
    }

    func closeTab(_ id: UUID) {
        guard tabs.count > 1 else { return }
        let idx = tabs.firstIndex(where: { $0.id == id }) ?? 0
        tabs.removeAll { $0.id == id }
        let ni = min(idx, tabs.count - 1)
        selected = tabs[ni].id
        let u = tabs[ni].url
        if u.isEmpty {
            address = ""
            current = ""
            web.load(URLRequest(url: URL(string: "about:blank")!))
        } else {
            load(u)
        }
        saveTabs()
    }

    func select(_ id: UUID) {
        guard id != selected else { return }
        selected = id
        saveTabs()
        if let t = tabs.first(where: { $0.id == id }) {
            if t.url.isEmpty {
                address = ""
                current = ""
                note = ""
                web.load(URLRequest(url: URL(string: "about:blank")!))
            } else {
                load(t.url)
            }
        }
    }

    // MARK: 打开网址

    /// 地址栏「打开」：当前标签是空的就填进去，否则开一个新标签（这样能留着上一个网站）
    func openFromBar() {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        if let t = selectedTab, t.url.isEmpty {
            load(normalize(raw), reuseTab: t.id)
        } else {
            let s = normalize(raw)
            let t = Tab(url: s, title: hostOf(s))
            tabs.append(t)
            selected = t.id
            load(s)
        }
    }

    func load(_ raw: String, reuseTab: UUID? = nil) {
        let s = normalize(raw)
        guard let url = URL(string: s) else { return }
        httpRetried = false
        note = ""
        current = s
        address = s
        loading = true
        selfLoadTarget = s
        if let id = reuseTab, let i = tabs.firstIndex(where: { $0.id == id }) {
            tabs[i].url = s
            tabs[i].title = "加载中…"
        } else if let i = tabs.firstIndex(where: { $0.id == selected }) {
            if tabs[i].url.isEmpty {
                tabs[i].url = s
                tabs[i].title = "加载中…"
            }
        }
        saveTabs()
        web.load(URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 25))
    }

    func reload() {
        if web.url?.absoluteString.hasPrefix("http") == true {
            loading = true
            note = ""
            web.reload()
        } else if !current.isEmpty {
            load(current)
        }
    }

    func goBack() {
        if web.canGoBack { web.goBack() }
    }

    private func normalize(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("http://") || s.hasPrefix("https://") { return s }
        if s.hasPrefix("//") { return "https:" + s }
        return "https://" + s
    }

    private func hostOf(_ raw: String) -> String {
        URL(string: normalize(raw))?.host ?? "新标签"
    }

    func syncFromWeb() {
        guard let u = web.url?.absoluteString, u.hasPrefix("http") else { return }
        current = u
        address = u
        canGoBack = web.canGoBack
        if let i = tabs.firstIndex(where: { $0.id == selected }) {
            tabs[i].url = u
            let t = web.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            tabs[i].title = t.isEmpty ? (web.url?.host ?? "未命名") : t
        }
        saveTabs()
    }

    // MARK: 净化

    func toggleFilter() {
        filterEnabled.toggle()
        UserDefaults.standard.set(filterEnabled, forKey: Self.filterKey)
        applyFilter()
    }

    func applyFilter() {
        let on = filterEnabled ? "true" : "false"
        let sels = adSelectors.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var json = "[]"
        if let d = try? JSONEncoder().encode(sels), let s = String(data: d, encoding: .utf8) {
            json = s
        }
        web.evaluateJavaScript("window.__fnAdSel = \(json); window.__fnFilter = \(on); if (typeof window.__fnSweep === 'function') { window.__fnSweep(); }")
    }

    /// 换一个「网页身份」并重载当前页：平板上打不开时可以先切「手机」，还不行再切「桌面」对照
    func setUA(_ k: UA) {
        uaKind = k
        UserDefaults.standard.set(k.rawValue, forKey: Self.uaKey)
        web.customUserAgent = k.value
        if let t = selectedTab, !t.url.isEmpty {
            load(t.url, reuseTab: t.id)
        }
    }

    /// 同站判断：只比最后两段域名（www.a.com 和 m.a.com 算同一站）
    static func sameSite(_ a: String, _ b: String) -> Bool {
        func base(_ h: String) -> String {
            let parts = h.lowercased().split(separator: ".")
            if parts.count <= 2 { return h.lowercased() }
            return parts.suffix(2).joined(separator: ".")
        }
        return base(a) == base(b)
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow); return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        // 只放行网页本身，其他 scheme（跳微信/支付宝/App 唤起）一律拦
        if scheme == "about" || scheme == "blob" { decisionHandler(.allow); return }
        guard scheme == "http" || scheme == "https" else {
            DispatchQueue.main.async { self.note = "已拦下外部唤起：\(scheme)" }
            decisionHandler(.cancel); return
        }

        let s = url.absoluteString
        if let t = selfLoadTarget, s == t {
            selfLoadTarget = nil
            decisionHandler(.allow); return
        }

        switch navigationAction.navigationType {
        case .linkActivated, .formSubmitted, .formResubmitted, .backForward, .reload:
            selfLoadTarget = nil
            decisionHandler(.allow); return
        default:
            break
        }

        // 剩下的都是脚本自己发起的跳转：广告劫持、误触弹窗最爱走这条
        if !filterEnabled {
            selfLoadTarget = nil
            decisionHandler(.allow); return
        }
        let curHost = webView.url?.host ?? ""
        let newHost = url.host ?? ""
        selfLoadTarget = nil
        if newHost.isEmpty || curHost.isEmpty || newHost == curHost
            || CrawlLinkBrowserModel.sameSite(curHost, newHost) {
            decisionHandler(.allow); return
        }
        // 用户手指刚点过：即使跳转是脚本发起的（漫画列表 onclick 进详情页常见这么写），也算用户意图，放行
        // 但「点的是广告层」例外：透明劫持方块也算点过，这类一律不放行
        self.adTappedRecently { adTap in
            if adTap {
                DispatchQueue.main.async {
                    self.note = "已拦下广告层跳转：\(newHost)"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                        if self.note.hasPrefix("已拦下广告层跳转") { self.note = "" }
                    }
                }
                decisionHandler(.cancel)
                return
            }
            self.tappedRecently { tapped in
                if tapped {
                    decisionHandler(.allow)
                    return
                }
                DispatchQueue.main.async {
                    self.note = "已拦下自动跳转：\(newHost)"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                        if self.note.hasPrefix("已拦下自动跳转") { self.note = "" }
                    }
                }
                decisionHandler(.cancel)
            }
        }
    }

    /// 页面里 1.5 秒内是不是刚碰过广告层（透明劫持方块、悬浮按钮组这类）
    private func adTappedRecently(_ done: @escaping (Bool) -> Void) {
        web.evaluateJavaScript("(function(){var t = window.__fnAdTapAt || 0; return (Date.now() - t) < 1500 ? 1 : 0;})()") { value, _ in
            let ok = (value as? NSNumber)?.intValue ?? 0
            done(ok == 1)
        }
    }

    /// 页面里 1.2 秒内有没有过真正的点击（由注入脚本打点，只认 click）
    private func tappedRecently(_ done: @escaping (Bool) -> Void) {
        web.evaluateJavaScript("(function(){var t = window.__fnTapAt || 0; return (Date.now() - t) < 1200 ? 1 : 0;})()") { value, _ in
            let ok = (value as? NSNumber)?.intValue ?? 0
            done(ok == 1)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        DispatchQueue.main.async {
            self.loading = true
            self.note = ""
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        DispatchQueue.main.async { self.syncFromWeb() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        DispatchQueue.main.async {
            self.loading = false
            self.progress = 0
            self.syncFromWeb()
            self.applyFilter()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        DispatchQueue.main.async { self.fail(error) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        DispatchQueue.main.async { self.fail(error) }
    }

    private func fail(_ error: Error) {
        loading = false
        canGoBack = web.canGoBack
        // https 打不开就自动试 http（只试一次）
        if !httpRetried, current.hasPrefix("https://") {
            httpRetried = true
            let alt = "http://" + current.dropFirst("https://".count)
            if let u = URL(string: alt) {
                note = "https 打不开，正在改用 http 重试…"
                current = alt
                address = alt
                loading = true
                selfLoadTarget = alt
                web.load(URLRequest(url: u, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 25))
                return
            }
        }
        let msg = (error as NSError).localizedDescription
        note = msg.isEmpty ? "打开失败" : msg
    }

    // MARK: 注入的净化脚本

    /// 进页面就开始干活：按用户填的定位代码精确屏蔽广告块、兜底清理明显的浮层广告、
    /// 把新窗口链接收回当前页、并记录点击时间给原生跳转判决用（不再靠「面积大就砍」，导航条不会被误伤）
    static let cleanScript = """
    (function(){
      if (window.__fnCleanInstalled) { return; }
      window.__fnCleanInstalled = true;
      if (typeof window.__fnFilter === 'undefined') { window.__fnFilter = true; }
      if (!window.__fnAdSel) { window.__fnAdSel = []; }

      // 新窗口/新标签的链接：不掐死，改成在同一个页面里打开（漫画章节常这么写）
      try {
        window.open = function(u){
          try { if (u && typeof u === 'string') { window.location.href = u; } } catch(e){}
          return null;
        };
      } catch(e){}

      // 内置兜底：这类「透明方块网格 + touchend 跳站」的劫持层不靠命名也认得出来
      var BUILTIN_SEL = ['.elnujhul_b', 'div[class*="elnujhul"]'];

      function allSels(){
        return (window.__fnAdSel || []).concat(BUILTIN_SEL);
      }

      // 这一下是不是落在广告层上：命中选择器 / 已被我们藏掉 / 固定在屏幕上且几乎全透明的空壳
      function adHit(el){
        var depth = 0;
        while (el && el.nodeType === 1 && depth < 12) {
          try {
            if (el.getAttribute && el.getAttribute('data-fn-killed')) { return true; }
            var cls = (typeof el.className === 'string' ? el.className : '') || '';
            if (cls.indexOf('elnujhul') >= 0) { return true; }
            var sels = allSels();
            for (var i = 0; i < sels.length; i++) {
              var s = (sels[i] || '').trim();
              if (!s) { continue; }
              try { if (el.matches && el.matches(s)) { return true; } } catch(e) {}
            }
            var cs = window.getComputedStyle(el);
            if (cs && cs.position === 'fixed') {
              var op = parseFloat(cs.opacity);
              if (!isNaN(op) && op <= 0.05 && (el.textContent || '').trim().length === 0) { return true; }
            }
          } catch(e) {}
          el = el.parentElement;
          depth++;
        }
        return false;
      }

      // 记录「刚刚真正点过」，交给原生判断这次跳转是不是用户自己点的。
      // 只认 click：滑动/长按拖动也会触发 touchstart，如果按 touchstart 记时会话，
      // 那种「手指一松就跳走」的劫持层就会被当成人自己点的，等于白拦。
      // 点在广告层上的，单独记到 __fnAdTapAt，原生那边看到它是广告层就一律不放行。
      function markTap(e){ 
        try { if (adHit(e.target)) { window.__fnAdTapAt = Date.now(); return; } } catch(err){}
        window.__fnTapAt = Date.now(); 
      }
      try {
        document.addEventListener('click', markTap, true);
      } catch(e){}

      // 手指落在透明劫持层上：直接把这次抬手吞掉，不让它把页面带到站外
      try {
        document.addEventListener('touchend', function(e){
          try {
            if (!adHit(e.target)) { return; }
            window.__fnAdTapAt = Date.now();
            if (e.cancelable) { e.preventDefault(); }
            e.stopPropagation();
          } catch(err){}
        }, true);
      } catch(e){}

      var ADKEY = /(^|[-_ ])(ad|ads|adv|advert|gg|float|pop|popup|guanggao|banner|sponsor|tuiguang|mask|overlay|dialog|notice)([-_ ]|$)/i;

      function hide(el){
        try {
          el.style.setProperty('display','none','important');
          el.style.setProperty('visibility','hidden','important');
          el.style.setProperty('pointer-events','none','important');
          el.setAttribute('data-fn-killed','1');
        } catch(e){}
      }

      // 用户填的定位代码 + 内置兜底：精确命中才隐藏
      function hideSelectors(){
        var sels = (window.__fnAdSel || []).concat(BUILTIN_SEL);
        for (var i = 0; i < sels.length; i++) {
          var s = (sels[i] || '').trim();
          if (!s) { continue; }
          var list = null;
          try { list = document.querySelectorAll(s); } catch(e) { continue; }
          if (!list) { continue; }
          for (var j = 0; j < list.length; j++) { hide(list[j]); }
        }
      }

      function sweep(){
        if (window.__fnFilter === false) { return; }
        hideSelectors();
        // 兜底只认「类名/ID 明显是广告 + 本身是浮层」，不再按面积砍，普通导航条一律不碰
        var nodes = document.body ? document.body.querySelectorAll('*') : [];
        for (var i = 0; i < nodes.length; i++) {
          var el = nodes[i];
          if (el.getAttribute && el.getAttribute('data-fn-killed')) { continue; }
          var tag = el.tagName;
          if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'LINK' || tag === 'META') { continue; }
          var key = ((el.id || '') + ' ' + (typeof el.className === 'string' ? el.className : '')).toLowerCase();
          if (!ADKEY.test(key)) { continue; }
          var cs = window.getComputedStyle(el);
          if (!cs) { continue; }
          var pos = cs.position;
          if (pos === 'fixed' || pos === 'sticky') { hide(el); continue; }
          var z = parseInt(cs.zIndex, 10);
          if (!isNaN(z) && z >= 1000) { hide(el); continue; }
        }
        var as = document.querySelectorAll('a[target]');
        for (var j = 0; j < as.length; j++) {
          var tg = (as[j].getAttribute('target') || '').toLowerCase();
          if (tg !== '_self') { as[j].setAttribute('target','_self'); }
        }
      }

      window.__fnSweep = sweep;

      var count = 0;
      function tick(){
        sweep();
        count++;
        if (count < 30) { setTimeout(tick, 1000); }
      }
      var trailing = null;
      function later(){
        if (trailing) { return; }
        trailing = setTimeout(function(){ trailing = null; sweep(); }, 250);
      }
      try {
        new MutationObserver(later).observe(document.documentElement, { childList: true, subtree: true });
      } catch(e){}

      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', tick);
      } else {
        tick();
      }
      window.addEventListener('load', function(){ setTimeout(sweep, 300); });
    })();
    """
}

// MARK: - 界面

struct CrawlLinkBrowser: View {
    let startURL: String
    let onPick: (String) -> Void

    @StateObject private var m: CrawlLinkBrowserModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var addrFocused: Bool

    private let bar = Color(red: 0.09, green: 0.09, blue: 0.10)

    init(startURL: String, adSelectors: [String] = [], onPick: @escaping (String) -> Void) {
        self.startURL = startURL
        self.onPick = onPick
        _m = StateObject(wrappedValue: CrawlLinkBrowserModel(adSelectors: adSelectors))
    }

    var body: some View {
        ZStack {
            Color(red: 0.06, green: 0.06, blue: 0.07).ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                tabBar
                if m.loading {
                    ProgressView(value: max(m.progress, 0.1))
                        .tint(.green)
                        .frame(height: 2)
                }
                ZStack {
                    WebBox(web: m.web)
                    if !m.note.isEmpty && !m.loading {
                        VStack(spacing: 10) {
                            Text(m.note)
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.85))
                                .multilineTextAlignment(.center)
                            Text("可以点地址栏重新输入、点「刷新」再试，或换一个网页身份")
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.45))
                                .multilineTextAlignment(.center)
                            HStack(spacing: 10) {
                                Button {
                                    openInEdge()
                                } label: {
                                    Text("用 Edge 打开")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 12).padding(.vertical, 8)
                                        .background(Color(red: 0.18, green: 0.42, blue: 0.72))
                                        .clipShape(Capsule())
                                }
                                Button {
                                    copyCurrent()
                                } label: {
                                    Text("复制链接")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 12).padding(.vertical, 8)
                                        .background(Color.white.opacity(0.18))
                                        .clipShape(Capsule())
                                }
                            }
                        }
                        .padding(14)
                        .background(Color.black.opacity(0.75))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal, 24)
                    }
                }
                bottomBar
            }
        }
        .onAppear { m.openOnAppear(startURL) }
    }

    // MARK: 交给别的浏览器 / 复制

    /// 先试 Edge，装不上就退回系统默认浏览器
    private func openInEdge() {
        let u = m.current
        guard u.hasPrefix("http") else { return }
        for prefix in ["microsoft-edge:", "microsoft-edge-https:"] {
            if let x = URL(string: prefix + u), UIApplication.shared.canOpenURL(x) {
                UIApplication.shared.open(x)
                return
            }
        }
        m.note = "没检测到 Edge，已用系统浏览器打开；地址也已复制"
        UIPasteboard.general.string = u
        if let x = URL(string: u) { UIApplication.shared.open(x) }
    }

    private func openInSystem() {
        let u = m.current
        guard u.hasPrefix("http"), let x = URL(string: u) else { return }
        UIPasteboard.general.string = u
        UIApplication.shared.open(x)
    }

    private func copyCurrent() {
        guard m.current.hasPrefix("http") else { return }
        UIPasteboard.general.string = m.current
        m.note = "已复制地址：\(m.current)"
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.10))
                    .clipShape(Circle())
            }

            HStack(spacing: 6) {
                TextField("输入网址，例如 www.example.com", text: $m.address)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.white)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .focused($addrFocused)
                    .onSubmit { addrFocused = false; m.openFromBar() }
                if !m.address.isEmpty {
                    Button {
                        m.address = ""
                        addrFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.35))
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 9))

            Button {
                addrFocused = false
                m.openFromBar()
            } label: {
                Text("打开")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(Color(red: 0.18, green: 0.42, blue: 0.62))
                    .clipShape(RoundedRectangle(cornerRadius: 9))
            }

            // 更多：换网页身份、交给 Edge / 系统浏览器、复制链接
            Menu {
                Section {
                    Button {
                        openInEdge()
                    } label: { Label("用 Edge 打开", systemImage: "arrow.up.right.square") }
                    Button {
                        openInSystem()
                    } label: { Label("用系统浏览器打开", systemImage: "safari") }
                    Button {
                        copyCurrent()
                    } label: { Label("复制当前地址", systemImage: "doc.on.doc") }
                }
                Section {
                    ForEach(CrawlLinkBrowserModel.UA.allCases, id: \.rawValue) { k in
                        Button {
                            m.setUA(k)
                        } label: {
                            Text(k == m.uaKind ? "✓ " + k.title : k.title)
                        }
                    }
                } header: {
                    Text("网页身份（打不开时换一个试试）")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 9))
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .background(bar)
    }

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(m.tabs) { t in
                    HStack(spacing: 5) {
                        Button {
                            m.select(t.id)
                        } label: {
                            Text(t.label)
                                .font(.system(size: 11, weight: t.id == m.selected ? .semibold : .regular))
                                .foregroundStyle(.white.opacity(t.id == m.selected ? 1 : 0.6))
                                .lineLimit(1)
                                .frame(maxWidth: 120)
                        }
                        if t.id == m.selected && m.tabs.count > 1 {
                            Button {
                                m.closeTab(t.id)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.6))
                            }
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(t.id == m.selected ? Color.white.opacity(0.16) : Color.white.opacity(0.05))
                    .clipShape(Capsule())
                }
                Button {
                    m.addTab()
                    addrFocused = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 9).padding(.vertical, 6)
                        .background(Color.white.opacity(0.10))
                        .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.vertical, 7)
        .background(bar)
    }

    private var bottomBar: some View {
        HStack(spacing: 8) {
            Button {
                m.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(m.canGoBack ? Color.white : Color.white.opacity(0.3))
                    .frame(width: 38, height: 40)
                    .background(Color.white.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .disabled(!m.canGoBack)

            Button {
                m.reload()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 40)
                    .background(Color.white.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            // 净化开关：图标直接反映当前状态
            Button {
                m.toggleFilter()
            } label: {
                VStack(spacing: 1) {
                    Image(systemName: m.filterEnabled ? "eye.slash.fill" : "eye")
                        .font(.system(size: 14, weight: .semibold))
                    Text(m.filterEnabled ? "屏蔽中" : "未屏蔽")
                        .font(.system(size: 9))
                }
                .foregroundStyle(m.filterEnabled ? Color.green : Color.white.opacity(0.6))
                .frame(width: 44, height: 40)
                .background(Color.white.opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            Button {
                let u = m.current
                guard u.hasPrefix("http") else { return }
                onPick(u)
                dismiss()
            } label: {
                VStack(spacing: 1) {
                    Text("提取网页地址")
                        .font(.system(size: 15, weight: .bold))
                    Text("把当前页面地址填进漫画网页网址")
                        .font(.system(size: 9))
                        .foregroundStyle(.white.opacity(0.75))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(m.current.hasPrefix("http") ? Color(red: 0.18, green: 0.62, blue: 0.35) : Color.gray)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .disabled(!m.current.hasPrefix("http"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(bar)
    }
}
