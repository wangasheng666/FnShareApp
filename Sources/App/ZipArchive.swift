import Foundation
import Compression
import CommonCrypto
import CryptoKit

/// ZIP 读取器（只读）：
/// - store（不压缩）与 deflate（压缩）
/// - 传统 ZipCrypto 加密
/// - WinZip AES-128 / AES-192 / AES-256 加密（extra 0x9901）
/// - 按需从本地或 SMB 读某一段，不会整包进内存
/// - 每一步都可写进诊断日志，出错时能看出卡在哪一层

// MARK: - 解压日志

/// 一个简单的日志收集器，闭包在任意线程被调用，由上层决定怎么转主线程
final class FnZipTrace {
    private let lock = NSLock()
    private var items: [String] = []
    private let limit: Int
    let started = Date()

    init(limit: Int = 400) { self.limit = limit }

    func add(_ s: String) {
        lock.lock(); defer { lock.unlock() }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        items.append(String(format: "[%5dms] ", ms) + s)
        if items.count > limit { items.removeFirst(items.count - limit) }
    }

    var lines: [String] {
        lock.lock(); defer { lock.unlock() }
        return items
    }

    var text: String { lines.joined(separator: "\n") }
}

// MARK: - 本地 ZIP

final class FnZipArchive {

    struct Entry {
        let index: Int
        let rawName: [UInt8]
        let flags: UInt16
        let method: UInt16
        let crc: UInt32
        let compSize: Int64
        let uncompSize: Int64
        let localOffset: Int64
        /// WinZip AES 扩展字段 0x9901 的信息；0 表示不是 AES
        var aesVersion: UInt16 = 0
        var aesStrength: UInt8 = 0
        var aesMethod: UInt16 = 0

        var isDirectory: Bool { rawName.last == UInt8(ascii: "/") }
        var isEncrypted: Bool { flags & 1 != 0 }
        var isAES: Bool { aesVersion != 0 || method == 99 }
        /// 真正用来解压的方式（AES 时真实方式在扩展字段里）
        var payloadMethod: UInt16 { isAES ? aesMethod : method }
        var cryptoName: String {
            if isAES {
                switch aesStrength {
                case 1: return "AES-128"
                case 2: return "AES-192"
                case 3: return "AES-256"
                default: return "AES"
                }
            }
            return isEncrypted ? "ZipCrypto" : "未加密"
        }
    }

    enum ZipError: LocalizedError {
        case notFound
        case badFormat
        case unsupported
        case zip64
        case encrypted
        case wrongPassword
        case inflate
        case cipher
        case aesWrongPassword
        case aesAuth
        case shortData(Int, Int)
        case wrongFileType(String)

        var errorDescription: String? {
            switch self {
            case .notFound: return "压缩包打不开（路径或权限问题）"
            case .badFormat: return "不是有效的 ZIP 文件（找不到中央目录）"
            case .unsupported: return "压缩包用了不支持的压缩方式"
            case .zip64: return "压缩包是 ZIP64 格式，目录信息读不出来"
            case .encrypted: return "压缩包已加密，需要密码"
            case .wrongPassword: return "密码不对"
            case .inflate: return "解压失败（数据损坏或方式不支持）"
            case .cipher: return "解密失败"
            case .aesWrongPassword: return "密码不对（AES 校验未通过）"
            case .aesAuth: return "密码不对或数据损坏（AES 校验码不符）"
            case .shortData(let got, let need): return "读到的数据不完整（\(got) / \(need) 字节）"
            case .wrongFileType(let t): return t
            }
        }
    }

    let url: URL
    private let fh: FileHandle
    private(set) var entries: [Entry] = []
    private(set) var totalSize: Int64 = 0
    let trace: FnZipTrace

    init?(url: URL, trace: FnZipTrace = FnZipTrace()) {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        self.fh = fh
        self.url = url
        self.trace = trace
        do {
            totalSize = Int64(try fh.seekToEnd())
            try parse()
        } catch {
            trace.add("本地 ZIP 解析失败：\(error.localizedDescription)")
            try? fh.close()
            return nil
        }
    }

    deinit { try? fh.close() }

    private func read(_ offset: Int64, _ length: Int) throws -> Data {
        guard offset >= 0, length >= 0 else { throw FnZipArchive.ZipError.badFormat }
        try fh.seek(toOffset: UInt64(offset))
        return try fh.read(upToCount: length) ?? Data()
    }

