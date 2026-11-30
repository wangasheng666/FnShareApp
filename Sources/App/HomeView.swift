import SwiftUI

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

    var body: some View {
        NavigationStack(path: $path) {
            ZStack(alignment: .top) {
                FnColor.bg.ignoresSafeArea()

                VStack(spacing: 0) {
                    header
                    if showFuncBar { funcBar }
                    ScrollView {
                        LazyVGrid(columns: cols, spacing: 10) {
                            ForEach(visibleServers) { server in
                                shareCard(server)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 10)

                        if visibleServers.isEmpty {
                            emptyView
                        }
                    }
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
        }
        .tint(FnColor.blue)
    }

    private var cols: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)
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
        VStack(spacing: 8) {
            HStack(spacing: 0) {
                FnSearchBar(text: $query, placeholder: "搜索共享...") {
                    showFuncBar = true
                }
                Button {
                    showFuncBar.toggle()
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 18))
                        .foregroundStyle(FnColor.grayText)
                        .frame(width: 40, height: 36)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color(hex: 0xDDE1E7), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .padding(.leading, 8)
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)

            HStack(spacing: 4) {
                Text("当前路径：/ 【所有共享磁盘/目录】")
                    .font(.system(size: 15))
                    .foregroundStyle(FnColor.blueLight)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Spacer(minLength: 4)
                if selectMode {
                    Text("已选 \(selected.count)")
                        .font(.system(size: 13))
                        .foregroundStyle(FnColor.meta)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
        }
        .background(FnColor.bg)
    }

    // MARK: 功能栏（首页）

    private var funcBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                FnButton(title: "正序", style: ascending ? .blue : .white) { ascending = true }
                FnButton(title: "倒序", style: ascending ? .white : .blue) { ascending = false }
                FnButton(title: "更新", style: .orange) { model.toast("共享列表已是最新") }
                FnButton(title: "添加共享", style: .green) { showAdd = true }
            }
            HStack(spacing: 6) {
                FnButton(title: selectMode ? "取消选择" : "选择", style: selectMode ? .blue : .white) {
                    selectMode.toggle()
                    if !selectMode { selected.removeAll() }
                    showFuncBar = true
                }
                FnButton(title: "全选", style: .white, disabled: !selectMode) {
                    selected = Set(visibleServers.map { $0.id })
                }
                FnButton(title: "全部删除", style: .white, disabled: selected.isEmpty) { showDeleteConfirm = true }
                FnButton(title: "取消", style: .gray) { showFuncBar = false }
            }
            if selected.isEmpty == false {
                Text("已选中 \(selected.count) 项，长按卡片可编辑")
                    .font(.system(size: 12))
                    .foregroundStyle(FnColor.meta)
            }
        }
        .padding(8)
        .background(Color(hex: 0xF1F3F7))
    }

    // MARK: 共享卡片

    @ViewBuilder
    private func shareCard(_ server: ServerConfig) -> some View {
        VStack(spacing: 0) {
            ZStack {
                Color(hex: 0xEEF1F6)
                Image(systemName: "externaldrive.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(FnColor.blueLight)
                if selectMode {
                    ZStack {
                        Circle().fill(selected.contains(server.id) ? FnColor.green : Color(hex: 0xD9DEE8))
                            .frame(width: 26, height: 26)
                        if selected.contains(server.id) {
                            Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(6)
                }
            }
            .frame(height: 96)

            VStack(alignment: .leading, spacing: 3) {
                Text(server.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(FnColor.ink)
                    .lineLimit(1)
                Text("\(server.host) · 账号 \(server.user)")
                    .font(.system(size: 12))
                    .foregroundStyle(FnColor.meta)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(Color.white)
        }
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(selected.contains(server.id) ? FnColor.blue : FnColor.orange, lineWidth: 2)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if selectMode {
                toggleSelect(server.id)
            } else {
                path.append(FolderRoute(serverID: server.id, path: "/"))
            }
        }
        .onLongPressGesture(minimumDuration: 0.4) {
            editTarget = server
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
    @State private var host = "192.168.31.162"
    @State private var port = "445"
    @State private var user = "wang"
    @State private var password = ""
    @State private var showPicker = false
    @State private var alertText: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("共享信息") {
                    TextField("显示名称（可留空）", text: $name)
                    TextField("服务器地址", text: $host)
                        .keyboardType(.decimalPad)
                        .textInputAutocapitalization(.never)
                    TextField("端口", text: $port).keyboardType(.numberPad)
                    TextField("账号", text: $user).textInputAutocapitalization(.never)
                    SecureField("密码", text: $password)
                }

                Section {
                    Text("保存时会自动弹出「选择共享目录」，点一下就保存，不需要手动输入地址。")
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
                SharePickerView(host: host, port: Int(port) ?? 445, user: user, password: password) { share in
                    commit(share: share)
                }
                .environmentObject(model)
            }
            .onAppear(perform: prefill)
        }
    }

    private func prefill() {
        guard let e = editing else { return }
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

    private func commit(share: String) {
        var srv = editing ?? ServerConfig(name: "", host: host.trimmingCharacters(in: .whitespaces), share: share)
        srv.host = host.trimmingCharacters(in: .whitespaces)
        srv.port = Int(port) ?? 445
        srv.user = user.trimmingCharacters(in: .whitespaces)
        srv.share = share
        srv.remotePath = "/"
        let n = name.trimmingCharacters(in: .whitespaces)
        srv.name = n.isEmpty ? shortName(share) : n
        srv.isDefault = model.servers.isEmpty
        model.upsert(srv, password: password)
        showPicker = false
        onDone(model, srv)
        model.toast("已保存「\(srv.name)」")
        dismiss()
    }

    private func shortName(_ share: String) -> String {
        var s = share
        for prefix in ["外接存储-", "远程挂载-"] where s.hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count))
        }
        let parts = s.split(separator: "_").map(String.init)
        if let first = parts.first, !first.isEmpty { return first }
        return s
    }
}

// MARK: - 选择共享目录（保存时自动探测）

struct SharePickerView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    let host: String
    let port: Int
    let user: String
    let password: String
    var onPick: (String) -> Void

    @State private var scanning = true
    @State private var found: [String] = []
    @State private var failed: [String] = []
    @State private var scanVersion = 0
    @State private var manual = ""
    @State private var showManual = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "server.rack").foregroundStyle(FnColor.blueLight)
                    Text("\(host)").font(.system(size: 14)).foregroundStyle(FnColor.ink)
                    Spacer()
                    if scanning {
                        ProgressView().scaleEffect(0.8)
                        Text("正在探测共享…").font(.system(size: 13)).foregroundStyle(FnColor.meta)
                    } else {
                        Button("重新扫描") { scanVersion += 1 }
                            .font(.system(size: 13))
                    }
                }
                .padding(12)

                List {
                    Section {
                        ForEach(found, id: \.self) { name in
                            Button {
                                onPick(name)
                            } label: {
                                HStack {
                                    Image(systemName: "folder.fill").foregroundStyle(FnColor.orange)
                                    Text(name).foregroundStyle(FnColor.ink)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 12))
                                        .foregroundStyle(Color(hex: 0xC6CCD8))
                                }
                            }
                        }
                    } header: {
                        Text(found.isEmpty ? "没有探测到可用共享" : "可用共享（点一下即保存）")
                    }

                    if showManual {
                        Section("手动填写共享名") {
                            TextField("例如 xunlei", text: $manual)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button("用这个共享名保存") {
                                let t = manual.trimmingCharacters(in: .whitespaces)
                                guard !t.isEmpty else { return }
                                onPick(t)
                            }
                            .disabled(manual.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }

                    if !failed.isEmpty && !scanning {
                        Section("连不上（忽略）") {
                            ForEach(failed, id: \.self) { name in
                                Text(name).font(.system(size: 13)).foregroundStyle(FnColor.meta)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
            .navigationTitle("选择共享目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(showManual ? "收起" : "手动输入") { showManual.toggle() }
                }
            }
            .task(id: scanVersion) { await scan() }
        }
    }

    private func scan() async {
        scanning = true
        found = []
        failed = []
        var candidates = Models.candidateShares
        let existing = model.servers.first { $0.host == host && $0.user == user }?.share
        if let existing, !candidates.contains(existing) { candidates.insert(existing, at: 0) }

        var ok: [String] = []
        var no: [String] = []
        await withTaskGroup(of: (String, Bool).self) { group in
            var queue = candidates
            var running = 0
            while (running < 4), let next = queue.first {
                queue.removeFirst()
                running += 1
                group.addTask {
                    let r = await SMBStore.shared.probeShare(host: host, port: port, user: user, password: password, share: next)
                    return (next, r)
                }
            }
            for await (name, result) in group {
                if result { ok.append(name) } else { no.append(name) }
                if let next = queue.first {
                    queue.removeFirst()
                    group.addTask {
                        let r = await SMBStore.shared.probeShare(host: host, port: port, user: user, password: password, share: next)
                        return (next, r)
                    }
                }
            }
        }
        found = ok
        failed = no
        scanning = false
    }
}
