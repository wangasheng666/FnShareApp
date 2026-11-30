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
    static let ink = Color(hex: 0x2C3E50)
    static let meta = Color(hex: 0x7F8C8D)
    static let border = Color(hex: 0xA1A1A1)
    static let softBg = Color(hex: 0xEBEBEB)
    static let grayText = Color(hex: 0x646464)
}

// MARK: - 功能栏按钮（网页：白底蓝框 或 实心着色，圆角 8，高约 38）

struct FnButton: View {
    enum Style { case blue, white, green, orange, gray, red }
    let title: String
    var style: Style = .white
    var disabled: Bool = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .regular))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity, minHeight: 38)
                .foregroundStyle(fg)
                .background(bg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(stroke, lineWidth: strokeWidth)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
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

// MARK: - 顶部搜索条（输入框 + 蓝色「搜索」拼接成一整条）

struct FnSearchBar: View {
    @Binding var text: String
    var placeholder: String = "全局搜索..."
    var onSubmit: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            TextField(placeholder, text: $text)
                .font(.system(size: 15))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit(onSubmit)
                .padding(.leading, 12)
                .padding(.trailing, 8)
                .frame(height: 36)
                .background(Color.white)
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(FnColor.border, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))

            Button(action: onSubmit) {
                Text("搜索")
                    .font(.system(size: 16))
                    .foregroundStyle(.white)
                    .frame(width: 64, height: 36)
                    .background(FnColor.blueLight)
                    .clipShape(
                        .rect(topLeadingRadius: 0, bottomLeadingRadius: 0,
                              bottomTrailingRadius: 10, topTrailingRadius: 10)
                    )
            }
            .buttonStyle(.plain)
            .offset(x: -1)
        }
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

// MARK: - 目录 / 共享卡片（白底、2px 彩色边框、封面顶部圆角）

struct FnFileCard: View {
    let item: FileItem
    let server: ServerConfig
    let password: String
    var selected: Bool = false
    var selectMode: Bool = false
    var coverRatio: CGFloat = 0.62

    @State private var cover: UIImage?

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                ZStack {
                    coverArea(width: geo.size.width, height: geo.size.height)
                    if selectMode {
                        selectionDot
                            .position(x: 18, y: 18)
                    }
                    if item.isFolderCover == false, item.isVideo, cover == nil {
                        Image(systemName: "play.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(Color(hex: 0xC6CCD8))
                    }
                }
            }
            .frame(height: 108)
            .clipped()

            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(FnColor.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(metaText)
                    .font(.system(size: 12))
                    .foregroundStyle(FnColor.meta)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 8)
            .background(Color.white)
        }
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(borderColor, lineWidth: selected ? 3 : 2)
        )
        .task { await loadCoverIfNeeded() }
    }

    @ViewBuilder
    private func coverArea(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            (item.isDirectory ? FnColor.orangeBg : Color(hex: 0xEEF1F6))
            if let cover {
                Image(uiImage: cover)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipped()
            } else if item.isDirectory {
                Image(systemName: "folder.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(FnColor.orange)
            }
        }
    }

    private var selectionDot: some View {
        ZStack {
            Circle()
                .fill(selected ? FnColor.green : Color(hex: 0xD9DEE8))
                .frame(width: 26, height: 26)
            if selected {
                Image(systemName: "checkmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
    }

    private var borderColor: Color {
        if selected { return FnColor.blue }
        return item.isDirectory ? FnColor.orange : FnColor.blueLight
    }

    private var metaText: String {
        let date = item.modified.map { fmt($0) } ?? ""
        if item.isDirectory {
            return date.isEmpty ? "文件夹" : "文件夹  \(date)"
        }
        let size = item.sizeText
        return date.isEmpty ? size : "\(size)  \(date)"
    }

    private func fmt(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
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
        let key = item.path + "/@cover"
        if let hit = ImageCache.shared.image(for: key) { cover = hit; return }
        for name in Models.coverCandidates {
            let p = FnUtils.join(item.path, name)
            let img: UIImage? = await withCheckedContinuation { (c: CheckedContinuation<UIImage?, Never>) in
                ImageCache.shared.loadImage(server: server, password: password, path: p, key: p) { c.resume(returning: $0) }
            }
            if let img {
                cover = img
                ImageCache.shared.store(img, for: key)
                return
            }
        }
    }
}
