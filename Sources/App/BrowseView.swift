import UIKit
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct FolderRoute: Hashable {
    let serverID: UUID
    let path: String
}

struct PlayTarget: Identifiable {
    let id = UUID()
    let server: ServerConfig
    let episodes: [FileItem]
    let start: Int
}

enum ConflictDecision {
    case overwrite, keepBoth, skip
}

struct ConflictCtx: Equatable {
    var item: FileItem
    var target: String
    var move: Bool
    var dir: String
}

struct BrowseView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    /// 点视频用「内置播放」还是「外接 VLC」。默认外接，选择会持久保存。
    @AppStorage(FnPlayMode.storageKey) private var externalPlay: Bool = true
    let serverID: UUID
    let path: String

    // 导航（自带前进 / 后退栈，等价网页版）
    @State private var stack: [String] = []
    @State private var forward: [String] = []

    @State private var all: [FileItem] = []
    /// 栅格实际可用宽度：卡片高度按「这格有多宽」等比算，平板 6 列也不会变形
    @State private var gridW: CGFloat = 0
    @State private var loading = false
    @State private var err: String?
    @State private var page = 1
    @State private var ascending = true
    /// 排序字段（名称 / 修改日期 / 类型 / 大小），记住上次选的
    @AppStorage("fn.sortKey") private var sortKeyRaw = "name"
    private var sortKey: FnSortKey { FnSortKey(rawValue: sortKeyRaw) ?? .name }
    @State private var menuOpen = false
    @State private var sidebarOpen = false
    // 导航条高度写死（搜索行 31 + 上边距 14 + 路径行 40 + 10 + 6 = 101）：
    // 不再靠测量，任何文件夹、任何文件数量，卡片到导航条的距离都完全一致
    private let navH: CGFloat = 101
    @State private var highlightPath: String?
    @State private var pendingFocus: String?
    /// 从文件夹退回来时：先按这个文件所在位置把页码切过去，再高亮 + 滚到中间
    @State private var keepFocusPage = false
    /// 页码不变（同一页内）时，也用它强行触发一次「高亮 + 滚动居中」
    @State private var focusTick = 0
    /// 刚刚打开的视频 / 图片，退出时用来把卡片高亮并滚回来
    @State private var lastOpenedPath: String?
    /// 从全屏播放器 / 图片预览退出后的第一次定位：无动画直接到位，避免「从顶部滑下来」
    @State private var instantFocus = false

    @State private var query = ""
    @State private var searching = false
    @State private var searchResults: [FileItem] = []
    @State private var searchOpen = false

    @State private var selectMode = false
    @State private var selected: Set<String> = []
    @State private var actionsOpenPath: String?

    @State private var playTarget: PlayTarget?
    @State private var previewItem: FileItem?

    @State private var showNewFolder = false
    @State private var newFolderName = ""
    /// 添加快捷文件（.url 卡片）
    @State private var showAddShortcut = false
    @State private var shortcutName = ""
    @State private var shortcutContent = ""
    @State private var creatingShortcut = false
    /// 重命名/去除的输入弹窗请求：带着「这次要改谁 + 输入框初始文字」一起送进弹窗，
    /// 不再靠几个零散的 @State（那样第一次点开时弹窗拿到的是上一次/默认值，框里是空的）
    @State private var promptReq: FnPromptRequest?
    @State private var removeText = ""
    /// 去除字符面板（可粘贴字符集 + 选范围）
    @State private var showStrip = false
    /// 漫画模式：打开后点 .zip 直接进漫画阅读器
    @State private var comicMode = false
    @State private var comicTarget: FileItem?
    /// 裁剪：只处理一张选中的图片
    @State private var cropTarget: FileItem?
    /// 拉伸：只处理一张选中的图片
    @State private var stretchTarget: FileItem?
    /// 上次用的字符集，下次打开自动带回来
    @AppStorage("fn.stripChars") private var stripChars = ""
    @State private var showBracketConfirm = false
    @State private var showDeleteAllConfirm = false
    @State private var deleteTarget: FileItem?
    @State private var renameTarget: FileItem?

    @State private var showPageSize = false
    @State private var pageSizeDraft = 0
    @State private var showUpload = false
    /// 当前这一页的封面是否已经取齐（false 时先显示转圈，不显示空网格）
    @State private var pageReady = true
    /// 上一次「取齐封面」对应的文件夹+页码；只有换文件夹/翻页才重新取
    @State private var gateKey = ""    /// 下载到手机：选好目标（相册 / 文件）再跑
    @State private var showDownloadOptions = false
    @State private var downloading = false
    /// 正在把系统剪贴板里的图片/视频/文件粘到 NAS（按块上传，中间显示进度条）
    @State private var pasting = false
    @State private var showPhotoPicker = false
    @State private var photoItem: PhotosPickerItem?
    /// 「手动提取封面」模式里正在抽帧的那个视频
    @State private var pickTarget: FileItem?

    @State private var conflict: ConflictCtx?
    @State private var decision: ConflictDecision?

    @State private var frames: [String: CGRect] = [:]
    @State private var deleting = false
    @State private var dragVisited: Set<String> = []
    @State private var dragLastPoint: CGPoint?
    /// 正在按住拖拽框选
    @State private var marquee = false
    /// 框选起点（窗口坐标）
    @State private var marqueeAnchor: CGPoint?
    /// 框选矩形（窗口坐标，用来画虚线和做区域命中）
    @State private var marqueeRect: CGRect?
    /// 按下时已经选中的那批（框选时在它基础上叠加，不会误清掉之前选的）
    @State private var selectionBase: Set<String> = []
    /// 本次框选里被框到过的全部条目（页面滚动后滑出框的也留着，避免来回取消选中）
    @State private var marqueeHits: Set<String> = []
    @State private var lastSwipe: CGFloat = 0
    @State private var topTick = 0

    /// 更新 / 执行时的进度提示
    @State private var syncVisible = false
    @State private var syncValue: Double = 0
    @State private var syncLabel = ""

    /// 批量提取封面：设置面板 / 时间点（秒）/ 正在跑 / 卡片刷新计数
    @State private var showBatchCover = false
    @State private var batchSecond = 5
    @State private var batchRunning = false
    /// 批量提封面的取消开关（后台线程读，所以用带锁的小盒子而不是 @State）
    @State private var batchCancelBox: FnFlagBox?
    @State private var coverTick = 0

    /// 漫画封面提取：内嵌网页爬封面的面板 / 爬取器
    @State private var showComicCover = false
    @State private var showComicCrawl = false
    /// 视频爬取：网页视频 → mp4，存到 当前目录/<标题>/（封面固定 封面.jpg）
    @State private var showVideoCrawl = false
    /// 格式转换：把选中的视频无损转封装成系统能硬解的 mp4（4K 还是 4K、画质不变）
    @State private var showHardConvert = false
    @State private var hardRunning = false
    @StateObject private var comicCrawler = ComicCoverCrawler()

    /// 选中后长按空白区域的「复制 / 移动 / 删除」小弹窗
    @State private var showBlankActions = false

    private var server: ServerConfig? { model.servers.first { $0.id == serverID } }
    private var pwd: String { server.map { model.password(for: $0) } ?? "" }
    private var pageSize: Int { model.pageSize }

    private var shownList: [FileItem] { searchOpen ? searchResults : all }

    private var totalPages: Int {
        searchOpen ? 1 : max(1, Int(ceil(Double(all.count) / Double(max(1, pageSize)))))
    }

    private var pageItems: [FileItem] {
        guard !searchOpen else { return Array(searchResults.prefix(600)) }
        let start = (page - 1) * pageSize
        guard start < all.count else { return [] }
        return Array(all[start..<min(start + pageSize, all.count)])
    }

    private var cols: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: FnPad.gridGap, alignment: .top), count: FnPad.gridColumns)
    }

    private var currentPath: String { stack.last ?? path }

    var body: some View {
        ZStack(alignment: .trailing) {
            FnColor.bg.ignoresSafeArea()

            if server == nil {
                Text("这个共享配置已不存在，请返回首页重新添加")
                    .font(.system(size: 15))
                    .foregroundStyle(FnColor.meta)
                    .padding(.top, 80)
            } else {
                // 导航条浮在内容上层：卡片往上滑会从导航条下面穿过，而不是被裁掉
                ZStack(alignment: .top) {
                    content
                        .background(FnColor.bg)
                        // 顶部留白由 content 里的实体占位块负责（不管文件多少距离都一样），
                        // 这里只负责让它跟下拉栏用同一个 0.15 秒过渡
                        .animation(.easeInOut(duration: 0.15), value: menuOpen)

                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        if !model.clipboard.isEmpty { pasteBar }
                    }

                    // 下拉栏常驻在导航条正下方：收起时整块藏在白色导航条后面，
                    // 展开时用位移滑出来 —— 和卡片间距是同一个 0.15 秒过渡，一起开始一起停
                    FnMenuPanel(items: menuItems)
                        // 阴影只在展开时给，收起时不会有阴影从导航条下沿透出来
                        .shadow(color: .black.opacity(menuOpen ? 0.20 : 0), radius: 11, y: 8)
                        .padding(.top, navH)
                        .offset(y: menuOpen ? 0 : -menuPanelHeight)
                        .allowsHitTesting(menuOpen)
                        .zIndex(2)

                    header
                        .zIndex(3)
                }
            }

            if sidebarOpen {
                FnSideButtons(canBack: true,
                              canForward: !forward.isEmpty,
                              onTop: { topTick += 1; closeSidebar() },
                              onBack: { goBack(); closeSidebar() },
                              onForward: { goForward(); closeSidebar() },
                              onHome: { dismiss() })
                    .offset(y: 40)
                    .transition(.move(edge: .trailing))
                    .zIndex(3)
            } else {
                // 右边缘往左滑 = 打开侧边栏，交给下面的 sidebarGesture 处理（这里不做遮挡）
                EmptyView()
            }

            if syncVisible {
                VStack(spacing: 10) {
                    Text(syncLabel)
                        .font(.system(size: 13))
                        .foregroundStyle(FnColor.ink)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .frame(width: 220)
                    ProgressView(value: min(1, max(0, syncValue)))
                        .progressViewStyle(.linear)
                        .tint(FnColor.blueLight)
                        .frame(width: 220)
                    Text("\(Int(min(1, max(0, syncValue)) * 100))%")
                        .font(.system(size: 12))
                        .foregroundStyle(FnColor.meta)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 16, y: 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .zIndex(20)
            }

            if let t = model.toastText {
                VStack { Spacer(); FnToast(text: t).padding(.bottom, 80) }
                    .allowsHitTesting(false)
            }
            if searching {
                VStack { Spacer(); HStack(spacing: 8) { ProgressView(); Text("正在搜索…") }
                    .padding(12).background(.ultraThinMaterial, in: Capsule()).padding(.bottom, 80) }
            }
        }
        .animation(.easeInOut(duration: 0.15), value: menuOpen)
        .animation(.easeOut(duration: 0.26), value: sidebarOpen)
        .simultaneousGesture(
            DragGesture(minimumDistance: 42)
                .onEnded { v in
                    let dx = v.translation.width
                    guard abs(dx) > 70, abs(v.translation.height) < 55 else { return }
                    if v.startLocation.x > UIScreen.main.bounds.width - 40, dx < 0 { openSidebar() }
                    else if sidebarOpen, dx > 0 { closeSidebar() }
                }
        )
        .navigationBarBackButtonHidden(true)
        .task(id: currentPath) {
            // App 被系统杀掉、再从 VLC 回来时启动通知已经丢了，
            // 这里用持久化的 pendingPath 兜底，照样把那一集高亮并滚到中间
            if let p = FnPlayMode.pendingPath {
                lastOpenedPath = p
                FnPlayMode.pendingPath = nil
                await load()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { refocusLastOpened() }
                return
            }
            await load()
        }
        // 离开这个页面时，正在跑的批量提封面立刻收手，不让它继续在后台建/毁播放器
        .onDisappear { batchCancelBox?.value = true }
        .fullScreenCover(item: $playTarget, onDismiss: {
            // 上下滑切过集的话，回来要定位到「最后看的那一集」，而不是最初点开的
            if let p = FnPlayMode.playingPath { lastOpenedPath = p }
            refocusLastOpened()
            // 播放时内存吃紧，系统会把封面缓存清掉一批；退出后立刻在后台重新灌回来，
            // 不然接着去别的文件夹会一张一张现拉（看着就是「卡很久」）
            preloadInBackground(Array(pageItems.prefix(max(12, pageSize))))
        }) { t in
            PlayerView(server: t.server, episodes: t.episodes, startIndex: t.start)
                .environmentObject(model)
        }
        // 从外接 VLC 跳回来：把刚播的那一集高亮并滚到屏幕中间
        .onReceive(NotificationCenter.default.publisher(for: .fnVLCReturn)) { note in
            if let p = FnPlayMode.pendingPath {
                lastOpenedPath = p
                FnPlayMode.pendingPath = nil
            }
            // 等这一帧布局稳定再定位（刚从后台回来时列表可能还在重排版）
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                refocusLastOpened()
            }
            let u = note.object as? URL
            if (u?.host ?? "").contains("error") {
                model.toast("VLC 打不开这一集，已回到列表")
            }
        }
        .fullScreenCover(item: $previewItem, onDismiss: { refocusLastOpened() }) { item in
            ImagePreview(server: server!, password: pwd,
                         images: shownList.filter { $0.isImage },
                         startPath: item.path)
        }
        .sheet(isPresented: conflictBinding) { conflictSheet }
        .sheet(isPresented: $showPageSize) { pageSizeSheet }
        .sheet(isPresented: $showBatchCover) { batchCoverSheet }
        .sheet(isPresented: $showHardConvert) { hardConvertSheet }
        .fullScreenCover(isPresented: $showComicCover) {
            ComicCoverSheet(crawler: comicCrawler,
                            folder: currentPath,
                            archiveCount: comicArchives.count,
                            onStart: { home, skip, loc, py in
                                guard let s = server else { return }
                                comicCrawler.onFinish = {
                                    ImageCache.shared.clear()
                                    CoverStore.shared.clearLookupCaches()
                                    coverTick += 1
                                }
                                comicCrawler.start(server: s, password: pwd, folder: currentPath,
                                                   archives: comicArchives, home: home,
                                                   skipDone: skip, locator: loc,
                                                   pinyinFallback: py)
                            },
                            onClose: { showComicCover = false })
        }
        .fullScreenCover(isPresented: $showComicCrawl) {
            ComicCrawlSheet(server: server, password: pwd, folder: currentPath,
                            onClose: {
                                showComicCrawl = false
                                coverTick += 1
                            })
        }
        .fullScreenCover(isPresented: $showVideoCrawl) {
            VideoCrawlSheet(server: server, password: pwd, folder: currentPath,
                            onClose: {
                                showVideoCrawl = false
                                coverTick += 1
                            })
        }
        .sheet(isPresented: $showAddShortcut) {
            addShortcutSheet
                .presentationDetents([.height(360), .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $pickTarget) { target in
            CoverPickView(server: server!, password: pwd, item: target,
                          siblingVideos: pageItems.filter { $0.isVideo }.map { $0.name },
                          onPreview: { img in
                              model.coverPickPreviewPath = target.path
                              model.coverPickPreview = img
                          },
                          onSaved: { img in
                              model.coverPickPreviewPath = target.path
                              model.coverPickPreview = img
                              model.toast("封面已提取并备份")
                          })
            .presentationDetents([.height(470), .large])
            .presentationDragIndicator(.visible)
        }
        .fileImporter(isPresented: $showUpload, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            Task { await handleImport(result) }
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { _, newValue in
            guard let newValue else { return }
            Task { await applyManualCover(newValue) }
        }
        .confirmationDialog("已选 \(selected.count) 项", isPresented: $showBlankActions, titleVisibility: .visible) {
            Button("复制") { setClipboard(move: false) }
            Button("移动") { setClipboard(move: true) }
            Button("删除", role: .destructive) { showDeleteAllConfirm = true }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("把这 \(selected.count) 项下载到手机？", isPresented: $showDownloadOptions,
                            titleVisibility: .visible) {
            Button("存到相册（只存图片 / 视频）") { downloadSelected(toPhotos: true) }
            Button("存到手机文件（全部类型）") { downloadSelected(toPhotos: false) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("存到相册需要允许相册写入权限；存到文件的位置是「文件」App › 我的 iPhone › 飞牛共享 › 下载。")
        }
        .confirmationDialog("全部删除选中的 \(selected.count) 项？删除后不可恢复",
                            isPresented: $showDeleteAllConfirm, titleVisibility: .visible) {
            Button("删除", role: .destructive) { Task { await deleteSelected() } }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("删除「\(deleteTarget?.name ?? "")」？",
                            isPresented: Binding(get: { deleteTarget != nil },
                                                 set: { if !$0 { deleteTarget = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let t = deleteTarget { Task { await deleteSingle(t) } }
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
        }
        .alert("新建文件夹", isPresented: $showNewFolder) {
            TextField("文件夹名称", text: $newFolderName)
            Button("取消", role: .cancel) {}
            Button("创建") { Task { await createFolder() } }
        }
        .sheet(item: $promptReq) { req in
            FnPromptSheet(title: req.title,
                          placeholder: req.placeholder,
                          seed: req.seed,
                          multilineHint: req.mode == .remove ? "可输入要删掉的文字或符号，多个用空格隔开" : nil) { text in
                let mode = req.mode
                promptReq = nil
                Task {
                    if mode == .rename {
                        if let t = renameTarget { await renameSingle(t, to: text) }
                    } else {
                        await doRemoveText(text)
                    }
                }
            }
            // 每个请求一个独立 id：换一张卡片重命名时一定是新弹窗，不会沿用上一次的输入状态
            .id(req.id)
            .presentationDetents([.height(300)])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showStrip) {
            FnStripSheet(seed: stripChars,
                         initialScope: selected.isEmpty ? .all : .selected,
                         counts: stripCounts,
                         canUseSelection: !selected.isEmpty) { text, scope in
                stripChars = text
                showStrip = false
                Task { await doStrip(text, scope: scope) }
            }
            .presentationDetents([.height(520)])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $cropTarget) { item in
            CropSheet(server: server!,
                      password: server.map { model.password(for: $0) } ?? "",
                      item: item) { _, _ in
                Task { await load() }
            }
        }
        .sheet(item: $stretchTarget) { item in
            StretchSheet(server: server!,
                         password: server.map { model.password(for: $0) } ?? "",
                         item: item) { _, _ in
                Task { await load() }
            }
        }
        .fullScreenCover(item: $comicTarget) { item in
            ComicReaderView(server: server!,
                            password: server.map { model.password(for: $0) } ?? "",
                            item: item)
        }
        .confirmationDialog(bracketPreviewText, isPresented: $showBracketConfirm, titleVisibility: .visible) {
            Button("确认改名（\(bracketTargets.count) 项）") { Task { await doBracket() } }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - 顶部

    private var header: some View {
        VStack(spacing: 0) {
            // 第一行：搜索条整体贴右，左边图标占位（网页这里原本是空白）
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { menuOpen.toggle() }
                } label: {
                    FnLogoTitle(height: FnPad.isPad ? 28 : 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)

                FnSearchBar(text: $query, placeholder: "全局搜索...") {
                    Task { await runSearch() }
                }
            }
            .padding(.horizontal, FnPad.navHPadding)
            .padding(.top, 14)

            // 第二行：当前路径（可横滑、每段可点）+ 右侧「…」
            HStack(spacing: 8) {
                Text("当前路径：")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.black)
                    .fixedSize()

                FnBreadcrumb(segs: crumbSegs, maxWidth: 205) { p in goto(p) }

                Spacer(minLength: 0)

                FnMoreChip {
                    withAnimation(.easeInOut(duration: 0.15)) { menuOpen.toggle() }
                }
            }
            .padding(.leading, FnPad.navHPadding)
            .padding(.trailing, FnPad.navHPadding)
            .frame(height: 40)
            .padding(.top, 10)
            .padding(.bottom, 6)
        }
        // 白色导航条：左右填满、下边直角、顶到状态栏；投影只加在白色底板上
        .background(
            Rectangle()
                .fill(Color.white)
                .ignoresSafeArea(edges: .top)
                .shadow(color: .black.opacity(0.10), radius: 4, x: 0, y: 2)
        )
        .padding(.bottom, 0)
    }

    /// 网页版面包屑：/  →  共享名  →  各级目录（最后一级不可点）
    private var crumbSegs: [FnCrumbSeg] {
        let cp = currentPath
        if cp == "/" {
            return [FnCrumbSeg(title: "【根目录】", path: nil)]
        }
        var out: [FnCrumbSeg] = [FnCrumbSeg(title: server?.name ?? "根目录", path: "/")]
        let comps = cp.split(separator: "/").map(String.init)
        var acc = ""
        for (i, c) in comps.enumerated() {
            acc += "/" + c
            out.append(FnCrumbSeg(title: c, path: i == comps.count - 1 ? nil : acc))
        }
        return out
    }

    private func goto(_ p: String) {
        guard p != currentPath else { return }
        forward.removeAll()
        stack.append(p)
        page = 1
        actionsOpenPath = nil
        searchOpen = false
    }

    // MARK: - 下拉菜单（18 个）

    private var allSelected: Bool {
        !pageItems.isEmpty && pageItems.allSatisfy { selected.contains($0.path) }
    }

    /// 只选中了一张图片时，才允许裁剪
    private var cropCandidate: FileItem? {
        let imgs = all.filter { selected.contains($0.path) && $0.isImage }
        return imgs.count == 1 ? imgs[0] : nil
    }

    private var menuItems: [FnMenuItem] {
        var items: [FnMenuItem] = []
        items.append(FnMenuItem(title: "正序", style: ascending ? .blue : .white, disabled: false) {
            ascending = true; resort()
        })
        items.append(FnMenuItem(title: "倒序", style: ascending ? .white : .blue, disabled: false) {
            ascending = false; resort()
        })
        // 排序字段：跟电脑资源管理器一样四种，点哪个按哪个排（再点正/倒序就是升/降）
        for k in FnSortKey.allCases {
            items.append(FnMenuItem(title: k.title, style: sortKey == k ? .blue : .white,
                                    disabled: all.count < 2) {
                sortKeyRaw = k.rawValue
                resort()
            })
        }
        items.append(FnMenuItem(title: "显示数量", style: .white, disabled: false) {
            pageSizeDraft = pageSize
            showPageSize = true
        })
        items.append(FnMenuItem(title: "添加共享", style: .green, disabled: false) {
            model.toast("回到首页点「…」→「添加共享」")
        })
        items.append(FnMenuItem(title: allSelected ? "取消全选" : "全选",
                                style: allSelected ? .blue : .white,
                                disabled: pageItems.isEmpty) {
            if allSelected {
                selected.removeAll()
            } else {
                selectMode = true
                selected.formUnion(pageItems.map { $0.path })
            }
        })
        items.append(FnMenuItem(title: "全部删除", style: .white, disabled: selected.isEmpty) {
            showDeleteAllConfirm = true
        })
        items.append(FnMenuItem(title: "去除", style: .white, disabled: all.isEmpty) {
            removeText = ""
            showStrip = true
        })
        items.append(FnMenuItem(title: "添加[]", style: .white, disabled: selected.isEmpty) {
            showBracketConfirm = true
        })
        items.append(FnMenuItem(title: "复制", style: model.clipMode == .copy ? .blue : .white,
                                disabled: selected.isEmpty) { setClipboard(move: false) })
        items.append(FnMenuItem(title: "粘贴", style: .white,
                                disabled: model.clipboard.isEmpty && !FnClipboard.hasContent()) {
            if model.clipboard.isEmpty {
                // 剪贴板里是手机拷来的图片 / 视频 / 文件：按块上传，进度条会出现在中间
                Task { await pasteFromClipboard() }
            } else {
                Task { await runPaste(model.clipboard, to: currentPath, move: false, from: model.clipboardDir) }
            }
        })
        items.append(FnMenuItem(title: "移动", style: model.clipMode == .move ? .blue : .white,
                                disabled: selected.isEmpty) { setClipboard(move: true) })
        items.append(FnMenuItem(title: "移动确认", style: .white,
                                disabled: model.clipboard.isEmpty || model.clipMode != .move) {
            Task { await runPaste(model.clipboard, to: currentPath, move: true, from: model.clipboardDir) }
        })
        // 备份图片：只备份当前这个文件夹（含所有子文件夹），不再整盘扫
        items.append(FnMenuItem(title: "备份图片", style: .white, disabled: server == nil || currentPath.isEmpty) {
            guard let s = server else { model.toast("还没连上共享"); return }
            model.startImageBackup(server: s, path: currentPath)
        })
        if model.backupRunning {
            items.append(FnMenuItem(title: "取消备份", style: .white, disabled: false) {
                model.cancelImageBackup()
                model.toast("正在停止备份…")
            })
        }
        // 清理备份：把 NAS 上已经删掉的文件，在本地备份里一并删掉（和备份是两个独立按钮）
        items.append(FnMenuItem(title: "清理备份", style: .white, disabled: server == nil || currentPath.isEmpty || model.backupRunning) {
            guard let s = server else { model.toast("还没连上共享"); return }
            model.startCleanupBackup(server: s, path: currentPath)
        })
        items.append(FnMenuItem(title: "上传文件", style: .white, disabled: false) {
            showUpload = true
        })
        // 下载文件：把选中的文件存到手机（图片/视频进相册，其它进「文件」App）
        items.append(FnMenuItem(title: downloading ? "正在下载…" : "下载文件", style: .white,
                                disabled: downloading) {
            guard !selected.isEmpty else {
                model.toast("先在卡片标题上长按进入选择，选中要下载的文件")
                return
            }
            showDownloadOptions = true
        })
        // 开关型：打开后点视频 = 弹时间轴手动抽帧；关闭后点视频 = 正常全屏播放
        items.append(FnMenuItem(title: model.coverPickMode ? "手动提取封面 ✓" : "手动提取封面",
                                style: model.coverPickMode ? .blue : .white,
                                disabled: false) {
            model.coverPickMode.toggle()
            if !model.coverPickMode {
                model.coverPickPreview = nil
                model.coverPickPreviewPath = nil
            }
            model.toast(model.coverPickMode ? "已进入提取封面模式：点视频拖时间轴" : "已退出提取封面模式")
        })
        // 批量提取封面：设一个时间点（秒），给当前页所有视频抽这一帧
        items.append(FnMenuItem(title: "批量提取封面", style: .white, disabled: false) {
            showBatchCover = true
        })
        // 漫画封面提取：内嵌漫画站网页，按压缩包名逐个搜封面，存到「同目录/图片/同名.jpg」
        items.append(FnMenuItem(title: "漫画封面提取", style: .white,
                                disabled: server == nil || currentPath.isEmpty) {
            showComicCover = true
        })
        // 漫画爬取：全屏爬取模式，输入网页里的定位代码，把整部漫画下回来打成 ZIP
        items.append(FnMenuItem(title: "漫画爬取", style: .white, disabled: false) {
            showComicCrawl = true
        })
        // 视频爬取：跟漫画爬取同一套定位思路，但把网页视频转成 mp4，连封面一起存到 当前目录/<视频标题>/
        items.append(FnMenuItem(title: "视频爬取", style: .white,
                                disabled: server == nil || currentPath.isEmpty) {
            showVideoCrawl = true
        })
        // 格式转换：把选中的视频无损转封装成系统能硬解、能秒拖的 mp4（参考「能流畅硬解」的成品）
        items.append(FnMenuItem(title: "格式转换", style: .white,
                                disabled: server == nil || hardTargets.isEmpty || hardRunning) {
            showHardConvert = true
        })
        // 上传封面（从相册选图当封面，写给选中的文件夹 / 当前目录的 封面.jpg）
        items.append(FnMenuItem(title: "上传封面", style: .white, disabled: false) {
            showPhotoPicker = true
        })
        // 裁剪图片：选中一张图片后点这里，进裁剪界面，保存直接覆盖服务器上那张图
        items.append(FnMenuItem(title: "裁剪图片", style: .white, disabled: cropCandidate == nil) {
            cropTarget = cropCandidate
        })
        // 拉伸图片：拖四条边把画面拉宽拉长，保存覆盖原图
        items.append(FnMenuItem(title: "拉伸图片", style: .white, disabled: cropCandidate == nil) {
            stretchTarget = cropCandidate
        })
        // 漫画模式：打开后点文件夹里的 .zip 就是看漫画
        items.append(FnMenuItem(title: comicMode ? "漫画模式 ✓" : "漫画模式",
                                style: comicMode ? .blue : .white, disabled: false) {
            comicMode.toggle()
            model.toast(comicMode ? "已进入漫画模式：点 ZIP 解压看漫画" : "已退出漫画模式")
        })
        items.append(FnMenuItem(title: "新建文件夹", style: .white, disabled: false) {
            newFolderName = ""
            showNewFolder = true
        })
        // 添加快捷文件：输入名称 + 链接，在当前目录生成一张 .url 卡片
        items.append(FnMenuItem(title: "添加快捷文件", style: .white, disabled: false) {
            shortcutName = ""
            shortcutContent = ""
            showAddShortcut = true
        })
        // 播放方式切换：名字显示当前生效的那个，点一下换成另一个
        // 外接=蓝底白字（当前在用外接），内置=白底蓝字
        items.append(FnMenuItem(title: externalPlay ? "外接播放" : "内置播放",
                                style: externalPlay ? .blue : .white,
                                disabled: false) {
            externalPlay.toggle()
            model.toast(externalPlay ? "点视频将跳转 VLC 播放" : "点视频将用内置播放器播放")
        })
        return items
    }

    // MARK: - 内容

    @ViewBuilder
    private var content: some View {
        if loading && all.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text("正在读取目录…").font(.system(size: 14)).foregroundStyle(FnColor.meta)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let err, all.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(FnColor.orange)
                Text(err).font(.system(size: 14)).foregroundStyle(FnColor.meta)
                    .multilineTextAlignment(.center).padding(.horizontal, 24)
                Button("重试") { Task { await load() } }
                    .padding(.horizontal, 20).padding(.vertical, 9)
                    .background(FnColor.blueLight, in: RoundedRectangle(cornerRadius: 8))
                    .foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if pageItems.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "folder").font(.system(size: 44)).foregroundStyle(Color(hex: 0xC6CCD8))
                Text(searchOpen ? "没有搜索结果" : "空文件夹").font(.system(size: 15)).foregroundStyle(FnColor.meta)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    // 顶部留白用实体占位块：不管这页有几个文件，距离都完全一致；
                    // 展开下拉栏时它和面板位移在同一个 0.15 秒动画里一起变、一起停
                    Color.clear
                        .frame(height: navH + (menuOpen ? 52 : 10))
                        .id("top")
                    // 空白区域：已经选了文件时长按，弹出「复制 / 移动 / 删除」
                    // 用 ZStack 垫在卡片下面，卡片自己的手势照旧优先。
                    // 必须 .top 对齐：垫底层有 320 的最小高度，默认居中会把卡片整体往下推，
                    // 文件少（比如只有 2 个文件夹）时卡片就离导航条更远 —— 这就是距离不一致的根源
                    ZStack(alignment: .top) {
                        Color.clear
                            .frame(maxWidth: .infinity, minHeight: 320)
                            .contentShape(Rectangle())
                            .onLongPressGesture(minimumDuration: 0.35) {
                                if selectMode && !selected.isEmpty { showBlankActions = true }
                            }
                        LazyVGrid(columns: cols, spacing: 14) {
                            ForEach(Array(pageItems.enumerated()), id: \.element.id) { idx, item in
                                cell(item, index: idx)
                                    .id(item.path)
                                    .background(
                                        GeometryReader { g in
                                            Color.clear
                                                .onAppear { frames[item.path] = g.frame(in: .global) }
                                                .onChange(of: g.frame(in: .global)) { _, new in
                                                    // 滚动时每帧都在变，位置只挪了零点几像素就没必要刷新状态，
                                                    // 否则整片 @State 每帧重写一次，滑动会发烫、久了还会卡死
                                                    if let old = frames[item.path],
                                                       abs(old.minY - new.minY) < 0.5,
                                                       abs(old.minX - new.minX) < 0.5,
                                                       abs(old.width - new.width) < 0.5,
                                                       abs(old.height - new.height) < 0.5 { return }
                                                    frames[item.path] = new
                                                }
                                        }
                                    )
                            }
                        }
                        .padding(.horizontal, FnPad.gridHPadding)
                        .padding(.top, 0)
                        .coordinateSpace(name: "grid")
                        .background(
                            GeometryReader { g in
                                Color.clear
                                    .onAppear { gridW = g.size.width }
                                    .onChange(of: g.size.width) { _, n in gridW = n }
                            }
                        )
                        // 框选时显示一个虚线框（仅用于确认框选范围，不影响命中）
                        if let r = marqueeRect, r.width > 1 || r.height > 1 {
                            GeometryReader { g in
                                let o = g.frame(in: .global).origin
                                Path { p in
                                    p.addRect(CGRect(x: r.minX - o.x, y: r.minY - o.y,
                                                     width: r.width, height: r.height))
                                }
                                .stroke(Color(hex: 0x2F6BFF),
                                        style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                            }
                            .allowsHitTesting(false)
                        }
                        // 选择模式铺一层 UIKit 手势层：点=单选，按下滑动=框选
                        if selectMode { selectionLayer }
                    }

                    if !searchOpen { pager.padding(.bottom, 44) }
                }
                .refreshable { await pullRefresh() }
                .scrollIndicators(.hidden)
                // 不再用 .defaultScrollAnchor(.top)：从播放器/图片退出时它会把列表拽回顶部，
                // 再滑下来居中，来回晃一下。回顶部改由下面两个 onChange 明确控制
                // 滚动始终可用；选择模式下的拖动由 UIKit 手势层自己接管并做边缘自动滚动
                .scrollDisabled(false)
                // 内容一直画到屏幕最底下，底部不会再露出一条白色区域
                .ignoresSafeArea(edges: .bottom)
                .safeAreaPadding(.bottom, 30)
                .simultaneousGesture(swipeGesture)
                .onChange(of: currentPath) { _, _ in
                    // 从子文件夹退回来 / 前进进来时 pendingFocus 已经设好，
                    // 这时候不能先跳顶部，否则会「跳顶 → 再滑到中间」晃一下
                    if pendingFocus == nil { proxy.scrollTo("top", anchor: .top) }
                }
                .onChange(of: topTick) { _, _ in
                    withAnimation { proxy.scrollTo("top", anchor: .top) }
                }
                // 翻页（首页/上一页/下一页/末页/直接点页码）都回到顶部，避免停在上一页的底部看到空白
                .onChange(of: page) { _, _ in
                    // 换页时清掉上一页残留的卡片坐标，否则点击可能命中一张已经不存在的卡片（表现为点了没反应）
                    let valid = Set(pageItems.map(\.path))
                    frames = frames.filter { valid.contains($0.key) }
                    // 为了「定位到某个文件」而自动切页时（pendingFocus 非空），不要先回顶部
                    if pendingFocus == nil {
                        withAnimation { proxy.scrollTo("top", anchor: .top) }
                    }
                }
                // 前进 / 后退 / 退出播放器、图片：立刻亮起来，同时滚到视窗中间；亮的时间稍短一点
                .onChange(of: pageItems.map(\.path)) { _, _ in applyFocus(proxy) }
                .onChange(of: focusTick) { _, _ in applyFocus(proxy) }
            }
            // 这一页的封面没取齐之前先不显示网格：骨架不闪、也不一张张冒图
            .opacity(pageReady ? 1 : 0)
            .allowsHitTesting(pageReady)
            .overlay {
                if !pageReady {
                    ProgressView().tint(FnColor.blueLight)
                }
            }
        }
    }

    // MARK: 卡片

    /// 滚动居中 + 高亮：从文件夹返回、从播放器/图片退出、翻页回来后都用这一套
    /// 顺序很重要：先把卡片滚到视窗正中间，等滚动停下来，再亮一下 —— 反过来会「先亮在远处、再滑过来」，很晃眼
    private func applyFocus(_ proxy: ScrollViewProxy) {
        guard let p = pendingFocus else { return }
        guard pageItems.contains(where: { $0.path == p }) else {
            // 页码/列表还没切到位：等下一轮 pageItems 变化再试，但别一直压着「回顶部」这个开关
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                if pendingFocus == p { pendingFocus = nil }
            }
            return
        }
        pendingFocus = nil
        // 从全屏播放器 / 图片预览退出时，系统会把列表滚动位置重置回顶部。
        // 这种时候必须「瞬间到位」再亮，否则会看见列表从顶部一路滑下来（很晃眼）
        let instant = instantFocus
        instantFocus = false
        // 目标卡片在这一页的第一行（上面没有任何卡片）时，居中会把整页内容往下推、
        // 卡片上方留出一片空白；这种情况改成回到顶部，再亮
        let idxInPage = pageItems.firstIndex(where: { $0.path == p }) ?? 0
        let noCardAbove = idxInPage < FnPad.gridColumns
        DispatchQueue.main.asyncAfter(deadline: .now() + (instant ? 0.02 : 0.10)) {
            if noCardAbove {
                if instant {
                    proxy.scrollTo("top", anchor: .top)
                } else {
                    withAnimation(.easeInOut(duration: 0.30)) {
                        proxy.scrollTo("top", anchor: .top)
                    }
                }
            } else if instant {
                // 无动画直接落到中间：视觉上就是"退出后卡片已经在中间"
                proxy.scrollTo(p, anchor: .center)
            } else {
                withAnimation(.easeInOut(duration: 0.30)) {
                    proxy.scrollTo(p, anchor: .center)
                }
            }
            // 兜一层：万一系统在下一帧又把偏移拉回顶部，这里再瞬间纠一次，用户看不到位移
            if !noCardAbove {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) {
                    if let f = frames[p], (f.minY < 110 || f.maxY > UIScreen.main.bounds.height - 40) {
                        proxy.scrollTo(p, anchor: .center)
                    }
                }
            }
            // 等滚动停下来再触发显示效果
            DispatchQueue.main.asyncAfter(deadline: .now() + (instant ? 0.14 : 0.34)) {
                withAnimation(.easeOut(duration: 0.12)) { highlightPath = p }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.80) {
                    if highlightPath == p {
                        withAnimation(.easeOut(duration: 0.25)) { highlightPath = nil }
                    }
                }
            }
        }
    }

    /// 退出播放器 / 图片预览后：回到列表把这个文件高亮并滚到中间
    private func refocusLastOpened() {
        guard let p = lastOpenedPath else { return }
        guard let idx = all.firstIndex(where: { $0.path == p }) else { return }
        // 上下滑切集可能已经跨页了：先切到它所在的那一页，否则这页里根本没这张卡
        let np = idx / max(1, pageSize) + 1
        if np != page { page = np }
        pendingFocus = p
        // 全屏返回时列表偏移会被系统重置到顶部，这里标记一下：直接瞬间定位，不做滚动动画
        instantFocus = true
        focusTick &+= 1
    }

    /// 每一格卡片的实际宽度（栅格宽度 - 左右内边距 - 列间距），卡片按这个宽度算高度
    private var cardWidth: CGFloat {
        let n = CGFloat(FnPad.gridColumns)
        guard gridW > 0 else { return 0 }
        return max(60, (gridW - FnPad.gridHPadding * 2 - FnPad.gridGap * (n - 1)) / n)
    }

    /// 卡片高度的基准宽度：故意用「改动前」的列宽（左右各 10、列间距 9）算，
    /// 所以卡片变窄了但高度一点没变，纵向间距也就不会被撑开
    private var heightBasisWidth: CGFloat {
        let n = CGFloat(FnPad.gridColumns)
        guard gridW > 0 else { return 0 }
        return max(60, (gridW - 20 - 9 * (n - 1)) / n)
    }

    @ViewBuilder
    private func cell(_ item: FileItem, index: Int = 0) -> some View {        FnFileCard(item: item,
                   server: server!,
                   password: pwd,
                   selected: selected.contains(item.path),
                   selectMode: selectMode,
                   actionsOpen: actionsOpenPath == item.path,
                   highlight: highlightPath == item.path,
                   previewCover: model.coverPickPreviewPath == item.path ? model.coverPickPreview : nil,
                   refreshTick: coverTick,
                   onTitleTap: {
                       if selectMode {
                           toggle(item.path)
                       } else {
                           actionsOpenPath = (actionsOpenPath == item.path) ? nil : item.path
                       }
                   },
                   onTitleLongPress: { toggleSelectMode() },
                   onDelete: { deleteTarget = item },
                   onRename: {
                       renameTarget = item
                       promptReq = FnPromptRequest(title: "重命名",
                                                   placeholder: "新名称",
                                                   seed: item.name,
                                                   mode: .rename)
                   },
                   cardWidth: cardWidth,
                   heightWidth: heightBasisWidth,
                   appearIndex: index)
            .contentShape(Rectangle())
            .onTapGesture {
                if selectMode {
                    toggle(item.path)
                } else {
                    actionsOpenPath = nil
                    open(item)
                }
            }
            // 选择模式下所有点击/长按都交给上面的 UIKit 手势层统一处理，
            // 否则卡片自己的手势和手势层会各自触发一次，点一下等于选两次 = 看起来没反应
            .allowsHitTesting(!selectMode)
    }

    /// 长按标题栏：没进选择模式就进入，已进入就退出并清空选中
    private func toggleSelectMode() {
        if selectMode {
            selectMode = false
            selected.removeAll()
            marquee = false
            marqueeAnchor = nil
            marqueeRect = nil
            selectionBase = []
            dragVisited.removeAll()
            dragLastPoint = nil
        } else {
            selectMode = true
            actionsOpenPath = nil
        }
    }


    /// 选择模式手势层（UIKit 实现，见 SelectionLayer.swift）
    private var selectionLayer: some View {
        FnSelectionLayer(
            onTap: { pt in
                // 点卡片 = 选中 / 取消单张；点空白 = 取消全部选中
                if let hit = hitPath(pt) {
                    toggle(hit)
                } else {
                    selected.removeAll()
                }
            },
            onBegin: { pt in
                marquee = true
                marqueeAnchor = pt
                selectionBase = selected
                marqueeHits = []
                marqueeRect = CGRect(origin: pt, size: .zero)
                applyMarquee(to: pt)
            },
            onMove: { pt in
                guard marquee else { return }
                applyMarquee(to: pt)
            },
            onEnd: {
                marquee = false
                marqueeAnchor = nil
                marqueeRect = nil
                selectionBase = []
                marqueeHits = []
            },
            onTitleLongPress: { _ in toggleSelectMode() },
            isTitlePoint: { pt in isTitlePoint(pt) }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 用「起点→当前点」围成的矩形去命中卡片：区域内（哪怕只是压到一角）全部选中，
    /// 和电脑上鼠标拉框选文件是一个意思，不再只看手指划过的那条线
    private func applyMarquee(to pt: CGPoint) {
        guard let a = marqueeAnchor else { return }
        let r = CGRect(x: min(a.x, pt.x), y: min(a.y, pt.y),
                       width: abs(pt.x - a.x), height: abs(pt.y - a.y))
        marqueeRect = r
        var next = selectionBase
        let valid = Set(pageItems.map(\.path))
        for (k, f) in frames where valid.contains(k) && f.intersects(r) {
            next.insert(k)
            // 划过一次就记下来：页面滚动时卡片会从框里滑出去，不能因此把它取消掉
            marqueeHits.insert(k)
        }
        // 之前划过、现在因为页面滚动已经不在框里的，也保持选中
        next.formUnion(marqueeHits)
        selected = next
    }

    /// 封面高度 = 卡片总高 − 标题栏（38pt，和 FnFileCard 里一致）。
    /// 普通卡的封面比原来按比例算的高 12pt，判定线要跟着一起下移，否则长按会误判
    private func coverHeight(of item: FileItem) -> CGFloat {
        let bracket = item.name.contains("[") || item.name.contains("]")
        let isCompact = item.isVideo && !bracket
        guard let r = frames[item.path], r.height > 0 else {
            return isCompact ? 80 : 157
        }
        return max(0, r.height - 38)
    }

    /// 这个点是不是落在某张卡片的标题栏（文件名 / 大小那一块）上
    private func isTitlePoint(_ p: CGPoint) -> Bool {
        guard let hit = hitPath(p), let r = frames[hit],
              let item = pageItems.first(where: { $0.path == hit }) else { return false }
        return p.y >= r.minY + coverHeight(of: item)
    }

    /// 点落在哪张卡上（缝隙也留 12pt 容差，命中最近的一张）
    /// 只在「当前这页真实存在的卡片」里找：上一页/上次搜索残留的旧坐标会把点击吃掉，表现就是怎么点都选不上
    private func hitPath(_ p: CGPoint) -> String? {
        let valid = Set(pageItems.map(\.path))
        var best: (String, CGFloat)?
        for (k, r) in frames where valid.contains(k) {
            let dx = max(r.minX - p.x, 0, p.x - r.maxX)
            let dy = max(r.minY - p.y, 0, p.y - r.maxY)
            let d = hypot(dx, dy)
            if d == 0 { return k }
            if d <= 12, best == nil || d < best!.1 { best = (k, d) }
        }
        return best?.0
    }

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 40)
            .onEnded { v in
                guard !selectMode else { return }
                let dx = v.translation.width
                let dy = v.translation.height
                guard abs(dx) > 70, abs(dy) < 55 else { return }
                // 从右边缘往左滑 → 弹出侧边栏（网页 .sidebar 同一套）
                if v.startLocation.x > UIScreen.main.bounds.width - 40, dx < 0 {
                    openSidebar(); return
                }
                if sidebarOpen, dx > 0 { closeSidebar(); return }
                if dx > 0 { goBack() } else { goForward() }
            }
    }

    // MARK: 分页（首页 / 上一页 / 页码 / 下一页 / 末页）

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// 手机端一排太长会顶到屏幕两边，所以只放 3 个页码（当前页居中，两端用 … 补）；
    /// 平板屏幕宽，保留原来多页码的排法
    private var pageNumbers: [Int] {
        let tp = totalPages
        if isPad {
            if tp <= 7 { return Array(1...tp) }
            var out: [Int] = []
            let lo = max(1, page - 2)
            let hi = min(tp, page + 2)
            for i in lo...hi { out.append(i) }
            return out
        }
        if tp <= 3 { return Array(1...tp) }
        let cur = min(max(page, 2), tp - 1)
        return [cur - 1, cur, cur + 1]
    }

    private var pager: some View {
        HStack(spacing: isPad ? 6 : 4) {
            pageBtn("首页", enabled: page > 1) { page = 1 }
            pageBtn("上一页", enabled: page > 1) { page = max(1, page - 1) }

            if let f = pageNumbers.first, f > 1 {
                Text("…").font(.system(size: 13)).foregroundStyle(FnColor.meta)
            }
            ForEach(pageNumbers, id: \.self) { n in
                Button { page = n } label: {
                    Text("\(n)")
                        .font(.system(size: 13))
                        .lineLimit(1)
                        .foregroundStyle(n == page ? .white : FnColor.ink)
                        .frame(minWidth: isPad ? 30 : 26, minHeight: isPad ? 30 : 28)
                        .background(n == page ? FnColor.blueLight : Color.white,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6)
                            .stroke(n == page ? Color.clear : Color(hex: 0xDDE1E7), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            if let l = pageNumbers.last, l < totalPages {
                Text("…").font(.system(size: 13)).foregroundStyle(FnColor.meta)
            }

            pageBtn("下一页", enabled: page < totalPages) { page = min(totalPages, page + 1) }
            pageBtn("末页", enabled: page < totalPages) { page = totalPages }
        }
        .padding(.horizontal, isPad ? 6 : 2)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
    }

    private func pageBtn(_ title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: isPad ? 13 : 12))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(enabled ? FnColor.blueLight : Color(hex: 0xB9C0CC))
                .padding(.horizontal, isPad ? 8 : 5)
                .frame(minHeight: isPad ? 30 : 28)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .stroke(enabled ? FnColor.blueLight : Color(hex: 0xDDE1E7), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    // MARK: 粘贴条

    private var pasteBar: some View {
        HStack(spacing: 8) {
            Text("待\(model.clipMode == .move ? "移动" : "粘贴") \(model.clipboard.count) 项")
                .font(.system(size: 13)).foregroundStyle(FnColor.ink)
            Spacer()
            FnButton(title: "粘贴到这里", style: .blue) {
                Task { await runPaste(model.clipboard, to: currentPath, move: model.clipMode == .move, from: model.clipboardDir) }
            }
            .frame(width: 120)
            Button {
                model.clipboard = []
                model.clipMode = .none
            } label: {
                Image(systemName: "xmark").font(.system(size: 12)).foregroundStyle(FnColor.meta)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.white)
        .overlay(Rectangle().fill(Color(hex: 0xE6E9EF)).frame(height: 1), alignment: .top)
    }

    // MARK: 弹窗

    private var conflictBinding: Binding<Bool> {
        Binding(get: { conflict != nil }, set: { if !$0 { conflict = nil } })
    }

    private var conflictSheet: some View {
        VStack(spacing: 0) {
            Text("同名文件已存在").font(.system(size: 17, weight: .semibold)).foregroundStyle(FnColor.ink)
                .padding(.top, 18)
            Text(conflict?.item.name ?? "").font(.system(size: 13)).foregroundStyle(FnColor.meta)
                .lineLimit(1).padding(.top, 6).padding(.horizontal, 20)

            HStack(spacing: 10) {
                Button { resolve(.overwrite) } label: {
                    Text("覆盖").font(.system(size: 15)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(FnColor.red, in: RoundedRectangle(cornerRadius: 8))
                }
                Button { resolve(.keepBoth) } label: {
                    Text("保留两个").font(.system(size: 15)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(FnColor.blue, in: RoundedRectangle(cornerRadius: 8))
                }
                Button { resolve(.skip) } label: {
                    Text("跳过").font(.system(size: 15)).foregroundStyle(FnColor.ink)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color(hex: 0xF2F4F7), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(16)
            Button { decision = nil; conflict = nil } label: {
                Text("取消剩余").font(.system(size: 14)).foregroundStyle(FnColor.meta)
            }
            .buttonStyle(.plain)
            .padding(.bottom, 16)
        }
        .presentationDetents([.height(220)])
        .presentationDragIndicator(.visible)
    }

    private var pageSizeSheet: some View {
        VStack(spacing: 16) {
            Text("显示数量").font(.system(size: 17, weight: .semibold)).foregroundStyle(FnColor.ink)
                .padding(.top, 20)
            HStack(spacing: 14) {
                // 每按一次 ±1，最小 1 个，最大不设上限
                StepBtn(title: "−") { changePageSize(-1) }
                TextField("数量", text: Binding(
                    get: { String(pageSizeDraft) },
                    set: { text in
                        let digits = text.filter { $0.isNumber }
                        pageSizeDraft = Int(digits) ?? 0
                        applyPageSize()
                    }
                ))
                .keyboardType(.numberPad)
                .multilineTextAlignment(.center)
                .font(.system(size: 18))
                .frame(width: 92, height: 40)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(FnColor.border, lineWidth: 1))
                StepBtn(title: "＋") { changePageSize(1) }
            }
            Text("每页 \(pageSize) 项，共 \(max(1, totalPages)) 页")
                .font(.system(size: 13)).foregroundStyle(FnColor.meta)
            FnButton(title: "完成", style: .blue) { showPageSize = false }
                .frame(width: 160)
            Spacer()
        }
        .presentationDetents([.height(240)])
        .onAppear { pageSizeDraft = pageSize }
    }

    private func changePageSize(_ delta: Int) {
        pageSizeDraft = max(1, pageSizeDraft + delta)
        applyPageSize()
    }

    // MARK: - 批量提取封面

    private var pageVideos: [FileItem] {
        pageItems.filter { $0.isVideo }
    }

    // MARK: - 格式转换

    /// 选中的视频（没有选中就空 → 菜单里的「格式转换」是灰的）
    private var hardTargets: [FileItem] {
        all.filter { selected.contains($0.path) && !$0.isDirectory && $0.isVideo }
    }

    private var hardConvertSheet: some View {
        let items = hardTargets
        let usable = items.filter { HardConvert.canHandle($0.name) }
        let skipped = items.count - usable.count
        return VStack(spacing: 12) {
            Text("格式转换")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(FnColor.ink)
                .padding(.top, 20)

            Text("选中 \(items.count) 个视频，可转 \(usable.count) 个")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(FnColor.ink)

            Text("视频码流原样搬运（不解码不重编码）：4K 还是 4K，画质一点不掉\n只重排容器 + 写全索引，让系统播放器能定位、拖动秒到位\n4K HEVC 10bit 这类编码在 App 的 VLC 里仍然只能软解——要真硬解选下面的第二个")
                .font(.system(size: 11))
                .foregroundStyle(FnColor.meta)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14)

            Text("输出到同一文件夹：无损版加「_硬解.mp4」· 硬解版加「_硬解H264.mp4」")
                .font(.system(size: 11))
                .foregroundStyle(FnColor.meta)
                .multilineTextAlignment(.center)

            if skipped > 0 {
                Text("其中 \(skipped) 个是 mkv/avi 等容器，这一版先跳过")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            }

            FnButton(title: hardRunning ? "正在转换…" : "无损转封装（不改画质）", style: .blue) {
                startHardConvert(reencode: false)
            }
            .frame(width: 240)
            .disabled(hardRunning || usable.isEmpty)
            .opacity((hardRunning || usable.isEmpty) ? 0.5 : 1)

            FnButton(title: hardRunning ? "正在转换…" : "转 H.264 8bit（真硬解·略掉画质）", style: .green) {
                startHardConvert(reencode: true)
            }
            .frame(width: 270)
            .disabled(hardRunning || usable.isEmpty)
            .opacity((hardRunning || usable.isEmpty) ? 0.6 : 1)

            HStack(spacing: 10) {
                FnLogButton(label: "运行/崩溃日志")
                Text("转换完直接播放对比拖动")
                    .font(.system(size: 10))
                    .foregroundStyle(FnColor.meta)
            }

            Spacer()
        }
        .presentationDetents([.height(420)])
    }

    private func startHardConvert(reencode: Bool) {
        let modeName = reencode ? "H.264 硬解版" : "无损转封装"
        guard let server else { model.toast("还没连上共享"); return }
        guard !hardRunning else { return }
        let items = hardTargets
        guard !items.isEmpty else { model.toast("先在卡片标题上长按进入选择，选中要转换的视频"); return }
        FnLog.log("转换", "开始（\(modeName)）：选中 \(items.count) 个视频，共享 \(server.share)")
        showHardConvert = false
        hardRunning = true
        syncVisible = true
        syncValue = 0
        syncLabel = "准备转换…"

        Task {
            let fm = FileManager.default
            var ok = 0, fail = 0, skip = 0
            let total = max(1, items.count)

            for (i, it) in items.enumerated() {
                if Task.isCancelled { break }
                let base = Double(i) / Double(total)

                // 容器不支持：写日志、跳过，不假装成功
                let ext = it.fileExtension
                guard HardConvert.canHandle(it.name) else {
                    skip += 1
                    FnLog.log("转换", "跳过 \(it.name)：容器 .\(ext) 这一版不支持")
                    await MainActor.run {
                        self.syncValue = Double(i + 1) / Double(total)
                        self.syncLabel = "跳过 \(it.name)（.\(ext) 暂不支持）"
                    }
                    continue
                }

                await MainActor.run { self.syncLabel = "转换 \(i + 1)/\(total)：\(it.name)" }

                let tmpSrc = fm.temporaryDirectory
                    .appendingPathComponent("hc_" + UUID().uuidString + "_" + FnDownload.sanitize(it.name))
                let baseName = (it.name as NSString).deletingPathExtension
                let tmpOut = fm.temporaryDirectory
                    .appendingPathComponent("hc_" + UUID().uuidString + "_" + baseName + ".mp4")

                // 空间预检：输入 + 输出 ≈ 2 倍大小，不够就直接说清楚，别下到一半才炸
                let need = it.size * 2 + 300 * 1024 * 1024
                let free: Int64 = (try? fm.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                    .volumeAvailableCapacityForImportantUsage ?? 0
                if need > 0, free < need {
                    fail += 1
                    let needGB = Double(need) / 1_073_741_824
                    let freeGB = Double(free) / 1_073_741_824
                    FnLog.log("转换", "跳过 \(it.name)：空间不够，需要 \(String(format: "%.1f", needGB)) GB，只剩 \(String(format: "%.1f", freeGB)) GB")
                    await MainActor.run { self.syncLabel = "空间不够，跳过 \(it.name)" }
                    continue
                }

                let started = Date()
                do {
                    // 1. NAS → 本地（自己读、自己转、自己传回，不碰原文件）
                    FnLog.log("转换", "下载 \(it.name)（\(it.sizeText)）")
                    try await SMBStore.shared.downloadChunkedWithRetry(
                        server: server, password: pwd, path: it.path, to: tmpSrc,
                        expectedSize: it.size, attempts: 3, perAttemptSeconds: 60
                    ) { done, all in
                        let frac = all > 0 ? Double(done) / Double(all) : 0
                        let secs = max(0.2, Date().timeIntervalSince(started))
                        let mbs = Double(done) / 1_048_576 / secs
                        let eta = mbs > 0.5 && all > done ? Double(all - done) / 1_048_576 / mbs : 0
                        DispatchQueue.main.async {
                            self.syncValue = base + frac * 0.45 / Double(total)
                            self.syncLabel = "下载 \(i + 1)/\(total)：\(it.name)  \(Int(frac * 100))% · \(String(format: "%.1f", mbs)) MB/s"
                                + (eta > 1 ? " · 约剩 \(Int(eta / 60)):\(String(format: "%02d", Int(eta) % 60))" : "")
                        }
                    }

                    // 2. 本地转：无损直通 或 重编码成 H.264 8bit
                    let convStart = Date()
                    if reencode {
                        try await HardConvert.reencodeH264(local: tmpSrc, to: tmpOut,
                                                           note: { s in FnLog.log("转换", "\(it.name) · \(s)") },
                                                           progress: { p in
                            let secs = max(0.2, Date().timeIntervalSince(convStart))
                            DispatchQueue.main.async {
                                self.syncValue = base + (0.45 + p * 0.35) / Double(total)
                                self.syncLabel = "重编码 H.264 \(i + 1)/\(total)：\(it.name)  \(Int(p * 100))% · 已用 \(Int(secs))s"
                            }
                        })
                    } else {
                        try await HardConvert.convert(local: tmpSrc, to: tmpOut,
                                                      note: { s in FnLog.log("转换", "\(it.name) · \(s)") },
                                                      progress: { p in
                            DispatchQueue.main.async {
                                self.syncValue = base + (0.45 + p * 0.35) / Double(total)
                                self.syncLabel = "转封装 \(i + 1)/\(total)：\(it.name)  \(Int(p * 100))%"
                            }
                        })
                    }

                    // 3. 传回 NAS（同目录，重名自动加序号）
                    let suffix = reencode ? "_硬解H264" : "_硬解"
                    var outName = baseName + suffix + ".mp4"
                    var outPath = FnUtils.join(FnUtils.parentPath(it.path), outName)
                    var n = 2
                    var exists = await SMBStore.shared.exists(server: server, password: pwd, path: outPath)
                    while exists && n <= 20 {
                        outName = baseName + suffix + "\(n).mp4"
                        outPath = FnUtils.join(FnUtils.parentPath(it.path), outName)
                        exists = await SMBStore.shared.exists(server: server, password: pwd, path: outPath)
                        n += 1
                    }
                    let upStart = Date()
                    try await SMBStore.shared.uploadChunked(server: server, password: pwd,
                                                            from: tmpOut, to: outPath,
                                                            chunk: 8 * 1024 * 1024) { done, all in
                        let frac = all > 0 ? Double(done) / Double(all) : 0
                        let secs = max(0.2, Date().timeIntervalSince(upStart))
                        let mbs = Double(done) / 1_048_576 / secs
                        DispatchQueue.main.async {
                            self.syncValue = base + (0.80 + frac * 0.20) / Double(total)
                            self.syncLabel = "上传 \(i + 1)/\(total)：\(outName)  \(Int(frac * 100))% · \(String(format: "%.1f", mbs)) MB/s"
                        }
                    }
                    let cost = Int(Date().timeIntervalSince(started))
                    FnLog.log("转换", "完成 \(it.name) → \(outName) · 总耗时 \(cost / 60) 分 \(cost % 60) 秒")
                    ok += 1
                } catch {
                    fail += 1
                    FnLog.log("转换", "失败 \(it.name)：\(error.localizedDescription)")
                    model.lastError = error.localizedDescription
                }
                try? fm.removeItem(at: tmpSrc)
                try? fm.removeItem(at: tmpOut)
            }

            await MainActor.run {
                self.syncValue = 1
                self.syncLabel = "\(modeName)完成"
                self.syncVisible = false
                self.hardRunning = false
                let skipNote = skip > 0 ? "，跳过 \(skip) 个" : ""
                self.model.toast(fail == 0 ? "\(modeName)完成：成功 \(ok)\(skipNote)"
                                          : "完成 \(ok) 个，失败 \(fail) 个\(skipNote)")
            }
            FnLog.log("转换", "结束（\(modeName)）：成功 \(ok) 失败 \(fail) 跳过 \(skip)")
            await load()
        }
    }

    /// 当前文件夹里所有压缩包（漫画封面提取用，按名字排，和目录里看到的一致）
    private var comicArchives: [FileItem] {
        all.filter { !$0.isDirectory && $0.isZip }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var batchCoverSheet: some View {
        VStack(spacing: 14) {
            Text("批量提取封面")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(FnColor.ink)
                .padding(.top, 20)

            Text("当前页 \(pageVideos.count) 个视频，每个都取同一个时间点的画面")
                .font(.system(size: 12))
                .foregroundStyle(FnColor.meta)

            HStack(spacing: 8) {
                Text("提取第").font(.system(size: 15)).foregroundStyle(FnColor.ink)
                TextField("秒", text: Binding(
                    get: { String(batchSecond) },
                    set: { t in
                        let digits = t.filter { $0.isNumber }
                        batchSecond = min(9999, max(0, Int(digits) ?? 0))
                    }
                ))
                .keyboardType(.numberPad)
                .multilineTextAlignment(.center)
                .font(.system(size: 18))
                .frame(width: 76, height: 40)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(FnColor.border, lineWidth: 1))
                Text("秒的画面").font(.system(size: 15)).foregroundStyle(FnColor.ink)
            }

            Text("图片按视频原始比例和尺寸保存，已存在同名封面直接覆盖")
                .font(.system(size: 11))
                .foregroundStyle(FnColor.meta)
                .multilineTextAlignment(.center)

            FnButton(title: batchRunning ? "正在提取…" : "开始提取", style: .blue) {
                startBatchCover()
            }
            .frame(width: 180)
            .disabled(batchRunning || pageVideos.isEmpty || !(server != nil))
            .opacity((batchRunning || pageVideos.isEmpty) ? 0.5 : 1)

            HStack(spacing: 10) {
                FnLogButton(label: "运行/崩溃日志")
                Text("抽完点开看每集的目标秒和实际秒")
                    .font(.system(size: 10))
                    .foregroundStyle(FnColor.meta)
            }
            .padding(.top, 2)

            Spacer()
        }
        .presentationDetents([.height(300)])
    }

    private func startBatchCover() {
        guard let server else { return }
        let videos = pageVideos
        guard !videos.isEmpty else { model.toast("当前页没有视频"); return }
        let sec = batchSecond
        FnLog.log("批量", "用户设定「第 \(sec) 秒」，当前页 \(videos.count) 个视频，共享 \(server.share)")
        showBatchCover = false
        batchRunning = true
        syncVisible = true
        syncValue = 0
        syncLabel = "准备提取封面…"

        // 取消开关：离开这个页面 / 重新发起时立刻置位，后台抽帧循环每集开头检查一次
        let cancelBox = FnFlagBox()
        batchCancelBox = cancelBox

        let extractor = BatchCoverExtractor()
        Task {
            // 只在手机本地备份里建「图片」文件夹（备份/<共享名>/<原目录>/图片/），不碰 NAS
            let dirs = Set(videos.map { FnUtils.parentPath($0.path) })
            await MainActor.run {
                for dir in dirs {
                    let framesDir = dir.contains("/图片") ? dir : FnUtils.join(dir, "图片")
                    self.syncLabel = "准备封面目录：\(framesDir)"
                    CoverStore.shared.ensureFolder(share: server.share, path: framesDir)
                }
            }

            let out = await extractor.run(server: server, password: pwd, videos: videos, second: sec,
                                          isCancelled: { cancelBox.value }) { i, total, name in
                DispatchQueue.main.async {
                    self.syncValue = Double(i) / Double(max(1, total))
                    self.syncLabel = "提取封面 \(i + 1)/\(total)：\(name)"
                }
            }
            if cancelBox.value {
                await MainActor.run {
                    self.syncVisible = false
                    self.batchRunning = false
                    self.batchCancelBox = nil
                    self.model.toast("已取消提取封面")
                }
                return
            }

            // 抽帧全部存好后，扫一遍这些视频所在目录：把「图片」里名字对不上任何视频的图清掉
            var pruned = 0
            var scannedTotal = 0
            var leftTotal = 0
            for dir in dirs {
                await MainActor.run {
                    self.syncLabel = "清理多余封面图：\(FnUtils.fileName(dir))"
                }
                // 优先用本次这一页拿到的视频名（不依赖 SMB，网络抖也不会漏清理）
                var names = videos.filter { FnUtils.parentPath($0.path) == dir }.map { $0.name }
                if names.isEmpty,
                   let list = try? await SMBStore.shared.list(server: server, password: pwd, path: dir) {
                    names = list.filter { !$0.isDirectory && $0.isVideo }.map { $0.name }
                }
                let r = CoverStore.shared.pruneFrames(share: server.share, videoDir: dir, videoNames: names)
                scannedTotal += r.scanned
                pruned += r.removed
                leftTotal += r.left
            }

            await MainActor.run {
                self.syncValue = 1
                self.syncLabel = "封面提取完成"
                ImageCache.shared.clear()
                CoverStore.shared.clearLookupCaches()
                self.coverTick += 1
                self.syncVisible = false
                self.batchRunning = false
                self.batchCancelBox = nil
                let failedNote = out.failedNames.isEmpty ? ""
                    : "；失败：\(out.failedNames.prefix(3).joined(separator: "、"))\(out.failed > 3 ? " 等" : "")"
                let pruneNote = scannedTotal > 0 ? "，清理 \(pruned) 张（扫 \(scannedTotal) 剩 \(leftTotal)）" : ""
                let nasNote = out.nasFailed > 0 ? "；NAS 没写上 \(out.nasFailed) 张（手机里都有）" : "，手机+NAS 都存好了"
                self.model.toast("封面提取完成：成功 \(out.ok)，失败 \(out.failed)\(nasNote)\(pruneNote)\(failedNote)")
            }
            // 新建的「图片」文件夹要出现在列表里
            await load()
        }
    }

    private func StepBtn(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 20))
                .foregroundStyle(FnColor.blueLight)
                .frame(width: 44, height: 40)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(FnColor.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func row(_ l: String, _ r: String) -> some View {
        HStack {
            Text(l).font(.system(size: 14)).foregroundStyle(FnColor.ink)
            Spacer()
            Text(r).font(.system(size: 14)).foregroundStyle(FnColor.blueLight)
        }
    }

    // MARK: - 数据

    private func openSidebar() { sidebarOpen = true }
    private func closeSidebar() { sidebarOpen = false }

    /// 下拉栏整块高度（收起时靠它把面板整块藏到白色导航条后面）
    private var menuPanelHeight: CGFloat {
        let rows = FnPad.menuRows(menuItems.count)
        return CGFloat(rows) * FnPad.menuButtonHeight
            + CGFloat(max(0, rows - 1)) * FnPad.menuGap
            + FnPad.menuVPadding * 2
    }

    /// 手动下拉刷新：和自动重载分开做，专门补上「有反馈、能立刻看到新东西」的几件事
    /// - 防抖：正在加载时再拉直接忽略，不会叠两次目录请求
    /// - 清掉 gateKey：强制把当前页封面重新预热一遍，别的设备刚放进来的文件也能立刻出图
    /// - 成功给轻触感 + 一句耗时提示；失败保留原列表，明确告诉是刷新失败
    /// - 页码与滚动位置一律保持（不跳回第一页）
    private func pullRefresh() async {
        guard !loading else { return }
        let t0 = Date()
        gateKey = ""
        // 封面换代 + 让卡片重跑一次加载：别的设备刚换的封面能立刻看到
        ImageCache.shared.bumpCoverEpoch()
        coverTick += 1
        await load()
        let cost = String(format: "%.1f", Date().timeIntervalSince(t0))
        if let e = err {
            pageReady = true
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            model.toast("刷新失败：\(e)")
        } else {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            model.toast("已刷新 · \(all.count) 项 · \(cost)s")
        }
    }

    private func load() async {
        guard let server else { return }
        loading = true
        err = nil
        do {
            let list = try await SMBStore.shared.list(server: server, password: pwd, path: currentPath)
            all = FnUtils.sorted(list, key: sortKey, ascending: ascending)
            // 顺手把这一层的文件夹在手机备份镜像里补出来：
            // 在 NAS（电脑端 / 别的设备）新建的空文件夹，进这一路径就能在 备份/ 里看到
            CoverStore.shared.ensureFolder(share: server.share, path: currentPath)
            for it in all where it.isDirectory {
                CoverStore.shared.ensureFolder(share: server.share, path: it.path)
            }
            // 从子文件夹退回来：先算出那个文件夹在第几页，切过去再高亮，绝不跳回第一页
            if keepFocusPage, let p = pendingFocus,
               let idx = all.firstIndex(where: { $0.path == p }) {
                page = idx / max(1, pageSize) + 1
            }
            keepFocusPage = false
            if page > totalPages { page = max(1, totalPages) }
        } catch {
            err = error.localizedDescription
        }
        loading = false

        // 进新文件夹 / 翻页：把这一页的封面尽快备好。
        // 关键是不再「死等 1.5 秒」——绝大多数封面本来就已经在内存 / 本地镜像里，
        // 直接放行、页面立刻成型；只有「一大半都没有」时才最多等 0.28 秒补一下，
        // 免得一次冒出十几个空块。剩下的在后台继续补，补到一张就淡入一张。
        if err == nil {
            let key = currentPath + "|" + String(page) + "|" + (ascending ? "a" : "d")
            if key != gateKey {
                gateKey = key
                let targets = Array(pageItems.prefix(max(12, pageSize)))
                var missing = 0
                for it in targets where ImageCache.shared.image(for: ImageCache.shared.coverKey(share: server.share, path: it.path)) == nil {
                    missing += 1
                }
                if missing > max(3, targets.count / 3) {
                    pageReady = false
                    try? await fnWithTimeout(seconds: 0.28) {
                        await self.preloadCovers(targets)
                    }
                }
                pageReady = true
                // 页面已经出来了，剩下的封面和「上一页 / 下一页」在后台慢慢补：
                // 翻页、返回、继续下滑时都是现成的，不会再一张张从头等
                preloadInBackground(targets)
                prewarmNeighborPages()
            }
        }
    }

    /// 后台补封面：不阻塞界面，也不跟当前页抢连接（串行、每张都先看缓存）
    private func preloadInBackground(_ items: [FileItem]) {
        let rest = items.filter { ImageCache.shared.image(for: ImageCache.shared.coverKey(share: server?.share ?? "", path: $0.path)) == nil }
        guard !rest.isEmpty else { return }
        Task { await preloadCovers(rest) }
    }

    /// 提前把「上一页 / 下一页」的封面灌进缓存，翻页就能一屏完整地出现
    private func prewarmNeighborPages() {
        guard !searchOpen else { return }
        let total = max(1, totalPages)
        var near: [FileItem] = []
        for p in [page + 1, page - 1] where p >= 1 && p <= total {
            let lo = (p - 1) * pageSize
            let hi = min(all.count, lo + pageSize)
            if lo < hi { near.append(contentsOf: all[lo..<hi]) }
        }
        guard !near.isEmpty else { return }
        preloadInBackground(Array(near.prefix(18)))
    }

    /// 把一页卡片的封面先灌进 ImageCache（本地镜像命中就是瞬间的，没有镜像才走 SMB）
    private func preloadCovers(_ items: [FileItem]) async {
        guard let server else { return }
        let pwd = self.pwd
        // 每批 5 个并发：既有速度，又不会一下把 SMB 连接数顶满
        var i = 0
        while i < items.count {
            if Task.isCancelled { return }
            let batch = Array(items[i..<min(i + 5, items.count)])
            await withTaskGroup(of: Void.self) { group in
                for it in batch {
                    group.addTask {
                        let key = ImageCache.shared.coverKey(share: server.share, path: it.path)
                        if ImageCache.shared.image(for: key) != nil { return }
                        if it.isDirectory {
                            _ = await CoverStore.shared.folderCover(server: server, password: pwd,
                                                                    folderPath: it.path, nameKey: key)
                        } else if it.usesVideoCover {
                            _ = await CoverStore.shared.videoCover(server: server, password: pwd,
                                                                   videoPath: it.path, nameKey: key)
                        } else if it.isZip {
                            _ = await CoverStore.shared.zipCover(server: server, password: pwd,
                                                                 zipPath: it.path, size: it.size, nameKey: key)
                        } else if it.isImage {
                            _ = await CoverStore.shared.imageCover(server: server, password: pwd,
                                                                   imagePath: it.path, nameKey: key)
                        }
                    }
                }
                await group.waitForAll()
            }
            i += 5
        }
    }

    private func resort() {
        all = FnUtils.sorted(all, key: sortKey, ascending: ascending)
        if page > totalPages { page = max(1, totalPages) }
    }

    private func toggle(_ p: String) {
        if selected.contains(p) { selected.remove(p) } else { selected.insert(p) }
    }

    private func goBack() {
        guard !stack.isEmpty else {
            // 已经在这一层的根目录：退回首页，同时记下来，首页还能「前进」回来
            model.homeForward.append(FolderRoute(serverID: serverID, path: currentPath))
            dismiss()
            return
        }
        // 记住"刚刚离开的那个文件夹"，回到上一层后先切到它所在的页，再滚到视窗中间并高亮
        pendingFocus = currentPath
        keepFocusPage = true
        // 回到上一层不播滚动动画：直接让列表瞬间落到中间（再亮一下），
        // 文件夹层级很深、目标在最下方时尤其明显 —— 不能从顶上滑下来
        instantFocus = true
        forward.append(currentPath)
        stack.removeLast()
    }

    private func goForward() {
        guard let next = forward.popLast() else { return }
        pendingFocus = next
        keepFocusPage = true
        instantFocus = true
        stack.append(next)
    }

    private func open(_ item: FileItem) {
        if item.isDirectory {
            forward.removeAll()
            stack.append(item.path)
            page = 1
            return
        }
        // 快捷方式卡片：点一下复制里面的链接
        if item.isShortcut {
            actionsOpenPath = nil
            Task { await copyFileContent(item) }
            return
        }
        // 文本卡片：点一下复制里面的内容
        if item.isText {
            actionsOpenPath = nil
            Task { await copyFileContent(item) }
            return
        }
        // 漫画模式：点 ZIP 进漫画阅读器
        if comicMode && item.isZip {
            actionsOpenPath = nil
            comicTarget = item
            return
        }
        if item.isVideo {
            // 手动提取封面模式：点视频不进全屏播放，而是弹时间轴抽帧面板
            if model.coverPickMode {
                actionsOpenPath = nil
                pickTarget = item
                return
            }
            // 外接播放：直接交给 VLC，不进内置播放页
            if externalPlay {
                lastOpenedPath = item.path
                if let s = server,
                   FnVLC.play(server: s, path: item.path, password: model.password(for: s)) {
                    model.toast("正在用 VLC 打开：\(item.name)")
                } else {
                    model.toast("没找到 VLC：去 App Store 免费装一个，或在功能栏切回「内置播放」")
                }
                return
            }
            let videos = shownList.filter { $0.isVideo }
            let idx = videos.firstIndex(where: { $0.path == item.path }) ?? 0
            lastOpenedPath = item.path
            playTarget = PlayTarget(server: server!, episodes: videos, start: idx)
        } else if item.isImage {
            lastOpenedPath = item.path
            previewItem = item
        }
    }

    private func setClipboard(move: Bool) {
        let items = all.filter { selected.contains($0.path) }
        guard !items.isEmpty else { return }
        model.clipboard = items
        model.clipMode = move ? .move : .copy
        model.clipboardDir = currentPath
        model.toast("已\(move ? "移动" : "复制") \(items.count) 项，去目标目录点「粘贴」")
    }

    private func runSearch() async {
        guard let server else { return }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searching = true
        searchOpen = true
        searchResults = []
        var queue: [(String, Int)] = [(currentPath, 0)]
        var visited = 0
        while !queue.isEmpty && visited < 240 && searchResults.count < 300 {
            let cur = queue.removeFirst()
            visited += 1
            if let list = try? await SMBStore.shared.list(server: server, password: pwd, path: cur.0) {
                for it in list {
                    if it.name.localizedCaseInsensitiveContains(q) { searchResults.append(it) }
                    if it.isDirectory && cur.1 < 4 { queue.append((it.path, cur.1 + 1)) }
                }
            }
        }
        searching = false
        if searchResults.isEmpty { model.toast("没有找到「\(q)」") }
    }

    // MARK: - 快捷文件（url 卡片） / 复制内容

    /// 把 SMB 上的文本读出来：先按 UTF-8，失败再按 GB18030（Windows 记事本存的 txt 常是这种）
    private func decodeText(_ data: Data) -> String? {
        if let s = String(data: data, encoding: .utf8) { return s }
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let s = String(data: data, encoding: String.Encoding(rawValue: gb)) { return s }
        return nil
    }

    /// 从 .url / .lnk 内容里揪出第一个 http(s) 链接
    private func firstLink(in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "https?://[^\\s\"'<>\\]\\)]+") else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range)
    }

    /// 点 txt / url / lnk 卡片：读文件 → 写进剪贴板
    private func copyFileContent(_ item: FileItem) async {
        guard let server else { return }
        do {
            let data = try await SMBStore.shared.readData(server: server, password: pwd,
                                                          path: item.path, maxSize: 2 * 1024 * 1024)
            guard let text = decodeText(data) else {
                model.toast("复制失败：不是文本文件")
                return
            }
            if item.isShortcut {
                let link = firstLink(in: text) ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !link.isEmpty else {
                    model.toast("这个快捷文件里没有链接")
                    return
                }
                UIPasteboard.general.string = link
                model.toast("已复制链接：\(link.count > 40 ? String(link.prefix(40)) + "…" : link)")
            } else {
                let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty else {
                    model.toast("这个文件是空的")
                    return
                }
                UIPasteboard.general.string = body
                model.toast("已复制内容（\(body.count) 字）")
            }
        } catch {
            model.toast("复制失败：\(error.localizedDescription)")
        }
    }

    /// 在当前目录生成一张 .url 卡片
    private func createShortcut() async {
        guard let server, !creatingShortcut else { return }
        var name = shortcutName.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = shortcutContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            model.toast("请填写文件名称")
            return
        }
        guard !body.isEmpty else {
            model.toast("请填写文件内容（链接）")
            return
        }
        // 没写扩展名就补 .url，写成别的扩展名也允许（txt / lnk）
        let ext = (name as NSString).pathExtension.lowercased()
        if ext.isEmpty { name += ".url" }
        creatingShortcut = true
        let path = FnUtils.join(currentPath, name)
        do {
            try await SMBStore.shared.write(server: server, password: pwd,
                                            data: Data(body.utf8), to: path)
            await load()
            model.toast("新建卡片完成：\(name)")
            // 提示停留 0.7 秒再关面板
            try? await Task.sleep(nanoseconds: 700_000_000)
            showAddShortcut = false
        } catch {
            model.toast("新建失败：\(error.localizedDescription)")
        }
        creatingShortcut = false
    }

    private var addShortcutSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("添加快捷文件")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(FnColor.ink)
            Text("会在这个文件夹里生成一张 .url 卡片，点卡片即可复制链接")
                .font(.system(size: 12))
                .foregroundStyle(FnColor.meta)
            TextField("文件名称，例如 我的网盘", text: $shortcutName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(10)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(FnColor.border, lineWidth: 1))
            TextEditor(text: $shortcutContent)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: 110)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(FnColor.border, lineWidth: 1))
            HStack(spacing: 12) {
                Button("取消") { showAddShortcut = false }
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(Color(hex: 0xF2F4F7), in: RoundedRectangle(cornerRadius: 8))
                    .foregroundStyle(FnColor.ink)
                Button(creatingShortcut ? "创建中…" : "创建") {
                    Task { await createShortcut() }
                }
                .disabled(creatingShortcut)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(FnColor.blue, in: RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(.white)
            }
        }
        .padding(18)
        .background(FnColor.bg.ignoresSafeArea())
    }

    private func createFolder() async {        guard let server else { return }
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            try await SMBStore.shared.createFolder(server: server, password: pwd, path: FnUtils.join(currentPath, name))
            await load()
            model.toast("已创建「\(name)」")
        } catch { model.lastError = error.localizedDescription }
    }

    // MARK: 删除

    private func deleteSelected() async {
        guard let server, !deleting else { return }
        let targets = all.filter { selected.contains($0.path) }
        guard !targets.isEmpty else { return }
        deleting = true
        syncVisible = true
        syncValue = 0
        let total = max(1, targets.count)
        var okNames: [String] = []
        var failNames: [String] = []

        for (i, it) in targets.enumerated() {
            DispatchQueue.main.async {
                self.syncValue = Double(i) / Double(total)
                self.syncLabel = "正在删除 \(i + 1)/\(targets.count)：\(it.name)"
            }
            do {
                if it.isDirectory {
                    try await SMBStore.shared.removeTree(server: server, password: pwd, path: it.path)
                    // 文件夹删掉了，手机里的备份镜像也要整棵删掉（含里面的 图片/）
                    CoverStore.shared.remove(share: server.share, path: it.path)
                } else {
                    try await SMBStore.shared.removeRobust(server: server, password: pwd, path: it.path)
                    CoverStore.shared.remove(share: server.share, path: it.path)
                }
                okNames.append(it.name)
            } catch {
                failNames.append(it.name)
            }
        }

        DispatchQueue.main.async {
            self.syncValue = 1
            self.syncVisible = false
            self.deleting = false
            self.selected.removeAll()
            self.selectMode = false
            if failNames.isEmpty {
                self.model.toast("删除成功：\(okNames.count) 项")
            } else {
                let head = failNames.prefix(3).joined(separator: "、")
                self.model.toast("已删 \(okNames.count) 项，\(failNames.count) 项失败：\(head)\(failNames.count > 3 ? " 等" : "")")
            }
        }
        await load()
    }

    private func deleteSingle(_ item: FileItem) async {
        guard let server, !deleting else { return }
        deleteTarget = nil
        deleting = true
        do {
            if item.isDirectory {
                try await SMBStore.shared.removeTree(server: server, password: pwd, path: item.path)
                // 文件夹删掉了，手机备份镜像整棵删掉（含 图片/ 与里面的图）
                CoverStore.shared.remove(share: server.share, path: item.path)
            } else {
                try await SMBStore.shared.removeRobust(server: server, password: pwd, path: item.path)
                CoverStore.shared.remove(share: server.share, path: item.path)
            }
            deleting = false
            model.toast("删除成功")
            await load()
        } catch {
            deleting = false
            model.toast("删除失败：\(deleteFailText(error))")
            // 失败也刷一次，万一其实已经删掉了，界面能立刻对上
            await load()
        }
    }

    /// 把 SMB 原始报错翻译成人话
    private func deleteFailText(_ error: Error) -> String {
        let ns = error as NSError
        let s = ns.localizedDescription.lowercased()
        if s.contains("0xc0000034") || s.contains("object_name_not_found") { return "文件已经不存在" }
        if s.contains("0xc0000022") || s.contains("access_denied") || s.contains("permission") { return "没有删除权限" }
        if s.contains("0xc0000043") || s.contains("sharing_violation") || s.contains("in use") { return "文件正在被占用，稍后再试" }
        if s.contains("0xc0000103") || s.contains("not_empty") || s.contains("directory not empty") { return "文件夹里还有内容没删干净" }
        if s.contains("timeout") || s.contains("timed out") { return "连接超时，检查一下网络" }
        return ns.localizedDescription
    }

    // MARK: 重命名

    private func renameSingle(_ item: FileItem, to newName: String) async {
        guard let server else { return }
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        renameTarget = nil
        guard !name.isEmpty, name != item.name else { return }
        do {
            let dest = destPath(item, name)
            try await SMBStore.shared.renameRobust(server: server, password: pwd,
                                                   from: item.path, to: dest)
            CoverStore.shared.moveLocal(share: server.share, from: item.path, to: dest)
            model.toast("已重命名为 \(name)")
            await load()
        } catch { model.toast("重命名失败：\(SMBStore.shared.lastRenameError.isEmpty ? error.localizedDescription : SMBStore.shared.lastRenameError)") }
    }

    // MARK: 去除字符（粘贴字符集 + 选范围，批量剔除文件名里的字符）

    /// 按范围取要处理的文件（只改文件，文件夹不动）
    private func stripTargets(_ scope: FnStripScope) -> [FileItem] {
        let files = all.filter { !$0.isDirectory }
        switch scope {
        case .selected: return files.filter { selected.contains($0.path) }
        case .video: return files.filter { $0.isVideo }
        case .image: return files.filter { $0.isImage }
        case .all: return files
        }
    }

    private var stripCounts: [FnStripScope: Int] {
        var d: [FnStripScope: Int] = [:]
        for s in FnStripScope.allCases { d[s] = stripTargets(s).count }
        return d
    }

    /// 把粘贴进来的一整串字符逐个剔掉（空格、换行、逗号只当分隔符，不算要删的字符）
    static func stripKeySet(_ raw: String) -> Set<Character> {
        var keys = Set<Character>()
        for ch in raw {
            if ch == " " || ch == "\n" || ch == "\r" || ch == "\t" || ch == "," || ch == "，" { continue }
            keys.insert(ch)
        }
        return keys
    }

    /// 目标路径一律按「这个文件自己所在的目录 + 新名字」拼，不依赖界面上记的 currentPath
    private func destPath(_ item: FileItem, _ newName: String) -> String {
        let parent = (item.path as NSString).deletingLastPathComponent
        return FnUtils.join(parent.isEmpty ? currentPath : parent, newName)
    }

    private func doStrip(_ raw: String, scope: FnStripScope) async {
        guard let server else { return }
        // 粘贴的字和文件名都先过一遍「宽松写法」，浊点两种码位（合成/分解、独立符号）
        // 统一成同一种，再逐字比较，避免肉眼一样、字节不同导致匹配不上
        let keys = BrowseView.stripKeySet(FnUtils.looseName(raw))
        guard !keys.isEmpty else { model.toast("先粘贴要去掉的字符"); return }
        let targets = stripTargets(scope)
        guard !targets.isEmpty else { model.toast("这个范围里没有可改名的文件"); return }

        // 目录里已有的名字（防撞名）；本次要改的这些旧名先摘出去
        var taken = Set(all.map { $0.name.lowercased() })
        for it in targets { taken.remove(it.name.lowercased()) }

        var ok = 0, failed = 0, skipped = 0
        for it in targets {
            let ext = (it.name as NSString).pathExtension
            let base0 = ext.isEmpty ? it.name : String(it.name.dropLast(ext.count + 1))
            let baseLoose = FnUtils.looseName(base0)
            let stripped = String(baseLoose.filter { !keys.contains($0) })
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if stripped.isEmpty { failed += 1; continue }
            if stripped == baseLoose { skipped += 1; continue }
            var newName = ext.isEmpty ? stripped : stripped + "." + ext
            var i = 2
            while taken.contains(newName.lowercased()) {
                newName = (ext.isEmpty ? "\(stripped)(\(i))" : "\(stripped)(\(i)).\(ext)")
                i += 1
            }
            do {
                let dest = destPath(it, newName)
                try await SMBStore.shared.renameRobust(server: server, password: pwd,
                                                       from: it.path, to: dest)
                CoverStore.shared.moveLocal(share: server.share, from: it.path, to: dest)
                taken.insert(newName.lowercased())
                ok += 1
            } catch { failed += 1 }
        }
        var msg = "已剔除字符 \(ok) 项"
        if skipped > 0 { msg += "，本就不含 \(skipped) 项" }
        if failed > 0 {
            msg += "，失败 \(failed) 项"
            let e = SMBStore.shared.lastRenameError
            if !e.isEmpty { msg += "（\(e)）" }
        }
        model.toast(msg)
        selected.removeAll()
        selectMode = false
        await load()
    }

    private func doRemoveText(_ raw: String) async {
        guard let server else { return }
        let keys = raw.split(whereSeparator: { $0 == " " || $0 == "，" || $0 == "," || $0 == "\n" })
            .map(String.init).filter { !$0.isEmpty }
        let targets = all.filter { selected.contains($0.path) }
        var ok = 0
        var failed = 0
        for it in targets {
            let ext = (it.name as NSString).pathExtension
            // 只改主名，扩展名单独留着，避免把 .mkv/.mp4 一起删掉
            var base = ext.isEmpty ? it.name : String(it.name.dropLast(ext.count + 1))
            if keys.isEmpty {
                base = base.replacingOccurrences(of: "[0-9]", with: "", options: .regularExpression)
            } else {
                for k in keys { base = base.replacingOccurrences(of: k, with: "") }
            }
            base = base.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !base.isEmpty else { failed += 1; continue }
            var newName = ext.isEmpty ? base : base + "." + ext
            guard newName != it.name else { continue }
            do {
                let dest = FnUtils.join(currentPath, newName)
                try await SMBStore.shared.rename(server: server, password: pwd,
                                                 from: it.path, to: dest)
                CoverStore.shared.moveLocal(share: server.share, from: it.path, to: dest)
                ok += 1
            } catch { failed += 1 }
        }
        model.toast(failed == 0 ? "已去除文字 \(ok) 项" : "已去除 \(ok) 项，失败 \(failed) 项")
        selected.removeAll()
        selectMode = false
        await load()
    }

    /// 批量加 []：已带 [] 的跳过，扩展名留在括号外
    private var bracketTargets: [FileItem] {
        all.filter { selected.contains($0.path) && !$0.isDirectory && !$0.name.hasPrefix("[") }
    }

    private func bracketName(_ name: String) -> String {
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        if base.hasPrefix("[") && base.hasSuffix("]") { return name }
        return "[" + base + "]" + (ext.isEmpty ? "" : "." + ext)
    }

    private var bracketPreviewText: String {
        let sample = bracketTargets.prefix(3).map { "\($0.name) → \(bracketName($0.name))" }.joined(separator: "\n")
        return "确认批量加 [ ]（\(bracketTargets.count) 项）\n" + sample
    }

    private func doBracket() async {
        guard let server else { return }
        showBracketConfirm = false
        var ok = 0
        for it in bracketTargets {
            let newName = bracketName(it.name)
            guard newName != it.name else { continue }
            do {
                let dest = destPath(it, newName)
                try await SMBStore.shared.renameRobust(server: server, password: pwd,
                                                       from: it.path, to: dest)
                CoverStore.shared.moveLocal(share: server.share, from: it.path, to: dest)
                ok += 1
            } catch { }
        }
        model.toast("已改名 \(ok) 项")
        selected.removeAll()
        selectMode = false
        await load()
    }

    // MARK: 上传 / 封面

    private func handleImport(_ result: Result<[URL], Error>) async {
        guard let server else { return }
        guard case .success(let urls) = result else { model.toast("选择文件失败"); return }
        guard !urls.isEmpty else { return }
        syncVisible = true
        syncValue = 0
        syncLabel = "准备上传 \(urls.count) 个文件…"
        var ok = 0
        var fail = 0
        let total = urls.count
        for (i, url) in urls.enumerated() {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let name = FnDownload.sanitize(url.lastPathComponent)
            syncLabel = "上传 \(i + 1)/\(total)：\(name)"
            do {
                // 也走分块上传：以前是把整个文件读进内存（还限 400MB），大视频传不了
                try await SMBStore.shared.uploadChunked(
                    server: server, password: pwd, from: url,
                    to: FnUtils.join(currentPath, name)
                ) { done, all in
                    let frac = all > 0 ? Double(done) / Double(all) : 0
                    let base = Double(i) / Double(max(1, total))
                    DispatchQueue.main.async {
                        syncValue = min(1, base + frac / Double(max(1, total)))
                        syncLabel = "上传 \(i + 1)/\(total)：\(name)  \(Int(frac * 100))%"
                    }
                }
                ok += 1
            } catch {
                fail += 1
                model.lastError = error.localizedDescription
            }
        }
        syncValue = 1
        syncLabel = "上传完成"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { syncVisible = false }
        model.toast(fail == 0 ? "已上传 \(ok) 个文件" : "完成 \(ok) 个，失败 \(fail) 个")
        CoverStore.shared.clearLookupCaches()
        await load()
    }

    // MARK: 下载到手机

    /// 把选中的文件下载到手机：toPhotos=true → 相册（图片/视频）；false → 「文件」App 的「下载」目录
    private func downloadSelected(toPhotos: Bool) {
        guard let server else { model.toast("还没连上共享"); return }
        guard !downloading else { model.toast("上一批还在下载，等它跑完"); return }

        var items = all.filter { selected.contains($0.path) && !$0.isDirectory }
        if toPhotos { items = items.filter { $0.isImage || $0.isVideo } }
        guard !items.isEmpty else {
            model.toast(toPhotos ? "选中的里面没有图片或视频" : "先选中要下载的文件")
            return
        }
        if toPhotos {
            let skipped = all.filter { selected.contains($0.path) && !$0.isDirectory && !($0.isImage || $0.isVideo) }.count
            if skipped > 0 { model.toast("有 \(skipped) 个非图片/视频文件不会进相册") }
        }

        let folderName = (currentPath as NSString).lastPathComponent
        let total = items.count
        downloading = true
        Task {
            let fm = FileManager.default
            var ok = 0
            var fail = 0
            for (i, it) in items.enumerated() {
                if Task.isCancelled { break }
                model.toast("下载中 \(i + 1)/\(total)：\(it.name)")
                let tmp = fm.temporaryDirectory
                    .appendingPathComponent("dl_" + UUID().uuidString + "_" + FnDownload.sanitize(it.name))
                do {
                    // 单张 30 秒、2 次机会；被卡住就换连接重来，不影响后面的文件
                    try await SMBStore.shared.downloadChunkedWithRetry(
                        server: server, password: pwd, path: it.path, to: tmp,
                        expectedSize: it.size, attempts: 2, perAttemptSeconds: 30)
                    if toPhotos {
                        try await FnDownload.saveToPhotos(tmp, isVideo: it.isVideo)
                    } else {
                        let dest = FnDownload.destination(for: it.name, folder: folderName)
                        try? fm.removeItem(at: dest)
                        try fm.moveItem(at: tmp, to: dest)
                    }
                    try? fm.removeItem(at: tmp)
                    ok += 1
                } catch {
                    try? fm.removeItem(at: tmp)
                    fail += 1
                }
            }
            downloading = false
            if fail == 0 {
                model.toast(toPhotos ? "已存入相册：\(ok) 个" : "已存到「文件」App › 飞牛共享 › 下载：\(ok) 个")
            } else {
                model.toast("完成 \(ok) 个，失败 \(fail) 个")
            }
        }
    }

    private func applyManualCover(_ item: PhotosPickerItem) async {
        guard let server else { return }
        guard let data = try? await item.loadTransferable(type: Data.self),
              var img = UIImage(data: data) else { model.toast("读取图片失败"); return }
        let maxW: CGFloat = 1200
        if img.size.width > maxW {
            let scale = maxW / img.size.width
            img = img.resized(to: CGSize(width: maxW, height: img.size.height * scale))
        }
        guard let jpeg = img.jpegData(compressionQuality: 0.85) else { return }
        let folder = all.first { selected.contains($0.path) && $0.isDirectory }?.path ?? currentPath
        let coverPath = FnUtils.join(folder, "封面.jpg")
        do {
            // 允许覆盖：先清掉旧的同名封面再写，换封面不会因为「已经存在」而失败
            try await SMBStore.shared.writeOverwrite(server: server, password: pwd, data: jpeg, to: coverPath)
            CoverStore.shared.save(jpeg, share: server.share, path: coverPath)
            // 之前记过「这个文件夹没有封面」，现在有新的了，把这条记忆清掉
            CoverStore.shared.clearLookupCaches()
            ImageCache.shared.store(img, for: ImageCache.shared.coverKey(share: server.share, path: folder))
            model.toast("封面已更新")
            await load()
        } catch { model.lastError = error.localizedDescription }
    }

    // MARK: 从系统剪贴板粘贴（图片 / 视频 / 任意文件，按块上传，带进度条）

    private func pasteFromClipboard() async {
        guard let server else { model.toast("还没连上共享"); return }
        guard !pasting else { model.toast("上一批还在粘贴，等它传完"); return }
        let entries = FnClipboard.entries()
        guard !entries.isEmpty else {
            model.toast("剪贴板里没有可粘贴的图片或视频")
            return
        }
        pasting = true
        syncVisible = true
        syncValue = 0
        syncLabel = "准备粘贴 \(entries.count) 个文件…"
        var ok = 0
        var fail = 0
        let total = entries.count
        for (i, e) in entries.enumerated() {
            if Task.isCancelled { break }
            syncLabel = "读取第 \(i + 1)/\(total) 个：\(e.name)"
            guard let (tmp, rawName) = await FnClipboard.materialize(e) else {
                fail += 1
                continue
            }
            // 同名不覆盖：自动变成「名字 (2).扩展名」
            var name = rawName
            var dest = FnUtils.join(currentPath, name)
            var n = 2
            while await SMBStore.shared.exists(server: server, password: pwd, path: dest) {
                name = keepBothName(rawName, n)
                dest = FnUtils.join(currentPath, name)
                n += 1
                if n > 999 { break }
            }
            do {
                // 分块上传：内存里只有一块，视频再大也能粘
                try await SMBStore.shared.uploadChunked(
                    server: server, password: pwd, from: tmp, to: dest
                ) { done, all in
                    let frac = all > 0 ? Double(done) / Double(all) : 0
                    let base = Double(i) / Double(max(1, total))
                    DispatchQueue.main.async {
                        syncValue = min(1, base + frac / Double(max(1, total)))
                        syncLabel = "上传 \(i + 1)/\(total)：\(name)  \(Int(frac * 100))%"
                    }
                }
                ok += 1
            } catch {
                fail += 1
                model.lastError = error.localizedDescription
            }
            FnClipboard.cleanTemp(tmp)
        }
        syncValue = 1
        syncLabel = "粘贴完成"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { syncVisible = false }
        pasting = false
        model.toast(fail == 0 ? "已粘贴 \(ok) 个文件" : "完成 \(ok) 个，失败 \(fail) 个")
        CoverStore.shared.clearLookupCaches()
        await load()
    }

    /// 同名时生成「名字 (2).扩展名」
    private func keepBothName(_ name: String, _ n: Int) -> String {
        let ns = name as NSString
        let ext = ns.pathExtension
        let base = ns.deletingPathExtension
        return ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
    }

    // MARK: 粘贴 / 移动

    private func runPaste(_ items: [FileItem], to dir: String, move: Bool, from: String) async {
        guard let server else { return }
        guard !items.isEmpty else { return }
        var done = 0
        var skipped = 0
        var failed: [FileItem] = []
        var rest = items
        if dir == from && !move { model.toast("已在当前目录"); return }
        syncVisible = true
        syncValue = 0
        syncLabel = move ? "准备移动…" : "准备粘贴…"
        while let it = rest.first {
            rest.removeFirst()
            var target = FnUtils.join(dir, it.name)
            if target == it.path { skipped += 1; continue }
            if await SMBStore.shared.exists(server: server, password: pwd, path: target) {
                conflict = ConflictCtx(item: it, target: target, move: move, dir: dir)
                decision = nil
                while decision == nil { try? await Task.sleep(nanoseconds: 60_000_000) }
                guard let d = decision else { continue }
                decision = nil
                conflict = nil
                switch d {
                case .skip: skipped += 1; continue
                case .overwrite:
                    try? await SMBStore.shared.remove(server: server, password: pwd, path: target)
                    CoverStore.shared.remove(share: server.share, path: target)
                case .keepBoth: target = uniqueName(target)
                }
            }
            syncLabel = "\(move ? "移动" : "复制")：\(it.name)"
            do {
                if move {
                    try await SMBStore.shared.move(server: server, password: pwd, from: it.path, to: target)
                    // NAS 上搬走了，手机备份镜像跟着搬（不然旧位置会留一堆孤儿备份）
                    CoverStore.shared.moveLocal(share: server.share, from: it.path, to: target)
                } else {
                    // 大文件复制会显示百分比：服务器不支持服务端拷贝时自动改「读一块写一块」
                    try await SMBStore.shared.copy(
                        server: server, password: pwd, from: it.path, to: target,
                        isDirectory: it.isDirectory
                    ) { d, t in
                        let frac = t > 0 ? Double(d) / Double(t) : 0
                        DispatchQueue.main.async {
                            syncValue = min(1, frac)
                            syncLabel = "复制 \(it.name)  \(Int(frac * 100))%"
                        }
                    }
                    CoverStore.shared.copyLocal(share: server.share, from: it.path, to: target)
                }
                done += 1
            } catch {
                failed.append(it)
                let raw = error.localizedDescription
                let human = raw.lowercased().contains("not connected")
                    ? "和 NAS 的连接断了（已自动重连重试 3 次仍失败），请再点一次粘贴"
                    : raw
                model.lastError = "\(it.name)：\(human)"
            }
        }
        syncValue = 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { syncVisible = false }
        model.toast(move ? "已移动 \(done) 项\(skipped > 0 ? "，跳过 \(skipped)" : "")"
                         : "已粘贴 \(done) 项\(skipped > 0 ? "，跳过 \(skipped)" : "")")
        // 没复制成功的留在剪贴板上，不用重新去选一遍；全成功才清空
        model.clipboard = failed
        if failed.isEmpty { model.clipMode = .none }
        await load()
    }

    private func uniqueName(_ target: String) -> String {
        let dir = FnUtils.parentPath(target)
        let name = FnUtils.fileName(target)
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        return FnUtils.join(dir, "\(base) (2)" + (ext.isEmpty ? "" : "." + ext))
    }

    private func resolve(_ d: ConflictDecision) { decision = d }

    private func applyPageSize() {
        // 输入过程中允许暂时为 0（清空重输），但真正生效时至少 1 个
        let v = max(1, pageSizeDraft)
        pageSizeDraft = v
        if v != pageSize {
            model.setPageSize(v)
            page = 1
        }
    }
}

// MARK: - 图片预览

struct ImagePreview: View {
    @Environment(\.dismiss) private var dismiss
    let server: ServerConfig
    let password: String
    /// 同目录下所有图片：支持左右滑切换上一张 / 下一张
    var images: [FileItem] = []
    let startPath: String

    @State private var index: Int = 0
    @State private var image: UIImage?
    /// 缩放 / 平移
    @State private var zoom: CGFloat = 1
    @State private var baseZoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var basePan: CGSize = .zero
    /// 下拉 / 横滑的跟手位移
    @State private var drag: CGSize = .zero

    private var list: [FileItem] {
        images.isEmpty ? [] : images
    }

    private var current: FileItem? {
        guard !list.isEmpty else { return nil }
        return list.indices.contains(index) ? list[index] : list.first
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(zoom)
                    .offset(x: pan.width + (zoom > 1 ? 0 : drag.width),
                            y: pan.height + (zoom > 1 ? 0 : max(0, drag.height)))
            } else {
                ProgressView().tint(.white)
            }

            VStack {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(12)
                    }
                    Spacer()
                    VStack(spacing: 1) {
                        Text(current?.name ?? "")
                            .font(.system(size: 14)).foregroundStyle(.white.opacity(0.9)).lineLimit(1)
                        if list.count > 1 {
                            Text("\(index + 1) / \(list.count)")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.55))
                        }
                    }
                    Spacer()
                    Color.clear.frame(width: 42, height: 42)
                }
                .padding(.top, 8)
                Spacer()
            }
        }
        .statusBarHidden()
        // 缩放状态下拖 = 平移图片；1 倍时拖 = 下拉退出 / 左右切图
        .gesture(
            DragGesture(minimumDistance: 8)
                .onChanged { v in
                    if zoom > 1.01 {
                        pan = CGSize(width: basePan.width + v.translation.width,
                                     height: basePan.height + v.translation.height)
                    } else {
                        drag = v.translation
                    }
                }
                .onEnded { v in
                    guard zoom <= 1.01 else {
                        basePan = pan
                        return
                    }
                    let w = v.translation.width, h = v.translation.height
                    if abs(w) > abs(h) && abs(w) > 60 && list.count > 1 {
                        let forward = w < 0
                        if forward, index + 1 < list.count { index += 1; load() }
                        if !forward, index > 0 { index -= 1; load() }
                        withAnimation(.easeOut(duration: 0.18)) { drag = .zero }
                    } else if h > 120 || v.predictedEndTranslation.height > 220 {
                        dismiss()
                    } else {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { drag = .zero }
                    }
                }
        )
        .simultaneousGesture(
            MagnificationGesture()
                .onChanged { v in zoom = min(4, max(1, baseZoom * v)) }
                .onEnded { _ in
                    baseZoom = zoom
                    if zoom <= 1.01 {
                        withAnimation(.easeOut(duration: 0.2)) { pan = .zero; basePan = .zero }
                    }
                }
        )
        .onTapGesture(count: 2) {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                if zoom > 1.01 {
                    zoom = 1; baseZoom = 1; pan = .zero; basePan = .zero
                } else {
                    zoom = 2.4; baseZoom = 2.4
                }
            }
        }
        .onAppear {
            index = list.firstIndex { $0.path == startPath } ?? 0
            load()
        }
        .onDisappear { image = nil }
    }

    private func load() {
        guard let it = current else { return }
        image = nil
        zoom = 1; baseZoom = 1; pan = .zero; basePan = .zero; drag = .zero
        Task {
            let img = await CoverStore.shared.imageCover(server: server, password: password,
                                                         imagePath: it.path,
                                                         nameKey: ImageCache.shared.coverKey(share: server.share, path: it.path))
            await MainActor.run { image = img }
        }
    }
}

