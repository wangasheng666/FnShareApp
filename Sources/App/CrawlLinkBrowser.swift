import SwiftUI
import WebKit

/// 「添加链接」用的全屏内置浏览器：地址栏 + 打开、多网站标签、一键提取当前网页地址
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

    @Published var tabs: [Tab] = [Tab()]
    @Published var selected: UUID = UUID()
    @Published var address: String = ""
    @Published var current: String = ""
    @Published var loading = false
    @Published var progress: Double = 0
    @Published var note: String = ""
    @Published var canGoBack = false

    let web: WKWebView
    private var obs: NSKeyValueObservation?
    /// https 失败时自动换 http 再试一次（不少漫画站还是 http）
    private var httpRetried = false

    override init() {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 780), configuration: cfg)
        super.init()
        web.navigationDelegate = self
        web.allowsBackForwardNavigationGestures = true
        // 用 Safari 的 UA，避免站点把 App 内置浏览器当成不支持的客户端
        web.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        obs = web.observe(\.estimatedProgress, options: [.new]) { [weak self] w, _ in
            let p = w.estimatedProgress
            Task { @MainActor in self?.progress = p }
        }
        selected = tabs[0].id
    }

    deinit { obs?.invalidate() }
    // MARK: 标签

    var selectedTab: Tab? {
        tabs.first(where: { $0.id == selected })
    }

    func addTab() {
        let t = Tab()
        tabs.append(t)
        selected = t.id
        address = ""
        current = ""
        note = ""
        web.load(URLRequest(url: URL(string: "about:blank")!))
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
    }

    func select(_ id: UUID) {
        guard id != selected else { return }
        selected = id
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
            let t = Tab(url: normalize(raw), title: hostOf(raw))
            tabs.append(t)
            selected = t.id
            load(t.url)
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
        if let id = reuseTab, let i = tabs.firstIndex(where: { $0.id == id }) {
            tabs[i].url = s
            tabs[i].title = "加载中…"
        } else if let i = tabs.firstIndex(where: { $0.id == selected }) {
            if tabs[i].url.isEmpty {
                tabs[i].url = s
                tabs[i].title = "加载中…"
            }
        }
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
    }

    // MARK: WKNavigationDelegate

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
                web.load(URLRequest(url: u, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 25))
                return
            }
        }
        let msg = (error as NSError).localizedDescription
        note = msg.isEmpty ? "打开失败" : msg
    }
}

// MARK: - 界面

struct CrawlLinkBrowser: View {
    let startURL: String
    let onPick: (String) -> Void

    @StateObject private var m = CrawlLinkBrowserModel()
    @Environment(\.dismiss) private var dismiss
    @FocusState private var addrFocused: Bool

    private let bar = Color(red: 0.09, green: 0.09, blue: 0.10)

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
                            Text("可以点地址栏重新输入，或点「刷新」再试")
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.45))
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
        .onAppear {
            if m.tabs.first?.url.isEmpty == true && !startURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                m.load(startURL, reuseTab: m.tabs[0].id)
            }
        }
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
        HStack(spacing: 10) {
            Button {
                m.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(m.canGoBack ? Color.white : Color.white.opacity(0.3))
                    .frame(width: 40, height: 40)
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
                    .frame(width: 40, height: 40)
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
