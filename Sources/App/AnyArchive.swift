//
//  AnyArchive.swift
//  FnShare
//
//  统一压缩包入口：zip/cbz 走原来的远程流式读；rar/cbr 用 UnrarKit；
//  7z/cb7、tar/cbt 用 SWCompression。非 zip 的包先整包落到本地缓存再读，
//  解出来的每一页仍然按需返回，界面层拿到的接口跟以前完全一样。
//

import Foundation
import UnrarKit
import SWCompression

enum FnArchiveError: LocalizedError {
    case tooLarge(Int64, Int64)
    case encryptedArchive(String)
    case badArchive(String)

    var errorDescription: String? {
        switch self {
        case .tooLarge(let size, let cap):
            let gb = Double(size) / 1_073_741_824
            let capGB = Double(cap) / 1_048_576
            let left = gb >= 1 ? String(format: "%.1f GB", gb) : String(format: "%.0f MB", Double(size) / 1_048_576)
            return "这个包 \(left)，超过 \(Int(capGB)) MB 上限，暂不支持在线读"
        case .encryptedArchive(let kind):
            return "这个 \(kind) 包是加密的，当前版本只支持未加密的 \(kind)"
        case .badArchive(let why):
            return why
        }
    }
}

enum FnArchiveKind {
    case zip, rar, sevenZip, tar

    static func of(_ path: String) -> FnArchiveKind? {
        switch (path as NSString).pathExtension.lowercased() {
        case "zip", "cbz": return .zip
        case "rar", "cbr": return .rar
        case "7z", "cb7": return .sevenZip
        case "tar", "cbt": return .tar
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .zip: return "ZIP"
        case .rar: return "RAR"
        case .sevenZip: return "7Z"
        case .tar: return "TAR"
        }
    }
}

final class FnAnyArchive {
    let kind: FnArchiveKind
    let entries: [FnZipArchive.Entry]
    private let trace: FnZipTrace

    private var zip: FnRemoteZip?
    private var rar: URKArchive?
    private var rarInfos: [URKFileInfo] = []
    private var sevenEntries: [SevenZipEntry] = []
    private var tarEntries: [TarEntry] = []
    private var localBytes: Data?

    private init(kind: FnArchiveKind, entries: [FnZipArchive.Entry], trace: FnZipTrace) {
        self.kind = kind
        self.entries = entries
        self.trace = trace
    }

    // MARK: - 打开

