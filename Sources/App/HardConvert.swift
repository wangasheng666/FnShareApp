import Foundation
import AVFoundation
import AudioToolbox
import CoreMedia

// MARK: - 格式转换（无损转封装：把视频塞进系统能硬解的 mp4）
//
// 目标跟「能流畅硬解的那个 mp4」对齐：
//  - 视频码流原样搬运（不解码不重编码）→ 4K 还是 4K、画质一点不掉
//  - 音轨：AAC 原样搬；AC3/EAC3/DTS/MP3 等系统硬解吃不了的，转成 AAC 192k
//  - 容器用 AVAssetWriter 写 mp4 + shouldOptimizeForNetworkUse（moov 在头，边下边播）
//  - 索引（stss/stco/stsc）由系统写，天然完整，拖动和截图都能命中真实关键帧
//
// 输入容器：mp4 / mov / m4v / 3gp 走 AVFoundation；ts / m2ts 走自家的 MP4Writer。
// mkv / avi / webm 这类 iOS 没有解复用的容器，这一版直接报不支持，不再假装成功。
//
// 编码信息一律从「读出来的第一个样本」里取（CMSampleBufferGetFormatDescription），
// 不走 AVAssetTrack.formatDescriptions 的 CF 强转（那样会编译报错）。

enum HardConvertError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let s) = self { return s }
        return nil
    }
}

enum HardConvert {

    /// 这一版能处理的输入容器
    static let containers: Set<String> = ["mp4", "mov", "m4v", "3gp", "ts", "m2ts", "mts"]

    /// 系统（AVPlayer / VideoToolbox）能硬解的视频编码
    static let hardCodecs: Set<String> = ["avc1", "hvc1", "hev1"]

    static func canHandle(_ name: String) -> Bool {
        containers.contains((name as NSString).pathExtension.lowercased())
    }

    /// 参考视频那套参数：H.264/HEVC 8/10bit + AAC，mp4 容器，moov 前置
    static func convert(local src: URL, to dest: URL,
                        note: @escaping (String) -> Void,
                        progress: @escaping (Double) -> Void) async throws {
        try? FileManager.default.removeItem(at: dest)
        let ext = src.pathExtension.lowercased()
        if ext == "ts" || ext == "m2ts" || ext == "mts" {
            note("源是 TS 分片，走自写封装（H.264/AAC 直通，索引写全）")
            try await MP4Writer.write(segments: [src], to: dest, onProgress: progress, onNote: note)
            return
        }
        guard containers.contains(ext) else {
            throw HardConvertError.message("暂不支持 .\(ext)：iOS 无法解复用这个容器（这一版只做 mp4/mov/m4v/ts）")
        }
        try await Task.detached(priority: .userInitiated) {
            try remux(src: src, to: dest, note: note, progress: progress)
        }.value
    }

    /// 把任意能解的视频重编码成「到处都能硬解」的 H.264 8bit mp4（4K 还是 4K，分辨率不降）
    ///
    /// 为什么要重编码：HEVC 10bit 在 App 的 VLC 内核里基本只能软解（4K 软解就卡）。
    /// H.264 8bit 是 VideoToolbox 最稳的路径，跟参考视频一模一样。
    /// 编码走系统 VideoToolbox 硬件编码（很快），并且关掉 B 帧重排（AVVideoAllowFrameReorderingKey=false），
    /// 出来的片子时间轴天然单调、任何播放器都不会因为「缺 ctts」再抖一次。
    static func reencodeH264(local src: URL, to dest: URL,
                             note: @escaping (String) -> Void,
                             progress: @escaping (Double) -> Void) async throws {
        try? FileManager.default.removeItem(at: dest)
        let ext = src.pathExtension.lowercased()
        guard containers.contains(ext) else {
            throw HardConvertError.message("暂不支持 .\(ext)：iOS 无法解复用这个容器")
        }
        try await Task.detached(priority: .userInitiated) {
            try reencode(src: src, to: dest, note: note, progress: progress)
        }.value
    }

    // MARK: hev1 → hvc1（苹果只认 hvc1）
    //
    // 实测：4K WEB-DL 的 HEVC 10bit 文件，stsd 里写的是 hev1（参数集允许带内），
    // AVFoundation 打开直接报 -11833「无法解码」，我们连一帧都读不出来。
    // 这类文件的 hvcC 里其实已经完整带了 VPS/SPS/PPS（array 32/33/34），
    // 所以只要把 stsd 的 4 字节 fourcc 从 hev1 改成 hvc1 就能被系统接受 ——
    // 别的字节一个不动、不解码不重封装，改的是本地临时副本（NAS 原件不碰）。

