import Foundation
import UIKit
import CoreGraphics

/// 有些漫画包整包不是图片，而是 PDF（一本一个 PDF，或者分卷好几个 PDF）。
/// 这里负责：把 PDF 从压缩包里落到本地缓存、数页数、把某一页渲染成图片。
enum FnComicPdf {

    static var dir: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("comicpdf", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// 稳定的文件名（同一路径每次算出来一样，第二次打开直接复用，不重复落盘）
    static func key(_ s: String) -> String {
        var h: UInt64 = 1469598103934665603
        for b in s.utf8 {
            h = (h ^ UInt64(b)) &* 1099511628211
        }
        return String(h, radix: 16)
    }

    /// 落盘；已经落过且字节数一致就直接复用
    static func store(data: Data, key: String) -> URL? {
        let url = dir.appendingPathComponent(key + ".pdf")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.intValue, size == data.count {
            return url
        }
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    static func pageCount(_ url: URL) -> Int {
        guard let doc = CGPDFDocument(url as CFURL) else { return 0 }
        return doc.numberOfPages
    }

    /// 渲染第 page 页（从 1 开始），长边压到 maxPixel 之内
    static func render(_ url: URL, page: Int, maxPixel: CGFloat) -> UIImage? {
        guard let doc = CGPDFDocument(url as CFURL),
              page >= 1, page <= doc.numberOfPages,
              let p = doc.page(at: page) else { return nil }
        var box = p.getBoxRect(.cropBox)
        if box.width < 2 || box.height < 2 { box = p.getBoxRect(.mediaBox) }
        guard box.width >= 2, box.height >= 2 else { return nil }

        let scale = min(3.0, max(1.0, maxPixel / max(box.width, box.height)))
        let w = Int(box.width * scale)
        let h = Int(box.height * scale)
        guard w > 0, h > 0, w <= 16000, h <= 16000 else { return nil }

        guard let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                 space: CGColorSpaceCreateDeviceRGB(),
                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        cg.setFillColor(UIColor.white.cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let t = p.getDrawingTransform(.cropBox,
                                     rect: CGRect(x: 0, y: 0, width: w, height: h),
                                     rotate: 0, preserveAspectRatio: true)
        cg.concatenate(t)
        cg.drawPDFPage(p)
        guard let cgImage = cg.makeImage() else { return nil }
        return UIImage(cgImage: cgImage)
    }

    static func wipe(_ url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