    private func parse() throws {
        let total = totalSize
        guard total > 22 else { throw FnZipArchive.ZipError.badFormat }
        let head = (try? read(0, 8)) ?? Data()
        if let t = FnZipParser.detectForeign(head) { throw FnZipArchive.ZipError.wrongFileType(t) }

        let tailLen = Int(min(total, 128 * 1024))
        let tail = try read(total - Int64(tailLen), tailLen)
        guard let eocd = FnZipParser.lastIndex(of: [0x50, 0x4B, 0x05, 0x06], in: tail) else {
            throw FnZipArchive.ZipError.badFormat
        }
        let eocdAbs = total - Int64(tailLen) + Int64(eocd)
        let eocdData = try read(eocdAbs, 22)
        var count = Int(FnZipParser.u16(eocdData, 10))
        var cdSize = Int64(FnZipParser.u32(eocdData, 12))
        var cdOffset = Int64(FnZipParser.u32(eocdData, 16))

        if count == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF {
            if let z64 = try? zip64Info(eocdAbs: eocdAbs) {
                count = Int(z64.0); cdSize = z64.1; cdOffset = z64.2
            } else {
                throw FnZipArchive.ZipError.zip64
            }
        }
        guard count > 0, cdSize > 0, cdOffset >= 0, cdOffset + cdSize <= total else {
            throw FnZipArchive.ZipError.badFormat
        }
        let cd = try read(cdOffset, Int(min(cdSize, 64 * 1024 * 1024)))
        entries = FnZipParser.entries(fromCentralDirectory: cd)
        guard !entries.isEmpty else { throw FnZipArchive.ZipError.badFormat }
        trace.add("本地 ZIP：\(entries.count) 个条目，加密 \(entries.filter { $0.isEncrypted }.count) 个")
    }

    private func zip64Info(eocdAbs: Int64) throws -> (Int, Int64, Int64)? {
        let searchLen = Int(min(eocdAbs, 4096))
        guard searchLen > 0 else { return nil }
        let d = try read(eocdAbs - Int64(searchLen), searchLen)
        guard let z = FnZipParser.lastIndex(of: [0x50, 0x4B, 0x06, 0x07], in: d), z + 56 <= d.count else { return nil }
        return (Int(FnZipParser.u64(d, z + 32)),
                Int64(bitPattern: FnZipParser.u64(d, z + 40)),
                Int64(bitPattern: FnZipParser.u64(d, z + 48)))
    }

    func read(_ entry: Entry, password: String?) throws -> Data {
        let head = try read(entry.localOffset, 30)
        guard FnZipParser.u32(head, 0) == 0x04034B50 else { throw FnZipArchive.ZipError.badFormat }
        let nameLen = Int(FnZipParser.u16(head, 26))
        let extraLen = Int(FnZipParser.u16(head, 28))
        let dataStart = entry.localOffset + 30 + Int64(nameLen + extraLen)
        guard entry.compSize >= 0, entry.compSize < 2_000_000_000 else { throw FnZipArchive.ZipError.unsupported }
        var raw = [UInt8](try read(dataStart, Int(entry.compSize)))
        guard raw.count == Int(entry.compSize) else {
            throw FnZipArchive.ZipError.shortData(raw.count, Int(entry.compSize))
        }
        return try FnZipDecoder.decode(entry: entry, payload: raw, password: password, trace: trace)
    }
}

// MARK: - 远程 ZIP（按需从 SMB 读字节，不下载整个压缩包）

final class FnRemoteZip {
    let server: ServerConfig
    let password: String
    let path: String
    let totalSize: Int64
    private(set) var entries: [FnZipArchive.Entry] = []
    let trace: FnZipTrace

    init(server: ServerConfig, password: String, path: String, size: Int64, trace: FnZipTrace = FnZipTrace()) {
        self.server = server
        self.password = password
        self.path = path
        self.totalSize = size
        self.trace = trace
    }