extension UIImage {
    func resized(to size: CGSize) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

// MARK: - 输入弹窗（替代系统 alert + TextField）
//
// 系统 alert 里的 TextField 在长按菜单之后弹出时，点进输入框会丢字、输入框里的字看不见，
// 确认时 Binding 还是空的 → 重命名/去去除都“点了没反应”。这里改成自带 sheet：
// 白卡片 + 明确的深色字 + 打开就聚焦，输入过程中不会再被外层刷新打断。

enum FnPromptMode { case rename, remove }

/// 一次输入弹窗的完整请求（标题 / 提示 / 初始文字 / 用途），
/// 用 sheet(item:) 传进去，保证弹窗拿到的一定是「这次点的那张卡片」的名称
struct FnPromptRequest: Identifiable {
    let id = UUID()
    var title: String
    var placeholder: String
    var seed: String
    var mode: FnPromptMode
}

/// 去除字符的作用范围
enum FnStripScope: String, CaseIterable, Identifiable {
    case selected, video, image, all
    var id: String { rawValue }
    var title: String {
        switch self {
        case .selected: return "选中项"
        case .video: return "视频"
        case .image: return "图片"
        case .all: return "全部文件"
        }
    }
}

/// 去除字符面板：上面粘贴要去掉的字符，下面选范围（视频 / 图片 / 全部 / 选中项），点确定就改
struct FnStripSheet: View {
    let seed: String
    let initialScope: FnStripScope
    let counts: [FnStripScope: Int]
    let canUseSelection: Bool
    let onCommit: (String, FnStripScope) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var scope: FnStripScope
    @FocusState private var focused: Bool

