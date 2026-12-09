import Foundation
import AVFoundation
import CoreMedia

// MARK: - MPEG-TS → mp4（iOS 没有 TS 解复用器，只能自己拆）

enum TSMuxError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let s): return s
        }
    }
}

struct TSSample {
    var data: Data
    var pts: Int64      // 90kHz
    var dts: Int64      // 90kHz
}

struct TSDemuxResult {
    var video: [TSSample] = []
    var audio: [TSSample] = []
    var sps: Data?
    var pps: Data?
    var audioSampleRate = 0
    var audioChannels = 0
    var audioObjectType = 2
    var headHex = ""
}

// MARK: 解复用

enum TSDemuxer {
    static let aacRates = [96000, 88200, 64000, 48000, 44100, 32000,
                           24000, 22050, 16000, 12000, 11025, 8000, 7350]

    static func demux(url: URL) throws -> TSDemuxResult {
        let raw = try Data(contentsOf: url)
        var st = State()
        st.result.headHex = raw.prefix(8).map { String(format: "%02x", $0) }.joined()
        guard raw.count >= 376 else {
            throw TSMuxError.message("分片太小（\(raw.count) 字节，头 \(st.result.headHex)）")
        }
        let bytes = [UInt8](raw)
        guard bytes[0] == 0x47, bytes[188] == 0x47 else {
            throw TSMuxError.message("分片不是 MPEG-TS（头 \(st.result.headHex)），多半没解密")
        }

        var i = 0
        let n = bytes.count
        while i + 188 <= n {
            if bytes[i] != 0x47 { i += 1; continue }
            let b1 = bytes[i + 1], b2 = bytes[i + 2], b3 = bytes[i + 3]
            let pusi = (b1 & 0x40) != 0
            let pid = (Int(b1 & 0x1F) << 8) | Int(b2)
            let afc = Int((b3 >> 4) & 0x03)
            var payloadStart = i + 4
            if afc == 2 || afc == 3 {
                payloadStart = i + 5 + Int(bytes[i + 4])
            }
            if (afc == 1 || afc == 3), payloadStart < i + 188 {
                st.feed(pid: pid, pusi: pusi, payload: Array(bytes[payloadStart..<(i + 188)]))
            }
            i += 188
        }
        st.flushAll()

        guard !st.result.video.isEmpty else {
            throw TSMuxError.message("TS 里没解出视频帧（头 \(st.result.headHex)）")
        }
        return st.result
    }

    struct State {
        var pmtPID = -1
        var videoPID = -1
        var audioPID = -1
        var buffers: [Int: [UInt8]] = [:]
        var result = TSDemuxResult()

        mutating func feed(pid: Int, pusi: Bool, payload: [UInt8]) {
            if pid == 0 {
                if pusi { parsePAT(payload) }
                return
            }
            if pmtPID >= 0, pid == pmtPID {
                if pusi { parsePMT(payload) }
                return
            }
            guard pid == videoPID || pid == audioPID else { return }
            if pusi {
                if let buf = buffers[pid], !buf.isEmpty { finishPES(pid: pid, bytes: buf) }
                buffers[pid] = payload
            } else {
                buffers[pid, default: []].append(contentsOf: payload)
            }
        }

        mutating func flushAll() {
            let snapshot = buffers
            for (pid, buf) in snapshot where !buf.isEmpty {
                finishPES(pid: pid, bytes: buf)
            }
            buffers.removeAll()
        }

        mutating func parsePAT(_ p: [UInt8]) {
            guard p.count > 8 else { return }
            let off = 1 + Int(p[0])
            guard off + 8 <= p.count, p[off] == 0x00 else { return }
            let sectionLen = (Int(p[off + 1] & 0x0F) << 8) | Int(p[off + 2])
            var q = off + 8
            let end = min(p.count, off + 3 + sectionLen - 4)
            while q + 4 <= end {
                let prog = (Int(p[q]) << 8) | Int(p[q + 1])
                let pid = (Int(p[q + 2] & 0x1F) << 8) | Int(p[q + 3])
                if prog != 0 {
                    pmtPID = pid
                    return
                }
                q += 4
            }
        }

