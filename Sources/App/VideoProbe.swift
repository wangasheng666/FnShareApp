import Foundation

/// 读 MP4 的 avcC/SPS，把「到底为什么硬解不了」用事实摆出来：
/// Profile（High / High10 / High422 / High444）、位深（8/10bit）、色度（4:2:0 / 4:2:2 / 4:4:4）、Level、分辨率。
/// 只读文件头/片尾各一小段，不整份下载。
enum VideoProbe {

    struct Info {
        var codec = ""
        var profileName = ""
        var profileIDC = 0
        var level = 0
        var bitDepth = 8
        var chroma = "4:2:0"
        var width = 0
        var height = 0

        /// 给用户看的一行
        var line: String {
            var parts: [String] = []
            if !codec.isEmpty { parts.append(codec) }
            if !profileName.isEmpty { parts.append(profileName) }
            parts.append("\(bitDepth)bit")
            parts.append(chroma)
            if level > 0 { parts.append(String(format: "L%d.%d", level / 10, level % 10)) }
            if width > 0, height > 0 { parts.append("\(width)×\(height)") }
            return parts.joined(separator: " · ")
        }

        /// 硬解被判死的具体原因（能判出来才返回）
        var hardBlockReason: String? {
            if codec.uppercased() == "HEVC" { return nil }
            if bitDepth > 8 { return "\(bitDepth)bit 不是 8bit，VideoToolbox 不收" }
            if chroma != "4:2:0" { return "\(chroma) 色度，硬解只吃 4:2:0" }
            return nil
        }

        /// 芯片到底能不能硬解这个片子。和 VLC 一样按「真实编码」判断，不看后缀名。
        /// VideoToolbox 只吃 H.264 / HEVC 的 4:2:0；RV40、MPEG-4 Part 2 这些永硬解不了。
        var hardSupported: Bool {
            let c = codec.lowercased()
            if c == "avc1" || c == "avc3" {
                return bitDepth <= 8 && chroma == "4:2:0"
            }
            if c == "hev1" || c == "hvc1" || c == "hevc" {
                return bitDepth <= 10 && chroma == "4:2:0"
            }
            return false
        }
    }

    /// 只读文件头，把编码信息整份返回（播放前用它决定硬解还是直接软解）
    static func inspect(server: ServerConfig, password: String, path: String, size: Int64) async -> Info? {
        guard size > 0 else { return nil }
        guard let moov = try? await locateMoov(server: server, password: password, path: path, size: UInt64(size))
        else { return nil }
        guard let data = try? await SMBStore.shared.readRange(server: server, password: password, path: path,
                                                              offset: moov.offset,
                                                              length: Int(min(moov.length, 6 * 1024 * 1024)))
        else { return nil }
        return parseMoov(data)
    }

    static func describe(server: ServerConfig, password: String, path: String, size: Int64) async -> (String, String?)? {
        guard let info = await inspect(server: server, password: password, path: path, size: size) else { return nil }
        return (info.line, info.hardBlockReason)
    }

    // MARK: 找 moov（顺序读 box 头，遇到 mdat 直接跳过，不用读它内容）

    private static func locateMoov(server: ServerConfig, password: String, path: String,
                                   size: UInt64) async throws -> (offset: UInt64, length: UInt64)? {
        var off: UInt64 = 0
        var guardCount = 0
        while off + 8 <= size && guardCount < 64 {
            guardCount += 1
            let head = try await SMBStore.shared.readRange(server: server, password: password, path: path,
                                                          offset: off, length: 16)
            guard head.count >= 8 else { return nil }
            let sz32 = be32(head, 0)
            let type = fourCC(head, 4)
            var boxSize = UInt64(sz32)
            if sz32 == 1, head.count >= 16 { boxSize = be64(head, 8) }
            if sz32 == 0 { boxSize = size - off }
            if boxSize < 8 { return nil }
            if type == "moov" {
                return (off, min(boxSize, size - off))
            }
            off += boxSize
        }
        return nil
    }

