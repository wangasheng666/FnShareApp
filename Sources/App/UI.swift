import UIKit
import SwiftUI

// MARK: - 备份图片进度浮窗（挂在根视图，任何页面都看得到，不挡操作）

struct FnBackupBanner: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(FnColor.blueLight)
                Text(model.backupLabel)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(FnColor.ink)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if model.backupRunning {
                    Text("后台进行中")
                        .font(.system(size: 10))
                        .foregroundStyle(FnColor.meta)
                }
            }
            ProgressView(value: min(1, max(0, model.backupValue)))
                .progressViewStyle(.linear)
                .tint(FnColor.blueLight)

            // 当前这一张图自己的进度条：下完一张立刻跳到下一张，条子重新从 0 走
            if model.backupRunning && !model.backupFileName.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Image(systemName: "photo")
                            .font(.system(size: 9))
                            .foregroundStyle(FnColor.orange)
                        Text(model.backupFileName)
                            .font(.system(size: 10))
                            .foregroundStyle(FnColor.meta)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("\(Int(min(1, max(0, model.backupFileValue)) * 100))%")
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(FnColor.meta)
                    }
                    ProgressView(value: min(1, max(0, model.backupFileValue)))
                        .progressViewStyle(.linear)
                        .tint(FnColor.orange)
                        .scaleEffect(x: 1, y: 0.6, anchor: .center)
                }
                .transition(.opacity)
            }
            HStack {
                Text(model.backupDetail.isEmpty ? " " : model.backupDetail)
                    .font(.system(size: 11))
                    .foregroundStyle(FnColor.meta)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("\(Int(min(1, max(0, model.backupValue)) * 100))%")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(FnColor.meta)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: 340)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(FnColor.border.opacity(0.35), lineWidth: 1))
        .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
        .padding(.horizontal, 16)
        .allowsHitTesting(false)
    }
}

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
        ZStack(alignment: .trailing) {
            // 底板 + 一圈灰边框（只有整条两端圆角）
            RoundedRectangle(cornerRadius: 11, style: .circular).fill(Color.white)

            // 蓝色「搜索」：纯矩形，左边缘直上直下没有任何圆角
            Rectangle()
                .fill(FnColor.blueLight)
                .frame(width: 60, height: 31)
                .overlay(
                    Text("搜索")
                        .font(.system(size: 15))
                        .foregroundStyle(.white)
                )

            TextField(placeholder, text: $text)
                .font(.system(size: 15))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit(onSubmit)
                .padding(.leading, 15)
                .padding(.trailing, 66)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 31)

            RoundedRectangle(cornerRadius: 11, style: .circular)
                .stroke(FnColor.border, lineWidth: 1)

            // 点蓝块可搜索（蓝块在最上层会被先点到，这里补一个透明按钮盖住右段）
            Button(action: onSubmit) {
                Color.clear
                    .frame(width: 60, height: 31)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(width: 243, height: 31)
        // 只按整条两端收圆角，蓝色块的左边缘不受影响
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .circular))
    }
}

// MARK: - 「…」下拉按钮（网页：浅灰 13px 圆角，20px 加粗点，底部留 7px 把点抬起来）

