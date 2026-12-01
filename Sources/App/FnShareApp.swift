import UIKit
import SwiftUI

@main
struct FnShareApp: App {
    @StateObject private var model = AppModel()

    init() {
        // 白色底：与网页版一致的浅色外观
        UITableView.appearance().backgroundColor = .clear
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
        }
    }
}
