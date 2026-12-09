import SwiftUI
import UIKit

struct HomeView: View {
    @EnvironmentObject var model: AppModel

    @State private var query = ""
    @State private var showFuncBar = false
    @State private var ascending = true
    @State private var selectMode = false
    @State private var selected: Set<UUID> = []
    @State private var showDeleteConfirm = false
    @State private var showAdd = false
    @State private var editTarget: ServerConfig?
    @State private var path: [FolderRoute] = []
    @State private var shareDates: [UUID: Date] = [:]
    @State private var topTick = 0
    /// 栅格实际宽度：卡片高度按每格宽度等比算
    @State private var gridW: CGFloat = 0
    @State private var sidebarOpen = false
    @State private var highlightServer: UUID?
    // 导航条高度写死（搜索行 31 + 上边距 14 + 路径行 40 + 10 + 6 = 101）：
    // 不再靠测量，避免不同页面测量值不同导致卡片到导航条的距离忽大忽小
    private let navH: CGFloat = 101

    var body: some View {
        NavigationStack(path: $path) {
            ZStack(alignment: .trailing) {
                FnColor.bg.ignoresSafeArea()

                // 导航条浮在内容上方：卡片往上滑会从导航条下面穿过
                ZStack(alignment: .top) {
                    ScrollViewReader { proxy in
                        ScrollView {
                            // 顶部留白用一个「实体占位块」，不用 contentMargins：
                            // 这样不管有多少个文件夹，卡片到导航条的距离都完全一样；
                            // 展开下拉栏时它的高度和面板位移在同一个 0.15 秒动画里一起变，一起停
                            Color.clear
                                .frame(height: navH + (showFuncBar ? 52 : 10))
                                .id("top")
                            LazyVGrid(columns: cols, spacing: 14) {
                                ForEach(visibleServers) { server in
                                    shareCard(server)
                                        .id(server.id)
                                }
                            }
                            .padding(.horizontal, FnPad.gridHPadding)
                            .padding(.top, 0)
                            .padding(.bottom, 16)
                            .background(
                                GeometryReader { g in
                                    Color.clear
                                        .onAppear { gridW = g.size.width }
                                        .onChange(of: g.size.width) { _, n in gridW = n }
                                }
                            )

                            if visibleServers.isEmpty {
                                emptyView
                            }
                        }
                        .background(FnColor.bg)
                        .scrollIndicators(.hidden)
                        // 永远从顶部开始，不带残留滚动位置
                        .defaultScrollAnchor(.top)
                        // 内容画到屏幕最底部，去掉底部白色区域
                        .ignoresSafeArea(edges: .bottom)
                        .safeAreaPadding(.bottom, 20)
                        // 下拉刷新：重新取各共享根目录的修改时间（卡片上的「文件夹 2026-xx-xx」会跟着更新）
                        .refreshable { await pullRefresh() }
                        .animation(.easeInOut(duration: 0.15), value: showFuncBar)
                        .onChange(of: topTick) { _, _ in
                            withAnimation { proxy.scrollTo("top", anchor: .top) }
                        }
                        // 从共享目录返回首页：立刻亮起来，同时把那个共享卡片滚到视窗中间
                        .onChange(of: path.count) { _, newValue in
                            guard newValue == 0,
                                  let sid = model.homeForward.last?.serverID else { return }
                            withAnimation(.easeOut(duration: 0.12)) { highlightServer = sid }
                            withAnimation(.easeInOut(duration: 0.32)) {
                                proxy.scrollTo(sid, anchor: .center)
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                                withAnimation(.easeOut(duration: 0.25)) { highlightServer = nil }
                            }
                        }
                    }

                    // 下拉栏常驻在导航条正下方：收起时整块藏在白色导航条后面，
                    // 展开时用位移滑出来 —— 和下面卡片间距是同一个 0.15 秒过渡，一起开始一起停
                    FnMenuPanel(items: funcItems)
                        // 阴影只在展开时给：收起时面板藏在导航条后面，
                        // 如果还带阴影会在导航条下沿透出来，看起来像导航条投影变大了
                        .shadow(color: .black.opacity(showFuncBar ? 0.20 : 0), radius: 11, y: 8)
                        .padding(.top, navH)
                        .offset(y: showFuncBar ? 0 : -menuPanelHeight)
                        .allowsHitTesting(showFuncBar)
                        .zIndex(2)

                    header
                        .zIndex(3)
                }

                // 侧边栏：默认藏在右边，从右边缘往左滑才出来（网页 .sidebar 同一套）
                if sidebarOpen {
                    FnSideButtons(canBack: false, canForward: !model.homeForward.isEmpty,
                                  onTop: { topTick += 1; closeSidebar() },
                                  onBack: { closeSidebar() },
                                  onForward: { goForwardFromHome(); closeSidebar() },
                                  onHome: { closeSidebar() })
                        .padding(.trailing, 0)
                        .offset(y: 40)
                        .transition(.move(edge: .trailing))
                        .zIndex(3)
                } else {
                    EmptyView()
                }

                if let t = model.toastText {
                    VStack {
                        Spacer()
                        FnToast(text: t)
                            .padding(.bottom, 60)
                    }
                    .allowsHitTesting(false)
                }
            }
            .animation(.easeInOut(duration: 0.15), value: showFuncBar)
            .animation(.easeOut(duration: 0.26), value: sidebarOpen)
            .simultaneousGesture(
                DragGesture(minimumDistance: 42)
                    .onEnded { v in
                        let dx = v.translation.width
                        guard abs(dx) > 70, abs(v.translation.height) < 55 else { return }
                        if v.startLocation.x > UIScreen.main.bounds.width - 40, dx < 0 { openSidebar() }
                        else if sidebarOpen, dx > 0 { closeSidebar() }
                        // 首页往左滑 = 前进（回到刚刚退出来的那个共享目录），和「前进」按钮一致
                        else if dx < 0, !sidebarOpen, !model.homeForward.isEmpty { goForwardFromHome() }
                    }
            )
            .navigationBarHidden(true)
            .navigationDestination(for: FolderRoute.self) { route in
                BrowseView(serverID: route.serverID, path: route.path)
                    .environmentObject(model)
            }
            .sheet(isPresented: $showAdd) {
                AddServerView(editing: nil) { model, _ in }
                    .environmentObject(model)
            }
            .sheet(item: $editTarget) { srv in
                AddServerView(editing: srv) { model, _ in }
                    .environmentObject(model)
            }
            .confirmationDialog("删除选中的共享？", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("删除", role: .destructive) { deleteSelected() }
                Button("取消", role: .cancel) {}
            }
            .task { await loadShareDates() }
        }
        .tint(FnColor.blue)
    }

