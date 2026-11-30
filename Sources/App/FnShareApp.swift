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
            HomeView()
                .environmentObject(model)
                .preferredColorScheme(.light)
                .tint(FnColor.blue)
                .alert("出错了", isPresented: Binding(
                    get: { model.lastError != nil },
                    set: { newValue in if !newValue { model.lastError = nil } }
                )) {
                    Button("好") { model.lastError = nil }
                } message: {
                    Text(model.lastError ?? "")
                }
        }
    }
}