    // MARK: 解析 moov

    private static func parseMoov(_ data: Data) -> Info? {
        guard let moovPayload = payload(data, 0, data.count, type: "moov") else { return nil }
        var info = Info()
        // 分辨率优先取 tkhd 里的宽高（轨道显示尺寸）
        if let tkhd = findDescendant(data, moovPayload.0, moovPayload.1, type: "tkhd") {
            let v = tkhd.0
            // version 0：4 字节 version/flags 后 20 字节，宽高在末尾 8 字节
            if tkhd.1 - v >= 84 {
                let w = Int(be32(data, tkhd.1 - 8) >> 16)
                let h = Int(be32(data, tkhd.1 - 4) >> 16)
                if w > 0, h > 0 { info.width = w; info.height = h }
            }
        }
        guard let entry = findSampleEntry(data, moovPayload.0, moovPayload.1) else { return nil }
        info.codec = entry.type
        if entry.type == "avc1" || entry.type == "avc3" {
            guard let avcc = payload(data, entry.start, entry.end, type: "avcC") else { return info }
            let a = avcc.0
            guard avcc.1 - a >= 7 else { return info }
            info.profileIDC = Int(data[a + 1])
            info.level = Int(data[a + 3])
            info.profileName = profileName(info.profileIDC)
            // 找第一段 SPS
            let numSPS = Int(data[a + 5] & 0x1F)
            var p = a + 6
            if numSPS > 0, p + 2 <= avcc.1 {
                let len = Int(be16(data, p))
                p += 2
                if len > 0, p + len <= avcc.1 {
                    if let sps = parseSPS(data[p..<(p + len)]) {
                        info.bitDepth = sps.bitDepth
                        info.chroma = sps.chroma
                    }
                }
            }
        } else if entry.type == "hvc1" || entry.type == "hev1" {
            info.codec = "HEVC"
            info.profileName = "HEVC"
            if let hvcc = payload(data, entry.start, entry.end, type: "hvcC"), hvcc.1 - hvcc.0 >= 18 {
                let a = hvcc.0
                // general_profile_idc 在 byte 1 的低 5 位；bit depth 在 byte 17 的低 3 位
                let pidc = Int(data[a + 1] & 0x1F)
                info.profileName = pidc == 2 ? "HEVC Main10" : "HEVC Main"
                let bd = (Int(data[a + 17]) & 0x07) + 8
                info.bitDepth = bd
                info.chroma = "4:2:0"
            }
        }
        return info
    }

    /// 在 moov 里逐层找 trak→mdia→minf→stbl→stsd→sample entry（avc1/hvc1）
    private static func findSampleEntry(_ d: Data, _ start: Int, _ end: Int) -> (type: String, start: Int, end: Int)? {
        var p = start
        while p + 8 <= end {
            let sz = Int(be32(d, p))
            let type = fourCC(d, p + 4)
            if sz < 8 || p + sz > end { break }
            let body = (p + 8, p + sz)
            if type == "stsd" {
                var q = body.0 + 8  // version/flags + entry_count
                while q + 8 <= body.1 {
                    let esz = Int(be32(d, q))
                    let etype = fourCC(d, q + 4)
                    if esz < 8 || q + esz > body.1 { break }
                    if ["avc1", "avc3", "hvc1", "hev1"].contains(etype) {
                        return (etype, q + 8 + 78, q + esz)
                    }
                    q += esz
                }
            }
            if ["trak", "mdia", "minf", "stbl", "stsd"].contains(type) || true {
                if let r = findSampleEntry(d, body.0, body.1) { return r }
            }
            p += sz
        }
        return nil
    }

    private static func findDescendant(_ d: Data, _ start: Int, _ end: Int, type target: String) -> (Int, Int)? {
        var p = start
        while p + 8 <= end {
            let sz = Int(be32(d, p))
            let type = fourCC(d, p + 4)
            if sz < 8 || p + sz > end { break }
            if type == target { return (p + 8, p + sz) }
            if let r = findDescendant(d, p + 8, p + sz, type: target) { return r }
            p += sz
        }
        return nil
    }

