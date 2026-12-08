import SwiftUI
import UIKit

// MARK: - ZIP 文件名编码选项

struct FnComicEncoding: Identifiable, Hashable {
    let id: String
    let title: String
    let group: String
    let enc: String.Encoding

    static func cf(_ v: UInt32) -> String.Encoding {
        let e = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(v)))
        return e.rawValue == 0 ? .utf8 : e
    }

    // CFStringEncoding 常用值
    static let vUTF7: UInt32 = 0x0B00
    static let vGB2312: UInt32 = 0x0630
    static let vGBK: UInt32 = 0x0631
    static let vGB18030: UInt32 = 0x0632
    static let vHZ: UInt32 = 0x0634
    static let vISO2022CN: UInt32 = 0x0636
    static let vBig5: UInt32 = 0x0A03
    static let vBig5HKSCS: UInt32 = 0x0A05
    static let vMacCN: UInt32 = 0x0A02
    static let vMacTW: UInt32 = 0x0A01
    static let vMacJP: UInt32 = 0x0901

    static let all: [FnComicEncoding] = [
        // Unicode
        .init(id: "ascii", title: "ascii", group: "Unicode", enc: .ascii),
        .init(id: "utf8", title: "utf-8", group: "Unicode", enc: .utf8),
        .init(id: "utf16", title: "utf-16", group: "Unicode", enc: .utf16),
        .init(id: "utf32", title: "utf-32", group: "Unicode", enc: .utf32),
        .init(id: "utf7", title: "utf-7", group: "Unicode", enc: cf(vUTF7)),
        .init(id: "utf16be", title: "utf-16be", group: "Unicode", enc: .utf16BigEndian),
        .init(id: "utf16le", title: "utf-16le", group: "Unicode", enc: .utf16LittleEndian),
        .init(id: "utf32be", title: "utf-32be", group: "Unicode", enc: .utf32BigEndian),
        .init(id: "utf32le", title: "utf-32le", group: "Unicode", enc: .utf32LittleEndian),
        // 中文
        .init(id: "gb2312", title: "gb2312", group: "中文", enc: cf(vGB2312)),
        .init(id: "gb18030", title: "gb18030", group: "中文", enc: cf(vGB18030)),
        .init(id: "gbk", title: "GBK 简体中文（DOS）", group: "中文", enc: cf(vGBK)),
        .init(id: "big5", title: "big5 繁体中文（DOS）", group: "中文", enc: cf(vBig5)),
        .init(id: "hz", title: "hz-gb-2312", group: "中文", enc: cf(vHZ)),
        .init(id: "big5hkscs", title: "big5-hkscs", group: "中文", enc: cf(vBig5HKSCS)),
        .init(id: "iso2022cn", title: "iso-2022-cn", group: "中文", enc: cf(vISO2022CN)),
        .init(id: "maccn", title: "简体中文（Mac）", group: "中文", enc: cf(vMacCN)),
        .init(id: "mactw", title: "繁体中文（Mac）", group: "中文", enc: cf(vMacTW)),
        // 日文
        .init(id: "eucjp", title: "euc-jp", group: "日文", enc: .japaneseEUC),
        .init(id: "sjis", title: "shift_jis", group: "日文", enc: .shiftJIS),
        .init(id: "sjisjp", title: "shift_jis 日语", group: "日文", enc: .shiftJIS),
        .init(id: "iso2022jp", title: "iso-2022-jp", group: "日文", enc: .iso2022JP),
        .init(id: "iso2022jp1", title: "iso-2022-jp-1", group: "日文", enc: .iso2022JP),
        .init(id: "iso2022jp2", title: "iso-2022-jp-2", group: "日文", enc: .iso2022JP),
        .init(id: "nextstep", title: "x-nextstep", group: "日文", enc: .nextstep),
        .init(id: "macjp", title: "日语（Mac）", group: "日文", enc: cf(vMacJP)),
        // 韩文
        .init(id: "euckr", title: "euc-kr", group: "韩文", enc: cf(0x0940)),
        .init(id: "iso2022kr", title: "iso-2022-kr", group: "韩文", enc: cf(0x0A04)),
        .init(id: "cp949", title: "cp949 韩语（DOS）", group: "韩文", enc: cf(0x0422)),
        .init(id: "mackr", title: "韩语（Mac）", group: "韩文", enc: cf(0x0003))
    ]

    static var defaultEncoding: FnComicEncoding { all.first { $0.id == "gb18030" } ?? all[1] }
    static func find(_ id: String) -> FnComicEncoding { all.first { $0.id == id } ?? defaultEncoding }
}

// MARK: - 漫画数据

@MainActor
final class ComicModel: ObservableObject {
    let server: ServerConfig
    let password: String
    let item: FileItem

    @Published var loading = true
    @Published var status = "正在读取压缩包…"
    @Published var error: String?
    @Published var errorDetail: String?
    @Published var pages: [String] = []          // 解出来的图片名（已排序）
    @Published var needsPassword = false
    @Published var passwordError: String?
    @Published var passwordHint: String?         // 密码面板下面那行小字：卡在哪一步
    @Published var diag: [String] = []
    @Published var pageErrors: [Int: String] = [:]
    @Published var reloadToken = 0
    @Published var enhancedTick = 0
    @Published var progress: Double = 0

    var archive: FnAnyArchive?
    private var allEntries: [FnZipArchive.Entry] = []
    /// 每一页的来源：压缩包里的图片，或者某个 PDF 的某一页（PDF 页按 PDF 名顺序展开）
    enum PageSource {
        case image(FnZipArchive.Entry)
        case pdf(url: URL, page: Int, name: String)
    }
    private(set) var sources: [PageSource] = []
    /// PDF 从压缩包里落到本地后的地址 / 页数（按条目序号索引）
    private var pdfFiles: [Int: URL] = [:]
    private var pdfPages: [Int: Int] = [:]
    var zipPassword: String?
    var enhance = FnEnhance()
    var targetPixel: CGFloat = 2400

    var cache: [Int: UIImage] = [:]
    var aiCache: [Int: UIImage] = [:]
    /// 每页高宽比：占位高度用它，图片到货后高度不变 → 上下滑动不跳画
    var ratios: [Int: CGFloat] = [:]
    /// 每页「原始文件」的像素尺寸（图片读文件头、PDF 读页面框），给控制层显示分辨率用
    @Published var srcSizes: [Int: CGSize] = [:]
    /// 每页原始字节数（只对压缩包里的图片有意义）
    @Published var srcBytes: [Int: Int] = [:]
    /// 每页原始格式（JPEG / PNG / PDF …）
    @Published var srcKinds: [Int: String] = [:]
    private(set) var lastRatio: CGFloat = 1.42
    private var aiRunning: Set<Int> = []
    private var aiQueued: Set<Int> = []
    private var origCache: [Int: UIImage] = [:]
    private var fetching: Set<Int> = []
    private let trace = FnZipTrace()

    init(server: ServerConfig, password: String, item: FileItem) {
        self.server = server
        self.password = password
        self.item = item
    }

    // MARK: 诊断

    func note(_ s: String) {
        trace.add(s)
        diag = trace.lines
    }

    private func syncDiag() { diag = trace.lines }

    var diagText: String {
        var head = [
            "文件：\(item.path)",
            "大小：\(item.size) 字节",
            "服务器：\(server.host):\(server.port)",
            "增强：\(enhance.title)，目标像素 \(Int(targetPixel))",
            "AI 模型：\(FnWaifu2x.statusText)",
            "——"
        ]
        head.append(contentsOf: trace.lines.isEmpty ? ["（还没有日志）"] : trace.lines)
        return head.joined(separator: "\n")
    }

