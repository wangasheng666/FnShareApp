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
    static func decode(_ data: Data, maxPixel: CGFloat, enhance: FnEnhance) -> UIImage? {
        guard !data.isEmpty else { return nil }
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixel, 320),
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
    static func decodeAsync(_ data: Data, maxPixel: CGFloat, enhance: FnEnhance) async -> UIImage? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: decode(data, maxPixel: maxPixel, enhance: enhance))
            }
        }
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

    /// 画质增强：降噪 → Lanczos 放大 → 亮度锐化 → 重档 unsharp
    /// 全部走 Core Image + GPU，参数按档位递增，肉眼可见
    static func enhanceImage(_ cg: CGImage, scale: Double, denoise: Int) -> CGImage? {
        let level = max(0, min(3, denoise))
        var img = CIImage(cgImage: cg)

        // 1. 降噪（处理 JPEG 噪点、压缩块边缘）
        if level > 0 {
            let nr = CIFilter.noiseReduction()
            nr.inputImage = img
            nr.noiseLevel = 0.015 * Float(level) + 0.005
            nr.sharpness = 0.35 + 0.05 * Float(level)
            if let out = nr.outputImage { img = out }
        }

        // 2. 放大
        if scale > 1.001 {
            let lanczos = CIFilter.lanczosScaleTransform()
            lanczos.inputImage = img
            lanczos.scale = Float(scale)
            lanczos.aspectRatio = 1.0
            if let out = lanczos.outputImage { img = out } else { return nil }
        }

        // 3. 亮度锐化（线条更实，不容易出白边）
        let sl = CIFilter.sharpenLuminance()
        sl.inputImage = img
        sl.sharpness = 0.30 + 0.22 * Float(level)
        if let out = sl.outputImage { img = out }

        // 4. 重档再来一道 unsharp，专治发虚的扫图
        if level >= 2 {
            let us = CIFilter.unsharpMask()
            us.inputImage = img
            us.radius = 2.0 + 0.6 * Float(level - 2)
            us.intensity = 0.45 + 0.15 * Float(level - 2)
            if let out = us.outputImage { img = out }
        }

        let rect = img.extent
        guard rect.width > 1, rect.height > 1 else { return nil }
        return ciContext.createCGImage(img, from: rect)
    }
}
