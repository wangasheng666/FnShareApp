import UIKit
import SwiftUI

// MARK: - 颜色（严格照网页版取色）

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255.0,
                  green: Double((hex >> 8) & 0xFF) / 255.0,
                  blue: Double(hex & 0xFF) / 255.0,
                  opacity: 1)
    }
}

enum FnColor {
    static let bg = Color(hex: 0xF8F9FA)
    static let card = Color.white
    static let blue = Color(hex: 0x2F7EF7)
    static let blueLight = Color(hex: 0x3498DB)
    static let orange = Color(hex: 0xF39C12)
    static let orangeBg = Color(hex: 0xFEF5E7)
    static let green = Color(hex: 0x219653)
    static let red = Color(hex: 0xE5484D)
    static let videoRed = Color(hex: 0xE74C3C)
    static let ink = Color(hex: 0x2C3E50)
    static let meta = Color(hex: 0x7F8C8D)
    static let border = Color(hex: 0xA1A1A1)
    static let softBg = Color(hex: 0xEBEBEB)
    static let grayText = Color(hex: 0x646464)
    static let barBg = Color(hex: 0xF1F3F7)
    static let coverGray = Color(hex: 0xEEF1F6)
}

// MARK: - 功能按钮（网页：白底蓝框 / 实心，圆角 8，高 38）

struct FnButton: View {
    enum Style { case blue, white, green, orange, gray, red }
    let title: String
    var style: Style = .white
    var disabled: Bool = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .regular))
                .lineLimit(1)
                .minimumScaleFactor(0.55)
                .frame(maxWidth: .infinity, minHeight: 36)
                .foregroundStyle(fg)
                .background(bg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(stroke, lineWidth: strokeWidth)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }

    private var fg: Color {
        switch style {
        case .blue, .green, .orange, .red: return .white
        case .white: return FnColor.blueLight
        case .gray: return FnColor.grayText
        }
    }

    private var bg: Color {
        switch style {
        case .blue: return FnColor.blueLight
        case .green: return FnColor.green
        case .orange: return FnColor.orange
        case .red: return FnColor.red
        case .white: return .white
        case .gray: return FnColor.softBg
        }
    }

    private var stroke: Color {
        switch style {
        case .gray: return .clear
        case .white: return FnColor.blueLight
        default: return .clear
        }
    }

    private var strokeWidth: CGFloat { style == .white ? 1 : 0 }
}

// MARK: - 顶部搜索条（输入框 + 蓝色「搜索」拼成一整条）

struct FnSearchBar: View {
    @Binding var text: String
    var placeholder: String = "全局搜索..."
    var onSubmit: () -> Void

    /// 网页版实测：输入框 183×31（圆角 11、1px #A1A1A1 边框），蓝色「搜索」60×31，
    /// 只有右端 10px 圆角，两者紧贴成一整条，整条靠右贴边 7px。
    var body: some View {
        HStack(spacing: 0) {
            TextField(placeholder, text: $text)
                .font(.system(size: 14))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit(onSubmit)
                .padding(.leading, 15)
                .padding(.trailing, 6)
                .frame(width: 183, height: 31)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(FnColor.border, lineWidth: 1)
                )

            Button(action: onSubmit) {
                Text("搜索")
                    .font(.system(size: 15))
                    .foregroundStyle(.white)
                    .frame(width: 60, height: 31)
                    .background(FnColor.blueLight)
                    .clipShape(
                        .rect(topLeadingRadius: 0, bottomLeadingRadius: 0,
                              bottomTrailingRadius: 10, topTrailingRadius: 10)
                    )
            }
            .buttonStyle(.plain)
            .offset(x: -1)
            .zIndex(1)
        }
    }
}

// MARK: - 「…」下拉按钮（网页：浅灰 13px 圆角，20px 加粗点，底部留 7px 把点抬起来）

struct FnMoreChip: View {
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("...")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(FnColor.grayText)
                .frame(width: 52, height: 24)
                .padding(.bottom, 7)
                .background(FnColor.softBg, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 路径面包屑（可横向滑动、每一段可点）

struct FnCrumbSeg: Identifiable {
    let id = UUID()
    let title: String
    /// nil = 当前目录（不可点，深色）
    let path: String?
}

struct FnBreadcrumb: View {
    let segs: [FnCrumbSeg]
    var maxWidth: CGFloat = 220
    var onTap: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(segs) { s in
                    if let p = s.path {
                        Button { onTap(p) } label: {
                            Text(s.title)
                                .font(.system(size: 14))
                                .foregroundStyle(FnColor.blueLight)
                                .fixedSize()
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text(s.title)
                            .font(.system(size: 14))
                            .foregroundStyle(FnColor.ink)
                            .fixedSize()
                    }
                }
            }
        }
        .frame(maxWidth: maxWidth, alignment: .leading)
    }
}

// MARK: - 浮层提示

struct FnToast: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 14))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.black.opacity(0.86), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(radius: 8)
    }
}

// MARK: - 卡片

struct FnFileCard: View {
    let item: FileItem
    let server: ServerConfig
    let password: String
    var selected: Bool = false
    var selectMode: Bool = false
    var actionsOpen: Bool = false
    var onTitleTap: () -> Void = {}
    var onDelete: () -> Void = {}
    var onRename: () -> Void = {}

    @State private var cover: UIImage?
    @State private var loaded = false

    /// 网页版实测（截图按 3 倍像素反算）：卡片高 195、封面高 145、边框 1px。
    private var coverHeight: CGFloat { 145 }
    private var cardHeight: CGFloat { 195 }