        mutating func parsePMT(_ p: [UInt8]) {
            guard p.count > 14 else { return }
            let off = 1 + Int(p[0])
            guard off + 12 <= p.count, p[off] == 0x02 else { return }
            let sectionLen = (Int(p[off + 1] & 0x0F) << 8) | Int(p[off + 2])
            let infoLen = (Int(p[off + 10] & 0x0F) << 8) | Int(p[off + 11])
            var q = off + 12 + infoLen
            let end = min(p.count, off + 3 + sectionLen - 4)
            while q + 5 <= end {
                let stype = p[q]
                let esPID = (Int(p[q + 1] & 0x1F) << 8) | Int(p[q + 2])
                let esInfo = (Int(p[q + 3] & 0x0F) << 8) | Int(p[q + 4])
                if stype == 0x1B || stype == 0x24 {
                    videoPID = esPID
                } else if stype == 0x0F || stype == 0x11 {
                    audioPID = esPID
                }
                q += 5 + esInfo
            }
        }

        mutating func finishPES(pid: Int, bytes: [UInt8]) {
            guard bytes.count >= 9, bytes[0] == 0, bytes[1] == 0, bytes[2] == 1 else { return }
            let flags = bytes[7]
            let hdrLen = Int(bytes[8])
            var pts: Int64 = 0
            var dts: Int64 = 0
            if (flags & 0x80) != 0, bytes.count >= 14 {
                pts = TSDemuxer.readTS(bytes, 9)
            }
            if (flags & 0xC0) == 0xC0, bytes.count >= 19 {
                dts = TSDemuxer.readTS(bytes, 14)
            } else {
                dts = pts
            }
            let start = 9 + hdrLen
            guard start < bytes.count else { return }
            let es = Array(bytes[start...])
            if pid == videoPID {
                handleVideo(es, pts: pts, dts: dts)
            } else {
                handleAudio(es, pts: pts)
            }
        }

        mutating func handleVideo(_ es: [UInt8], pts: Int64, dts: Int64) {
            var starts: [Int] = []
            var i = 0
            while i + 3 <= es.count {
                if es[i] == 0, es[i + 1] == 0, es[i + 2] == 1 {
                    starts.append(i + 3)
                    i += 3
                } else {
                    i += 1
                }
            }
            guard !starts.isEmpty else { return }

            var out = Data()
            var hasVCL = false
            for (k, s) in starts.enumerated() {
                let endIdx = k + 1 < starts.count ? starts[k + 1] - 3 : es.count
                guard s < endIdx else { continue }
                var nal = Array(es[s..<endIdx])
                while let last = nal.last, last == 0 { nal.removeLast() }
                guard let first = nal.first else { continue }
                let t = first & 0x1F
                if t == 7, result.sps == nil { result.sps = Data(nal) }
                if t == 8, result.pps == nil { result.pps = Data(nal) }
                if t == 9 || t == 7 || t == 8 { continue }
                if t >= 1 && t <= 5 { hasVCL = true }
                let cnt = nal.count
                out.append(UInt8((cnt >> 24) & 0xFF))
                out.append(UInt8((cnt >> 16) & 0xFF))
                out.append(UInt8((cnt >> 8) & 0xFF))
                out.append(UInt8(cnt & 0xFF))
                out.append(contentsOf: nal)
            }
            guard hasVCL, !out.isEmpty else { return }
            result.video.append(TSSample(data: out, pts: pts, dts: dts))
        }

        mutating func handleAudio(_ es: [UInt8], pts: Int64) {
            var i = 0
            var frameIdx: Int64 = 0
            while i + 7 <= es.count {
                guard es[i] == 0xFF, (es[i + 1] & 0xF6) == 0xF0 else { i += 1; continue }
                let profile = Int(es[i + 2] >> 6) + 1
                let srIdx = Int((es[i + 2] >> 2) & 0x0F)
                let ch = (Int(es[i + 2] & 0x01) << 2) | Int(es[i + 3] >> 6)
                let len = (Int(es[i + 3] & 0x03) << 11) | (Int(es[i + 4]) << 3) | Int(es[i + 5] >> 5)
                let hdr = (es[i + 1] & 0x01) == 1 ? 7 : 9
                guard len > hdr, i + len <= es.count, srIdx < TSDemuxer.aacRates.count else { break }
                let rate = TSDemuxer.aacRates[srIdx]
                if result.audioSampleRate == 0 {
                    result.audioSampleRate = rate
                    result.audioChannels = max(1, ch)
                    result.audioObjectType = profile
                }
                let frame = Data(es[(i + hdr)..<(i + len)])
                let per = Int64(1024) * 90000 / Int64(rate)
                result.audio.append(TSSample(data: frame, pts: pts + frameIdx * per, dts: pts))
                frameIdx += 1
                i += len
            }
        }
    }

