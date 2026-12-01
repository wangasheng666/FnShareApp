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

    // MARK: - 全盘备份图片（不依赖选中，全局任务：切页面 / 回首页都继续跑）

    /// 备份进度浮窗是否显示（全局，挂在 App 根视图上）
    @Published var backupVisible = false
    @Published var backupValue: Double = 0
    @Published var backupLabel = ""
    @Published var backupDetail = ""
    @Published var backupRunning = false
    private var backupTask: Task<Void, Never>?

    /// NAS 自己的缩略图 / 回收站目录，扫进去只会拖慢速度，直接跳过
    private static let backupSkipDirs: Set<String> = [
        "@eadir", "#recycle", "#snapshot", "@recycle", ".trashes", ".@__thumb",
        "$recycle.bin", "system volume information", ".thumbnails", ".git"
    ]

    /// 点「备份图片」：先递归扫描所有已添加共享的「指定目录」（= 首页添加时填的起始目录），
    /// 再把找到的每一张图下载到 手机/备份/共享名/原目录结构 里，已存在的直接覆盖
    func startImageBackup() {
        guard !backupRunning else { return }
        backupRunning = true
        backupVisible = true
        backupValue = 0
        backupLabel = "正在扫描指定目录…"
        backupDetail = ""

        backupTask = Task { [weak self] in
            guard let self else { return }
            await self.runImageBackup()
        }
    }

    private func normRoot(_ p: String) -> String {
        var s = p.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { s = "/" }
        if !s.hasPrefix("/") { s = "/" + s }
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private func runImageBackup() async {
        // 第一遍：扫描所有共享的指定目录（只往下走这一棵树，绝不越到上一级）
        var found: [(server: ServerConfig, path: String)] = []
        var scannedDirs = 0

        for server in servers {
            let pwd = password(for: server)
            let root = normRoot(server.remotePath)
            var queue: [String] = [root]
            while let dir = queue.first {
                queue.removeFirst()
                scannedDirs += 1
                backupLabel = "扫描「\(server.name)」第 \(scannedDirs) 个目录"
                backupDetail = "已找到 \(found.count) 张图"
                guard let items = try? await SMBStore.shared.list(server: server, password: pwd, path: dir) else { continue }
                for it in items {
                    if it.isDirectory {
                        if Self.backupSkipDirs.contains(it.name.lowercased()) { continue }
                        queue.append(it.path)
                    } else if it.isImage {
                        found.append((server, it.path))
                    }
                }
            }
        }

        guard !found.isEmpty else {
            backupLabel = "没找到图片"
            backupDetail = ""
            backupValue = 1
            await finishBackup(message: "没有找到可备份的图片")
            return
        }

        // 第二遍：下载（已存在的直接覆盖）
        var added = 0, replaced = 0, failed = 0
        for (i, f) in found.enumerated() {
            backupValue = Double(i) / Double(found.count)
            backupLabel = "备份图片 \(i + 1) / \(found.count)"
            backupDetail = "新增 \(added) · 覆盖 \(replaced)" + (failed > 0 ? " · 失败 \(failed)" : "")

            let existed = CoverStore.shared.localExists(share: f.server.share, path: f.path)
            do {
                let data = try await SMBStore.shared.readData(server: f.server, password: password(for: f.server),
                                                              path: f.path, maxSize: 80 * 1024 * 1024)
                CoverStore.shared.save(data, share: f.server.share, path: f.path)
                if existed { replaced += 1 } else { added += 1 }
            } catch {
                failed += 1
            }
        }

        backupValue = 1
        backupLabel = "备份完成"
        backupDetail = "新增 \(added) · 覆盖 \(replaced)" + (failed > 0 ? " · 失败 \(failed)" : "")
        await finishBackup(message: "备份完成：新增 \(added)，覆盖 \(replaced)" + (failed > 0 ? "，失败 \(failed)" : ""))
    }

    private func finishBackup(message: String) async {
        toast(message)
        backupRunning = false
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
