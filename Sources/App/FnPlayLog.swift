import Foundation
import SwiftUI

/// 播放日志：把整场播放的关键瞬间（打开、跳转、缓冲、报错、轨道切换、转码请求）
/// 按时间顺序记下来，出问题时可以直接复制出来排查。
final class FnPlayLog {
    static let shared = FnPlayLog()

    private let q = DispatchQueue(label: "fn.playlog")
    private var lines: [String] = []
    private let cap = 1200
    private let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    func add(_ s: String) {
        let line = "\(fmt.string(from: Date())) \(s)"
        q.sync {
            lines.append(line)
            if lines.count > cap { lines.removeFirst(lines.count - cap) }
        }
#if DEBUG
        print("[FnPlay]", line)
#endif
    }

    func text() -> String {
        q.sync { lines.joined(separator: "\n") }
    }

    func clear() {
        q.sync { lines.removeAll() }
    }

    @discardableResult
    func copyToPasteboard() -> Int {
        let body = text()
#if canImport(UIKit)
        UIPasteboard.general.string = body
#endif
        return body.count
    }
}

/// 日志弹层：滚动查看 + 一键复制 + 清空
struct PlayLogSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var body_: String = ""
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(body_.isEmpty ? "还没有日志，先播一段再来。" : body_)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(Color.black)
            .navigationTitle("播放日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(copied ? "已复制" : "复制") {
                        _ = FnPlayLog.shared.copyToPasteboard()
                        copied = true
                    }
                }
            }
            .onAppear { body_ = FnPlayLog.shared.text() }
        }
    }
}
