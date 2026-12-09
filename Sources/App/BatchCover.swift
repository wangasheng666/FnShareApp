import UIKit
import Foundation
import MobileVLCKit

/// 批量提取封面：给「当前页」的每个视频抽取同一秒的画面，
/// 按视频原始比例和尺寸存成 <目录>/图片/<视频同名>.jpg，
/// 两份一起落：手机「文件 App → 我的 iPhone → 飞牛共享 → 备份/共享名/原目录结构/图片/」
/// 和 NAS 同一路径的「图片/」里各一份（同名直接覆盖）。
///
/// v240 的抽帧流程（每一步都写进「日志」）：
///   一整个批次只建 1 个播放器 + 1 块隐藏画布（v239 每集重建好几次，最容易把 VLC 的渲染线程搞崩）
///   每集先试「打开即定位」：新建媒体加 `:start-time=目标秒`，等时间码进目标区间、首帧画出来，暂停截图
///   不行再试「播放中 seek」：普通打开 → 等时长 → position 定位 → 到位后播 700ms 让画面刷新 → 暂停截图
///   截图后会把「暂停时播放器的时间码」和目标一起写进日志，差太多就重试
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
        FnLog.log("批量", "开始：\(total) 集 · 目标第 \(second) 秒")

        // 整个批次复用同一个播放器 + 画布。
        // prepare/teardown 里要 DispatchQueue.main.sync 建视图/摘视图，必须在后台线程发起（在主线程会自己锁死）
        let grabber = FnFrameGrabber()
        let ready: Bool = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: grabber.prepare())
            }
        }
        guard ready else {
            FnLog.log("批量", "播放器/画布没建起来，整批中止")
            out.failed = total
            out.failedNames = videos.map { $0.name }
            return out
        }
        defer {
            DispatchQueue.global(qos: .userInitiated).async { grabber.teardown() }
        }

        for (i, video) in videos.enumerated() {
            if isCancelled() {
                FnLog.log("批量", "第 \(i + 1) 集前收到取消")
                break
            }
            progress(i, total, video.name)
            let data: Data? = await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    let d = autoreleasepool {
                        self.grab(grabber: grabber, server: server, password: password,
                                  video: video, second: second, tmp: tmp, index: i + 1)
                    }
                    cont.resume(returning: d)
                }
            }
            var ok = false
            if let data {
                let dir = FnUtils.parentPath(video.path)
                let framesDir = video.path.contains("/图片/") ? dir : FnUtils.join(dir, "图片")
                let base = (video.name as NSString).deletingPathExtension
                let target = FnUtils.join(framesDir, base + ".jpg")
                CoverStore.shared.save(data, share: server.share, path: target)
                let nasOK = await SMBStore.shared.writeImage(server: server, password: password,
                                                             data: data, to: target)
                if !nasOK { out.nasFailed += 1 }
                FnLog.log("批量", "第 \(i + 1)/\(total) 集写入：\(target) · 手机 ok · NAS \(nasOK ? "ok" : "失败")")
                ok = true
            }
            if ok {
                out.ok += 1
            } else {
                out.failed += 1
                out.failedNames.append(video.name)
                FnLog.log("批量", "第 \(i + 1)/\(total) 集失败：\(video.name)")
            }
        }
        FnLog.log("批量", "结束：成功 \(out.ok) · 失败 \(out.failed) · NAS 失败 \(out.nasFailed)")
        return out
    }

    private func grab(grabber: FnFrameGrabber, server: ServerConfig, password: String,
                      video: FileItem, second: Int, tmp: String, index: Int) -> Data? {
        guard let url = FnUtils.smbURL(server: server, path: video.path, password: password) else {
            FnLog.log("批量", "第 \(index) 集路径无效：\(video.path)")
            return nil
        }
        try? FileManager.default.removeItem(atPath: tmp)
        guard let img = grabber.grab(url: url, second: Double(second), tmp: tmp, label: "第\(index)集") else {
            FnLog.log("批量", "第 \(index) 集没抽到画面：\(video.name)")
            return nil
        }
        guard let data = img.jpegData(compressionQuality: 0.92) else {
            FnLog.log("批量", "第 \(index) 集 JPEG 编码失败")
            return nil
        }
        return data
    }
}

