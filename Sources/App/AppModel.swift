import Foundation
import Security
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    @Published var servers: [ServerConfig] = []
    @Published var pageSize: Int = 30
    @Published var lastError: String?
    @Published var toastText: String?
    @Published var clipboard: [FileItem] = []
    @Published var clipMode: ClipMode = .none
    @Published var clipboardDir: String = "/"
    /// 从 SMB 目录退回首页时记下刚离开的目录，首页就能「前进」回到它
    @Published var homeForward: [FolderRoute] = []
    /// 「手动提取封面」模式开关：打开后点视频不再全屏播放，而是弹时间轴抽帧
    @Published var coverPickMode: Bool = false
    /// 抽帧时的临时预览图（只用于卡片封面预览，不写盘）
    @Published var coverPickPreview: UIImage? = nil
    @Published var coverPickPreviewPath: String? = nil

    private var toastTask: Task<Void, Never>?

    private let serversKey = "fn.servers"
    private let pageSizeKey = "fn.pageSize"
    private let defaults = UserDefaults(suiteName: "group.fnshare") ?? .standard

    init() {
        load()
    }

    // MARK: - 服务器增删改

    func load() {
        if let data = defaults.data(forKey: serversKey),
           let decoded = try? JSONDecoder().decode([ServerConfig].self, from: data) {
            servers = decoded
        }
        let ps = defaults.integer(forKey: pageSizeKey)
        if ps >= 1 { pageSize = ps }
    }

    func saveServers() {
        if let data = try? JSONEncoder().encode(servers) {
            defaults.set(data, forKey: serversKey)
        }
    }

    func upsert(_ server: ServerConfig, password: String) {
        if let idx = servers.firstIndex(where: { $0.id == server.id }) {
            servers[idx] = server
        } else {
            servers.append(server)
        }
        saveServers()
        Keychain.set(password, account: "smb.\(server.id.uuidString)")
        Task { await SMBStore.shared.disconnect(server) }
    }

    func remove(_ server: ServerConfig) {
        servers.removeAll { $0.id == server.id }
        saveServers()
        Keychain.delete(account: "smb.\(server.id.uuidString)")
        Task { await SMBStore.shared.disconnect(server) }
    }

    func password(for server: ServerConfig) -> String {
        Keychain.get(account: "smb.\(server.id.uuidString)") ?? ""
    }

    func setPageSize(_ n: Int) {
        // 最小 1 个，最大不设上限（等于「全部」）；上限只是防止手滑填个天文数字
        pageSize = max(1, min(100000, n))
        defaults.set(pageSize, forKey: pageSizeKey)
    }

    // MARK: - 提示条

    func toast(_ text: String) {
        toastTask?.cancel()
        toastText = text
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.toastText = nil }
        }
    }

    // MARK: - 常用请求

    func list(_ server: ServerConfig, path: String) async throws -> [FileItem] {
        let pwd = password(for: server)
        let items = try await SMBStore.shared.list(server: server, password: pwd, path: path)
        return FnUtils.sorted(items.filter { !$0.isFolderCover || true })
    }

    // MARK: - 备份图片（只备份「当前打开的文件夹」，含它的所有子文件夹）

    /// 备份进度浮窗是否显示（全局，挂在 App 根视图上）
    @Published var backupVisible = false
    @Published var backupValue: Double = 0
    @Published var backupLabel = ""
    @Published var backupDetail = ""
    @Published var backupRunning = false
    /// 当前这一张图的下载进度（0~1）和名字，单独一条进度条用
    @Published var backupFileValue: Double = 0
    @Published var backupFileName = ""
    private var backupTask: Task<Void, Never>?

    /// NAS 自己的缩略图 / 回收站目录，扫进去只会拖慢速度，直接跳过
    private static let backupSkipDirs: Set<String> = [
        "@eadir", "#recycle", "#snapshot", "@recycle", ".trashes", ".@__thumb",
        "$recycle.bin", "system volume information", ".thumbnails", ".git"
    ]

    /// 扫描出来的图片按路径排好序，一张一张按顺序下（不并发，也不限大小）
    private func sortedForBackup(_ items: [FileItem]) -> [FileItem] {
        items.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// 点「备份图片」：只扫当前这一个文件夹（子文件夹全部包含）。
    /// 在共享根目录点，就是扫这个共享的整个目录；绝不再去翻别的共享。
    func startImageBackup(server: ServerConfig, path: String) {
        guard !backupRunning else { return }
        backupRunning = true
        backupVisible = true
        backupValue = 0
        let root = normRoot(path)
        backupLabel = root == "/" ? "正在扫描整个共享…" : "正在扫描「\(FnUtils.fileName(root))」…"
        backupDetail = ""
        backupFileValue = 0
        backupFileName = ""

        backupTask = Task { [weak self] in
            guard let self else { return }
            await self.runImageBackup(server: server, root: root)
        }
    }

    /// 中途取消（浮窗上点一下就能停）
    func cancelImageBackup() {
        backupTask?.cancel()
    }

    private func normRoot(_ p: String) -> String {
        var s = p.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { s = "/" }
        if !s.hasPrefix("/") { s = "/" + s }
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private func runImageBackup(server: ServerConfig, root: String) async {
        let pwd = password(for: server)
        await SMBStore.shared.resetAbandoned()

        // 第一遍：只往下走当前这一棵树，绝不越到上一级、也不碰别的共享
        var found: [FileItem] = []
        var queue: [String] = [root]
        var seen = Set<String>()
        var scannedDirs = 0

        while !queue.isEmpty {
            if Task.isCancelled { await finishBackup(message: "已取消备份"); return }
            let dir = queue.removeFirst()
            if !seen.insert(dir).inserted { continue }
            scannedDirs += 1
            backupLabel = "扫描第 \(scannedDirs) 个目录"
            backupDetail = "\(FnUtils.fileName(dir)) · 已找到 \(found.count) 张图"
            guard let items = try? await SMBStore.shared.list(server: server, password: pwd, path: dir) else { continue }
            for it in items {
                if it.isDirectory {
                    if Self.backupSkipDirs.contains(it.name.lowercased()) { continue }
                    queue.append(it.path)
                } else if it.isImage {
                    found.append(it)
                }
            }
        }

        guard !found.isEmpty else {
            backupLabel = "没找到图片"
            backupDetail = ""
            backupValue = 1
            await finishBackup(message: "这个文件夹里没有可备份的图片")
            return
        }

        // 第二遍：按路径顺序一张一张地备份（一次只跑一张，不并发）。
        // 本地已有且大小一致的直接跳过，只补新增/变化的
        let ordered = sortedForBackup(found)
        var added = 0, replaced = 0, failed = 0, skipped = 0
        var failedItems: [(FileItem, String)] = []

        for (i, f) in ordered.enumerated() {
            if Task.isCancelled { await finishBackup(message: "已取消备份"); return }
            backupValue = Double(i) / Double(ordered.count)
            backupLabel = "备份 \(i + 1) / \(ordered.count)"
            let sizeText = ByteCountFormatter.string(fromByteCount: max(0, f.size), countStyle: .file)
            backupDetail = "\(sizeText) · 新增 \(added) · 覆盖 \(replaced) · 跳过 \(skipped)"
                + (failed > 0 ? " · 失败 \(failed)" : "")

            let local = CoverStore.shared.localSize(share: server.share, path: f.path)
            if local > 0 && local == f.size { skipped += 1; continue }

            backupFileValue = 0
            backupFileName = f.name

            let firstResult = await backupOne(server: server, pwd: pwd, item: f,
                                              seconds: Self.backupRoundSeconds[0]) { done, total in
                guard total > 0 else { return }
                let ratio = min(1, Double(done) / Double(total))
                Task { @MainActor [weak self] in
                    self?.backupFileValue = ratio
                }
            }
            switch firstResult {
            case .none:
                if local > 0 { replaced += 1 } else { added += 1 }
            case .some(let why):
                failed += 1
                failedItems.append((f, why))
                // 隔离区装不下了才收手（连接不能析构，只能占着）
                if await SMBStore.shared.abandonedCount() >= Self.backupQuarantineLimit {
                    backupLabel = "先停一下"
                    backupDetail = "连接隔离区已满，等 3 秒自动继续"
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    await SMBStore.shared.resetAbandoned()
                }
            }
            backupFileValue = 0
            // 一张写完先喘口气：让上一张的缓冲真正释放掉再开下一张
            await Task.yield()
            try? await Task.sleep(nanoseconds: 40_000_000)
        }

        // 第三遍：失败的自动补跑，最多三轮，全自动，不需要用户再按一次按钮。
        // 逻辑就是「第一遍点火、后面几轮收割」：第一遍那一下已经把云端的抓图请求发出去了，
        // 补跑时数据多半已经在 CloudDrive 本地缓存里，于是几乎都是秒下
        if !failedItems.isEmpty && !Task.isCancelled {
            for round in 1...(Self.backupRoundSeconds.count - 1) {
                if Task.isCancelled { break }
                let pending = failedItems
                if pending.isEmpty { break }
                let budget = Self.backupRoundSeconds[round]
                backupLabel = "自动补跑 第 \(round) 轮（\(pending.count) 张）"
                backupDetail = "这一轮每张最多等 \(Int(budget)) 秒"
                // 给云端一点时间把上一轮触发的缓存写完
                try? await Task.sleep(nanoseconds: 2_000_000_000)

                var stillFailed: [(FileItem, String)] = []
                for (k, pair) in pending.enumerated() {
                    if Task.isCancelled { break }
                    let f = pair.0
                    backupValue = Double(k) / Double(max(1, pending.count))
                    backupDetail = "补跑 \(FnUtils.fileName(FnUtils.parentPath(f.path))) · 第 \(round) 轮"
                    backupFileValue = 0
                    backupFileName = f.name
                    let retryResult = await backupOne(server: server, pwd: pwd, item: f,
                                                      seconds: budget) { done, total in
                        guard total > 0 else { return }
                        let ratio = min(1, Double(done) / Double(total))
                        Task { @MainActor [weak self] in
                            self?.backupFileValue = ratio
                        }
                    }
                    switch retryResult {
                    case .none:
                        failed = max(0, failed - 1)
                        added += 1
                    case .some(let why):
                        stillFailed.append((f, why))
                        if await SMBStore.shared.abandonedCount() >= Self.backupQuarantineLimit {
                            backupDetail = "连接隔离区已满，等 3 秒自动继续"
                            try? await Task.sleep(nanoseconds: 3_000_000_000)
                            await SMBStore.shared.resetAbandoned()
                        }
                    }
                    backupFileValue = 0
                    await Task.yield()
                    try? await Task.sleep(nanoseconds: 30_000_000)
                }
                failedItems = stillFailed
                if failedItems.isEmpty { break }
            }
            failed = failedItems.count
        }

        backupValue = 1
        backupLabel = failed > 0 ? "备份完成（\(failed) 张没下来）" : "备份完成"
        backupDetail = "新增 \(added) · 覆盖 \(replaced) · 跳过 \(skipped)" + (failed > 0 ? " · 失败 \(failed)" : "")
        var msg = "备份完成：新增 \(added)，跳过 \(skipped)"
        if failed > 0 {
            let names = failedItems.prefix(3).map { $0.0.name }.joined(separator: "、")
            msg += "，\(failed) 张重试后仍失败（\(names)\(failed > 3 ? "…" : "")）"
        }
        await finishBackup(message: msg)
    }

    /// 单张图：分块从 NAS 取（每次 256KB）直接写本地，内存里永远只有一小块。
    /// seconds 是这一把的硬超时：首轮故意给得短（快速放弃 = 顺手把云端抓图点着），
    /// 补跑轮再逐步放宽，让已经烘到 CloudDrive 缓存里的图顺利下来。
    private func backupOne(server: ServerConfig, pwd: String, item: FileItem,
                           seconds: Double,
                           onBytes: @escaping (Int64, Int64) -> Void) async -> String? {
        let dest = CoverStore.shared.localURL(share: server.share, path: item.path)
        do {
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        } catch {
            return "建目录失败"
        }
        do {
            try await SMBStore.shared.downloadChunkedWithRetry(
                server: server, password: pwd, path: item.path, to: dest,
                expectedSize: item.size, attempts: 1, perAttemptSeconds: seconds,
                progress: onBytes)
            return nil
        } catch is CancellationError {
            return "已取消"
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// 每轮的超时（秒）：首轮极短，先把云端「点着」并快速跳过卡住的，
    /// 后面几轮数据已经在 CloudDrive 本地缓存里，用更宽的时间把它们收回来
    private static let backupRoundSeconds: [Double] = [4, 6, 10, 15]
    /// 隔离区上限：卡死的连接永不析构（一析构就 SIGBUS），所以数量要有个上限
    private static let backupQuarantineLimit = 24

    // MARK: 清理备份（源上已经删掉的文件，本地备份里也删掉）

    /// 单独的「清理」入口：只删「NAS 上已经不存在」的本地备份文件，不做任何下载
    func startCleanupBackup(server: ServerConfig, path: String) {
        guard !backupRunning else { toast("还有任务在跑，等它结束再来"); return }
        backupRunning = true
        backupVisible = true
        backupValue = 0
        backupFileValue = 0
        backupFileName = ""
        let root = normRoot(path)
        let title = root == "/" ? "整个共享" : FnUtils.fileName(root)
        backupLabel = "正在核对「\(title)」的备份…"
        backupDetail = ""

        backupTask = Task { [weak self] in
            guard let self else { return }
            await self.runCleanupBackup(server: server, root: root)
        }
    }

    private func runCleanupBackup(server: ServerConfig, root: String) async {
        let pwd = password(for: server)

        // 先把这个文件夹（含子文件夹）在 NAS 上现存的全部文件 / 目录列出来
        var remote = Set<String>()
        var remoteDirs = Set<String>([root])
        // 每个目录里「还在的视频」的同名基（用来判断封面图还该不该留）
        var videoBases: [String: Set<String>] = [:]
        var queue: [String] = [root]
        var seen = Set<String>()
        var scanned = 0
        var failedDirs = 0
        // 成功列举过的目录（规范化 key）—— 只有「父目录确实读到了」的本地子项，
        // 才有资格被判定为「NAS 上已经没有了」并删掉，避免云端超时把好数据误删
        var succeededDirs = Set<String>()
        // 每个目录里的文件名（小写）—— 文件级比对按「同目录同名」走，比整条路径更稳
        var remoteNamesByDir: [String: Set<String>] = [:]

        while !queue.isEmpty {
            if Task.isCancelled { await finishBackup(message: "已取消清理"); return }
            let dir = queue.removeFirst()
            if !seen.insert(dir).inserted { continue }
            scanned += 1
            backupLabel = "核对 NAS 第 \(scanned) 个目录"
            backupDetail = FnUtils.fileName(dir)
            do {
                let items = try await SMBStore.shared.list(server: server, password: pwd, path: dir)
                succeededDirs.insert(Self.normPathKey(dir))
                remoteNamesByDir[Self.normPathKey(dir)] = Set(
                    items.filter { !$0.isDirectory }.map {
                        $0.name.precomposedStringWithCanonicalMapping.lowercased()
                    }
                )
                for it in items {
                    if it.isDirectory {
                        if Self.backupSkipDirs.contains(it.name.lowercased()) { continue }
                        remoteDirs.insert(it.path)
                        queue.append(it.path)
                    } else {
                        remote.insert(it.path)
                        if it.isVideo {
                            let base = ((it.name as NSString).deletingPathExtension).lowercased()
                            videoBases[Self.normPathKey(dir), default: []].insert(base)
                        }
                    }
                }
            } catch {
                failedDirs += 1
            }
        }

        // 安全闸改成「按目录」：
        // 以前是任何一个目录读不到就整次放弃，云端偶发超时（CloudDrive）会让清理永远不生效。
        // 现在只要求「这个文件夹本身读到了」；具体每个子项的删除还会再看它父目录是否读到。
        guard scanned > 0, succeededDirs.contains(Self.normPathKey(root)) else {
            await finishBackup(message: "有 \(failedDirs) 个目录读不到，为防误删，本次不清理")
            return
        }

        // 目录级：NAS 上已经不存在的文件夹，本地备份里整棵删掉（含 图片/ 和里面的图）。
        // 比对前统一去掉斜杠 / 大小写 / Unicode 差异，避免 `已读` 这种因为路径写法不同被判成"还在"
        func normKey(_ p: String) -> String { Self.normPathKey(p) }
        let rootKey = normKey(root)
        let remoteKeys = Set(remoteDirs.map { normKey($0) })

        var removedDirs = 0
        let localDirs = CoverStore.shared.listLocalDirs(share: server.share, subPath: root)
            .sorted { $0.count > $1.count }
        for d in localDirs {
            if Task.isCancelled { await finishBackup(message: "已取消清理"); return }
            if normKey(d) == rootKey { continue }
            let isPictureDir = FnUtils.fileName(d) == "图片"
            let parent = FnUtils.parentPath(d)
            // 0) 父目录这次没读到（云端超时 / 断连）→ 不知道 NAS 上还在不在，一律不动
            guard succeededDirs.contains(normKey(parent)) else { continue }
            // 1) 这个目录 NAS 上还在 → 留着
            if remoteKeys.contains(normKey(d)) { continue }
            // 2) 「图片」目录：上一层在 NAS 上还在 → 留着（里面可能是只存在手机里的提取封面）
            if isPictureDir {
                if normKey(parent) == rootKey || remoteKeys.contains(normKey(parent)) { continue }
            }
            // 3) 父目录读到了、里面却没有这层 → NAS 上已经删掉了，连同子目录和图片整棵删掉
            backupLabel = "清理文件夹"
            backupDetail = FnUtils.fileName(d)
            FnLog.log("清理备份", "删文件夹：\(d)")
            CoverStore.shared.remove(share: server.share, path: d)
            removedDirs += 1
        }

        // 再逐个比对本地备份文件：源上没有的才删。
        // 关键例外：手动/批量提取的封面必须一直留着（现在手机备份和 NAS 各一份），
        // 只要「对应那一集视频还在」，这张封面就必须留着，否则一清理就把封面全删光
        let locals = CoverStore.shared.listLocalFiles(share: server.share, subPath: root)
        var removed = 0
        var kept = 0
        for (i, p) in locals.enumerated() {
            if Task.isCancelled { await finishBackup(message: "已取消清理"); return }
            backupValue = locals.isEmpty ? 1 : Double(i) / Double(locals.count)
            backupLabel = "清理 \(i + 1) / \(locals.count)"
            backupDetail = FnUtils.fileName(p)
            // 文件级：按「同目录同名」比对。
            // 父目录这次读到了 → 目录里没有这个文件，就是 NAS 上已经删掉了，可以删本地备份；
            // 父目录没读到 → 保守保留，下次再清
            let parentKey = normKey(FnUtils.parentPath(p))
            if let names = remoteNamesByDir[parentKey] {
                let nameKey = FnUtils.fileName(p).precomposedStringWithCanonicalMapping.lowercased()
                if names.contains(nameKey) { kept += 1; continue }
            } else {
                kept += 1
                continue
            }
            if Self.isCoverOfLivingVideo(localPath: p, videoBases: videoBases) { kept += 1; continue }
            FnLog.log("清理备份", "删文件：\(p)")
            CoverStore.shared.remove(share: server.share, path: p)
            removed += 1
            if i % 20 == 19 { await Task.yield() }
        }

        CoverStore.shared.pruneEmptyDirs()
        backupValue = 1
        backupLabel = "清理完成"
        backupDetail = "保留 \(kept) · 删文件 \(removed) · 删文件夹 \(removedDirs)"
        FnLog.log("清理备份",
                  "根 \(root) · 扫 \(scanned) 个目录（成功 \(succeededDirs.count)，失败 \(failedDirs)）"
                  + " · NAS 现存文件 \(remote.count) · 保留 \(kept) · 删文件 \(removed) · 删文件夹 \(removedDirs)")
        await finishBackup(message: "清理完成：删掉 \(removed) 个文件和 \(removedDirs) 个文件夹")
    }

    /// 路径比对用：去斜杠方向 / 首尾斜杠 / Unicode 规范化 / 大小写差异
    private static func normPathKey(_ p: String) -> String {
        var s = p.replacingOccurrences(of: "\\", with: "/")
        s = s.precomposedStringWithCanonicalMapping
        while s.hasPrefix("/") { s.removeFirst() }
        while s.hasSuffix("/") { s.removeLast() }
        return s.lowercased()
    }

    /// 这张本地文件是不是「某一集还在的视频」的封面：
    /// 1) 放在 图片/ 里、名字（去掉扩展名）跟上一级目录中某个现存视频同名 → 留着
    /// 2) 就是 封面.jpg / cover.jpg / folder.jpg / poster.jpg 这类目录封面 → 留着
    private static func isCoverOfLivingVideo(localPath: String, videoBases: [String: Set<String>]) -> Bool {
        let name = FnUtils.fileName(localPath)
        if MediaKind.isCoverName(name) { return true }
        let dir = FnUtils.parentPath(localPath)
        let base = ((name as NSString).deletingPathExtension)
            .precomposedStringWithCanonicalMapping.lowercased()

        if FnUtils.fileName(dir) == "图片" {
            let videoDir = FnUtils.parentPath(dir)
            if let set = videoBases[Self.normPathKey(videoDir)], set.contains(base) { return true }
        }
        if let set = videoBases[Self.normPathKey(dir)], set.contains(base) { return true }
        return false
    }

    private func finishBackup(message: String) async {
        toast(message)
        backupRunning = false
        backupFileValue = 0
        backupFileName = ""
        try? await Task.sleep(nanoseconds: 1_800_000_000)
        backupVisible = false
    }
}

// MARK: - Keychain

enum Keychain {
    static func set(_ value: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var add = query
        add[kSecValueData as String] = value.data(using: .utf8)!
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

