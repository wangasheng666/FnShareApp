import Foundation
import UIKit
import ImageIO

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
    /// 压缩包（漫画模式里点它进漫画阅读器）：zip / cbz / rar / cbr / 7z / cb7 / tar / cbt 都算
    var isZip: Bool { MediaKind.isArchive(fileExtension) }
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
        "jpg", "jpeg", "png", "webp", "gif", "bmp", "heic", "heif", "avif", "tiff", "tif"
    ]
    /// 压缩包（漫画阅读器 / 封面按同名图找）
    static let archiveExtensions: Set<String> = [
        "zip", "cbz", "rar", "cbr", "7z", "cb7", "tar", "cbt"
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
    static func isArchive(_ ext: String) -> Bool { archiveExtensions.contains(ext.lowercased()) }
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

    /// 排序方式（跟电脑资源管理器一致）：名称 / 修改日期 / 类型 / 大小
    static func sorted(_ items: [FileItem], key: FnSortKey = .name, ascending: Bool = true) -> [FileItem] {
        items.sorted { lhs, rhs in
            // 文件夹永远在前、「图片」目录与封面文件永远在最后，倒序也不动这个规则
            let lLast = lhs.isDirectory ? (lhs.name == "图片") : lhs.isFolderCover
            let rLast = rhs.isDirectory ? (rhs.name == "图片") : rhs.isFolderCover
            if lLast != rLast { return !lLast }
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }

            let cmp = compare(lhs, rhs, key: key)
            if cmp == 0 { return naturalCompare(lhs.name, rhs.name) }
            return ascending ? cmp < 0 : cmp > 0
        }
    }

    /// 按字段比较两个条目：返回 -1 / 0 / 1（升序语义）
    private static func compare(_ lhs: FileItem, _ rhs: FileItem, key: FnSortKey) -> Int {
        switch key {
        case .name:
            if naturalCompare(lhs.name, rhs.name) { return -1 }
            if naturalCompare(rhs.name, lhs.name) { return 1 }
            return 0
        case .date:
            let l = lhs.modified ?? Date.distantPast
            let r = rhs.modified ?? Date.distantPast
            if l == r { return 0 }
            return l < r ? -1 : 1
        case .type:
            let le = (lhs.name as NSString).pathExtension.lowercased()
            let re = (rhs.name as NSString).pathExtension.lowercased()
            if le == re { return 0 }
            return le < re ? -1 : 1
        case .size:
            if lhs.size == rhs.size { return 0 }
            return lhs.size < rhs.size ? -1 : 1
        }
    }

    /// 把共享内路径拼成 SMB URL：smb://user:pass@host:port/share/path
    static func smbURL(server: ServerConfig, path: String, password: String) -> URL? {
        smbURLCandidates(server: server, path: path, password: password).first
    }

    /// 同一个文件给出几种「编码写法」。文件夹名/文件名里带 ！…？#%&+ 空格 括号 等特殊字符时，
    /// 不同写法喂给 VLC 的 smb 模块结果不一样，所以一次性都准备好，打不开就换下一种。
    /// - Parameter includeCredentials: false 时网址里**不带**账号密码，凭据改由播放参数单独传。
    ///   这是 VLC 自己的做法：它把凭据存在自己的凭据库里，URL 只留主机/共享/路径。
    ///   账号密码、中文共享名混在一个字符串里，解析器很容易切错段，所以这是首选写法。
    static func smbURLCandidates(server: ServerConfig, path: String, password: String,
                                 includeCredentials: Bool = true) -> [URL] {
        let encUser = server.user.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed) ?? server.user
        let encPass = password.addingPercentEncoding(withAllowedCharacters: .urlPasswordAllowed) ?? password
        var auth = ""
        if includeCredentials, !server.user.isEmpty {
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

    /// 名字比较 / 剔除用的「宽松写法」：
    /// 日语浊点有两种码位（组合用 U+3099 / U+309A 与独立符号 U+309B / U+309C），
    /// 服务器上的名字可能存的是独立符号那种，肉眼看一样字却不同，
    /// 统一换成组合用码位再 NFC 合成，比较和剔除都在这个写法上做。
    static func looseName(_ s: String) -> String {
        var t = s
        t = t.replacingOccurrences(of: "\u{309B}", with: "\u{3099}")
        t = t.replacingOccurrences(of: "\u{309C}", with: "\u{309A}")
        return t.precomposedStringWithCanonicalMapping
    }

    static func fileName(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }
}

// MARK: - 播放方式（内置 / 外接 VLC）

enum FnPlayMode {
    /// true = 点视频直接跳 VLC；false = 走内置播放器
    static let storageKey = "fn.playMode.external"

    /// 默认外接。第一次用（键不存在）返回 true。
    static var isExternal: Bool {
        get {
            if UserDefaults.standard.object(forKey: storageKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: storageKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: storageKey) }
    }