    private func openSidebar() { sidebarOpen = true }
    private func closeSidebar() { sidebarOpen = false }

    /// 下拉栏整块高度（收起时靠它把面板整块藏到白色导航条后面）
    private var menuPanelHeight: CGFloat {
        let rows = FnPad.menuRows(funcItems.count)
        return CGFloat(rows) * FnPad.menuButtonHeight
            + CGFloat(max(0, rows - 1)) * FnPad.menuGap
            + FnPad.menuVPadding * 2
    }

    /// 首页「前进」：回到刚刚退出来的那个 SMB 目录
    private func goForwardFromHome() {
        guard let r = model.homeForward.popLast() else { return }
        path.append(r)
    }

    /// 首页下拉刷新：把缓存的共享日期清空重取，卡片上的「文件夹 日期」立刻更新；
    /// 刷完整页封面 key 换代，别的设备刚换过的封面也能重新出图。带触感与耗时提示。
    private func pullRefresh() async {
        let t0 = Date()
        shareDates.removeAll()
        await loadShareDates()
        let cost = String(format: "%.1f", Date().timeIntervalSince(t0))
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        model.toast("已刷新 · \(model.servers.count) 个共享 · \(cost)s")
    }

    /// 首页卡片要显示「文件夹 2026-11-25」，向 NAS 取每个共享根目录的修改时间
    private func loadShareDates() async {
        for s in model.servers where shareDates[s.id] == nil {
            if let d = await SMBStore.shared.rootModified(server: s, password: model.password(for: s)) {
                shareDates[s.id] = d
            }
        }
    }

