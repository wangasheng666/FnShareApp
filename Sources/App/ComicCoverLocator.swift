import SwiftUI
import UIKit
import WebKit

/// 手动定位结果：把「哪一个网页元素」用 CSS 选择器 + 兜底特征记下来
struct FnLocator: Codable, Equatable {
    /// 弹窗关闭按钮，按出现顺序（可能有多个弹窗）
    var popups: [String] = []
    /// 搜索放大镜 / 搜索面板入口（点了才出输入框）
    var toggle: String = ""
    /// 搜索输入框
    var input: String = ""
    /// 搜索提交按钮（可选，没有就靠回车 / 表单提交）
    var submit: String = ""
    /// 封面图元素（img 或包着 img 的容器）
    var cover: String = ""
    /// 封面兜底特征（选择器失效时按 tag+class+文本 再试一次）
    var coverTag: String = ""
    var coverClass: String = ""
    var coverText: String = ""
    var savedAt: Double = 0

    var usable: Bool { !cover.isEmpty }
}

/// 定位信息的存取（按站点域名分开存，换站不会串）
enum FnLocatorStore {
    private static func key(_ host: String) -> String { "fn.comicCover.locator.\(host)" }

    static func load(host: String) -> FnLocator? {
        guard let d = UserDefaults.standard.data(forKey: key(host)),
              let v = try? JSONDecoder().decode(FnLocator.self, from: d) else { return nil }
        return v.usable ? v : nil
    }

    static func save(_ v: FnLocator, host: String) {
        guard let d = try? JSONEncoder().encode(v) else { return }
        UserDefaults.standard.set(d, forKey: key(host))
    }

    static func clear(host: String) {
        UserDefaults.standard.removeObject(forKey: key(host))
    }
}

// MARK: - 定位用的网页（点哪记哪）

final class LocateHolder: NSObject, ObservableObject {
    enum Step: Equatable {
        case popup(Int, Int)   // 当前第几个 / 总共几个
        case toggle
        case input
        case cover
        case done
    }

    @Published var step: Step = .popup(1, 1)
    @Published var hint = ""
    @Published var lastPicked = ""
    @Published var showBox = true
    @Published var loading = true
    /// 只有用户主动按下「开始记录」后，网页上的下一次点击才会被记录
    @Published var arming = false

    var locator = FnLocator()
    var popupTotal = 1
    var onDone: ((FnLocator) -> Void)?

    private(set) var webView: WKWebView?
    private var started = false
    private var history: [(Step, FnLocator)] = []

    func start(url: URL, popupCount: Int) {
        guard !started else { return }
        started = true
        popupTotal = max(0, popupCount)
        // 填 0 = 这个站没有弹窗，直接从放大镜开始
        step = popupTotal == 0 ? .toggle : .popup(1, popupTotal)

        let cc = WKUserContentController()
        let proxy = WeakScriptProxy(self)
        cc.add(proxy, name: "fnPick")
        cc.addUserScript(WKUserScript(source: Self.pickScript, injectionTime: .atDocumentEnd,
                                      forMainFrameOnly: false))

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.allowsInlineMediaPlayback = true
        cfg.userContentController = cc
        let w = WKWebView(frame: .zero, configuration: cfg)
        w.backgroundColor = .white
        w.isOpaque = true
        w.navigationDelegate = self
        webView = w
        pushHint()
        w.load(URLRequest(url: url))
    }

    // MARK: 步骤推进

    func pushHint() {
        switch step {
        case .popup(let i, let n):
            hint = "先点下面「开始记录」，再去网页点第 \(i) 个弹窗的关闭按钮（共 \(n) 个）"
        case .toggle:
            hint = "先点下面「开始记录」，再去点网页上的搜索放大镜"
        case .input:
            hint = "先点下面「开始记录」，再去点弹出的搜索输入框"
        case .cover:
            hint = "手动搜索出结果页后，先点「开始记录」，再点那部漫画的封面图"
        case .done:
            hint = "定位完成"
        }
    }

    private func snapshot() {
        history.append((step, locator))
    }

    func undo() {
        guard let last = history.popLast() else { return }
        step = last.0
        locator = last.1
        lastPicked = ""
        arming = false
        pushHint()
    }

    func reset() {
        history = []
        locator = FnLocator()
        lastPicked = ""
        arming = false
        step = popupTotal == 0 ? .toggle : .popup(1, popupTotal)
        pushHint()
    }

    /// 这一步不需要 / 这个站没有，直接跳到下一步
    func skipStep() {
        snapshot()
        lastPicked = ""
        arming = false
        switch step {
        case .popup:
            step = .toggle
        case .toggle:
            step = .input
        case .input:
            step = .cover
        case .cover, .done:
            break
        }
        pushHint()
        probeInput()
    }

    // MARK: 收到点击

    func arm() {
        arming = true
    }

    func disarm() {
        arming = false
    }