    // MARK: 解锁

    func unlock(_ pwd: String, encoding: FnComicEncoding) async {
        let p = pwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else {
            passwordError = "密码不能为空"
            return
        }
        loading = true
        status = "正在验证密码…"
        passwordError = nil
        passwordHint = nil
        // RAR / 7Z 可能是整包加密（连目录都读不到），这时才第一次带着密码打开
        if archive == nil {
            do {
                archive = try await FnAnyArchive.open(server: server, password: password, path: item.path,
                                                       size: item.size, trace: trace, archivePassword: p)
                allEntries = archive?.entries ?? []
                refresh(encoding: encoding)
                note("带密码打开成功，条目 \(allEntries.count) 个")
            } catch {
                loading = false
                passwordError = "密码不对，再试一次"
                passwordHint = error.localizedDescription
                needsPassword = true
                syncDiag()
                return
            }
        }
        guard let z = archive else { return }
        // 先把图片条目挑出来，验证时用真正的一张图，别拿 index.html 去验
        if sources.isEmpty { refresh(encoding: encoding) }
        note("开始验证密码（长度 \(p.count)）")

        let result = await verify(password: p, in: z)
        syncDiag()
        switch result {
        case .ok:
            zipPassword = p
            // 记住密码，列表里这个包的封面也要靠它去取第一张图
            FnZipPassword.save(p, path: item.path)
            needsPassword = false
            await load(encoding: encoding)
        case .wrong(let why):
            zipPassword = nil
            loading = false
            passwordError = "密码不对，再试一次"
            passwordHint = why
            needsPassword = true
        case .aesUnsupported:
            loading = false
            needsPassword = false
            error = "这个压缩包用了少见的加密方式，当前版本解不开"
            errorDetail = trace.lines.last
        case .failed(let why):
            zipPassword = nil
            loading = false
            passwordError = "读取失败，再试一次"
            passwordHint = why
            needsPassword = true
        }
    }

    private enum VerifyResult {
        case ok
        case wrong(String)
        case aesUnsupported
        case failed(String)
    }

    /// 验证密码用的条目：优先图片，其次 PDF（整包都是 PDF 的包），最后随便一个
    private func firstVerifiableEntry() -> FnZipArchive.Entry? {
        func ext(_ e: FnZipArchive.Entry) -> String {
            (String(decoding: e.rawName, as: UTF8.self) as NSString).pathExtension.lowercased()
        }
        if let e = allEntries.first(where: { MediaKind.isImage(ext($0)) }) { return e }
        if let e = allEntries.first(where: { ext($0) == "pdf" }) { return e }
        return allEntries.first
    }

    /// 只读第一张图来验证密码，不用等整包
    private func verify(password pwd: String, in z: FnAnyArchive) async -> VerifyResult {
        let e = firstVerifiableEntry()
        guard let e else { return .ok }
        note("验证用条目：\(String(decoding: e.rawName, as: UTF8.self))（\(e.cryptoName)）")
        do {
            let data = try await z.read(e, password: pwd)
            note("验证读取出 \(data.count) 字节，图片格式 \(FnImageCodec.kind(data))")
            if data.isEmpty { return .failed("读出来是 0 字节") }
            // 整包都是 PDF 时，拿 PDF 验密码：能解密 + 文件头是 %PDF 就算对
            if data.prefix(4) == Data([0x25, 0x50, 0x44, 0x46]) {
                note("验证条目是 PDF，文件头正常（\(data.count) 字节）")
                return .ok
            }
            let img = await FnImageCodec.decodeAsync(data, maxPixel: 900, enhance: FnEnhance())
            if img == nil {
                return .failed("解密解压都成功，但图片解不开（\(FnImageCodec.kind(data))）")
            }
            return .ok
        } catch let err as FnZipArchive.ZipError {
            note("验证失败：\(err.errorDescription ?? "未知")")
            switch err {
            case .wrongPassword, .aesWrongPassword, .aesAuth:
                return .wrong("校验没通过：\(err.errorDescription ?? "")")
            case .encrypted:
                return .wrong("这个条目仍被标记为加密")
            case .cipher:
                return .aesUnsupported
            case .shortData(let got, let need):
                return .failed("数据不完整：读到 \(got) / 需要 \(need) 字节")
            case .inflate:
                return .failed("解密成功但解压失败（数据可能损坏）")
            case .badFormat:
                return .failed("条目结构异常（本地头不是 PK\\x03\\x04）")
            case .wrongFileType(let t):
                return .failed(t)
            case .notFound, .unsupported, .zip64:
                return .failed(err.errorDescription ?? "读取失败")
            }
        } catch {
            return .failed("网络/读取异常：\(error.localizedDescription)")
        }
    }

    // MARK: 加载

    func load(password pwd: String? = nil, encoding: FnComicEncoding) async {
        if let pwd, !pwd.isEmpty { zipPassword = pwd }
        // 没传密码就用上次记住的（第二本起免输）
        if zipPassword == nil { zipPassword = FnZipPassword.stored(item.path) }
        if archive == nil {
            loading = true
            error = nil
            errorDetail = nil
            status = "正在读取压缩包目录…"
            note("打开 \(item.path)")
            guard item.size > 0 else {
                error = "读不到文件大小"
                errorDetail = "列表里的 size 是 0，回上一页下拉刷新再试"
                loading = false
                return
            }
            let opened: FnAnyArchive
            do {
                opened = try await FnAnyArchive.open(server: server, password: password, path: item.path,
                                                      size: item.size, trace: trace,
                                                      archivePassword: zipPassword) { p in
                    Task { @MainActor in self.status = "正在准备压缩包 \(Int(p * 100))%…" }
                }
            } catch FnZipArchive.ZipError.encrypted {
                self.needsPassword = true
                self.loading = false
                self.status = ""
                syncDiag()
                return
            } catch {
                self.error = "打不开压缩包"
                self.errorDetail = error.localizedDescription
                self.loading = false
                syncDiag()
                return
            }
            archive = opened
            syncDiag()
        }
        guard let z = archive else { return }
        allEntries = z.entries.filter { !$0.isDirectory }
        guard !allEntries.isEmpty else {
            error = "压缩包里没有文件"
            errorDetail = "目录能读到，但条目全是文件夹"
            loading = false
            return
        }
        let encs = allEntries.filter { $0.isEncrypted }
        note("非目录条目 \(allEntries.count) 个，加密 \(encs.count) 个")

        if !encs.isEmpty && (zipPassword ?? "").isEmpty {
            needsPassword = true
            loading = false
            syncDiag()
            return
        }
        await preparePDFs(encoding: encoding)
        refresh(encoding: encoding)
        guard !sources.isEmpty else {
            let hasPDF = allEntries.contains {
                (name(of: $0, encoding: encoding) as NSString).pathExtension.lowercased() == "pdf"
            }
            if hasPDF {
                error = "压缩包里的 PDF 打不开"
                errorDetail = "压缩包里有 PDF，但一页都没读出来（可能带密码、已损坏，或者不是真正的 PDF）。详细日志见「诊断信息」。"
            } else {
                error = "压缩包里没有图片，也没有 PDF"
                errorDetail = "识别到 \(allEntries.count) 个条目，但按当前编码没有一条是图片或 PDF（可以换编码试试）"
            }
            loading = false
            return
        }
        // 试读第一张，确认密码对不对
        if !encs.isEmpty {
            let first = await fetchPage(index: 0, silent: true)
            syncDiag()
            if first == nil {
                needsPassword = true
                error = nil
                passwordError = "密码不对，再试一次"
                passwordHint = pageErrors[0] ?? trace.lines.last
                cache.removeAll()
                zipPassword = nil
                loading = false
                return
            }
        }
        needsPassword = false
        error = nil
        errorDetail = nil
        loading = false
        prefetch(0)
    }