    private static func fixHev1(_ url: URL, note: @escaping (String) -> Void) {
        guard let fh = try? FileHandle(forUpdating: url) else { return }
        defer { try? fh.close() }

        func u32(_ d: Data, _ o: Int) -> Int {
            guard o >= 0, o + 4 <= d.count else { return 0 }
            return (Int(d[o]) << 24) | (Int(d[o + 1]) << 16) | (Int(d[o + 2]) << 8) | Int(d[o + 3])
        }
        func tag4(_ d: Data, _ o: Int) -> String {
            guard o >= 0, o + 4 <= d.count else { return "" }
            return String(data: d[o..<(o + 4)], encoding: .ascii) ?? ""
        }

        // 1. 顶层扫 box，找 moov（这个文件 moov 在尾部，不能只读文件头）
        let total: UInt64 = (try? fh.seekToEnd()) ?? 0
        var pos: UInt64 = 0
        var moovOff: UInt64 = UInt64.max
        var moovSize = 0
        while pos + 8 <= total {
            try? fh.seek(toOffset: pos)
            guard let hdr = try? fh.read(upToCount: 16), hdr.count >= 8 else { break }
            var size = u32(hdr, 0)
            let t = tag4(hdr, 4)
            if size == 1, hdr.count >= 16 {
                var s: Int = 0
                for i in 8..<16 { s = (s << 8) | Int(hdr[i]) }
                size = s
            }
            if size < 8 { break }
            if t == "moov" { moovOff = pos; moovSize = size; break }
            pos += UInt64(size)
        }
        guard moovOff != UInt64.max, moovSize > 8 else { return }
        try? fh.seek(toOffset: moovOff)
        guard let moov = try? fh.read(upToCount: moovSize), moov.count > 8 else { return }

        // 2. 在 moov 里逐层找 stsd 的样本描述 fourcc
        func walk(_ d: Data, _ start: Int, _ end: Int, _ depth: Int) -> Int? {
            guard depth < 8 else { return nil }
            var o = start
            while o + 8 <= end {
                let sz = u32(d, o)
                guard sz >= 8, o + sz <= end else { return nil }
                let t = tag4(d, o + 4)
                if t == "stsd" {
                    var e = o + 16          // 跳过 version/flags(4) + entry_count(4)
                    while e + 8 <= o + sz {
                        let esz = u32(d, e)
                        guard esz >= 8, e + esz <= o + sz else { break }
                        let cc = tag4(d, e + 4)
                        if cc == "hev1" || cc == "hev2" { return e + 4 }
                        e += esz
                    }
                    return nil
                }
                if t == "trak" || t == "mdia" || t == "minf" || t == "stbl" {
                    if let r = walk(d, o + 8, o + sz, depth + 1) { return r }
                }
                o += sz
            }
            return nil
        }
        guard let rel = walk(moov, 8, moov.count, 0) else { return }

        // 3. 只改这 4 个字节
        try? fh.seek(toOffset: moovOff + UInt64(rel))
        try? fh.write(Data("hvc1".utf8))
        note("hev1 → hvc1：把 stsd 的 4 字节标签改成了 hvc1（苹果只认 hvc1，之前 -11833「无法解码」就是它）")
    }

    // MARK: 内部