    func handle(body: Any) {
        guard let s = body as? String,
              let d = s.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return }
        let sel = (obj["sel"] as? String) ?? ""
        guard !sel.isEmpty else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // 没按「开始记录」时，网页上怎么点都不记，绝不错记导航
            guard self.arming else { return }
            self.arming = false
            self.snapshot()
            self.lastPicked = sel

            switch self.step {
            case .popup(let i, let n):
                self.locator.popups.append(sel)
                if i < n {
                    self.step = .popup(i + 1, n)
                } else {
                    self.step = .toggle
                }
                self.pushHint()
                self.probeInput()

            case .toggle:
                self.locator.toggle = sel
                self.step = .input
                self.pushHint()
                self.probeInput()

            case .input:
                self.locator.input = sel
                self.step = .cover
                self.pushHint()

            case .cover:
                self.locator.cover = (obj["imgSel"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? sel
                self.locator.coverTag = (obj["imgTag"] as? String) ?? (obj["tag"] as? String) ?? ""
                self.locator.coverClass = (obj["imgCls"] as? String) ?? (obj["cls"] as? String) ?? ""
                self.locator.coverText = (obj["alt"] as? String) ?? ""
                self.locator.savedAt = Date().timeIntervalSince1970
                self.step = .done
                self.pushHint()

            case .done:
                break
            }
        }
    }

    /// 点完放大镜后自动找一下可见的搜索输入框，省掉一步
    private func probeInput() {
        guard let w = webView else { return }
        w.evaluateJavaScript(Self.probeInputJS) { [weak self] v, _ in
            guard let self, let s = v as? String, !s.isEmpty else { return }
            DispatchQueue.main.async {
                if self.locator.input.isEmpty, self.step == .input {
                    self.locator.input = s
                    self.lastPicked = s
                    self.step = .cover
                    self.pushHint()
                }
            }
        }
    }

    func finish() {
        locator.savedAt = Date().timeIntervalSince1970
        onDone?(locator)
    }

    // MARK: 注入脚本

    /// 点哪记哪：capture 阶段拿元素，生成 CSS 路径 + 兜底特征；点封面时把里面的 img 也记上
    static let pickScript = """
    (function(){
      function cssPath(el){
        if (!el || el.nodeType !== 1) return '';
        if (el.id) { try { return '#' + CSS.escape(el.id); } catch(e) {} }
        var parts = [], n = 0, cur = el;
        while (cur && cur.nodeType === 1 && n < 8) {
          var s = cur.tagName.toLowerCase();
          if (cur.classList && cur.classList.length) {
            var c = Array.prototype.slice.call(cur.classList, 0, 2)
              .map(function(x){ return '.' + CSS.escape(x); }).join('');
            s += c;
          }
          var p = cur.parentElement;
          if (p) {
            var idx = Array.prototype.indexOf.call(p.children, cur) + 1;
            s += ':nth-child(' + idx + ')';
          }
          parts.unshift(s);
          if (cur.tagName === 'BODY') break;
          cur = p; n++;
        }
        return parts.join(' > ');
      }
      function info(el){
        var img = (el.tagName === 'IMG') ? el : (el.querySelector ? el.querySelector('img') : null);
        return {
          sel: cssPath(el),
          tag: el.tagName || '',
          cls: (typeof el.className === 'string' ? el.className : '') || '',
          text: (el.innerText || el.value || '').replace(/\\s+/g,' ').slice(0, 40),
          alt: (img && img.getAttribute('alt')) || el.getAttribute && (el.getAttribute('alt') || '') || '',
          imgSel: img ? cssPath(img) : '',
          imgTag: img ? 'IMG' : '',
          imgCls: (img && typeof img.className === 'string') ? img.className : '',
          src: (img && img.getAttribute('src')) || ''
        };
      }
      var last = 0;
      function fire(el){
        var now = Date.now();
        if (now - last < 300) return;
        last = now;
        try { window.webkit.messageHandlers.fnPick.postMessage(JSON.stringify(info(el))); } catch(e) {}
      }
      document.addEventListener('click', function(ev){
        if (ev.target && ev.target.nodeType === 1) fire(ev.target);
      }, true);
      document.addEventListener('touchend', function(ev){
        var t = ev.target;
        if (t && t.nodeType === 1) fire(t);
      }, true);
    })();
    """