    /// 把压缩包里的 PDF 落到本地缓存并数页数
    /// - 分块流式落盘：几百 MB 的 PDF 也不会把内存打爆
    /// - 本地已有同名同大小的就不重下（第二次打开秒进）
    private func preparePDFs(encoding: FnComicEncoding) async {
        guard let z = archive else { return }
        let pdfs = allEntries.filter {
            let n = name(of: $0, encoding: encoding).lowercased()
            return (n as NSString).pathExtension == "pdf" && !n.hasPrefix("__macosx") && !n.contains("/.")
        }
        guard !pdfs.isEmpty else { return }
        status = "压缩包里是 PDF，正在准备（共 \(pdfs.count) 个）…"
        note("发现 \(pdfs.count) 个 PDF 条目，开始准备")

        for (i, e) in pdfs.enumerated() {
            if pdfFiles[e.index] != nil { continue }
            let nm = name(of: e, encoding: encoding)
            let label = pdfs.count > 1 ? "\(i + 1)/\(pdfs.count)" : ""
            status = "正在准备 PDF \(label)：\(nm)"
            let key = FnComicPdf.key(item.path + "#" + nm + "#\(e.uncompSize)")
            let url = FnComicPdf.target(key)

            // 本地已经有了，直接数页数
            if FnComicPdf.existing(url, size: e.uncompSize) {
                let n = FnComicPdf.pageCount(url)
                if n > 0 {
                    pdfFiles[e.index] = url
                    pdfPages[e.index] = n
                    note("PDF「\(nm)」本地已缓存，\(n) 页")
                    continue
                }
                FnComicPdf.wipe(url)   // 缓存坏了，删掉重下
            }

            do {
                var lastStage = -1
                try await z.export(e, to: url, password: zipPassword) { p in
                    let pct = min(100, max(0, Int(p * 100)))
                    let stage = pct / 10
                    guard stage != lastStage else { return }
                    lastStage = stage
                    Task { @MainActor [weak self] in
                        self?.status = "正在准备 PDF \(label)（\(pct)%）：\(nm)"
                    }
                }
                let n = FnComicPdf.pageCount(url)
                pdfFiles[e.index] = url
                pdfPages[e.index] = n
                if n > 0 {
                    note("PDF「\(nm)」\(e.uncompSize) 字节，\(n) 页")
                } else {
                    note("PDF「\(nm)」读不出页数（可能损坏、或带密码）→ 这个 PDF 会跳过")
                }
            } catch {
                note("PDF「\(nm)」读取失败：\(error.localizedDescription)")
                FnComicPdf.wipe(url)
            }
        }
    }

    func refresh(encoding: FnComicEncoding) {
        // 图片和 PDF 一起按名字自然排序（1、2、10 这种按数字比，PDF 一本接一本）
        var items: [FnZipArchive.Entry] = []
        for e in allEntries {
            let n = name(of: e, encoding: encoding).lowercased()
            if n.hasPrefix("__macosx") || n.contains("/.") { continue }
            let ext = (n as NSString).pathExtension
            if MediaKind.isImage(ext) || (ext == "pdf" && pdfFiles[e.index] != nil) {
                items.append(e)
            }
        }
        items.sort { FnComicOrder.key(name(of: $0, encoding: encoding)) < FnComicOrder.key(name(of: $1, encoding: encoding)) }

        var out: [PageSource] = []
        var names: [String] = []
        var pdfCount = 0
        var pdfPageTotal = 0
        var imgCount = 0
        for e in items {
            let n = name(of: e, encoding: encoding)
            let ext = (n as NSString).pathExtension.lowercased()
            if ext == "pdf", let url = pdfFiles[e.index] {
                let count = max(0, pdfPages[e.index] ?? 0)
                guard count > 0 else { continue }
                pdfCount += 1
                pdfPageTotal += count
                for p in 1...count {
                    out.append(.pdf(url: url, page: p, name: n))
                    names.append(count > 1 ? "\(n) · \(p)/\(count)" : n)
                }
            } else {
                imgCount += 1
                out.append(.image(e))
                names.append(n)
            }
        }
        sources = out
        pages = names
        cache.removeAll()
        pageErrors.removeAll()
        ratios.removeAll()
        srcSizes.removeAll()
        srcBytes.removeAll()
        srcKinds.removeAll()
        lastRatio = 1.42
        // PDF 页：先探「画面真实比例」（页面白边很宽时按页面框算会显得又窄又跳），
        // 前几页现场探（每页十几毫秒，加载页里做掉），后面的由 scanRatios 在视野外补
        var probed = 0
        for (i, s) in out.enumerated() {
            guard case .pdf(let url, let page, _) = s else { continue }
            var r: CGFloat?
            if probed < 6 {
                if let pr = FnComicPdf.probe(url, page: page) { r = pr.ratio; probed += 1 }
            } else if let pr = FnComicPdf.probeReady(url, page: page) {
                r = pr.ratio
            }
            if r == nil { r = FnComicPdf.pageRatio(url, page: page) }
            if let r { ratios[i] = r }
            if let sz = FnComicPdf.pageSize(url, page: page) {
                srcSizes[i] = sz
                srcKinds[i] = "PDF 页面框"
            }
        }
        var tail = "图片 \(imgCount) 张"
        if pdfCount > 0 { tail += "，PDF \(pdfCount) 个共 \(pdfPageTotal) 页" }
        note("按 \(encoding.title) 识别出 \(sources.count) 页（\(tail)，已按文件名顺序排好）")
    }

    func name(of e: FnZipArchive.Entry, encoding: FnComicEncoding) -> String {
        if let s = String(data: Data(e.rawName), encoding: encoding.enc), !s.isEmpty { return s }
        if let s = String(data: Data(e.rawName), encoding: .utf8) { return s }
        return String(decoding: e.rawName, as: UTF8.self)
    }

    func setEnhance(_ s: FnEnhance) {
        guard enhance != s else { return }
        enhance = s
        cache.removeAll()
        aiCache.removeAll()
        aiRunning.removeAll()
        aiQueued.removeAll()
        origCache.removeAll()
        pageErrors.removeAll()
        reloadToken += 1
        enhancedTick += 1
        note("画质增强改为：\(s.title)，清空缓存重解")
    }

    func image(at index: Int) async -> UIImage? {
        if let hit = cache[index] { return hit }
        guard sources.indices.contains(index) else { return nil }
        let img = await fetchPage(index: index)
        if let img { trimCache(around: index) }
        prefetch(index)
        return img
    }