    static func readTS(_ b: [UInt8], _ o: Int) -> Int64 {
        let v = (Int64(b[o] & 0x0E) << 29)
            | (Int64(b[o + 1]) << 22)
            | (Int64(b[o + 2] & 0xFE) << 14)
            | (Int64(b[o + 3]) << 7)
            | (Int64(b[o + 4] >> 1))
        return v
    }
}

// MARK: 封装

enum TSMuxer {
    /// 把一串解密后的 .ts 分片按顺序解出 H.264/AAC，直接写成一个 mp4。
    /// iOS 的 AVFoundation 读不了 TS 容器（探出来 0 条轨道），只能自己拆 PES 再封。
    static func convert(segments: [URL], to out: URL,
                        onProgress: @escaping (Double) -> Void,
                        onNote: @escaping (String) -> Void) async throws {
        do {
            try await run(segments: segments, to: out, passthrough: true,
                          onProgress: onProgress, onNote: onNote)
            return
        } catch {
            if Task.isCancelled { throw error }
            onNote("直通封装失败：\(error)")
            onNote("改为重编码（VideoToolbox）再试一次…")
            try await run(segments: segments, to: out, passthrough: false,
                          onProgress: onProgress, onNote: onNote)
        }
    }

    static func run(segments: [URL], to out: URL, passthrough: Bool,
                    onProgress: @escaping (Double) -> Void,
                    onNote: @escaping (String) -> Void) async throws {
        try? FileManager.default.removeItem(at: out)
        var writer: AVAssetWriter?
        var vIn: AVAssetWriterInput?
        var aIn: AVAssetWriterInput?
        var vDesc: CMVideoFormatDescription?
        var aDesc: CMAudioFormatDescription?
        var base: Int64 = -1
        var pending: TSSample?
        var lastDuration: Int64 = 3000
        var totalVideo = 0
        var audioRate = 0
        var audioNext: Int64 = 0
        let t0 = Date()

        for (idx, seg) in segments.enumerated() {
            if Task.isCancelled { throw TSMuxError.message("已取消") }
            let r = try TSDemuxer.demux(url: seg)

            if writer == nil {
                guard let sps = r.sps, let pps = r.pps else {
                    throw TSMuxError.message("TS 里没有 SPS/PPS，建不了视频轨（头 \(r.headHex)）")
                }
                vDesc = try makeVideoDesc(sps, pps)
                if r.audioSampleRate > 0 {
                    audioRate = r.audioSampleRate
                    aDesc = makeAudioDesc(rate: r.audioSampleRate,
                                          channels: r.audioChannels,
                                          objectType: r.audioObjectType)
                }
                let w = try AVAssetWriter(outputURL: out, fileType: .mp4)
                if let vDesc {
                    var vs: [String: Any]? = nil
                    if !passthrough {
                        let dims = CMVideoFormatDescriptionGetDimensions(vDesc)
                        vs = [
                            AVVideoCodecKey: AVVideoCodecType.h264,
                            AVVideoWidthKey: Int(dims.width),
                            AVVideoHeightKey: Int(dims.height),
                            AVVideoCompressionPropertiesKey: [
                                AVVideoAverageBitRateKey: 8_000_000,
                                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                                AVVideoMaxKeyFrameIntervalKey: 60
                            ]
                        ]
                    }
                    let vi = AVAssetWriterInput(mediaType: .video, outputSettings: vs, sourceFormatHint: vDesc)
                    vi.expectsMediaDataInRealTime = false
                    if w.canAdd(vi) { w.add(vi); vIn = vi }
                }
                if let aDesc {
                    var asettings: [String: Any]? = nil
                    if !passthrough {
                        asettings = [
                            AVFormatIDKey: kAudioFormatMPEG4AAC,
                            AVSampleRateKey: Double(max(8000, r.audioSampleRate)),
                            AVNumberOfChannelsKey: max(1, r.audioChannels),
                            AVEncoderBitRateKey: 128_000
                        ]
                    }
                    let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: asettings, sourceFormatHint: aDesc)
                    ai.expectsMediaDataInRealTime = false
                    if w.canAdd(ai) { w.add(ai); aIn = ai }
                }
                guard vIn != nil else { throw TSMuxError.message("mp4 不接受 H.264 轨道") }
                w.startWriting()
                w.startSession(atSourceTime: .zero)
                writer = w
                onNote("自建封装（\(passthrough ? "直通" : "重编码")）：H.264 轨已建，AAC \(aDesc == nil ? "无" : "已建轨")"
                       + "，状态 \(w.status.rawValue)，视频忙 \(vIn?.isReadyForMoreMediaData == true ? "否" : "是")")
            }
            guard let writer else { throw TSMuxError.message("写入器没准备好") }

            if base < 0, let f = r.video.first { base = f.dts }
            if base < 0 { base = 0 }

            for var s in r.video {
                if let p = pending {
                    // 分片段落边界偶尔回跳，时间戳必须单调，否则写入器会拒收并卡住
                    if s.dts <= p.dts { s.dts = p.dts + 1 }
                    let dur = max(1, s.dts - p.dts)
                    lastDuration = dur
                    if totalVideo < 3 {
                        onNote("  试写帧 \(totalVideo + 1)：pts \(p.pts - base) dts \(p.dts - base) dur \(dur) 字节 \(p.data.count)")
                    }
                    try await appendVideo(vIn, writer: writer, desc: vDesc!, sample: p, dur: dur, base: base)
                    totalVideo += 1
                }
                pending = s
            }
            for var s in r.audio {
                // 音频时间轴兜底：分片 PES 的 pts 偶尔回跳，写进 writer 会报错
                if s.pts < audioNext {
                    s.pts = audioNext
                    s.dts = audioNext
                }
                if audioRate > 0 {
                    audioNext = s.pts + Int64(1024) * 90000 / Int64(audioRate)
                }
                try await appendAudio(aIn, writer: writer, desc: aDesc, sample: s, base: base, rate: audioRate)
            }
            onProgress(Double(idx + 1) / Double(max(1, segments.count)))
            onNote(String(format: "  封装 %d/%d：已写 %d 帧，累计 %.1f 秒",
                          idx + 1, segments.count, totalVideo, Date().timeIntervalSince(t0)))
        }