    private func read(_ offset: Int64, _ length: Int, what: String) async throws -> Data {
        guard offset >= 0, length > 0 else { return Data() }
        let len = min(length, Int(max(0, totalSize - offset)))
        guard len > 0 else { throw FnZipArchive.ZipError.shortData(0, length) }

        var lastErr: Error?
        for attempt in 0..<2 {
            let t0 = Date()
            do {
                let s = server, p = password, f = path
                let d = try await fnWithTimeout(seconds: 20) {
                    try await SMBStore.shared.readRange(server: s, password: p, path: f,
                                                        offset: UInt64(offset), length: len, lane: .comic)
                }
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                if d.count < len {
                    trace.add("\(what) 读短：\(d.count)/\(len) 字节 @\(offset) 用时 \(ms)ms（第 \(attempt + 1) 次）")
                    if attempt == 0 { continue }
                    throw FnZipArchive.ZipError.shortData(d.count, len)
                }
                trace.add("\(what) 读 \(d.count) 字节 @\(offset) 用时 \(ms)ms")
                return d
            } catch {
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                lastErr = error
                trace.add("\(what) 读失败 @\(offset) 用时 \(ms)ms：\(error.localizedDescription)（第 \(attempt + 1) 次）")
                if attempt == 0 { try? await Task.sleep(nanoseconds: 300_000_000) }
            }
        }
        throw lastErr ?? FnZipArchive.ZipError.shortData(0, len)
    }

    /// 只读尾巴 + 中央目录，列出压缩包里所有文件
    func open() async throws {
        guard totalSize > 22 else { throw FnZipArchive.ZipError.shortData(Int(totalSize), 23) }
        trace.add("开始读取压缩包：\(totalSize) 字节")

        let head = try await read(0, min(16, Int(totalSize)), what: "文件头")
        if let t = FnZipParser.detectForeign(head) { throw FnZipArchive.ZipError.wrongFileType(t) }

        let tailLen = Int(min(totalSize, 128 * 1024))
        let tail = try await read(totalSize - Int64(tailLen), tailLen, what: "包尾")
        guard let eocd = FnZipParser.lastIndex(of: [0x50, 0x4B, 0x05, 0x06], in: tail) else {
            trace.add("包尾 128KB 内没有 EOCD 标记")
            throw FnZipArchive.ZipError.badFormat
        }
        let eocdAbs = totalSize - Int64(tailLen) + Int64(eocd)
        let eocdData = try await read(eocdAbs, 22, what: "EOCD")
        var count = Int(FnZipParser.u16(eocdData, 10))
        var cdSize = Int64(FnZipParser.u32(eocdData, 12))
        var cdOffset = Int64(FnZipParser.u32(eocdData, 16))
        trace.add("EOCD：条目 \(count)，目录 \(cdSize) 字节 @\(cdOffset)")

        if count == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF {
            if let z64 = try await zip64Info(eocdAbs: eocdAbs) {
                count = Int(z64.0); cdSize = z64.1; cdOffset = z64.2
                trace.add("ZIP64：条目 \(count)，目录 \(cdSize) 字节 @\(cdOffset)")
            } else {
                throw FnZipArchive.ZipError.zip64
            }
        }
        guard count > 0, cdSize > 0, cdOffset >= 0, cdOffset + cdSize <= totalSize else {
            trace.add("目录范围不合理：offset \(cdOffset) size \(cdSize) total \(totalSize)")
            throw FnZipArchive.ZipError.badFormat
        }

        let cd = try await read(cdOffset, Int(min(cdSize, 64 * 1024 * 1024)), what: "中央目录")
        entries = FnZipParser.entries(fromCentralDirectory: cd)
        guard !entries.isEmpty else {
            trace.add("中央目录解析出 0 个条目")
            throw FnZipArchive.ZipError.badFormat
        }
        let enc = entries.filter { $0.isEncrypted }
        let aes = enc.filter { $0.isAES }
        trace.add("目录解析完成：\(entries.count) 个条目，加密 \(enc.count) 个（其中 AES \(aes.count) 个）")
        if let f = enc.first { trace.add("样例条目「\(String(decoding: f.rawName, as: UTF8.self))」算法 \(f.cryptoName)，方式 \(f.payloadMethod)") }
    }

    private func zip64Info(eocdAbs: Int64) async throws -> (Int, Int64, Int64)? {
        let searchLen = Int(min(eocdAbs, 4096))
        guard searchLen > 0 else { return nil }
        let d = try await read(eocdAbs - Int64(searchLen), searchLen, what: "ZIP64 目录")
        guard let z = FnZipParser.lastIndex(of: [0x50, 0x4B, 0x06, 0x07], in: d), z + 56 <= d.count else { return nil }
        return (Int(FnZipParser.u64(d, z + 32)),
                Int64(bitPattern: FnZipParser.u64(d, z + 40)),
                Int64(bitPattern: FnZipParser.u64(d, z + 48)))
    }

