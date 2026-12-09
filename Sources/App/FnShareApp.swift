import UIKit
import SwiftUI

@main
struct FnShareApp: App {
    @StateObject private var model = AppModel()

    init() {
        // 白色底：与网页版一致的浅色外观
        UITableView.appearance().backgroundColor = .clear
        // 运行日志 + 崩溃日志（Documents/日志/ 下，App 里点「日志」也能看）
        FnLog.shared.install()
    }

    var body: some Scene {
        WindowGroup {
            ZStack(alignment: .bottom) {
                HomeView()
                    .alert("出错了", isPresented: Binding(
                        get: { model.lastError != nil },
                        set: { newValue in if !newValue { model.lastError = nil } }
                    )) {
                        Button("好") { model.lastError = nil }
                    } message: {
                        Text(model.lastError ?? "")
                    }

                // 备份图片的进度浮窗：挂在这里，任何页面（含回首页）都显示，任务在后台继续
                if model.backupVisible {
                    FnBackupBanner()
                        .padding(.bottom, 24)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .environmentObject(model)
            .animation(.easeInOut(duration: 0.2), value: model.backupVisible)
            .preferredColorScheme(.light)
            .tint(FnColor.blue)
            // VLC 播完/退出时用 x-callback-url 跳回本 App（fnshare://...），
            // 这里只把事件广播出去，播放页自己接住并提示
            .onOpenURL { url in
                NotificationCenter.default.post(name: .fnVLCReturn, object: url)
            }
        }
    }
}
