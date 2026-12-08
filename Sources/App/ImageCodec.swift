import Foundation
import UIKit
import ImageIO
import CoreImage
import CoreImage.CIFilterBuiltins

/// 画质增强参数（对齐可达那套：放大倍数 + 降噪档位）
struct FnEnhance: Equatable {
    var enabled: Bool = false
    var scale: Double = 2.0     // 1 / 1.5 / 2
    var denoise: Int = 2        // 0...3

    var active: Bool { enabled && (scale > 1.001 || denoise > 0) }

    var title: String {
        if !enabled { return "关" }
        let s = scale <= 1.001 ? "原尺寸" : String(format: "放大 %.1f 倍", scale)
        return s + (denoise > 0 ? " · 降噪 \(denoise)" : " · 不降噪")
    }
}

/// 图片解码：全部放到后台队列 + 按屏幕尺寸降采样
/// 目的：大图不全量进内存、不占主线程，翻页才不卡
enum FnImageCodec {

    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])

    /// 只读图片头判断类型，给诊断用
    static func kind(_ data: Data) -> String {
        let b = [UInt8](data.prefix(12))
        guard b.count >= 4 else { return "数据太短" }
        if b[0] == 0xFF, b[1] == 0xD8, b[2] == 0xFF { return "JPEG" }
        if b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E, b[3] == 0x47 { return "PNG" }
        if b[0] == 0x47, b[1] == 0x49, b[2] == 0x46 { return "GIF" }
        if b[0] == 0x42, b[1] == 0x4D { return "BMP" }
        if b.count >= 12, b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46,
           b[8] == 0x57, b[9] == 0x45, b[10] == 0x42, b[11] == 0x50 { return "WebP" }
        if b.count >= 12, b[4] == 0x66, b[5] == 0x74, b[6] == 0x79, b[7] == 0x70 { return "HEIC/AVIF" }
        return "未知（开头 " + b.prefix(4).map { String(format: "%02X", $0) }.joined(separator: " ") + "）"
    }

    /// 只靠头部字节能拿到图片原始宽高（不解全图），用来提前把页高算准
    static func size(of data: Data) -> CGSize? {
        guard !data.isEmpty else { return nil }
        let src = CGImageSourceCreateIncremental(nil)
        CGImageSourceUpdateData(src, data as CFData, false)
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int, w > 4, h > 4 else { return nil }
        return CGSize(width: CGFloat(w), height: CGFloat(h))
    }

    /// 同步解码（调用方负责不在主线程）
    /// - `maxPixel`：最长边像素上限（普通页的控制手段）
    /// - `minWidth`：保证「像素宽」至少这么宽。条漫动辄 1280×7468，只按最长边限会把它压成
    ///   700 多宽，摊到屏幕上就是糊的，所以高度优先的场景要按宽度算。
    /// - `maxArea`：像素总量上限（内存兜底），宽高再大也不超过它
    static func decode(_ data: Data, maxPixel: CGFloat, minWidth: CGFloat = 0,
                       maxArea: CGFloat = 12_000_000, enhance: FnEnhance) -> UIImage? {
        guard !data.isEmpty else { return nil }
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        var thumbPixel = max(maxPixel, 320)
        // 先读图片头拿到真宽高，把「宽度必须够」和「像素总量封顶」一起折进最长边
        if minWidth > 1, let sz = size(of: data), sz.width > 4 {
            let ratio = max(0.05, sz.height / sz.width)
            let needLong = minWidth * max(ratio, 1.0)      // 想做到 minWidth 宽，最长边至少要这么长
            let areaLong = sqrt(maxArea * max(ratio, 1.0)) // 像素总量封顶对应的最长边
            thumbPixel = min(max(thumbPixel, needLong), max(areaLong, 640))
        } else {
            thumbPixel = min(maxPixel, 4096)
        }
        thumbPixel = min(thumbPixel, 9000)
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        var thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        if thumb == nil {
            // 有些老格式缩略图失败，退回整图
            thumb = CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
        guard var cg = thumb else { return nil }
        if enhance.active,
           let up = enhanceImage(cg, scale: enhance.scale, denoise: enhance.denoise,
                                 minWidth: max(minWidth, 1)) {
            cg = up
        }
        return UIImage(cgImage: cg)
    }

    /// 异步解码：不占主线程
    static func decodeAsync(_ data: Data, maxPixel: CGFloat, minWidth: CGFloat = 0,
                            enhance: FnEnhance) async -> UIImage? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: decode(data, maxPixel: maxPixel, minWidth: minWidth, enhance: enhance))
            }
        }
    }

    /// 对已经拿到的图（PDF 渲染页等）套同一套增强，保证每一页看起来是一致的
    /// - `minWidth`：这一页摊到屏幕上至少需要多宽的像素（小图才需要放大）
    static func applyEnhance(_ image: UIImage, _ e: FnEnhance, minWidth: CGFloat = 0) -> UIImage? {
        guard e.active, let cg = image.cgImage else { return image }
        guard let out = enhanceImage(cg, scale: e.scale, denoise: e.denoise, minWidth: minWidth) else {
            return image
        }
        return UIImage(cgImage: out, scale: image.scale, orientation: image.imageOrientation)
    }

    /// 给 AI 放大用的全图解码：最长边压到 maxSide，返回 CGImage
    static func decodeFull(_ data: Data, maxSide: CGFloat) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxSide, 320),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        if let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) { return thumb }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    /// 画质增强（v191 再调：干净 + 柔和 + 清楚）
    ///
    /// 上一版的问题（用户真机反馈）：字是清楚了，但画面发颗粒、线条旁边有脏东西。
    /// 原因：小图先被 lanczos 放大，JPEG 的压缩块噪点跟着被放大；紧接着 unsharp(半径 0.9 + 幅度偏高)
    /// 和 sharpenLuminance 又把这些噪点一起「提」了出来，于是白底上出现一圈灰脏边、色块里出现颗粒。
    ///
    /// 现在这条链路：（封顶）→ 放大 → 轻度降噪（去掉 JPEG 噪点/颗粒）→ 大半径小幅度锐化（提清晰但不出白边）
    /// 关键点：锐化半径给大（1.6–2.0），幅度给小（0.10 起），这样是「结构变实」而不是「颗粒变亮」；
    /// 并彻底去掉 sharpenLuminance（它是颗粒感的主要来源）。
    static func enhanceImage(_ cg: CGImage, scale: Double, denoise: Int,
                             minWidth: CGFloat = 0) -> CGImage? {
        let level = max(0, min(3, denoise))
        var img = CIImage(cgImage: cg)
        var w = CGFloat(cg.width)
        var h = CGFloat(cg.height)
        guard w > 4, h > 4 else { return cg }

        // 0) 工作分辨率封顶 1000 万像素
        let capPixels: CGFloat = 10_000_000
        if w * h > capPixels {
            let f = sqrt(capPixels / (w * h))
            if let out = lanczos(img, f) { img = out; w *= f; h *= f }
        }

        // 1) 放大：只放「明显比屏幕窄」的小图（640 宽的条漫放到 2 倍，才够铺满）
        let want = max(minWidth, 0)
        var upscaled = false
        if scale > 1.001, want > 1, w * 1.25 < want {
            var s = min(CGFloat(scale), want / w)
            let cap: CGFloat = 12_000_000
            if w * h * s * s > cap { s = sqrt(cap / (w * h)) }
            if s > 1.02 {
                // 普通 lanczos 会把 JPEG 的块噪点一起放大成颗粒；后面紧跟一步降噪把它洗掉
                if let out = lanczos(img, s) { img = out; w *= s; h *= s; upscaled = true }
            }
        }

        // 2) 降噪：放大过的页一定要降一次，把被放大的 JPEG 块噪点压掉；
        //    原尺寸的页只在 2 档以上动，干净的图不动它
        if upscaled || level >= 2 {
            let nr = CIFilter.noiseReduction()
            // 卷积/降噪会读到画面以外的像素，不夹紧的话外面是「透明黑」，
            // 最外一圈就会被拉暗 —— 表现出来就是每页底部多一条黑线
            nr.inputImage = img.clampedToExtent()
            // 放大过的用低强度（只洗噪点不糊线），未放大的按档位
            nr.noiseLevel = upscaled ? 0.010 : (0.005 * Float(level))
            nr.sharpness = 0.0          // 不在这里补锐化
            if let out = nr.outputImage { img = out }
        }

        // 3) 只留一点点结构锐化（幅度压到很低）——真正的清晰度交给后面的 AI 超分；
        //    这里给多了就是上一版那种「白底一圈灰脏边」
        let us = CIFilter.unsharpMask()
        us.inputImage = img.clampedToExtent()
        us.radius = upscaled ? 2.2 : 1.8
        us.intensity = 0.06 + 0.025 * Float(level)      // 0.06 / 0.085 / 0.11 / 0.135
        if let out = us.outputImage { img = out }

        // 出图必须裁成「整数像素」的矩形，并且先把边缘夹紧：
        // 放大后宽高是小数，createCGImage 若按小数范围出图，最外一行会采到画面外的透明黑，
        // 这一行落到阅读器里就是一条黑细线（开关画质增强才会出现，就是这么来的）
        let rect = CGRect(x: 0, y: 0,
                          width: max(1, w.rounded()), height: max(1, h.rounded()))
        guard rect.width > 1, rect.height > 1 else { return cg }
        if let done = ciContext.createCGImage(img.clampedToExtent(), from: rect) { return done }

        // 出图失败（多半是内存）：降级只做一次很轻的锐化，宁可轻一点，也不要一页有一页没有
        if let fallback = fallbackSharpen(cg, level: level) { return fallback }
        return cg
    }

    /// 轻量兜底：只做一次很轻的 unsharp，成功就返回，失败交给上层保留原图
    private static func fallbackSharpen(_ cg: CGImage, level: Int) -> CGImage? {
        let us = CIFilter.unsharpMask()
        us.inputImage = CIImage(cgImage: cg).clampedToExtent()
        us.radius = 1.6
        us.intensity = 0.09 + 0.03 * Float(level)
        guard let out = us.outputImage else { return nil }
        let r = CGRect(x: 0, y: 0, width: max(1, CGFloat(cg.width).rounded()),
                       height: max(1, CGFloat(cg.height).rounded()))
        guard r.width > 1, r.height > 1 else { return nil }
        return ciContext.createCGImage(out.clampedToExtent(), from: r)
    }

    private static func lanczos(_ img: CIImage, _ s: CGFloat) -> CIImage? {
        guard s > 0.001, abs(s - 1) > 0.001 else { return img }
        let lz = CIFilter.lanczosScaleTransform()
        // 缩放同样会采到画面外的像素：不夹紧，图像最外一圈会被混进透明黑
        lz.inputImage = img.clampedToExtent()
        lz.scale = Float(s)
        lz.aspectRatio = 1.0
        return lz.outputImage
    }
}