    /// 只读条目开头若干字节（用来飞快认出图片宽高），不做 CRC/HMAC 校验
    func readPrefix(_ entry: FnZipArchive.Entry, password zipPwd: String?, maxBytes: Int) async throws -> Data {
        let head = try await read(entry.localOffset, 30, what: "本地头")
        guard FnZipParser.u32(head, 0) == 0x04034B50 else { throw FnZipArchive.ZipError.badFormat }
        let nameLen = Int(FnZipParser.u16(head, 26))
        let extraLen = Int(FnZipParser.u16(head, 28))
        let dataStart = entry.localOffset + 30 + Int64(nameLen + extraLen)
        let take = min(maxBytes, Int(entry.compSize))
        guard take > 0 else { return Data() }
        let raw = [UInt8](try await read(dataStart, take, what: "图片头"))
        return try FnZipDecoder.decodePrefix(entry: entry, payload: raw, password: zipPwd)
    }

    /// 只读这一张图需要的字节
    func read(_ entry: FnZipArchive.Entry, password zipPwd: String?) async throws -> Data {
        let head = try await read(entry.localOffset, 30, what: "本地头")
        guard FnZipParser.u32(head, 0) == 0x04034B50 else {
            trace.add("本地头标记不是 PK\\x03\\x04（offset \(entry.localOffset)）")
            throw FnZipArchive.ZipError.badFormat
        }
        let nameLen = Int(FnZipParser.u16(head, 26))
        let extraLen = Int(FnZipParser.u16(head, 28))
        let dataStart = entry.localOffset + 30 + Int64(nameLen + extraLen)
        guard entry.compSize >= 0, entry.compSize < 2_000_000_000 else {
            trace.add("条目大小异常：\(entry.compSize)")
            throw FnZipArchive.ZipError.unsupported
        }
        let raw = [UInt8](try await read(dataStart, Int(entry.compSize), what: "图片数据"))
        guard raw.count == Int(entry.compSize) else {
            throw FnZipArchive.ZipError.shortData(raw.count, Int(entry.compSize))
        }
        return try FnZipDecoder.decode(entry: entry, payload: raw, password: zipPwd, trace: trace)
    }

    /// 把整个条目按块流式写到本地文件，不整块塞内存。
    /// 漫画里的 PDF 动辄几百 MB，一次 read 会把内存打爆、也容易超时。
    /// - 未压缩（store）条目：分块原样拷
    /// - deflate 条目：分块读入 → 流式 inflate → 边解边写
    /// - 加密条目：解不了流，退回整块读取（少见）
    func export(_ entry: FnZipArchive.Entry, to url: URL, password zipPwd: String?,
                progress: ((Double) -> Void)? = nil) async throws {
        let head = try await read(entry.localOffset, 30, what: "本地头")
        guard FnZipParser.u32(head, 0) == 0x04034B50 else {
            trace.add("本地头标记不是 PK\\x03\\x04（offset \(entry.localOffset)）")
            throw FnZipArchive.ZipError.badFormat
        }
        let nameLen = Int(FnZipParser.u16(head, 26))
        let extraLen = Int(FnZipParser.u16(head, 28))
        let dataStart = entry.localOffset + 30 + Int64(nameLen + extraLen)
        let comp = Int(entry.compSize)
        guard comp > 0 else { throw FnZipArchive.ZipError.shortData(0, 1) }

        // 加密条目：整块读出再落盘（ZipCrypto 头 / AES 都需要完整 payload）
        if entry.isEncrypted || entry.isAES || entry.payloadMethod != 0 && entry.payloadMethod != 8 {
            let data = try await read(entry, password: zipPwd)
            try data.write(to: url, options: .atomic)
            progress?(1)
            return
        }

        let fm = FileManager.default
        fm.createFile(atPath: url.path, contents: nil)
        guard let fh = FileHandle(forWritingAtPath: url.path) else {
            throw FnZipArchive.ZipError.notFound
        }
        defer { try? fh.close() }

        // 每次读 8MB 压缩数据：SMB 往返次数少，内存也稳
        let chunk = 8 * 1024 * 1024
        var done = 0

        if entry.payloadMethod == 0 {
            while done < comp {
                let n = min(chunk, comp - done)
                let d = try await read(dataStart + Int64(done), n, what: "流式数据")
                try fh.write(contentsOf: d)
                done += d.count
                progress?(Double(done) / Double(comp))
            }
            trace.add("流式导出（store）：\(entry.uncompSize) 字节")
            return
        }

        // deflate：流式解压
        let sp = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { sp.deallocate() }
        guard compression_stream_init(sp, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw FnZipArchive.ZipError.inflate
        }
        var streamInited = true
        defer { if streamInited { compression_stream_destroy(sp) } }

        let outSize = 1 * 1024 * 1024
        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: outSize)
        defer { outBuf.deallocate() }

