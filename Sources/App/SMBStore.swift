import Foundation
import AMSMB2

enum SMBError: LocalizedError {
    case badHost
    case notConnected
    case notFound(String)
    case denied(String)
    case renameFailed(String)

    var errorDescription: String? {
        switch self {
        case .badHost: return "SMB 地址无效"
        case .notConnected: return "没有连上 SMB 服务器（检查地址、共享名、账号密码）"
        case .notFound(let p): return "找不到：\(p)"
        case .denied(let m): return "权限不足：\(m)"
        case .renameFailed(let m): return "重命名失败：\(m)"
        }
    }
}

enum FnTimeoutError: LocalizedError {
    case timedOut(Double)
    var errorDescription: String? {
        switch self {
        case .timedOut(let s): return "超时（\(Int(s)) 秒没有响应）"
        }
    }
}

/// 给任意 async 操作套一个硬超时：到点立刻抛错，不管底层卡在哪儿。
/// 注意用非结构化的 Task 竞速，不能用 TaskGroup —— 卡死的 SMB 读不会响应取消，
/// 放在 TaskGroup 里会连整个 group 一起卡住
private final class FnOnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    func close() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if finished { return false }
        finished = true
        return true
    }
}

/// 给任意 async 操作套一个硬超时：到点立刻抛错，不管底层卡在哪儿。
/// 注意用非结构化的 Task 竞速，不能用 TaskGroup —— 卡死的 SMB 读不会响应取消，
/// 放在 TaskGroup 里会连整个 group 一起卡住
func fnWithTimeout<T>(seconds: Double,
                      _ op: @escaping @Sendable () async throws -> T) async throws -> T {
    let gate = FnOnceGate()
    return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
        let worker = Task {
            do {
                let v = try await op()
                if gate.close() { cont.resume(returning: v) }
            } catch {
                if gate.close() { cont.resume(throwing: error) }
            }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0.1, seconds) * 1_000_000_000))
            if gate.close() {
                worker.cancel()
                cont.resume(throwing: FnTimeoutError.timedOut(seconds))
            }
        }
    }
}