    private var borderColor: Color {
        if selected { return FnColor.blue }
        if item.isDirectory { return FnColor.orange }
        if item.isVideo { return FnColor.videoRed }
        return FnColor.blueLight
    }

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                coverArea
                    .frame(maxWidth: .infinity)
                    .frame(height: coverHeight)
                    .clipped()

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name)
                        .font(.system(size: item.isVideo ? 13 : 14, weight: .medium))
                        .foregroundStyle(FnColor.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(metaText)
                        .font(.system(size: 10))
                        .foregroundStyle(FnColor.meta)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 6)
                .padding(.trailing, 6)
                .padding(.top, 4)
                .contentShape(Rectangle())
                .onTapGesture { onTitleTap() }

                Spacer(minLength: 0)
            }

            if selectMode {
                selectionDot
                    .padding(6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }

            // 网页：点文字栏后，封面下沿上方浮出两个 36px 黑色半透明圆钮（左右各 8px）
            if actionsOpen {
                HStack(spacing: 0) {
                    roundButton("trash.fill", action: onDelete)
                    Spacer(minLength: 0)
                    roundButton("pencil", action: onRename)
                }
                .padding(.horizontal, 8)
                .offset(y: coverHeight - 49)
            }
        }
        .frame(height: cardHeight)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(borderColor, lineWidth: selected ? 2 : 1)
        )
        .shadow(color: .black.opacity(selected ? 0.26 : 0.08),
                radius: selected ? 10 : 3,
                x: 0, y: selected ? 8 : 3)
        .scaleEffect(selected ? 0.935 : 1)
        .animation(.easeOut(duration: 0.15), value: selected)
        .task(id: item.path) { await loadCover() }
    }

    private func roundButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(Color.black.opacity(0.70), in: Circle())
                .overlay(Circle().stroke(Color.white, lineWidth: 1))
                .shadow(color: .black.opacity(0.30), radius: 2, y: 2)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var coverArea: some View {
        ZStack {
            (item.isDirectory ? FnColor.orangeBg : FnColor.coverGray)
            if let cover {
                Image(uiImage: cover)
                    .resizable()
                    .scaledToFill()
                    .clipped()
            } else if item.isDirectory {
                Image(systemName: "folder.fill")
                    .font(.system(size: 46))
                    .foregroundStyle(FnColor.orange)
            } else if item.isVideo && loaded {
                Image(systemName: "play.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(Color(hex: 0xC6CCD8))
            }
        }
    }

    private var selectionDot: some View {
        ZStack {
            Circle()
                .fill(selected ? FnColor.blue : Color(hex: 0xD9DEE8))
                .frame(width: 24, height: 24)
                .overlay(Circle().stroke(Color.white.opacity(0.9), lineWidth: 1))
            if selected {
                Image(systemName: "checkmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
    }

    private var metaText: String {
        let date = item.modified.map { fmt($0) } ?? ""
        if item.isDirectory {
            return date.isEmpty ? "文件夹" : "文件夹 \(date)"
        }
        let size = item.sizeText
        return date.isEmpty ? size : "\(size) \(date)"
    }

    private func fmt(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    private func loadCover() async {
        let key = "cover:" + server.share + ":" + item.path
        if let hit = ImageCache.shared.image(for: key) { cover = hit; loaded = true; return }
        let img: UIImage?
        if item.isDirectory {
            img = await CoverStore.shared.folderCover(server: server, password: password,
                                                      folderPath: item.path, nameKey: key)
        } else if item.isVideo {
            img = await CoverStore.shared.videoCover(server: server, password: password,
                                                     videoPath: item.path, nameKey: key)
        } else if item.isImage {
            img = await CoverStore.shared.imageCover(server: server, password: password,
                                                     imagePath: item.path, nameKey: key)
        } else {
            img = nil
        }
        cover = img
        loaded = true
    }
}

// MARK: - 下拉功能菜单（18 个按钮，等间距、互不遮挡）

struct FnMenuItem {
    let title: String
    let style: FnButton.Style
    let disabled: Bool
    let action: () -> Void
}

struct FnMenuPanel: View {
    let items: [FnMenuItem]
    private let cols = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]

    var body: some View {
        LazyVGrid(columns: cols, spacing: 8) {
            ForEach(Array(items.enumerated()), id: \.offset) { pair in
                FnButton(title: pair.element.title, style: pair.element.style,
                         disabled: pair.element.disabled, action: pair.element.action)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .background(FnColor.barBg)
        .overlay(Rectangle().fill(Color(hex: 0xE4E8EF)).frame(height: 1), alignment: .bottom)
    }
}

// MARK: - 右侧悬浮导航（顶部 / 后退 / 前进 / 首页）

struct FnSideButtons: View {
    var canBack: Bool
    var canForward: Bool
    var onTop: () -> Void
    var onBack: () -> Void
    var onForward: () -> Void
    var onHome: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            side("arrow.up.to.line", enabled: true, action: onTop)
            side("chevron.left", enabled: canBack, action: onBack)
            side("chevron.right", enabled: canForward, action: onForward)
            side("house", enabled: true, action: onHome)
        }
        .padding(8)
        .background(Color.white.opacity(0.9), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(hex: 0xE4E8EF), lineWidth: 1))
        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
    }

    private func side(_ name: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(enabled ? FnColor.blueLight : Color(hex: 0xB9C0CC))
                .frame(width: 34, height: 34)
                .background(FnColor.bg, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}
