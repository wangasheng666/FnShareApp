import Foundation
import UIKit
import UniformTypeIdentifiers

/// 一条「要粘进来的东西」：可能是相册里的视频、文件 App 里的任意文件，或者一张图
struct FnClipEntry {
    let name: String
    let provider: NSItemProvider?
    /// 兜底路径：有些 App 只往剪贴板里塞一份数据（没有 itemProvider），这里已经落成临时文件
    let readyFile: URL?
}

/// 读系统剪贴板（从相册 / 文件 App 点「拷贝」过来的内容）
/// 关键点：一律走「系统给临时文件」这条路，绝不把整个视频读进内存，所以多大的视频都能粘
enum FnClipboard {

    /// 剪贴板里有没有可粘贴的东西。这几个查询不会弹 iOS 的「允许粘贴」提示
    static func hasContent() -> Bool {
        let pb = UIPasteboard.general
        if pb.hasImages || pb.hasURLs { return true }
        return pb.contains(pasteboardTypes: [
            UTType.movie.identifier,
            UTType.video.identifier,
            UTType.image.identifier,
            UTType.data.identifier
        ])
    }

    /// 把剪贴板里的每一项拆成待粘贴条目
    static func entries() -> [FnClipEntry] {
        let pb = UIPasteboard.general
        let wanted = [UTType.fileURL, .movie, .video, .image, .data].map(\.identifier)
        var out: [FnClipEntry] = []
        for (i, p) in pb.itemProviders.enumerated() {
            guard wanted.contains(where: { p.hasItemConformingToTypeIdentifier($0) }) else { continue }
            let nm = (p.suggestedName?.isEmpty == false) ? p.suggestedName! : "剪贴板文件\(i + 1)"
            out.append(FnClipEntry(name: nm, provider: p, readyFile: nil))
        }
        if !out.isEmpty { return out }

        // 兜底 1：剪贴板里是一张图（很多 App 拷贝图片只会塞 image）
        if let img = pb.image, let data = img.pngData() {
            if let f = writeTemp(data: data, name: "粘贴图片.png") {
                return [FnClipEntry(name: "粘贴图片.png", provider: nil, readyFile: f)]
            }
        }
        // 兜底 2：剪贴板里是一个文件 URL
        if let u = pb.url, u.isFileURL, let copy = copyToTemp(u, name: u.lastPathComponent) {
            return [FnClipEntry(name: u.lastPathComponent, provider: nil, readyFile: copy)]
        }
        return []
    }

    /// 剪贴板里的一段文字（链接之类）。注意：iOS 读剪贴板会弹一次「是否允许粘贴」，用户点允许后才有值
    static func text() -> String? {
        let pb = UIPasteboard.general
        let raw = pb.string ?? pb.url?.absoluteString
        let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let t, !t.isEmpty else { return nil }
        return t
    }

    /// 把一条剪贴板内容落成临时文件：返回 (本地文件, 文件名)。
    /// 大视频走 loadFileRepresentation（系统在磁盘上生成一份），我们只做一次磁盘拷贝，不进内存。
    static func materialize(_ entry: FnClipEntry) async -> (URL, String)? {
        if let ready = entry.readyFile, FileManager.default.fileExists(atPath: ready.path) {
            return (ready, entry.name)
        }
        guard let p = entry.provider else { return nil }

        for type in [UTType.fileURL, .movie, .video, .image, .data] {
            let id = type.identifier
            guard p.hasItemConformingToTypeIdentifier(id) else { continue }
            // 注意：回调里给的那个 URL 在回调返回后就会被系统删掉，必须在回调里拷走
            let got: URL? = await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
                p.loadFileRepresentation(forTypeIdentifier: id) { url, _ in
                    guard let url else { cont.resume(returning: nil); return }
                    let name = ensuredName(entry.name, type: type)
                    cont.resume(returning: copyToTemp(url, name: name))
                }
            }
            if let f = got {
                return (f, ensuredName(entry.name, type: type))
            }
        }

        // 再兜一层：有的 App 只支持 loadItem 返回 URL
        let itemURL: URL? = await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            p.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { obj, _ in
                if let u = obj as? URL { cont.resume(returning: u) }
                else if let d = obj as? Data, let s = String(data: d, encoding: .utf8),
                        let u = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    cont.resume(returning: u)
                } else { cont.resume(returning: nil) }
            }
        }
        guard let u = itemURL else { return nil }
        let name = ensuredName(entry.name, type: nil)
        return copyToTemp(u, name: name).map { ($0, name) }
    }

    // MARK: - 临时文件

    /// 我们自己管理的临时目录：粘贴进来的东西先落这儿，传完就删
    private static var tempDir: URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("fn_paste", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func copyToTemp(_ src: URL, name: String) -> URL? {
        let safe = FnDownload.sanitize(name)
        let dst = tempDir.appendingPathComponent(UUID().uuidString + "_" + (safe.isEmpty ? "file" : safe))
        try? FileManager.default.removeItem(at: dst)
        // 安全作用域的资源（文件 App 拷来的）要先 startAccessing
        let scoped = src.startAccessingSecurityScopedResource()
        defer { if scoped { src.stopAccessingSecurityScopedResource() } }
        do {
            try FileManager.default.copyItem(at: src, to: dst)
            return dst
        } catch {
            return nil
        }
    }

    static func writeTemp(data: Data, name: String) -> URL? {
        let safe = FnDownload.sanitize(name)
        let dst = tempDir.appendingPathComponent(UUID().uuidString + "_" + (safe.isEmpty ? "file" : safe))
        do {
            try data.write(to: dst, options: .atomic)
            return dst
        } catch { return nil }
    }

    static func cleanTemp(_ url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// 名字没后缀就按类型补一个，别让「粘贴视频」变成没有扩展名的怪文件
    private static func ensuredName(_ name: String, type: UTType?) -> String {
        let ns = name as NSString
        if !ns.pathExtension.isEmpty { return FnDownload.sanitize(name) }
        let ext = type?.preferredFilenameExtension
            ?? (UTType(filenameExtension: ns.pathExtension)?.preferredFilenameExtension)
        let base = FnDownload.sanitize(name)
        guard let ext, !ext.isEmpty else { return base }
        return base + "." + ext
    }
}
