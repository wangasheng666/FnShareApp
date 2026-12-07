import Foundation
import UIKit
import CoreGraphics

/// 页面里「真正有画面」的那块区域（归一化到页面宽高，原点左上）
struct FnPdfProbe {
    var nx: CGFloat
    var ny: CGFloat
    var nw: CGFloat
    var nh: CGFloat
    var pageW: CGFloat      // 页面显示宽（pt，已按 /Rotate 换过）
    var pageH: CGFloat

    /// 画面本身的高宽比（高 / 宽）
    var ratio: CGFloat {
        let w = nw * pageW
        let h = nh * pageH
        guard w > 1, h > 1 else { return 1.42 }
        return h / w
    }
}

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

    /// 这一页真正的显示尺寸（pt）——考虑 /Rotate 旋转，只读页面框不渲染，几十页也是毫秒级
    static func pageSize(_ url: URL, page: Int) -> CGSize? {
        guard let doc = CGPDFDocument(url as CFURL),
              page >= 1, page <= doc.numberOfPages,
              let p = doc.page(at: page) else { return nil }
        var box = p.getBoxRect(.cropBox)
        if box.width < 2 || box.height < 2 { box = p.getBoxRect(.mediaBox) }
        guard box.width >= 2, box.height >= 2 else { return nil }
        // 有些 PDF 是横向排版靠 /Rotate 90 立起来的，这里必须把宽高换过来，
        // 否则占位比例和渲染出来的图对不上 → 页面两侧留大黑边、看起来「图变窄了」
        let rot = normalizedRotation(p)
        return rot % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
    }

    private static func normalizedRotation(_ p: CGPDFPage) -> Int {
        let r = Int(p.rotationAngle) % 360
        return r < 0 ? r + 360 : r
    }

    /// 高宽比：竖屏阅读按它算占位高度，比例一致就不会「一会儿大一会儿小」
    static func pageRatio(_ url: URL, page: Int) -> CGFloat? {
        guard let s = pageSize(url, page: page) else { return nil }
        let r = s.height / s.width
        guard r > 0.2, r < 8 else { return nil }
        return r
    }

    // MARK: - 画面边界探测（白色页边裁掉）

    private static let probeLock = NSLock()
    private static var probeCache: [String: FnPdfProbe] = [:]

    private static func probeKey(_ url: URL, _ page: Int) -> String { "\(url.path)#\(page)" }

    /// 已经探过的直接拿，没探过返回 nil（给布局用，不能在这里现场渲染）
    static func probeReady(_ url: URL, page: Int) -> FnPdfProbe? {
        probeLock.lock()
        defer { probeLock.unlock() }
        return probeCache[probeKey(url, page)]
    }

    /// 探这一页「画面在页面里的位置」：低分辨率画一遍 + 扫白边，几十毫秒
    static func probe(_ url: URL, page: Int) -> FnPdfProbe? {
        let k = probeKey(url, page)
        probeLock.lock()
        let hit = probeCache[k]
        probeLock.unlock()
        if let hit { return hit }
        guard let made = makeProbe(url, page: page) else { return nil }
        probeLock.lock()
        probeCache[k] = made
        probeLock.unlock()
        return made
    }

    private static func makeProbe(_ url: URL, page: Int) -> FnPdfProbe? {
        guard let doc = CGPDFDocument(url as CFURL),
              page >= 1, page <= doc.numberOfPages,
              let p = doc.page(at: page) else { return nil }
        var box = p.getBoxRect(.cropBox)
        if box.width < 2 || box.height < 2 { box = p.getBoxRect(.mediaBox) }
        let rot = normalizedRotation(p)
        let dispW = rot % 180 == 0 ? box.width : box.height
        let dispH = rot % 180 == 0 ? box.height : box.width
        guard dispW > 2, dispH > 2 else { return nil }

        // 探测图跟页面保持同一比例（超高条漫就把宽一起缩小），
        // 这样位图坐标归一化后能直接当「页面坐标」用，不会被留白影响
        var pw = 240.0
        var ph = 240.0 * dispH / dispW
        let capH = 6000.0
        if ph > capH {
            ph = capH
            pw = capH * dispW / dispH
        }
        let pwI = max(8, Int(pw.rounded()))
        let phI = max(8, Int(ph.rounded()))
        guard let cg = CGContext(data: nil, width: pwI, height: phI, bitsPerComponent: 8, bytesPerRow: 0,
                                 space: CGColorSpaceCreateDeviceRGB(),
                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        cg.setFillColor(UIColor.white.cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: pwI, height: phI))
        let t = p.getDrawingTransform(.cropBox, rect: CGRect(x: 0, y: 0, width: pwI, height: phI),
                                     rotate: Int32(rot), preserveAspectRatio: true)
        cg.concatenate(t)
        cg.drawPDFPage(p)
        guard let img = cg.makeImage() else {
            return FnPdfProbe(nx: 0, ny: 0, nw: 1, nh: 1, pageW: dispW, pageH: dispH)
        }
        let b = contentBox(img)
        return FnPdfProbe(nx: b.minX, ny: b.minY, nw: b.width, nh: b.height,
                          pageW: dispW, pageH: dispH)
    }

    /// 扫出「非白」像素的包围盒（归一化，原点左上）；整页都是白的就返回整页
    /// v193：改成按「亮度 + 彩度」判断，不再用 RGB 直接加和。
    /// 上一版阈值是 RGB 之和 < 740，结果页面上的淡黄色水印（aPP 这种）也被算成内容，
    /// 包围盒被一路撑到页宽 —— 摊到屏幕上就变成「白纸中间一小块图」。现在淡彩/浅黄一律当白。
    static func contentBox(_ cg: CGImage) -> CGRect {
        let w = cg.width, h = cg.height
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard w > 8, h > 8,
              let dp = cg.dataProvider?.data,
              let base = CFDataGetBytePtr(dp) else { return full }
        let bpr = cg.bytesPerRow
        let bpp = max(1, cg.bitsPerPixel / 8)
        guard bpp >= 3 else { return full }

        // 两档阈值：强墨（真线条/文字/深色画面）和弱墨（浅灰底纹）。
        // 先用强墨找包围盒，强墨太少（整页都是淡彩）再退回弱墨。
        func inkRows(_ limit: Int) -> ([Int], [Int]) {
            var rowMinX = [Int](repeating: w, count: h)
            var rowMaxX = [Int](repeating: -1, count: h)
            for y in 0..<h {
                let row = base.advanced(by: y * bpr)
                var xmin = w, xmax = -1
                for x in 0..<w {
                    let q = row.advanced(by: x * bpp)
                    let luma = (Int(q[0]) * 77 + Int(q[1]) * 150 + Int(q[2]) * 29) >> 8
                    if luma < limit {
                        if x < xmin { xmin = x }
                        if x > xmax { xmax = x }
                    }
                }
                rowMinX[y] = xmin
                rowMaxX[y] = xmax
            }
            return (rowMinX, rowMaxX)
        }

        let strong = inkRows(200)       // 淡黄/浅彩（亮度 230 上下）直接被排除
        var rows = strong
        // 强墨太稀（这页整体很淡）→ 退回弱墨再扫一遍
        let strongInk = strong.1.filter { $0 >= 0 }.count
        if Double(strongInk) < Double(h) * 0.06 {
            rows = inkRows(236)
        }
        let rowMinX = rows.0
        let rowMaxX = rows.1

        // 按「白行」切段：中间断开超过 1.2% 页高就算两段
        var segs: [(y0: Int, y1: Int, x0: Int, x1: Int)] = []
        var curY0 = -1, curY1 = -1, curX0 = w, curX1 = -1
        let gapRows = max(1, Int(Double(h) * 0.012))
        var blankRun = 0
        for y in 0..<h {
            if rowMaxX[y] >= rowMinX[y] {
                if curY0 < 0 { curY0 = y }
                curY1 = y
                curX0 = min(curX0, rowMinX[y])
                curX1 = max(curX1, rowMaxX[y])
                blankRun = 0
            } else if curY0 >= 0 {
                blankRun += 1
                if blankRun >= gapRows {
                    segs.append((curY0, curY1, curX0, curX1))
                    curY0 = -1; curY1 = -1; curX0 = w; curX1 = -1; blankRun = 0
                }
            }
        }
        if curY0 >= 0 { segs.append((curY0, curY1, curX0, curX1)) }
        guard !segs.isEmpty else { return full }

        // 丢掉「又矮又窄」的小段（水印、页脚小字），但要保留最大的那段
        let maxH = segs.map { $0.y1 - $0.y0 }.max() ?? 0
        let maxW = segs.map { $0.x1 - $0.x0 }.max() ?? 0
        let keep = segs.filter { s in
            let sh = s.y1 - s.y0, sw = s.x1 - s.x0
            if sh == maxH || sw == maxW { return true }
            // 高度不足页高 10% 且宽度不足页宽 45% → 视作水印/装饰
            return !(Double(sh) < Double(h) * 0.10 && Double(sw) < Double(w) * 0.45)
        }

        let minY = keep.map { $0.y0 }.min() ?? 0
        let maxY2 = keep.map { $0.y1 }.max() ?? (h - 1)
        let minX = keep.map { $0.x0 }.min() ?? 0
        let maxX2 = keep.map { $0.x1 }.max() ?? (w - 1)

        // 留一点点边，别把贴边的字/对话框切掉（比上一版更紧）
        let padX = CGFloat(w) * 0.003
        let padY = CGFloat(h) * 0.003
        let x0 = max(0, CGFloat(minX) - padX)
        let y0 = max(0, CGFloat(minY) - padY)
        let x1 = min(CGFloat(w), CGFloat(maxX2 + 1) + padX)
        let y1 = min(CGFloat(h), CGFloat(maxY2 + 1) + padY)
        let bw = (x1 - x0) / CGFloat(w)
        let bh = (y1 - y0) / CGFloat(h)
        guard bw > 0.05, bh > 0.05 else { return full }
        return CGRect(x: x0 / CGFloat(w), y: y0 / CGFloat(h), width: bw, height: bh)
    }

    // MARK: - 渲染

    /// 渲染第 page 页（从 1 开始）
    /// 关键点：
    /// 1. 只渲染「有画面」的那块（白边直接丢掉），画面宽度就按 `minWidth` 给足 ——
    ///    以前按整页白底渲染，1:6 的窄条摊满屏只剩七百多像素宽，看着又细又糊；
    /// 2. 用探到的画面包围盒做平移 + 位图裁剪，一张图不多占内存；
    /// 3. 参数 `maxPixel` 只为兼容旧调用保留，实际按宽度优先。
    static func render(_ url: URL, page: Int, maxPixel: CGFloat, minWidth: CGFloat = 0) -> UIImage? {
        guard let doc = CGPDFDocument(url as CFURL),
              page >= 1, page <= doc.numberOfPages,
              let p = doc.page(at: page) else { return nil }
        var box = p.getBoxRect(.cropBox)
        if box.width < 2 || box.height < 2 { box = p.getBoxRect(.mediaBox) }
        guard box.width >= 2, box.height >= 2 else { return nil }

        let rot = normalizedRotation(p)
        let dispW = rot % 180 == 0 ? box.width : box.height
        let dispH = rot % 180 == 0 ? box.height : box.width

        let pr = probe(url, page: page)
        let nx = min(max(pr?.nx ?? 0, 0), 0.96)
        let ny = min(max(pr?.ny ?? 0, 0), 0.96)
        let nw = min(max(pr?.nw ?? 1, 0.04), 1 - nx)
        let nh = min(max(pr?.nh ?? 1, 0.04), 1 - ny)

        let needW = max(minWidth, 1200)
        var cw = needW
        var ch = needW * (nh * dispH) / max(nw * dispW, 1)
        // 像素总量封顶（长条图一张几十 MB，内存会炸）
        let capArea: CGFloat = 11_000_000
        if cw * ch > capArea {
            let f = sqrt(capArea / (cw * ch))
            cw *= f
            ch *= f
        }
        cw = min(cw, 8192)
        ch = min(ch, 20000)
        let w = max(2, Int(cw.rounded()))
        let h = max(2, Int(ch.rounded()))

        guard let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                 space: CGColorSpaceCreateDeviceRGB(),
                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        cg.setFillColor(UIColor.white.cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // 先按整页画，再把画面那块平移到原点；位图范围外的部分自动被裁掉
        let fullW = CGFloat(w) / max(nw, 0.004)
        let fullH = CGFloat(h) / max(nh, 0.004)
        let t = p.getDrawingTransform(.cropBox,
                                     rect: CGRect(x: 0, y: 0, width: fullW, height: fullH),
                                     rotate: Int32(rot), preserveAspectRatio: true)
        cg.concatenate(t)
        cg.translateBy(x: -nx * fullW, y: -(1 - ny - nh) * fullH)
        cg.drawPDFPage(p)
        guard let cgImage = cg.makeImage() else { return nil }
        return UIImage(cgImage: cgImage)
    }

    static func wipe(_ url: URL?) {
        guard let url else { return }
        probeLock.lock()
        probeCache = probeCache.filter { !$0.key.hasPrefix(url.path + "#") }
        probeLock.unlock()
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
