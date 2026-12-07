import Foundation
import UIKit

/// 封面 / 图片本地备份仓库。
/// 手机沙盒 Documents/备份 下按「共享名/目录结构」原样镜像 SMB 上的文件，
/// 这样既能让封面秒开（读本地），也能在「文件」App 里直接翻到备份。
final class CoverStore {
    static let shared = CoverStore()

    private let fm = FileManager.default
    private var openSessions = Set<String>()

    // MARK: - 查封面时的短期缓存
    /// 「这张卡确实没有封面」的记忆：一页里几十个文件夹 / 视频，不必每次都去 SMB 问一遍
    private var missCache: [String: Date] = [:]
    /// 「图片/ 目录里都有什么」的记忆：同一个目录里的视频共用一次列目录结果
    private var dirCache: [String: ([FileItem], Date)] = [:]
    private let cacheLock = NSLock()
    private let missTTL: TimeInterval = 240
    private let dirTTL: TimeInterval = 25

    private func isMiss(_ key: String) -> Bool {
        cacheLock.lock(); defer { cacheLock.unlock() }
        guard let t = missCache[key] else { return false }
        if Date().timeIntervalSince(t) > missTTL { missCache.removeValue(forKey: key); return false }
        return true
    }

    private func noteMiss(_ key: String) {
        cacheLock.lock(); missCache[key] = Date(); cacheLock.unlock()
    }

    /// 上传 / 提取 / 覆盖封面之后必须清掉：不然新封面要等 4 分钟才显示
    func clearLookupCaches() {
        cacheLock.lock()
        missCache.removeAll()
        dirCache.removeAll()
        cacheLock.unlock()
    }

    /// 列目录（带 25 秒缓存）：一排视频卡片只要问一次「图片/」里有什么
    private func cachedList(server: ServerConfig, password: String, path: String) async -> [FileItem]? {
        let key = server.share + ":" + path
        cacheLock.lock()
        if let (l, t) = dirCache[key], Date().timeIntervalSince(t) < dirTTL {
            cacheLock.unlock()
            return l
        }
        cacheLock.unlock()
        guard let l = try? await SMBStore.shared.list(server: server, password: password, path: path) else {
            return nil
        }
        cacheLock.lock(); dirCache[key] = (l, Date()); cacheLock.unlock()
        return l
    }