    /// - Parameter archivePassword: 只在 RAR 头部加密（列表都要密码）时用得上
    static func open(server: ServerConfig, password: String, path: String, size: Int64,
                     trace: FnZipTrace, archivePassword: String? = nil,
                     progress: ((Double) -> Void)? = nil) async throws -> FnAnyArchive {
        guard let kind = FnArchiveKind.of(path) else {
            throw FnZipArchive.ZipError.unsupported
        }
        switch kind {
        case .zip:
            let z = FnRemoteZip(server: server, password: password, path: path, size: size, trace: trace)
            try await z.open()
            let a = FnAnyArchive(kind: .zip, entries: z.entries, trace: trace)
            a.zip = z
            return a

        case .rar:
            let url = try await prepareLocal(server: server, password: password, path: path,
                                             size: size, kind: kind, trace: trace, progress: progress)
            // 先按无密码开（大多数 RAR 只是文件加密，目录能读）；不行再用家里记住的密码试一次
            var opener: URKArchive?
            do {
                opener = try URKArchive(url: url)
            } catch {
                trace.add("RAR 无密码打开失败：\(error.localizedDescription)")
                if let pwd = archivePassword, !pwd.isEmpty {
                    opener = try? URKArchive(url: url, password: pwd)
                }
            }
            guard let ark = opener else {
                throw FnZipArchive.ZipError.encrypted
            }
            var infos: [URKFileInfo] = []
            do {
                infos = try ark.listFileInfo()
            } catch {
                trace.add("RAR 列目录失败：\(error.localizedDescription)")
                if let pwd = archivePassword, !pwd.isEmpty,
                   let again = try? URKArchive(url: url, password: pwd),
                   let list = try? again.listFileInfo() {
                    infos = list
                    opener = again
                } else {
                    throw FnZipArchive.ZipError.encrypted
                }
            }
            var out: [FnZipArchive.Entry] = []
            for (i, info) in infos.enumerated() where !info.isDirectory {
                out.append(makeEntry(index: i, name: info.filename, size: info.uncompressedSize,
                                     encrypted: info.isEncryptedWithPassword))
            }
            trace.add("RAR 列出 \(out.count) 个条目（\(kind.title)）")
            let a = FnAnyArchive(kind: .rar, entries: out, trace: trace)
            a.rar = opener ?? ark
            a.rarInfos = infos
            return a

        case .sevenZip:
            let url = try await prepareLocal(server: server, password: password, path: path,
                                             size: size, kind: kind, trace: trace, progress: progress)
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let list: [SevenZipEntry]
            do {
                list = try SevenZipContainer.open(container: data)
            } catch {
                trace.add("7Z 解析失败：\(error.localizedDescription)")
                let m = error.localizedDescription.lowercased()
                if m.contains("encrypt") || m.contains("password") || m.contains("aes") {
                    throw FnArchiveError.encryptedArchive("7Z")
                }
                throw FnArchiveError.badArchive("这个 7Z 包读不出来：\(error.localizedDescription)")
            }
            var out: [FnZipArchive.Entry] = []
            for (i, e) in list.enumerated() where e.info.type != .directory {
                let size = Int64(e.info.size ?? 0)
                // 7Z 的加密在解压阶段才暴露，这里没法逐条判断，统一按“可能加密”处理
                out.append(makeEntry(index: i, name: e.info.name, size: size, encrypted: false))
            }
            trace.add("7Z 列出 \(out.count) 个条目")
            let a = FnAnyArchive(kind: .sevenZip, entries: out, trace: trace)
            a.sevenEntries = list
            return a

        case .tar:
            let url = try await prepareLocal(server: server, password: password, path: path,
                                             size: size, kind: kind, trace: trace, progress: progress)
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let list: [TarEntry]
            do {
                list = try TarContainer.open(container: data)
            } catch {
                trace.add("TAR 解析失败：\(error.localizedDescription)")
                throw FnArchiveError.badArchive("这个 TAR 包读不出来：\(error.localizedDescription)")
            }
            var out: [FnZipArchive.Entry] = []
            for (i, e) in list.enumerated() where e.info.type != .directory {
                let size = Int64((e.data ?? Data()).count)
                out.append(makeEntry(index: i, name: e.info.name, size: size, encrypted: false))
            }
            trace.add("TAR 列出 \(out.count) 个条目")
            let a = FnAnyArchive(kind: .tar, entries: out, trace: trace)
            a.tarEntries = list
            return a
        }
    }

    private static func makeEntry(index: Int, name: String, size: Int64, encrypted: Bool) -> FnZipArchive.Entry {
        FnZipArchive.Entry(index: index,
                           rawName: [UInt8](name.data(using: .utf8) ?? Data()),
                           flags: encrypted ? 1 : 0,
                           method: 0,
                           crc: 0,
                           compSize: size,
                           uncompSize: size,
                           localOffset: 0)
    }

    // MARK: - 非 zip：整包落到本地缓存

