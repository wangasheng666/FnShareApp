import SwiftUI

@main
struct FnShareApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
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