        var finished = false
        while done < comp && !finished {
            let n = min(chunk, comp - done)
            let d = try await read(dataStart + Int64(done), n, what: "流式数据")
            done += d.count
            let isLast = done >= comp
            try d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                sp.pointee.src_ptr = UnsafePointer(base)
                sp.pointee.src_size = raw.count
                repeat {
                    sp.pointee.dst_ptr = outBuf
                    sp.pointee.dst_size = outSize
                    let status = compression_stream_process(sp, isLast ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                    let produced = outSize - sp.pointee.dst_size
                    if produced > 0 {
                        try fh.write(contentsOf: Data(bytes: outBuf, count: produced))
                    }
                    if status == COMPRESSION_STATUS_ERROR {
                        throw FnZipArchive.ZipError.inflate
                    }
                    if status == COMPRESSION_STATUS_END {
                        finished = true
                        break
                    }
                } while sp.pointee.src_size > 0
            }
            progress?(Double(done) / Double(comp))
        }
        compression_stream_destroy(sp)
        streamInited = false
        trace.add("流式导出（deflate）：\(entry.uncompSize) 字节")
    }
}

// MARK: - 中央目录解析（本地与远程共用）

enum FnZipParser {

    static func u16(_ d: Data, _ i: Int) -> UInt16 {
        guard d.count >= i + 2 else { return 0 }
        return d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt16.self) }
    }

    static func u32(_ d: Data, _ i: Int) -> UInt32 {
        guard d.count >= i + 4 else { return 0 }
        return d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt32.self) }
    }

    static func u64(_ d: Data, _ i: Int) -> UInt64 {
        guard d.count >= i + 8 else { return 0 }
        return d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt64.self) }
    }

    static func lastIndex(of pattern: [UInt8], in data: Data) -> Int? {
        let bytes = [UInt8](data)
        guard bytes.count >= pattern.count else { return nil }
        var i = bytes.count - pattern.count
        while i >= 0 {
            var ok = true
            for k in 0..<pattern.count where bytes[i + k] != pattern[k] { ok = false; break }
            if ok { return i }
            i -= 1
        }
        return nil
    }

    /// 认一下是不是别的压缩格式，好给出人话提示
    static func detectForeign(_ head: Data) -> String? {
        let b = [UInt8](head)
        guard b.count >= 4 else { return nil }
        if b.count >= 7, b[0] == 0x52, b[1] == 0x61, b[2] == 0x72, b[3] == 0x21, b[4] == 0x1A, b[5] == 0x07 {
            return "这是 RAR 压缩包，当前版本只支持 ZIP（RAR 支持在下一版加）"
        }
        if b[0] == 0x37, b[1] == 0x7A, b[2] == 0xBC, b[3] == 0xAF { return "这是 7z 压缩包，当前只支持 ZIP" }
        return nil
    }

    /// 解析 0x9901 扩展字段
    static func aesInfo(_ extra: Data, at offset: Int, length: Int) -> (UInt16, UInt8, UInt16)? {
        guard length > 0, offset + length <= extra.count else { return nil }
        let start = extra.startIndex + offset
        let end = start + length
        let region = extra[start..<end]
        let bytes = [UInt8](region)
        var e = 0
        while e + 4 <= bytes.count {
            let id = UInt16(bytes[e]) | (UInt16(bytes[e + 1]) << 8)
            let size = Int(UInt16(bytes[e + 2]) | (UInt16(bytes[e + 3]) << 8))
            if id == 0x9901, size >= 7, e + 4 + 7 <= bytes.count {
                let p = e + 4
                let version = UInt16(bytes[p]) | (UInt16(bytes[p + 1]) << 8)
                let strength = bytes[p + 4]
                let method = UInt16(bytes[p + 5]) | (UInt16(bytes[p + 6]) << 8)
                return (version, strength, method)
            }
            e += 4 + size
        }
        return nil
    }

    static func entries(fromCentralDirectory cd: Data) -> [FnZipArchive.Entry] {
        var i = 0
        var list: [FnZipArchive.Entry] = []
        while i + 46 <= cd.count && u32(cd, i) == 0x02014B50 {
            let flags = u16(cd, i + 8)
            let method = u16(cd, i + 10)
            let crc = u32(cd, i + 16)
            var comp = Int64(u32(cd, i + 20))
            var uncomp = Int64(u32(cd, i + 24))
            let nameLen = Int(u16(cd, i + 28))
            let extraLen = Int(u16(cd, i + 30))
            let commentLen = Int(u16(cd, i + 32))
            var local = Int64(u32(cd, i + 42))
            let nameStart = i + 46
            guard nameStart + nameLen <= cd.count else { break }
            let name = [UInt8](cd[nameStart..<(nameStart + nameLen)])
            let extraStart = nameStart + nameLen

            var aesVersion: UInt16 = 0
            var aesStrength: UInt8 = 0
            var aesMethod: UInt16 = 0
            if extraLen > 0, extraStart + extraLen <= cd.count {
                let extra = cd.subdata(in: extraStart..<(extraStart + extraLen))
                // ZIP64 补全
                if let z = zip64Values(extra) {
                    if uncomp == 0xFFFFFFFF, let v = z.uncomp { uncomp = v }
                    if comp == 0xFFFFFFFF, let v = z.comp { comp = v }
                    if local == 0xFFFFFFFF, let v = z.local { local = v }
                }
                if let a = aesInfo(extra, at: 0, length: extra.count) {
                    aesVersion = a.0; aesStrength = a.1; aesMethod = a.2
                }
            }
            list.append(FnZipArchive.Entry(index: list.count, rawName: name, flags: flags, method: method,
                                           crc: crc, compSize: comp, uncompSize: uncomp, localOffset: local,
                                           aesVersion: aesVersion, aesStrength: aesStrength, aesMethod: aesMethod))
            i = extraStart + extraLen + commentLen
        }
        return list
    }

    private static func zip64Values(_ extra: Data) -> (uncomp: Int64?, comp: Int64?, local: Int64?)? {
        let bytes = [UInt8](extra)
        var e = 0
        while e + 4 <= bytes.count {
            let id = UInt16(bytes[e]) | (UInt16(bytes[e + 1]) << 8)
            let size = Int(UInt16(bytes[e + 2]) | (UInt16(bytes[e + 3]) << 8))
            if id == 0x0001 {
                var p = e + 4
                var uncomp: Int64?
                var comp: Int64?
                var local: Int64?
                if p + 8 <= bytes.count { uncomp = Int64(bitPattern: le64(bytes, p)); p += 8 }
                if p + 8 <= bytes.count { comp = Int64(bitPattern: le64(bytes, p)); p += 8 }
                if p + 8 <= bytes.count { local = Int64(bitPattern: le64(bytes, p)); p += 8 }
                return (uncomp, comp, local)
            }
            e += 4 + size
        }
        return nil
    }

    private static func le64(_ b: [UInt8], _ i: Int) -> UInt64 {
        var v: UInt64 = 0
        for k in 0..<8 { v |= UInt64(b[i + k]) << (8 * UInt64(k)) }
        return v
    }
}

