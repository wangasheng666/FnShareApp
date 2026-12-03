import Foundation
import KSPlayer

/// 只为验证 KSPlayer 及其 FFmpeg 依赖能真正链接进包（不是空壳）。
/// 直接实例化 KSOptions，强制链接器把 KSPlayer 目标拉进最终二进制。
enum KSProbe {
    static let tag = "ksplayer-linked"

    static func ping() -> String {
        let opts = KSOptions()
        return tag + "|options=\(type(of: opts))"
    }
}
