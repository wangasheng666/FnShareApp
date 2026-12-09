import Foundation

/// 漫画爬取 / 视频爬取 的中间文件清理。
///
/// 规则（方案 B）：
/// - 爬取开始时，在对应目录写一个 `_进行中` 标记文件；
/// - 正常结束 / 取消 / 出错时删掉标记；
/// - App 冷启动时，**只有没有标记**的目录才清理中间文件。
///   所以：闪退留下的残活（有标记）不会被动，能继续看到、能续；正常结束后留下的垃圾一律清掉。
///
/// 只清两个中间目录 `漫画爬取/ComicCrawl`、`视频爬取/VideoCrawl`，
/// 根目录的 `运行日志.txt`、`崩溃追踪.txt` 永远保留，方便回溯闪退现场。
enum FnCrawlTempClean {
    static let comicRoot = "漫画爬取"
    static let videoRoot = "视频爬取"

    private static let comicWork = "ComicCrawl"
    private static let videoWork = "VideoCrawl"
    private static let markerName = "_进行中"

    // MARK: - 路径

    private static var docs: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    }

    private static func rootDir(_ root: String) -> URL? {
        docs?.appendingPathComponent(root, isDirectory: true)
    }

    private static func workDir(_ root: String, _ work: String) -> URL? {
        rootDir(root)?.appendingPathComponent(work, isDirectory: true)
    }

    private static func markerURL(_ root: String) -> URL? {
        rootDir(root)?.appendingPathComponent(markerName)
    }

    // MARK: - 标记（爬取开始 / 结束）

    /// 写标记：表示「这个目录里可能有不完整的中间文件，别清」
    static func begin(_ root: String) {
        guard let dir = rootDir(root), let file = markerURL(root) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date())
        try? Data(stamp.utf8).write(to: file, options: .atomic)
    }

    /// 删标记：任务正常收尾（成功 / 取消 / 报错都算收尾）
    static func end(_ root: String) {
        guard let file = markerURL(root) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    // MARK: - 启动清理

    /// 冷启动时调用：异步跑，不阻塞启动；全程不弹窗，只往运行日志记一行
    static func sweep() {
        DispatchQueue.global(qos: .utility).async {
            var notes: [String] = []
            if let n = purge(root: comicRoot, work: comicWork) { notes.append(n) }
            if let n = purge(root: videoRoot, work: videoWork) { notes.append(n) }
            if !notes.isEmpty {
                FnLog.log("启动清理", notes.joined(separator: " · "))
            }
        }
    }

    /// 返回一句日志文本；不需要清理（目录不存在 / 有标记）就返回 nil
    private static func purge(root: String, work: String) -> String? {
        let fm = FileManager.default
        if let m = markerURL(root), fm.fileExists(atPath: m.path) {
            return nil                                   // 上次没正常结束，留着别动
        }
        guard let target = workDir(root, work), fm.fileExists(atPath: target.path) else {
            return nil                                   // 没东西可清
        }

        var bytes: Int64 = 0
        var files = 0
        if let en = fm.enumerator(at: target, includingPropertiesForKeys: [.fileSizeKey], options: [], errorHandler: nil) {
            for case let f as URL in en {
                if let sz = try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    bytes += Int64(sz)
                    files += 1
                }
            }
        }

        do {
            try fm.removeItem(at: target)
            let mb = String(format: "%.1f MB", Double(bytes) / 1048576)
            return "\(root)/\(work) 清 \(files) 个文件 / \(mb)"
        } catch {
            return "\(root)/\(work) 清理失败：\(error.localizedDescription)"
        }
    }
}
