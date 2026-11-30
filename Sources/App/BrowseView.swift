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

struct ConflictCtx {
    var item: FileItem
    var target: String
    var move: Bool
    var dir: String
}

struct BrowseView: View {
    @EnvironmentObject var model: AppModel
    let serverID: UUID
    let path: String

    @State private var all: [FileItem] = []
    @State private var loading = false
    @State private var err: String?
    @State private var page = 1
    @State private var ascending = true
    @State private var funcOpen = true

    @State private var query = ""
    @State private var searching = false
    @State private var searchResults: [FileItem] = []
    @State private var searchOpen = false

    @State private var selectMode = false
    @State private var selected: Set<String> = []

    @State private var playTarget: PlayTarget?
    @State private var previewItem: FileItem?

    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var showRename = false
    @State private var renameText = ""
    @State private var renameMode: String = ""   // "remove" / "bracket"
    @State private var showDeleteConfirm = false

    @State private var pageSizeText = ""
    @State private var showUpload = false
    @State private var showPhotoPicker = false
    @State private var photoItem: PhotosPickerItem?

    @State private var conflict: ConflictCtx?
    @State private var decision: ConflictDecision?

    private var server: ServerConfig? { model.servers.first { $0.id == serverID } }
    private var pwd: String { server.map { model.password(for: $0) } ?? "" }
    private var pageSize: Int { model.pageSize }

    private var shownList: [FileItem] {
        searchOpen ? searchResults : all
    }

    private var totalPages: Int { max(1, Int(ceil(Double(shownList.count) / Double(max(1, pageSize)))) }

    private var pageItems: [FileItem] {
        guard !searchOpen else { return Array(searchResults.prefix(600)) }
        let start = (page - 1) * pageSize
        guard start < all.count else { return [] }
        return Array(all[start..<min(start + pageSize, all.count)])
    }

    private var cols: [GridItem] { Array(repeating: GridItem(.flexible(), spacing: 8), count: 3) }

    var body: some View {
        ZStack(alignment: .top) {
            FnColor.bg.ignoresSafeArea()

            if server == nil {
                Text("这个共享配置已不存在，请返回首页重新添加")
                    .font(.system(size: 15))
                    .foregroundStyle(FnColor.meta)
                    .padding(.top, 80)
            } else {
                VStack(spacing: 0) {
                    header
                    if funcOpen { funcBar }
                    content
                    if !model.clipboard.isEmpty { pasteBar }
                }
            }

            if let t = model.toastText {
                VStack { Spacer(); FnToast(text: t).padding(.bottom, 80) }.allowsHitTesting(false)
            }
            if searching {
                VStack { Spacer(); HStack { ProgressView(); Text("正在搜索…") }.padding(12).background(.ultraThinMaterial, in: Capsule()).padding(.bottom, 80) }
            }
        }
        .navigationBarHidden(true)
        .task { await load() }
        .sheet(item: $playTarget) { t in
            PlayerView(server: t.server, episodes: t.episodes, startIndex: t.start)
                .environmentObject(model)
        }
        .sheet(item: $previewItem) { item in
            ImagePreview(server: server!, item: item, password: pwd)
        }
        .sheet(isPresented: conflictBinding) { conflictSheet }
        .fileImporter(isPresented: $showUpload, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            Task { await handleImport(result) }
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { _, newValue in
            guard let newValue else { return }
            Task { await applyManualCover(newValue) }
        }
        .confirmationDialog("删除选中的 \(selected.count) 项？删除后不可恢复", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("删除", role: .destructive) { Task { await deleteSelected() } }
            Button("取消", role: .cancel) {}
        }
        .alert("新建文件夹", isPresented: $showNewFolder) {
            TextField("文件夹名称", text: $newFolderName)
            Button("取消", role: .cancel) {}
            Button("创建") { Task { await createFolder() } }
        }
        .alert(renameMode == "bracket" ? "添加 [ ]" : "去除文字", isPresented: $showRename) {
            TextField(renameMode == "bracket" ? "留空表示加在首尾" : "要去掉的文字", text: $renameText)
            Button("取消", role: .cancel) {}
            Button("确定") { Task { await doRename() } }
        }
    }

    // MARK: 顶部

    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(FnColor.blueLight)
                }
                .buttonStyle(.plain)
                FnSearchBar(text: $query, placeholder: "全局搜索...") {
                    Task { await runSearch() }
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)

            HStack(spacing: 6) {
                Text(pathText)
                    .font(.system(size: 15))
                    .foregroundStyle(FnColor.blueLight)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                Spacer(minLength: 4)
                if selectMode {
                    Text("已选 \(selected.count)")
                        .font(.system(size: 13))
                        .foregroundStyle(FnColor.meta)
                }
                Button {
                    withAnimation(.easeOut(duration: 0.16)) { funcOpen.toggle() }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 16))
                        .foregroundStyle(FnColor.grayText)
                        .frame(width: 34, height: 30)
                        .background(Color(hex: 0xEDEFF3), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
        }
        .background(FnColor.bg)
    }

