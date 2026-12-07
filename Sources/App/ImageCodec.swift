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

    /// 画质增强（重写：先放大、再锐化；参数克制；任何一页都走同一条链路）
    ///
    /// 旧版三个毛病，也是「前后两页一清一糊」的根因：
    /// ① 先按小图锐化、最后再放大 —— 重采样把锐化出来的边缘又抹平了，字看着发虚；
    /// ② 降噪档位一开就把细笔画抹掉（noiseLevel 偏大 + sharpness 拉到 0.9）；
    /// ③ 超大图直接吃满内存，CIContext 出图失败就静默返回未增强的图 —— 于是有的页增强、有的页没增强。
    ///
    /// 现在：像素总量先封顶 → 只对「比屏幕还窄」的小图放大 → 再降噪 / 锐化（都在最终分辨率上做）
    /// → 出图失败还有一次降级兜底，保证增强开关打开时每一页都是同一种观感。
    /// - Parameters:
    ///   - minWidth: 这一页摊满屏需要的像素宽，用来判断「要不要放大」
    static func enhanceImage(_ cg: CGImage, scale: Double, denoise: Int,
                             minWidth: CGFloat = 0) -> CGImage? {
        let level = max(0, min(3, denoise))
        var img = CIImage(cgImage: cg)
        var w = CGFloat(cg.width)
        var h = CGFloat(cg.height)
        guard w > 4, h > 4 else { return cg }

        // 0) 工作分辨率封顶 1000 万像素：超了先等比缩下来，后面所有滤镜都在这上面算，内存和时间都可控
        let capPixels: CGFloat = 10_000_000
        if w * h > capPixels {
            let f = sqrt(capPixels / (w * h))
            if let out = lanczos(img, f) { img = out; w *= f; h *= f }
        }

        // 1) 放大放在最前面：只放「比屏幕窄很多」的小图，放完再锐化，笔画才是实的
        let want = max(minWidth, 0)
        if scale > 1.001, want > 1, w * 1.3 < want {
            var s = min(CGFloat(scale), want / w)
            let cap: CGFloat = 12_000_000
            if w * h * s * s > cap { s = sqrt(cap / (w * h)) }
            if s > 1.02, let out = lanczos(img, s) { img = out; w *= s; h *= s }
        }

        // 2) 降噪：只在中高档位很轻地用一点；sharpness 不给满，免得把线条一起抹平
        if level >= 2 {
            let nr = CIFilter.noiseReduction()
            nr.inputImage = img
            nr.noiseLevel = 0.0025 * Float(level)      // 0.005 / 0.0075
            nr.sharpness = 0.4
            if let out = nr.outputImage { img = out }
        }

        // 3) 细节锐化：半径固定 0.9px（最终分辨率下），幅度按档位小幅递增
        let us = CIFilter.unsharpMask()
        us.inputImage = img
        us.radius = 0.9
        us.intensity = 0.16 + 0.07 * Float(level)
        if let out = us.outputImage { img = out }

        // 4) 亮度锐化只留一丁点，给灰阶线稿提神，又不会出白边/发光
        let sl = CIFilter.sharpenLuminance()
        sl.inputImage = img
        sl.sharpness = 0.06 + 0.03 * Float(level)
        if let out = sl.outputImage { img = out }

        let rect = img.extent
        guard rect.width > 1, rect.height > 1 else { return cg }
        if let done = ciContext.createCGImage(img, from: rect) { return done }

        // 出图失败（多半是内存）：降级只做一次轻锐化，宁可轻一点，也不要一页有一页没有
        if let fallback = fallbackSharpen(cg, level: level) { return fallback }
        return cg
    }

    /// 轻量兜底：只做一次 unsharp，成功就返回，失败交给上层保留原图
    private static func fallbackSharpen(_ cg: CGImage, level: Int) -> CGImage? {
        let us = CIFilter.unsharpMask()
        us.inputImage = CIImage(cgImage: cg)
        us.radius = 0.9
        us.intensity = 0.14 + 0.05 * Float(level)
        guard let out = us.outputImage else { return nil }
        let r = out.extent
        guard r.width > 1, r.height > 1 else { return nil }
        return ciContext.createCGImage(out, from: r)
    }

    private static func lanczos(_ img: CIImage, _ s: CGFloat) -> CIImage? {
        guard s > 0.001, abs(s - 1) > 0.001 else { return img }
        let lz = CIFilter.lanczosScaleTransform()
        lz.inputImage = img
        lz.scale = Float(s)
        lz.aspectRatio = 1.0
        return lz.outputImage
    }
}