// MARK: - 取帧器（一个批次共用一个播放器 + 一块隐藏画布）

final class FnFrameGrabber {
    private var player: VLCMediaPlayer?
    private var host: UIView?

    /// 建播放器和画布（在后台线程调用，内部切主线程创建视图）
    func prepare() -> Bool {
        DispatchQueue.main.sync {
            let p = VLCMediaPlayer()
            let v = UIView()
            v.frame = CGRect(x: -1200, y: -1200, width: 360, height: 200)
            v.backgroundColor = .black
            v.clipsToBounds = true
            v.isUserInteractionEnabled = false
            fnKeyWindow()?.addSubview(v)
            p.drawable = v
            host = v
            player = p
        }
        let ok = (player != nil && host != nil)
        FnLog.log("取帧", "播放器准备 \(ok ? "ok" : "失败")")
        return ok
    }

    func teardown() {
        guard let player else { return }
        player.stop()
        player.media = nil
        usleep(220_000)
        DispatchQueue.main.sync {
            host?.removeFromSuperview()
            host = nil
        }
        self.player = nil
        FnLog.log("取帧", "播放器已释放")
    }

    /// 取某一秒的画面：先「打开即定位」，失败再「播放中 seek」，最多循环 3 轮
    func grab(url: URL, second: Double, tmp: String, label: String) -> UIImage? {
        guard let player else {
            FnLog.log("取帧", "\(label)：播放器为空")
            return nil
        }
        for round in 1...3 {
            FnLog.log("取帧", "\(label) 第 \(round) 轮 · 目标 \(String(format: "%.2f", second))s")
            if round == 1, let img = openAtTime(player, url: url, second: second, tmp: tmp, label: label) {
                FnLog.log("取帧", "\(label)：打开即定位成功")
                return img
            }
            if let img = seekWhilePlaying(player, url: url, second: second, tmp: tmp, label: label) {
                FnLog.log("取帧", "\(label)：播放中定位成功")
                return img
            }
            usleep(200_000)
        }
        FnLog.log("取帧", "\(label)：三轮都没取到")
        return nil
    }

    // MARK: 策略一：打开时就定位（:start-time）

    private func openAtTime(_ player: VLCMediaPlayer, url: URL, second: Double,
                            tmp: String, label: String) -> UIImage? {
        let start = max(0, second - 0.15)
        player.stop()
        player.media = nil
        usleep(120_000)
        let media = VLCMedia(url: url)
        media.addOption(":network-caching=320")
        media.addOption(":file-caching=320")
        media.addOption(":no-audio")
        media.addOption(":clock-jitter=0")
        media.addOption(":clock-synchro=0")
        media.addOption(":no-video-title-show")
        media.addOption(String(format: ":start-time=%.3f", start))
        player.media = media
        player.play()
        FnLog.log("取帧", "\(label)：新建媒体 start-time=\(String(format: "%.3f", start))")

        var reached = false
        var lastReported = -1.0
        let deadline = Date().addingTimeInterval(7)
        while Date() < deadline {
            let cur = Double(player.time.intValue) / 1000.0
            if cur != lastReported {
                lastReported = cur
                FnLog.log("取帧", "\(label)：等待中 time=\(String(format: "%.2f", cur))s length=\(media.length.intValue)ms")
            }
            if media.length.intValue > 0, cur >= start - 0.3 {
                reached = true
                break
            }
            usleep(80_000)
        }
        // 再给画面一点时间真的画上去
        usleep(reached ? 250_000 : 800_000)
        player.pause()
        usleep(180_000)
        let frameSec = Double(player.time.intValue) / 1000.0
        FnLog.log("取帧", "\(label)：暂停在 \(String(format: "%.2f", frameSec))s（目标 \(String(format: "%.2f", second))s，reached=\(reached)）")
        guard reached, abs(frameSec - second) <= 1.0 else {
            FnLog.log("取帧", "\(label)：打开即定位没到位，差值 \(String(format: "%.2f", abs(frameSec - second)))s")
            return nil
        }
        return snap(player, tmp: tmp, label: label, second: second)
    }

