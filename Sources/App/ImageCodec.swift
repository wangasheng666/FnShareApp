import Foundation
import UIKit
import ImageIO
import CoreImage
import CoreImage.CIFilterBuiltins

/// 图片解码：全部放到后台队列 + 按屏幕尺寸降采样
/// 目的：大图不全量进内存、不占主线程，翻页才不卡
enum FnImageCodec {

    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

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

    /// 同步解码（调用方负责不在主线程）
    static func decode(_ data: Data, maxPixel: CGFloat, enhance: Bool) -> UIImage? {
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
        if enhance, let up = enhanceImage(cg) { cg = up }
        return UIImage(cgImage: cg)
    }

    /// 异步解码：不占主线程
    static func decodeAsync(_ data: Data, maxPixel: CGFloat, enhance: Bool) async -> UIImage? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: decode(data, maxPixel: maxPixel, enhance: enhance))
            }
        }
    }

    /// 画质增强：Lanczos 放大 1.35 倍 + 轻度锐化（成本低，纯 CPU/GPU 现成滤镜）
    private static func enhanceImage(_ cg: CGImage) -> CGImage? {
        let input = CIImage(cgImage: cg)
        let w = input.extent.width, h = input.extent.height
        guard w > 1, h > 1 else { return nil }

        let scale = CIFilter.lanczosScaleTransform()
        scale.inputImage = input
        scale.scale = 1.35
        scale.aspectRatio = 1.0
        guard let scaled = scale.outputImage else { return nil }

        let sharpen = CIFilter.unsharpMask()
        sharpen.inputImage = scaled
        sharpen.radius = 1.6
        sharpen.intensity = 0.55
        guard let out = sharpen.outputImage else { return nil }

        return ciContext.createCGImage(out, from: out.extent)
    }
}