        if let p = pending {
            guard let w = writer else { throw TSMuxError.message("写入器没准备好") }
            try await appendVideo(vIn, writer: w, desc: vDesc!, sample: p,
                                  dur: max(1, lastDuration), base: base)
            totalVideo += 1
        }
        guard totalVideo > 0 else { throw TSMuxError.message("没写出任何视频帧") }

        vIn?.markAsFinished()
        aIn?.markAsFinished()
        if let writer {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                writer.finishWriting { c.resume() }
            }
            guard writer.status == .completed else {
                throw TSMuxError.message("写 mp4 失败：\(writer.error?.localizedDescription ?? "未知原因")")
            }
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: out.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        guard size > 1024 else { throw TSMuxError.message("mp4 是空的") }
        onNote("封装完成：\(totalVideo) 帧视频（\(size / 1024) KB）")
    }

    /// 等写入队列腾出位置。带超时：AVFoundation 偶尔会一直不给 isReadyForMoreMediaData，
    /// 没有闸门的话循环会静默卡死，用户看到的只是「不动了」。
    static func waitReady(_ input: AVAssetWriterInput, writer: AVAssetWriter, what: String) async throws {
        var spins = 0
        while !input.isReadyForMoreMediaData {
            switch writer.status {
            case .failed:
                throw TSMuxError.message("\(what)写入器失败：\(writer.error?.localizedDescription ?? "未知")")
            case .completed, .cancelled:
                throw TSMuxError.message("\(what)写入器已结束（\(writer.status.rawValue)）")
            default:
                break
            }
            if Task.isCancelled { throw TSMuxError.message("已取消") }
            try await Task.sleep(nanoseconds: 5_000_000)
            spins += 1
            if spins > 3000 {
                throw TSMuxError.message("\(what)写入队列 15 秒没有就绪（卡住了）")
            }
        }
    }

    static func appendVideo(_ input: AVAssetWriterInput?, writer: AVAssetWriter,
                            desc: CMVideoFormatDescription, sample: TSSample,
                            dur: Int64, base: Int64) async throws {
        guard let input else { return }
        try await waitReady(input, writer: writer, what: "视频")
        let pts = CMTime(value: sample.pts - base, timescale: 90000)
        let dts = CMTime(value: sample.dts - base, timescale: 90000)
        guard let sb = makeSample(data: sample.data, desc: desc, pts: pts, dts: dts,
                                  dur: CMTime(value: dur, timescale: 90000)) else {
            throw TSMuxError.message("视频样本建不出来")
        }
        if !input.append(sb) {
            throw TSMuxError.message("写视频样本失败：\(writer.error?.localizedDescription ?? "未知")")
        }
    }

    static func appendAudio(_ input: AVAssetWriterInput?, writer: AVAssetWriter,
                            desc: CMAudioFormatDescription?, sample: TSSample,
                            base: Int64, rate: Int) async throws {
        guard let input, let desc else { return }
        try await waitReady(input, writer: writer, what: "音频")
        let pts = CMTime(value: max(0, sample.pts - base), timescale: 90000)
        guard let sb = makeSample(data: sample.data, desc: desc, pts: pts, dts: pts,
                                  dur: CMTime(value: 1024, timescale: CMTimeScale(max(8000, rate)))) else {
            throw TSMuxError.message("音频样本建不出来")
        }
        if !input.append(sb) {
            throw TSMuxError.message("写音频样本失败：\(writer.error?.localizedDescription ?? "未知")")
        }
    }

    static func makeSample(data: Data, desc: CMFormatDescription,
                           pts: CMTime, dts: CMTime, dur: CMTime) -> CMSampleBuffer? {
        var bb: CMBlockBuffer?
        let s1 = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                                                    memoryBlock: nil,
                                                    blockLength: data.count,
                                                    blockAllocator: kCFAllocatorDefault,
                                                    customBlockSource: nil,
                                                    offsetToData: 0,
                                                    dataLength: data.count,
                                                    flags: 0,
                                                    blockBufferOut: &bb)
        guard s1 == kCMBlockBufferNoErr, let bb else { return nil }
        let s2 = data.withUnsafeBytes { p -> OSStatus in
            guard let base = p.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: bb,
                                                 offsetIntoDestination: 0, dataLength: data.count)
        }
        guard s2 == kCMBlockBufferNoErr else { return nil }
        var timing = CMSampleTimingInfo(duration: dur, presentationTimeStamp: pts, decodeTimeStamp: dts)
        var size = data.count
        var sb: CMSampleBuffer?
        let s3 = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault,
                                           dataBuffer: bb,
                                           formatDescription: desc,
                                           sampleCount: 1,
                                           sampleTimingEntryCount: 1,
                                           sampleTimingArray: &timing,
                                           sampleSizeEntryCount: 1,
                                           sampleSizeArray: &size,
                                           sampleBufferOut: &sb)
        guard s3 == noErr else { return nil }
        return sb
    }

    static func makeVideoDesc(_ sps: Data, _ pps: Data) throws -> CMVideoFormatDescription {
        var desc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { sp -> OSStatus in
            pps.withUnsafeBytes { pp -> OSStatus in
                var ptrs: [UnsafePointer<UInt8>] = [
                    sp.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    pp.baseAddress!.assumingMemoryBound(to: UInt8.self)
                ]
                var sizes = [sps.count, pps.count]
                return ptrs.withUnsafeBufferPointer { pb -> OSStatus in
                    sizes.withUnsafeBufferPointer { sb -> OSStatus in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: pb.baseAddress!,
                            parameterSetSizes: sb.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &desc)
                    }
                }
            }
        }
        guard status == noErr, let desc else {
            throw TSMuxError.message("建 H.264 格式描述失败（\(status)）")
        }
        return desc
    }

    static func makeAudioDesc(rate: Int, channels: Int, objectType: Int) -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(rate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(max(1, channels)),
            mBitsPerChannel: 0,
            mReserved: 0)
        var srIdx: UInt8 = 4
        for (i, v) in TSDemuxer.aacRates.enumerated() where v == rate { srIdx = UInt8(i) }
        let obj = UInt8(max(1, min(4, objectType)))
        var asc = Data()
        asc.append((obj << 3) | (srIdx >> 1))
        asc.append(((srIdx & 0x01) << 7) | UInt8(min(7, max(1, channels)) << 3))
        var desc: CMAudioFormatDescription?
        let status = asc.withUnsafeBytes { p -> OSStatus in
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                           asbd: &asbd,
                                           layoutSize: 0, layout: nil,
                                           magicCookieSize: asc.count,
                                           magicCookie: p.baseAddress,
                                           extensions: nil,
                                           formatDescriptionOut: &desc)
        }
        return status == noErr ? desc : nil
    }
}