    private var cols: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: FnPad.gridGap, alignment: .top), count: FnPad.gridColumns)
    }

    private var visibleServers: [ServerConfig] {
        var list = model.servers
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            list = list.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.share.localizedCaseInsensitiveContains(q) }
        }
        return list.sorted { ascending ? FnUtils.naturalCompare($0.name, $1.name) : !FnUtils.naturalCompare($0.name, $1.name) }
    }

    // MARK: 顶部

    private var header: some View {
        VStack(spacing: 0) {
            // 第一行：网页版搜索条整体贴右、左边留空 —— 这里放一个图标先占位
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { showFuncBar.toggle() }
                } label: {
                    FnLogoTitle(height: FnPad.isPad ? 28 : 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)

                FnSearchBar(text: $query, placeholder: "全局搜索...") {
                    model.toast("已筛选 \(visibleServers.count) 项")
                }
            }
            .padding(.horizontal, FnPad.navHPadding)
            .padding(.top, 14)

            // 第二行：当前路径（可横向滑动、可点）+ 右侧「…」
            HStack(spacing: 8) {
                Text("当前路径：")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.black)
                    .fixedSize()

                FnBreadcrumb(segs: [FnCrumbSeg(title: "【所有共享磁盘/目录】", path: nil)], maxWidth: 205) { _ in }

                Spacer(minLength: 0)

                FnMoreChip {
                    withAnimation(.easeInOut(duration: 0.15)) { showFuncBar.toggle() }
                }
            }
            .padding(.leading, FnPad.navHPadding)
            .padding(.trailing, FnPad.navHPadding)
            .frame(height: 40)
            .padding(.top, 10)
            .padding(.bottom, 6)
        }
        // 白色导航条：左右填满、下边直角、顶到状态栏；投影只加在白色底板上，
        // 不落到里面的搜索框 / 图标 / 下拉按钮上
        .background(
            Rectangle()
                .fill(Color.white)
                .ignoresSafeArea(edges: .top)
                .shadow(color: .black.opacity(0.10), radius: 4, x: 0, y: 2)
        )
        .padding(.bottom, 0)
    }

    // MARK: 功能栏（首页，与子页面同一套 18 个按钮）

    private var allSelected: Bool {
        !visibleServers.isEmpty && selected.count == visibleServers.count
    }

    private var funcItems: [FnMenuItem] {
        var items: [FnMenuItem] = []
        items.append(FnMenuItem(title: "正序", style: ascending ? .blue : .white, disabled: false) { ascending = true; showFuncBar = true })
        items.append(FnMenuItem(title: "倒序", style: ascending ? .white : .blue, disabled: false) { ascending = false; showFuncBar = true })
        items.append(FnMenuItem(title: "显示数量", style: .white, disabled: true) {})
        items.append(FnMenuItem(title: "添加共享", style: .green, disabled: false) { showAdd = true })
        items.append(FnMenuItem(title: allSelected ? "取消全选" : "全选", style: allSelected ? .blue : .white,
                                disabled: visibleServers.isEmpty) {
            if allSelected {
                selected.removeAll()
                selectMode = false
            } else {
                selectMode = true
                selected = Set(visibleServers.map { $0.id })
            }
        })
        items.append(FnMenuItem(title: "全部删除", style: .white, disabled: selected.isEmpty) { showDeleteConfirm = true })
        for t in ["去除", "添加[]", "复制", "粘贴", "移动", "移动确认", "备份图片", "上传文件", "手动提取封面", "新建文件夹"] {
            items.append(FnMenuItem(title: t, style: .white, disabled: true) {})
        }
        return items
    }

    private var funcBar: some View {
        FnMenuPanel(items: funcItems)
    }

    // MARK: 共享卡片

    /// 每一格卡片的实际宽度（栅格宽度 - 左右 padding - 列间距）
    private var cardWidth: CGFloat {
        let n = CGFloat(FnPad.gridColumns)
        guard gridW > 0 else { return 0 }
        return max(60, (gridW - FnPad.gridHPadding * 2 - FnPad.gridGap * (n - 1)) / n)
    }

    /// 卡片高度的基准宽度：和文件页同一套「改动前」列宽，卡片变窄但高度不变
    private var heightBasisWidth: CGFloat {
        let n = CGFloat(FnPad.gridColumns)
        guard gridW > 0 else { return 0 }
        return max(60, (gridW - 20 - 9 * (n - 1)) / n)
    }

    @ViewBuilder
    private func shareCard(_ server: ServerConfig) -> some View {
        let start = server.remotePath.isEmpty ? "/" : server.remotePath
        let item = FileItem(name: server.name, path: start, isDirectory: true,
                            size: 0, modified: shareDates[server.id])
        FnFileCard(item: item,
                   server: server,
                   password: model.password(for: server),
                   selected: selected.contains(server.id),
                   selectMode: selectMode,
                   highlight: highlightServer == server.id,
                   onTitleTap: {
                       if selectMode { toggleSelect(server.id) } else { editTarget = server }
                   },
                   cardWidth: cardWidth,
                   heightWidth: heightBasisWidth)
            .contentShape(Rectangle())
            .onTapGesture {
                if selectMode {
                    toggleSelect(server.id)
                } else {
                    model.homeForward.removeAll()
                    path.append(FolderRoute(serverID: server.id, path: start))
                }
            }
            .onLongPressGesture(minimumDuration: 0.4) {
                if selectMode {
                    selectMode = false
                    selected.removeAll()
                } else {
                    selectMode = true
                    selected.insert(server.id)
                }
            }
    }

    private var emptyView: some View {
        VStack(spacing: 10) {
            Image(systemName: "externaldrive.badge.questionmark")
                .font(.system(size: 44))
                .foregroundStyle(Color(hex: 0xC6CCD8))
            Text(model.servers.isEmpty ? "还没有共享，点右上角「+」添加" : "没有匹配的共享")
                .font(.system(size: 15))
                .foregroundStyle(FnColor.meta)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    private func toggleSelect(_ id: UUID) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    private func deleteSelected() {
        let targets = model.servers.filter { selected.contains($0.id) }
        for t in targets { model.remove(t) }
        selected.removeAll()
        selectMode = false
        model.toast("已删除 \(targets.count) 个共享")
    }
}

// MARK: - 添加 / 编辑共享

struct AddServerView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    let editing: ServerConfig?
    var onDone: (AppModel, ServerConfig) -> Void

    @State private var name = ""
    @State private var host = ""
    @State private var port = "445"
    @State private var user = ""
    @State private var password = ""
    @State private var showPicker = false
    @State private var alertText: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("共享信息") {
                    TextField("显示名称（可留空）", text: $name)
                    TextField("服务器地址（如 192.168.x.x）", text: $host)
                        .keyboardType(.decimalPad)
                        .textInputAutocapitalization(.never)
                    TextField("端口", text: $port).keyboardType(.numberPad)
                    TextField("SMB 用户名", text: $user).textInputAutocapitalization(.never)
                    SecureField("密码", text: $password)
                }

                Section("当前共享目录") {
                    Text(currentShareText)
                        .font(.system(size: 14))
                        .foregroundStyle(FnColor.ink)
                        .lineLimit(2)
                }

                Section {
                    Button {
                        saveTapped()
                    } label: {
                        HStack {
                            Image(systemName: "folder.badge.gearshape")
                                .foregroundStyle(FnColor.blueLight)
                            Text("选择共享目录 / 起始文件夹")
                                .foregroundStyle(FnColor.ink)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12))
                                .foregroundStyle(Color(hex: 0xC6CCD8))
                        }
                    }
                    Text("选中共享后可以点进任意子文件夹，最后点的那个目录就是打开时的起始位置。")
                        .font(.system(size: 13))
                        .foregroundStyle(FnColor.meta)
                }
            }
            .navigationTitle(editing == nil ? "添加共享" : "编辑共享")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { saveTapped() }
                        .fontWeight(.semibold)
                }
            }
            .alert("提示", isPresented: Binding(
                get: { alertText != nil },
                set: { if !$0 { alertText = nil } }
            )) {
                Button("好") { alertText = nil }
            } message: {
                Text(alertText ?? "")
            }
            .sheet(isPresented: $showPicker) {
                SharePickerView(host: host.trimmingCharacters(in: .whitespaces),
                                port: Int(port) ?? 445,
                                user: user.trimmingCharacters(in: .whitespaces),
                                password: password,
                                initialShare: editing?.share ?? "",
                                initialPath: editing?.remotePath ?? "/") { share, path in
                    commit(share: share, path: path)
                }
                .environmentObject(model)
            }
            .onAppear(perform: prefill)
        }
    }

    private var currentShareText: String {
        guard let e = editing else { return "保存时选择" }
        let p = e.remotePath.isEmpty ? "/" : e.remotePath
        return p == "/" ? "\(e.share)  /" : "\(e.share)  \(p)"
    }

    private func prefill() {
        guard let e = editing else {
            // 新增时：同一台主机已经存过账号密码，就自动带上，免得又空密码登录被拒
            if let saved = model.servers.first(where: { $0.host == host }) {
                let p = model.password(for: saved)
                if !p.isEmpty {
                    if user.isEmpty { user = saved.user }
                    password = p
                }
            }
            return
        }
        name = e.name
        host = e.host
        port = String(e.port)
        user = e.user
        password = model.password(for: e)
    }

    private func saveTapped() {
        let h = host.trimmingCharacters(in: .whitespaces)
        guard !h.isEmpty else { alertText = "请填写服务器地址"; return }
        showPicker = true
    }

    private func commit(share: String, path: String) {
        var srv = editing ?? ServerConfig(name: "", host: host.trimmingCharacters(in: .whitespaces), share: share)
        srv.host = host.trimmingCharacters(in: .whitespaces)
        srv.port = Int(port) ?? 445
        srv.user = user.trimmingCharacters(in: .whitespaces)
        srv.share = share
        srv.remotePath = path.isEmpty ? "/" : path
        let n = name.trimmingCharacters(in: .whitespaces)
        srv.name = n.isEmpty ? shortName(share, path: srv.remotePath) : n
        srv.isDefault = model.servers.isEmpty
        model.upsert(srv, password: password)
        showPicker = false
        onDone(model, srv)
        model.toast(srv.remotePath == "/" ? "已保存「\(srv.name)」" : "已保存「\(srv.name)」起始目录 \(srv.remotePath)")
        dismiss()
    }

    private func shortName(_ share: String, path: String) -> String {
        var s = share
        for prefix in ["外接存储-", "远程挂载-"] where s.hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count))
        }
        if path != "/" {
            let last = path.split(separator: "/").last.map(String.init) ?? ""
            if !last.isEmpty { return last }
        }
        let parts = s.split(separator: "_").map(String.init)
        if let first = parts.first, !first.isEmpty { return first }
        return s
    }
}

