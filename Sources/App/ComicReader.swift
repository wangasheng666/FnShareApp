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
    @Published var pages: [String] = []          // 解出来的图片名（已排序）
    @Published var needsPassword = false
    @Published var passwordError: String?
    @Published var progress: Double = 0

    var archive: FnRemoteZip?
    private var allEntries: [FnZipArchive.Entry] = []
    private(set) var imageEntries: [FnZipArchive.Entry] = []
    var zipPassword: String?
    var cache: [Int: UIImage] = [:]
    private var fetching: Set<Int> = []

    init(server: ServerConfig, password: String, item: FileItem) {
        self.server = server
        self.password = password
        self.item = item
    }

    /// 输完密码点解锁：先单独验一次，验不过立刻给提示，不会干等着没反应
    func unlock(_ pwd: String, encoding: FnComicEncoding) async {
        guard let z = archive else { return }
        let p = pwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else {
            passwordError = "密码不能为空"
            return
        }
        loading = true
        status = "正在验证密码…"
        passwordError = nil
        let result = await verify(password: p, in: z)
        switch result {
        case .ok:
            zipPassword = p
            needsPassword = false
            await load(encoding: encoding)
        case .wrong:
            zipPassword = nil
            loading = false
            passwordError = "密码不对，再试一次"
            needsPassword = true
        case .aes:
            loading = false
            needsPassword = false
            error = "这个压缩包用了 AES 加密，暂不支持"
        case .failed:
            zipPassword = nil
            loading = false
            passwordError = "读取失败（网络或文件问题），再试一次"
            needsPassword = true
        }
    }

    private enum VerifyResult { case ok, wrong, aes, failed }

    /// 只读第一张图的开头那一小段来验证密码，不用等整包
    private func verify(password pwd: String, in z: FnRemoteZip) async -> VerifyResult {
        guard let e = allEntries.first else { return .ok }
        do {
            let data = try await z.read(e, password: pwd)
            return data.isEmpty ? .failed : .ok
        } catch let err as FnZipArchive.ZipError {
            switch err {
            case .wrongPassword, .encrypted: return .wrong
            case .cipher: return .aes
            default: return .failed
            }
        } catch {
            return .failed
        }
    }

    func load(password pwd: String? = nil, encoding: FnComicEncoding) async {
        if let pwd, !pwd.isEmpty { zipPassword = pwd }
        if archive == nil {
            loading = true
            error = nil
            status = "正在读取压缩包目录…"
            guard item.size > 0 else {
                error = "读不到文件大小，回上一页刷新列表再试"
                loading = false
                return
            }
            let z = FnRemoteZip(server: server, password: password, path: item.path, size: item.size)
            do {
                try await z.open()
            } catch {
                self.error = "打不开压缩包：\(error.localizedDescription)"
                self.loading = false
                return
            }
            archive = z
        }
        guard let z = archive else { return }
        allEntries = z.entries.filter { !$0.isDirectory }
        guard !allEntries.isEmpty else {
            error = "压缩包里没有文件"
            loading = false
            return
        }
        if allEntries.contains(where: { $0.isEncrypted }) && (zipPassword ?? "").isEmpty {
            needsPassword = true
            loading = false
            return
        }
        refresh(encoding: encoding)
        guard !imageEntries.isEmpty else {
            error = "压缩包里没有图片"
            loading = false
            return
        }
        // 试读第一张，确认密码对不对（只读这一张的几个字节，不下载整包）
        if allEntries.contains(where: { $0.isEncrypted }) {
            let e = imageEntries[0]
            if await fetchEntry(e) == nil {
                needsPassword = true
                error = nil
                passwordError = "密码不对，再试一次"
                cache.removeAll()
                zipPassword = nil
                loading = false
                return
            }
        }
        needsPassword = false
        error = nil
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
    }

    func name(of e: FnZipArchive.Entry, encoding: FnComicEncoding) -> String {
        if let s = String(data: Data(e.rawName), encoding: encoding.enc), !s.isEmpty { return s }
        if let s = String(data: Data(e.rawName), encoding: .utf8) { return s }
        return String(decoding: e.rawName, as: UTF8.self)
    }

    func image(at index: Int) async -> UIImage? {
        if let hit = cache[index] { return hit }
        guard imageEntries.indices.contains(index) else { return nil }
        let img = await fetchEntry(imageEntries[index])
        if let img { trimCache(around: index) }
        prefetch(index)
        return img
    }

    /// 只读这一张图对应的那段压缩数据（外加本地头 30 字节）
    private func fetchEntry(_ e: FnZipArchive.Entry) async -> UIImage? {
        guard let z = archive else { return nil }
        let pwd = zipPassword
        for attempt in 0..<3 {
            if let d = try? await z.read(e, password: pwd), let img = UIImage(data: d) {
                return img
            }
            if attempt < 2 { try? await Task.sleep(nanoseconds: 250_000_000) }
        }
        return nil
    }

    /// 预读后面两页，滑过去就基本是现成的
    private func prefetch(_ i: Int) {
        for j in [i + 1, i + 2] where imageEntries.indices.contains(j) {
            if cache[j] != nil || fetching.contains(j) { continue }
            fetching.insert(j)
            Task { [weak self] in
                guard let self else { return }
                guard let z = self.archive else {
                    self.fetching.remove(j)
                    return
                }
                let e = self.imageEntries[j]
                let pwd = self.zipPassword
                var pic: UIImage?
                if let d = try? await z.read(e, password: pwd) { pic = UIImage(data: d) }
                self.fetching.remove(j)
                if let pic, self.cache[j] == nil { self.cache[j] = pic }
            }
        }
    }

    private func trimCache(around index: Int) {
        guard cache.count > 14 else { return }
        let keep = Set([index, index - 1, index + 1, index - 2, index + 2, index - 3, index + 3,
                        index - 4, index + 4])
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

    @State private var showUI = true
    @State private var index = 0
    @State private var sliderPos: Double = 0
    @State private var jumpTo: Int? = nil
    @State private var pwdInput = ""
    @State private var bmTick = 0

    init(server: ServerConfig, password: String, item: FileItem) {
        _model = StateObject(wrappedValue: ComicModel(server: server, password: password, item: item))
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
        .onDisappear { model.cleanup() }
    }

    // MARK: 阅读区

    private var reader: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView(dir == .vertical ? .vertical : .horizontal, showsIndicators: false) {
                    if dir == .vertical {
                        LazyVStack(spacing: spacing) {
                            ForEach(model.pages.indices, id: \.self) { i in
                                ComicPage(model: model, index: i, dir: dir,
                                          margin: margin, screenW: geo.size.width, screenH: geo.size.height)
                                    .id(i)
                                    .onAppear { markVisible(i) }
                            }
                        }
                    } else {
                        LazyHStack(spacing: spacing) {
                            ForEach(model.pages.indices, id: \.self) { i in
                                ComicPage(model: model, index: i, dir: dir,
                                          margin: margin, screenW: geo.size.width, screenH: geo.size.height)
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
                    }
                }

                sliderRow(title: "页面间距", value: $spacing, range: 0...60)
                sliderRow(title: dir == .vertical ? "左右边距" : "上下边距", value: $margin, range: -1...1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.black.opacity(0.55))
        }
        .padding(.bottom, 8)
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
                Text(msg).font(.system(size: 12)).foregroundStyle(.orange)
            }
            HStack(spacing: 12) {
                Button("取消") { dismiss() }
                    .foregroundStyle(.white.opacity(0.8))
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
            Text(err).font(.system(size: 14)).foregroundStyle(.white).multilineTextAlignment(.center)
            Button("关闭") { dismiss() }.foregroundStyle(.white.opacity(0.85))
        }
        .padding(24)
    }
}

// MARK: - 单页

struct ComicPage: View {
    @ObservedObject var model: ComicModel
    let index: Int
    let dir: FnComicDir
    let margin: Double
    let screenW: CGFloat
    let screenH: CGFloat

    @State private var image: UIImage?

    private var marginPts: CGFloat { CGFloat(margin) * 120 }

    var body: some View {
        Group {
            if let image {
                if dir == .vertical {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: max(40, screenW - marginPts * 2))
                        .frame(width: screenW)
                        .clipped()
                } else {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(height: max(60, screenH - marginPts * 2))
                        .frame(width: screenW, height: screenH)
                        .clipped()
                }
            } else {
                Color.black
                    .frame(width: screenW,
                           height: dir == .vertical ? max(160, screenW * 1.4) : screenH)
                    .overlay(ProgressView().tint(.white.opacity(0.6)))
            }
        }
        .task {
            guard image == nil else { return }
            image = await model.image(at: index)
        }
    }
}
