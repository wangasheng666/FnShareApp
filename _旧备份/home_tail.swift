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
            }

            Section(shares.isEmpty ? "没有枚举到共享" : "共享（点一下进去，可选里面的文件夹）") {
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
            }

            if showManual {
                Section("手动填写共享名") {
                    TextField("共享名，或 共享名/子目录，例如 xunlei/电视剧", text: $manual)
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
            let list = try await SMBStore.shared.list(server: server, password: password, path: browsePath)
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
            let list = try await SMBStore.shared.listShares(host: host, port: port, user: user, password: password)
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
        var candidates = Models.candidateShares
        if !initialShare.isEmpty && !candidates.contains(initialShare) { candidates.insert(initialShare, at: 0) }
        if let existing = model.servers.first(where: { $0.host == host && $0.user == user })?.share,
           !candidates.contains(existing) {
            candidates.insert(existing, at: 0)
        }

        var ok: [ShareEntry] = []
        var bad: [ShareEntry] = []
        for c in candidates {
            let err = await SMBStore.shared.probeShare(host: host, port: port, user: user, password: password, share: c)
            if let err { bad.append(ShareEntry(name: c, comment: err)) }
            else { ok.append(ShareEntry(name: c, comment: "")) }
        }
        if !ok.isEmpty {
            shares = ok
            if scanError == nil {
                scanError = "服务器没返回共享列表，下面是常见命名里能连通的"
            }
        }
        failedProbe = bad
        scanning = false
    }
}
