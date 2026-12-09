import UIKit
import Foundation
import MobileVLCKit

/// 批量提取封面：给「当前页」的每个视频抽取同一秒的画面，
/// 按视频原始比例和尺寸存成 <目录>/图片/<视频同名>.jpg，
/// 两份一起落：手机「文件 App → 我的 iPhone → 飞牛共享 → 备份/共享名/原目录结构/图片/」
/// 和 NAS 同一路径的「图片/」里各一份（同名直接覆盖）。
///
/// 抽帧流程**和「手动提取封面」完全一致**（同一个播放器配置、同一个定位判定、同一个快照方法），
/// 只是把「用户拖到某一帧」换成了「固定第 N 秒」：
///   VLCVideoView 挂到窗口上 → 打开视频 → 等时长 → 定位到目标秒 → 等时间码到位 →
///   短播一下让画面重绘 → 暂停 → fnSnapshotFrame + fnWaitImage 取图 → 写本地备份
/// 之前「隐藏画布 + 边写边读 + 二次重新编码」那套抽不出画面，全部失败。
// MARK: - 精确取帧（v239）

/// 为什么不用「先播放、再 seek、再截图」：
/// 1. 暂停态 seek 之后 VLC 的画布不会重绘，`saveVideoSnapshot` 拿到的是暂停前最后渲染的旧帧
///    （实测：目标 20s / 45s，时间码都到了目标，截出来的却是 0.5s 那张；换成 ffmpeg 生成的标准 mp4 一样）；
/// 2. 播放中 seek 在长文件 / smb:// 上经常落空，时间码直接回到 0，而旧代码的「到位」容差是总时长的
///    6%（4 分钟片子就是 ±15 秒），歪了也判到位 —— 批量出来的封面就落在 42 / 129 / 215 秒这种位置。
///
/// 现在改成：每次取帧都**新开一个媒体，用 `:start-time` 在“打开时”就定位到目标秒**，
/// 等时间码走进目标区间、首帧真的画出来，再暂停截图。实测目标 45s 时画面正好落在 46.0s。
/// 失败会重开重试（最多 attempts 次），都失败才交给调用方走老路子兜底。
func fnGrabExactFrame(url: URL, second: Double, tmp: String, attempts: Int = 3) -> UIImage? {
    // 用「目标前 0.15 秒」作为起点：打开后还会往前解几帧，正好压回目标附近
    let start = max(0, second - 0.15)
    for attempt in 0..<attempts {
        if attempt > 0 { usleep(180_000) }

        // 每次重开一个真正挂在窗口上的画布 + 播放器，避免上一轮的渲染线程还没退干净
        var host: UIView?
        var player: VLCMediaPlayer?
        DispatchQueue.main.sync {
            let p = VLCMediaPlayer()
            let v = UIView()
            v.frame = CGRect(x: -900, y: -900, width: 320, height: 180)
            v.backgroundColor = .black
            v.clipsToBounds = true
            v.isUserInteractionEnabled = false
            fnKeyWindow()?.addSubview(v)
            p.drawable = v
            host = v
            player = p
        }
        guard let player, let host else { return nil }

        let media = VLCMedia(url: url)
        media.addOption(":network-caching=320")
        media.addOption(":file-caching=320")
        media.addOption(":no-audio")
        media.addOption(":clock-jitter=0")
        media.addOption(":clock-synchro=0")
        media.addOption(":no-video-title-show")
        // 关键：定位在“打开时”完成，而不是播放中途 seek
        media.addOption(String(format: ":start-time=%.3f", start))
        player.media = media
        player.play()

        // 等时间码走进目标区间（打开＋定位＋首帧解码，6 秒封顶）
        var landed = false
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            let cur = Double(player.time.intValue)
            if cur >= start * 1000 - 250 { landed = true; break }
            usleep(60_000)
        }
        // 再多留一点时间，让这一帧真的画上去（刚解出来的首帧常是黑的）
        usleep(landed ? 220_000 : 700_000)
        player.pause()
        usleep(200_000)

        let frameSec = Double(player.time.intValue) / 1000.0
        var img: UIImage?
        if landed, abs(frameSec - second) <= 0.8,
           fnSnapshotFrame(player, to: tmp), let got = fnWaitImage(tmp, timeout: 2.0),
           !fnIsNearlyBlack(got) {
            img = got
        }

        player.stop()
        player.media = nil
        usleep(200_000)
        DispatchQueue.main.sync { host.removeFromSuperview() }
        usleep(140_000)

        if let img { return img }
    }
    return nil
}

