import UIKit
import Foundation
import MobileVLCKit
import ImageIO

/// 批量提取封面：给「当前页」的每个视频抽取同一时间点（第 N 秒）的画面，
/// 按视频原始比例和尺寸存成 <目录>/图片/<视频同名>.jpg，
/// 落在手机「文件 App → 我的 iPhone → 飞牛共享 → 备份/共享名/原目录结构/图片/」里，
/// 已存在同名文件直接覆盖。
///
/// 稳定性要点（v36 起）：
/// 1) 每个视频都用**全新的** VLCMediaPlayer，抽完立刻 stop + 释放，
///    不再反复给同一个播放器换 media（换 media 是 MobileVLCKit 最常见的崩溃点）。
/// 2) 每张图处理都包在 autoreleasepool 里，4K 大图不会累积占内存。
/// 3) 校验图片只做「缩略图级别的轻量解码」，不再整张大图解码 + 重编码，
///    既避免内存爆掉被系统杀掉，也不会再产生半截文件。
final class BatchCoverExtractor {
    struct Outcome {
        var ok = 0
        var failed = 0
        var failedNames: [String] = []
    }

    /// VLC 抽帧必须有 video output，用一个隐形画布挂着（只创建一次，全程复用）
    private let canvas = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))

    func run(server: ServerConfig, password: String, videos: [FileItem], second: Int,
             progress: @escaping (Int, Int, String) -> Void) async -> Outcome {
        canvas.backgroundColor = .black
        // 不要 isHidden：隐藏的 drawable 上 VLC 常常渲染不出画面，快照就是黑图/坏图
        canvas.isHidden = false
        canvas.alpha = 0.02
        canvas.isUserInteractionEnabled = false
        // 把画布挂到窗口外面（不可见），让 VLC 的 video output 真正跑起来，
        // 否则抽帧常常抽不到画面
        DispatchQueue.main.sync {
            if let win = fnKeyWindow() {
                self.canvas.frame = CGRect(x: -600, y: -600, width: 320, height: 180)
                win.addSubview(self.canvas)
            }
        }

        return await withCheckedContinuation { (cont: CheckedContinuation<Outcome, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var out = Outcome()
                let total = videos.count
                let tmp = NSTemporaryDirectory() + "fn_batch_cover.jpg"

                for (i, video) in videos.enumerated() {
                    progress(i, total, video.name)
                    let ok: Bool = autoreleasepool {
                        self.grab(server: server, password: password, video: video,
                                  second: second, tmp: tmp)
                    }
                    if ok {
                        out.ok += 1
                    } else {
                        out.failed += 1
                        out.failedNames.append(video.name)
                    }
                }
                self.detachCanvas()
                cont.resume(returning: out)
            }
        }
    }

    /// 抽完把画布从窗口摘掉
    private func detachCanvas() {
        DispatchQueue.main.async {
            self.canvas.removeFromSuperview()
        }
    }

    /// 抽一个视频的某一秒，成功返回 true（图片已写进本地备份镜像）
    private func grab(server: ServerConfig, password: String, video: FileItem,
                      second: Int, tmp: String) -> Bool {
        guard let url = FnUtils.smbURL(server: server, path: video.path, password: password) else {
            return false
        }
        try? FileManager.default.removeItem(atPath: tmp)

        let p = VLCMediaPlayer()
        // UIView 相关赋值放主线程做，避免后台线程直接碰 UIKit
        DispatchQueue.main.sync { p.drawable = self.canvas }

        let media = VLCMedia(url: url)
        media.addOption(":network-caching=320")
        media.addOption(":file-caching=320")
        media.addOption(":no-audio")
        media.addOption(":no-video-title-show")
        p.media = media
        p.play()

        // 等时长解析出来（最多 6 秒；SMB 上的 mkv 有时要读到尾部索引才给时长）
        var lengthMs = 0
        let parseDeadline = Date().addingTimeInterval(6)
        while Date() < parseDeadline {
            lengthMs = Int(media.length.intValue)
            if lengthMs > 0 { break }
            usleep(120_000)
        }
        guard lengthMs > 0 else {
            finish(p)
            return false
        }

        // 目标时间点：精确到秒；视频太短就退到结束前 0.3 秒
        let wantMs = min(max(0, second * 1000), max(0, lengthMs - 300))

        var picked: Data?

        // 方案一（最快）：定位到目标前 0.8 秒，再播 0.8 秒让解码器把这一帧吐出来
        let preMs = max(0, wantMs - 800)
        p.position = Float(Double(preMs) / Double(lengthMs))
        p.play()
        usleep(850_000)
        picked = pauseAndSnap(p, tmp: tmp, tries: 2)

        // 方案二：直接定位到目标时间点
        if picked == nil {
            p.position = Float(Double(wantMs) / Double(lengthMs))
            let seekDeadline = Date().addingTimeInterval(1.6)
            while Date() < seekDeadline {
                let cur = Int(p.time.intValue)
                if cur > 0, abs(cur - wantMs) < 900 { break }
                usleep(40_000)
            }
            picked = pauseAndSnap(p, tmp: tmp, tries: 3)
        }

        // 方案三（最稳但慢）：从头顺流播放到目标秒（SMB 上顺流最可靠）
        if picked == nil, wantMs <= 60_000 {
            p.position = 0
            p.play()
            let deadline = Date().addingTimeInterval(Double(wantMs) / 1000.0 + 12)
            while Date() < deadline {
                let cur = Int(p.time.intValue)
                if cur >= wantMs - 250 { break }
                usleep(60_000)
            }
            picked = pauseAndSnap(p, tmp: tmp, tries: 3)
        }

        // 方案四：再定位一次（有些 mkv 第一次 seek 只加载索引不出画面）
        if picked == nil {
            p.position = Float(Double(wantMs) / Double(lengthMs))
            p.play()
            usleep(700_000)
            picked = pauseAndSnap(p, tmp: tmp, tries: 2)
        }

        finish(p)
        guard let data = picked else { return false }

        // 存到 备份/共享名/<原目录>/图片/<视频同名>.jpg（同名直接覆盖）
        let dir = FnUtils.parentPath(video.path)
        let framesDir = video.path.contains("/图片/") ? dir : FnUtils.join(dir, "图片")
        let base = (video.name as NSString).deletingPathExtension
        let target = FnUtils.join(framesDir, base + ".jpg")
        CoverStore.shared.save(data, share: server.share, path: target)
        return true
    }

    /// 暂停后截图；每次失败就再播一小段让解码器吐帧，最多试 tries 次
    private func pauseAndSnap(_ p: VLCMediaPlayer, tmp: String, tries: Int) -> Data? {
        for _ in 0..<max(1, tries) {
            p.play()
            usleep(180_000)
            p.pause()
            usleep(120_000)
            try? FileManager.default.removeItem(atPath: tmp)
            if fnSnapshotFrame(p, to: tmp), let raw = fnReadStableImage(tmp),
               fnJPEGLooksComplete(raw) {
                // 用 iOS 自己重新编码一次：libvlc 直接写出的 JPEG 在「文件」里常常
                // 连缩略图都不给（显示成占位图），顺便把黑帧判掉
                if let fixed = fnNormalizeSnapshot(raw) { return fixed }
            }
        }
        return nil
    }

    /// 收尾：停播、断开 media、断开 drawable，再等一会儿让 libvlc 线程退干净
    private func finish(_ p: VLCMediaPlayer) {
        p.stop()
        p.media = nil
        DispatchQueue.main.sync { p.drawable = nil }
        Thread.sleep(forTimeInterval: 0.2)
    }
}

