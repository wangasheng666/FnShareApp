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
        if enhance.active, let up = enhanceImage(cg, scale: enhance.scale, denoise: enhance.denoise) {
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
    static func applyEnhance(_ image: UIImage, _ e: FnEnhance) -> UIImage? {
        guard e.active, let cg = image.cgImage else { return image }
        guard let out = enhanceImage(cg, scale: e.scale, denoise: e.denoise) else { return image }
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

    /// 画质增强（重建过一遍，重点：字不能糊）
    /// 旧版的问题：①降噪档位一开就把细笔画抹平；②先放大再连续两道锐化，
    /// 重采样 + 过冲把文字边缘糊成一团；③个别页因尺寸上限直接没走增强，前后两张反差明显。
    /// 现在：所有页（图片页、PDF 渲染页）都走这一条，工作分辨率固定上限，参数按档位只做小幅递增，
    /// 锐化只用「半径小、幅度轻」的 unsharp + 轻微亮度锐化，放大放在最后一步且放大后不再锐化。
    static func enhanceImage(_ cg: CGImage, scale: Double, denoise: Int) -> CGImage? {
        let level = max(0, min(3, denoise))
        var img = CIImage(cgImage: cg)

        // 0. 工作分辨率封顶：800 万像素，超过的相等比缩下来再算（大图增强本来也没多少意义，还会卡）
        let px = CGFloat(cg.width) * CGFloat(cg.height)
        let workCap: CGFloat = 8_000_000
        if px > workCap {
            let f = sqrt(workCap / px)
            let dz = CIFilter.lanczosScaleTransform()
            dz.inputImage = img
            dz.scale = Float(f)
            dz.aspectRatio = 1.0
            if let out = dz.outputImage { img = out }
        }

        // 1. 降噪：只在 2 档以上、很轻地用一点，sharpness 拉高保住笔画
        if level >= 2 {
            let nr = CIFilter.noiseReduction()
            nr.inputImage = img
            nr.noiseLevel = 0.004 * Float(level)       // 0.008 / 0.012
            nr.sharpness = 0.9                          // 尽量把降噪吃掉的高频补回来
            if let out = nr.outputImage { img = out }
        }

        // 2. 细节锐化：半径 1.1，幅度小；越档位只加一点点
        let us = CIFilter.unsharpMask()
        us.inputImage = img
        us.radius = 1.1
        us.intensity = 0.22 + 0.10 * Float(level)
        if let out = us.outputImage { img = out }

        // 3. 亮度锐化：只给一点，避免白边/发光
        let sl = CIFilter.sharpenLuminance()
        sl.inputImage = img
        sl.sharpness = 0.12 + 0.05 * Float(level)
        if let out = sl.outputImage { img = out }

        // 4. 放大放在最后：放大后不再锐化，重采样不会二次破坏文字
        if scale > 1.001 {
            let cur = img.extent.size
            let total: CGFloat = 20_000_000
            var s = CGFloat(min(scale, 2.0))
            if cur.width * cur.height * s * s > total {
                s = sqrt(total / (cur.width * cur.height))
            }
            if s > 1.001 {
                let lz = CIFilter.lanczosScaleTransform()
                lz.inputImage = img
                lz.scale = Float(s)
                lz.aspectRatio = 1.0
                if let out = lz.outputImage { img = out } else { return nil }
            }
        }

        let rect = img.extent
        guard rect.width > 1, rect.height > 1 else { return nil }
        return ciContext.createCGImage(img, from: rect)
    }
}