    /// Documents/备份
    var root: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return docs.appendingPathComponent("备份", isDirectory: true)
    }

    func rootPath() -> String { root.path }

    /// 共享名做一次合法化（去掉不允许的字符）
    private func shareFolder(_ share: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let cleaned = share.components(separatedBy: bad).joined(separator: "_")
        return cleaned.isEmpty ? "share" : cleaned
    }

    /// SMB 路径 -> 本地镜像文件 URL
    func localURL(share: String, path: String) -> URL {
        var url = root.appendingPathComponent(shareFolder(share), isDirectory: true)
        let comps = path.split(separator: "/").map(String.init)
        for c in comps { url = url.appendingPathComponent(c) }
        return url
    }

    func localExists(share: String, path: String) -> Bool {
        fm.fileExists(atPath: localURL(share: share, path: path).path)
    }

    func localImage(share: String, path: String) -> UIImage? {
        let url = localURL(share: share, path: path)
        guard fm.fileExists(atPath: url.path) else { return nil }
        if let data = try? Data(contentsOf: url), let img = ImageCache.shared.decode(data) { return img }
        return nil
    }

    /// 最近一次写盘失败的原因（存储满 / 文件被占用等），给界面提示用
    private(set) var lastWriteError: String?

    @discardableResult
    func save(_ data: Data, share: String, path: String) -> Bool {
        let url = localURL(share: share, path: path)
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            lastWriteError = nil
            return true
        } catch {
            // 以前这里是 try? 静默吞掉，用户只看到「备份完成」但文件其实没落地
            lastWriteError = error.localizedDescription
            return false
        }
    }

    /// 在本地备份镜像里建一个文件夹（封面存放目录用）
    func ensureFolder(share: String, path: String) {
        let url = localURL(share: share, path: path)
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func remove(share: String, path: String) {
        let url = localURL(share: share, path: path)
        try? fm.removeItem(at: url)
    }

    /// NAS 上的文件/文件夹移动了，本地备份镜像跟着移动（含它下面的 图片/）
    func moveLocal(share: String, from: String, to: String) {
        guard from != to else { return }
        let src = localURL(share: share, path: from)
        let dst = localURL(share: share, path: to)
        guard fm.fileExists(atPath: src.path) else { return }
        if fm.fileExists(atPath: dst.path) { try? fm.removeItem(at: dst) }
        try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.moveItem(at: src, to: dst)
    }

    /// NAS 上的文件/文件夹复制了，本地备份镜像跟着复制一份
    func copyLocal(share: String, from: String, to: String) {
        let src = localURL(share: share, path: from)
        let dst = localURL(share: share, path: to)
        guard fm.fileExists(atPath: src.path) else { return }
        if fm.fileExists(atPath: dst.path) { try? fm.removeItem(at: dst) }
        try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.copyItem(at: src, to: dst)
    }

    /// 清理某个视频目录下「图片」文件夹里、名字对不上任何视频的图（只保留与视频同名的封面）
    /// 直接对本地目录做列举 / 删除，不绕相对路径，删完再列一次确认
    /// - Returns: 扫到几张、删掉几张、剩几张
    @discardableResult
    func pruneFrames(share: String, videoDir: String, videoNames: [String]) -> (scanned: Int, removed: Int, left: Int) {
        let framesDir = videoDir.contains("/图片") ? videoDir : FnUtils.join(videoDir, "图片")
        let dirURL = localURL(share: share, path: framesDir)
        guard fm.fileExists(atPath: dirURL.path) else { return (0, 0, 0) }

        func norm(_ s: String) -> String {
            ((s as NSString).deletingPathExtension).precomposedStringWithCanonicalMapping.lowercased()
        }
        let bases = Set(videoNames.filter { !$0.isEmpty }.map(norm))
        guard !bases.isEmpty else { return (0, 0, 0) }

        let keep: Set<String> = ["封面", "cover", "folder", "poster"]
        var scanned = 0
        var removed = 0
        let files = (try? fm.contentsOfDirectory(at: dirURL,
                                                includingPropertiesForKeys: [.isRegularFileKey],
                                                options: [.skipsHiddenFiles])) ?? []
        for f in files {
            let isFile = (try? f.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
            if !isFile { continue }
            scanned += 1
            let base = norm(f.lastPathComponent)
            if keep.contains(base) { continue }
            if bases.contains(base) { continue }
            // 同名视频存在就算对上，删掉这一张
            try? fm.removeItem(at: f)
            if !fm.fileExists(atPath: f.path) { removed += 1 }
        }
        let left = ((try? fm.contentsOfDirectory(atPath: dirURL.path)) ?? []).count
        return (scanned, removed, left)
    }

    func localSize(share: String, path: String) -> Int64 {
        let url = localURL(share: share, path: path)
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// 列出某个本地镜像目录下的所有文件（相对共享根的路径）
    func listLocalFiles(share: String, subPath: String) -> [String] {
        let base = localURL(share: share, path: subPath)
        var out: [String] = []
        guard let en = fm.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
            return out
        }
        for case let url as URL in en {
            let isFile = (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
            if !isFile { continue }
            let full = url.path
            let rootPrefix = localURL(share: share, path: "/").path
            var rel = full.hasPrefix(rootPrefix) ? String(full.dropFirst(rootPrefix.count)) : full
            if !rel.hasPrefix("/") { rel = "/" + rel }
            out.append(rel)
        }
        return out
    }

    // MARK: - 封面解析

    /// 列出某个本地镜像目录下的所有子目录（相对共享根的路径，不含自身）
    func listLocalDirs(share: String, subPath: String) -> [String] {
        let base = localURL(share: share, path: subPath)
        var out: [String] = []
        guard let en = fm.enumerator(at: base, includingPropertiesForKeys: [.isDirectoryKey],
                                     options: [.skipsHiddenFiles]) else { return out }
        for case let url as URL in en {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if !isDir { continue }
            out.append(relPath(share: share, url: url))
        }
        return out
    }

    /// 本地 URL -> 相对共享根的路径（/F/隐私2/漫画/xxx）
    private func relPath(share: String, url: URL) -> String {
        let rootPrefix = localURL(share: share, path: "/").path
        let full = url.path
        var rel = full.hasPrefix(rootPrefix) ? String(full.dropFirst(rootPrefix.count)) : full
        if !rel.hasPrefix("/") { rel = "/" + rel }
        return rel
    }

    /// 文件夹卡片：按网页优先级找封面文件
    func folderCover(server: ServerConfig, password: String, folderPath: String, nameKey: String) async -> UIImage? {
        if let hit = ImageCache.shared.image(for: nameKey) { return hit }
        if isMiss(nameKey) { return nil }
        for name in Models.coverCandidates {
            let p = FnUtils.join(folderPath, name)
            if let local = localImage(share: server.share, path: p) {
                ImageCache.shared.store(local, for: nameKey)
                return local
            }
            if let data = try? await SMBStore.shared.readData(server: server, password: password, path: p, maxSize: 12 * 1024 * 1024),
               let img = ImageCache.shared.decode(data) {
                save(data, share: server.share, path: p)
                ImageCache.shared.store(img, for: nameKey)
                return img
            }
        }
        noteMiss(nameKey)
        return nil
    }

    /// 视频 / 压缩包共用：找同目录「图片」文件夹里与文件同名的图片（扩展名不限）
    /// 只认名字（去扩展名、大小写/全半角不敏感），绝不解析文件内容
    func sameNameCover(server: ServerConfig, password: String, filePath: String, nameKey: String) async -> UIImage? {
        if let hit = ImageCache.shared.image(for: nameKey) { return hit }
        if isMiss(nameKey) { return nil }
        let dir = FnUtils.parentPath(filePath)
        let base = ((FnUtils.fileName(filePath) as NSString).deletingPathExtension)
        let framesDir = filePath.contains("/图片/") ? dir : FnUtils.join(dir, "图片")

        func norm(_ s: String) -> String {
            (s as NSString).deletingPathExtension
                .precomposedStringWithCanonicalMapping
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
        }
        let target = norm(base)

        // 1) 本地镜像：列一次目录按名字比，不再靠猜扩展名（大小写 / 全半角都认）
        let localNames = (try? fm.contentsOfDirectory(atPath: localURL(share: server.share, path: framesDir).path)) ?? []
        if let hitName = localNames.first(where: { n in
            !n.hasPrefix(".") && MediaKind.isImage((n as NSString).pathExtension) && norm(n) == target
        }) {
            let p = FnUtils.join(framesDir, hitName)
            if let img = localImage(share: server.share, path: p) {
                ImageCache.shared.store(img, for: nameKey)
                return img
            }
        }

        // 2) 再问 SMB：整页共用一次「图片」目录列举结果（25 秒缓存）
        if let list = await cachedList(server: server, password: password, path: framesDir) {
            let hit = list.first { it in
                !it.isDirectory && MediaKind.isImage(it.fileExtension) && norm(it.name) == target
            }
            if let hit,
               let data = try? await SMBStore.shared.readData(server: server, password: password, path: hit.path, maxSize: 12 * 1024 * 1024),
               let img = ImageCache.shared.decode(data) {
                save(data, share: server.share, path: hit.path)
                ImageCache.shared.store(img, for: nameKey)
                return img
            }
        }
        // 严格只认「同目录 图片/ 里与文件同名的图」：找不到就 nil，
        // 卡片显示灰色占位（不拿本目录 封面.jpg 顶替，也不从别处借图）
        noteMiss(nameKey)
        return nil
    }

    /// 视频卡片
    func videoCover(server: ServerConfig, password: String, videoPath: String, nameKey: String) async -> UIImage? {
        await sameNameCover(server: server, password: password, filePath: videoPath, nameKey: nameKey)
    }

    /// 压缩包卡片（zip/cbz/rar/cbr/7z/cb7/tar/cbt）：和视频完全同一套，只按同名图找
    func zipCover(server: ServerConfig, password: String, zipPath: String, size: Int64, nameKey: String) async -> UIImage? {
        _ = size
        return await sameNameCover(server: server, password: password, filePath: zipPath, nameKey: nameKey)
    }

    /// 普通图片：优先本地
    func imageCover(server: ServerConfig, password: String, imagePath: String, nameKey: String) async -> UIImage? {
        if let hit = ImageCache.shared.image(for: nameKey) { return hit }
        if isMiss(nameKey) { return nil }
        if let local = localImage(share: server.share, path: imagePath) {
            ImageCache.shared.store(local, for: nameKey)
            return local
        }
        if let data = try? await SMBStore.shared.readData(server: server, password: password, path: imagePath, maxSize: 12 * 1024 * 1024),
           let img = ImageCache.shared.decode(data) {
            save(data, share: server.share, path: imagePath)
            ImageCache.shared.store(img, for: nameKey)
            return img
        }
        noteMiss(nameKey)
        return nil
    }

    // MARK: - 备份同步（「更新」按钮）

    struct SyncPlan {
        var missing: [String] = []      // 源里有、备份没有
        var extra: [String] = []        // 备份里有、源里没有
        var mismatch: [String] = []     // 两边都有但大小不同
        var junk: [String] = []         // 图片文件夹里的杂图（有视频的目录才处理）
    }

    /// 需要备份的文件：封面类文件名，或位于 图片/ 目录下的图片
    private func isBackupWorthy(path: String, name: String) -> Bool {
        if MediaKind.isCoverName(name) { return true }
        let dir = FnUtils.parentPath(path)
        let dirName = FnUtils.fileName(dir)
        if dirName == "图片", MediaKind.isImage((name as NSString).pathExtension) { return true }
        return false
    }

    /// 扫描 SMB 一棵子树（限制深度/数量），收集需要备份的文件名 -> 大小
    /// progress：0…1 的进度 + 当前正在做的动作文字
    func scanRemote(server: ServerConfig, password: String, subPath: String,
                    progress: ((Double, String) -> Void)? = nil) async -> [String: Int64] {
        var out: [String: Int64] = [:]
        var queue: [(String, Int)] = [(subPath, 0)]
        var visited = 0
        let cap = 200
        progress?(0.02, "开始扫描共享目录…")
        while !queue.isEmpty && visited < cap {
            let (cur, depth) = queue.removeFirst()
            visited += 1
            progress?(min(0.9, Double(visited) / Double(cap)),
                      "正在扫描：\(FnUtils.fileName(cur).isEmpty ? cur : FnUtils.fileName(cur))（第 \(visited) 个目录）")
            guard let list = try? await SMBStore.shared.list(server: server, password: password, path: cur) else { continue }
            for it in list {
                if it.isDirectory {
                    if depth < 4 { queue.append((it.path, depth + 1)) }
                } else if isBackupWorthy(path: it.path, name: it.name) {
                    out[it.path] = it.size
                }
            }
        }
        progress?(0.92, "正在比对本地备份…")
        return out
    }

    func makePlan(server: ServerConfig, password: String, subPath: String,
                  progress: ((Double, String) -> Void)? = nil) async -> SyncPlan {
        var plan = SyncPlan()
        let remote = await scanRemote(server: server, password: password, subPath: subPath, progress: progress)
        let local = listLocalFiles(share: server.share, subPath: subPath)
        for (p, size) in remote {
            if local.isEmpty || !local.contains(p) {
                plan.missing.append(p)
            } else {
                let lsize = localSize(share: server.share, path: p)
                if size > 0 && lsize != size { plan.mismatch.append(p) }
            }
        }
        for p in local where remote[p] == nil {
            plan.extra.append(p)
        }
        // 图片文件夹杂图：目录里一个视频都没有就整块跳过
        let frameDirs = Set(remote.keys.filter { FnUtils.fileName(FnUtils.parentPath($0)) == "图片" }
            .map { FnUtils.parentPath($0) })
        for d in frameDirs {
            let parent = FnUtils.parentPath(d)
            guard let list = try? await SMBStore.shared.list(server: server, password: password, path: parent) else { continue }
            let videos = list.filter { !$0.isDirectory && $0.isVideo }
            if videos.isEmpty { continue }
            let bases = Set(videos.map { ($0.name as NSString).deletingPathExtension.lowercased() })
            for p in local where FnUtils.parentPath(p) == d {
                let name = FnUtils.fileName(p)
                if namespace(name) { continue }
                if baseLower(name) == "封面" { continue }
                if !bases.contains(baseLower(name)) { plan.junk.append(p) }
            }
        }
        // 去重
        plan.missing = Array(Set(plan.missing))
        plan.extra = Array(Set(plan.extra))
        plan.mismatch = Array(Set(plan.mismatch))
        plan.junk = Array(Set(plan.junk))
        plan.missing.sort()
        plan.extra.sort()
        plan.mismatch.sort()
        plan.junk.sort()
        progress?(1.0, "统计完成")
        return plan
    }

    private func baseLower(_ name: String) -> String {
        ((name as NSString).deletingPathExtension).lowercased()
    }

    private func namespace(_ name: String) -> Bool { MediaKind.isCoverName(name) }

    /// 执行同步
    func applyPlan(server: ServerConfig, password: String, plan: SyncPlan,
                   progress: ((Double, String) -> Void)? = nil) async -> (deleted: Int, added: Int) {
        var deleted = 0
        var added = 0
        var failed = 0
        let total = max(1, plan.extra.count + plan.junk.count + plan.mismatch.count + plan.missing.count)
        var done = 0
        progress?(0.0, "开始执行…")
        for p in plan.extra + plan.junk {
            remove(share: server.share, path: p)
            deleted += 1
            done += 1
            progress?(Double(done) / Double(total), "正在删除多余文件 \(done)/\(total)")
        }
        for p in plan.mismatch + plan.missing {
            if let data = try? await SMBStore.shared.readData(server: server, password: password, path: p, maxSize: 12 * 1024 * 1024) {
                if save(data, share: server.share, path: p) { added += 1 } else { failed += 1 }
            } else {
                failed += 1
            }
            done += 1
            progress?(Double(done) / Double(total), "正在补齐文件 \(done)/\(total)")
        }
        pruneEmptyDirs()
        if failed > 0 {
            let why = lastWriteError.map { "：\($0)" } ?? ""
            progress?(1.0, "执行完成，\(failed) 个文件没存下来\(why)")
        } else {
            progress?(1.0, "执行完成")
        }
        return (deleted, added)
    }

    /// 清掉因删文件而变空的目录（保留 备份 根）
    func pruneEmptyDirs() {
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return }
        var dirs: [URL] = []
        for case let url as URL in en {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDir { dirs.append(url) }
        }
        for d in dirs.sorted(by: { $0.path.count > $1.path.count }) {
            let contents = (try? fm.contentsOfDirectory(atPath: d.path)) ?? []
            if contents.isEmpty { try? fm.removeItem(at: d) }
        }
    }
}

/// 记住解压密码：阅读器解锁成功后存下来，列表里的封面要用它去取包内第一张图
enum FnZipPassword {
    private static func key(_ path: String) -> String { "fn.comic.pwd." + path }

    static func stored(_ path: String) -> String? {
        let v = UserDefaults.standard.string(forKey: key(path)) ?? ""
        return v.isEmpty ? nil : v
    }

    static func save(_ pwd: String, path: String) {
        let p = pwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return }
        UserDefaults.standard.set(p, forKey: key(path))
    }
}
