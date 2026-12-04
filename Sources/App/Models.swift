import Foundation
import UIKit

// MARK: - 服务器配置

struct ServerConfig: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String              // 显示名，例如「硬盘隐私1」
    var host: String              // NAS 的局域网 IP，如 192.168.x.x
    var port: Int = 445           // 一般不用改
    var share: String             // SMB 共享文件夹名
    var user: String = ""         // SMB 用户名
    var remotePath: String = "/"  // 共享内的起始目录
    var isDefault: Bool = false
    var colorTag: Int = 0

    var displaySubtitle: String { "\(host) · \(share)" }
}

// MARK: - 目录项

struct FileItem: Identifiable, Hashable {
    var id: String { path }
    var name: String
    var path: String          // 共享内绝对路径，形如 /第100部/x.mp4
    var isDirectory: Bool
    var size: Int64
    var modified: Date?

    var fileExtension: String { (name as NSString).pathExtension.lowercased() }
    var isVideo: Bool { MediaKind.isVideo(fileExtension) }
    var isImage: Bool { MediaKind.isImage(fileExtension) }
    /// 纯文本类（txt）：点卡片复制内容，封面按视频同一套逻辑找「图片/同名图」
    var isText: Bool { MediaKind.isText(fileExtension) }
    /// 快捷方式类（url / lnk）：点卡片复制链接
    var isShortcut: Bool { MediaKind.isShortcut(fileExtension) }
    /// 需要像视频那样加载封面（视频 / txt / url / lnk）
    var usesVideoCover: Bool { isVideo || isText || isShortcut }
    var isFolderCover: Bool { MediaKind.isCoverName(name) }
    var sizeText: String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
}

enum MediaKind {
    static let videoExtensions: Set<String> = [
        "mp4", "mkv", "avi", "mov", "webm", "m4v", "ts", "m2ts", "mts",
        "rmvb", "rm", "flv", "wmv", "mpg", "mpeg", "3gp", "ogv", "divx", "vob", "iso"
    ]
    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif", "bmp", "heic", "avif", "tiff"
    ]
    static let coverNames: Set<String> = [
        "封面.jpg", "封面.jpeg", "封面.png", "封面.webp",
        "folder.jpg", "folder.jpeg", "folder.png", "folder.webp",
        "cover.jpg", "cover.png", "poster.jpg", "poster.png"
    ]
    /// 纯文本
    static let textExtensions: Set<String> = ["txt"]
    /// 快捷方式（url 链接文件 / Windows 快捷方式）
    static let shortcutExtensions: Set<String> = ["url", "lnk"]

    static func isVideo(_ ext: String) -> Bool { videoExtensions.contains(ext.lowercased()) }
    static func isImage(_ ext: String) -> Bool { imageExtensions.contains(ext.lowercased()) }
    static func isText(_ ext: String) -> Bool { textExtensions.contains(ext.lowercased()) }
    static func isShortcut(_ ext: String) -> Bool { shortcutExtensions.contains(ext.lowercased()) }
    static func isCoverName(_ name: String) -> Bool { coverNames.contains(name.lowercased()) }
}

// MARK: - 常量

enum Models {
    /// 封面文件名候选（按优先级）
    static let coverCandidates = [
        "封面.jpg", "封面.jpeg", "封面.png", "封面.webp",
        "folder.jpg", "folder.jpeg", "folder.png",
        "cover.jpg", "cover.png", "poster.jpg", "poster.png"
    ]

    /// 「保存时选择共享目录」的备用候选共享名（枚举失败时逐个试连；SMB 共享名大小写不敏感）
    static let candidateShares = [
        "Public",
        "Download",
        "影视",
        "照片",
        "共享文件夹",
        "Share"
    ]
}

enum ClipMode: String {
    case none, copy, move
    var title: String { self == .copy ? "复制" : (self == .move ? "移动" : "") }
}

// MARK: - 工具

enum FnUtils {
    /// 自然排序：第2部 排在 第10部 前面
    static func naturalCompare(_ a: String, _ b: String) -> Bool {
        a.compare(b, options: [.numeric, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "zh-Hans"))
            == .orderedAscending
    }