    /// 长按对比用的原图（不增强，按屏幕尺寸解码，速度很快）
    func original(at index: Int) async -> UIImage? {
        if let hit = origCache[index] { return hit }
        guard sources.indices.contains(index) else { return nil }
        switch sources[index] {
        case .pdf(let url, let page, _):
            let px = targetPixel
            let minW = pdfMinWidth
            let img: UIImage? = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                FnComicPdf.render(url, page: page, maxPixel: px, minWidth: minW)
            }.value
            if let img { origCache[index] = img }
            return img
        case .image(let e):
            guard let z = archive,
                  let d = try? await z.read(e, password: zipPassword) else { return nil }
            let img = await FnImageCodec.decodeAsync(d, maxPixel: targetPixel, minWidth: decodeMinWidth, enhance: FnEnhance())
            if let img { origCache[index] = img }
            return img
        }
    }

    func retry(index: Int) async -> UIImage? {
        pageErrors[index] = nil
        cache[index] = nil
        guard sources.indices.contains(index) else { return nil }
        return await fetchPage(index: index)
    }

    /// 按页取图：图片条目走原来的解码，PDF 页当场渲染
    private func fetchPage(index: Int, silent: Bool = false) async -> UIImage? {
        guard sources.indices.contains(index) else { return nil }
        switch sources[index] {
        case .image(let e):
            return await fetchEntry(e, index: index, silent: silent)
        case .pdf(let url, let page, let nm):
            let minW = pdfMinWidth
            let enh = enhance
            var lastReason = ""
            for attempt in 0..<2 {
                let rendered: UIImage? = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                    guard let base = FnComicPdf.render(url, page: page, maxPixel: 0, minWidth: minW) else { return nil }
                    // PDF 页跟图片页用同一套增强，不然翻页时一页清一页糊
                    return FnImageCodec.applyEnhance(base, enh, minWidth: minW)
                }.value
                if let img = rendered {
                    pageErrors[index] = nil
                    srcSizes[index] = CGSize(width: img.size.width, height: img.size.height)
                    srcKinds[index] = "PDF"
                    remember(img, index: index)
                    if enh.active { startAI(index: index, image: img) }
                    if !silent {
                        note("第 \(index + 1) 页就绪（PDF「\(nm)」第 \(page) 页，\(Int(img.size.width))×\(Int(img.size.height))）")
                    }
                    return img
                }
                lastReason = "PDF 渲染不出来（第 \(page) 页）"
                note("第 \(index + 1) 页失败（第 \(attempt + 1) 次）：\(lastReason)")
                if attempt == 0 { try? await Task.sleep(nanoseconds: 300_000_000) }
            }
            pageErrors[index] = lastReason
            syncDiag()
            return nil
        }
    }

    /// 增强 2 倍时按 2 倍像素解码，否则放大没意义
    private var decodePixel: CGFloat {
        min(4096, targetPixel * CGFloat(max(1, enhance.scale)))
    }

    /// 解码要求的「最小像素宽」：按物理屏宽的 1.2 倍（再兜底 1200）
    /// 条漫是超长图，只按最长边限尺寸会把它压成几百像素宽，铺满屏就糊了
    private var decodeMinWidth: CGFloat {
        max(1200, UIScreen.main.bounds.width * UIScreen.main.scale * 1.2)
    }

    /// PDF 页渲染的最小像素宽：按屏幕宽度 3 倍取，再兜底 1700
    /// （宽度不够时会被 SwiftUI 按屏幕宽度拉伸，看起来就发虚）
    private var pdfMinWidth: CGFloat {
        max(1700, UIScreen.main.bounds.width * 3)
    }

    /// 只读这一张图对应的那段压缩数据（外加本地头 30 字节）
    private func fetchEntry(_ e: FnZipArchive.Entry, index: Int, silent: Bool = false) async -> UIImage? {
        guard let z = archive else { return nil }
        let pwd = zipPassword
        // 每页都走同一条增强链路（不再让个别页跳过，否则前后两张一真一假很跳）
        let mode = enhance
        let pixel = decodePixel
        let minW = decodeMinWidth
        var lastReason = ""
        for attempt in 0..<2 {
            do {
                let data = try await z.read(e, password: pwd)
                if let sz = FnImageCodec.size(of: data) {
                    srcSizes[index] = sz
                    srcKinds[index] = FnImageCodec.kind(data)
                }
                srcBytes[index] = data.count
                let img = await FnImageCodec.decodeAsync(data, maxPixel: pixel, minWidth: minW, enhance: mode)
                if let img {
                    pageErrors[index] = nil
                    remember(img, index: index)
                    // 增强开着就顺手起一次 AI 超分：先上预览，算完自己换成干净的那张
                    if mode.active { startAI(index: index, data: data) }
                    if !silent {
                        note("第 \(index + 1) 页就绪（\(data.count) 字节，\(FnImageCodec.kind(data))，\(Int(img.size.width))×\(Int(img.size.height))）")
                    }
                    return img
                }
                lastReason = "解出来 \(data.count) 字节，格式 \(FnImageCodec.kind(data))，但解码失败"
            } catch let err as FnZipArchive.ZipError {
                lastReason = err.errorDescription ?? "读取失败"
            } catch {
                lastReason = error.localizedDescription
            }
            note("第 \(index + 1) 页失败（第 \(attempt + 1) 次）：\(lastReason)")
            if attempt == 0 { try? await Task.sleep(nanoseconds: 300_000_000) }
        }
        pageErrors[index] = lastReason
        syncDiag()
        return nil
    }

    /// 后台跑 Waifu2x（anime 2 倍模型，降噪档位直接选模型）：完成一页就发一次通知，界面自己换图
    /// 这个是「画质增强」的真正主体 —— GPU 那条链路只做即时预览，干净柔和的线条靠它
    private func startAI(index: Int, data: Data) {
        guard enhance.active, aiCache[index] == nil, !aiRunning.contains(index) else { return }
        // 全图解码，但要够宽：这一页摊满屏至少要 targetPixel 宽，否则放大也没用
        let need = max(targetPixel, 1200)
        guard let cg = FnImageCodec.decodeFull(data, maxSide: max(need * 1.2, 2000)) else {
            note("第 \(index + 1) 页 AI 跳过：读不出像素")
            return
        }
        runAI(index: index, cg: cg)
    }

    /// PDF 页也走同一个 AI：拿刚渲染出来的画面直接放大
    private func startAI(index: Int, image: UIImage) {
        guard enhance.active, aiCache[index] == nil, !aiRunning.contains(index) else { return }
        guard let cg = image.cgImage else { return }
        runAI(index: index, cg: cg)
    }

    private func runAI(index: Int, cg: CGImage) {
        aiRunning.insert(index)
        let level = enhance.denoise
        aiQueued.insert(index)
        note("第 \(index + 1) 页开始 AI 超分（降噪 \(level)，源 \(cg.width)×\(cg.height)）")
        Task { [weak self] in
            guard let self else { return }
            // 模型推理很重，绝不能放主线程
            let pair = await Task.detached(priority: .userInitiated) {
                FnWaifu2x.shared.upscale(cg, denoise: level)
            }.value
            self.aiRunning.remove(index)
            self.aiQueued.remove(index)
            let (img, why) = pair
            if let img {
                // 2 倍之后如果还是比屏幕窄（超长条漫被像素上限压了一点），再补一次放大铺满
                var final = img
                let need = max(self.targetPixel, 1200)
                if img.size.width < need * 1.02,
                   let cgImg = img.cgImage,
                   let wider = self.lanczosToWidth(cgImg, width: need) {
                    final = UIImage(cgImage: wider)
                }
                self.aiCache[index] = final
                self.enhancedTick += 1
                self.note("第 \(index + 1) 页 AI 完成（\(why)）→ \(Int(final.size.width))×\(Int(final.size.height))")
                self.trimAI(around: index)
            } else {
                self.note("第 \(index + 1) 页 AI 失败：\(why)（保留预览版）")
            }
            self.syncDiag()
        }
    }

    /// 把一张图等比拉到指定像素宽（AI 输出还不够宽时补一次）
    private func lanczosToWidth(_ cg: CGImage, width: CGFloat) -> CGImage? {
        let w = CGFloat(cg.width)
        guard w > 1, width > w + 1 else { return cg }
        let s = width / w
        let lz = CIFilter.lanczosScaleTransform()
        // 夹紧边缘 + 按整数像素出图：否则最外一行会采到画面外的透明黑，页缝处就是一条黑线
        lz.inputImage = CIImage(cgImage: cg).clampedToExtent()
        lz.scale = Float(s)
        lz.aspectRatio = 1.0
        guard let out = lz.outputImage else { return nil }
        let h = CGFloat(cg.height)
        let rect = CGRect(x: 0, y: 0, width: max(1, (w * s).rounded()), height: max(1, (h * s).rounded()))
        let ctx = CIContext(options: [.useSoftwareRenderer: false])
        return ctx.createCGImage(out.clampedToExtent(), from: rect)
    }

    private func trimAI(around index: Int) {        guard aiCache.count > 6 else { return }
        let keep = Set([index, index - 1, index + 1, index + 2])
        aiCache = aiCache.filter { keep.contains($0.key) }
    }

    /// 预读后两页 + 前一页，滑过去就基本是现成的
    /// 记下这一页的高宽比，页面用固定高度占位，图片到货后不再改高度
    func remember(_ img: UIImage, index: Int) {
        guard img.size.width > 4 else { return }
        let r = img.size.height / img.size.width
        // 跟已知比例差得不多就不改占位高度，避免已经排好的版面被顶一下
        if let old = ratios[index], abs(old - r) < 0.02 { lastRatio = r; return }
        ratios[index] = r
        lastRatio = r
    }

    /// 还没有任何信息时用上一页的比例预测
    func ratio(for index: Int) -> CGFloat {
        ratios[index] ?? lastRatio
    }

    /// 控制层显示的文字：原始分辨率 + 格式 + 原始文件大小
    /// - 图片页：读文件头拿真像素（1280 × 7468 · JPG · 966.1 KB）
    /// - PDF 页：渲染前显示页面框点数，渲染后显示真正渲染出来的像素宽高
    func resolutionLabel(_ index: Int) -> String {
        var parts: [String] = []
        let kind = srcKinds[index] ?? ""
        if let s = srcSizes[index], s.width > 1, s.height > 1 {
            parts.append("\(Int(s.width.rounded())) × \(Int(s.height.rounded()))")
            if kind == "PDF 页面框" { parts.append("pt") }
            else if !kind.isEmpty { parts.append(kind) }
        } else if let img = cache[index] ?? aiCache[index], img.size.width > 1 {
            parts.append("\(Int(img.size.width.rounded())) × \(Int(img.size.height.rounded()))")
            if !kind.isEmpty { parts.append(kind) }
        }
        if let b = srcBytes[index], b > 0, kind != "PDF", kind != "PDF 页面框" {
            parts.append(b >= 1_048_576 ? String(format: "%.2f MB", Double(b) / 1_048_576)
                                        : String(format: "%.1f KB", Double(b) / 1024))
        }
        return parts.isEmpty ? "分辨率读取中…" : parts.joined(separator: " · ")
    }

    private var ratioQueue: [Int] = []
    private var ratioScanning = false
    private var ratioAsked: Set<Int> = []

    /// 后台预扫「当前页往下 25 页」的图片头拿宽高，页面进入视野前高度就是真值
    /// 只扫下面不扫上面：上面改动高度会把视口顶走
    func scanRatios(around index: Int) {
        guard archive != nil else { return }
        let lo = max(0, index + 3)
        let hi = min(sources.count - 1, index + 25)
        guard lo <= hi else { return }
        for j in lo...hi where ratios[j] == nil && !ratioAsked.contains(j) {
            ratioAsked.insert(j)
            ratioQueue.append(j)
        }
        pumpRatioScan()
    }

    private func pumpRatioScan() {
        guard !ratioScanning, let j = ratioQueue.first else { return }
        ratioQueue.removeFirst()
        ratioScanning = true
        Task { [weak self] in
            await self?.scanOneRatio(j)
            self?.ratioScanning = false
            self?.pumpRatioScan()
        }
    }

    private func scanOneRatio(_ j: Int) async {
        guard ratios[j] == nil, sources.indices.contains(j), let z = archive else { return }
        // PDF 页的比例来自「画面包围盒」，要低分辨率画一遍才知道，放后台做，别卡主线程
        if case .pdf(let url, let page, _) = sources[j] {
            let r = await Task.detached(priority: .utility) { () -> CGFloat? in
                FnComicPdf.probe(url, page: page)?.ratio
            }.value
            if let r { ratios[j] = r }
            return
        }
        guard case .image(let e) = sources[j] else { return }
        do {
            let d = try await z.readPrefix(e, password: zipPassword, maxBytes: 65536)
            guard let sz = FnImageCodec.size(of: d) else { return }
            let r = sz.height / sz.width
            if r > 0.2, r < 8 { ratios[j] = r }
            if srcSizes[j] == nil { srcSizes[j] = sz; srcKinds[j] = FnImageCodec.kind(d) }
        } catch {
            // 存储方式不支持前缀解（deflate/AES）就放弃，退回按上一页比例预测
        }
    }

    private func prefetch(_ i: Int) {
        // 只预读后两页 + 前一页：超长条漫一张几十 MB，读太多内存会炸
        for j in [i + 1, i + 2, i - 1] where sources.indices.contains(j) {
            if cache[j] != nil || fetching.contains(j) { continue }
            fetching.insert(j)
            Task { [weak self] in
                guard let self else { return }
                guard self.archive != nil else {
                    self.fetching.remove(j)
                    return
                }
                let pixel = self.decodePixel
                let minW = self.decodeMinWidth
                let enh = self.enhance
                var pic: UIImage?
                switch self.sources[j] {
                case .image(let e):
                    let pwd = self.zipPassword
                    if let z = self.archive, let d = try? await z.read(e, password: pwd) {
                        if let sz = FnImageCodec.size(of: d) {
                            self.srcSizes[j] = sz
                            self.srcKinds[j] = FnImageCodec.kind(d)
                        }
                        self.srcBytes[j] = d.count
                        pic = await FnImageCodec.decodeAsync(d, maxPixel: pixel, minWidth: minW, enhance: enh)
                    }
                case .pdf(let url, let page, _):
                    let minW2 = self.pdfMinWidth
                    pic = await Task.detached(priority: .utility) { () -> UIImage? in
                        guard let base = FnComicPdf.render(url, page: page, maxPixel: 0, minWidth: minW2) else { return nil }
                        return FnImageCodec.applyEnhance(base, enh, minWidth: minW2)
                    }.value
                }
                self.fetching.remove(j)
                if let pic, self.cache[j] == nil {
                    self.cache[j] = pic
                    if case .pdf = self.sources[j] {
                        self.srcSizes[j] = CGSize(width: pic.size.width, height: pic.size.height)
                        self.srcKinds[j] = "PDF"
                    }
                    self.remember(pic, index: j)
                    // 预读页也提前把 AI 算好：滑过去时前后几页都是同一种观感，
                    // 不会出现「上一页超分、下一页还是预览」
                    if enh.active {
                        switch self.sources[j] {
                        case .image(let e):
                            if let z = self.archive, let d = try? await z.read(e, password: self.zipPassword) {
                                self.startAI(index: j, data: d)
                            }
                        case .pdf:
                            self.startAI(index: j, image: pic)
                        }
                    }
                    self.trimCache(around: i)
                }
            }
        }
    }

    private func trimCache(around index: Int) {
        // 页数 + 像素总量双重预算：超长条漫一张就几十 MB，只按页数留会很快被系统杀掉
        let keep = Set([index, index - 1, index + 1, index - 2, index + 2, index - 3, index + 3])
        var pixels: CGFloat = 0
        var order: [Int] = []
        for (k, img) in cache {
            let p = CGFloat(img.cgImage?.width ?? 1) * CGFloat(img.cgImage?.height ?? 1)
            pixels += p
            if !keep.contains(k) { order.append(k) }
        }
        let budget: CGFloat = 60_000_000   // ~240MB 上限
        var idx = 0
        while (cache.count > 18 || pixels > budget), idx < order.count {
            let k = order[idx]
            if let img = cache[k] {
                pixels -= CGFloat(img.cgImage?.width ?? 1) * CGFloat(img.cgImage?.height ?? 1)
            }
            cache[k] = nil
            idx += 1
        }
    }

    func cleanup() {
        cache.removeAll()
    }
}