struct FnMoreChip: View {
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            // 用三个真实圆点代替 "..." 文字：文字的点贴在基线上，行框居中会让它整体偏下；
            // 用图形由 frame 精确居中，任何字号/系统字体下都稳定在按钮正中。
            HStack(spacing: 3.5) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle()
                        .fill(FnColor.grayText)
                        .frame(width: 5, height: 5)
                }
            }
            .frame(width: 52, height: 31)
            .background(FnColor.softBg, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 路径面包屑（可横向滑动、每一段可点）

struct FnCrumbSeg: Identifiable {
    /// 用标题 + 目标路径当身份，路径不变就不会被当成新视图（避免每帧重建、点击丢失）
    var id: String { title + "|" + (path ?? "") }
    let title: String
    /// nil = 当前目录（不可点，深色）
    let path: String?
}

struct FnBreadcrumb: View {
    let segs: [FnCrumbSeg]
    var maxWidth: CGFloat = 220
    var onTap: (String) -> Void

    @State private var contentW: CGFloat = 0
    /// 内容自己的横向位移：0 = 左端起始；负值 = 往左推（看更右边的内容）
    @State private var offsetX: CGFloat = 0
    /// 手指按下那一刻的位移，拖动时以它为基准
    @State private var dragStart: CGFloat?
    /// 这一次触摸到底是「拖动」还是「点击」——只看松手时的位移量
    @State private var dragging = false
    /// 每一段可点文字的位置（用来判断点击落在哪一段）
    @State private var segFrames: [String: CGRect] = [:]

    /// 内容比框长时，能把末尾（当前文件夹）贴到右边缘的最小位移
    private var minX: CGFloat { -max(0, contentW - maxWidth) }

    var body: some View {
        // 路径本身左对齐；只有当整条比框还长时，才整体往左推，
        // 让「当前文件夹」那一段刚好贴住右边缘（左侧多出来的部分裁掉）
        // 手指左右拖 = 平移看前面的目录；拖动松手不会再误触发进入目录，
        // 只有真正「按一下再松开」（位移很小）才算点击
        HStack(spacing: 5) {
            ForEach(Array(segs.enumerated()), id: \.element.id) { pair in
                let s = pair.element
                if pair.offset > 0 {
                    Text("/")
                        .font(.system(size: 15))
                        .foregroundStyle(Color(hex: 0x999999))
                        .fixedSize()
                }
                if s.path != nil {
                    Text(s.title)
                        .font(.system(size: 15))
                        .foregroundStyle(FnColor.blueLight)
                        .fixedSize()
                        .background(
                            GeometryReader { g in
                                Color.clear
                                    .onAppear { segFrames[s.id] = g.frame(in: .named("crumb")) }
                                    .onChange(of: g.frame(in: .named("crumb"))) { _, f in
                                        segFrames[s.id] = f
                                    }
                            }
                        )
                } else {
                    Text(s.title)
                        .font(.system(size: 15))
                        .foregroundStyle(FnColor.ink)
                        .fixedSize()
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .background(
            GeometryReader { g in
                Color.clear
                    .onAppear { contentW = g.size.width; offsetX = -max(0, g.size.width - maxWidth) }
                    .onChange(of: g.size.width) { _, w in
                        contentW = w
                        // 路径变了，默认还是把末尾（当前文件夹）贴到右边缘
                        offsetX = -max(0, w - maxWidth)
                    }
            }
        )
        .offset(x: offsetX)
        .frame(width: maxWidth, alignment: .leading)
        .clipped()
        .contentShape(Rectangle())
        .coordinateSpace(name: "crumb")
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { v in
                    if dragStart == nil {
                        dragStart = offsetX
                        dragging = false
                    }
                    let dx = v.translation.width
                    // 位移超过 4pt 就算拖动，之后这次触摸不再当点击
                    if abs(dx) > 4 || abs(v.translation.height) > 4 { dragging = true }
                    if dragging {
                        let base = dragStart ?? offsetX
                        offsetX = min(0, max(minX, base + dx))
                    }
                }
                .onEnded { v in
                    let wasDrag = dragging || abs(v.translation.width) > 4
                    dragStart = nil
                    dragging = false
                    if wasDrag {
                        withAnimation(.easeOut(duration: 0.18)) {
                            offsetX = min(0, max(minX, offsetX))
                        }
                    } else {
                        // 只是按了一下：看落点在哪一段，才进入那个目录
                        let p = v.startLocation
                        if let hit = segFrames.first(where: { $0.value.contains(p) })?.key,
                           let seg = segs.first(where: { $0.id == hit }),
                           let path = seg.path {
                            onTap(path)
                        }
                    }
                }
        )
    }
}

/// 量导航条高度用（卡片要能滚到它下面）
struct FnHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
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

// MARK: - 导航条 Logo

/// 横版 Logo「文件夹 + 播放三角 + 文件共享」：透明底 PNG，放在白色导航条上。
/// 只按高度缩放、宽度等比跟随，任何屏幕尺寸都不会被拉扁
struct FnLogoTitle: View {
    var height: CGFloat = 24

    var body: some View {
        Image("Logo")
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(height: height)
            .accessibilityLabel("文件共享")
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
    /// 前进 / 后退回到某个文件夹时的高亮（网页 .picked：蓝色光圈 + 大阴影 + 缩一点）
    var highlight: Bool = false
    /// 「手动提取封面」拖动时间轴时的临时预览图：优先于真实封面显示，用来即时看效果
    var previewCover: UIImage? = nil
    /// 批量提取封面后 +1，让卡片重新去读新封面
    var refreshTick: Int = 0
    var onTitleTap: () -> Void = {}
    /// 长按标题栏：进入 / 退出选择模式（手指当鼠标用）
    var onTitleLongPress: () -> Void = {}
    var onDelete: () -> Void = {}
    var onRename: () -> Void = {}
    /// 这一格的实际宽度（由外层的栅格量出来传进来）：高度按它等比例算，
    /// 平板排 6 列时整张卡片就是手机那套比例等比放大/缩小，不会变形
    var cardWidth: CGFloat = 0
    /// 算卡高度的基准宽度：默认等于卡片实际宽度；传了更宽的值就锁住高度
    /// （栅格收窄卡片时，高度跟着旧列宽走，卡片不会变矮）
    var heightWidth: CGFloat = 0
    /// 这一格在本页里的序号：首页封面按顺序淡进来（左上 → 右下），
    /// 一眼就能看到「这张图已经好了」，而不是整片一起闪
    var appearIndex: Int = 0

    @State private var cover: UIImage?
    @State private var loaded = false
    /// 「被按一下」的触发效果：高亮时缩到 93.5% + 阴影瞬间放大，0.5 秒后弹回
    @State private var pressDown = false

    /// 网页版实测（截图按 3 倍像素反算）：卡片高 195、封面高 145、边框 1px。
    /// 网页真值：普通卡片 195 高、封面 145；视频卡（.video-special）124 高、封面 80。
    /// 被 [] 包裹的文件名按普通卡片处理（和文件夹一样大）。
    private var isBracketName: Bool { item.name.contains("[") || item.name.contains("]") }
    private var compactVideo: Bool { item.isVideo && !isBracketName }
    /// 封面宽高比（宽 / 高）：普通卡 120×145、视频小卡 120×80
    private var coverRatio: CGFloat { compactVideo ? 1.35 : 0.81 }
    /// 量不到宽度时按手机 3 列时的真实卡片宽度兜底
    private var baseWidth: CGFloat {
        if heightWidth > 0 { return heightWidth }
        return cardWidth > 0 ? cardWidth : 120
    }
    private var coverHeight: CGFloat { baseWidth / coverRatio }
    /// 标题栏固定 38pt：文字贴底、只留 4pt 呼吸，省下来的高度全部给封面
    private var titleBarHeight: CGFloat { 38 }
    /// 卡片总高配方不变：普通卡 cover+50、视频卡 cover+38，所以列宽行高全都不动
    private var cardHeight: CGFloat { coverHeight + (compactVideo ? 38 : 50) }
    /// 封面实际显示高度 = 卡片总高 − 标题栏。普通卡因此比原来高 12pt；
    /// 视频卡本来就是 cover+38，等于没有变化
    private var coverShown: CGFloat { cardHeight - titleBarHeight }
    private var titleSize: CGFloat { compactVideo ? 13 : 14 }
    private var metaSize: CGFloat { compactVideo ? 11 : 10 }

    private var borderColor: Color {
        if selected { return FnColor.blue }
        if item.isDirectory { return FnColor.orange }
        if item.isVideo { return FnColor.videoRed }
        return FnColor.blueLight
    }

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                ZStack(alignment: .bottom) {
                    coverArea
                        .frame(maxWidth: .infinity)
                        .frame(height: coverShown)
                        .clipped()

                    // 网页：点文字栏后，封面下沿上方浮出两个 36px 黑色半透明圆钮（左右各 8px）
                    if actionsOpen {
                        HStack(spacing: 0) {
                            roundButton("trash.fill", action: onDelete)
                            Spacer(minLength: 0)
                            roundButton("pencil", action: onRename)
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 8)
                    }
                }

                // 标题栏贴底：上面留 Spacer 把文字压到卡片下沿，下面只留 4pt
                Spacer(minLength: 0)

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name)
                        .font(.system(size: titleSize, weight: .medium))
                        .foregroundStyle(FnColor.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(metaText)
                        .font(.system(size: metaSize))
                        .foregroundStyle(FnColor.meta)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 6)
                .padding(.trailing, 6)
                .padding(.top, 0)
                .padding(.bottom, 4)
                .contentShape(Rectangle())
                .onTapGesture { onTitleTap() }
                // 标题栏长按 = 进入 / 退出选择模式
                .onLongPressGesture(minimumDuration: 0.4) { onTitleLongPress() }
            }

            if selectMode {
                selectionDot
                    .padding(6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(height: cardHeight)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                // 高亮（前进/后退定位）不再画描边光环：线宽就是 0 的效果，
                // 只保留原来 1px 的常规边框，视觉上等于没有
                .stroke(selected ? FnColor.blue : borderColor,
                        lineWidth: selected ? 2 : 1)
        )
        // 平时没有投影；「选中」轻微投影；「高亮」瞬间放大投影（配合下面的缩放）
        .shadow(color: .black.opacity(pressDown ? 0.34 : (selected ? 0.24 : 0)),
                radius: pressDown ? 13 : (selected ? 9 : 0),
                x: 0, y: pressDown ? 9 : (selected ? 7 : 0))
        // 高亮时的「按一下」效果：缩到 93.5%，0.5 秒后用弹簧弹回。
        // 描边光环已经取消（就是 1px 常规边框，视觉上等于没有）
        .scaleEffect(pressDown ? 0.935 : 1.0)
        .animation(.easeOut(duration: 0.22), value: selected)
        .onChange(of: highlight) { _, new in
            if new {
                withAnimation(.easeOut(duration: 0.15)) { pressDown = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.55)) { pressDown = false }
                }
            } else {
                pressDown = false
            }
        }
        .task(id: item.path + "#\(refreshTick)") { await loadCover() }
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
        // 用 Canvas 做底，封面只当叠加层：无论原图多大都按比例放大铺满，超出部分裁掉，
        // 绝不会撑大卡片（网页 .file-cover img 就是 object-fit:cover）
        Color.clear
            .overlay {
                if let shown = previewCover ?? cover {
                    Image(uiImage: shown)
                        .resizable()
                        .scaledToFill()
                        // 封面就位时淡入（按卡片顺序错开一点点）：先定位、后显形，看得清是哪一张
                        .transition(.opacity)
                } else if item.isDirectory {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 46))
                        .foregroundStyle(FnColor.orange)
                } else if item.isZip {
                    // 压缩包没有封面时，给和视频一样的「暂无封面」占位
                    VStack(spacing: 6) {
                        Image(systemName: "doc.zipper")
                            .font(.system(size: compactVideo ? 30 : 34))
                            .foregroundStyle(Color(hex: 0xC6CCD8))
                        if !compactVideo {
                            Text("暂无封面")
                                .font(.system(size: 11))
                                .foregroundStyle(Color(hex: 0xB9C0CC))
                        }
                    }
                } else if item.isVideo {
                    // 没有封面（或还在加载）时给一张默认占位图，不再是空白灰块
                    VStack(spacing: 6) {
                        Image(systemName: "play.rectangle.fill")
                            .font(.system(size: compactVideo ? 30 : 34))
                            .foregroundStyle(Color(hex: 0xC6CCD8))
                        if !compactVideo {
                            Text("暂无封面")
                                .font(.system(size: 11))
                                .foregroundStyle(Color(hex: 0xB9C0CC))
                        }
                    }
                } else if item.isText || item.isShortcut {
                    // txt / url / lnk 还没有同名封面时，给对应的默认占位图
                    VStack(spacing: 6) {
                        Image(systemName: item.isShortcut ? "link" : "doc.text.fill")
                            .font(.system(size: 34))
                            .foregroundStyle(Color(hex: 0xC6CCD8))
                        Text("暂无封面")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(hex: 0xB9C0CC))
                    }
                } else {
                    EmptyView()
                }
            }
            .background(item.isDirectory ? FnColor.orangeBg : FnColor.coverGray)
            .clipped()
            // 0.16 秒淡入，按序号错开（最多 0.12 秒）：从上到下、从左到右依次现形
            .animation(.easeOut(duration: 0.16)
                        .delay(min(Double(appearIndex) * 0.012, 0.12)),
                       value: cover)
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
        let key = ImageCache.shared.coverKey(share: server.share, path: item.path)
        if let hit = ImageCache.shared.image(for: key) { cover = hit; loaded = true; return }
        let img: UIImage?
        if item.isDirectory {
            img = await CoverStore.shared.folderCover(server: server, password: password,
                                                      folderPath: item.path, nameKey: key)
        } else if item.usesVideoCover {
            // txt / url / lnk 与视频用同一套封面逻辑：去找「图片/<同名图>」
            img = await CoverStore.shared.videoCover(server: server, password: password,
                                                     videoPath: item.path, nameKey: key)
        } else if item.isZip {
            // 压缩包：拿包内第一张图当封面，跟视频封面一样缓存、一样淡入
            img = await CoverStore.shared.zipCover(server: server, password: password,
                                                   zipPath: item.path, size: item.size, nameKey: key)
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

/// 平板专用排版参数。iPhone 上全部保持原样（3 列卡片 / 菜单 4 个一行 / 按钮高 28），
/// 只有 iPad 会切到 6 列卡片、菜单 8 个一行并限宽，避免整块被拉满屏导致按钮又扁又宽。
enum FnPad {
    static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    /// 现在是不是横屏（以窗口场景的真实方向为准，UIScreen.main.bounds 在部分机型不跟着转）
    static var isLandscapeNow: Bool {
        if let s = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) {
            return s.interfaceOrientation.isLandscape
        }
        let b = UIScreen.main.bounds
        return b.width > b.height
    }

    /// 卡片网格列数：平板固定 6；手机竖屏 3，横屏 5（横过来不能还是 3 列大卡片）
    static var gridColumns: Int {
        if isPad { return 6 }
        return isLandscapeNow ? 5 : 3
    }
    /// 卡片横向间距：平板要求和纵向间距（14）完全一致，手机维持 9
    static var gridGap: CGFloat { isPad ? 14 : 9 }
    /// 卡片网格左右内边距：平板收得更紧一点（卡片变窄但高度不变），手机只多收 3
    static var gridHPadding: CGFloat { isPad ? 20 : 13 }
    /// 导航条左右边距：Logo / 当前路径贴左、搜索框 /「…」贴右，跟着卡片网格一起收
    static var navHPadding: CGFloat { isPad ? 20 : 13 }
    /// 下拉面板每行按钮数
    static var menuPerRow: Int { isPad ? 8 : 4 }
    /// 下拉面板最大宽度：都铺满（平板也不留两侧空白），靠内部 padding 收边
    static var menuMaxWidth: CGFloat { .infinity }
    /// 下拉面板内边距（左右）：平板留得更宽，按钮不贴边
    static var menuPadding: CGFloat { isPad ? 22 : 8 }
    /// 下拉面板上下内边距：平板要比左右小一点，不显得太空
    static var menuVPadding: CGFloat { isPad ? 10 : 8 }
    /// 下拉面板按钮间距
    static var menuGap: CGFloat { isPad ? 10 : 6 }
    /// 下拉面板按钮高度
    static var menuButtonHeight: CGFloat { isPad ? 34 : 28 }
    /// 下拉面板字号
    static var menuFontSize: CGFloat { isPad ? 13 : 11 }
    /// 下拉面板行数（收起时按行数把整块藏起来，必须和面板自己的换行规则一致）
    static func menuRows(_ count: Int) -> Int {
        let per = menuPerRow
        return max(1, (count + per - 1) / per)
    }
}