// MARK: - 解码总入口

enum FnZipDecoder {

    static func decode(entry: FnZipArchive.Entry, payload: [UInt8], password: String?, trace: FnZipTrace? = nil) throws -> Data {
        var data = payload

        if entry.isAES {
            guard let pwd = password, !pwd.isEmpty else { throw FnZipArchive.ZipError.encrypted }
            data = try FnZipAes.decrypt(payload: payload, password: pwd,
                                        strength: entry.aesStrength, crc: entry.crc, trace: trace)
        } else if entry.isEncrypted {
            guard let pwd = password, !pwd.isEmpty else { throw FnZipArchive.ZipError.encrypted }
            guard data.count >= 12 else { throw FnZipArchive.ZipError.shortData(data.count, 12) }
            var cipher = FnZipCrypto(password: pwd)
            guard let check = cipher.decryptHeader(&data) else { throw FnZipArchive.ZipError.cipher }
            if entry.flags & 8 == 0 {
                let expect = UInt8((entry.crc >> 24) & 0xFF)
                if check != expect {
                    trace?.add("ZipCrypto 校验字节不符（\(check) ≠ \(expect)）")
                    throw FnZipArchive.ZipError.wrongPassword
                }
            }
            cipher.decrypt(&data, from: 12)
            // 关键：前 12 字节是 ZipCrypto 的加密头，必须丢掉，否则后面数据整体错位
            data.removeFirst(12)
            trace?.add("ZipCrypto 解开：\(data.count) 字节（已去掉 12 字节加密头）")
        }

        let method = entry.payloadMethod
        switch method {
        case 0:
            return Data(data)
        case 8:
            do {
                let out = try FnInflate.run(Data(data), expected: Int(entry.uncompSize))
                trace?.add("deflate 解压：\(data.count) → \(out.count) 字节（期望 \(entry.uncompSize)）")
                return out
            } catch {
                trace?.add("deflate 解压失败：输入 \(data.count) 字节，期望 \(entry.uncompSize)")
                throw FnZipArchive.ZipError.inflate
            }
        default:
            trace?.add("不支持的压缩方式 \(method)")
            throw FnZipArchive.ZipError.unsupported
        }
    }

