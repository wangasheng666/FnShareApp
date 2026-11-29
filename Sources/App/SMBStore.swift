import Foundation
import AMSMB2

enum SMBError: LocalizedError {
    case badHost, notConnected, notFound(String), denied(String)
    var errorDescription: String? {
        switch self {
        case .badHost: return "SMB 地址无效"
        case .notConnected: return "没有连上 SMB 服务器"
        case .notFound(let p): return "找不到：\(p)"
        case .denied(let m): return "权限不足：\(m)"
        }
    }
}

/// 所有 SMB 操作都从这里走，串行在一个 actor 里，避免同一连接并发读写。
actor SMBStore {
    static let shared = SMBStore()

    private var sessions: [UUID: SMBSession] = [:]

    func disconnect(_ server: ServerConfig) {
        sessions[server.id] = nil
    }

    func disconnectAll() {
        sessions.removeAll()
    }

    private func session(_ server: ServerConfig, password: String) async throws -> SMBSession {
        if let s = sessions[server.id] { return s }
        var comps = URLComponents()
        comps.scheme = "smb"
        comps.host = server.host
        if server.port != 445 { comps.port = server.port }
        guard let url = comps.url else { throw SMBError.badHost }

        let client = AMSMB2(url: url, user: server.user, password: password)
        do {
            let s = try await client.connectShare(name: server.share)
            sessions[server.id] = s
            return s
        } catch {
            if !server.user.isEmpty { throw SMBError.denied(error.localizedDescription) }
            throw SMBError.notConnected
        }
    }

    // MARK: 列目录
    func list(server: ServerConfig, password: String, path: String) async throws -> [FileItem] {
        let s = try await session(server, password: password)
        let normalized = path.isEmpty ? "/" : (path.hasPrefix("/") ? path : "/" + path)
        let raw = try await s.contentsOfDirectory(atPath: normalized)
        return raw.map { item in
            let itemPath: String = {
                let p = item.path
                return p.hasPrefix("/") ? p : "/" + p
            }()
            let mtime = Date(timeIntervalSince1970: TimeInterval(max(item.stat.mtime, 0)))
            return FileItem(
                name: FnUtils.fileName(itemPath),
                path: itemPath,
                isDirectory: item.isDirectory,
                size: Int64(item.stat.size),
                modified: mtime
            )
        }
    }

    // MARK: 读文件（封面 / 字幕 / 小图）
    func readData(server: ServerConfig, password: String, path: String, maxSize: Int64 = 40 * 1024 * 1024) async throws -> Data {
        let s = try await session(server, password: password)
        if let attrs = try? await s.attributesOfItem(atPath: path), Int64(attrs.size) > maxSize {
            throw SMBError.denied("文件过大（\(ByteCountFormatter.string(fromByteCount: Int64(attrs.size), countStyle: .file))）")
        }
        return try await s.contents(atPath: path)
    }

    // MARK: 文件操作
    func remove(server: ServerConfig, password: String, path: String) async throws {
        let s = try await session(server, password: password)
        try await s.removeItem(atPath: path)
    }

    func rename(server: ServerConfig, password: String, from: String, to: String) async throws {
        let s = try await session(server, password: password)
        try await s.moveItem(atPath: from, toPath: to)
    }

    func move(server: ServerConfig, password: String, from: String, to: String) async throws {
        let s = try await session(server, password: password)
        try await s.moveItem(atPath: from, toPath: to)
    }

    func copy(server: ServerConfig, password: String, from: String, to: String) async throws {
        let s = try await session(server, password: password)
        try await s.copyItem(atPath: from, toPath: to)
    }

    func createFolder(server: ServerConfig, password: String, path: String) async throws {
        let s = try await session(server, password: password)
        try await s.createDirectory(atPath: path)
    }

    func write(server: ServerConfig, password: String, data: Data, to path: String) async throws {
        let s = try await session(server, password: password)
        try await s.write(data: data, toPath: path)
    }
}