    /// 在后台线程跑：读出压缩样本，原样写进新的 mp4
    private static func remux(src: URL, to dest: URL,
                              note: @escaping (String) -> Void,
                              progress: @escaping (Double) -> Void) throws {
        fixHev1(src, note: note)
        let asset = AVURLAsset(url: src, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let v = asset.tracks(withMediaType: .video).first else {
            throw HardConvertError.message("这个文件里没有视频轨")
        }

        // 1. 先把视频第一帧样本读出来，从它身上拿真正的编码信息
        let vReader = try AVAssetReader(asset: asset)
        let vOut = AVAssetReaderTrackOutput(track: v, outputSettings: nil)
        vOut.alwaysCopiesSampleData = false
        vReader.add(vOut)
        guard vReader.startReading() else {
            throw HardConvertError.message("读不了源文件：\(vReader.error?.localizedDescription ?? "未知")")
        }
        guard let vFirst = vOut.copyNextSampleBuffer(),
              let vDesc = CMSampleBufferGetFormatDescription(vFirst) else {
            throw HardConvertError.message("这个文件里读不到视频数据")
        }
        let vCode = fourCC(CMFormatDescriptionGetMediaSubType(vDesc))
        guard hardCodecs.contains(vCode) else {
            throw HardConvertError.message("视频编码是 \(vCode)，系统硬解不了；转封装不管用，只能重编码（画质会变），没做")
        }
        let dur = max(0.1, CMTimeGetSeconds(asset.duration))
        let size = v.naturalSize
        note(String(format: "源：%d×%d · %@ · %.3f fps · %.1f 秒", Int(size.width), Int(size.height),
                    vCode, v.nominalFrameRate, dur))

        // 2. 建输出：视频压缩样本直通
        let writer = try AVAssetWriter(outputURL: dest, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true      // moov 前置：打开秒开、能边下边播
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: vDesc)
        vIn.expectsMediaDataInRealTime = false
        vIn.transform = v.preferredTransform           // 手机竖拍的旋转要跟着搬过去
        guard writer.canAdd(vIn) else {
            throw HardConvertError.message("系统不接受 \(vCode) 写进 mp4（可能不是它支持的档次）")
        }
        writer.add(vIn)

        // 3. 音频：先读一帧探明编码 → AAC 直通 / 其余转 AAC 192k
        var audioNote = "没有音轨"
        var aReader: AVAssetReader?
        var aOut: AVAssetReaderTrackOutput?
        var aIn: AVAssetWriterInput?
        var aFirst: CMSampleBuffer?

        if let a = asset.tracks(withMediaType: .audio).first, let probe = try? AVAssetReader(asset: asset) {
            let o = AVAssetReaderTrackOutput(track: a, outputSettings: nil)
            o.alwaysCopiesSampleData = false
            probe.add(o)
            if probe.startReading(), let sb = o.copyNextSampleBuffer(),
               let desc = CMSampleBufferGetFormatDescription(sb) {
                let code = fourCC(CMFormatDescriptionGetMediaSubType(desc))
                if code == "aac " {
                    let i = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: desc)
                    i.expectsMediaDataInRealTime = false
                    if writer.canAdd(i) {
                        writer.add(i)
                        aReader = probe
                        aOut = o
                        aIn = i
                        aFirst = sb
                        audioNote = "音轨 \(code) 原样搬"
                    } else {
                        audioNote = "AAC 音轨加不进去，输出只有画面"
                    }
                } else {
                    audioNote = "音轨 \(code) 系统硬解吃不了，转 AAC 192k"
                    probe.cancelReading()
                    let pcm: [String: Any] = [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: 44100,
                        AVNumberOfChannelsKey: 2,
                        AVLinearPCMBitDepthKey: 16,
                        AVLinearPCMIsFloatKey: false,
                        AVLinearPCMIsNonInterleaved: false
                    ]
                    let aac: [String: Any] = [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: 44100,
                        AVNumberOfChannelsKey: 2,
                        AVEncoderBitRateKey: 192000
                    ]
                    let i = AVAssetWriterInput(mediaType: .audio, outputSettings: aac, sourceFormatHint: nil)
                    i.expectsMediaDataInRealTime = false
                    if writer.canAdd(i), let r2 = try? AVAssetReader(asset: asset) {
                        let o2 = AVAssetReaderTrackOutput(track: a, outputSettings: pcm)
                        o2.alwaysCopiesSampleData = false
                        r2.add(o2)
                        if r2.startReading() {
                            writer.add(i)
                            aReader = r2
                            aOut = o2
                            aIn = i
                        } else {
                            audioNote += "（转码轨打不开，输出只有画面）"
                        }
                    } else {
                        audioNote += "（加不进输出，只有画面）"
                    }
                }
            } else {
                audioNote = "音轨读不出来，输出只有画面"
            }
        }
        note(audioNote)

        // 4. 开写
        guard writer.startWriting() else {
            vReader.cancelReading()
            aReader?.cancelReading()
            throw HardConvertError.message("建不了输出：\(writer.error?.localizedDescription ?? "未知")")
        }
        writer.startSession(atSourceTime: .zero)

        // 第一帧先塞进去（它已经在上面读出来了）
        if !vIn.append(vFirst) {
            vReader.cancelReading()
            aReader?.cancelReading()
            writer.cancelWriting()
            throw HardConvertError.message("第一帧写不进去：\(writer.error?.localizedDescription ?? "未知")")
        }
        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = [(vOut, vIn)]
        if let aOut, let aIn {
            if let aFirst { _ = aIn.append(aFirst) }   // 探编码时读走的那一帧补写回去
            pairs.append((aOut, aIn))
        }

        let state = StateBox()
        let queue = DispatchQueue(label: "fn.hardconvert.pump", attributes: .concurrent)
        let group = DispatchGroup()
        for (o, i) in pairs {
            group.enter()
            i.requestMediaDataWhenReady(on: queue) {
                while i.isReadyForMoreMediaData {
                    guard let sb = o.copyNextSampleBuffer() else {
                        i.markAsFinished()
                        group.leave()
                        return
                    }
                    if !i.append(sb) {
                        state.error = (i.mediaType == .video) ? "视频写入失败" : "音频写入失败"
                        i.markAsFinished()
                        group.leave()
                        return
                    }
                    if i.mediaType == .video {
                        let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
                        progress(min(1, max(0, t / dur)))
                    }
                }
            }
        }
        group.wait()

        if let e = state.error {
            vReader.cancelReading()
            aReader?.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: dest)
            throw HardConvertError.message("\(e)：\(writer.error?.localizedDescription ?? "未知")")
        }
        guard writer.status == .writing else {
            vReader.cancelReading()
            aReader?.cancelReading()
            try? FileManager.default.removeItem(at: dest)
            throw HardConvertError.message("写入中断：\(writer.error?.localizedDescription ?? "未知")")
        }

        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: dest)
            throw HardConvertError.message("收尾失败：\(writer.error?.localizedDescription ?? "未知")")
        }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0
        note("写出 \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) · 视频 \(vCode) 原样")
        progress(1)
    }

    // MARK: 重编码（HEVC 10bit / 任意编码 → H.264 8bit 硬解版）

    /// 解码成 8bit NV12 → VideoToolbox 硬件编码 H.264 → 写 mp4（无 B 帧、索引完整、moov 前置）
    private static func reencode(src: URL, to dest: URL,
                                 note: @escaping (String) -> Void,
                                 progress: @escaping (Double) -> Void) throws {
        fixHev1(src, note: note)
        let asset = AVURLAsset(url: src, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let v = asset.tracks(withMediaType: .video).first else {
            throw HardConvertError.message("这个文件里没有视频轨")
        }

        // 先读一帧探明源编码（这一步同时验证「能解出来」）
        let reader = try AVAssetReader(asset: asset)
        let decode: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        let vOut = AVAssetReaderTrackOutput(track: v, outputSettings: decode)
        vOut.alwaysCopiesSampleData = false
        reader.add(vOut)
        guard reader.startReading() else {
            let ne = reader.error.map { $0 as NSError }
            throw HardConvertError.message("读不了源文件：\(ne?.localizedDescription ?? "未知")"
                + " [\(ne?.domain ?? "-") \(ne?.code ?? 0)] · 轨道 \(asset.tracks.count) 条"
                + " · \(Int(v.naturalSize.width))×\(Int(v.naturalSize.height))")
        }
        guard let firstBuf = vOut.copyNextSampleBuffer(),
              let desc = CMSampleBufferGetFormatDescription(firstBuf) else {
            throw HardConvertError.message("这个文件里读不到视频数据（编码可能不受支持）")
        }
        let srcCode = fourCC(CMFormatDescriptionGetMediaSubType(desc))
        let dur = max(0.1, CMTimeGetSeconds(asset.duration))
        let nat = v.naturalSize
        let fps = max(23.976, min(60, Double(v.nominalFrameRate)))

        let w = Int(abs(nat.width)) & ~1        // H.264 编码要求偶数宽高
        let h = Int(abs(nat.height)) & ~1
        // 码率按「每像素每帧 0.10 bit」估，4K30 约 24 Mbps，画面几乎看不出损失
        let bitrate = min(40_000_000, max(6_000_000, Int(Double(w * h) * fps * 0.10)))
        note(String(format: "源 %@ · %d×%d · %.1f fps → H.264 8bit %d×%d · %@",
                    srcCode, w, h, fps, w, h, "\(bitrate / 1_000_000) Mbps"))

        let writer = try AVAssetWriter(outputURL: dest, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: 60,
                // 关掉 B 帧重排：时间轴天然单调，不再需要 ctts，任何播放器都不会抖
                AVVideoAllowFrameReorderingKey: false
            ]
        ]
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        vIn.expectsMediaDataInRealTime = false
        vIn.transform = v.preferredTransform           // 竖拍旋转跟着搬
        guard writer.canAdd(vIn) else {
            throw HardConvertError.message("系统开不了 H.264 编码器（\(w)×\(h)）")
        }
        writer.add(vIn)

        // 音频：AAC 直通；其余解成 PCM 再编 AAC 192k
        var audioNote = "没有音轨"
        var aOut: AVAssetReaderTrackOutput?
        var aIn: AVAssetWriterInput?
        var aFirstAudio: CMSampleBuffer?
        if let a = asset.tracks(withMediaType: .audio).first {
            let probe = try? AVAssetReader(asset: asset)
            let o = AVAssetReaderTrackOutput(track: a, outputSettings: nil)
            o.alwaysCopiesSampleData = false
            probe?.add(o)
            var aIsAAC = false
            if let probe, probe.startReading(), let sb = o.copyNextSampleBuffer(),
               let ad = CMSampleBufferGetFormatDescription(sb) {
                aIsAAC = fourCC(CMFormatDescriptionGetMediaSubType(ad)) == "aac "
                if aIsAAC {
                    let i = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: ad)
                    i.expectsMediaDataInRealTime = false
                    if writer.canAdd(i) {
                        writer.add(i)
                        aFirstAudio = sb               // 开写之后再补进去（现在还没 startWriting）
                        aOut = o
                        aIn = i
                        audioNote = "音轨 AAC 原样搬"
                    } else { audioNote = "音轨 AAC 加不进去，只有画面" }
                } else {
                    audioNote = "音轨不是 AAC，转 AAC 192k"
                    probe.cancelReading()
                }
            }
            if !aIsAAC {
                let pcm: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 44100,
                    AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
                let aac: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44100,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 192000
                ]
                let i = AVAssetWriterInput(mediaType: .audio, outputSettings: aac)
                i.expectsMediaDataInRealTime = false
                if writer.canAdd(i), let r2 = try? AVAssetReader(asset: asset) {
                    let o2 = AVAssetReaderTrackOutput(track: a, outputSettings: pcm)
                    o2.alwaysCopiesSampleData = false
                    r2.add(o2)
                    if r2.startReading() {
                        writer.add(i)
                        aOut = o2
                        aIn = i
                    } else { audioNote += "（打不开，只有画面）" }
                } else { audioNote += "（加不进输出，只有画面）" }
            }
        }
        note(audioNote)

        guard writer.startWriting() else {
            reader.cancelReading()
            throw HardConvertError.message("建不了输出：\(writer.error?.localizedDescription ?? "未知")")
        }
        writer.startSession(atSourceTime: .zero)

        // 第一帧（探编码时读出来的）先写进去
        guard vIn.append(firstBuf) else {
            reader.cancelReading()
            writer.cancelWriting()
            throw HardConvertError.message("第一帧写不进去：\(writer.error?.localizedDescription ?? "未知")")
        }
        if let aIn, let aFirstAudio { _ = aIn.append(aFirstAudio) }

        let state = StateBox()
        let queue = DispatchQueue(label: "fn.reencode.pump", attributes: .concurrent)
        let group = DispatchGroup()
        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = [(vOut, vIn)]
        if let aOut, let aIn { pairs.append((aOut, aIn)) }
        for (o, i) in pairs {
            group.enter()
            i.requestMediaDataWhenReady(on: queue) {
                while i.isReadyForMoreMediaData {
                    guard let sb = o.copyNextSampleBuffer() else {
                        i.markAsFinished()
                        group.leave()
                        return
                    }
                    if !i.append(sb) {
                        state.error = (i.mediaType == .video) ? "视频写入失败" : "音频写入失败"
                        i.markAsFinished()
                        group.leave()
                        return
                    }
                    if i.mediaType == .video {
                        let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
                        progress(min(1, max(0, t / dur)))
                    }
                }
            }
        }
        group.wait()

        if let e = state.error {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: dest)
            throw HardConvertError.message("\(e)：\(writer.error?.localizedDescription ?? "未知")")
        }
        guard writer.status == .writing else {
            reader.cancelReading()
            try? FileManager.default.removeItem(at: dest)
            throw HardConvertError.message("写入中断：\(writer.error?.localizedDescription ?? "未知")")
        }

        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: dest)
            throw HardConvertError.message("收尾失败：\(writer.error?.localizedDescription ?? "未知")")
        }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0
        note("写出 \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) · H.264 8bit 硬解版")
        progress(1)
    }

    private static func fourCC(_ c: FourCharCode) -> String {
        let b = [UInt8((c >> 24) & 0xFF), UInt8((c >> 16) & 0xFF),
                 UInt8((c >> 8) & 0xFF), UInt8(c & 0xFF)]
        return String(bytes: b, encoding: .ascii) ?? "????"
    }

    private final class StateBox {
        var error: String?
    }
}