// MARK: - 阅读器

enum FnComicDir: String, CaseIterable { case horizontal, vertical }
enum FnComicFitMode: String { case width, height }

struct ComicReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: ComicModel

    @AppStorage("fn.comic.dir") private var dirRaw = "horizontal"
    @AppStorage("fn.comic.fit") private var fitRaw = "height"
    @AppStorage("fn.comic.spacing") private var spacing: Double = 0
    @AppStorage("fn.comic.margin") private var margin: Double = 0
    @AppStorage("fn.comic.enc") private var encID = "gb18030"
    @AppStorage("fn.comic.enhance") private var enhanceOn = false
    @AppStorage("fn.comic.enhance.scale") private var enhanceScale = 2.0
    @AppStorage("fn.comic.enhance.denoise") private var enhanceDenoise = 2
    @AppStorage("fn.comic.compare") private var compareOn = false

    @State private var showUI = true
    @State private var index = 0
    @State private var sliderPos: Double = 0
    @State private var jumpTo: Int? = nil
    @State private var pwdInput = ""
    @State private var bmTick = 0
    @State private var showDiag = false
    @State private var showEnhance = false

    init(server: ServerConfig, password: String, item: FileItem) {
        _model = StateObject(wrappedValue: ComicModel(server: server, password: password, item: item))
    }

    private var enhanceSettings: FnEnhance {
        FnEnhance(enabled: enhanceOn, scale: enhanceScale, denoise: enhanceDenoise)
    }

    private var dir: FnComicDir { FnComicDir(rawValue: dirRaw) ?? .horizontal }
    private var fit: FnComicFitMode { FnComicFitMode(rawValue: fitRaw) ?? .height }
    private var enc: FnComicEncoding { FnComicEncoding.find(encID) }

    private var bookmarkKey: String { "fn.comic.bm." + model.item.path }
    private var bookmark: Int? {
        let v = UserDefaults.standard.integer(forKey: bookmarkKey)
        return v > 0 ? v : nil
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if model.needsPassword {
                passwordPanel
            } else if let err = model.error, model.pages.isEmpty {
                errorPanel(err)
            } else if model.loading {
                loadingPanel
            } else {
                reader
            }

            if showUI && !model.needsPassword && !model.loading && model.error == nil {
                controls
            }
        }
        .statusBarHidden()
        .task { await model.load(encoding: enc) }
        .onAppear {
            model.setEnhance(enhanceSettings)
        }
        .onDisappear { model.cleanup() }
        .sheet(isPresented: $showDiag) { diagSheet }
        .sheet(isPresented: $showEnhance) { enhanceSheet }
    }

    // MARK: 阅读区

    /// 页与页之间要真无缝：2pt 以内一律当 0，不再用「负间距」硬叠 ——
    /// 负间距会让上下两页互相压住，白页之间反而挤出一条灰线。
    private var pageGap: CGFloat {
        spacing <= 2.01 ? 0 : CGFloat(spacing)
    }

    /// 间距为 0 时，每页往上叠 1 个物理像素：只用来盖住交界处的抗锯齿灰线，
    /// 幅度只有 0.33pt，肉眼绝对看不出两页叠在一起（真正的黑细线是增强出图时边缘采到透明黑，
    /// 已在 ImageCodec 里夹紧边缘 + 裁整数像素，跟叠加无关）
    private var seamOverlap: CGFloat {
        pageGap == 0 ? -1.0 / UIScreen.main.scale : 0
    }

    private var reader: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView(dir == .vertical ? .vertical : .horizontal, showsIndicators: false) {
                    if dir == .vertical {
                        LazyVStack(spacing: pageGap) {
                            ForEach(model.pages.indices, id: \.self) { i in
                                ComicPage(model: model, index: i, dir: dir,
                                          margin: margin, compare: compareOn,
                                          screenW: geo.size.width, screenH: geo.size.height)
                                    .padding(.top, i == 0 ? 0 : seamOverlap)
                                    .id(i)
                                    .onAppear { markVisible(i) }
                            }
                        }
                    } else {
                        LazyHStack(spacing: pageGap) {
                            ForEach(model.pages.indices, id: \.self) { i in
                                ComicPage(model: model, index: i, dir: dir,
                                          margin: margin, compare: compareOn,
                                          screenW: geo.size.width, screenH: geo.size.height)
                                    .id(i)
                                    .onAppear { markVisible(i) }
                            }
                        }
                    }
                }
                .onChange(of: jumpTo) { _, v in
                    guard let v else { return }
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(v, anchor: dir == .vertical ? .top : .leading)
                    }
                }
                .onAppear {
                    model.targetPixel = max(geo.size.width, geo.size.height) * UIScreen.main.scale
                    if let b = bookmark {
                        index = b; sliderPos = Double(b)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { jumpTo = b }
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { showUI.toggle() } }
    }

    private func markVisible(_ i: Int) {
        model.scanRatios(around: i)
        guard i != index else { return }
        index = i
        sliderPos = Double(i)
    }

    // MARK: 控制层

    private var controls: some View {
        VStack {
            HStack(spacing: 12) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(.black.opacity(0.45), in: Circle())
                }
                Text("\(index + 1) / \(model.pages.count)")
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10).frame(height: 30)
                    .background(.black.opacity(0.45), in: Capsule())
                Spacer()
                Button {
                    compareOn.toggle()
                } label: {
                    Text(compareOn ? "对比 ✓" : "对比")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(compareOn ? .black : .white)
                        .padding(.horizontal, 12).frame(height: 34)
                        .background(compareOn ? Color.white : Color.black.opacity(0.45), in: Capsule())
                }
                Button {
                    showEnhance = true
                } label: {
                    Text(enhanceOn ? "增强 ✓" : "增强")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(enhanceOn ? .black : .white)
                        .padding(.horizontal, 12).frame(height: 34)
                        .background(enhanceOn ? Color.white : Color.black.opacity(0.45), in: Capsule())
                }
                Menu {
                    ForEach(["Unicode", "中文", "日文", "韩文"], id: \.self) { g in
                        Section(g) {
                            ForEach(FnComicEncoding.all.filter { $0.group == g }) { e in
                                Button {
                                    encID = e.id
                                    model.refresh(encoding: e)
                                    index = 0; sliderPos = 0; jumpTo = 0
                                } label: {
                                    Text(e.title + (e.id == encID ? " ✓" : ""))
                                }
                            }
                        }
                    }
                } label: {
                    Text("编码")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).frame(height: 34)
                        .background(.black.opacity(0.45), in: Capsule())
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)

            Spacer()

            VStack(spacing: 10) {
                // 分辨率/体积展示（控件层）
                HStack(spacing: 6) {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.7))
                    Text(model.resolutionLabel(index))
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(.black.opacity(0.55), in: Capsule())

                HStack(spacing: 8) {
                    Text("\(Int(sliderPos) + 1)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.7))
                        .frame(width: 34, alignment: .trailing)
                    Slider(value: $sliderPos, in: 0...Double(max(1, model.pages.count - 1)), step: 1,
                           onEditingChanged: { editing in
                        if !editing { jumpTo = Int(sliderPos) }
                    })
                    .tint(.white)
                    Text("\(model.pages.count)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.7))
                        .frame(width: 34, alignment: .leading)
                }

                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        directionButton("左右", .horizontal)
                        directionButton("上下", .vertical)
                    }
                    Button {
                        fitRaw = (fit == .height ? "width" : "height")
                    } label: {
                        Text(fit == .height ? "适应高度" : "适应宽度")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10).frame(height: 32)
                            .background(.white.opacity(0.18), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)

                    Button {
                        UserDefaults.standard.set(index, forKey: bookmarkKey)
                        bmTick &+= 1
                    } label: {
                        Image(systemName: bookmark == nil ? "bookmark" : "bookmark.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 32)
                            .background(.white.opacity(0.18), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("跳到书签") {
                            if let b = bookmark { index = b; sliderPos = Double(b); jumpTo = b }
                        }
                        Button("清除书签", role: .destructive) {
                            UserDefaults.standard.removeObject(forKey: bookmarkKey)
                            bmTick &+= 1
                        }
                        Button("诊断日志") { showDiag = true }
                    }
                }

                sliderRow(title: "页面间距", value: $spacing, range: 0...60)
                sliderRow(title: dir == .vertical ? "左右边距" : "上下边距", value: $margin, range: -1...1)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity)
            .background {
                // 半透明底一直铺到屏幕最下沿，不留白缝
                Color.black.opacity(0.55).ignoresSafeArea(edges: .bottom)
            }
        }
    }

    private func directionButton(_ title: String, _ d: FnComicDir) -> some View {
        Button {
            dirRaw = d.rawValue
            fitRaw = (d == .vertical ? "width" : "height")
            index = 0; sliderPos = 0; jumpTo = 0
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(dir == d ? .black : .white)
                .padding(.horizontal, 12).frame(height: 32)
                .background(dir == d ? Color.white : Color.white.opacity(0.18), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func sliderRow(title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.75))
                .frame(width: 56, alignment: .leading)
            Slider(value: value, in: range).tint(.white)
            Text(String(format: "%.2f", value.wrappedValue))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.white.opacity(0.75))
                .frame(width: 44, alignment: .trailing)
        }
    }

    // MARK: 提示层

    private var passwordPanel: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.fill").font(.system(size: 28)).foregroundStyle(.white)
            Text("这个压缩包有密码").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
            TextField("输入解压密码", text: $pwdInput)
                .textFieldStyle(.plain)
                .padding(.horizontal, 14).frame(height: 44)
                .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .foregroundStyle(.white)
                .autocorrectionDisabled(true)
                .textInputAutocapitalization(.never)
                .disabled(model.loading)
            if model.loading {
                HStack(spacing: 8) {
                    ProgressView().tint(.white)
                    Text(model.status).font(.system(size: 12)).foregroundStyle(.white.opacity(0.8))
                }
            } else if let msg = model.passwordError {
                VStack(spacing: 4) {
                    Text(msg).font(.system(size: 12)).foregroundStyle(.orange)
                    if let hint = model.passwordHint, !hint.isEmpty {
                        Text(hint)
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.55))
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                    }
                }
            }
            HStack(spacing: 12) {
                Button("取消") { dismiss() }
                    .foregroundStyle(.white.opacity(0.8))
                Button("看诊断") { showDiag = true }
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.7))
                Button {
                    let pwd = pwdInput
                    Task { await model.unlock(pwd, encoding: enc) }
                } label: {
                    Text("解锁")
                        .padding(.horizontal, 18).frame(height: 38)
                        .background(.white.opacity(model.loading ? 0.4 : 1), in: Capsule())
                        .foregroundStyle(.black)
                }
                .disabled(model.loading)
            }
        }
        .padding(22)
        .frame(maxWidth: 340)
    }

    private var loadingPanel: some View {
        VStack(spacing: 12) {
            ProgressView().tint(.white)
            Text(model.status).font(.system(size: 13)).foregroundStyle(.white.opacity(0.85))
            if model.progress > 0 {
                ProgressView(value: model.progress).tint(.white).frame(width: 200)
            }
        }
    }

    private func errorPanel(_ err: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(err).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
            if let d = model.errorDetail, !d.isEmpty {
                Text(d)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            HStack(spacing: 16) {
                Button("看诊断") { showDiag = true }
                    .foregroundStyle(.white.opacity(0.8))
                Button("重试") {
                    Task {
                        model.error = nil
                        model.errorDetail = nil
                        model.loading = true
                        model.archive = nil
                        await model.load(encoding: enc)
                    }
                }
                .foregroundStyle(.white)
                Button("关闭") { dismiss() }.foregroundStyle(.white.opacity(0.85))
            }
            .font(.system(size: 14))
        }
        .padding(24)
    }

    // MARK: 诊断面板

    private var diagSheet: some View {
        NavigationStack {
            ScrollView {
                Text(model.diagText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .navigationTitle("诊断日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showDiag = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("复制") {
                        UIPasteboard.general.string = model.diagText
                    }
                }
            }
        }
    }

    // MARK: 画质增强面板

    private var enhanceSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("启用画质增强（会有额外功耗）", isOn: $enhanceOn)
                } footer: {
                    Text("开启后先用 GPU 做一版即时预览，随后在后台跑 anime 2 倍 AI 超分（线条干净、底色平滑，接近可达那套观感）。首张约 1–3 秒，会自动预读后两页；阅读时长按画面可看原图对比。降噪档位决定用哪个模型：0 不降噪、2–3 适合压缩过的小图（颗粒多）。")
                }
                Section("放大") {
                    Picker("放大倍数", selection: $enhanceScale) {
                        Text("原尺寸").tag(1.0)
                        Text("1.5 倍").tag(1.5)
                        Text("2 倍").tag(2.0)
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    Picker("降噪档位", selection: $enhanceDenoise) {
                        Text("0").tag(0)
                        Text("1").tag(1)
                        Text("2").tag(2)
                        Text("3").tag(3)
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("降噪")
                } footer: {
                    Text("档位越高越干净，但线条也会变软；扫图/噪点多的包建议 2–3，清晰原图建议 0–1。")
                }
                Section {
                    Text("当前：\(enhanceSettings.title)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("画质增强")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        model.setEnhance(enhanceSettings)
                        showEnhance = false
                    }
                }
            }
            .onChange(of: enhanceOn) { _, _ in model.setEnhance(enhanceSettings) }
            .onChange(of: enhanceScale) { _, _ in model.setEnhance(enhanceSettings) }
            .onChange(of: enhanceDenoise) { _, _ in model.setEnhance(enhanceSettings) }
        }
    }
}