    private var pathText: String {
        var t = "当前路径：/ 【所有共享磁盘/目录】"
        if let server { t += " / " + server.name }
        let rel = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !rel.isEmpty { t += " / " + rel.replacingOccurrences(of: "/", with: " / ") }
        if searchOpen { t += "  ·  搜索「\(query)」" }
        return t
    }

    // MARK: 功能栏

    private var funcBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                FnButton(title: "正序", style: ascending ? .blue : .white) { ascending = true; resort() }
                FnButton(title: "倒序", style: ascending ? .white : .blue) { ascending = false; resort() }
                FnButton(title: "提取封面", style: .blue) { model.toast("iOS 端暂不抽帧，可点「手动封面」上传") }
                pageSizeCell
                FnButton(title: "显示数量", style: .green) {
                    if let n = Int(pageSizeText), n > 0 { model.setPageSize(n); pageSizeText = String(model.pageSize) }
                }
                FnButton(title: "更新", style: .orange) { Task { await load() } }
            }
            HStack(spacing: 6) {
                FnButton(title: selectMode ? "取消选择" : "选择", style: selectMode ? .blue : .white) {
                    selectMode.toggle()
                    if !selectMode { selected.removeAll() }
                }
                FnButton(title: "全选", style: .white) {
                    selectMode = true
                    selected.formUnion(pageItems.map { $0.path })
                }
                FnButton(title: "全部删除", style: .white, disabled: selected.isEmpty) { showDeleteConfirm = true }
                FnButton(title: "去除", style: .white, disabled: selected.isEmpty) {
                    renameMode = "remove"; renameText = ""; showRename = true
                }
                FnButton(title: "添加[]", style: .white, disabled: selected.isEmpty) {
                    renameMode = "bracket"; renameText = ""; showRename = true
                }
                FnButton(title: "复制", style: .white, disabled: selected.isEmpty) { setClipboard(move: false) }
            }
            HStack(spacing: 6) {
                FnButton(title: "粘贴", style: .white, disabled: model.clipboard.isEmpty) {
                    Task { await runPaste(model.clipboard, to: path, move: false, from: model.clipboardDir) }
                }
                FnButton(title: "移动", style: .white, disabled: selected.isEmpty) { setClipboard(move: true) }
                FnButton(title: "移动确认", style: .white, disabled: model.clipboard.isEmpty || model.clipMode != .move) {
                    Task { await runPaste(model.clipboard, to: path, move: true, from: model.clipboardDir) }
                }
                FnButton(title: "备份图片", style: .white, disabled: selected.isEmpty) { Task { await backupImages() } }
                FnButton(title: "上传文件", style: .white) { showUpload = true }
                FnButton(title: "手动封面", style: .white) { showPhotoPicker = true }
            }
            HStack(spacing: 6) {
                FnButton(title: "新建文件夹", style: .white) { newFolderName = ""; showNewFolder = true }
                FnButton(title: "顶部", style: .white) { page = 1 }
                if searchOpen {
                    FnButton(title: "退出搜索", style: .gray) {
                        searchOpen = false; searchResults = []; query = ""
                    }
                }
            }
        }
        .padding(8)
        .background(Color(hex: 0xF1F3F7))
    }

    private var pageSizeCell: some View {
        HStack(spacing: 4) {
            TextField("300", text: $pageSizeText)
                .keyboardType(.numberPad)
                .font(.system(size: 14))
                .frame(width: 42, height: 36)
                .multilineTextAlignment(.center)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(FnColor.border, lineWidth: 1))
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: 内容

    @ViewBuilder
    private var content: some View {
        if loading && all.isEmpty {
            VStack(spacing: 10) { ProgressView(); Text("正在读取目录…").font(.system(size: 14)).foregroundStyle(FnColor.meta) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let err, all.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(FnColor.orange)
                Text(err).font(.system(size: 14)).foregroundStyle(FnColor.meta).multilineTextAlignment(.center).padding(.horizontal, 24)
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
            ScrollView {
                LazyVGrid(columns: cols, spacing: 10) {
                    ForEach(pageItems) { item in
                        card(item)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 10)

                if !searchOpen && totalPages > 1 {
                    HStack(spacing: 10) {
                        Button { page = max(1, page - 1) } label: {
                            Text("上一页").font(.system(size: 14)).padding(.horizontal, 14).padding(.vertical, 8)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 4))
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(FnColor.blueLight, lineWidth: 1))
                                .foregroundStyle(FnColor.blueLight)
                        }
                        .buttonStyle(.plain)
                        .disabled(page <= 1)
                        .opacity(page <= 1 ? 0.5 : 1)

                        Text("\(page) / \(totalPages)").font(.system(size: 14)).foregroundStyle(FnColor.meta)

                        Button { page = min(totalPages, page + 1) } label: {
                            Text("下一页").font(.system(size: 14)).padding(.horizontal, 14).padding(.vertical, 8)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 4))
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(FnColor.blueLight, lineWidth: 1))
                                .foregroundStyle(FnColor.blueLight)
                        }
                        .buttonStyle(.plain)
                        .disabled(page >= totalPages)
                        .opacity(page >= totalPages ? 0.5 : 1)
                    }
                    .padding(.vertical, 16)
                }
            }
            .refreshable { await load() }
        }
    }

    @ViewBuilder
    private func card(_ item: FileItem) -> some View {
        if item.isDirectory && !selectMode {
            NavigationLink(value: FolderRoute(serverID: serverID, path: item.path)) {
                cardBody(item)
            }
            .buttonStyle(.plain)
        } else {
            cardBody(item)
        }
    }

    private func cardBody(_ item: FileItem) -> some View {
        FnFileCard(item: item,
                   server: server!,
                   password: pwd,
                   selected: selected.contains(item.path),
                   selectMode: selectMode)
            .contentShape(Rectangle())
            .onTapGesture {
                if selectMode {
                    if selected.contains(item.path) { selected.remove(item.path) } else { selected.insert(item.path) }
                } else {
                    open(item)
                }
            }
            .onLongPressGesture(minimumDuration: 0.35) {
                if !selectMode {
                    selectMode = true
                    selected.insert(item.path)
                }
            }
    }

    private var pasteBar: some View {
        HStack(spacing: 8) {
            Text("待\(model.clipMode == .move ? "移动" : "粘贴") \(model.clipboard.count) 项")
                .font(.system(size: 13))
                .foregroundStyle(FnColor.ink)
            Spacer()
            FnButton(title: "粘贴到这里", style: .blue) {
                Task { await runPaste(model.clipboard, to: path, move: model.clipMode == .move, from: model.clipboardDir) }
            }
            .frame(width: 120)
            Button { model.clipboard = []; model.clipMode = .none } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12))
                    .foregroundStyle(FnColor.meta)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.white)
        .overlay(Rectangle().fill(Color(hex: 0xE6E9EF)).frame(height: 1), alignment: .top)
    }

    private var conflictSheet: some View {
        VStack(spacing: 0) {
            Text("同名文件已存在")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(FnColor.ink)
                .padding(.top, 18)
            Text(conflict?.item.name ?? "")
                .font(.system(size: 13))
                .foregroundStyle(FnColor.meta)
                .lineLimit(1)
                .padding(.top, 6)
                .padding(.horizontal, 20)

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

    // MARK: 数据

    private var conflictBinding: Binding<Bool> {
        Binding(get: { conflict != nil }, set: { if !$0 { conflict = nil } })
    }

    private func load() async {
        guard let server else { return }
        loading = true
        err = nil
        do {
            let list = try await SMBStore.shared.list(server: server, password: pwd, path: path)
            all = FnUtils.sorted(list)
            if page > totalPages { page = max(1, totalPages) }
            if pageSizeText.isEmpty { pageSizeText = String(pageSize) }
        } catch {
            err = error.localizedDescription
        }
        loading = false
    }

    private func resort() {
        let base = FnUtils.sorted(all)
        all = ascending ? base : Array(base.reversed())
    }

    private func open(_ item: FileItem) {
        if item.isVideo {
            let videos = shownList.filter { $0.isVideo }
            let idx = videos.firstIndex(where: { $0.path == item.path }) ?? 0
            playTarget = PlayTarget(server: server!, episodes: videos, start: idx)
        } else if item.isImage {
            previewItem = item
        }
    }

    private func setClipboard(move: Bool) {
        let items = all.filter { selected.contains($0.path) }
        guard !items.isEmpty else { return }
        model.clipboard = items
        model.clipMode = move ? .move : .copy
        model.clipboardDir = path
        model.toast("已\(move ? "移动" : "复制") \(items.count) 项，去目标目录点「粘贴」")
    }

    private func runSearch() async {
        guard let server else { return }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searching = true
        searchOpen = true
        searchResults = []
        var queue: [(String, Int)] = [(path, 0)]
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

    private func createFolder() async {
        guard let server else { return }
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            try await SMBStore.shared.createFolder(server: server, password: pwd, path: FnUtils.join(path, name))
            await load()
        } catch { model.lastError = error.localizedDescription }
    }

    private func deleteSelected() async {
        guard let server else { return }
        var failed = 0
        for p in selected {
            do { try await SMBStore.shared.remove(server: server, password: pwd, path: p) }
            catch { failed += 1 }
        }
        model.toast(failed == 0 ? "已删除 \(selected.count) 项" : "有 \(failed) 项删除失败")
        selected.removeAll()
        selectMode = false
        await load()
    }

    private func doRename() async {
        guard let server else { return }
        let targets = all.filter { selected.contains($0.path) }
        guard !targets.isEmpty else { return }
        let text = renameText
        var ok = 0
        for it in targets {
            let newName: String
            if renameMode == "bracket" {
                let ext = (it.name as NSString).pathExtension
                let base = ext.isEmpty ? it.name : String(it.name.dropLast(ext.count + 1))
                newName = "[" + base + "]" + (ext.isEmpty ? "" : "." + ext)
            } else {
                guard !text.isEmpty else { continue }
                newName = it.name.replacingOccurrences(of: text, with: "")
                if newName.isEmpty || newName == it.name { continue }
            }
            let to = FnUtils.join(path, newName)
            do { try await SMBStore.shared.rename(server: server, password: pwd, from: it.path, to: to); ok += 1 }
            catch { model.lastError = error.localizedDescription }
        }
        model.toast("已重命名 \(ok) 项")
        selected.removeAll()
        selectMode = false
        await load()
    }

    private func backupImages() async {
        guard let server else { return }
        let imgs = all.filter { selected.contains($0.path) && $0.isImage }
        guard !imgs.isEmpty else { model.toast("请先选中图片文件"); return }
        let root = "/cover_backup"
        if (try? await SMBStore.shared.createFolder(server: server, password: pwd, path: root)) == nil {
            // 已存在时忽略
        }
        let rel = path == "/" ? "" : path
        let dest = FnUtils.join(root, rel.isEmpty ? "" : rel)
        if !dest.isEmpty, (await SMBStore.shared.exists(server: server, password: pwd, path: dest)) == false {
            _ = try? await SMBStore.shared.createFolder(server: server, password: pwd, path: dest)
        }
        var ok = 0
        for img in imgs {
            let to = FnUtils.join(dest, img.name)
            do { try await SMBStore.shared.copy(server: server, password: pwd, from: img.path, to: to); ok += 1 }
            catch { }
        }
        model.toast("已备份 \(ok) 张图片到 \(dest)")
    }

    private func handleImport(_ result: Result<[URL], Error>) async {
        guard let server else { return }
        guard case .success(let urls) = result else { model.toast("选择文件失败"); return }
        var ok = 0
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { continue }
            if data.count > 400 * 1024 * 1024 {
                model.toast("\(url.lastPathComponent) 超过 400MB，暂不支持")
                continue
            }
            do {
                try await SMBStore.shared.write(server: server, password: pwd, data: data,
                                                to: FnUtils.join(path, url.lastPathComponent))
                ok += 1
            } catch { model.lastError = error.localizedDescription }
        }
        model.toast("已上传 \(ok) 个文件")
        await load()
    }

    private func applyManualCover(_ item: PhotosPickerItem) async {
        guard let server else { return }
        guard let data = try? await item.loadTransferable(type: Data.self),
              var img = UIImage(data: data) else { model.toast("读取图片失败"); return }
        // 压到 1200 宽，减小体积
        let maxW: CGFloat = 1200
        if img.size.width > maxW {
            let scale = maxW / img.size.width
            let size = CGSize(width: maxW, height: img.size.height * scale)
            img = img.resized(to: size)
        }
        guard let jpeg = img.jpegData(compressionQuality: 0.85) else { return }
        let folder = all.first { selected.contains($0.path) && $0.isDirectory }?.path ?? path
        do {
            try await SMBStore.shared.write(server: server, password: pwd, data: jpeg, to: FnUtils.join(folder, "封面.jpg"))
            ImageCache.shared.store(img, for: FnUtils.join(folder, "封面.jpg"))
            model.toast("封面已更新")
            await load()
        } catch { model.lastError = error.localizedDescription }
    }

    // MARK: 粘贴 / 移动（带同名冲突）

    private func runPaste(_ items: [FileItem], to dir: String, move: Bool, from: String) async {
        guard let server else { return }
        guard !items.isEmpty else { return }
        var done = 0
        var skipped = 0
        var rest = items
        if dir == from && !move {
            model.toast("已在当前目录")
            return
        }
        while let it = rest.first {
            rest.removeFirst()
            var target = FnUtils.join(dir, it.name)
            if target == it.path { skipped += 1; continue }

            if await SMBStore.shared.exists(server: server, password: pwd, path: target) {
                conflict = ConflictCtx(item: it, target: target, move: move, dir: dir)
                decision = nil
                while decision == nil {
                    try? await Task.sleep(nanoseconds: 60_000_000)
                }
                guard let d = decision else { continue }
                decision = nil
                conflict = nil
                switch d {
                case .skip:
                    skipped += 1
                    continue
                case .overwrite:
                    try? await SMBStore.shared.remove(server: server, password: pwd, path: target)
                case .keepBoth:
                    target = uniqueName(target)
                }
            }

            do {
                if move {
                    try await SMBStore.shared.move(server: server, password: pwd, from: it.path, to: target)
                } else {
                    try await SMBStore.shared.copy(server: server, password: pwd, from: it.path, to: target)
                }
                done += 1
            } catch {
                model.lastError = error.localizedDescription
                skipped += 1
            }
        }
        model.toast(move ? "已移动 \(done) 项" : "已粘贴 \(done) 项\(skipped > 0 ? "，跳过 \(skipped)" : "")")
        model.clipboard = []
        model.clipMode = .none
        await load()
    }

    private func uniqueName(_ target: String) -> String {
        let dir = FnUtils.parentPath(target)
        let name = FnUtils.fileName(target)
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        var i = 2
        var candidate = FnUtils.join(dir, "\(base) (\(i))" + (ext.isEmpty ? "" : "." + ext))
        print("unique candidate", candidate)
        return candidate
    }

    private func resolve(_ d: ConflictDecision) {
        decision = d
    }
}

// MARK: - 图片预览

struct ImagePreview: View {
    @Environment(\.dismiss) private var dismiss
    let server: ServerConfig
    let item: FileItem
    let password: String
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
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
                    Text(item.name).font(.system(size: 14)).foregroundStyle(.white.opacity(0.9)).lineLimit(1)
                    Spacer()
                    Color.clear.frame(width: 42, height: 42)
                }
                .padding(.top, 8)
                Spacer()
            }
        }
        .statusBarHidden()
        .task {
            ImageCache.shared.loadImage(server: server, password: password, path: item.path, key: item.path) { img in
                image = img
            }
        }
    }
}

extension Notification.Name {
    static let fnPop = Notification.Name("fn.pop")
}

extension UIImage {
    func resized(to size: CGSize) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }
}
