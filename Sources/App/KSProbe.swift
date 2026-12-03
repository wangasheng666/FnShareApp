import Foundation
import KSPlayer

/// 只为验证 KSPlayer 能真正链接进包（不是空壳）。
/// 编译通过即说明依赖可解析、有真机切片、能参与链接。
enum KSProbe {
    static let tag = "ksplayer-linked"
    static func ping() -> String { tag }
}
