import Foundation
import WebKit

/// 资源级广告/劫持域名黑名单
///
/// 站点在 `.ad-footer` 里塞的第二段脚本会在页面带内用远程脚本拉底部广告图，还会开 WebSocket
/// 收下发代码。这类东西是「子资源」不是「页面跳转」，WKNavigationDelegate 根本看不到，
/// 靠隐藏元素/拦跳转都管不了，只能用 WKContentRuleList 在网络层直接掐断。
enum FnAdBlock {

    /// 规则表标识（WebKit 会按这个 id 缓存已编译好的规则）
    static let identifier = "fn-adblock-v2"

    /// 需要整域屏蔽的域名：都是那几段劫持脚本里出现的广告/跳转/WebSocket 通道
    static let filters: [String] = [
        "vlpiihp.com",
        "98lkupf.com",
        "wrknt51.com",
        "jug6dpc.com",
        "tqpii63.com"
    ]

    /// 一条域名一条规则（WKContentRuleList 的 url-filter 不支持 | 交替，只能分开写）
    static let ruleJSON: String = {
        var parts: [String] = []
        for f in filters {
            parts.append("{\"trigger\":{\"url-filter\":\"\(f)\"},\"action\":{\"type\":\"block\"}}")
        }
        return "[" + parts.joined(separator: ",") + "]"
    }()

    /// 把黑名单挂到某个 WKWebViewConfiguration 上（编译是异步的，编译好后自动补上）
    static func attach(to cfg: WKWebViewConfiguration) {
        let controller = cfg.userContentController
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier,
                                                                encodedContentRuleList: ruleJSON) { list, _ in
            guard let list else { return }
            DispatchQueue.main.async {
                controller.add(list)
            }
        }
    }
}