/// 取当前 App 的 key window
func fnKeyWindow() -> UIWindow? {
    let scenes = UIApplication.shared.connectedScenes
    for scene in scenes {
        guard let ws = scene as? UIWindowScene else { continue }
        if let w = ws.windows.first(where: { $0.isKeyWindow }) { return w }
        if let w = ws.windows.first { return w }
    }
    return nil
}

/// 等图片文件写完：连续两次读到的文件大小一致才算稳定（最多 3 秒）
func fnReadStableImage(_ path: String, timeout: Double = 3.0) -> Data? {
    let fm = FileManager.default
    let end = Date().addingTimeInterval(timeout)
    var lastSize = -1
    while Date() < end {
        let attrs = try? fm.attributesOfItem(atPath: path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        if size > 1024 {
            if size == lastSize {
                Thread.sleep(forTimeInterval: 0.08)
                if let data = try? Data(contentsOf: URL(fileURLWithPath: path)), data.count == size {
                    return data
                }
            }
            lastSize = size
        }
        Thread.sleep(forTimeInterval: 0.12)
    }
    return nil
}

/// 轻量校验：只解出一张 240px 缩略图，能解出来就说明 JPEG 是完整的，
/// 不会像整图解码那样吃掉几十 MB 内存
func fnJPEGLooksComplete(_ data: Data) -> Bool {
    // 必须真的以 FF D9 结尾：libvlc 边写边被读走时会留下半截文件（占位图的根源）
    guard data.count > 1024, data.suffix(2) == Data([0xFF, 0xD9]) else { return false }
    guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
    guard CGImageSourceGetCount(src) > 0 else { return false }
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: 240,
        kCGImageSourceCreateThumbnailWithTransform: true
    ]
    return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) != nil
}

/// 把 libvlc 的快照重新过一遍 iOS 的编码器：尺寸保持视频原始比例，
/// 得到的一定是系统能认、能出缩略图的标准 JPEG
func fnNormalizeSnapshot(_ data: Data) -> Data? {
    guard let img = UIImage(data: data), img.size.width >= 16, img.size.height >= 16 else { return nil }
    if fnIsNearlyBlack(img) { return nil }
    let size = img.size
    let fmt = UIGraphicsImageRendererFormat()
    fmt.scale = 1
    fmt.opaque = true
    fmt.preferredRange = .standard
    let out = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
        UIColor.black.setFill()
        UIBezierPath(rect: CGRect(origin: .zero, size: size)).fill()
        img.draw(in: CGRect(origin: .zero, size: size))
    }
    return out.jpegData(compressionQuality: 0.9)
}

/// 黑帧判定：缩到 16×16 采样，几乎没有亮点就当没抽到画面
private func fnIsNearlyBlack(_ img: UIImage) -> Bool {
    let n = 16
    var buf = [UInt8](repeating: 0, count: n * n * 4)
    guard let cg = img.cgImage,
          let cs = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: &buf, width: n, height: n, bitsPerComponent: 8,
                              bytesPerRow: n * 4, space: cs,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        return false
    }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
    var bright = 0
    for i in stride(from: 0, to: buf.count, by: 4) {
        if Int(buf[i]) + Int(buf[i + 1]) + Int(buf[i + 2]) > 45 { bright += 1 }
    }
    return bright * 200 < n * n   // 亮点不到 0.5%
}
