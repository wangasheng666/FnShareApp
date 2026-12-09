import Foundation
import CoreMedia
import AVFoundation

// MARK: - 自己写 mp4 容器（绕开 AVAssetWriter）
//
// AVAssetWriter 在真机上对手搓的 CMSampleBuffer 一直不放行（isReadyForMoreMediaData 永远 false，
// 换成重编码又会 startWriting 直接 failed），所以干脆不用它：TS 解出的 AVCC 帧和 AAC 帧，
// 自己按 ISO-BMFF 结构写 ftyp + mdat + moov（moov 放文件尾），播放器都能正常读。

enum MP4WriteError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let s) = self { return s }
        return nil
    }
}

enum MP4Writer {

    // MARK: 字节工具

    private static func tag(_ s: String) -> Data { s.data(using: .ascii) ?? Data() }

    private static func be16(_ v: Int) -> Data {
        Data([UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }

    private static func be32(_ v: Int) -> Data {
        Data([UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF),
              UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }

    private static func be24(_ v: Int) -> Data {
        Data([UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }

    private static func box(_ t: String, _ payload: Data) -> Data {
        var d = be32(payload.count + 8)
        d.append(tag(t))
        d.append(payload)
        return d
    }

    private static func fullBox(_ t: String, _ ver: UInt8, _ flags: Int, _ payload: Data) -> Data {
        var p = Data([ver])
        p.append(be24(flags))
        p.append(payload)
        return box(t, p)
    }

    private static func matrix() -> Data {
        var d = Data()
        for v in [65536, 0, 0, 0, 65536, 0, 0, 0, 1073741824] { d.append(be32(v)) }
        return d
    }

    private static func zeros(_ n: Int) -> Data { Data(repeating: 0, count: n) }

    // MARK: 主流程

    /// 把一串解密后的 .ts 分片直接写成 mp4。
    static func write(segments: [URL], to out: URL,
                      onProgress: @escaping (Double) -> Void,
                      onNote: @escaping (String) -> Void) async throws {
        guard !segments.isEmpty else { throw MP4WriteError.message("没有分片") }
        try? FileManager.default.removeItem(at: out)
        FileManager.default.createFile(atPath: out.path, contents: nil)
        guard let fh = FileHandle(forWritingAtPath: out.path) else {
            throw MP4WriteError.message("打不开输出文件")
        }
        defer { try? fh.close() }

        // ftyp + 预留区（moov 最后回填到这里） + mdat
        let ftyp = makeFtyp()
        fh.write(ftyp)
        // 预留 moov 的位置：这样数据只写一遍，不用落临时文件再拷一次；
        // 尾部用 free 盒子把没用到的预留空间填平（盒子序列保持合法）。
        let reserve = 2 * 1024 * 1024
        let mdatHeaderPos = ftyp.count + reserve
        let dataStart = mdatHeaderPos + 8
        fh.write(zeros(reserve + 8))
        var pos = dataStart

        var vOffsets: [Int] = [], vSizes: [Int] = [], vDurs: [Int] = [], vSync: [Bool] = []
        var aOffsets: [Int] = [], aSizes: [Int] = []

        var sps: Data?, pps: Data?
        var audioRate = 44100, audioChannels = 2, audioObjectType = 2, srIdx = 4

        var pending: TSSample?
        var base: Int64 = -1
        var lastDur = 3000
        var lastDts = Int64.min
        var videoCount = 0
        let t0 = Date()

        for (idx, seg) in segments.enumerated() {
            if Task.isCancelled { throw MP4WriteError.message("已取消") }
            let r = try TSDemuxer.demux(url: seg)

            if sps == nil, let s = r.sps, let p = r.pps {
                sps = s
                pps = p
            }
            if r.audioSampleRate > 0 {
                audioRate = r.audioSampleRate
                audioChannels = max(1, r.audioChannels)
                audioObjectType = max(1, min(4, r.audioObjectType))
                if let i = TSDemuxer.aacRates.firstIndex(of: audioRate) { srIdx = i }
            }
            if base < 0, let f = r.video.first { base = f.dts }

            for s in r.video {
                var x = s
                if x.dts <= lastDts { x.dts = lastDts + 1 }
                if x.dts < base { x.dts = base }
                if let p = pending {
                    let dur = max(1, x.dts - p.dts)
                    lastDur = Int(dur)
                    writeVideo(fh: fh, pos: &pos, sample: p, dur: Int(dur),
                               offsets: &vOffsets, sizes: &vSizes, durs: &vDurs, sync: &vSync)
                    videoCount += 1
                }
                pending = x
                lastDts = x.dts
            }
            for a in r.audio {
                writeAudio(fh: fh, pos: &pos, sample: a, offsets: &aOffsets, sizes: &aSizes)
            }
            onProgress(Double(idx + 1) / Double(max(1, segments.count)))
            onNote(String(format: "  封装 %d/%d：已写 %d 帧，累计 %.1f 秒",
                          idx + 1, segments.count, videoCount, Date().timeIntervalSince(t0)))
        }

        if let p = pending {
            writeVideo(fh: fh, pos: &pos, sample: p, dur: Int(max(1, lastDur)),
                       offsets: &vOffsets, sizes: &vSizes, durs: &vDurs, sync: &vSync)
            videoCount += 1
        }
        guard videoCount > 0, let sps, let pps else {
            throw MP4WriteError.message("没解出视频帧（SPS/PPS 缺失）")
        }

        // 回填 mdat 大小
        let mdatLen = pos - dataStart + 8
        try fh.seek(toOffset: UInt64(mdatHeaderPos))
        fh.write(be32(mdatLen))
        _ = try fh.seekToEnd()

        // 宽高：由 CoreMedia 从 SPS 算，别自己解析
        let vDesc = try TSMuxer.makeVideoDesc(sps, pps)
        let dims = CMVideoFormatDescriptionGetDimensions(vDesc)

        let moov = makeMoov(vOffsets: vOffsets, vSizes: vSizes, vDurs: vDurs, vSync: vSync,
                            aOffsets: aOffsets, aSizes: aSizes,
                            dataStart: dataStart,
                            sps: sps, pps: pps,
                            width: Int(dims.width), height: Int(dims.height),
                            audioRate: audioRate, audioChannels: audioChannels,
                            audioObjectType: audioObjectType, srIdx: srIdx)
        if moov.count + 16 <= reserve {
            // 回填到 ftyp 后面：moov 在前 = fast-start，播放器不用扫到文件尾就能开播
            try fh.seek(toOffset: UInt64(ftyp.count))
            fh.write(moov)
            let pad = reserve - moov.count
            if pad >= 8 {
                var freeBox = be32(pad)
                freeBox.append(tag("free"))
                freeBox.append(zeros(pad - 8))
                fh.write(freeBox)
            } else {
                fh.write(zeros(pad))
            }
            _ = try fh.seekToEnd()
        } else {
            // 超长视频（样本表极大）预留区放不下：预留区整个填 free，moov 照旧追加到尾部
            try fh.seek(toOffset: UInt64(ftyp.count))
            var freeBox = be32(reserve)
            freeBox.append(tag("free"))
            freeBox.append(zeros(reserve - 8))
            fh.write(freeBox)
            _ = try fh.seekToEnd()
            fh.write(moov)
            onNote("moov 超出预留区（\(moov.count / 1024) KB），本集 moov 放在文件尾（非 fast-start）")
        }
        try? fh.synchronize()

        let attrs = (try? FileManager.default.attributesOfItem(atPath: out.path)) ?? [:]
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard size > 1024 else { throw MP4WriteError.message("mp4 是空的") }
        onNote("封装完成：\(videoCount) 帧视频 / \(aSizes.count) 帧音频（\(size / 1024) KB）")
    }

    private static func writeVideo(fh: FileHandle, pos: inout Int, sample: TSSample, dur: Int,
                                   offsets: inout [Int], sizes: inout [Int],
                                   durs: inout [Int], sync: inout [Bool]) {
        offsets.append(pos)
        sizes.append(sample.data.count)
        durs.append(dur)
        var key = false
        if sample.data.count > 4 { key = (sample.data[4] & 0x1F) == 5 }
        sync.append(key)
        fh.write(sample.data)
        pos += sample.data.count
    }

    private static func writeAudio(fh: FileHandle, pos: inout Int, sample: TSSample,
                                   offsets: inout [Int], sizes: inout [Int]) {
        offsets.append(pos)
        sizes.append(sample.data.count)
        fh.write(sample.data)
        pos += sample.data.count
    }

    // MARK: 盒子

    private static func makeFtyp() -> Data {
        var p = tag("isom")
        p.append(be32(512))
        p.append(tag("isomiso2avc1mp41"))
        return box("ftyp", p)
    }

    private static func makeMoov(vOffsets: [Int], vSizes: [Int], vDurs: [Int], vSync: [Bool],
                                aOffsets: [Int], aSizes: [Int], dataStart: Int,
                                sps: Data, pps: Data, width: Int, height: Int,
                                audioRate: Int, audioChannels: Int,
                                audioObjectType: Int, srIdx: Int) -> Data {
        let vts = 90000
        let vDurTotal = vDurs.reduce(0, +)
        let aDurTotal = aSizes.count * 1024
        func msOf(_ v: Int, _ ts: Int) -> Int { ts > 0 ? v * 1000 / ts : 0 }
        let movieDur = max(msOf(vDurTotal, vts), msOf(aDurTotal, audioRate))

        var tracks = makeVideoTrak(vOffsets: vOffsets, vSizes: vSizes, vDurs: vDurs, vSync: vSync,
                                   chunkOffset: dataStart, vDurTotal: vDurTotal,
                                   sps: sps, pps: pps, width: width, height: height,
                                   movieDur: movieDur)
        if !aSizes.isEmpty {
            let aStart = dataStart + vSizes.reduce(0, +)
            tracks.append(makeAudioTrak(aOffsets: aOffsets, aSizes: aSizes, chunkOffset: aStart,
                                        aDurTotal: aDurTotal, audioRate: audioRate,
                                        audioChannels: audioChannels,
                                        audioObjectType: audioObjectType, srIdx: srIdx))
        }

        var mv = Data()
        mv.append(be32(0)); mv.append(be32(0))
        mv.append(be32(1000)); mv.append(be32(movieDur))
        mv.append(be32(65536))
        mv.append(be16(256))
        mv.append(zeros(10))
        mv.append(matrix())
        mv.append(zeros(24))
        mv.append(be32(aSizes.isEmpty ? 2 : 3))
        let mvhd = fullBox("mvhd", 0, 0, mv)

        var payload = mvhd
        for t in tracks { payload.append(t) }
        return box("moov", payload)
    }

    private static func makeVideoTrak(vOffsets: [Int], vSizes: [Int], vDurs: [Int], vSync: [Bool],
                                      chunkOffset: Int, vDurTotal: Int,
                                      sps: Data, pps: Data, width: Int, height: Int,
                                      movieDur: Int) -> Data {
        let vts = 90000
        // tkhd
        var tk = Data()
        tk.append(be32(0)); tk.append(be32(0))
        tk.append(be32(1)); tk.append(be32(0))
        tk.append(be32(movieDur))
        tk.append(zeros(8))
        tk.append(be16(0)); tk.append(be16(0)); tk.append(be16(0)); tk.append(be16(0))
        tk.append(matrix())
        tk.append(be32(width << 16)); tk.append(be32(height << 16))
        let tkhd = fullBox("tkhd", 0, 3, tk)

        // mdhd
        var md = Data()
        md.append(be32(0)); md.append(be32(0))
        md.append(be32(vts)); md.append(be32(vDurTotal))
        md.append(be16(0x55C4)); md.append(be16(0))
        let mdhd = fullBox("mdhd", 0, 0, md)

        var hd = Data()
        hd.append(zeros(4)); hd.append(tag("vide")); hd.append(zeros(12))
        hd.append(tag("VideoHandler")); hd.append(Data([0]))
        let hdlr = fullBox("hdlr", 0, 0, hd)

        let vmhd = fullBox("vmhd", 0, 1, zeros(8))
        let dinf = box("dinf", fullBox("dref", 0, 0, be32(1) + fullBox("url ", 0, 1, Data())))

        // stbl
        var avcC = Data([1, sps[1], sps[2], sps[3], UInt8(0xFC | 3), 0xE1])
        avcC.append(be16(sps.count)); avcC.append(sps)
        avcC.append(Data([1])); avcC.append(be16(pps.count)); avcC.append(pps)
        let avcCbox = box("avcC", avcC)

        var avc1 = zeros(6)
        avc1.append(be16(1))
        avc1.append(zeros(16))
        avc1.append(be16(width)); avc1.append(be16(height))
        avc1.append(be32(0x00480000)); avc1.append(be32(0x00480000))
        avc1.append(be32(0))
        avc1.append(be16(1))
        avc1.append(zeros(32))
        avc1.append(be16(0x0018))
        avc1.append(be16(0xFFFF))
        avc1.append(avcCbox)
        let avc1box = box("avc1", avc1)
        let stsd = fullBox("stsd", 0, 0, be32(1) + avc1box)

        var runs: [(Int, Int)] = []
        for d in vDurs {
            if let last = runs.last, last.1 == d {
                runs[runs.count - 1].0 += 1
            } else {
                runs.append((1, d))
            }
        }
        var sttsPayload = be32(runs.count)
        for r in runs { sttsPayload.append(be32(r.0)); sttsPayload.append(be32(r.1)) }
        let stts = fullBox("stts", 0, 0, sttsPayload)
        let stsc = fullBox("stsc", 0, 0, be32(1) + be32(1) + be32(1) + be32(1))
        var stsz = be32(0) + be32(vSizes.count)
        for s in vSizes { stsz.append(be32(s)) }
        let stszBox = fullBox("stsz", 0, 0, stsz)
        // 音视频是逐片交错写入的，不能让所有样本挤在一个 chunk 里，否则偏移从第二片起就错位，
        // 表现为「时间在走、画面声音全无」。这里每个样本各自一个 chunk。
        var stcoPayload = be32(vOffsets.count)
        for o in vOffsets { stcoPayload.append(be32(o)) }
        let stco = fullBox("stco", 0, 0, stcoPayload)

        var stssPayload = Data()
        let keys = vSync.enumerated().filter { $0.element }.map { $0.offset }
        let syncList = keys.isEmpty ? [0] : keys
        stssPayload.append(be32(syncList.count))
        for i in syncList { stssPayload.append(be32(i + 1)) }
        let stss = (syncList.count < vSizes.count) ? fullBox("stss", 0, 0, stssPayload) : Data()

        let stbl = box("stbl", stsd + stts + stss + stsc + stszBox + stco)
        let minf = box("minf", vmhd + dinf + stbl)
        let mdia = box("mdia", mdhd + hdlr + minf)
        return box("trak", tkhd + mdia)
    }

    private static func makeAudioTrak(aOffsets: [Int], aSizes: [Int], chunkOffset: Int,
                                      aDurTotal: Int, audioRate: Int, audioChannels: Int,
                                      audioObjectType: Int, srIdx: Int) -> Data {
        var tk = Data()
        tk.append(be32(0)); tk.append(be32(0))
        tk.append(be32(2)); tk.append(be32(0))
        tk.append(be32(aDurTotal * 1000 / max(1, audioRate)))
        tk.append(zeros(8))
        tk.append(be16(0)); tk.append(be16(0)); tk.append(be16(0)); tk.append(be16(0))
        tk.append(matrix())
        tk.append(be32(0)); tk.append(be32(0))
        let tkhd = fullBox("tkhd", 0, 3, tk)

        var md = Data()
        md.append(be32(0)); md.append(be32(0))
        md.append(be32(audioRate)); md.append(be32(aDurTotal))
        md.append(be16(0x55C4)); md.append(be16(0))
        let mdhd = fullBox("mdhd", 0, 0, md)

        var hd = Data()
        hd.append(zeros(4)); hd.append(tag("soun")); hd.append(zeros(12))
        hd.append(tag("SoundHandler")); hd.append(Data([0]))
        let hdlr = fullBox("hdlr", 0, 0, hd)

        let smhd = fullBox("smhd", 0, 0, zeros(4))
        let dinf = box("dinf", fullBox("dref", 0, 0, be32(1) + fullBox("url ", 0, 1, Data())))

        let asc: Data = Data([UInt8((audioObjectType << 3) | (srIdx >> 1)),
                              UInt8(((srIdx & 1) << 7) | (audioChannels << 3))])
        var desc = Data([0x05, UInt8(asc.count)])
        desc.append(asc)
        var dcd = Data([0x04, UInt8(13 + asc.count), 0x40, 0x15, 0, 0, 0])
        dcd.append(be32(0)); dcd.append(be32(0))
        dcd.append(desc)
        var es = Data([0x03, UInt8(3 + dcd.count), 0, 1, 0])
        es.append(dcd)
        es.append(Data([0x06, 0x01, 0x02]))
        let esds = fullBox("esds", 0, 0, es)

        var mp4a = zeros(6)
        mp4a.append(be16(1))
        mp4a.append(zeros(8))
        mp4a.append(be16(2)); mp4a.append(be16(16))
        mp4a.append(be16(0)); mp4a.append(be16(0))
        mp4a.append(be32(audioRate << 16))
        mp4a.append(esds)
        let stsd = fullBox("stsd", 0, 0, be32(1) + box("mp4a", mp4a))

        let stts = fullBox("stts", 0, 0, be32(1) + be32(aSizes.count) + be32(1024))
        let stsc = fullBox("stsc", 0, 0, be32(1) + be32(1) + be32(1) + be32(1))
        var stsz = be32(0) + be32(aSizes.count)
        for s in aSizes { stsz.append(be32(s)) }
        var stcoPayload = be32(aOffsets.count)
        for o in aOffsets { stcoPayload.append(be32(o)) }
        let stco = fullBox("stco", 0, 0, stcoPayload)

        let stbl = box("stbl", stsd + stts + stsc + fullBox("stsz", 0, 0, stsz) + stco)
        let minf = box("minf", smhd + dinf + stbl)
        let mdia = box("mdia", mdhd + hdlr + minf)
        return box("trak", tkhd + mdia)
    }
}