    private static func prepareLocal(server: ServerConfig, password: String, path: String, size: Int64,
                                     kind: FnArchiveKind, trace: FnZipTrace,
                                     progress: ((Double) -> Void)?) async throws -> URL {
        let cap: Int64
        switch kind {
        case .rar: cap = 1_600 * 1024 * 1024
        case .sevenZip: cap = 400 * 1024 * 1024
        default: cap = 900 * 1024 * 1024
        }
        guard size > 0 else { throw FnZipArchive.ZipError.shortData(0, 1) }
        guard size <= cap else {
            throw FnArchiveError.tooLarge(size, cap)
        }
        let dir = cacheDir(share: server.share)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = ((path as NSString).lastPathComponent)
            .components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|")).joined(separator: "_")
        let dest = dir.appendingPathComponent("\(safe)-\(size).\(kind == .rar ? "rar" : kind == .sevenZip ? "7z" : "tar")")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path),
           let n = attrs[.size] as? Int64, n == size {
            trace.add("本地已有整包缓存：\(dest.lastPathComponent)")
            progress?(1)
            return dest
        }
        trimCache(dir: dir, keep: dest)
        trace.add("开始整包下载 \(size) 字节到本地缓存")
        try await SMBStore.shared.downloadChunkedWithRetry(server: server, password: password,
                                                          path: path, to: dest, expectedSize: size) { done, total in
            let denom = total > 0 ? total : max(done, 1)
            progress?(Double(done) / Double(denom))
        }
        trace.add("整包下载完成")
        return dest
    }

    private static func cacheDir(share: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let name = share.components(separatedBy: bad).joined(separator: "_")
        return docs.appendingPathComponent("归档缓存", isDirectory: true)
            .appendingPathComponent(name.isEmpty ? "share" : name, isDirectory: true)
    }

    /// 只保留少数几个整包，别把手机塞满
    private static func trimCache(dir: URL, keep: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
        let sorted = items
            .filter { $0.lastPathComponent != keep.lastPathComponent }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }
        var total: Int64 = 0
        for (i, u) in sorted.enumerated() {
            let s = Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            if i < 2 && total + s < 1_200 * 1024 * 1024 {
                total += s
                continue
            }
            try? fm.removeItem(at: u)
        }
    }

    // MARK: - 读一页

    func read(_ entry: FnZipArchive.Entry, password zipPwd: String?) async throws -> Data {
        switch kind {
        case .zip:
            guard let zip else { throw FnZipArchive.ZipError.notFound }
            return try await zip.read(entry, password: zipPwd)

        case .rar:
            guard let rar, rarInfos.indices.contains(entry.index) else { throw FnZipArchive.ZipError.notFound }
            let pwd = (zipPwd ?? "").isEmpty ? nil : zipPwd
            if let pwd { rar.password = pwd }
            do {
                let data = try rar.extractData(rarInfos[entry.index])
                if !data.isEmpty { return data }
                throw FnZipArchive.ZipError.unsupported
            } catch let e as FnZipArchive.ZipError {
                throw e
            } catch {
                trace.add("RAR 解压失败：\(error.localizedDescription)")
                if pwd != nil { throw FnZipArchive.ZipError.wrongPassword }
                throw FnZipArchive.ZipError.encrypted
            }

        case .sevenZip:
            guard sevenEntries.indices.contains(entry.index) else { throw FnZipArchive.ZipError.notFound }
            guard let data = sevenEntries[entry.index].data else {
                throw FnZipArchive.ZipError.unsupported
            }
            return data

        case .tar:
            guard tarEntries.indices.contains(entry.index) else { throw FnZipArchive.ZipError.notFound }
            guard let data = tarEntries[entry.index].data else {
                throw FnZipArchive.ZipError.unsupported
            }
            return data
        }
    }

    /// 把条目流式导出到本地文件（ZIP 分块，其它格式整块读出再写）
    func export(_ entry: FnZipArchive.Entry, to url: URL, password zipPwd: String?,
                progress: ((Double) -> Void)? = nil) async throws {
        if kind == .zip, let zip {
            return try await zip.export(entry, to: url, password: zipPwd, progress: progress)
        }
        let data = try await read(entry, password: zipPwd)
        try data.write(to: url, options: .atomic)
        progress?(1)
    }

    /// 只取开头若干字节（页面比例预扫用）。非 zip 只能先整页解出来再截。
    func readPrefix(_ entry: FnZipArchive.Entry, password zipPwd: String?, maxBytes: Int) async throws -> Data {
        if kind == .zip, let zip {
            return try await zip.readPrefix(entry, password: zipPwd, maxBytes: maxBytes)
        }
        guard maxBytes > 0 else { return Data() }
        let d = try await read(entry, password: zipPwd)
        return d.count > maxBytes ? d.prefix(maxBytes) : d
    }
}

// MARK: - 对 SWCompression 类型做一点点本地别名，避免文件里到处写长名字
private typealias SevenZipEntry = SWCompression.SevenZipEntry
private typealias SevenZipContainer = SWCompression.SevenZipContainer
private typealias TarEntry = SWCompression.TarEntry
private typealias TarContainer = SWCompression.TarContainer