    /// 找页面上可见的搜索输入框
    static let probeInputJS = """
    (function(){
      function cssPath(el){
        if (!el || el.nodeType !== 1) return '';
        if (el.id) { try { return '#' + CSS.escape(el.id); } catch(e) {} }
        var parts = [], n = 0, cur = el;
        while (cur && cur.nodeType === 1 && n < 6) {
          var s = cur.tagName.toLowerCase();
          if (cur.classList && cur.classList.length) {
            s += '.' + CSS.escape(cur.classList[0]);
          }
          var p = cur.parentElement;
          if (p) { s += ':nth-child(' + (Array.prototype.indexOf.call(p.children, cur) + 1) + ')'; }
          parts.unshift(s);
          if (cur.tagName === 'BODY') break;
          cur = p; n++;
        }
        return parts.join(' > ');
      }
      var list = document.querySelectorAll('input');
      for (var i = 0; i < list.length; i++) {
        var el = list[i];
        var t = (el.getAttribute('type') || 'text').toLowerCase();
        if (t !== 'search' && t !== 'text') continue;
        var r = el.getBoundingClientRect();
        if (r.width < 20 || r.height < 10) continue;
        var st = getComputedStyle(el);
        if (st.display === 'none' || st.visibility === 'hidden' || Number(st.opacity) === 0) continue;
        return cssPath(el);
      }
      return '';
    })()
    """
}

// MARK: - 全屏定位界面

struct ComicLocateView: View {
    let startURL: URL
    let popupCount: Int
    let onDone: (FnLocator) -> Void
    let onCancel: () -> Void

    @StateObject private var holder = LocateHolder()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .bottom) {
            Color(hex: 0xF3F5F9).ignoresSafeArea()

            // 网页铺满整屏，顶部导航栏完全露出来，不会被任何浮层挡住
            if let w = holder.webView {
                WebBox(web: w)
                    .ignoresSafeArea()
            }

            // 关闭按钮单独浮在右下角（不压网页顶部导航）
            if holder.showBox {
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    HStack {
                        Spacer()
                        Button {
                            onCancel()
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 32, height: 32)
                                .background(Color.black.opacity(0.5), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 10)
                        .padding(.bottom, 6)
                    }
                }
                .allowsHitTesting(true)
            }

            // 提示与按钮全部放到底部，只挡网页最下面一点点，上面导航可以正常点
            if holder.showBox {
                bottomPanel
            } else {
                Button {
                    holder.showBox = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.up")
                        Text(stepTitle)
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(FnColor.ink)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(.white.opacity(0.95), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 14)
            }
        }
        .onAppear {
            holder.onDone = onDone
            holder.start(url: startURL, popupCount: popupCount)
        }
    }

    private var bottomPanel: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(stepTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(FnColor.ink)
                    Text(holder.hint)
                        .font(.system(size: 11))
                        .foregroundStyle(FnColor.meta)
                        .fixedSize(horizontal: false, vertical: true)
                    if !holder.lastPicked.isEmpty {
                        Text("已记录：" + holder.lastPicked)
                            .font(.system(size: 9))
                            .foregroundStyle(FnColor.green)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Button {
                    holder.showBox = false
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(FnColor.meta)
                        .frame(width: 28, height: 28)
                        .background(Color(hex: 0xF2F4F7), in: Circle())
                }
                .buttonStyle(.plain)
            }

            // 记录开关：点它之后，网页上的下一次点击才被记录
            Button {
                if holder.arming {
                    holder.disarm()
                } else {
                    holder.arm()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: holder.arming ? "hand.tap.fill" : "hand.tap")
                    Text(holder.arming ? "等你在网页点目标…点此取消" : "① 开始记录这次点击")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(holder.arming ? Color(hex: 0xE86A3C) : FnColor.blue,
                            in: RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)

            HStack(spacing: 8) {
                FnButton(title: skipTitle, style: .white) { holder.skipStep() }
                    .frame(width: 96)
                FnButton(title: "撤销", style: .white) { holder.undo() }
                    .frame(width: 64)
                FnButton(title: "保存定位", style: .blue,
                         disabled: holder.locator.cover.isEmpty) {
                    holder.finish()
                    dismiss()
                }
            }
            .opacity(holder.arming ? 0.5 : 1)
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 14)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Divider()
        }
    }

    private var skipTitle: String {
        switch holder.step {
        case .popup: return "没弹窗，跳过"
        case .toggle: return "跳过放大镜"
        case .input: return "跳过输入框"
        case .cover: return "跳过"
        case .done: return "跳过"
        }
    }

    private var stepTitle: String {
        switch holder.step {
        case .popup(let i, let n): return "第 1 步 · 定位弹窗关闭按钮（\(i)/\(n)）"
        case .toggle: return "第 2 步 · 定位搜索放大镜"
        case .input: return "第 3 步 · 定位搜索输入框"
        case .cover: return "第 4 步 · 定位封面图"
        case .done: return "定位完成"
        }
    }
}

/// 把 WKWebView 放进 SwiftUI（定位页和全屏旁观共用）
struct WebBox: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> WKWebView { web }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - 小工具

/// 弱引用代理，避免 WKUserContentController 强引用造成泄漏
final class WeakScriptProxy: NSObject, WKScriptMessageHandler {
    weak var target: LocateHolder?
    init(_ t: LocateHolder) { target = t }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.handle(body: m.body)
    }
}

extension LocateHolder: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loading = false
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loading = false
    }
}
