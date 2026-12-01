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