    /// 刚从 VLC 跳出去的那一集路径：回到 App 时用它做「高亮 + 滚到中间」
    static let pendingPathKey = "fn.vlc.pendingPath"
    static var pendingPath: String? {
        get { UserDefaults.standard.string(forKey: pendingPathKey) }
        set {
            if let v = newValue { UserDefaults.standard.set(v, forKey: pendingPathKey) }
            else { UserDefaults.standard.removeObject(forKey: pendingPathKey) }
        }
    }

    /// 内置播放器里「当前正在放的这一集」：上下滑切集时会实时更新。
    /// 退出播放器时按它定位 —— 滑到第 5 集退出，列表就回到第 5 集，而不是最初点开的那一集。
    static let playingPathKey = "fn.playing.path"
    static var playingPath: String? {
        get { UserDefaults.standard.string(forKey: playingPathKey) }
        set {
            if let v = newValue { UserDefaults.standard.set(v, forKey: playingPathKey) }
            else { UserDefaults.standard.removeObject(forKey: playingPathKey) }
        }
    }
}

/// 把一集交给外部 VLC 播放。所有拼链接的脏活集中在这里，列表页和播放页共用。
enum FnVLC {
    /// 没装 VLC 时 canOpenURL 返回 false（Info.plist 里已登记 vlc-x-callback 白名单）
    static var installed: Bool {
        guard let probe = URL(string: "vlc-x-callback://x-callback-url/stream") else { return false }
        return UIApplication.shared.canOpenURL(probe)
    }

    /// x-callback-url 的参数值整体百分号编码：只留 unreserved，其余全转
    private static func enc(_ s: String) -> String {
        let unreserved = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
    }

    /// 跳转。返回 false 表示没装 VLC 或链接拼不出来。
    /// 成功后把 path 记进 FnPlayMode.pendingPath，供回来时高亮定位。
    @discardableResult
    static func play(server: ServerConfig, path: String, password: String) -> Bool {
        guard installed else { return false }
        let candidates = FnUtils.smbURLCandidates(server: server, path: path, password: password)
        guard let first = candidates.first else { return false }

        // 只编码媒体地址；回调地址必须原样给 VLC，否则它解不回来就跳不回我们
        let success = "fnshare://vlc-done"
        let failure = "fnshare://vlc-error"
        guard let url = URL(string:
            "vlc-x-callback://x-callback-url/stream?url=\(enc(first.absoluteString))"
            + "&x-success=\(success)"
            + "&x-error=\(failure)"
            + "&x-source=\(enc("飞牛共享"))") else { return false }

        FnPlayMode.pendingPath = path
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
        return true
    }
}

// MARK: - 图片缓存（封面）

final class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSString, UIImage>()
    private var missing = Set<String>()
    private let queue = DispatchQueue(label: "fn.image.cache", qos: .utility)

    /// 封面最长边：卡片实际显示不到这个尺寸，再大纯属占内存
    private var maxPixel: CGFloat { FnPad.isPad ? 900 : 640 }

    private init() {
        // 封面缓存必须有上限：以前一张 4K 海报原图就是几十 MB，翻几页就被系统杀掉
        cache.totalCostLimit = 128 * 1024 * 1024
        cache.countLimit = 300
    }

    func image(for key: String) -> UIImage? { cache.object(forKey: key as NSString) }

    // MARK: - 封面换代（下拉刷新用）

    /// 封面 key 的「第几代」。下拉刷新时 +1，key 跟着变：
    /// 新图重新去 NAS / 备份里拉一遍，旧图自然交给 NSCache 淘汰，不用整库 clear()
    private var coverEpoch = 0

    func bumpCoverEpoch() { queue.sync { coverEpoch += 1 } }

    /// 统一构造封面 key，所有封面读取/写入都必须走这里，否则换代后新旧 key 对不上
    func coverKey(share: String, path: String) -> String {
        let e = queue.sync { coverEpoch }
        return e == 0 ? "cover:" + share + ":" + path : "cover:" + share + ":" + path + "#" + String(e)
    }

    func store(_ image: UIImage, for key: String) {
        let w = image.size.width * image.scale
        let h = image.size.height * image.scale
        cache.setObject(image, forKey: key as NSString, cost: Int(max(1, w * h * 4)))
    }

    /// 解图时顺手降采样：4K 原图不再整张进内存，卡片只要缩略图
    func decode(_ data: Data) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
            return UIImage(cgImage: cg)
        }
        return UIImage(data: data)
    }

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
            let img = data.flatMap { self.decode($0) }
            if let img { self.store(img, for: k) } else { self.markMissing(k) }
            await MainActor.run { completion(img) }
        }
    }
}

// MARK: - 目录排序方式

/// 跟电脑资源管理器一样的四种排序字段
enum FnSortKey: String, CaseIterable, Identifiable {
    case name, date, type, size
    var id: String { rawValue }
    var title: String {
        switch self {
        case .name: return "名称"
        case .date: return "修改日期"
        case .type: return "类型"
        case .size: return "大小"
        }
    }
}