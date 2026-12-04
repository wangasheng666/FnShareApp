import SwiftUI

/// 面板里「这一屏内容」的实际高度，用来让面板贴着内容长，不留空底
struct PanelContentHKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// 选集列表（所有剧集行）的实际高度
struct EpisodesContentHKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