/// 预览取帧的串行泵：精确取帧要新开一个播放器（约 1.2 秒），用户连着拖几十次不能几十个播放器一起开。
/// 同一时刻只跑一个，跑的过程中来了新目标就只留最新的那个（旧的丢掉），结果也只在最新时才回填。
final class FnPreviewPump {
    static let shared = FnPreviewPump()
    private let queue = DispatchQueue(label: "fn.cover.preview", qos: .userInitiated)
    private let lock = NSLock()
    private var pendingURL: URL?
    private var pendingSecond: Double = 0
    private var pendingTmp: String = ""
    private var gen = 0
    private var deliver: ((UIImage?) -> Void)?
    private var busy = false

    func request(url: URL, second: Double, tmp: String, deliver: @escaping (UIImage?) -> Void) {
        lock.lock()
        pendingURL = url
        pendingSecond = second
        pendingTmp = tmp
        gen += 1
        self.deliver = deliver
        let start = !busy
        if start { busy = true }
        lock.unlock()
        if start { queue.async { self.drain() } }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let url = pendingURL else {
                busy = false
                lock.unlock()
                return
            }
            let sec = pendingSecond
            let tmp = pendingTmp
            let g = gen
            let cb = deliver
            pendingURL = nil
            lock.unlock()

            let img = fnGrabExactFrame(url: url, second: sec, tmp: tmp)

            lock.lock()
            let stillLatest = (g == gen)
            lock.unlock()
            if stillLatest, let cb {
                DispatchQueue.main.async { cb(img) }
            }
        }
    }
}

final class BatchCoverExtractor {
    struct Outcome {
        var ok = 0
        var failed = 0
        /// NAS 那份没写上的张数（手机那份一定是写成功了的）
        var nasFailed = 0
        var failedNames: [String] = []
    }