    private static func payload(_ d: Data, _ start: Int, _ end: Int, type: String) -> (Int, Int)? {
        var p = start
        while p + 8 <= end {
            let sz = Int(be32(d, p))
            let t = fourCC(d, p + 4)
            if sz < 8 || p + sz > end { break }
            if t == type { return (p + 8, p + sz) }
            p += sz
        }
        return nil
    }

    // MARK: SPS 位深 / 色度

    private struct SPS { var bitDepth = 8; var chroma = "4:2:0" }

    private static func parseSPS(_ bytes: Data) -> SPS? {
        guard bytes.count > 4 else { return nil }
        var r = BitReader(Data(bytes.dropFirst()))  // 去掉 NAL 头
        _ = r.u(8)                                   // profile_idc
        _ = r.u(8); _ = r.u(8)                       // constraint flags + level
        _ = r.ue()                                   // seq_parameter_set_id
        var out = SPS()
        let pidc = Int(bytes[bytes.startIndex + 1])
        let highProfiles = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135]
        if highProfiles.contains(pidc) {
            let chromaFormat = r.ue()
            if chromaFormat == 3 { _ = r.u(1) }
            let lumaDepth = r.ue()
            _ = r.ue()
            out.bitDepth = 8 + lumaDepth
            switch chromaFormat {
            case 0: out.chroma = "mono"
            case 2: out.chroma = "4:2:2"
            case 3: out.chroma = "4:4:4"
            default: out.chroma = "4:2:0"
            }
        }
        return out
    }

    private static func profileName(_ idc: Int) -> String {
        switch idc {
        case 66: return "H264 Baseline"
        case 77: return "H264 Main"
        case 88: return "H264 Extended"
        case 100: return "H264 High"
        case 110: return "H264 High10"
        case 122: return "H264 High422"
        case 244: return "H264 High444"
        default: return "H264 (\(idc))"
        }
    }

    // MARK: 字节工具

    private struct BitReader {
        let bytes: [UInt8]
        var bit = 0
        init(_ d: Data) { bytes = Array(d) }
        mutating func u(_ n: Int) -> Int {
            var v = 0
            for _ in 0..<n {
                let i = bit / 8, b = 7 - bit % 8
                v = (v << 1) | Int((i < bytes.count ? bytes[i] : 0) >> UInt8(b) & 1)
                bit += 1
            }
            return v
        }
        mutating func ue() -> Int {
            var zeros = 0
            while bit < bytes.count * 8, u(1) == 0 { zeros += 1; if zeros > 31 { return 0 } }
            guard zeros > 0 else { return 0 }
            let rest = u(zeros)
            return (1 << zeros) - 1 + rest
        }
    }

    private static func be32(_ d: Data, _ i: Int) -> UInt32 {
        guard i + 4 <= d.count else { return 0 }
        return d.subdata(in: (d.startIndex + i)..<(d.startIndex + i + 4)).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private static func be16(_ d: Data, _ i: Int) -> UInt16 {
        guard i + 2 <= d.count else { return 0 }
        let a = UInt16(d[d.startIndex + i]), b = UInt16(d[d.startIndex + i + 1])
        return (a << 8) | b
    }

    private static func be64(_ d: Data, _ i: Int) -> UInt64 {
        guard i + 8 <= d.count else { return 0 }
        var v: UInt64 = 0
        for k in 0..<8 { v = (v << 8) | UInt64(d[d.startIndex + i + k]) }
        return v
    }

    private static func fourCC(_ d: Data, _ i: Int) -> String {
        guard i + 4 <= d.count else { return "" }
        return String(bytes: d.subdata(in: (d.startIndex + i)..<(d.startIndex + i + 4)), encoding: .utf8) ?? ""
    }
}
