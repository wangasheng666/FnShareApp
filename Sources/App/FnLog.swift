import Foundation
import UIKit
import SwiftUI

/// 运行日志 + 崩溃日志（v240）
///
/// 为什么不写到控制台：真机上没人看得到 NSLog，抽帧/播放在 smb:// 上出错时
/// 只能靠事后翻文件。所以统一落到 App 的 Documents/日志/ 里：
/// - 运行日志：封面_YYYYMMDD.log（按天分文件，单文件超过 2MB 自动截断老内容）
/// - 崩溃日志：崩溃.log（未捕获异常 + SIGABRT/SIGSEGV/SIGBUS/SIGILL/SIGFPE/SIGTRAP，带调用栈）
/// 手机「文件」App → 我的 iPhone → 飞牛共享 → 日志/ 里能直接翻到，也能在 App 内点「日志」按钮看。
final class FnLog: NSObject {
    static let shared = FnLog()

    private let queue = DispatchQueue(label: "fn.log", qos: .utility)
    private let memLock = NSLock()
    private var mem: [String] = []
    private let maxMem = 600
    private let maxFileBytes = 2 * 1024 * 1024

    /// Documents/日志
    let dir: String = {
        let d = (NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first ?? "")
        return (d as NSString).appendingPathComponent("日志")
    }()

    private var dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd"
        return f
    }()
    private var timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private func ensureDir() {
        if !FileManager.default.fileExists(atPath: dir) {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
    }

    var runFile: String {
        ensureDir()
        return (dir as NSString).appendingPathComponent("封面_\(dayFormatter.string(from: Date())).log")
    }

    var crashFile: String {
        ensureDir()
        return (dir as NSString).appendingPathComponent("崩溃.log")
    }

    /// App 启动时调用一次：建目录 + 装崩溃捕获
    func install() {
        ensureDir()
        record("APP", "启动 \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") · iOS \(UIDevice.current.systemVersion)")
        installCrashHandlers()
    }

    // MARK: - 运行日志

    /// 全局快捷入口：`FnLog.log("批量", "…")`
    static func log(_ tag: String, _ msg: String) {
        shared.record(tag, msg)
    }

    func record(_ tag: String, _ msg: String) {
        let line = "[\(timeFormatter.string(from: Date()))][\(tag)] \(msg)"
        memLock.lock()
        mem.append(line)
        if mem.count > maxMem { mem.removeFirst(mem.count - maxMem) }
        memLock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            let path = self.runFile
            let fm = FileManager.default
            // 文件太大就留最近一半，避免无限长
            if let attrs = try? fm.attributesOfItem(atPath: path),
               let size = attrs[.size] as? Int, size > self.maxFileBytes,
               let text = try? String(contentsOfFile: path, encoding: .utf8) {
                let keep = String(text.suffix(text.count / 2))
                try? ("（旧日志已截断）\n" + keep).write(toFile: path, atomically: true, encoding: .utf8)
            }
            if let h = FileHandle(forWritingAtPath: path) {
                h.seekToEndOfFile()
                h.write((line + "\n").data(using: .utf8) ?? Data())
                try? h.close()
            } else {
                try? (line + "\n").write(toFile: path, atomically: true, encoding: .utf8)
            }
        }
    }

    /// 内存里最近若干行（给 App 内日志面板用，不用等文件刷盘）
    func recent(_ n: Int = 200) -> [String] {
        memLock.lock(); defer { memLock.unlock() }
        return Array(mem.suffix(n))
    }

    /// 直接读日志文件最后 n 行（运行日志 + 崩溃日志合并展示）
    func tail(_ path: String, lines n: Int = 200) -> [String] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        let arr = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return Array(arr.suffix(n))
    }

    // MARK: - 崩溃日志

    private func installCrashHandlers() {
        // OC 异常
        NSSetUncaughtExceptionHandler { exception in
            let s = "=== 崩溃(异常) \(Date()) ===\n\(exception.name.rawValue)\n\(exception.reason ?? "")\n"
                + exception.callStackSymbols.joined(separator: "\n") + "\n"
            FnLog.shared.appendCrashSync(s)
        }
        // 信号类崩溃（VLC 的解码线程挂了基本都是这种，不会被 NSSetUncaughtExceptionHandler 抓到）
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP] {
            signal(sig) { s in
                let s2 = "=== 崩溃(信号 \(s)) \(Date()) ===\n信号 \(s) · 线程 \(Thread.isMainThread ? "main" : "bg")\n"
                    + FnLog.shared.backtraceString() + "\n"
                FnLog.shared.appendCrashSync(s2)
                // 恢复默认处理，让系统照常留崩溃报告
                signal(s, SIG_DFL)
                raise(s)
            }
        }
    }

    /// 信号处理里用：只做 open/write，避免 malloc 再触发崩溃
    func appendCrashSync(_ text: String) {
        ensureDir()
        let path = crashFile
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { return }
        text.withCString { cs in
            _ = write(fd, cs, strlen(cs))
        }
        close(fd)
    }

    func backtraceString() -> String {
        let maxFrames = 48
        let frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: maxFrames)
        defer { frames.deallocate() }
        let n = backtrace(frames, Int32(maxFrames))
        guard let syms = backtrace_symbols(frames, n) else { return "（取不到调用栈）" }
        defer { free(syms) }
        var out: [String] = []
        for i in 0..<Int(n) {
            if let c = syms[i] {
                out.append(String(cString: c))
            }
        }
        return out.joined(separator: "\n")
    }
}

// MARK: - App 内日志面板

/// 抽帧两条路（手动 / 批量）都挂这个按钮，出了问题点开就能看到时间码、截图结果、崩溃记录
struct FnLogView: View {
    var title: String = "运行日志"
    @Environment(\.dismiss) private var dismiss
    @State private var text = "正在读取…"
    @State private var crashed = ""

    private func reload() {
        let run = FnLog.shared.recent(200)
        let fileRun = FnLog.shared.tail(FnLog.shared.runFile, lines: 150)
        var lines = run
        if fileRun.count > run.count { lines = fileRun }
        text = lines.isEmpty ? "（还没有日志）" : lines.joined(separator: "\n")
        let c = FnLog.shared.tail(FnLog.shared.crashFile, lines: 120)
        crashed = c.isEmpty ? "（没有崩溃记录）" : c.joined(separator: "\n")
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                HStack {
                    Text("崩溃记录").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(FnColor.ink)
                    Spacer()
                    Text(FnLog.shared.crashFile).font(.system(size: 10))
                        .foregroundStyle(FnColor.meta)
                }
                .padding(.horizontal, 14).padding(.top, 10)
                ScrollView {
                    Text(crashed)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(FnColor.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(height: 130)
                .background(Color.white)

                Divider()

                HStack {
                    Text("运行日志（最近 200 行）").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(FnColor.ink)
                    Spacer()
                }
                .padding(.horizontal, 14).padding(.top, 8)

                ScrollView {
                    Text(text)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(FnColor.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .background(Color.white)
            }
            .background(FnColor.bg.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("刷新") { reload() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("复制") {
                        UIPasteboard.general.string = text + "\n\n=== 崩溃 ===\n" + crashed
                    }
                }
            }
        }
    }
}

/// 小号「日志」按钮（面板里用）
struct FnLogButton: View {
    var label: String = "日志"
    @State private var show = false
    var body: some View {
        Button {
            show = true
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "doc.text.magnifyingglass")
                Text(label)
            }
            .font(.system(size: 11))
            .foregroundStyle(FnColor.blue)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(FnColor.border, lineWidth: 1))
        }
        .sheet(isPresented: $show) { FnLogView() }
    }
}