// MARK: - 单页

struct ComicPage: View {
    @ObservedObject var model: ComicModel
    let index: Int
    let dir: FnComicDir
    let margin: Double
    let compare: Bool
    let screenW: CGFloat
    let screenH: CGFloat

    @State private var image: UIImage?
    @State private var aiImage: UIImage?
    @State private var original: UIImage?
    @State private var showOriginal = false
    @State private var loadError: String?
    /// 图片上下纯白边的比例（0…0.03）：按图分析一次，之后按比例裁，不重新编码
    @State private var trimTop: CGFloat = 0
    @State private var trimBottom: CGFloat = 0

    private var marginPts: CGFloat { CGFloat(margin) * 120 }
    /// 正文宽度：纵向连续模式也要能调左右边距（滑块 -1…1）。
    /// 正值 = 左右留黑边；负值 = 放大裁边。对齐到物理像素，避免半像素边
    private var contentW: CGFloat {
        let raw = max(40, screenW - marginPts * 2)
        return pixelAligned(raw)
    }
    /// 把点值对齐到屏幕物理像素：SwiftUI 画整块图时高度不是整数像素，
    /// 页与页交界就会漏出一条背景色的细线（就是「页缝」）
    private func pixelAligned(_ v: CGFloat) -> CGFloat {
        let s = UIScreen.main.scale
        return (v * s).rounded() / s
    }
    /// 当前真正显示的那张（增强版/原图对比）
    private var shownImage: UIImage? {
        showOriginal ? (original ?? image) : (aiImage ?? image)
    }
    /// 整图按屏宽缩放后的高度（未裁边）
    private var fullH: CGFloat {
        if let s = shownImage, s.size.width > 4 {
            return max(40, pixelAligned(contentW * (s.size.height / s.size.width)))
        }
        return max(40, pixelAligned(contentW * model.ratio(for: index)))
    }
    /// 上下白边各裁多少（像素对齐）
    private var cropTop: CGFloat { pixelAligned(fullH * min(trimTop, 0.03)) }
    private var cropBottom: CGFloat { pixelAligned(fullH * min(trimBottom, 0.03)) }
    /// 裁白边后这一页实际占的高度
    private var pageH: CGFloat { max(40, fullH - cropTop - cropBottom) }

