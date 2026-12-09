import SwiftUI

// MARK: - 视频爬取界面

/// 视频爬取的一组预设：站点名 + 各定位 + 广告站 + 广告定位，整组换
struct VideoCrawlPreset: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String = ""
    var page: String = ""
    var close: String = ""
    var cover: String = ""
    var title: String = ""
    var episodes: String = ""
    var video: String = ""
    var directHTML: Bool = false
    var adSite: String = ""
    var ads: String = ""

    init() {}

    private enum CodingKeys: String, CodingKey {
        case id, name, page, close, cover, title, episodes, video, directHTML, adSite, ads
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        page = (try? c.decodeIfPresent(String.self, forKey: .page)) ?? ""
        close = (try? c.decodeIfPresent(String.self, forKey: .close)) ?? ""
        cover = (try? c.decodeIfPresent(String.self, forKey: .cover)) ?? ""
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        episodes = (try? c.decodeIfPresent(String.self, forKey: .episodes)) ?? ""
        video = (try? c.decodeIfPresent(String.self, forKey: .video)) ?? ""
        directHTML = (try? c.decodeIfPresent(Bool.self, forKey: .directHTML)) ?? false
        adSite = (try? c.decodeIfPresent(String.self, forKey: .adSite)) ?? ""
        ads = (try? c.decodeIfPresent(String.self, forKey: .ads)) ?? ""
    }
}

struct VideoCrawlSheet: View {
    let server: ServerConfig?
    let password: String
    let folder: String
    let onClose: () -> Void

    @StateObject private var crawler = VideoPageCrawler()
    @AppStorage("fn.vcrawl.page") private var page = ""
    @AppStorage("fn.vcrawl.close") private var closeSel = ""
    @AppStorage("fn.vcrawl.cover") private var coverSel = ""
    @AppStorage("fn.vcrawl.title") private var titleSel = ""
    @AppStorage("fn.vcrawl.episodes") private var episodeSel = ""
    @AppStorage("fn.vcrawl.video") private var videoSel = ""
    @AppStorage("fn.vcrawl.directHTML") private var directHTML = false
    @AppStorage("fn.vcrawl.presets") private var presetsData = ""

    @State private var presets: [VideoCrawlPreset] = []
    @State private var pasteTip = ""
    @State private var showPresets = false
    @State private var showNamePrompt = false
    @State private var draftName = ""
    @State private var showBrowser = false

    @State private var ads: [CrawlAdField] = []
    @AppStorage("fn.vcrawl.ads") private var adsRaw = ""
    @AppStorage("fn.vcrawl.adsite") private var adSite = ""

    private let bg = Color(red: 0.06, green: 0.06, blue: 0.07)

    private static let builtinPresets: [VideoCrawlPreset] = {
        var p = VideoCrawlPreset()
        p.name = "AcFan（ksu1）"
        p.page = "https://ksu1.nwdfys04.work"
        p.close = ""
        p.cover = "img.acfan-cover-image[loading=\"eager\"]"
        p.title = "h1"
        p.episodes = "nav[aria-label=\"选集\"] a"
        p.video = "video[data-watch-ssr-video=\"true\"]"
        p.directHTML = false
        p.adSite = "https://ksu1.nwdfys04.work"
        p.ads = [
            "aside[aria-label=\"赞助广告\"]",
            "[data-ad-v17-group]",
            "[data-ad-icon-grid]",
            "[data-ad-v17-icon-item]",
            "[data-group-ad-label]",
            "[data-mascot-position]",
            "[data-testid=\"age-gate\"]"
        ].joined(separator: "\n")
        return [p]
    }()

