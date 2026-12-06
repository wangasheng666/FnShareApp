import Foundation
import Compression

/// 极简 ZIP 读取器（只读）：
/// - 支持 store（不压缩）和 deflate（压缩）两种打包方式
/// - 支持传统 ZipCrypto 加密（输入密码即可解开）
/// - 不支持 WinZip AES 加密（遇到时明确报错，不会静默出错）
/// - 按需从本地文件读，不会一次性把整个压缩包读进内存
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
        var isDirectory: Bool { rawName.last == UInt8(ascii: "/") }
        var isEncrypted: Bool { flags & 1 != 0 }
    }

    enum ZipError: LocalizedError {
        case notFound, badFormat, unsupported, zip64, encrypted, wrongPassword, inflate, cipher
        var errorDescription: String? {
            switch self {
            case .notFound: return "压缩包打不开"
            case .badFormat: return "不是有效的 ZIP 文件"
            case .unsupported: return "压缩包用了不支持的压缩方式"
            case .zip64: return "压缩包是 ZIP64 格式，暂不支持"
            case .encrypted: return "压缩包已加密，需要密码"
            case .wrongPassword: return "密码不对，解不开这个压缩包"
            case .inflate: return "解压失败（文件可能损坏）"
            case .cipher: return "这个压缩包用了 AES 加密，暂不支持"
            }
        }
    }

    let url: URL
    private let fh: FileHandle
    private(set) var entries: [Entry] = []

    init?(url: URL) {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        self.fh = fh
        self.url = url
        do {
            try parse()
        } catch {
            try? fh.close()
            return nil
        }
    }

    deinit { try? fh.close() }

    // MARK: - 解析目录

    private func read(_ offset: Int64, _ length: Int) throws -> Data {
        guard offset >= 0, length >= 0 else { throw ZipError.badFormat }
        try fh.seek(toOffset: UInt64(offset))
        return try fh.read(upToCount: length) ?? Data()
    }

    private func u16(_ d: Data, _ i: Int) -> UInt16 {
        guard d.count >= i + 2 else { return 0 }
        return d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt16.self) }
    }

    private func u32(_ d: Data, _ i: Int) -> UInt32 {
        guard d.count >= i + 4 else { return 0 }
        return d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt32.self) }
    }

    private func u64(_ d: Data, _ i: Int) -> UInt64 {
        guard d.count >= i + 8 else { return 0 }
        return d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt64.self) }
    }

    private func parse() throws {
        let end = try fh.seekToEnd()
        let total = Int64(end)
        guard total > 22 else { throw ZipError.badFormat }
        // EOCD 固定在最末尾 22 字节起，最多往前找 128KB（注释可能很长）
        let tailLen = Int(min(total, 128 * 1024))
        let tail = try read(total - Int64(tailLen), tailLen)
        guard let eocd = lastIndex(of: [0x50, 0x4B, 0x05, 0x06], in: tail) else { throw ZipError.badFormat }

        let eocdAbs = total - Int64(tailLen) + Int64(eocd)
        let eocdData = try read(eocdAbs, 22)
        var count = Int(u16(eocdData, 10))
        var cdSize = Int64(u32(eocdData, 12))
        var cdOffset = Int64(u32(eocdData, 16))

        // ZIP64：字段是 0xFFFFFFFF 时去 ZIP64 EOCD 里取真值
        if count == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF {
            if let z64 = try? zip64Info(eocdAbs: eocdAbs) {
                count = Int(z64.0); cdSize = z64.1; cdOffset = z64.2
            } else {
                throw ZipError.zip64
            }
        }
        guard count > 0, cdSize > 0, cdOffset >= 0, cdOffset + cdSize <= total else { throw ZipError.badFormat }

        let cd = try read(cdOffset, Int(min(cdSize, 64 * 1024 * 1024)))
        var i = 0
        var list: [Entry] = []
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
            // ZIP64 扩展字段：补全大小和偏移
            if extraStart + extraLen <= cd.count, extraLen > 0 {
                let extra = cd.subdata(in: extraStart..<(extraStart + extraLen))
                var e = 0
                while e + 4 <= extra.count {
                    let id = u16(extra, e), size = Int(u16(extra, e + 2))
                    if id == 0x0001 {
                        var p = e + 4
                        if uncomp == 0xFFFFFFFF, p + 8 <= extra.count { uncomp = Int64(bitPattern: u64(extra, p)); p += 8 }
                        if comp == 0xFFFFFFFF, p + 8 <= extra.count { comp = Int64(bitPattern: u64(extra, p)); p += 8 }
                        if local == 0xFFFFFFFF, p + 8 <= extra.count { local = Int64(bitPattern: u64(extra, p)); p += 8 }
                    }
                    e += 4 + size
                }
            }
            list.append(Entry(index: list.count, rawName: name, flags: flags, method: method,
                              crc: crc, compSize: comp, uncompSize: uncomp, localOffset: local))
            i = extraStart + extraLen + commentLen
        }
        guard !list.isEmpty else { throw ZipError.badFormat }
        entries = list
    }

    private func zip64Info(eocdAbs: Int64) throws -> (Int, Int64, Int64)? {
        let searchLen = Int(min(eocdAbs, 4096))
        let d = try read(eocdAbs - Int64(searchLen), searchLen)
        guard let z = lastIndex(of: [0x50, 0x4B, 0x06, 0x07], in: d) else { return nil }
        let start = z
        guard start + 56 <= d.count else { return nil }
        let count = Int(u64(d, start + 32))
        let cdSize = Int64(bitPattern: u64(d, start + 40))
        let cdOffset = Int64(bitPattern: u64(d, start + 48))
        return (count, cdSize, cdOffset)
    }

    private func lastIndex(of pattern: [UInt8], in data: Data) -> Int? {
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

    // MARK: - 取数据

    func read(_ entry: Entry, password: String?) throws -> Data {
        let head = try read(entry.localOffset, 30)
        guard u32(head, 0) == 0x04034B50 else { throw ZipError.badFormat }
        let nameLen = Int(u16(head, 26))
        let extraLen = Int(u16(head, 28))
        let dataStart = entry.localOffset + 30 + Int64(nameLen + extraLen)
        guard entry.compSize >= 0, entry.compSize < 2_000_000_000 else { throw ZipError.unsupported }
        var raw = [UInt8](try read(dataStart, Int(entry.compSize)))
        guard !raw.isEmpty else { return Data() }

        if entry.isEncrypted {
            guard let pwd = password, !pwd.isEmpty else { throw ZipError.encrypted }
            var cipher = FnZipCrypto(password: pwd)
            guard let checkByte = cipher.decryptHeader(&raw) else { throw ZipError.cipher }
            // data descriptor 模式（flag bit 3）下检查字节不可靠，只对普通模式校验
            if entry.flags & 8 == 0 {
                let expect = UInt8((entry.crc >> 24) & 0xFF)
                if checkByte != expect { throw ZipError.wrongPassword }
            }
            cipher.decrypt(&raw, from: 12)
        }

        switch entry.method {
        case 0:
            return Data(raw)
        case 8:
            return try FnInflate.run(Data(raw), expected: Int(entry.uncompSize))
        case 99:
            throw ZipError.cipher
        default:
            throw ZipError.unsupported
        }
    }
}

