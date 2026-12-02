import Foundation
import AMSMB2

enum SMBError: LocalizedError {
    case badHost
    case notConnected
    case notFound(String)
    case denied(String)

    var errorDescription: String? {
        switch self {
        case .badHost: return "SMB 地址无效"
        case .notConnected: return "没有连上 SMB 服务器（检查地址、共享名、账号密码）"
        case .notFound(let p): return "找不到：\(p)"
        case .denied(let m): return "权限不足：\(m)"
        }
    }
}

/// 所有 SMB 操作都从这里走，串行在一个 actor 里，避免同一连接并发读写。
actor SMBStore {
    static let shared = SMBStore()

    /// 每个服务器一条长连接
    private var clients: [UUID: SMB2Manager] = [:]

    private func normalize(_ p: String) -> String {
        let t = p.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return "/" }
        return t.hasPrefix("/") ? t : "/" + t
    }

    func disconnect(_ server: ServerConfig) {
        guard let c = clients.removeValue(forKey: server.id) else { return }
        Task { try? await c.disconnectShare(gracefully: false) }
    }

    func disconnectAll() {
        let all = clients
        clients.removeAll()
        Task {
            for (_, c) in all { try? await c.disconnectShare(gracefully: false) }
        }
    }

    /// 取（或建立）某个服务器的连接
    private func client(_ server: ServerConfig, password: String) async throws -> SMB2Manager {
        if let c = clients[server.id] { return c }

        var comps = URLComponents()
        comps.scheme = "smb"
        comps.host = server.host
        if server.port != 445 { comps.port = server.port }
        guard let url = comps.url, url.host != nil else { throw SMBError.badHost }

        let user = server.user.isEmpty ? "guest" : server.user
        let credential = URLCredential(user: user, password: password, persistence: .forSession)
        guard let manager = SMB2Manager(url: url, credential: credential) else { throw SMBError.badHost }
        manager.timeout = 30

        do {
            try await manager.connectShare(name: server.share, encrypted: false)
        } catch {
            try? await manager.disconnectShare(gracefully: false)
            if !server.user.isEmpty {
                throw SMBError.denied(error.localizedDescription)
            }
            throw SMBError.notConnected
        }

        clients[server.id] = manager
        return manager
    }

    // MARK: 列目录
    func list(server: ServerConfig, password: String, path: String) async throws -> [FileItem] {
        let c = try await client(server, password: password)
        let p = normalize(path)
        let raw: [[URLResourceKey: any Sendable]]
        do {
            raw = try await c.contentsOfDirectory(atPath: p)
        } catch {
            throw SMBError.notFound(p)
        }

        var items: [FileItem] = []
        items.reserveCapacity(raw.count)
        for entry in raw {
            guard let name = entry[.nameKey] as? String, !name.isEmpty, name != ".", name != ".." else { continue }
            let kind = entry[.fileResourceTypeKey] as? URLFileResourceType
            let isDir = (kind == .directory)
            var size: Int64 = 0
            if let s = entry[.fileSizeKey] as? Int64 { size = s }
            else if let s = entry[.fileSizeKey] as? Int { size = Int64(s) }
            else if let s = entry[.fileSizeKey] as? NSNumber { size = s.int64Value }
            let mtime = entry[.contentModificationDateKey] as? Date
            let itemPath = normalize((entry[.pathKey] as? String) ?? FnUtils.join(p, name))
            items.append(FileItem(
                name: name,
                path: itemPath,
                isDirectory: isDir,
                size: isDir ? 0 : max(0, size),
                modified: mtime
            ))
        }
        return items
    }

    // MARK: 共享根目录时间（首页卡片显示「文件夹 2026-11-25」用）

    func rootModified(server: ServerConfig, password: String) async -> Date? {
        guard let c = try? await client(server, password: password) else { return nil }
        guard let attrs = try? await c.attributesOfItem(atPath: "/") else { return nil }
        return attrs[.contentModificationDateKey] as? Date
    }

    // MARK: 读文件（封面 / 字幕 / 小图）
    func readData(server: ServerConfig, password: String, path: String, maxSize: Int64 = 40 * 1024 * 1024) async throws -> Data {
        let c = try await client(server, password: password)
        if let attrs = try? await c.attributesOfItem(atPath: path) {
            var size: Int64 = 0
            if let s = attrs[.fileSizeKey] as? Int64 { size = s }
            else if let s = attrs[.fileSizeKey] as? Int { size = Int64(s) }
            else if let s = attrs[.fileSizeKey] as? NSNumber { size = s.int64Value }
            if size > maxSize {
                throw SMBError.denied("文件过大（\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))）")
            }
        }
        return try await c.contents(atPath: path)
    }

    // MARK: 文件操作
    func remove(server: ServerConfig, password: String, path: String) async throws {
        let c = try await client(server, password: password)
        try await c.removeItem(atPath: path)
    }

    /// 递归删除目录（先删里面，再删自己）
    func removeTree(server: ServerConfig, password: String, path: String) async throws {
        if let list = try? await self.list(server: server, password: password, path: path) {
            for it in list where it.isDirectory {
                try await removeTree(server: server, password: password, path: it.path)
            }
        }
        try await remove(server: server, password: password, path: path)
    }

    func rename(server: ServerConfig, password: String, from: String, to: String) async throws {
        let c = try await client(server, password: password)
        try await c.moveItem(atPath: from, toPath: to)
    }

    func move(server: ServerConfig, password: String, from: String, to: String) async throws {
        let c = try await client(server, password: password)
        try await c.moveItem(atPath: from, toPath: to)
    }

    func copy(server: ServerConfig, password: String, from: String, to: String) async throws {
        let c = try await client(server, password: password)
        try await c.copyItem(atPath: from, toPath: to, recursive: true, progress: nil)
    }

    func createFolder(server: ServerConfig, password: String, path: String) async throws {
        let c = try await client(server, password: password)
        try await c.createDirectory(atPath: normalize(path))
    }

    /// 确保某个目录存在：存在就返回 true，不存在就新建；建完还会再确认一次
    func ensureFolder(server: ServerConfig, password: String, path: String) async -> Bool {
        await ensureFolderDetailed(server: server, password: password, path: path) == nil
    }

    /// 确保目录存在；返回 nil 表示成功，否则返回失败原因（用于界面提示）
    /// 判断存在与否不用 attributesOfItem（对刚建的目录常常查不到），改成列父目录看名字
    func ensureFolderDetailed(server: ServerConfig, password: String, path: String) async -> String? {
        guard let c = try? await client(server, password: password) else { return "连接共享失败" }
        let p = normalize(path)
        let parent = FnUtils.parentPath(p)
        let base = (p as NSString).lastPathComponent

        func names() async -> [String]? {
            guard let raw = try? await c.contentsOfDirectory(atPath: parent) else { return nil }
            return raw.compactMap { $0[.nameKey] as? String }
        }
        func found(_ list: [String]) -> Bool {
            list.contains { $0.compare(base, options: .caseInsensitive) == .orderedSame }
        }

        if let list = await names(), found(list) { return nil }

        var lastErr: String?
        for _ in 0..<2 {
            do {
                try await c.createDirectory(atPath: p)
            } catch {
                lastErr = error.localizedDescription
            }
            if let list = await names(), found(list) { return nil }
            if (try? await c.attributesOfItem(atPath: p)) != nil { return nil }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        if let list = await names() {
            return "建目录失败（父目录 \(parent) 里有 \(list.count) 项，没有「\(base)」）：\(lastErr ?? "未知原因")"
        }
        return "父目录打不开：\(parent)"
    }

    func write(server: ServerConfig, password: String, data: Data, to path: String) async throws {
        let c = try await client(server, password: password)
        try await c.write(data: data, toPath: path, progress: nil)
    }

    /// 目标路径是否已存在
    func exists(server: ServerConfig, password: String, path: String) async -> Bool {
        guard let c = try? await client(server, password: password) else { return false }
        return (try? await c.attributesOfItem(atPath: path)) != nil
    }

    // MARK: 共享枚举（SRVSVC：直接问服务器有哪些共享，名字 100% 准确）

    /// 真正向 NAS 要共享列表；失败时抛出真实错误，方便界面显示原因
    func listShares(host: String, port: Int, user: String, password: String,
                    includeHidden: Bool = false) async throws -> [(name: String, comment: String)] {
        var comps = URLComponents()
        comps.scheme = "smb"
        comps.host = host
        if port != 445 { comps.port = port }
        guard let url = comps.url, url.host != nil else { throw SMBError.badHost }

        let credential = URLCredential(user: user.isEmpty ? "guest" : user,
                                       password: password, persistence: .forSession)
        guard let m = SMB2Manager(url: url, credential: credential) else { throw SMBError.badHost }
        m.timeout = 20

        // 先连 IPC$（共享枚举走它），连不上也继续试，AMSMB2 会自己连
        try? await m.connectShare(name: "IPC$", encrypted: false)
        do {
            let raw = try await m.listShares(enumerateHidden: includeHidden)
            try? await m.disconnectShare(gracefully: false)
            return raw.map { (name: $0.name, comment: $0.comment) }
        } catch {
            try? await m.disconnectShare(gracefully: false)
            throw SMBError.denied(error.localizedDescription)
        }
    }

    /// 枚举不出来的备用手段：逐个试连。返回 nil 表示能用，否则返回错误描述
    func probeShare(host: String, port: Int, user: String, password: String, share: String) async -> String? {
        var comps = URLComponents()
        comps.scheme = "smb"
        comps.host = host
        if port != 445 { comps.port = port }
        guard let url = comps.url, url.host != nil else { return "地址无效" }
        let credential = URLCredential(user: user.isEmpty ? "guest" : user,
                                       password: password, persistence: .forSession)
        guard let m = SMB2Manager(url: url, credential: credential) else { return "地址无效" }
        m.timeout = 8
        do {
            try await m.connectShare(name: share, encrypted: false)
        } catch {
            try? await m.disconnectShare(gracefully: false)
            return error.localizedDescription
        }
        do {
            _ = try await m.contentsOfDirectory(atPath: "/")
        } catch {
            try? await m.disconnectShare(gracefully: false)
            return error.localizedDescription
        }
        try? await m.disconnectShare(gracefully: false)
        return nil
    }
}
