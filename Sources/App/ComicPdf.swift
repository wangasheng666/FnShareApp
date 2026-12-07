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

    /// 落盘目标地址（还没落的时候也能先拿到，方便边下边写）
    static func target(_ key: String) -> URL {
        dir.appendingPathComponent(key + ".pdf")
    }

    /// 本地已经有这个 PDF 且大小一致（第二次打开就不用重下）
    static func existing(_ url: URL, size: Int64) -> Bool {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              let s = (a[.size] as? NSNumber)?.int64Value else { return false }
        return s == size
    }

    /// 落盘；已经落过且字节数一致就直接复用
    static func store(data: Data, key: String) -> URL? {
        let url = target(key)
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

    /// 这一页的原始尺寸（pt）——只读页面框，不渲染，几十页也是毫秒级
    static func pageSize(_ url: URL, page: Int) -> CGSize? {
        guard let doc = CGPDFDocument(url as CFURL),
              page >= 1, page <= doc.numberOfPages,
              let p = doc.page(at: page) else { return nil }
        var box = p.getBoxRect(.cropBox)
        if box.width < 2 || box.height < 2 { box = p.getBoxRect(.mediaBox) }
        guard box.width >= 2, box.height >= 2 else { return nil }
        return box.size
    }

    /// 高宽比：竖屏阅读按它算占位高度，比例一致就不会「一会儿大一会儿小」
    static func pageRatio(_ url: URL, page: Int) -> CGFloat? {
        guard let s = pageSize(url, page: page) else { return nil }
        let r = s.height / s.width
        guard r > 0.2, r < 8 else { return nil }
        return r
    }

    /// 渲染第 page 页（从 1 开始）
    /// - `minWidth`：保证渲染出来的像素宽至少这么宽（阅读时按屏幕宽度铺满，模糊就是因为宽度不够被拉伸）
    /// - `maxPixel`：长边上限，防止超大页把内存吃满
    static func render(_ url: URL, page: Int, maxPixel: CGFloat, minWidth: CGFloat = 0) -> UIImage? {
        guard let doc = CGPDFDocument(url as CFURL),
              page >= 1, page <= doc.numberOfPages,
              let p = doc.page(at: page) else { return nil }
        var box = p.getBoxRect(.cropBox)
        if box.width < 2 || box.height < 2 { box = p.getBoxRect(.mediaBox) }
        guard box.width >= 2, box.height >= 2 else { return nil }

        // 1) 按长边限制算一个比例；2) 按「页面宽度要够」再抬一次；3) 上限 4 倍，别无限放大
        let byLong: CGFloat = maxPixel / max(box.width, box.height)
        let byWidth: CGFloat = minWidth > 0 ? minWidth / box.width : 0
        let wanted = max(byLong, byWidth, 1.0)
        let floorScale: CGFloat = 3.0            // PDF 默认 72dpi，至少 ×3 才不发虚
        var scale = min(4.5, max(wanted, floorScale))

        var w = Int(box.width * scale)
        var h = Int(box.height * scale)
        // 兜底：像素总量别超过 ~4000 万
        let cap = 4096
        if w > cap || h > 8000 {
            let fit = min(CGFloat(cap) / CGFloat(w), CGFloat(8000) / CGFloat(h))
            scale *= fit
            w = Int(box.width * scale)
            h = Int(box.height * scale)
        }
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

/// 漫画页排序：让「第2话」排在「第10话」前面、「卷2」排在「卷10」前面，
/// 多级目录按层级比（第1卷/1.pdf → 第2卷/1.pdf → 第10卷/1.pdf）。
/// 中文数字（一、十二、三百）会被换算成数字再补零比较。
enum FnComicOrder {

    private static let cnDigits: [Character: Int] = [
        "零": 0, "〇": 0, "一": 1, "壹": 1, "二": 2, "两": 2, "贰": 2, "三": 3, "叁": 3,
        "四": 4, "肆": 4, "五": 5, "伍": 5, "六": 6, "陆": 6, "七": 7, "柒": 7,
        "八": 8, "捌": 8, "九": 9, "玖": 9
    ]
    private static let cnUnits: [Character: Int] = ["十": 10, "拾": 10, "百": 100, "佰": 100, "千": 1000, "仟": 1000]

    /// 一段中文数字 → 整数（支持"十二""三百零五""九十九"）
    private static func cnNumber(_ run: [Character]) -> Int {
        var section = 0
        var number = 0
        for ch in run {
            if let d = cnDigits[ch] {
                number = d
            } else if let unit = cnUnits[ch] {
                section += (number == 0 ? 1 : number) * unit
                number = 0
            }
        }
        return section + number
    }

    /// 生成可比较的字符串键：数字统一补成 6 位，路径分隔符压成空格
    static func key(_ name: String) -> String {
        let chars = Array(name.lowercased())
        var out = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.isNumber {
                var run = ""
                while i < chars.count, chars[i].isNumber {
                    run.append(chars[i])
                    i += 1
                }
                let v = Int(run) ?? 0
                out += String(format: "%06d", min(v, 999_999))
            } else if cnDigits[c] != nil || cnUnits[c] != nil {
                var run: [Character] = []
                while i < chars.count, cnDigits[chars[i]] != nil || cnUnits[chars[i]] != nil {
                    run.append(chars[i])
                    i += 1
                }
                out += String(format: "%06d", min(cnNumber(run), 999_999))
            } else {
                out += (c == "/" || c == "\\") ? " " : String(c)
                i += 1
            }
        }
        return out
    }

    static func sorted(_ names: [String]) -> [String] {
        names.sorted { key($0) < key($1) }
    }
}