    /// 目录项排序：文件夹在前、「图片」目录与封面文件排到最后、其余自然排序
    static func sorted(_ items: [FileItem]) -> [FileItem] {
        items.sorted { lhs, rhs in
            let lLast = lhs.isDirectory ? (lhs.name == "图片") : lhs.isFolderCover
            let rLast = rhs.isDirectory ? (rhs.name == "图片") : rhs.isFolderCover
            if lLast != rLast { return !lLast }
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return naturalCompare(lhs.name, rhs.name)
        }
    }

    /// 把共享内路径拼成 SMB URL：smb://user:pass@host:port/share/path
    static func smbURL(server: ServerConfig, path: String, password: String) -> URL? {
        smbURLCandidates(server: server, path: path, password: password).first
    }

    /// 同一个文件给出几种「编码写法」。文件夹名/文件名里带 ！…？#%&+ 空格 括号 等特殊字符时，
    /// 不同写法喂给 VLC 的 smb 模块结果不一样，所以一次性都准备好，打不开就换下一种。
    static func smbURLCandidates(server: ServerConfig, path: String, password: String) -> [URL] {
        let encUser = server.user.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed) ?? server.user
        let encPass = password.addingPercentEncoding(withAllowedCharacters: .urlPasswordAllowed) ?? password
        var auth = ""
        if !server.user.isEmpty {
            auth = encUser + (password.isEmpty ? "" : ":" + encPass) + "@"
        }
        let portPart = (server.port == 445) ? "" : ":\(server.port)"
        let base = "smb://\(auth)\(server.host)\(portPart)"

        var out: [URL] = []
        func push(_ s: String) {
            guard let u = URL(string: s) else { return }
            let key = u.absoluteString
            if !out.contains(where: { $0.absoluteString == key }) { out.append(u) }
        }
        func enc(_ comp: String, _ set: CharacterSet) -> String {
            comp.addingPercentEncoding(withAllowedCharacters: set) ?? comp
        }
        func joinEnc(_ set: CharacterSet) -> String {
            path.split(separator: "/").map { enc(String($0), set) }.joined(separator: "/")
        }

        // ① 常规写法：路径按 RFC 路径允许集编码
        push("\(base)/\(enc(server.share, .urlPathAllowed))/\(joinEnc(.urlPathAllowed))")

        // ② 严格写法：除了字母数字和 -._~ 全部编码（对付 ！？#%&+ 空格 括号，以及名字里的 % 号）
        let strict = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        push("\(base)/\(enc(server.share, strict))/\(joinEnc(strict))")

        // ③ 原名直接拼：交给 URL 自己规范化，有些版本反而只有这种能读到中文
        push("\(base)/\(server.share)/\(path)")

        return out
    }

    static func parentPath(_ path: String) -> String {
        let p = path.hasPrefix("/") ? path : "/" + path
        let comps = p.split(separator: "/").map(String.init).dropLast()
        return comps.isEmpty ? "/" : "/" + comps.joined(separator: "/")
    }

    static func join(_ dir: String, _ name: String) -> String {
        let d = dir.hasSuffix("/") ? String(dir.dropLast()) : dir
        return d + "/" + name
    }

    static func fileName(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }
}

// MARK: - 图片缓存（封面）

final class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSString, UIImage>()
    private var missing = Set<String>()
    private let queue = DispatchQueue(label: "fn.image.cache", qos: .utility)

    func image(for key: String) -> UIImage? { cache.object(forKey: key as NSString) }

    func store(_ image: UIImage, for key: String) { cache.setObject(image, forKey: key as NSString) }

    /// 清空缓存（批量提取封面后，让卡片重新读新图）
    func clear() {
        cache.removeAllObjects()
        queue.sync { missing.removeAll() }
    }

    func isMissing(_ key: String) -> Bool { queue.sync { missing.contains(key) } }

    func markMissing(_ key: String) { queue.sync { missing.insert(key) } }

    /// 读一张图（封面 / 缩略图）。key 用于去重，path 是共享内真实路径。
    func loadImage(server: ServerConfig, password: String, path: String, key: String? = nil,
                   completion: @escaping (UIImage?) -> Void) {
        let k = key ?? path
        if let hit = image(for: k) { completion(hit); return }
        if isMissing(k) { completion(nil); return }
        Task {
            let data = try? await SMBStore.shared.readData(server: server, password: password, path: path, maxSize: 16 * 1024 * 1024)
            let img = data.flatMap { UIImage(data: $0) }
            if let img { self.store(img, for: k) } else { self.markMissing(k) }
            await MainActor.run { completion(img) }
        }
    }
}
