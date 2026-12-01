import UIKit
import Foundation
import MobileVLCKit

/// 批量提取封面：给「当前页」的每个视频抽取同一时间点（第 N 秒）的画面，
/// 按视频原始比例和尺寸存成 <目录>/图片/<视频同名>.jpg，
/// 落在手机「文件 App → 我的 iPhone → 飞牛共享 → 备份/共享名/原目录结构/图片/」里，
/// 已存在同名文件直接覆盖。
final class BatchCoverExtractor {
    struct Outcome {
        var ok = 0
        var failed = 0
        var failedNames: [String] = []
    }

    /// VLC 抽帧必须有 video output 才能出图，这里用一个隐形画布挂着
    private let canvas = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))

    /// 抽帧失败 / 抽完都统一停掉，避免多个媒体对象堆着把内存吃爆
    private var player: VLCMediaPlayer?

    func run(server: ServerConfig, password: String, videos: [FileItem], second: Int,
             progress: @escaping (Int, Int, String) -> Void) async -> Outcome {
        // drawable 在主线程挂上，避免后台线程碰 UIKit
        let p = VLCMediaPlayer()
        canvas.backgroundColor = .black
        canvas.isHidden = true
        p.drawable = canvas
        player = p

        return await withCheckedContinuation { (cont: CheckedContinuation<Outcome, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var out = Outcome()
                let total = videos.count
                let tmp = NSTemporaryDirectory() + "fn_batch_cover.jpg"

                for (i, video) in videos.enumerated() {
                    progress(i, total, video.name)
                    // 每个视频单独一个自动释放池：大图处理完立刻回收，防止连着抽几张就闪退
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
                    // 给 VLC 一点时间彻底释放上一个文件句柄
                    Thread.sleep(forTimeInterval: 0.15)
                }

                self.player?.stop()
                self.player?.media = nil
                self.player?.drawable = nil
                self.player = nil
                cont.resume(returning: out)
            }
        }
    }

    /// 抽一个视频的某一秒，成功返回 true（图片已写进本地备份镜像）
    private func grab(server: ServerConfig, password: String, video: FileItem,
                      second: Int, tmp: String) -> Bool {
        guard let p = player,
              let url = FnUtils.smbURL(server: server, path: video.path, password: password) else {
            return false
        }
        try? FileManager.default.removeItem(atPath: tmp)
        p.stop()
        p.media = nil

        let media = VLCMedia(url: url)
        media.addOption(":network-caching=320")
        media.addOption(":file-caching=320")
        media.addOption(":no-audio")
        media.addOption(":no-video-title-show")
        p.media = media
        p.play()

        // 等时长解析出来（最多 6 秒）
        var lengthMs = 0
        let parseDeadline = Date().addingTimeInterval(6)
        while Date() < parseDeadline {
            lengthMs = Int(p.media?.length.intValue ?? 0)
            if lengthMs > 0 { break }
            usleep(100_000)
        }
        guard lengthMs > 0 else {
            p.stop()
            p.media = nil
            return false
        }

        // 目标时间点：精确到秒；视频太短就退到结束前 0.3 秒
        let wantMs = min(max(0, second * 1000), max(0, lengthMs - 300))
        p.position = Float(Double(wantMs) / Double(lengthMs))

        // 等画面落到目标附近，最多 1.2 秒
        let seekDeadline = Date().addingTimeInterval(1.2)
        while Date() < seekDeadline {
            let cur = Int(p.time.intValue)
            if cur > 0, abs(cur - wantMs) < 900 { break }
            usleep(40_000)
        }
        p.play()
        usleep(280_000)
        p.pause()
        usleep(80_000)

        // 原始尺寸出图（width/height 传 0 = 视频自己的比例和分辨率）
        var finalData: Data?
        for attempt in 0..<2 {
            try? FileManager.default.removeItem(atPath: tmp)
            if fnSnapshotFrame(p, to: tmp), let raw = fnReadStableImage(tmp) {
                // 关键：VLC 写 JPG 是异步的，可能只写了一半就被读到，
                // 那样存进「文件」里就是打不开的残缺图 / 占位图。
                // 这里统一解码成 UIImage 再重新编码一遍，保证落盘的是完整文件。
                if let img = UIImage(data: raw), img.size.width > 1, img.size.height > 1,
                   let good = img.jpegData(compressionQuality: 0.92) {
                    finalData = good
                    break
                }
            }
            if attempt == 0 {
                p.play()
                usleep(320_000)
                p.pause()
                usleep(80_000)
            }
        }
        p.stop()
        p.media = nil
        guard let data = finalData else { return false }

        // 存到 备份/共享名/<原目录>/图片/<视频同名>.jpg（同名直接覆盖）
        let dir = FnUtils.parentPath(video.path)
        let framesDir = video.path.contains("/图片/") ? dir : FnUtils.join(dir, "图片")
        let base = (video.name as NSString).deletingPathExtension
        let target = FnUtils.join(framesDir, base + ".jpg")
        CoverStore.shared.save(data, share: server.share, path: target)
        return true
    }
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
                // 大小稳定了，再给 60ms 收尾，然后读一次
                Thread.sleep(forTimeInterval: 0.06)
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