    var body: some View {
        ZStack {
            bg.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                presetBar
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        adsField
                        urlField
                        field("弹窗退出按钮", text: $closeSel, hint: "没有弹窗就留空，例如 .ad-close")
                        field("封面", text: $coverSel, hint: "指向封面图，例如 .detail-image-wrapper img")
                        field("标题", text: $titleSel, hint: "指向视频标题，例如 .detail-info-wrapper h1")
                        field("剧集列表", text: $episodeSel, hint: "每条一集的链接，例如 .vod-episode-link")
                        field("视频区块", text: $videoSel, hint: "player_aaaa / .video-tips / m3u8 直链")
                        videoHint
                        directHTMLRow
                        progressBlock
                    }
                    .padding(16)
                }
                bottomBar
            }
        }
        .onAppear {
            loadPresets()
            if presets.isEmpty {
                presets = Self.builtinPresets
                savePresets()
            }
            loadAds()
            seedDefaults()
        }
        .onChange(of: adsKey) { saveAds() }
        .sheet(isPresented: $showPresets, onDismiss: { savePresets() }) { presetManager }
        .fullScreenCover(isPresented: $showBrowser) {
            CrawlLinkBrowser(startURL: browserStartURL,
                             adSelectors: ads.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                                             .filter { !$0.isEmpty }) { url in
                page = url
            }
        }
        .alert("预设名称", isPresented: $showNamePrompt) {
            TextField("例如：精选影视", text: $draftName)
            Button("保存") { saveCurrentAsPreset() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("给这组定位代码起个名字，以后点一下就能套用。")
        }
    }

    // MARK: 顶部 / 预设

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("视频爬取")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(.white)
                Text(folder.isEmpty ? "视频和封面存到 App 文档" : "边下边转 mp4，存到 当前目录/<视频标题>/")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            }
            Spacer()
            Button {
                if crawler.running { crawler.cancel() }
                onClose()
            } label: {
                Text(crawler.running ? "停止并退出" : "退出")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Color.white.opacity(0.12))
                    .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color.white.opacity(0.04))
    }

    private var presetBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(presets) { p in
                    Button {
                        apply(p)
                    } label: {
                        Text(p.name.isEmpty ? "未命名" : p.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(Color(red: 0.18, green: 0.42, blue: 0.62).opacity(0.85))
                            .clipShape(Capsule())
                    }
                }
                Button {
                    draftName = suggestedName()
                    showNamePrompt = true
                } label: {
                    Label("存为预设", systemImage: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(Color.white.opacity(0.12))
                        .clipShape(Capsule())
                }
                Button {
                    showPresets = true
                } label: {
                    Label("管理", systemImage: "slider.horizontal.3")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(Color.white.opacity(0.12))
                        .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 16)
        }
        .padding(.vertical, 8)
    }

    private var presetManager: some View {
        NavigationStack {
            List {
                Section {
                    if presets.isEmpty {
                        Text("还没有预设。把下面几个输入框填好，点「存为预设」就能存下来。")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    ForEach($presets) { $p in
                        VStack(alignment: .leading, spacing: 6) {
                            TextField("预设名称", text: $p.name)
                                .font(.system(size: 15, weight: .semibold))
                            Text(p.page)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text(adSummary(p))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            HStack(spacing: 10) {
                                Text(p.cover.isEmpty ? "封面 -" : "封面 \(p.cover)")
                                Text(p.episodes.isEmpty ? "剧集 -" : "剧集 \(p.episodes)")
                                Text(p.video.isEmpty ? "视频 -" : "视频 \(p.video)")
                            }
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            Toggle("直接 HTML 直读", isOn: $p.directHTML)
                                .font(.system(size: 12))
                                .tint(Color(red: 0.18, green: 0.62, blue: 0.35))
                        }
                        .padding(.vertical, 4)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                presets.removeAll { $0.id == p.id }
                                savePresets()
                            } label: { Label("删除", systemImage: "trash") }
                            Button {
                                apply(p)
                                savePresets()
                                showPresets = false
                            } label: { Label("套用", systemImage: "arrow.down.doc") }
                            .tint(.blue)
                        }
                    }
                } header: {
                    Text("点一条右侧滑可套用/删除，名称可以直接改")
                }
                Section {
                    Button {
                        draftName = suggestedName()
                        showNamePrompt = true
                    } label: {
                        Label("把当前输入存成新预设", systemImage: "plus.circle.fill")
                    }
                }
            }
            .navigationTitle("视频定位预设")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        savePresets()
                        showPresets = false
                    }
                }
            }
        }
    }

    private func loadPresets() {
        guard let d = presetsData.data(using: .utf8),
              let list = try? JSONDecoder().decode([VideoCrawlPreset].self, from: d) else { return }
        presets = list
    }

    private func savePresets() {
        if let d = try? JSONEncoder().encode(presets),
           let s = String(data: d, encoding: .utf8) {
            presetsData = s
        }
    }

    private func apply(_ p: VideoCrawlPreset) {
        page = p.page
        closeSel = p.close
        coverSel = p.cover
        titleSel = p.title
        episodeSel = p.episodes
        videoSel = p.video
        directHTML = p.directHTML
        adSite = p.adSite
        if !p.ads.isEmpty {
            adsRaw = p.ads
            ads = p.ads.split(separator: "\n", omittingEmptySubsequences: false)
                .map { CrawlAdField(text: String($0)) }
        }
    }

    private func suggestedName() -> String {
        if let host = URL(string: page)?.host, !host.isEmpty { return host }
        return "预设 \(presets.count + 1)"
    }

    private func adSummary(_ p: VideoCrawlPreset) -> String {
        let n = p.ads.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.count
        if p.adSite.isEmpty && n == 0 { return "广告定位：-" }
        return "广告站 \(p.adSite.isEmpty ? "-" : p.adSite) · \(n) 条定位"
    }

    private func saveCurrentAsPreset() {
        let name = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        var p = VideoCrawlPreset()
        p.name = name.isEmpty ? suggestedName() : name
        p.page = page
        p.close = closeSel
        p.cover = coverSel
        p.title = titleSel
        p.episodes = episodeSel
        p.video = videoSel
        p.directHTML = directHTML
        p.adSite = adSite
        p.ads = ads.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                   .filter { !$0.isEmpty }
                   .joined(separator: "\n")
        presets.append(p)
        savePresets()
    }

    // MARK: 广告定位

    private var adsKey: String {
        ads.map { $0.text }.joined(separator: "\u{1F}")
    }

    private func loadAds() {
        guard ads.isEmpty else { return }
        if UserDefaults.standard.object(forKey: "fn.vcrawl.ads") == nil {
            adsRaw = VideoAdDefaults.selectors.joined(separator: "\n")
        }
        var arr = adsRaw.split(separator: "\n", omittingEmptySubsequences: false)
            .map { CrawlAdField(text: String($0)) }
        if arr.isEmpty { arr = [CrawlAdField()] }
        ads = arr
    }

    private func saveAds() {
        let lines = ads.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        adsRaw = lines.joined(separator: "\n")
    }

    /// 第一次打开就把这个视频站的常用定位填好，用户只改网址就能跑
    private func seedDefaults() {
        let ud = UserDefaults.standard
        if ud.object(forKey: "fn.vcrawl.cover") == nil { coverSel = ".detail-image-wrapper img" }
        if ud.object(forKey: "fn.vcrawl.title") == nil { titleSel = ".detail-info-wrapper h1" }
        if ud.object(forKey: "fn.vcrawl.episodes") == nil { episodeSel = ".vod-episode-link" }
        if ud.object(forKey: "fn.vcrawl.video") == nil { videoSel = "player_aaaa" }
    }

    private var adsField: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("广告定位（可加多条）")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                Text("先填这个网站，再填要屏蔽那一块的定位代码，例如 .block_app_item、.swiper-slide。只屏蔽命中的元素，不会误伤导航条。")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
                    .fixedSize(horizontal: false, vertical: true)
            }
            adSiteRow
            ForEach($ads) { f in
                adRow(f)
            }
            adsButtons
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func adRow(_ f: Binding<CrawlAdField>) -> some View {
        HStack(spacing: 8) {
            TextField("", text: f.text,
                      prompt: Text("例如 .block_app_item").foregroundColor(.white.opacity(0.28)))
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(.white)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(10)
                .background(Color.white.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            if ads.count > 1 {
                Button {
                    let target = f.wrappedValue.id
                    ads.removeAll { $0.id == target }
                    saveAds()
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.white.opacity(0.4))
                }
            }
        }
    }

    private var adsButtons: some View {
        HStack(spacing: 8) {
            Button {
                ads.append(CrawlAdField())
            } label: {
                Label("添加一条广告定位", systemImage: "plus.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Color.white.opacity(0.10))
                    .clipShape(Capsule())
            }
            Button {
                fillDefaultAds()
            } label: {
                Label("填入常用广告位", systemImage: "wand.and.stars")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Color.white.opacity(0.10))
                    .clipShape(Capsule())
            }
        }
    }

    private var adSiteRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("网站网址（下面这些定位代码都属于这个网站）")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.5))
            TextField("", text: $adSite,
                      prompt: Text("例如 https://www.symh14.sbs").foregroundColor(.white.opacity(0.28)))
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(.white)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .padding(10)
                .background(Color.white.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            Text("点「添加链接」就直接打开这个网址，不需要另外输地址")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.38))
        }
    }

    private func fillDefaultAds() {
        let exist = Set(ads.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) })
        ads.removeAll { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        for s in VideoAdDefaults.selectors where !exist.contains(s) {
            ads.append(CrawlAdField(text: s))
        }
        if ads.isEmpty { ads = [CrawlAdField()] }
        saveAds()
    }

    private var browserStartURL: String {
        let s = adSite.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? page : s
    }

    // MARK: 输入区

    private var urlField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("视频网页网址")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
            HStack(spacing: 8) {
                TextField("", text: $page,
                          prompt: Text("详情页，例如 https://xxx.com/voddetail/861478/").foregroundColor(.white.opacity(0.28)))
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(.white)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .padding(10)
                    .background(Color.white.opacity(0.07))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                Button {
                    showBrowser = true
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "safari")
                            .font(.system(size: 13, weight: .semibold))
                        Text("添加链接")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color(red: 0.18, green: 0.42, blue: 0.62))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }

            // 网址输入框下面：一键把剪贴板里的链接粘进来（第一次会弹系统的「允许粘贴」）
            HStack(spacing: 8) {
                Button {
                    if let s = FnClipboard.text() {
                        page = s
                        pasteTip = ""
                    } else {
                        pasteTip = "剪贴板里没有文字链接（先复制网址）"
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "doc.on.clipboard")
                            .font(.system(size: 12, weight: .semibold))
                        Text("粘贴")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.white.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)

                if page.isEmpty {
                    Text("先把网址复制到剪贴板，再点这里的「粘贴」")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.4))
                } else {
                    Button {
                        page = ""
                    } label: {
                        Text("清空")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                }

                if !pasteTip.isEmpty {
                    Text(pasteTip)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var videoHint: some View {
        Text("视频区块不是页面元素，填 player_aaaa 最省事（取播放脚本里的 m3u8 地址）；也可以填 .video-tips 让程序从脚本里抠，或直接粘一条 index.m3u8 直链。")
            .font(.system(size: 11))
            .foregroundStyle(.white.opacity(0.45))
            .fixedSize(horizontal: false, vertical: true)
    }

    private var directHTMLRow: some View {
        Toggle(isOn: $directHTML) {
            VStack(alignment: .leading, spacing: 3) {
                Text("直接 HTML 直读（跳过网页导航）")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                Text(directHTML ? "每一页都直接抓 HTML（适合证书不全、正文直出的站）"
                                : "先走网页导航，加载不出来才退回 HTML 直读（最通用）")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .tint(Color(red: 0.18, green: 0.62, blue: 0.35))
        .padding(12)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var progressBlock: some View {
        if crawler.running {
            ProgressView(value: crawler.progress).tint(.green)
            Text(crawler.status)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.8))
        }
        if !crawler.finishedNote.isEmpty {
            Text(crawler.finishedNote)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.green)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !crawler.logText.isEmpty {
            Text(crawler.logText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white.opacity(0.55))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.white.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            Text("完整日志：App 文档/视频爬取/运行日志.txt    ·    崩溃追踪：漫画爬取/崩溃追踪.txt")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.38))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func field(_ label: String, text: Binding<String>, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
            TextField("", text: text, prompt: Text(hint).foregroundColor(.white.opacity(0.28)))
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(.white)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .padding(10)
                .background(Color.white.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Button {
                crawler.start(cfg: VideoCrawlConfig(page: page, close: closeSel, cover: coverSel,
                                                    title: titleSel, episodes: episodeSel,
                                                    video: videoSel, directHTML: directHTML),
                              server: server, password: password, folder: folder,
                              onFinish: {})
            } label: {
                Text(crawler.running ? "正在爬…" : "开始爬取")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(crawler.running ? Color.gray : Color(red: 0.18, green: 0.62, blue: 0.35))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .disabled(crawler.running || page.isEmpty)

            if crawler.running {
                Button {
                    crawler.cancel()
                } label: {
                    Text("停止")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 92)
                        .padding(.vertical, 14)
                        .background(Color(red: 0.6, green: 0.2, blue: 0.2))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 24)
        .padding(.top, 10)
        .background(Color.black.opacity(0.5))
    }
}
