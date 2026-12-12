import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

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
                        UIPasteboard.general.string = Self.fullText()
                        copied = true
                    }
                }
            }
            .onAppear { body_ = Self.fullText() }
        }
    }

    /// 内存日志 + mpv 落盘追踪（闪退后内存日志没了，落盘那份还在）
    static func fullText() -> String {
        let meml = FnPlayLog.shared.text()
        let disk = FnTrace.text()
        if disk.isEmpty { return meml }
        return meml + "\n\n===== mpv 追踪（落盘，闪退前的最后一步）=====\n" + disk
    }
}

// MARK: - 诊断页（专治「点视频就闪退」这种拿不到日志的情况）

struct FnDiagView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var scene = ""
    @State private var trace = ""
    @State private var crash = ""
    @State private var planName = ""
    @State private var copied = false

    private static func newestFirst(_ s: String, max: Int = 200) -> String {
        let all = s.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !all.isEmpty else { return "" }
        return Array(all.suffix(max).reversed()).joined(separator: "\n")
    }

    private func reload() {
        scene = FnTrace.lastPlayScene()
        trace = Self.newestFirst(FnTrace.text())
        crash = Self.newestFirst(FnLog.shared.tail(FnLog.shared.crashFile, lines: 80).joined(separator: "\n"))
        planName = MPVPlan.current.name
    }

    private func allText() -> String {
        var s = "===== 上次播放现场 =====\n\(scene.isEmpty ? "（本轮还没播过）" : scene)\n\n"
        s += "===== mpv 追踪（最新在上）=====\n\(trace)\n\n"
        s += "===== 崩溃.log 最后 80 行（最新在上）=====\n\(crash)\n"
        return s
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Text("当前 mpv 方案：\(planName)")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(FnColor.ink)
                        Spacer()
                        Button("重置为 Metal 档") {
                            MPVPlan.reset()
                            reload()
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(FnColor.blue)
                    }
                    .padding(10)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    block("上次播放现场（闪退时最关键的一行）",
                          scene.isEmpty ? "（本轮还没播过视频）" : scene,
                          color: FnColor.orange)
                    block("mpv 追踪（最新在最上面）", trace.isEmpty ? "（还没有记录）" : trace, color: FnColor.ink)
                    block("崩溃.log 最后 80 行", crash.isEmpty ? "（没有崩溃记录）" : crash, color: FnColor.ink)
                }
                .padding(12)
            }
            .background(FnColor.bg)
            .navigationTitle("诊断日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    ShareLink(item: FnTrace.fileURL()) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(copied ? "已复制" : "复制") {
                        UIPasteboard.general.string = allText()
                        copied = true
                    }
                }
            }
            .onAppear { reload() }
        }
    }

    private func block(_ title: String, _ body: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(FnColor.ink)
                Spacer()
                Button("刷新") { reload() }
                    .font(.system(size: 11))
                    .foregroundStyle(FnColor.blue)
            }
            Text(body)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(color)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(FnColor.border, lineWidth: 1))
        }
    }
}
