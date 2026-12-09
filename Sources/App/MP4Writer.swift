import Foundation
import CoreMedia
import AVFoundation

// MARK: - 自己写 mp4 容器（绕开 AVAssetWriter）
//
// AVAssetWriter 在真机上对手搓的 CMSampleBuffer 一直不放行（isReadyForMoreMediaData 永远 false，
// 换成重编码又会 startWriting 直接 failed），所以干脆不用它：TS 解出的 AVCC 帧和 AAC 帧，
// 自己按 ISO-BMFF 结构写 ftyp + mdat + moov（fast-start：moov 回填在文件头）。
//
// v241 修正（对照一个"很流畅"的现成 mp4 逐 box 比对出来的）：
//  1. mdat 头的类型字段以前是 0，等于没写 "mdat"，文件不是合法 mp4 → 现在写对；
//  2. stss 以前只认"样本第一个 NAL 是 IDR"，带 SEI 的 IDR 帧全漏掉，9426 帧只记 1 个关键帧
//     → 任何 seek 都得从第一帧解码，拖动/截图卡死；现在扫全部 NAL；
//  3. 以前 1 帧 = 1 个 chunk、且每 5 秒才把音视频换一次位（音频块离视频块几十 MB）
//     → SMB 上每秒几十次小读、seek 要跨几十 MB；现在按 1 秒一个桶、桶内先视频后音频，
//     每个 chunk 装 0.5~1 秒的样本。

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

    /// 样本里是否含 IDR（5）。必须扫完所有 NAL：带 SEI 的 IDR 帧第一个 NAL 是 6，不是 5。
    private static func isSyncSample(_ d: Data) -> Bool {
        return d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            let n = raw.count
            var i = 0
            while i + 4 <= n {
                let len = (Int(raw[i]) << 24) | (Int(raw[i + 1]) << 16)
                    | (Int(raw[i + 2]) << 8) | Int(raw[i + 3])
                let start = i + 4
                guard len > 0, start + len <= n else { break }
                let t = raw[start] & 0x1F
                if t == 5 { return true }
                if t >= 1 && t <= 4 { return false }
                i = start + len
            }
            return false
        }
    }

    /// 把「每个 chunk 装多少样本」压成 stsc 条目表（只在不同数量处换条目）。
    private static func makeStsc(_ counts: [Int]) -> Data {
        var entries = Data()
        var n = 0
        var prev = -1
        for (i, c) in counts.enumerated() {
            if c != prev {
                entries.append(be32(i + 1))
                entries.append(be32(c))
                entries.append(be32(1))
                n += 1
                prev = c
            }
        }
        var payload = be32(n)
        payload.append(entries)
        return fullBox("stsc", 0, 0, payload)
    }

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

        // ftyp + 预留区（moov 最后回填到这里） + mdat 头
        // 预留 moov 的位置，数据只写一遍；剩余空间用 free 盒子填平，盒子序列保持合法。
        let ftyp = makeFtyp()
        fh.write(ftyp)
        let reserve = 2 * 1024 * 1024
        let mdatHeaderPos = ftyp.count + reserve
        let dataStart = mdatHeaderPos + 8
        fh.write(zeros(reserve))
        fh.write(be32(0))        // mdat 大小，写完后回填
        fh.write(tag("mdat"))    // 类型必须写，否则不是一个合法的 mp4（v241 修的坑）
        var pos = dataStart

        var vSizes: [Int] = [], vDurs: [Int] = [], vSync: [Bool] = []
        // v245：B 帧的合成偏移（pts - dts）。以前只留 dts、把 pts 丢掉，
        // 结果一条带 3900 多帧 B 的流被写成"没有重排序"，播放器时间戳 −33/+100ms 来回跳 → 画面闪烁顿挫。
        var vOffsets: [Int] = []
        var vChunkOffsets: [Int] = [], vChunkCounts: [Int] = []
        var aSizes: [Int] = []
        var aChunkOffsets: [Int] = [], aChunkCounts: [Int] = []

        var sps: Data?, pps: Data?
        var audioRate = 44100, audioChannels = 2, audioObjectType = 2, srIdx = 4

        var heldVideo: [(data: Data, pts: Int64, dts: Int64)] = []
        var heldAudio: [TSSample] = []
        var base: Int64 = -1
        var lastDts = Int64.min
        var lastSegDur = 3000
        var videoCount = 0
        let t0 = Date()

        /// 把一个分片缓存的样本落盘：按 1 秒一个桶，桶内先写视频 chunk、再写音频 chunk。
        /// 这样同一时刻的音视频在文件里挨得很近（几百 KB 内），SMB 上 seek 不用跨几十 MB。
        func flush(nextFirstDts: Int64?) {
            guard !heldVideo.isEmpty else { heldAudio.removeAll(); return }
            var durs: [Int] = []
            durs.reserveCapacity(heldVideo.count)
            for i in 0..<heldVideo.count {
                if i + 1 < heldVideo.count {
                    durs.append(Int(max(1, heldVideo[i + 1].dts - heldVideo[i].dts)))
                } else if let nd = nextFirstDts, nd > heldVideo[i].dts {
                    let d = Int(max(1, nd - heldVideo[i].dts))
                    durs.append(d)
                    lastSegDur = d
                } else {
                    durs.append(lastSegDur)
                }
            }

            let bucket: Int64 = 90000   // 1 秒
            var vIdx = 0, aIdx = 0
            while vIdx < heldVideo.count || aIdx < heldAudio.count {
                let tV = vIdx < heldVideo.count ? heldVideo[vIdx].dts - base : Int64.max
                let tA = aIdx < heldAudio.count ? heldAudio[aIdx].pts - base : Int64.max
                let t = min(tV, tA)
                let end = t + bucket

                if vIdx < heldVideo.count {
                    var off = pos
                    var cnt = 0
                    while vIdx < heldVideo.count, heldVideo[vIdx].dts - base < end {
                        let s = heldVideo[vIdx]
                        if cnt == 0 { off = pos }
                        vSizes.append(s.data.count)
                        vDurs.append(durs[vIdx])
                        vSync.append(isSyncSample(s.data))
                        vOffsets.append(Int(s.pts - s.dts))
                        fh.write(s.data)
                        pos += s.data.count
                        cnt += 1
                        vIdx += 1
                    }
                    if cnt > 0 {
                        vChunkOffsets.append(off)
                        vChunkCounts.append(cnt)
                        videoCount += cnt
                    }
                }

                if aIdx < heldAudio.count {
                    var off = pos
                    var cnt = 0
                    while aIdx < heldAudio.count, heldAudio[aIdx].pts - base < end {
                        let a = heldAudio[aIdx]
                        if cnt == 0 { off = pos }
                        aSizes.append(a.data.count)
                        fh.write(a.data)
                        pos += a.data.count
                        cnt += 1
                        aIdx += 1
                    }
                    if cnt > 0 {
                        aChunkOffsets.append(off)
                        aChunkCounts.append(cnt)
                    }
                }
            }
            heldVideo.removeAll(keepingCapacity: true)
            heldAudio.removeAll(keepingCapacity: true)
        }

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
            if base < 0 { base = 0 }

            // 上一片这时才能确定最后一帧的时长（用本片首帧的 dts 算），落盘后腾出内存
            flush(nextFirstDts: r.video.first?.dts)

            for s in r.video {
                var x = s
                if x.dts <= lastDts { x.dts = lastDts + 1 }
                if x.dts < base { x.dts = base }
                // pts 只用来算 pts−dts 偏移，不参与 dts 单调化，避免把 B 帧的顺序信息弄乱
                if x.pts < x.dts { x.pts = x.dts }
                lastDts = x.dts
                heldVideo.append((data: x.data, pts: x.pts, dts: x.dts))
            }
            for a in r.audio { heldAudio.append(a) }

            onProgress(Double(idx + 1) / Double(max(1, segments.count)))
            onNote(String(format: "  封装 %d/%d：已写 %d 帧，累计 %.1f 秒",
                          idx + 1, segments.count, videoCount, Date().timeIntervalSince(t0)))
        }
        flush(nextFirstDts: nil)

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

        let moov = makeMoov(vSizes: vSizes, vDurs: vDurs, vSync: vSync, vOffsets: vOffsets,
                            vChunkOffsets: vChunkOffsets, vChunkCounts: vChunkCounts,
                            aSizes: aSizes, aChunkOffsets: aChunkOffsets, aChunkCounts: aChunkCounts,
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
        let keys = vSync.filter { $0 }.count
        let bCount = vOffsets.filter { $0 != 0 }.count
        let maxOff = vOffsets.max() ?? 0
        onNote("封装完成：\(videoCount) 帧视频 / \(aSizes.count) 帧音频（\(size / 1024) KB）"
            + " · 视频 \(vChunkOffsets.count) 块 / 音频 \(aChunkOffsets.count) 块 · 关键帧 \(keys)"
            + " · 重排序帧 \(bCount)（最大偏移 \(maxOff) tick" + (bCount > 0 ? "，已写 ctts" : "，无 ctts") + "）")
    }

    // MARK: 盒子

    private static func makeFtyp() -> Data {
        var p = tag("isom")
        p.append(be32(512))
        p.append(tag("isomiso2avc1mp41"))
        return box("ftyp", p)
    }

    private static func makeMoov(vSizes: [Int], vDurs: [Int], vSync: [Bool], vOffsets: [Int],
                                vChunkOffsets: [Int], vChunkCounts: [Int],
                                aSizes: [Int], aChunkOffsets: [Int], aChunkCounts: [Int],
                                sps: Data, pps: Data, width: Int, height: Int,
                                audioRate: Int, audioChannels: Int,
                                audioObjectType: Int, srIdx: Int) -> Data {
        let vts = 90000
        let vDurTotal = vDurs.reduce(0, +)
        let aDurTotal = aSizes.count * 1024
        func msOf(_ v: Int, _ ts: Int) -> Int { ts > 0 ? v * 1000 / ts : 0 }
        let movieDur = max(msOf(vDurTotal, vts), msOf(aDurTotal, audioRate))

        var tracks = makeVideoTrak(vSizes: vSizes, vDurs: vDurs, vSync: vSync, vOffsets: vOffsets,
                                   vChunkOffsets: vChunkOffsets, vChunkCounts: vChunkCounts,
                                   vDurTotal: vDurTotal,
                                   sps: sps, pps: pps, width: width, height: height,
                                   movieDur: movieDur)
        if !aSizes.isEmpty {
            tracks.append(makeAudioTrak(aSizes: aSizes, aChunkOffsets: aChunkOffsets,
                                        aChunkCounts: aChunkCounts,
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

    private static func makeVideoTrak(vSizes: [Int], vDurs: [Int], vSync: [Bool], vOffsets: [Int],
                                      vChunkOffsets: [Int], vChunkCounts: [Int],
                                      vDurTotal: Int,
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

        // v245：ctts —— 每帧「显示时间 − 解码时间」的偏移表。
        // 有 B 帧的流必须写这张表，否则播放器只能按解码顺序显示，画面来回跳帧（闪烁、顿挫、seek 偏帧）。
        // 写成 RLE（相邻相同偏移合并），没有 B 帧（偏移全 0）就整个盒子省略，文件保持最简。
        var cttsBox = Data()
        if vOffsets.count == vSizes.count, vOffsets.count > 0 {
            var cRuns: [(count: Int, off: Int)] = []
            var minOff = Int.max, maxOff = Int.min
            for o in vOffsets {
                if o < minOff { minOff = o }
                if o > maxOff { maxOff = o }
                if let last = cRuns.last, last.off == o {
                    cRuns[cRuns.count - 1].count += 1
                } else {
                    cRuns.append((1, o))
                }
            }
            if maxOff != minOff || maxOff != 0 {
                let ver: UInt8 = minOff < 0 ? 1 : 0
                var p = be32(cRuns.count)
                for r in cRuns {
                    p.append(be32(r.count))
                    p.append(be32(r.off))   // ver1 时是 signed，be32 的移位写法对负数同样正确
                }
                cttsBox = fullBox("ctts", ver, 0, p)
            }
        }

        // chunk 表：每个 chunk 装 0.5~1 秒的样本（v241），不再是 1 帧 1 块
        let stsc = makeStsc(vChunkCounts)
        var stsz = be32(0) + be32(vSizes.count)
        for s in vSizes { stsz.append(be32(s)) }
        let stszBox = fullBox("stsz", 0, 0, stsz)
        var stcoPayload = be32(vChunkOffsets.count)
        for o in vChunkOffsets { stcoPayload.append(be32(o)) }
        let stco = fullBox("stco", 0, 0, stcoPayload)

        // 关键帧表：所有含 IDR 的样本（v241：以前带 SEI 的 IDR 会漏，只剩 1 条）
        var stssPayload = Data()
        let keys = vSync.enumerated().filter { $0.element }.map { $0.offset }
        let syncList = keys.isEmpty ? [0] : keys
        stssPayload.append(be32(syncList.count))
        for i in syncList { stssPayload.append(be32(i + 1)) }
        let stss = (syncList.count < vSizes.count) ? fullBox("stss", 0, 0, stssPayload) : Data()

        let stbl = box("stbl", stsd + stts + cttsBox + stss + stsc + stszBox + stco)
        let minf = box("minf", vmhd + dinf + stbl)
        let mdia = box("mdia", mdhd + hdlr + minf)
        return box("trak", tkhd + mdia)
    }

    private static func makeAudioTrak(aSizes: [Int], aChunkOffsets: [Int], aChunkCounts: [Int],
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

        // 采样率做时基时，一帧 1024 采样 = 1024 tick，恒定条目本身是精确的
        let stts = fullBox("stts", 0, 0, be32(1) + be32(aSizes.count) + be32(1024))
        let stsc = makeStsc(aChunkCounts)
        var stsz = be32(0) + be32(aSizes.count)
        for s in aSizes { stsz.append(be32(s)) }
        var stcoPayload = be32(aChunkOffsets.count)
        for o in aChunkOffsets { stcoPayload.append(be32(o)) }
        let stco = fullBox("stco", 0, 0, stcoPayload)

        let stbl = box("stbl", stsd + stts + stsc + fullBox("stsz", 0, 0, stsz) + stco)
        let minf = box("minf", smhd + dinf + stbl)
        let mdia = box("mdia", mdhd + hdlr + minf)
        return box("trak", tkhd + mdia)
    }
}