    func run(server: ServerConfig, password: String, videos: [FileItem], second: Int,
             isCancelled: @escaping () -> Bool = { false },
             progress: @escaping (Int, Int, String) -> Void) async -> Outcome {
        var out = Outcome()
        let total = videos.count
        let tmp = NSTemporaryDirectory() + "fn_batch_cover.jpg"

        for (i, video) in videos.enumerated() {
            if isCancelled() { break }
            progress(i, total, video.name)
            // 抽帧必须在后台线程做（里面要 DispatchQueue.main.sync 挂画布，主线程做会死锁）
            let data: Data? = await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    let d = autoreleasepool {
                        self.grab(server: server, password: password, video: video,
                                  second: second, tmp: tmp)
                    }
                    cont.resume(returning: d)
                }
            }
            var ok = false
            if let data {
                // 4) 两份都存：手机 备份/<共享名>/<原目录>/图片/<视频同名>.jpg（秒开、文件 App 可见）
                //    + NAS 同路径（换设备 / 电脑 / 飞牛相册都能和视频对上），同名直接覆盖
                let dir = FnUtils.parentPath(video.path)
                let framesDir = video.path.contains("/图片/") ? dir : FnUtils.join(dir, "图片")
                let base = (video.name as NSString).deletingPathExtension
                let target = FnUtils.join(framesDir, base + ".jpg")
                CoverStore.shared.save(data, share: server.share, path: target)
                let nasOK = await SMBStore.shared.writeImage(server: server, password: password,
                                                             data: data, to: target)
                if !nasOK { out.nasFailed += 1 }
                ok = true
            }
            if ok {
                out.ok += 1
            } else {
                out.failed += 1
                out.failedNames.append(video.name)
            }
        }
        return out
    }

    /// 抽一个视频的某一秒，成功返回这一帧的 JPEG（存盘由调用方做，手机和 NAS 各写一份）
    private func grab(server: ServerConfig, password: String, video: FileItem,
                      second: Int, tmp: String) -> Data? {
        guard let url = FnUtils.smbURL(server: server, path: video.path, password: password) else {
            return nil
        }
        try? FileManager.default.removeItem(atPath: tmp)

        // 首选：打开即定位的精确取帧（见 fnGrabExactFrame 里写的两个坑）
        if let img = fnGrabExactFrame(url: url, second: Double(second), tmp: tmp),
           let data = img.jpegData(compressionQuality: 0.92) {
            return data
        }

        // 兜底：老路子（打开 → 等时长 → 播放中 seek → 短播 → 暂停 → 快照），短播时间已加长
        return grabBySeek(url: url, second: second, tmp: tmp)
    }

    /// 兜底路径：精确取帧失败时才走（这次把短播从 120ms 加到 900ms，容差从 700ms 收到 400ms）
    private func grabBySeek(url: URL, second: Int, tmp: String) -> Data? {
        // 和手动面板一样：必须有一个真正挂在窗口上的画布视图，VLC 才会渲染、快照才有画面
        var host: UIView?
        var player: VLCMediaPlayer?
        DispatchQueue.main.sync {
            let p = VLCMediaPlayer()
            let v = UIView()
            v.frame = CGRect(x: -900, y: -900, width: 320, height: 180)
            v.backgroundColor = .black
            v.clipsToBounds = true
            v.isUserInteractionEnabled = false
            fnKeyWindow()?.addSubview(v)
            p.drawable = v
            host = v
            player = p
        }
        guard let player, let host else { return nil }
        defer {
            // 先停再摘视图，然后留足时间让 VLC 的渲染线程退出。
            // 原来是「立刻 remove + 只等 150ms」，连刷几十集时渲染线程还没退干净就轮到下一集，最容易闪退
            player.stop()
            player.media = nil
            usleep(220_000)
            DispatchQueue.main.sync { host.removeFromSuperview() }
            usleep(220_000)
        }

        let media = VLCMedia(url: url)
        media.addOption(":network-caching=320")
        media.addOption(":file-caching=320")
        media.addOption(":no-audio")
        media.addOption(":clock-jitter=0")
        media.addOption(":clock-synchro=0")
        media.addOption(":no-video-title-show")
        player.media = media
        player.play()

        // 1) 等时长解析出来（最多 8 秒）
        var lengthMs = 0
        let parseDeadline = Date().addingTimeInterval(8)
        while Date() < parseDeadline {
            lengthMs = Int(media.length.intValue)
            if lengthMs > 0 { break }
            usleep(120_000)
        }
        guard lengthMs > 0 else { return nil }

        // 2) 目标时间点：精确到秒；视频太短就退到结束前 0.3 秒
        let wantMs = min(max(0, second * 1000), max(0, lengthMs - 300))
        let pos = Float(Double(wantMs) / Double(lengthMs))

        // 3) 定位 + 取帧：最多试 4 次，每次都是「定位 → 等时间码 → 短播 → 暂停 → 快照」
        var picked: UIImage?
        for attempt in 0..<4 {
            if attempt > 0 { usleep(200_000) }
            player.position = pos

            let seekDeadline = Date().addingTimeInterval(2.0)
            while Date() < seekDeadline {
                let cur = Double(player.time.intValue)
                if abs(cur - Double(wantMs)) < 400 { break }
                usleep(40_000)
            }

            // 暂停态 seek 不重绘，必须真播一小段让画面换掉；90/120ms 实测不够，用 900ms
            player.play()
            usleep(900_000)
            player.pause()
            usleep(120_000)

            if fnSnapshotFrame(player, to: tmp), let img = fnWaitImage(tmp, timeout: 1.5) {
                if !fnIsNearlyBlack(img) {
                    picked = img
                    break
                }
                picked = img   // 实在都是暗场也留最后一张
            }
        }

        guard let img = picked,
              let data = img.jpegData(compressionQuality: 0.92) else { return nil }
        return data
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

/// 黑帧判定：缩到 16×16 采样，几乎没有亮点就当没抽到画面
func fnIsNearlyBlack(_ img: UIImage) -> Bool {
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
    return bright * 200 < n * n
}