    // MARK: 策略二：播放中 seek

    private func seekWhilePlaying(_ player: VLCMediaPlayer, url: URL, second: Double,
                                  tmp: String, label: String) -> UIImage? {
        player.stop()
        player.media = nil
        usleep(120_000)
        let media = VLCMedia(url: url)
        media.addOption(":network-caching=320")
        media.addOption(":file-caching=320")
        media.addOption(":no-audio")
        media.addOption(":no-video-title-show")
        player.media = media
        player.play()

        var lengthMs = 0
        let parseDeadline = Date().addingTimeInterval(8)
        while Date() < parseDeadline {
            lengthMs = Int(media.length.intValue)
            if lengthMs > 0 { break }
            usleep(120_000)
        }
        guard lengthMs > 0 else {
            FnLog.log("取帧", "\(label)：播放中定位失败 —— 时长解析不出来")
            return nil
        }
        FnLog.log("取帧", "\(label)：时长 \(lengthMs)ms，目标 \(String(format: "%.2f", second))s")

        // 视频太短就退到结束前 0.3 秒
        let wantSec = min(second, max(0, Double(lengthMs) / 1000.0 - 0.3))
        let pos = Float(wantSec / (Double(lengthMs) / 1000.0))
        player.position = pos

        var landed = false
        let seekDeadline = Date().addingTimeInterval(2.5)
        while Date() < seekDeadline {
            let cur = Double(player.time.intValue) / 1000.0
            if abs(cur - wantSec) <= 0.3 { landed = true; break }
            usleep(50_000)
        }
        // 暂停态 seek 不重绘，必须真播一段让画面换掉（实测 90/120ms 不够）
        player.play()
        usleep(700_000)
        player.pause()
        usleep(150_000)

        let frameSec = Double(player.time.intValue) / 1000.0
        FnLog.log("取帧", "\(label)：播放中定位 landed=\(landed) 停在 \(String(format: "%.2f", frameSec))s")
        guard abs(frameSec - wantSec) <= 2.0 else {
            FnLog.log("取帧", "\(label)：播放中定位偏太多 \(String(format: "%.2f", abs(frameSec - wantSec)))s")
            return nil
        }
        return snap(player, tmp: tmp, label: label, second: second)
    }

    // MARK: 截图 + 校验

    private func snap(_ player: VLCMediaPlayer, tmp: String, label: String, second: Double) -> UIImage? {
        guard fnSnapshotFrame(player, to: tmp) else {
            FnLog.log("取帧", "\(label)：saveVideoSnapshot 调不到")
            return nil
        }
        let end = Date().addingTimeInterval(2.0)
        var bytes = 0
        while Date() < end {
            if let a = try? FileManager.default.attributesOfItem(atPath: tmp),
               let s = a[.size] as? Int, s > 0 {
                bytes = s
                break
            }
            usleep(50_000)
        }
        guard bytes > 0, let img = UIImage(contentsOfFile: tmp) else {
            FnLog.log("取帧", "\(label)：截图文件没写出来（这集没图）")
            return nil
        }
        let black = fnIsNearlyBlack(img)
        FnLog.log("取帧", "\(label)：截图 \(bytes)B · \(Int(img.size.width))x\(Int(img.size.height)) · 黑帧=\(black ? "是" : "否")")
        guard !black else {
            FnLog.log("取帧", "\(label)：截到黑帧，丢弃重试")
            return nil
        }
        return img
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