    init(seed: String, initialScope: FnStripScope, counts: [FnStripScope: Int],
         canUseSelection: Bool, onCommit: @escaping (String, FnStripScope) -> Void) {
        self.seed = seed
        self.initialScope = initialScope
        self.counts = counts
        self.canUseSelection = canUseSelection
        self.onCommit = onCommit
        _text = State(initialValue: seed)
        _scope = State(initialValue: initialScope)
    }

    private var keyCount: Int {
        BrowseView.stripKeySet(FnUtils.looseName(text)).count
    }

    private var targetCount: Int { counts[scope] ?? 0 }

    /// 固定预设：52 个浊点 / 半浊点假名（平假名 26 + 片假名 26）
    static let dakutenPreset = "がぎぐげござじずぜぞだぢづでどばびぶべぼぱぴぷぺぽゔガギグゲゴザジズゼゾダヂヅデドバビブベボパピプペポヴ"

    /// 自定义预设存成一句话：条目之间用 U+001E 分隔，标题和内容之间用 U+001F 分隔
    @AppStorage("fn.stripPresets") private var presetsRaw = ""
    @State private var showAddPreset = false
    @State private var newPresetText = ""

    private var customPresets: [(title: String, body: String)] {
        presetsRaw.split(separator: "\u{1E}").compactMap { part in
            let f = part.split(separator: "\u{1F}", maxSplits: 1, omittingEmptySubsequences: false)
            guard f.count == 2, !f[1].isEmpty else { return nil }
            return (String(f[0]), String(f[1]))
        }
    }

