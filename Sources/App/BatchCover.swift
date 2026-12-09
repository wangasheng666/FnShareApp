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
            return false
        }
        try? FileManager.default.removeItem(atPath: tmp)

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
        guard let player, let host else { return false }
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
        guard lengthMs > 0 else { return false }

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
                if abs(cur - Double(wantMs)) < 700 { break }
                usleep(40_000)
            }

            player.play()
            usleep(120_000)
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