struct FnMenuPanel: View {
    let items: [FnMenuItem]

    /// 网页实测（layoutBar）：按钮高 28、字号 11px、白色底 + 1px #3498db 蓝边 + 4px 圆角；
    /// 底板是灰色半透明（rgba(100,100,100,.70)），上边直角、下边 10px 圆角，四周留 8px。
    private var perRow: Int { FnPad.menuPerRow }
    private var gap: CGFloat { FnPad.menuGap }

    private var rows: [[FnMenuItem]] {
        stride(from: 0, to: items.count, by: perRow).map {
            Array(items[$0 ..< min($0 + perRow, items.count)])
        }
    }

    var body: some View {
        VStack(spacing: gap) {
            ForEach(Array(rows.enumerated()), id: \.offset) { pair in
                HStack(spacing: gap) {
                    ForEach(Array(pair.element.enumerated()), id: \.offset) { item in
                        panelButton(item.element)
                    }
                    if pair.element.count < perRow {
                        ForEach(0 ..< (perRow - pair.element.count), id: \.self) { _ in
                            Color.clear.frame(maxWidth: .infinity, maxHeight: FnPad.menuButtonHeight)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, FnPad.menuPadding)
        .padding(.vertical, FnPad.menuVPadding)
        // 面板左右贴住屏幕两边，只在内部留边距，按钮不再被拉成一整条
        .frame(maxWidth: FnPad.menuMaxWidth)
        .background(
            UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 10,
                                   bottomTrailingRadius: 10, topTrailingRadius: 0,
                                   style: .continuous)
                .fill(Color(white: 0.42).opacity(0.72))
        )
        .overlay(
            UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 10,
                                   bottomTrailingRadius: 10, topTrailingRadius: 0,
                                   style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 0.5)
        )
        // 阴影不写在这里：面板收起时是藏在导航条后面的，阴影会在导航条下沿透出来，
        // 所以由调用方按「展开/收起」决定要不要加阴影
    }

    private func panelButton(_ item: FnMenuItem) -> some View {
        let isBlue = item.style == .blue && !item.disabled
        let off = item.disabled
        return Button(action: item.action) {
            Text(item.title)
                .font(.system(size: FnPad.menuFontSize))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                // 禁用态：灰字 + 灰底 + 灰边，一眼能看出「暂时不能点」
                .foregroundStyle(off ? Color(hex: 0x9AA3AE) : (isBlue ? Color.white : FnColor.blueLight))
                .frame(maxWidth: .infinity)
                .frame(height: FnPad.menuButtonHeight)
                .background(off ? Color(hex: 0xE6E8EC)
                                : (isBlue ? FnColor.blueLight : Color.white),
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .stroke(off ? Color(hex: 0xC7CCD4) : (isBlue ? Color.clear : FnColor.blueLight),
                                lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(off)
        .opacity(off ? 1 : 1)
    }
}

// MARK: - 右侧悬浮导航（顶部 / 后退 / 前进 / 首页）

struct FnSideButtons: View {
    var canBack: Bool
    var canForward: Bool
    var onTop: () -> Void = {}
    var onBack: () -> Void = {}
    var onForward: () -> Void = {}
    var onHome: () -> Void = {}

    var body: some View {
        VStack(spacing: 10) {
            side("chevron.left", color: 0x3498DB, enabled: canBack, action: onBack)
            side("chevron.right", color: 0x9B59B6, enabled: canForward, action: onForward)
            side("arrow.up.to.line", color: 0xF39C12, enabled: true, action: onTop)
            side("house.fill", color: 0x27AE60, enabled: true, action: onHome)
        }
    }

    /// 网页：40×40 圆形实心按钮（蓝/紫/橙/绿），白色图标 16，阴影 0 2 8 黑 15%
    private func side(_ name: String, color: UInt32, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(Color(hex: color), in: Circle())
                .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
    }
}