    /// 只解头部若干字节（不校验 CRC、不验 HMAC），给"提前量页高"用
    /// 只支持未压缩存储的条目，其余直接抛错由调用方兜底
    static func decodePrefix(entry: FnZipArchive.Entry, payload: [UInt8], password: String?) throws -> Data {
        guard entry.payloadMethod == 0 else { throw FnZipArchive.ZipError.unsupported }
        guard !entry.isAES else { throw FnZipArchive.ZipError.unsupported }
        var data = payload
        if entry.isEncrypted {
            guard let pwd = password, !pwd.isEmpty else { throw FnZipArchive.ZipError.encrypted }
            guard data.count >= 12 else { throw FnZipArchive.ZipError.shortData(data.count, 12) }
            var cipher = FnZipCrypto(password: pwd)
            _ = cipher.decryptHeader(&data)
            cipher.decrypt(&data, from: 12)
            data.removeFirst(12)
        }
        return Data(data)
    }
}

// MARK: - 传统 ZipCrypto

struct FnZipCrypto {
    private var k0: UInt32 = 0x12345678
    private var k1: UInt32 = 0x23456789
    private var k2: UInt32 = 0x34567890
    private static let table: [UInt32] = FnCRC32.table

    init(password: String) {
        for b in Array(password.utf8) { update(b) }
    }

    private mutating func update(_ b: UInt8) {
        k0 = FnZipCrypto.table[Int((k0 ^ UInt32(b)) & 0xFF)] ^ (k0 >> 8)
        k1 = (k1 &+ (k0 & 0xFF)) &* 134775813 &+ 1
        k2 = FnZipCrypto.table[Int((k2 ^ (k1 >> 24)) & 0xFF)] ^ (k2 >> 8)
    }

    private var streamByte: UInt8 {
        let t = (k2 | 2) & 0xFFFF
        return UInt8(((t &* (t ^ 1)) >> 8) & 0xFF)
    }

    /// 解掉前 12 字节头，返回检查字节
    mutating func decryptHeader(_ buf: inout [UInt8]) -> UInt8? {
        guard buf.count >= 12 else { return nil }
        for i in 0..<12 {
            let c = buf[i] ^ streamByte
            update(c)
            buf[i] = c
        }
        return buf[11]
    }

    mutating func decrypt(_ buf: inout [UInt8], from start: Int = 0) {
        guard start < buf.count else { return }
        for i in start..<buf.count {
            let c = buf[i] ^ streamByte
            update(c)
            buf[i] = c
        }
    }
}

// MARK: - CRC32

enum FnCRC32 {
    static let table: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            t[i] = c
        }
        return t
    }()

    static func compute(_ bytes: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xFFFFFFFF
        for b in bytes {
            c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8)
        }
        return c ^ 0xFFFFFFFF
    }
}

// MARK: - WinZip AES（AES-CTR + PBKDF2-HMAC-SHA1 + HMAC-SHA1 认证）

enum FnZipAes {

    static func decrypt(payload: [UInt8], password: String, strength: UInt8,
                        crc: UInt32, trace: FnZipTrace? = nil) throws -> [UInt8] {
        let keyLen: Int
        switch strength {
        case 1: keyLen = 16
        case 2: keyLen = 24
        case 3: keyLen = 32
        default: keyLen = 16
        }
        let saltLen = keyLen / 2
        guard payload.count >= saltLen + 2 + 10 else {
            throw FnZipArchive.ZipError.shortData(payload.count, saltLen + 12)
        }

        let salt = Array(payload[0..<saltLen])
        let pv = Array(payload[saltLen..<(saltLen + 2)])
        let cipher = Array(payload[(saltLen + 2)..<(payload.count - 10)])
        let auth = Array(payload[(payload.count - 10)...])

        guard let keys = deriveKeys(password: password, salt: salt, keyLen: keyLen) else {
            throw FnZipArchive.ZipError.cipher
        }
        let encKey = Array(keys[0..<keyLen])
        let authKey = Array(keys[keyLen..<(2 * keyLen)])
        let check = Array(keys[(2 * keyLen)..<(2 * keyLen + 2)])

        guard check[0] == pv[0], check[1] == pv[1] else {
            let msg = "AES 密码校验值不符：文件 " + String(pv[0]) + "," + String(pv[1]) + " / 算出 " + String(check[0]) + "," + String(check[1])
            trace?.add(msg)
            throw FnZipArchive.ZipError.aesWrongPassword
        }

        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(cipher), using: SymmetricKey(data: Data(authKey)))
        let macBytes = Array(mac)
        guard macBytes.count >= 10, Array(macBytes[0..<10]) == auth else {
            trace?.add("AES 认证码不符（数据损坏或密码不对）")
            throw FnZipArchive.ZipError.aesAuth
        }

