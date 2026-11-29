import SwiftUI

struct HomeView: View {
    @EnvironmentObject var model: AppModel
    @State private var editing: ServerConfig?
    @State private var showAdd = false
    @State private var busyID: UUID?
    @State private var navPath = NavigationPath()

    var body: some View {
        NavigationStack(path: $navPath) {
            Group {
                if model.servers.isEmpty {
                    emptyState
                } else {
                    List {
                        ForEach(model.servers) { server in
                            Button {
                                busyID = server.id
                                Task { await probe(server) }
                            } label: {
                                serverRow(server)
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    model.remove(server)
                                } label: { Label("删除", systemImage: "trash") }
                                Button {
                                    editing = server
                                } label: { Label("编辑", systemImage: "pencil") }
                                .tint(.blue)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("飞牛共享")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showAdd = true } label: { Image(systemName: "plus") }
                }
            }
            .navigationDestination(for: FolderRoute.self) { route in
                if let server = model.servers.first(where: { $0.id == route.serverID }) {
                    BrowseView(server: server, path: route.path)
                } else {
                    ContentUnavailableView("服务器已删除", systemImage: "server.rack")
                }
            }
            .sheet(isPresented: $showAdd) {
                ServerEditView(server: nil)
                    .environmentObject(model)
            }
            .sheet(item: $editing) { server in
                ServerEditView(server: server)
                    .environmentObject(model)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            Image(systemName: "externaldrive.connected.to.line.below")
                .font(.system(size: 54))
                .foregroundStyle(.secondary)
            Text("还没有 SMB 服务器").font(.headline)
            Text("先添加你的飞牛 NAS 地址，才能看到共享文件夹。\n地址：192.168.31.162，账号：wang，共享名见 NAS 的 SMB 设置。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            Button {
                showAdd = true
            } label: {
                Label("添加 SMB 服务器", systemImage: "plus.circle.fill")
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func serverRow(_ server: ServerConfig) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "externaldrive.fill")
                .font(.system(size: 24))
                .frame(width: 52, height: 52)
                .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(server.name).font(.system(size: 15, weight: .semibold))
                Text(server.displaySubtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                Text(server.user.isEmpty ? "匿名访问" : "账号 \(server.user)")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            if busyID == server.id {
                ProgressView()
            } else {
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
    }

    private func probe(_ server: ServerConfig) async {
        defer { busyID = nil }
        do {
            _ = try await model.list(server, path: server.remotePath)
            navPath.append(FolderRoute(serverID: server.id, path: server.remotePath))
        } catch {
            model.lastError = error.localizedDescription
        }
    }
}

// MARK: - 添加 / 编辑服务器

struct ServerEditView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let server: ServerConfig?

    @State private var name = ""
    @State private var host = ""
    @State private var port = "445"
    @State private var share = ""
    @State private var user = ""
    @State private var password = ""
    @State private var remotePath = "/"
    @State private var testing = false
    @State private var testResult: String?
    @State private var testOK = false

    var body: some View {
        NavigationStack {
            Form {
                Section("备注名") {
                    TextField("例如：硬盘隐私1", text: $name)
                }
                Section("SMB 地址") {
                    TextField("服务器地址（192.168.31.162）", text: $host)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("端口（默认 445）", text: $port).keyboardType(.numberPad)
                    TextField("共享名（外接存储-st3000dm001-1er166）", text: $share)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("起始目录（默认 /）", text: $remotePath)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("账号") {
                    TextField("用户名（wang）", text: $user)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("密码（可留空=匿名，保存在钥匙串）", text: $password)
                }
                Section {
                    Button {
                        Task { await test() }
                    } label: {
                        HStack {
                            Text("测试连接")
                            Spacer()
                            if testing { ProgressView() }
                        }
                    }
                    if let testResult {
                        Text(testResult).font(.footnote)
                            .foregroundStyle(testOK ? .green : .red)
                    }
                }
            }
            .navigationTitle(server == nil ? "添加 SMB 服务器" : "编辑服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") { save() }.bold()
                }
            }
            .onAppear(perform: fill)
        }
    }

    private func fill() {
        guard let s = server else {
            if host.isEmpty { host = "192.168.31.162" }
            if user.isEmpty { user = "wang" }
            return
        }
        name = s.name
        host = s.host
        port = String(s.port)
        share = s.share
        user = s.user
        remotePath = s.remotePath
        password = model.password(for: s)
    }

    private func build() -> ServerConfig {
        var s = server ?? ServerConfig(name: "", host: "", share: "")
        s.name = name.isEmpty ? (share.isEmpty ? host : share) : name
        s.host = host.trimmingCharacters(in: .whitespaces)
        s.port = Int(port) ?? 445
        s.share = share.trimmingCharacters(in: .whitespaces)
        s.user = user.trimmingCharacters(in: .whitespaces)
        s.remotePath = remotePath.isEmpty ? "/" : (remotePath.hasPrefix("/") ? remotePath : "/" + remotePath)
        return s
    }

    private func test() async {
        testing = true
        testResult = nil
        let cfg = build()
        do {
            let items = try await SMBStore.shared.list(server: cfg, password: password, path: cfg.remotePath)
            testOK = true
            testResult = "连接成功，读到 \(items.count) 个条目"
        } catch {
            testOK = false
            testResult = "连接失败：\(error.localizedDescription)"
        }
        testing = false
    }

    private func save() {
        let cfg = build()
        guard !cfg.host.isEmpty, !cfg.share.isEmpty else {
            testOK = false
            testResult = "地址和共享名不能为空"
            return
        }
        model.upsert(cfg, password: password)
        dismiss()
    }
}