    private func savePresets(_ list: [(String, String)]) {
        presetsRaw = list.map { $0.0 + "\u{1F}" + $0.1 }.joined(separator: "\u{1E}")
    }

    /// 点预设：直接把这串字符填进输入框（已经有了就不重复加）
    private func insert(_ body: String) {
        guard !body.isEmpty else { return }
        if text.isEmpty { text = body }
        else if !text.contains(body) { text += body }
        focused = true
    }

    private func presetChip(_ title: String, _ count: Int, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text("\(count)").font(.system(size: 11)).foregroundStyle(FnColor.blue.opacity(0.6))
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(FnColor.blue.opacity(0.12), in: Capsule())
            .foregroundStyle(FnColor.blue)
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        VStack(spacing: 12) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
            Text("去除字符")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)

            // 粘贴区：一整串字符直接贴进来就行，空格/换行/逗号会被忽略
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(UIColor.secondarySystemBackground))
                if text.isEmpty {
                    Text("把要去掉的字符粘贴到这里")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 16)
                }
                TextEditor(text: $text)
                    .font(.system(size: 15))
                    .foregroundStyle(Color(UIColor.label))
                    .tint(FnColor.blue)
                    .scrollContentBackground(.hidden)
                    .background(Color.clear)
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.never)
                    .focused($focused)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 8)
            }
            .frame(height: 96)

            HStack(spacing: 10) {
                Button {
                    if let s = UIPasteboard.general.string, !s.isEmpty { text = s }
                } label: {
                    Text("粘贴")
                        .font(.system(size: 14, weight: .medium))
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .background(FnColor.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .foregroundStyle(FnColor.blue)
                }
                .buttonStyle(.plain)

                Button {
                    text = ""
                } label: {
                    Text("清空")
                        .font(.system(size: 14))
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .background(Color(UIColor.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .foregroundStyle(Color(UIColor.label))
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)

                Text("共 \(keyCount) 个字符")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            // 预设：点一下就把整串字符填进输入框
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    presetChip("浊点假名", 52) { insert(Self.dakutenPreset) }
                    ForEach(Array(customPresets.enumerated()), id: \.offset) { idx, p in
                        presetChip(p.title, FnUtils.looseName(p.body).count) {
                            insert(p.body)
                        }
                        .contextMenu {
                            Button("删除这个预设", role: .destructive) {
                                var list = customPresets
                                if idx < list.count {
                                    list.remove(at: idx)
                                    savePresets(list)
                                }
                            }
                        }
                    }
                    Button {
                        newPresetText = ""
                        showAddPreset = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 32, height: 32)
                            .background(Color(UIColor.secondarySystemBackground), in: Circle())
                            .foregroundStyle(FnColor.blue)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 1)
            }

            // 使用说明（灰色备注）
            VStack(alignment: .leading, spacing: 3) {
                Text("怎么输入字符：直接在上面框里打字，一个字符一个字符输入；也可以一次贴一整串，空格、换行、逗号都会被忽略。")
                Text("怎么加一个字符：键盘打出那个字就行。怎么加很多字符：先在别处把它们连成一串复制，点「粘贴」一次灌进来，或者点下面的预设。")
                Text("点「+」把当前输入框里的字符存成新预设，以后一点就填回来；长按自定义预设可以删除。")
            }
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            // 范围
            Picker("范围", selection: $scope) {
                ForEach(FnStripScope.allCases) { s in
                    Text("\(s.title)(\(counts[s] ?? 0))")
                        .tag(s)
                }
            }
            .pickerStyle(.segmented)
            .disabled(false)

            Text("只改文件名，扩展名不动；文件夹不处理。名字里没有这些字符的会自动跳过。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("将处理 \(targetCount) 项")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(targetCount > 0 ? FnColor.blue : Color.secondary)
                }
            }

            HStack(spacing: 10) {
                Button {
                    dismiss()
                } label: {
                    Text("取消")
                        .font(.system(size: 16))
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(Color(UIColor.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(Color(UIColor.label))
                }
                .buttonStyle(.plain)

                Button {
                    onCommit(text, scope)
                    dismiss()
                } label: {
                    Text("确定")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background((keyCount == 0 || targetCount == 0) ? FnColor.blue.opacity(0.4) : FnColor.blue,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(keyCount == 0 || targetCount == 0)
            }

            Spacer(minLength: 0)
        }
        .padding(20)
        .alert("新建字符预设", isPresented: $showAddPreset) {
            TextField("把这组字符粘进来", text: $newPresetText)
            Button("保存") {
                let body = newPresetText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty else { return }
                var list = customPresets
                list.append((String(body.prefix(8)), body))
                savePresets(list)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("保存后点一下这个预设，就能把这串字符填进输入框；长按预设可以删除。")
        }
        .onAppear {
            if text.isEmpty { text = seed }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { focused = true }
        }
    }
}

struct FnPromptSheet: View {
    let title: String
    let placeholder: String
    let seed: String
    var multilineHint: String? = nil
    let onCommit: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text: String = ""
    @FocusState private var focused: Bool

    /// 关键：输入框的初始文字在 init 里就塞进去（State(initialValue:)），
    /// 不依赖 onAppear —— sheet 被复用时 onAppear 不一定再触发，框里就会是空的
    init(title: String, placeholder: String, seed: String,
         multilineHint: String? = nil, onCommit: @escaping (String) -> Void) {
        self.title = title
        self.placeholder = placeholder
        self.seed = seed
        self.multilineHint = multilineHint
        self.onCommit = onCommit
        _text = State(initialValue: seed)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)

            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(UIColor.secondarySystemBackground))
                TextField(placeholder, text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .foregroundStyle(Color(UIColor.label))
                    .tint(FnColor.blue)
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.never)
                    .focused($focused)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 12)
            }
            .frame(height: 44)

            if let hint = multilineHint {
                Text(hint)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Button {
                    dismiss()
                } label: {
                    Text("取消")
                        .font(.system(size: 16))
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(Color(UIColor.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(Color(UIColor.label))
                }
                .buttonStyle(.plain)

                Button {
                    onCommit(text)
                    dismiss()
                } label: {
                    Text("确定")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(FnColor.blue, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)
        }
        .padding(20)
        .onAppear {
            // 兜底：init 已经填过就不覆盖，避免把用户刚输入的内容冲掉
            if text.isEmpty { text = seed }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { focused = true }
        }
    }
}

/// 跨线程的开关盒子（批量提封面「取消」用）：后台线程只读，UI 线程只写
final class FnFlagBox {
    private let lock = NSLock()
    private var v = false

    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}