        var plain = try ctr(cipher, key: encKey, bigEndianCounter: false)
        if crc != 0, FnCRC32.compute(plain) != crc {
            trace?.add("AES 小端计数器解出 CRC 不符，改用大端计数器重试")
            plain = try ctr(cipher, key: encKey, bigEndianCounter: true)
        }
        trace?.add("AES-\(keyLen * 8) 解开：\(plain.count) 字节")
        return plain
    }

    private static func deriveKeys(password: String, salt: [UInt8], keyLen: Int) -> [UInt8]? {
        var derived = [UInt8](repeating: 0, count: 2 * keyLen + 2)
        let pwd = Array(password.utf8).map { Int8(bitPattern: $0) }
        let status: Int32 = derived.withUnsafeMutableBufferPointer { db in
            pwd.withUnsafeBufferPointer { pb in
                salt.withUnsafeBufferPointer { sb in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         pb.baseAddress, pb.count,
                                         sb.baseAddress, sb.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                                         1000,
                                         db.baseAddress, db.count)
                }
            }
        }
        return status == Int32(kCCSuccess) ? derived : nil
    }

    /// AES-CTR：计数器初值 1，逐块 +1，用 AES-ECB 生成密钥流再异或
    private static func ctr(_ input: [UInt8], key: [UInt8], bigEndianCounter: Bool) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: input.count)
        var offset = 0
        var counter: UInt32 = 1
        while offset < input.count {
            let n = min(4096, input.count - offset)
            let blocks = (n + 15) / 16
            var ctrBlock = [UInt8](repeating: 0, count: blocks * 16)
            for b in 0..<blocks {
                let base = b * 16
                if bigEndianCounter {
                    ctrBlock[base] = UInt8((counter >> 24) & 0xFF)
                    ctrBlock[base + 1] = UInt8((counter >> 16) & 0xFF)
                    ctrBlock[base + 2] = UInt8((counter >> 8) & 0xFF)
                    ctrBlock[base + 3] = UInt8(counter & 0xFF)
                } else {
                    ctrBlock[base] = UInt8(counter & 0xFF)
                    ctrBlock[base + 1] = UInt8((counter >> 8) & 0xFF)
                    ctrBlock[base + 2] = UInt8((counter >> 16) & 0xFF)
                    ctrBlock[base + 3] = UInt8((counter >> 24) & 0xFF)
                }
                counter = counter &+ 1
            }

            var keystream = [UInt8](repeating: 0, count: blocks * 16)
            var moved = 0
            let status = CCCrypt(CCOperation(kCCEncrypt),
                                 CCAlgorithm(kCCAlgorithmAES),
                                 CCOptions(kCCOptionECBMode),
                                 key, key.count,
                                 nil,
                                 ctrBlock, ctrBlock.count,
                                 &keystream, keystream.count,
                                 &moved)
            guard status == Int32(kCCSuccess) else { throw FnZipArchive.ZipError.cipher }
            for i in 0..<n { out[offset + i] = input[offset + i] ^ keystream[i] }
            offset += n
        }
        return out
    }
}

// MARK: - deflate 解压（Compression 框架的 COMPRESSION_ZLIB 就是 ZIP 里的裸 deflate）

enum FnInflate {
    static func run(_ input: Data, expected: Int) throws -> Data {
        var size = max(expected, 4096)
        if expected > 0 { size = expected + 64 }
        for _ in 0..<8 {
            var out = Data(count: size)
            let n = out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Int in
                guard let d = dst.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return input.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int in
                    guard let s = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(d, size, s, input.count, nil, COMPRESSION_ZLIB)
                }
            }
            if n > 0 { return out.prefix(n) }
            size *= 4
        }
        throw FnZipArchive.ZipError.inflate
    }
}