// MARK: - 远程 ZIP（按需从 SMB 读字节，不下载整个压缩包）

/// 打开时只读压缩包末尾的目录；看第几页才去读第几页那几个字节
final class FnRemoteZip {
    let server: ServerConfig
    let password: String
    let path: String
    let totalSize: Int64
    private(set) var entries: [FnZipArchive.Entry] = []

    init(server: ServerConfig, password: String, path: String, size: Int64) {
        self.server = server
        self.password = password
        self.path = path
        self.totalSize = size
    }

    private func read(_ offset: Int64, _ length: Int) async throws -> Data {
        guard offset >= 0, length > 0 else { return Data() }
        let off = UInt64(offset)
        let len = min(length, Int(max(0, totalSize - offset)))
        guard len > 0 else { return Data() }
        let s = server, p = password, f = path
        // 读一条卡死不能把整个阅读器吊死：15 秒没响应就当这次读失败
        return try await fnWithTimeout(seconds: 15) {
            try await SMBStore.shared.readRange(server: s, password: p, path: f,
                                                offset: off, length: len, lane: .comic)
        }
    }

    private func u16(_ d: Data, _ i: Int) -> UInt16 {
        guard d.count >= i + 2 else { return 0 }
        return d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt16.self) }
    }

    private func u32(_ d: Data, _ i: Int) -> UInt32 {
        guard d.count >= i + 4 else { return 0 }
        return d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt32.self) }
    }

    private func u64(_ d: Data, _ i: Int) -> UInt64 {
        guard d.count >= i + 8 else { return 0 }
        return d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt64.self) }
    }

    private func lastIndex(of pattern: [UInt8], in data: Data) -> Int? {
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

    /// 只读尾巴 + 中央目录，列出压缩包里所有文件
    func open() async throws {
        guard totalSize > 22 else { throw FnZipArchive.ZipError.badFormat }
        let tailLen = Int(min(totalSize, 128 * 1024))
        let tail = try await read(totalSize - Int64(tailLen), tailLen)
        guard let eocd = lastIndex(of: [0x50, 0x4B, 0x05, 0x06], in: tail) else {
            throw FnZipArchive.ZipError.badFormat
        }
        let eocdAbs = totalSize - Int64(tailLen) + Int64(eocd)
        let eocdData = try await read(eocdAbs, 22)
        var count = Int(u16(eocdData, 10))
        var cdSize = Int64(u32(eocdData, 12))
        var cdOffset = Int64(u32(eocdData, 16))

        if count == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF {
            if let z64 = try await zip64Info(eocdAbs: eocdAbs) {
                count = Int(z64.0); cdSize = z64.1; cdOffset = z64.2
            } else {
                throw FnZipArchive.ZipError.zip64
            }
        }
        guard count > 0, cdSize > 0, cdOffset >= 0, cdOffset + cdSize <= totalSize else {
            throw FnZipArchive.ZipError.badFormat
        }

        let cd = try await read(cdOffset, Int(min(cdSize, 64 * 1024 * 1024)))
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
            if extraStart + extraLen <= cd.count, extraLen > 0 {
                let extra = cd.subdata(in: extraStart..<(extraStart + extraLen))
                var e = 0
                while e + 4 <= extra.count {
                    let id = u16(extra, e), size = Int(u16(extra, e + 2))
                    if id == 0x0001 {
                        var p = e + 4
                        if uncomp == 0xFFFFFFFF, p + 8 <= extra.count { uncomp = Int64(bitPattern: u64(extra, p)); p += 8 }
                        if comp == 0xFFFFFFFF, p + 8 <= extra.count { comp = Int64(bitPattern: u64(extra, p)); p += 8 }
                        if local == 0xFFFFFFFF, p + 8 <= extra.count { local = Int64(bitPattern: u64(extra, p)); p += 8 }
                    }
                    e += 4 + size
                }
            }
            list.append(FnZipArchive.Entry(index: list.count, rawName: name, flags: flags, method: method,
                                           crc: crc, compSize: comp, uncompSize: uncomp, localOffset: local))
            i = extraStart + extraLen + commentLen
        }
        guard !list.isEmpty else { throw FnZipArchive.ZipError.badFormat }
        entries = list
    }

    private func zip64Info(eocdAbs: Int64) async throws -> (Int, Int64, Int64)? {
        let searchLen = Int(min(eocdAbs, 4096))
        guard searchLen > 0 else { return nil }
        let d = try await read(eocdAbs - Int64(searchLen), searchLen)
        guard let z = lastIndex(of: [0x50, 0x4B, 0x06, 0x07], in: d) else { return nil }
        guard z + 56 <= d.count else { return nil }
        return (Int(u64(d, z + 32)),
                Int64(bitPattern: u64(d, z + 40)),
                Int64(bitPattern: u64(d, z + 48)))
    }

    /// 只读这一张图需要的字节
    func read(_ entry: FnZipArchive.Entry, password zipPwd: String?) async throws -> Data {
        let head = try await read(entry.localOffset, 30)
        guard u32(head, 0) == 0x04034B50 else { throw FnZipArchive.ZipError.badFormat }
        let nameLen = Int(u16(head, 26))
        let extraLen = Int(u16(head, 28))
        let dataStart = entry.localOffset + 30 + Int64(nameLen + extraLen)
        guard entry.compSize >= 0, entry.compSize < 2_000_000_000 else {
            throw FnZipArchive.ZipError.unsupported
        }
        var raw = [UInt8](try await read(dataStart, Int(entry.compSize)))
        guard !raw.isEmpty else { return Data() }

        if entry.isEncrypted {
            guard let pwd = zipPwd, !pwd.isEmpty else { throw FnZipArchive.ZipError.encrypted }
            var cipher = FnZipCrypto(password: pwd)
            guard let checkByte = cipher.decryptHeader(&raw) else { throw FnZipArchive.ZipError.cipher }
            if entry.flags & 8 == 0 {
                let expect = UInt8((entry.crc >> 24) & 0xFF)
                if checkByte != expect { throw FnZipArchive.ZipError.wrongPassword }
            }
            cipher.decrypt(&raw, from: 12)
        }

        switch entry.method {
        case 0: return Data(raw)
        case 8: return try FnInflate.run(Data(raw), expected: Int(entry.uncompSize))
        case 99: throw FnZipArchive.ZipError.cipher
        default: throw FnZipArchive.ZipError.unsupported
        }
    }
}

// MARK: - 传统 ZipCrypto

struct FnZipCrypto {
    private var k0: UInt32 = 0x12345678
    private var k1: UInt32 = 0x23456789
    private var k2: UInt32 = 0x34567890
    private static let table: [UInt32] = {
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

// MARK: - deflate 解压（Compression 框架的 ZLIB 就是 ZIP 用的裸 deflate）

enum FnInflate {
    static func run(_ input: Data, expected: Int) throws -> Data {
        var size = max(expected, 1024)
        for _ in 0..<6 {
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
