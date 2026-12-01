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

    /// VLC 抽帧必须有 video output 才能出图，这里用一个 1×1 的隐形画布挂着
    private let canvas = UIView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
    private let player = VLCMediaPlayer()

    /// 进度回调：已处理数 / 总数 / 当前视频名
    func run(server: ServerConfig, password: String, videos: [FileItem], second: Int,
             progress: @escaping (Int, Int, String) -> Void) async -> Outcome {
        canvas.backgroundColor = .black
        canvas.isHidden = true
        // drawable 在调用线程（主线程）挂上，避免后台线程碰 UIKit
        player.drawable = canvas
        player.volume = 0

        return await withCheckedContinuation { (cont: CheckedContinuation<Outcome, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var out = Outcome()
                let total = videos.count
                let tmp = NSTemporaryDirectory() + "fn_batch_cover.jpg"

                for (i, video) in videos.enumerated() {
                    progress(i, total, video.name)
                    if self.grab(server: server, password: password, video: video,
                                 second: second, tmp: tmp) {
                        out.ok += 1
                    } else {
                        out.failed += 1
                        out.failedNames.append(video.name)
                    }
                }
                self.player.stop()
                cont.resume(returning: out)
            }
        }
    }

    /// 抽一个视频的某一秒，成功返回 true（图片已写进本地备份镜像）
    private func grab(server: ServerConfig, password: String, video: FileItem,
                      second: Int, tmp: String) -> Bool {
        guard let url = FnUtils.smbURL(server: server, path: video.path, password: password) else {
            return false
        }
        // 每个视频开始前清掉上一次的临时图，避免抽帧失败时读到上一个视频的画面
        try? FileManager.default.removeItem(atPath: tmp)
        player.stop()
        let media = VLCMedia(url: url)
        // 只抽一帧，缓存给小、关音频，定位才快
        media.addOption(":network-caching=320")
        media.addOption(":file-caching=320")
        media.addOption(":no-audio")
        media.addOption(":no-video-title-show")
        player.media = media
        player.play()

        // 等时长解析出来（最多 8 秒）
        var lengthMs = 0
        let parseDeadline = Date().addingTimeInterval(8)
        while Date() < parseDeadline {
            lengthMs = player.media?.length.intValue ?? 0
            if lengthMs > 0 { break }
            usleep(80_000)
        }
        guard lengthMs > 0 else {
            player.stop()
            return false
        }

        // 目标时间点：精确到秒；视频太短就退到结束前 0.3 秒
        let wantMs = min(max(0, second * 1000), max(0, lengthMs - 300))
        player.position = Float(Double(wantMs) / Double(lengthMs))

        // 让解码器真的把这一帧解出来
        var landed = false
        let seekDeadline = Date().addingTimeInterval(1.5)
        while Date() < seekDeadline {
            let cur = player.time.intValue
            if cur > 0, abs(cur - wantMs) < 900 { landed = true; break }
            usleep(50_000)
        }
        player.play()
        usleep(landed ? 260_000 : 420_000)
        player.pause()
        usleep(60_000)

        // 原始尺寸出图（width/height 传 0 = 视频自己的比例和分辨率）
        var imgData: Data?
        for attempt in 0..<2 {
            if fnSnapshotFrame(player, to: tmp), let data = fnWaitImageData(tmp) {
                imgData = data
                break
            }
            if attempt == 0 {
                try? FileManager.default.removeItem(atPath: tmp)
                player.play()
                usleep(320_000)
                player.pause()
                usleep(80_000)
            }
        }
        defer { player.stop() }
        guard let data = imgData, UIImage(data: data) != nil else { return false }

        // 存到 备份/共享名/<原目录>/图片/<视频同名>.jpg（同名直接覆盖）
        let dir = FnUtils.parentPath(video.path)
        let framesDir = video.path.contains("/图片/") ? dir : FnUtils.join(dir, "图片")
        let base = (video.name as NSString).deletingPathExtension
        let target = FnUtils.join(framesDir, base + ".jpg")
        CoverStore.shared.save(data, share: server.share, path: target)
        return true
    }
}

/// 等快照文件写出并读到原始数据（最多 2.5 秒）
func fnWaitImageData(_ path: String, timeout: Double = 2.5) -> Data? {
    let fm = FileManager.default
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if fm.fileExists(atPath: path),
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           data.count > 1024 {
            return data
        }
        Thread.sleep(forTimeInterval: 0.05)
    }
    return nil
}