// MARK: - 选择共享目录（服务器枚举共享 + 点进子文件夹）

struct ShareEntry: Identifiable, Hashable {
    var name: String
    var comment: String
    var id: String { name }
}

struct SharePickerView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    let host: String
    let port: Int
    let user: String
    let password: String
    var initialShare: String = ""
    var initialPath: String = "/"
    /// (共享名, 起始目录)
    var onPick: (String, String) -> Void

    @State private var scanning = true
    @State private var shares: [ShareEntry] = []
    @State private var failedProbe: [ShareEntry] = []
    @State private var scanError: String?
    @State private var scanVersion = 0
    @State private var manual = ""
    @State private var showManual = false
    /// 实际用于登录的密码（为空时自动取本机已保存的那台服务器的密码）
    @State private var pwd = ""

    // 浏览子目录
    @State private var browseShare: String?
    @State private var browsePath = "/"
    @State private var browseItems: [FileItem] = []
    @State private var browseLoading = false
    @State private var browseError: String?
    @State private var browseServer: ServerConfig?

    var body: some View {
        NavigationStack {
            Group {
                if browseShare != nil { browser } else { picker }
            }
            .navigationTitle(browseShare == nil ? "选择共享目录" : "选择起始目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if browseShare == nil {
                        Button(showManual ? "收起" : "手动输入") { showManual.toggle() }
                    } else {
                        Button("共享列表") {
                            browseShare = nil
                            browseItems = []
                            browseError = nil
                        }
                    }
                }
            }
            .task(id: scanVersion) { await scan() }
            .onAppear(perform: loadPassword)
        }
    }

    /// 真正拿去登录的密码：输入框有就用输入框的，没有就用本机存过的那台服务器的
    private func effectivePassword() -> String {
        if !pwd.isEmpty { return pwd }
        if !password.isEmpty { return password }
        if let saved = model.servers.first(where: { $0.host == host && $0.user == user }) {
            return model.password(for: saved)
        }
        if let saved = model.servers.first(where: { $0.host == host }) {
            return model.password(for: saved)
        }
        return ""
    }

    private func loadPassword() {
        if !password.isEmpty {
            pwd = password
            return
        }
        if let saved = model.servers.first(where: { $0.host == host && $0.user == user }) {
            let p = model.password(for: saved)
            if !p.isEmpty { pwd = p }
        }
    }

    // MARK: 共享列表

    private var picker: some View {
        List {
            Section {
                HStack(spacing: 6) {
                    Image(systemName: "server.rack").foregroundStyle(FnColor.blueLight)
                    Text(host).font(.system(size: 14)).foregroundStyle(FnColor.ink)
                    Spacer()
                    if scanning {
                        ProgressView().scaleEffect(0.8)
                        Text("正在枚举共享…").font(.system(size: 12)).foregroundStyle(FnColor.meta)
                    } else {
                        Button("重新扫描") { scanVersion += 1 }
                            .font(.system(size: 13))
                    }
                }
                if let scanError, !scanning {
                    Text(scanError)
                        .font(.system(size: 12))
                        .foregroundStyle(FnColor.red)
                }
                HStack(spacing: 8) {
                    Image(systemName: "person.crop.circle").foregroundStyle(FnColor.meta)
                    Text(user.isEmpty ? "guest" : user)
                        .font(.system(size: 13))
                        .foregroundStyle(FnColor.ink)
                    SecureField("密码（留空则用已保存的）", text: $pwd)
                        .font(.system(size: 13))
                        .textInputAutocapitalization(.never)
                }
                Button {
                    scanVersion += 1
                } label: {
                    Label("用这个账号密码重新扫描", systemImage: "arrow.clockwise")
                        .font(.system(size: 13))
                }
            }

            Section {
                ForEach(shares) { s in
                    Button {
                        let start = (s.name == initialShare && !initialPath.isEmpty) ? initialPath : "/"
                        Task { await open(share: s.name, path: start) }
                    } label: {
                        HStack {
                            Image(systemName: "externaldrive.fill").foregroundStyle(FnColor.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(s.name).foregroundStyle(FnColor.ink)
                                if !s.comment.isEmpty {
                                    Text(s.comment).font(.system(size: 11)).foregroundStyle(FnColor.meta)
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12))
                                .foregroundStyle(Color(hex: 0xC6CCD8))
                        }
                    }
                }
            } header: {
                Text(shares.isEmpty ? "没有枚举到共享" : "共享（点一下进去，可选里面的文件夹）")
            }

            if showManual {
                Section("手动填写共享名") {
                    TextField("共享名，或 共享名/子目录，例如 共享名/电视剧", text: $manual)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("用这个路径保存") {
                        let t = manual.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !t.isEmpty else { return }
                        var comps = t.split(separator: "/").map(String.init)
                        let share = comps.removeFirst()
                        var p = "/" + comps.joined(separator: "/")
                        if p == "/" { p = "/" }
                        onPick(share, p)
                        dismiss()
                    }
                    .disabled(manual.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            if !failedProbe.isEmpty && !scanning {
                Section("连不上（忽略）") {
                    ForEach(failedProbe) { f in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.name).font(.system(size: 13)).foregroundStyle(FnColor.meta)
                            Text(f.comment).font(.system(size: 11)).foregroundStyle(Color(hex: 0xB9C0CC))
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    // MARK: 子目录浏览

    private var browser: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "externaldrive.fill").foregroundStyle(FnColor.orange)
                    Text(browseShare ?? "").font(.system(size: 14, weight: .semibold)).foregroundStyle(FnColor.ink)
                    Spacer()
                }
                Text(browsePath)
                    .font(.system(size: 13))
                    .foregroundStyle(FnColor.blueLight)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            HStack(spacing: 8) {
                Button {
                    let up = FnUtils.parentPath(browsePath)
                    Task { await open(share: browseShare ?? "", path: up) }
                } label: {
                    Label("上一级", systemImage: "arrow.up")
                        .font(.system(size: 14))
                        .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.bordered)
                .disabled(browsePath == "/" || browseLoading)
            }
            .padding(.horizontal, 12)

            if browseLoading {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.8)
                    Text("读取中…").font(.system(size: 13)).foregroundStyle(FnColor.meta)
                }
                .padding(.vertical, 10)
            }
            if let browseError {
                Text(browseError)
                    .font(.system(size: 12))
                    .foregroundStyle(FnColor.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
            }

            List(browseItems) { f in
                Button {
                    Task { await open(share: browseShare ?? "", path: f.path) }
                } label: {
                    HStack {
                        Image(systemName: "folder.fill").foregroundStyle(FnColor.orange)
                        Text(f.name).foregroundStyle(FnColor.ink).lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(hex: 0xC6CCD8))
                    }
                }
            }
            .listStyle(.plain)
            .overlay {
                if browseItems.isEmpty && !browseLoading && browseError == nil {
                    Text("这里没有子文件夹")
                        .font(.system(size: 13))
                        .foregroundStyle(FnColor.meta)
                }
            }

            Button {
                let s = browseShare ?? ""
                let p = browsePath
                onPick(s, p)
                dismiss()
            } label: {
                Text(browsePath == "/" ? "用这个共享的根目录" : "用这个文件夹：\(FnUtils.fileName(browsePath))")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(FnColor.blueLight, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .disabled(browseLoading)
        }
    }

    // MARK: 逻辑

    private func open(share: String, path: String) async {
        browseShare = share
        browsePath = (path.isEmpty || !path.hasPrefix("/")) ? "/" + path : path
        browseLoading = true
        browseError = nil

        if let old = browseServer, old.share == share {
            // 复用同一条连接
        } else {
            if let old = browseServer { await SMBStore.shared.disconnect(old) }
            browseServer = ServerConfig(name: "浏览", host: host, port: port, share: share, user: user)
        }
        guard let server = browseServer else { browseLoading = false; return }

        do {
            let list = try await SMBStore.shared.list(server: server, password: effectivePassword(), path: browsePath)
            browseItems = FnUtils.sorted(list.filter { $0.isDirectory })
            browseLoading = false
        } catch {
            browseItems = []
            browseError = "读取失败：\(error.localizedDescription)"
            browseLoading = false
            await SMBStore.shared.disconnect(server)
            browseServer = nil
        }
    }

    private func scan() async {
        scanning = true
        shares = []
        failedProbe = []
        scanError = nil

        // 1) 直接问服务器要共享列表（最准）
        do {
            let list = try await SMBStore.shared.listShares(host: host, port: port, user: user, password: effectivePassword())
            var entries = list
                .filter { !$0.name.hasSuffix("$") }
                .map { ShareEntry(name: $0.name, comment: $0.comment) }
            entries.sort { FnUtils.naturalCompare($0.name, $1.name) }
            if !entries.isEmpty {
                shares = entries
                scanning = false
                return
            }
            scanError = "服务器没有返回共享列表（可能关闭了共享枚举权限）"
        } catch {
            scanError = "枚举共享失败：\(error.localizedDescription)"
        }

        // 2) 退回：常见共享名逐个试连，并保留真实报错
        var candidates = Models.candidateShares.map { shareName($0) }
        let initShare = shareName(initialShare)
        if !initShare.isEmpty && !candidates.contains(initShare) { candidates.insert(initShare, at: 0) }
        if let existing = model.servers.first(where: { $0.host == host && $0.user == user })?.share {
            let s = shareName(existing)
            if !s.isEmpty && !candidates.contains(s) { candidates.insert(s, at: 0) }
        }

        var ok: [ShareEntry] = []
        var bad: [ShareEntry] = []
        for c in candidates {
            let err = await SMBStore.shared.probeShare(host: host, port: port, user: user, password: effectivePassword(), share: c)
            if let err { bad.append(ShareEntry(name: c, comment: err)) }
            else { ok.append(ShareEntry(name: c, comment: "")) }
        }
        if !ok.isEmpty {
            shares = ok
            if scanError == nil {
                scanError = "服务器没返回共享列表，下面是常见命名里能连通的"
            }
        } else if bad.contains(where: { $0.comment.contains("Error code 1") || $0.comment.contains("权限") }) {
            scanError = (scanError ?? "") + "\n账号或密码不对，请在上面填一次密码再点「用这个账号密码重新扫描」。"
        }
        failedProbe = bad
        scanning = false
    }

    /// 共享名里不允许带路径，取第一段
    private func shareName(_ raw: String) -> String {
        let parts = raw.split(separator: "/").map(String.init)
        return parts.first ?? raw
    }
}
