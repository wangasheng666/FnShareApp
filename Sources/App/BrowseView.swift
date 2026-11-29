import SwiftUI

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

struct BrowseView: View {
    @EnvironmentObject var model: AppModel
    let server: ServerConfig
    let path: String

    @State private var all: [FileItem] = []
    @State private var loading = false
    @State private var err: String?
    @State private var page = 1
    @State private var playTarget: PlayTarget?
    @State private var previewItem: FileItem?
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""

    private var pageSize: Int { model.pageSize }
    private var totalPages: Int { max(1, Int(ceil(Double(all.count) / Double(max(1, pageSize))))) }
    private var pageItems: [FileItem] {
        let start = (page - 1) * pageSize
        guard start < all.count else { return [] }
        return Array(all[start..<min(start + pageSize, all.count)])
    }

    var body: some View {
        Group {
            if loading && all.isEmpty {
                ProgressView("正在读取目录…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err, all.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(err).font(.footnote).multilineTextAlignment(.center).padding(.horizontal, 24)
                    Button("重试") { Task { await load() } }.buttonStyle(.borderedProminent)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if all.isEmpty {
                ContentUnavailableView("空文件夹", systemImage: "folder", description: Text("这个目录里没有文件"))
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 148), spacing: 12)], spacing: 12) {
                        ForEach(pageItems) { item in
                            card(for: item)
                        }
                    }
                    .padding(12)

                    if totalPages > 1 {
                        HStack(spacing: 14) {
                            Button { page = max(1, page - 1) } label: { Image(systemName: "chevron.left") }
                                .disabled(page <= 1)
                            Text("\(page) / \(totalPages)").font(.footnote).foregroundStyle(.secondary)
                            Button { page = min(totalPages, page + 1) } label: { Image(systemName: "chevron.right") }
                                .disabled(page >= totalPages)
                        }
                        .padding(.vertical, 16)
                    }
                }
                .refreshable { await load() }
            }
        }
        .navigationTitle(titleText)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { Task { await load() } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    Button { newFolderName = ""; showNewFolderAlert = true } label: { Label("新建文件夹", systemImage: "folder.badge.plus") }
                    Button { model.setPageSize(pageSize == 30 ? 60 : 30) } label: {
                        Label("每页 \(pageSize == 30 ? 60 : 30) 个", systemImage: "square.grid.2x2")
                    }
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .task { await load() }
        .sheet(item: $playTarget) { target in
            PlayerView(server: target.server, episodes: target.episodes, startIndex: target.start)
                .environmentObject(model)
        }
        .sheet(item: $previewItem) { item in
            ImagePreview(server: server, item: item, password: model.password(for: server))
        }
        .alert("新建文件夹", isPresented: $showNewFolderAlert) {
            TextField("文件夹名称", text: $newFolderName)
            Button("取消", role: .cancel) {}
            Button("创建") { Task { await createFolder() } }
        }
    }

    private var titleText: String {
        if path == "/" || path.isEmpty { return server.name }
        return FnUtils.fileName(path)
    }

    @ViewBuilder
    private func card(for item: FileItem) -> some View {
        if item.isDirectory {
            NavigationLink(value: FolderRoute(serverID: server.id, path: item.path)) {
                FileCard(item: item, server: server, password: model.password(for: server))
            }
            .buttonStyle(.plain)
        } else {
            Button {
                open(item)
            } label: {
                FileCard(item: item, server: server, password: model.password(for: server))
            }
            .buttonStyle(.plain)
        }
    }

    private func open(_ item: FileItem) {
        if item.isVideo {
            let videos = all.filter { $0.isVideo }
            let idx = videos.firstIndex(where: { $0.path == item.path }) ?? 0
            playTarget = PlayTarget(server: server, episodes: videos, start: idx)
        } else if item.isImage {
            previewItem = item
        }
    }

    private func load() async {
        loading = true
        err = nil
        do {
            let list = try await model.list(server, path: path)
            all = list
            if page > totalPages { page = totalPages }
        } catch {
            err = error.localizedDescription
        }
        loading = false
    }

    private func createFolder() async {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let target = FnUtils.join(path, name)
        do {
            try await SMBStore.shared.createFolder(server: server, password: model.password(for: server), path: target)
            await load()
        } catch {
            err = error.localizedDescription
        }
    }
}

// MARK: - 卡片

struct FileCard: View {
    let item: FileItem
    let server: ServerConfig
    let password: String
    @State private var cover: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(placeholderGradient)
                if let cover {
                    Image(uiImage: cover)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: glyph)
                        .font(.system(size: 34, weight: .regular))
                        .foregroundStyle(.white.opacity(0.85))
                }
                if item.isVideo {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.white.opacity(0.92))
                        .shadow(radius: 3)
                }
            }
            .frame(height: 96)
            .clipped()

            Text(item.name)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .task { await loadCoverIfNeeded() }
    }

    private var glyph: String {
        if item.isDirectory { return "folder.fill" }
        if item.isVideo { return "film" }
        if item.isImage { return "photo" }
        return "doc.fill"
    }

    private var subtitle: String {
        item.isDirectory ? "文件夹" : item.sizeText
    }

    private var placeholderGradient: LinearGradient {
        if item.isDirectory {
            return LinearGradient(colors: [Color(red: 0.34, green: 0.42, blue: 0.62), Color(red: 0.24, green: 0.30, blue: 0.48)], startPoint: .top, endPoint: .bottom)
        }
        if item.isVideo {
            return LinearGradient(colors: [Color(red: 0.20, green: 0.20, blue: 0.24), Color(red: 0.10, green: 0.10, blue: 0.13)], startPoint: .top, endPoint: .bottom)
        }
        return LinearGradient(colors: [Color(red: 0.28, green: 0.28, blue: 0.30), Color(red: 0.16, green: 0.16, blue: 0.18)], startPoint: .top, endPoint: .bottom)
    }

    private func loadCoverIfNeeded() async {
        guard cover == nil else { return }
        if item.isImage {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                ImageCache.shared.loadImage(server: server, password: password, path: item.path, key: item.path) { img in
                    cover = img
                    c.resume()
                }
            }
            return
        }
        guard item.isDirectory else { return }
        // 文件夹封面：依次试 封面.* / poster.*，命中即用
        let candidates = ["封面.jpg", "封面.png", "poster.jpg", "poster.png", "folder.jpg", "folder.png", "cover.jpg", "cover.png"]
        let key = item.path + "/@cover"
        if let hit = ImageCache.shared.image(for: key) { cover = hit; return }
        for name in candidates {
            let p = FnUtils.join(item.path, name)
            let img: UIImage? = await withCheckedContinuation { (c: CheckedContinuation<UIImage?, Never>) in
                ImageCache.shared.loadImage(server: server, password: password, path: p, key: p) { c.resume(returning: $0) }
            }
            if let img { cover = img; ImageCache.shared.store(img, for: key); return }
        }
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
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    ProgressView().tint(.white)
                }
            }
            .navigationTitle(item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("关闭") { dismiss() } }
            }
            .task {
                ImageCache.shared.loadImage(server: server, password: password, path: item.path, key: item.path) { img in
                    image = img
                }
            }
        }
    }
}
