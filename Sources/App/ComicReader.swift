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
    private(set) var imageEntries: [FnZipArchive.Entry] = []
    var zipPassword: String?
    var enhance = FnEnhance()
    var targetPixel: CGFloat = 2400

    var cache: [Int: UIImage] = [:]
    var aiCache: [Int: UIImage] = [:]
    /// 每页高宽比：占位高度用它，图片到货后高度不变 → 上下滑动不跳画
    var ratios: [Int: CGFloat] = [:]
    private(set) var lastRatio: CGFloat = 1.42
    private var aiRunning: Set<Int> = []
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
        if imageEntries.isEmpty { refresh(encoding: encoding) }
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

    /// 只读第一张图来验证密码，不用等整包
    private func verify(password pwd: String, in z: FnAnyArchive) async -> VerifyResult {
        let e = imageEntries.first ?? allEntries.first
        guard let e else { return .ok }
        note("验证用条目：\(String(decoding: e.rawName, as: UTF8.self))（\(e.cryptoName)）")
        do {
            let data = try await z.read(e, password: pwd)
            note("验证读取出 \(data.count) 字节，图片格式 \(FnImageCodec.kind(data))")
            if data.isEmpty { return .failed("读出来是 0 字节") }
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
        refresh(encoding: encoding)
        guard !imageEntries.isEmpty else {
            error = "压缩包里没有图片"
            errorDetail = "识别到 \(allEntries.count) 个条目，但按当前编码没有一条是图片（可以换编码试试）"
            loading = false
            return
        }
        // 试读第一张，确认密码对不对
        if !encs.isEmpty {
            let e = imageEntries[0]
            let first = await fetchEntry(e, index: 0, silent: true)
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

    func refresh(encoding: FnComicEncoding) {
        imageEntries = allEntries.filter { e in
            let n = name(of: e, encoding: encoding).lowercased()
            let ext = (n as NSString).pathExtension
            return MediaKind.isImage(ext) && !n.hasPrefix("__macosx") && !n.contains("/.")
        }
        imageEntries.sort { FnUtils.naturalCompare(name(of: $0, encoding: encoding), name(of: $1, encoding: encoding)) }
        pages = imageEntries.map { name(of: $0, encoding: encoding) }
        cache.removeAll()
        pageErrors.removeAll()
        note("按 \(encoding.title) 识别出 \(imageEntries.count) 张图")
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
        origCache.removeAll()
        pageErrors.removeAll()
        reloadToken += 1
        enhancedTick += 1
        note("画质增强改为：\(s.title)，清空缓存重解")
    }

    func image(at index: Int) async -> UIImage? {
        if let hit = cache[index] { return hit }
        guard imageEntries.indices.contains(index) else { return nil }
        let img = await fetchEntry(imageEntries[index], index: index)
        if let img { trimCache(around: index) }
        prefetch(index)
        return img
    }

    /// 长按对比用的原图（不增强，按屏幕尺寸解码，速度很快）
    func original(at index: Int) async -> UIImage? {
        if let hit = origCache[index] { return hit }
        guard imageEntries.indices.contains(index), let z = archive else { return nil }
        guard let d = try? await z.read(imageEntries[index], password: zipPassword) else { return nil }
        let img = await FnImageCodec.decodeAsync(d, maxPixel: targetPixel, enhance: FnEnhance())
        if let img { origCache[index] = img }
        return img
    }

    func retry(index: Int) async -> UIImage? {
        pageErrors[index] = nil
        cache[index] = nil
        guard imageEntries.indices.contains(index) else { return nil }
        return await fetchEntry(imageEntries[index], index: index)
    }

    /// 2 倍 + 开着增强 = 走 Waifu2x 模型；模型缺失时退回 GPU 滤镜
    private var aiPath: Bool {
        enhance.enabled && enhance.scale > 1.9
    }

    /// 增强 2 倍时按 2 倍像素解码，否则放大没意义
    private var decodePixel: CGFloat {
        min(4096, targetPixel * CGFloat(max(1, enhance.scale)))
    }

    /// 只读这一张图对应的那段压缩数据（外加本地头 30 字节）
    private func fetchEntry(_ e: FnZipArchive.Entry, index: Int, silent: Bool = false) async -> UIImage? {
        guard let z = archive else { return nil }
        let pwd = zipPassword
        // AI 路径下先出屏幕尺寸的原图（快），模型跑完再替换
        let mode = aiPath ? FnEnhance() : enhance
        let pixel = aiPath ? targetPixel : decodePixel
        var lastReason = ""
        for attempt in 0..<2 {
            do {
                let data = try await z.read(e, password: pwd)
                let img = await FnImageCodec.decodeAsync(data, maxPixel: pixel, enhance: mode)
                if let img {
                    pageErrors[index] = nil
                    remember(img, index: index)
                    if !silent {
                        note("第 \(index + 1) 页就绪（\(data.count) 字节，\(FnImageCodec.kind(data))，\(Int(img.size.width))×\(Int(img.size.height))）")
                    }
                    if aiPath { startAI(index: index, data: data) }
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

    /// 后台跑 Waifu2x：完成一页就发一次通知，界面自己换图
    private func startAI(index: Int, data: Data) {
        guard aiCache[index] == nil, !aiRunning.contains(index) else { return }
        aiRunning.insert(index)
        let level = enhance.denoise
        let side = max(targetPixel * 1.6, 1600)
        note("第 \(index + 1) 页开始 AI 放大（降噪 \(level)，源图上限 \(Int(side))px）")
        Task { [weak self] in
            guard let self else { return }
            guard let cg = FnImageCodec.decodeFull(data, maxSide: side) else {
                self.aiRunning.remove(index)
                self.note("第 \(index + 1) 页 AI 失败：读不出像素")
                return
            }
            // 模型推理很重，绝不能放主线程
            let pair = await Task.detached(priority: .userInitiated) {
                FnWaifu2x.shared.upscale(cg, denoise: level)
            }.value
            let (img, why) = pair
            self.aiRunning.remove(index)
            if let img {
                self.aiCache[index] = img
                self.enhancedTick += 1
                self.note("第 \(index + 1) 页 AI 完成（\(why)）→ \(Int(img.size.width))×\(Int(img.size.height))")
                self.trimAI(around: index)
            } else {
                self.note("第 \(index + 1) 页 AI 失败：\(why)（保留 GPU 增强版）")
            }
            self.syncDiag()
        }
    }

    private func trimAI(around index: Int) {
        guard aiCache.count > 6 else { return }
        let keep = Set([index, index - 1, index + 1, index + 2])
        aiCache = aiCache.filter { keep.contains($0.key) }
    }

    /// 预读后两页 + 前一页，滑过去就基本是现成的
    /// 记下这一页的高宽比，页面用固定高度占位，图片到货后不再改高度
    func remember(_ img: UIImage, index: Int) {
        guard img.size.width > 4 else { return }
        let r = img.size.height / img.size.width
        if ratios[index] == nil { ratios[index] = r }
        lastRatio = r
    }

    /// 还没有任何信息时用上一页的比例预测
    func ratio(for index: Int) -> CGFloat {
        ratios[index] ?? lastRatio
    }

    private var ratioQueue: [Int] = []
    private var ratioScanning = false
    private var ratioAsked: Set<Int> = []

    /// 后台预扫「当前页往下 25 页」的图片头拿宽高，页面进入视野前高度就是真值
    /// 只扫下面不扫上面：上面改动高度会把视口顶走
    func scanRatios(around index: Int) {
        guard archive != nil else { return }
        let lo = max(0, index + 3)
        let hi = min(imageEntries.count - 1, index + 25)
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
        guard ratios[j] == nil, imageEntries.indices.contains(j), let z = archive else { return }
        do {
            let d = try await z.readPrefix(imageEntries[j], password: zipPassword, maxBytes: 65536)
            guard let sz = FnImageCodec.size(of: d) else { return }
            let r = sz.height / sz.width
            if r > 0.2, r < 8 { ratios[j] = r }
        } catch {
            // 存储方式不支持前缀解（deflate/AES）就放弃，退回按上一页比例预测
        }
    }

    private func prefetch(_ i: Int) {
        for j in [i + 1, i + 2, i + 3, i - 1, i - 2] where imageEntries.indices.contains(j) {
            if cache[j] != nil || fetching.contains(j) { continue }
            fetching.insert(j)
            Task { [weak self] in
                guard let self else { return }
                guard self.archive != nil else {
                    self.fetching.remove(j)
                    return
                }
                let e = self.imageEntries[j]
                let pwd = self.zipPassword
                let pixel = min(4096, self.targetPixel * CGFloat(max(1, self.enhance.scale)))
                let enh = self.enhance
                var pic: UIImage?
                if let z = self.archive, let d = try? await z.read(e, password: pwd) {
                    pic = await FnImageCodec.decodeAsync(d, maxPixel: pixel, enhance: enh)
                }
                self.fetching.remove(j)
                if let pic, self.cache[j] == nil {
                    self.cache[j] = pic
                    self.remember(pic, index: j)
                }
            }
        }
    }

    private func trimCache(around index: Int) {
        guard cache.count > 18 else { return }
        let keep = Set([index, index - 1, index + 1, index - 2, index + 2, index - 3, index + 3,
                        index - 4, index + 4, index - 5, index + 5, index - 6, index + 6])
        cache = cache.filter { keep.contains($0.key) }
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
    @AppStorage("fn.comic.spacing") private var spacing: Double = 6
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

    /// 间隙填 0 时改用 -1：让上下两页重叠 1pt，把半像素抗锯齿露出的那条细线盖掉
    private var pageGap: CGFloat {
        spacing <= 0.01 ? -1 : CGFloat(spacing)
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
                    Text("开启后按倍数重新解码并锐化，翻页首次会比平时略慢；阅读时长按画面可看原图对比。")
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

    private var marginPts: CGFloat { CGFloat(margin) * 120 }
    /// 正文宽度（扣掉左右边距）
    private var contentW: CGFloat { max(40, screenW - marginPts * 2) }
    /// 页面高度按高宽比算成定值：占位和真图共用，图片到货不会改高度，滚动不跳
    private var pageH: CGFloat { max(40, contentW * model.ratio(for: index)) }

    var body: some View {
        Group {
            if let image {
                if dir == .vertical {
                    Image(uiImage: showOriginal ? (original ?? image) : (aiImage ?? image))
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        .frame(width: contentW, height: pageH)
                        .clipped()
                        .frame(width: screenW)
                } else {
                    Image(uiImage: showOriginal ? (original ?? image) : (aiImage ?? image))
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
            if image == nil { image = model.cache[index] }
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
                if let img { image = img; aiImage = model.aiCache[index]; loadError = nil }
                else if image == nil { loadError = model.pageErrors[index] ?? "读取失败" }
            }
            return
        }
        guard keepOld || image == nil else { return }
        let img = await model.image(at: index)
        await MainActor.run {
            if let img { image = img }
            else if let e = model.pageErrors[index] { loadError = e }
        }
    }
}