/// 所有 SMB 操作都从这里走，串行在一个 actor 里，避免同一连接并发读写。
actor SMBStore {
    static let shared = SMBStore()

    /// 读数据走哪条连接：浏览（列目录 / 封面）和播放必须分开，
    /// 否则播放大块读会把封面加载堵死，切集时旧流的读还会把新流堵在后面
    enum Lane { case browse, play }

    /// 每个服务器一条长连接
    private var clients: [UUID: SMB2Manager] = [:]
    /// 备份专用的独立连接：绝不复用播放/浏览那条
    private var backupClients: [UUID: SMB2Manager] = [:]
    /// 隔离区：出过问题的连接一律**不释放**。
    /// AMSMB2 的 deinit 会销毁底层 context，若这时还有线程在 poll 上读，
    /// 析构与读会并发抢同一块内存 —— 直接 EXC_BAD_ACCESS/SIGBUS 崩掉。
    /// 所以宁可多占一点内存，也绝不让它析构
    private var quarantined: [SMB2Manager] = []
    private var quarantinedTotal = 0

    func abandonedCount() -> Int { quarantinedTotal }
    func resetAbandoned() { quarantinedTotal = 0 }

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
        let manager = try await makeManager(server, password: password, timeout: 30)
        clients[server.id] = manager
        return manager
    }

    /// 备份专用连接（超时更短，坏了直接丢）
    private func backupClient(_ server: ServerConfig, password: String) async throws -> SMB2Manager {
        if let c = backupClients[server.id] { return c }
        let manager = try await makeManager(server, password: password, timeout: 10)
        backupClients[server.id] = manager
        return manager
    }

    /// 预热专用连接：切集时给「下一集的片头」点火，绝不跟浏览 / 播放 / 备份抢同一条连接
    private var warmClients: [UUID: SMB2Manager] = [:]
    /// 播放专用连接：AV 硬解时按 1MB 区间连续读，独占一条，不跟浏览抢
    private var playClients: [UUID: SMB2Manager] = [:]

    private func playClient(_ server: ServerConfig, password: String) async throws -> SMB2Manager {
        if let c = playClients[server.id] { return c }
        let manager = try await makeManager(server, password: password, timeout: 15)
        playClients[server.id] = manager
        return manager
    }

    /// 播放连接出问题：挪进隔离区（只搬引用、绝不析构），下次新建一条
    func quarantinePlayConnection(_ server: ServerConfig) {
        if let m = playClients.removeValue(forKey: server.id) {
            quarantined.append(m)
            quarantinedTotal += 1
        }
    }

    /// 复制专用连接：粘贴 / 复制大文件时独占用，断了就整条丢掉换新的，不污染浏览和播放
    private var copyClients: [UUID: SMB2Manager] = [:]

    private func copyClient(_ server: ServerConfig, password: String, fresh: Bool = false) async throws -> SMB2Manager {
        if fresh {
            // 旧的那条已经不可信：只摘引用，绝不去 await disconnect（会跟调用方抢锁卡死）
            if let old = copyClients.removeValue(forKey: server.id) { quarantined.append(old); quarantinedTotal += 1 }
        }
        if let c = copyClients[server.id] { return c }
        let manager = try await makeManager(server, password: password, timeout: 30)
        copyClients[server.id] = manager
        return manager
    }

    /// 复制连接出问题：挪进隔离区（只搬引用、绝不析构），下次新建一条
    private func quarantineCopyConnection(_ server: ServerConfig) {
        if let m = copyClients.removeValue(forKey: server.id) {
            quarantined.append(m)
            quarantinedTotal += 1
        }
    }

    /// 上传专用连接：往 NAS 写大文件（粘贴进来的视频）时独占一条，不跟浏览/封面抢
    private var uploadClients: [UUID: SMB2Manager] = [:]

    private func uploadClient(_ server: ServerConfig, password: String) async throws -> SMB2Manager {
        if let c = uploadClients[server.id] { return c }
        let manager = try await makeManager(server, password: password, timeout: 30)
        uploadClients[server.id] = manager
        return manager
    }

    private func warmClient(_ server: ServerConfig, password: String) async throws -> SMB2Manager {        if let c = warmClients[server.id] { return c }
        let manager = try await makeManager(server, password: password, timeout: 10)
        warmClients[server.id] = manager
        return manager
    }

    /// 把出问题的预热连接挪进隔离区（只搬引用，绝不析构）
    private func quarantineWarmConnection(_ server: ServerConfig) {
        if let m = warmClients.removeValue(forKey: server.id) {
            quarantined.append(m)
            quarantinedTotal += 1
        }
    }

    /// 预热片头：按 256KB 顺序读一小段，让 CloudDrive 先把开头抓到它本地缓存。
    /// 用户上下滑切到这一集时，VLC 一打开就能读到数据，不用再等云端现拉。
    func warmHead(server: ServerConfig, password: String, path: String,
                  bytes: Int = 6_000_000, seconds: Double = 20) async {
        let target = max(256 * 1024, bytes)
        do {
            try await fnWithTimeout(seconds: seconds) {
                let c = try await self.warmClient(server, password: password)
                var off: UInt64 = 0
                while off < UInt64(target) {
                    if Task.isCancelled { return }
                    let len = min(256 * 1024, target - Int(off))
                    _ = try await c.contents(atPath: path,
                                             range: off..<(off + UInt64(len)),
                                             progress: nil)
                    off += UInt64(len)
                }
            }
        } catch {
            // 点着了但没等到回应：连接不能复用，挪进隔离区（永不析构）
            quarantineWarmConnection(server)
        }
    }

    /// 把出问题的备份连接挪进隔离区：只搬引用，绝不析构、也绝不去 await disconnect
    /// （disconnect 要拿同一把锁，会连调用方一起卡死）
    func quarantineBackupConnection(_ server: ServerConfig) {
        if let m = backupClients.removeValue(forKey: server.id) {
            quarantined.append(m)
            quarantinedTotal += 1
        }
    }

    private func makeManager(_ server: ServerConfig, password: String,
                             timeout: Double) async throws -> SMB2Manager {
        var comps = URLComponents()
        comps.scheme = "smb"
        comps.host = server.host
        if server.port != 445 { comps.port = server.port }
        guard let url = comps.url, url.host != nil else { throw SMBError.badHost }

        let user = server.user.isEmpty ? "guest" : server.user
        let credential = URLCredential(user: user, password: password, persistence: .forSession)
        guard let manager = SMB2Manager(url: url, credential: credential) else { throw SMBError.badHost }
        manager.timeout = timeout

        do {
            try await manager.connectShare(name: server.share, encrypted: false)
        } catch {
            Task { try? await manager.disconnectShare(gracefully: false) }
            if !server.user.isEmpty {
                throw SMBError.denied(error.localizedDescription)
            }
            throw SMBError.notConnected
        }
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
    /// 按字节区间读一小段（用于读片头/片尾的 moov，不用把几十 G 的片子整份读下来）
    func readRange(server: ServerConfig, password: String, path: String,
                   offset: UInt64, length: Int,
                   lane: Lane = .browse) async throws -> Data {
        let c = lane == .play
            ? try await playClient(server, password: password)
            : try await client(server, password: password)
        do {
            return try await c.contents(atPath: path, range: offset..<(offset + UInt64(max(1, length))),
                                        progress: nil)
        } catch {
            // 播放这条连接坏了：丢进隔离区，下次重开一条，别让后面的集全跟着卡住
            if lane == .play { quarantinePlayConnection(server) }
            throw error
        }
    }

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

    // MARK: 下载到本地（带进度，不限大小）
    /// progress: (已下载字节, 总字节)，在 SMB 读取线程里回调，调用方自己切主线程
    func download(server: ServerConfig, password: String, path: String, to dest: URL,
                  progress: @escaping (Int64, Int64) -> Void) async throws {
        let c = try await client(server, password: password)
        let data = try await c.contents(atPath: path, progress: { received, total in
            progress(received, total)
            return true
        })
        try data.write(to: dest, options: Data.WritingOptions.atomic)
        progress(Int64(data.count), Int64(data.count))
    }

    // MARK: 分块下载（内存里永远只有一块，大图也不会把 App 顶崩）
    /// 每次只向 NAS 要 1MB，写完立刻丢掉，再要下一块。
    /// 先写 .part 临时文件，全部写完才替换正式文件 —— 中途崩了也不会留下半张「假完整」的图。
    func downloadChunked(server: ServerConfig, password: String, path: String, to dest: URL,
                         chunk: Int = 256 * 1024,
                         expectedSize: Int64 = 0,
                         chunkTimeout: Double = 8,
                         partTag: String = "",
                         useBackupConnection: Bool = false,
                         progress: ((Int64, Int64) -> Void)? = nil) async throws {
        let c = useBackupConnection
            ? try await backupClient(server, password: password)
            : try await client(server, password: password)

        var total: Int64 = max(0, expectedSize)
        if let attrs = try? await c.attributesOfItem(atPath: path) {
            var s: Int64 = 0
            if let v = attrs[.fileSizeKey] as? Int64 { s = v }
            else if let v = attrs[.fileSizeKey] as? Int { s = Int64(v) }
            else if let v = attrs[.fileSizeKey] as? NSNumber { s = v.int64Value }
            if s > 0 { total = s }
        }

        // 每次尝试用独立的临时文件：上一次被超时放弃的读取可能还在写它自己那个，
        // 绝不能和这一把写同一个路径
        let tmp = URL(fileURLWithPath: dest.path + ".part" + partTag)
        let fm = FileManager.default
        try? fm.removeItem(at: tmp)
        fm.createFile(atPath: tmp.path, contents: nil)
        let fh = try FileHandle(forWritingTo: tmp)

        // 硬上限防死循环：知道大小就按大小，不知道最多读 1GB
        let limit: Int64 = total > 0 ? total : 1024 * 1024 * 1024
        var offset: Int64 = 0
        do {
            while offset < limit {
                if Task.isCancelled {
                    try? fh.close()
                    try? fm.removeItem(at: tmp)
                    throw CancellationError()
                }
                let start = offset
                let end = offset + Int64(max(16 * 1024, chunk))
                // 单块也上超时：NAS 这一下不响应就立刻抛错重来，不会一直挂着
                let data = try await fnWithTimeout(seconds: chunkTimeout) {
                    try await c.contents(atPath: path, range: start..<end) { _, _ in true }
                }
                if data.isEmpty { break }
                try fh.write(contentsOf: data)
                offset += Int64(data.count)
                let denom = total > 0 ? total : max(offset, 1)
                progress?(offset, denom)
            }
        } catch {
            try? fh.close()
            try? fm.removeItem(at: tmp)
            throw error
        }
        try? fh.close()

        // 拿到真实大小却没读够，说明中途断了，不能留一张「半张图」冒充完整
        if total > 0 && offset < total {
            try? fm.removeItem(at: tmp)
            throw SMBError.denied("下载不完整（\(offset)/\(total) 字节）")
        }
        if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
        try fm.moveItem(at: tmp, to: dest)
        progress?(offset, max(offset, total))
    }

    // MARK: 点火（预热）
    /// 只向 NAS 要 1 个字节：作用是让 CloudDrive 去云端把这张图抓起来（第一次一定慢，
    /// 抓过一次就落到它本地缓存里，第二次读几乎秒回）。
    /// 自己不等结果，超时就放弃 —— 卡住的这条连接照样只进隔离区、绝不析构
    func warmUp(server: ServerConfig, password: String, path: String, seconds: Double = 2.0) async {
        do {
            try await fnWithTimeout(seconds: seconds) {
                let c = try await self.backupClient(server, password: password)
                _ = try await c.contents(atPath: path, range: 0..<1, progress: nil)
            }
        } catch {
            // 点着了但没等到回应，属于正常情况；连接不能复用，挪进隔离区
            quarantineBackupConnection(server)
        }
    }

    /// 带就地重试的分块下载：一张卡住就把这条备份连接挪进隔离区（不释放），换一条新的再来。
    /// 单次上限故意比 AMSMB2 自己的连接超时（10 秒）长一点，
    /// 让 libsmb2 先自己超时返回错误，这样不会留下还在 poll 的僵尸线程
    func downloadChunkedWithRetry(server: ServerConfig, password: String, path: String, to dest: URL,
                                  expectedSize: Int64 = 0, attempts: Int = 2,
                                  perAttemptSeconds: Double = 15,
                                  chunkTimeout: Double = 6,
                                  progress: ((Int64, Int64) -> Void)? = nil) async throws {
        var lastError: Error = SMBError.denied("下载失败")
        let tries = max(1, attempts)
        // 单块超时必须短于整体超时，否则整轮只会被外层一刀切掉，
        // 底层那次读还挂在 poll 上，成了僵尸
        let blockTimeout = chunkTimeout > 0 ? chunkTimeout : max(1.2, perAttemptSeconds * 0.6)
        for i in 0..<tries {
            if Task.isCancelled { throw CancellationError() }
            if i > 0 {
                // 上一把没正常结束：把这条连接关进隔离区（只搬引用，绝不析构），下次新建
                quarantineBackupConnection(server)
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            do {
                try await fnWithTimeout(seconds: perAttemptSeconds) {
                    try await self.downloadChunked(server: server, password: password, path: path,
                                                   to: dest, expectedSize: expectedSize,
                                                   chunkTimeout: blockTimeout,
                                                   partTag: "_try\(i)",
                                                   useBackupConnection: true,
                                                   progress: progress)
                }
                return
            } catch {
                lastError = error
            }
        }
        quarantineBackupConnection(server)
        throw lastError
    }

    // MARK: 文件操作
    func remove(server: ServerConfig, password: String, path: String) async throws {
        let c = try await client(server, password: password)
        try await c.removeItem(atPath: path)
    }

    /// 递归删除目录（先删里面，再删自己）
    /// 子项删失败不立刻中断，最后以「目录本身确实消失」为准
    func removeTree(server: ServerConfig, password: String, path: String) async throws {
        let p = normalize(path)
        if let list = try? await self.list(server: server, password: password, path: p) {
            for it in list where it.isDirectory {
                try? await removeTree(server: server, password: password, path: it.path)
            }
            for it in list where !it.isDirectory {
                try? await removeRobust(server: server, password: password, path: it.path)
            }
        }
        try await removeRobust(server: server, password: password, path: p)
    }

    /// 是否是「对象本来就不存在」的错误（SMB: STATUS_OBJECT_NAME_NOT_FOUND 0xC0000034 / POSIX ENOENT）
    nonisolated static func isNotFound(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileNoSuchFileError { return true }
        if ns.domain != NSCocoaErrorDomain, ns.code == 2 { return true }
        let s = ns.localizedDescription.lowercased()
        return s.contains("0xc0000034") || s.contains("object_name_not_found")
            || s.contains("no such file") || s.contains("not found") || s.contains("notfound")
    }

    /// 目标在服务器上是否还存在：列父目录比对名字最可靠，查属性做兜底
    /// 返回 nil 表示「问不到」（连不上），不等于不存在
    func pathExists(server: ServerConfig, password: String, path: String) async -> Bool? {
        guard let c = try? await client(server, password: password) else { return nil }
        let p = normalize(path)
        let parent = FnUtils.parentPath(p)
        let base = (p as NSString).lastPathComponent
        if let raw = try? await c.contentsOfDirectory(atPath: parent) {
            let names = raw.compactMap { $0[.nameKey] as? String }
            return names.contains { $0.compare(base, options: .caseInsensitive) == .orderedSame }
        }
        if (try? await c.attributesOfItem(atPath: p)) != nil { return true }
        return nil
    }

    /// 稳妥删除：本来就不存在算成功；遇到「名字找不到」算成功；删完必须确认真的没了
    /// 避免「其实删掉了却报 0xC0000034」这种误报
    func removeRobust(server: ServerConfig, password: String, path: String) async throws {
        let p = normalize(path)
        if await pathExists(server: server, password: password, path: p) == false { return }

        var lastError: Error?
        for _ in 0..<2 {
            do {
                try await remove(server: server, password: password, path: p)
                lastError = nil
                break
            } catch {
                // 删的瞬间目标已经没了，也算成功
                if Self.isNotFound(error) { lastError = nil; break }
                lastError = error
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }

        // 确认：查不到才算真正删掉
        for _ in 0..<3 {
            if await pathExists(server: server, password: password, path: p) == false { return }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        if let lastError, !Self.isNotFound(lastError) { throw lastError }
        throw SMBError.notFound(p)
    }

    /// 重命名。
    /// 关键点：飞牛/CloudDrive 只认「服务端真实名字」，只要旧名字差一个字符（首尾空格、全角半角、
    /// Unicode 组合方式不同），就会回 STATUS_OBJECT_NAME_NOT_FOUND（Error code 2）。
    /// 所以第一次失败后，到父目录里按「归一化后的名字」把真实名字找回来，再改一次。
    func rename(server: ServerConfig, password: String, dir: String, from: String, to: String) async throws {
        let parent = normalize(dir.isEmpty ? (from as NSString).deletingLastPathComponent : dir)
        let oldName = (from as NSString).lastPathComponent
        let newName = (to as NSString).lastPathComponent
        guard !newName.isEmpty else { throw SMBError.renameFailed("新名字不能为空") }
        let destPath = FnUtils.join(parent, newName)

        // ① 先用 App 里记着的路径直接改（本地硬盘共享一般一次就过）
        do {
            let c = try await client(server, password: password)
            try await c.moveItem(atPath: from, toPath: destPath)
            return
        } catch let firstError {
            if !Self.isNotFound(firstError) {
                throw SMBError.renameFailed(Self.friendly(firstError) + "（旧名字：\(oldName)）")
            }
        }

        // ② 名字对不上：从共享根开始，一层一层把路径对齐成服务器上的真实写法
        var reason = ""
        guard let resolved = await resolvePath(server: server, password: password,
                                               path: FnUtils.join(parent, oldName),
                                               reason: &reason) else {
            throw SMBError.renameFailed("路径对不上：\(reason)")
        }
        let resolvedParent = (resolved as NSString).deletingLastPathComponent
        let resolvedDest = FnUtils.join(resolvedParent, newName)

        var retry: SMB2Manager?
        defer { if let m = retry { quarantined.append(m); quarantinedTotal += 1 } }
        guard let fresh = try? await makeManager(server, password: password, timeout: 20) else {
            throw SMBError.renameFailed("改名时连不上服务器，稍后再试")
        }
        retry = fresh
        do {
            try await fresh.moveItem(atPath: resolved, toPath: resolvedDest)
        } catch let secondError {
            throw SMBError.renameFailed(Self.friendly(secondError) + "（服务器上的真实路径：\(resolved)）")
        }
    }

    /// 把 App 里的路径逐层对齐成服务器上的真实名字（大小写、全角半角、隐藏字符都能纠正）。
    /// 失败时把「第几层对不上」写进 reason，方便一眼看出问题在哪一段。
    func resolvePath(server: ServerConfig, password: String, path: String,
                     reason: inout String) async -> String? {
        let comps = normalize(path).split(separator: "/").map(String.init)
        guard !comps.isEmpty else { reason = "路径是空的"; return nil }
        guard let c = try? await client(server, password: password) else {
            reason = "连不上服务器"; return nil
        }
        var cur = "/"
        for (i, seg) in comps.enumerated() {
            let listing: [[URLResourceKey: any Sendable]]
            do {
                listing = try await c.contentsOfDirectory(atPath: cur)
            } catch {
                reason = "列不出第 \(i + 1) 层「\(cur)」（\(Self.friendly(error))）"
                return nil
            }
            let names = listing.compactMap { $0[.nameKey] as? String }
                .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
            if names.contains(seg) {
                cur = FnUtils.join(cur, seg)
                continue
            }
            let want = Self.nameKey(seg)
            if let hit = names.first(where: { Self.nameKey($0) == want }) {
                cur = FnUtils.join(cur, hit)
                continue
            }
            let loose = Self.looseKey(seg)
            if !loose.isEmpty, let hit = names.first(where: { Self.looseKey($0) == loose }) {
                cur = FnUtils.join(cur, hit)
                continue
            }
            reason = "第 \(i + 1) 层「\(seg)」在服务器上不存在（这一层共 \(names.count) 项）"
            return nil
        }
        return cur
    }

    /// 把系统报错翻成人话，避免用户只看到一串英文和错误码
    static func friendly(_ error: Error) -> String {
        let msg = error.localizedDescription
        let low = msg.lowercased()
        if low.contains("0xc0000034") || low.contains("object_name_not_found") {
            return "服务器上找不到这个名字（文件可能被移动/改名过，或者名字里有看不见的字符）"
        }
        if low.contains("0xc0000035") || low.contains("object_name_collision") {
            return "已经有同名文件了"
        }
        if low.contains("0xc0000043") || low.contains("sharing_violation") {
            return "文件正被占用（可能在播放或上传），稍后再试"
        }
        if low.contains("0xc0000022") || low.contains("access_denied") {
            return "没有权限改这个文件"
        }
        if low.contains("not connected") || low.contains("server not connected") {
            return "SMB 连接断了，重进一次文件夹再试"
        }
        return msg
    }

    /// 在父目录里找真实名字：先比完全相等，再比「归一化后相等」，最后比「只留文字数字」
    private func realItemPath(in dir: String, name: String, client c: SMB2Manager) async -> String? {
        let raw = (try? await c.contentsOfDirectory(atPath: dir)) ?? []
        var names: [String] = []
        for e in raw {
            if let n = e[.nameKey] as? String, !n.isEmpty, n != ".", n != ".." { names.append(n) }
        }
        if names.contains(name) { return normalize(FnUtils.join(dir, name)) }

        let want = Self.nameKey(name)
        if let hit = names.first(where: { Self.nameKey($0) == want }) {
            return normalize(FnUtils.join(dir, hit))
        }

        let loose = Self.looseKey(name)
        if !loose.isEmpty, let hit = names.first(where: { Self.looseKey($0) == loose }) {
            return normalize(FnUtils.join(dir, hit))
        }
        return nil
    }

    /// 只用于「比较」，绝不用于发送：消掉全角/半角、大小写、首尾与中间空白、零宽字符
    static func nameKey(_ s: String) -> String {
        var t = s.precomposedStringWithCanonicalMapping
        t = t.folding(options: [.widthInsensitive, .caseInsensitive], locale: nil)
        t = t.components(separatedBy: .whitespacesAndNewlines).joined()
        for z in ["\u{200B}", "\u{200C}", "\u{200D}", "\u{FEFF}", "\u{200E}", "\u{200F}"] {
            t = t.replacingOccurrences(of: z, with: "")
        }
        return t
    }

    /// 最宽松的一层：只保留文字和数字
    static func looseKey(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in nameKey(s).unicodeScalars where CharacterSet.alphanumerics.contains(u) {
            out.append(u)
        }
        return String(out)
    }

    func move(server: ServerConfig, password: String, from: String, to: String) async throws {
        let c = try await client(server, password: password)
        do {
            try await c.moveItem(atPath: from, toPath: to)
        } catch {
            // 挂在云盘上的目录常常不让直接改名搬家：改成「复制过去 + 删掉源」
            try await copy(server: server, password: password, from: from, to: to)
            do { try await removeTree(server: server, password: password, path: from) }
            catch { try await removeRobust(server: server, password: password, path: from) }
        }
    }

    /// 复制：优先让服务器自己拷（快），飞牛/CloudDrive 不支持 COPYCHUNK 时自动退回「读一块写一块」
    func copy(server: ServerConfig, password: String, from: String, to: String,
              isDirectory: Bool = false,
              progress: ((Int64, Int64) -> Void)? = nil) async throws {
        // 1) 先让服务器自己拷（快）：如果在不支持 COPYCHUNK 的共享上，这条连接会被服务器掐掉，
        //    所以用一次性连接试，失败也不影响后面真正干活的流式复制
        let key = shareKey(server, from)
        if !isDirectory, !noServerCopy.contains(key) {
            if await serverSideCopy(server: server, password: password, from: from, to: to) {
                return
            }
            // 这个共享试过一次不行，本机运行期间就不再白试（省时间、少造废连接）
            noServerCopy.insert(key)
        }
        if isDirectory {
            try await copyDirRecursive(server: server, password: password, from: from, to: to,
                                        progress: progress)
        } else {
            try await copyStreaming(server: server, password: password, from: from, to: to,
                                    progress: progress)
        }
    }

    /// 记下哪些共享不支持服务端拷贝（试过一次失败就不再试）
    private var noServerCopy: Set<String> = []

    private func shareKey(_ server: ServerConfig, _ path: String) -> String {
        let first = normalize(path).split(separator: "/").first.map(String.init) ?? ""
        return "\(server.id.uuidString)#\(first)"
    }

    /// 一次性连接试服务端拷贝，成功返回 true。失败的连接直接丢弃，绝不留给后续操作复用
    private func serverSideCopy(server: ServerConfig, password: String, from: String, to: String) async -> Bool {
        var manager: SMB2Manager?
        do {
            let c = try await makeManager(server, password: password, timeout: 20)
            manager = c
            try await c.copyItem(atPath: from, toPath: to, recursive: false, progress: nil)
            let ok = (try? await c.attributesOfItem(atPath: to)) != nil
            return ok
        } catch {
            if let m = manager { quarantined.append(m); quarantinedTotal += 1 }
            return false
        }
    }

    /// 递归复制整个文件夹（进度按「已处理文件数 / 总文件数」回报）
    private func copyDirRecursive(server: ServerConfig, password: String, from: String, to: String,
                                  progress: ((Int64, Int64) -> Void)? = nil) async throws {
        _ = await ensureFolder(server: server, password: password, path: to)
        let items = (try? await list(server: server, password: password, path: from)) ?? []
        guard !items.isEmpty else { return }
        let total = Int64(items.count)
        for (i, it) in items.enumerated() {
            if Task.isCancelled { throw CancellationError() }
            let dst = FnUtils.join(to, it.name)
            if it.isDirectory {
                try await copyDirRecursive(server: server, password: password, from: it.path, to: dst)
            } else {
                let already = await exists(server: server, password: password, path: dst)
                if !already {
                    try await copyStreaming(server: server, password: password, from: it.path, to: dst)
                }
            }
            progress?(Int64(i + 1), total)
        }
    }

    /// 服务器端复制不可用时的兜底：一块一块读出来再一块一块写进目标文件。
    /// 内存里永远只有一块（默认 2MB），几 GB 的视频也能复制；中途失败会把半成品删掉。
    func copyStreaming(server: ServerConfig, password: String, from: String, to: String,
                       chunk: Int = 2 * 1024 * 1024,
                       progress: ((Int64, Int64) -> Void)? = nil) async throws {
        var offset: Int64 = 0
        var total: Int64 = 0
        var attempt = 0
        var lastError: Error?
        // 断连自动重来：连接断了就换一条新连接，从断点接着写（append 用绝对偏移，不会重写）
        while attempt < 3 {
            attempt += 1
            do {
                let c = try await copyClient(server, password: password, fresh: attempt > 1)
                if total == 0 {
                    if let attrs = try? await c.attributesOfItem(atPath: from) {
                        if let v = attrs[.fileSizeKey] as? NSNumber { total = v.int64Value }
                        else if let v = attrs[.fileSizeKey] as? Int { total = Int64(v) }
                    }
                    if total == 0 {
                        // 拿不到大小（极少数共享会这样）：先建个空文件，后面读多少写多少
                        try await fnWithTimeout(seconds: 30) {
                            try await c.append(data: Data(), toPath: to, offset: 0) { _ in true }
                        }
                    }
                }
                while total == 0 || offset < total {
                    if Task.isCancelled { throw CancellationError() }
                    let limit = total > 0 ? total : Int64.max
                    let end = min(limit, offset + Int64(max(64 * 1024, chunk)))
                    let start = offset
                    let data = try await fnWithTimeout(seconds: 30) {
                        try await c.contents(atPath: from, range: start..<end) { _, _ in true }
                    }
                    if data.isEmpty { break }
                    let at = offset
                    try await fnWithTimeout(seconds: 60) {
                        try await c.append(data: data, toPath: to, offset: at) { _ in true }
                    }
                    offset += Int64(data.count)
                    progress?(offset, max(total, offset))
                }
                if total > 0 && offset < total {
                    throw SMBError.denied("复制不完整（\(offset)/\(total) 字节）")
                }
                return
            } catch {
                if error is CancellationError { throw error }
                lastError = error
                // 这条连接已经废了（常见报错 SMB2 server not connected）：丢掉，换新的接着拷
                quarantineCopyConnection(server)
                if attempt >= 3 { break }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        try? await removeRobust(server: server, password: password, path: to)
        throw lastError ?? SMBError.denied("复制失败")
    }

    func createFolder(server: ServerConfig, password: String, path: String) async throws {
        let c = try await client(server, password: password)
        try await c.createDirectory(atPath: normalize(path))
    }

    /// 确保某个目录存在：存在就返回 true，不存在就新建；建完还会再确认一次
    func ensureFolder(server: ServerConfig, password: String, path: String) async -> Bool {
        guard let c = try? await client(server, password: password) else { return false }
        let p = normalize(path)
        if (try? await c.attributesOfItem(atPath: p)) != nil { return true }
        do {
            try await c.createDirectory(atPath: p)
        } catch {
            // 常见报错是「已存在」，所以不看报错，改成再确认一次
        }
        if (try? await c.attributesOfItem(atPath: p)) != nil { return true }
        // 再试一次（偶发连接抖动）
        Thread.sleep(forTimeInterval: 0.15)
        try? await c.createDirectory(atPath: p)
        return (try? await c.attributesOfItem(atPath: p)) != nil
    }

    func write(server: ServerConfig, password: String, data: Data, to path: String) async throws {
        let c = try await client(server, password: password)
        try await c.write(data: data, toPath: path, progress: nil)
    }

    /// 分块上传（大文件专用）：从手机上的临时文件按块写入 NAS，
    /// 内存里永远只有一块（默认 2MB），几百 MB / 几 GB 的视频都不会把 App 顶崩。
    /// progress: (已写字节, 总字节)，在后台线程回调，调用方自己切主线程
    func uploadChunked(server: ServerConfig, password: String, from file: URL,
                       to path: String, chunk: Int = 2 * 1024 * 1024,
                       progress: ((Int64, Int64) -> Void)? = nil) async throws {
        let c = try await uploadClient(server, password: password)
        let p = normalize(path)
        let attrs = try? FileManager.default.attributesOfItem(atPath: file.path)
        let total = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let fh = try FileHandle(forReadingFrom: file)
        var offset: Int64 = 0
        do {
            if total == 0 {
                // 空文件也要真的建出来
                try await fnWithTimeout(seconds: 30) {
                    try await c.append(data: Data(), toPath: p, offset: 0) { _ in true }
                }
            }
            while offset < total {
                if Task.isCancelled { throw CancellationError() }
                let data = try fh.read(upToCount: max(64 * 1024, chunk)) ?? Data()
                if data.isEmpty { break }
                let at = offset
                // 单块也上超时：NAS 不响应就抛错，不会一直挂着
                try await fnWithTimeout(seconds: 60) {
                    try await c.append(data: data, toPath: p, offset: at) { _ in true }
                }
                offset += Int64(data.count)
                progress?(offset, total)
            }
            if total > 0 && offset < total {
                throw SMBError.denied("上传不完整（\(offset)/\(total) 字节）")
            }
        } catch {
            try? fh.close()
            // 传一半的文件别留着冒充完整视频
            try? await removeRobust(server: server, password: password, path: p)
            throw error
        }
        try? fh.close()
    }

    /// 覆盖写入：目标已存在就先删掉再写（SMB 的 create 不允许直接盖掉同名文件）。
    /// 删除失败或写入失败都会自动重来一次，保证「换个封面」不会因为旧文件在而失败
    func writeOverwrite(server: ServerConfig, password: String, data: Data, to path: String) async throws {
        let p = normalize(path)
        func clearIfExists() async {
            if await exists(server: server, password: password, path: p) {
                try? await removeRobust(server: server, password: password, path: p)
            }
        }
        await clearIfExists()
        do {
            try await write(server: server, password: password, data: data, to: p)
        } catch {
            // 有可能是刚好被别人建了同名文件，或者删得不干净：再来一次
            await clearIfExists()
            try await write(server: server, password: password, data: data, to: p)
        }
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