    /// 扫一遍缩略图，量出图片上下各有多少「几乎整行纯白」的边，返回比例（上限 3%）。
    /// 只裁真的白边，画面里带内容的行不会被裁掉，所以不会切到对白框。
    nonisolated static func whiteTrimFraction(_ image: UIImage) -> (top: CGFloat, bottom: CGFloat) {
        guard let cg = image.cgImage, cg.width > 16, cg.height > 16 else { return (0, 0) }
        let side = 160.0
        let k = min(1.0, side / Double(max(cg.width, cg.height)))
        let w = max(8, Int((Double(cg.width) * k).rounded()))
        let h = max(8, Int((Double(cg.height) * k).rounded()))
        var buf = [UInt8](repeating: 0, count: w * h)
        let drew: Bool = buf.withUnsafeMutableBytes { raw in
            guard let p = raw.baseAddress,
                  let ctx = CGContext(data: p, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drew else { return (0, 0) }
        func rowIsWhite(_ y: Int) -> Bool {
            var c = 0
            for x in 0..<w where buf[y * w + x] >= 245 { c += 1 }
            return Double(c) >= Double(w) * 0.985
        }
        var top = 0
        while top < h / 8, rowIsWhite(top) { top += 1 }
        var bottom = 0
        while bottom < h / 8, rowIsWhite(h - 1 - bottom) { bottom += 1 }
        let capH = Double(h) * 0.03
        return (CGFloat(min(Double(top), capH)) / CGFloat(h),
                CGFloat(min(Double(bottom), capH)) / CGFloat(h))
    }

    /// 记下这一页的白边比例（只在解码出新图时算一次）
    private func measureTrim(_ img: UIImage) {
        let r = ComicPage.whiteTrimFraction(img)
        trimTop = r.top
        trimBottom = r.bottom
    }

    var body: some View {
        Group {
            if image != nil {
                if dir == .vertical {
                    // 纵向：上边白边先裁掉，再裁下边；框只留有效内容高度。
                    // 页与页之间靠 LazyVStack 的负 padding 叠 1 像素把缝盖住（见 reader）
                    Image(uiImage: shownImage ?? image!)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        .frame(width: contentW, height: fullH)
                        .offset(y: -cropTop)
                        .frame(width: contentW, height: pageH, alignment: .top)
                        .clipped()
                        // 居中放进屏幕宽度：边距为负（放大）时左右多出来的部分被裁掉，不会把页面顶出屏幕
                        .frame(width: screenW, height: pageH, alignment: .center)
                        .clipped()
                        // 黑底：万一还剩不到 1 像素的缝，露出来的是黑，白色漫画页上看不出灰线
                        .background(Color.black)
                } else {
                    Image(uiImage: shownImage ?? image!)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(height: max(60, screenH - marginPts * 2))
                        .frame(width: screenW, height: screenH)
                        .clipped()
                }
            } else if let err = loadError {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text("第 \(index + 1) 页加载失败")
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.8))
                    Text(err)
                        .font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, 16)
                    Button("重试") {
                        loadError = nil
                        Task { await load(force: true) }
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).frame(height: 30)
                    .background(.white.opacity(0.18), in: Capsule())
                }
                .frame(width: screenW,
                       height: dir == .vertical ? pageH : screenH)
            } else {
                Color.black
                    .frame(width: screenW,
                           height: dir == .vertical ? pageH : screenH)
                    .overlay(ProgressView().tint(.white.opacity(0.6)))
            }
        }
        .overlay(alignment: .top) {
            if showOriginal {
                Text("原图")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).frame(height: 22)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(.top, 8)
            }
        }
        .onLongPressGesture(minimumDuration: 0.18, maximumDistance: 30, pressing: { pressing in
            // 只有「对比」开关打开时，按住才切原图
            guard compare else {
                if showOriginal { showOriginal = false }
                return
            }
            if pressing {
                showOriginal = true
                if original == nil {
                    Task {
                        let img = await model.original(at: index)
                        await MainActor.run { if let img { original = img } }
                    }
                }
            } else {
                showOriginal = false
            }
        }, perform: {})
        .onChange(of: compare) { _, on in
            if !on { showOriginal = false }
        }
        .onAppear {
            // 缓存里有就立刻上屏，别先黑一下再跳
            if image == nil {
                image = model.cache[index]
                if let img = image { measureTrim(img) }
            }
            aiImage = model.aiCache[index]
        }
        .onChange(of: model.enhancedTick) { _, _ in
            aiImage = model.aiCache[index]
        }
        .task(id: model.reloadToken) {
            // 切画质/编码：旧图先留着，新图算完原地替换，不能先变黑块把人顶走
            original = nil
            loadError = nil
            await load(force: false, keepOld: true)
        }
    }

    private func load(force: Bool, keepOld: Bool = false) async {
        if force {
            let img = await model.retry(index: index)
            await MainActor.run {
                if let img {
                    image = img
                    measureTrim(img)
                    aiImage = model.aiCache[index]
                    loadError = nil
                } else if image == nil {
                    loadError = model.pageErrors[index] ?? "读取失败"
                }
            }
            return
        }
        guard keepOld || image == nil else { return }
        let img = await model.image(at: index)
        await MainActor.run {
            if let img { image = img; measureTrim(img) }
            else if let e = model.pageErrors[index] { loadError = e }
        }
    }
}
