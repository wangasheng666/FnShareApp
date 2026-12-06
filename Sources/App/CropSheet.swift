import SwiftUI
import UIKit

/// 裁剪图片：跟相册「编辑」里的裁剪一样，四条边、四个角都能拖；
/// 还能锁定比例（1:1、4:3、16:9…），锁了以后拖任意边都按这个比例拉伸
struct CropSheet: View {
    @Environment(\.dismiss) private var dismiss
    let server: ServerConfig
    let password: String
    let item: FileItem
    var onSaved: (UIImage, Data) -> Void

    @AppStorage("fn.crop.ratio") private var ratioRaw = "free"

    @State private var image: UIImage?
    @State private var err: String?
    @State private var rect = CGRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
    @State private var startRect: CGRect?
    @State private var activeHandle: Int?
    @State private var saving = false

    /// 比例档位
    private enum CropRatio: String, CaseIterable {
        case free, original, r11, r43, r34, r169, r916
        var title: String {
            switch self {
            case .free: return "自由"
            case .original: return "原图"
            case .r11: return "1:1"
            case .r43: return "4:3"
            case .r34: return "3:4"
            case .r169: return "16:9"
            case .r916: return "9:16"
            }
        }
        /// 像素宽高比；nil = 不锁
        func value(imageSize: CGSize) -> CGFloat? {
            switch self {
            case .free: return nil
            case .original:
                guard imageSize.height > 0 else { return nil }
                return imageSize.width / imageSize.height
            case .r11: return 1
            case .r43: return 4.0 / 3.0
            case .r34: return 3.0 / 4.0
            case .r169: return 16.0 / 9.0
            case .r916: return 9.0 / 16.0
            }
        }
    }

    private var ratio: CropRatio { CropRatio(rawValue: ratioRaw) ?? .free }

    /// 归一化坐标下的宽高比（w/h）：像素比 = nr * 图宽 / 图高
    private var normRatio: CGFloat? {
        guard let img = image, img.size.width > 0, img.size.height > 0,
              let r = ratio.value(imageSize: img.size) else { return nil }
        return r * img.size.height / img.size.width
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("取消") { dismiss() }
                    .font(.system(size: 15))
                    .foregroundStyle(Color(UIColor.label))
                Spacer()
                Text("裁剪图片").font(.system(size: 16, weight: .semibold))
                Spacer()
                Button {
                    Task { await save() }
                } label: {
                    Text(saving ? "保存中…" : "保存")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(saving ? Color.secondary : FnColor.blue)
                }
                .disabled(saving || image == nil)
            }
            .padding(.horizontal, 16).frame(height: 48)

            // 比例档位
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(CropRatio.allCases, id: \.rawValue) { r in
                        Button {
                            ratioRaw = r.rawValue
                            applyRatio()
                        } label: {
                            Text(r.title)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(ratio == r ? .white : Color(UIColor.label))
                                .padding(.horizontal, 12).frame(height: 30)
                                .background(ratio == r ? FnColor.blue : Color(UIColor.secondarySystemBackground),
                                            in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }

            if let err {
                Text(err).font(.system(size: 13)).foregroundStyle(.secondary).padding(.bottom, 6)
            }

            GeometryReader { geo in
                let area = CGSize(width: geo.size.width, height: geo.size.height - 8)
                let disp = displayRect(image?.size ?? .zero, in: area)
                ZStack(alignment: .topLeading) {
                    Color.black
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(width: area.width, height: area.height)
                            .position(x: area.width / 2, y: area.height / 2)

                        // 裁剪框外的四块压暗
                        let cr = cropPixels(disp)
                        Rectangle().fill(.black.opacity(0.55))
                            .frame(width: area.width, height: cr.minY)
                            .position(x: area.width / 2, y: cr.minY / 2)
                        Rectangle().fill(.black.opacity(0.55))
                            .frame(width: area.width, height: area.height - cr.maxY)
                            .position(x: area.width / 2, y: cr.maxY + (area.height - cr.maxY) / 2)
                        Rectangle().fill(.black.opacity(0.55))
                            .frame(width: cr.minX, height: cr.height)
                            .position(x: cr.minX / 2, y: cr.midY)
                        Rectangle().fill(.black.opacity(0.55))
                            .frame(width: area.width - cr.maxX, height: cr.height)
                            .position(x: cr.maxX + (area.width - cr.maxX) / 2, y: cr.midY)

                        // 白框 + 三分线
                        Path { p in
                            p.addRect(cr)
                            p.move(to: CGPoint(x: cr.minX, y: cr.midY)); p.addLine(to: CGPoint(x: cr.maxX, y: cr.midY))
                            p.move(to: CGPoint(x: cr.midX, y: cr.minY)); p.addLine(to: CGPoint(x: cr.midX, y: cr.maxY))
                        }
                        .stroke(.white.opacity(0.9), lineWidth: 1)

                        // 四角把手
                        ForEach(0..<4, id: \.self) { i in
                            Circle()
                                .fill(.white)
                                .frame(width: 18, height: 18)
                                .overlay(Circle().stroke(FnColor.blue, lineWidth: 2))
                                .position(cornerPoint(i, cr))
                        }
                        // 四边中点把手（锁比例时拖这里就是等比拉伸）
                        ForEach(4..<8, id: \.self) { i in
                            Capsule()
                                .fill(.white)
                                .frame(width: (i <= 5) ? 8 : 26, height: (i <= 5) ? 26 : 8)
                                .overlay(Capsule().stroke(FnColor.blue, lineWidth: 1.5))
                                .position(edgePoint(i, cr))
                        }
                    } else if err == nil {
                        ProgressView().tint(.white).position(x: area.width / 2, y: area.height / 2)
                    }
                }
                .frame(width: area.width, height: area.height)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            guard image != nil, disp.width > 1 else { return }
                            if startRect == nil {
                                startRect = rect
                                activeHandle = nearestHandle(v.startLocation, disp)
                            }
                            guard let base = startRect else { return }
                            let dx = v.translation.width / disp.width
                            let dy = v.translation.height / disp.height
                            rect = adjusted(base: base, dx: dx, dy: dy)
                        }
                        .onEnded { _ in
                            startRect = nil
                            activeHandle = nil
                        }
                )
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
        .background(Color(UIColor.systemBackground))
        .task {
            await loadImage()
            if ratio != .free { applyRatio() }
        }
    }

    // MARK: 几何

    private func displayRect(_ size: CGSize, in area: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        let scale = min(area.width / size.width, area.height / size.height)
        let w = size.width * scale, h = size.height * scale
        return CGRect(x: (area.width - w) / 2, y: (area.height - h) / 2, width: w, height: h)
    }

    private func cropPixels(_ disp: CGRect) -> CGRect {
        CGRect(x: disp.minX + rect.minX * disp.width,
               y: disp.minY + rect.minY * disp.height,
               width: rect.width * disp.width,
               height: rect.height * disp.height)
    }

    private func cornerPoint(_ i: Int, _ r: CGRect) -> CGPoint {
        switch i {
        case 0: return CGPoint(x: r.minX, y: r.minY)
        case 1: return CGPoint(x: r.maxX, y: r.minY)
        case 2: return CGPoint(x: r.minX, y: r.maxY)
        default: return CGPoint(x: r.maxX, y: r.maxY)
        }
    }

    private func edgePoint(_ i: Int, _ r: CGRect) -> CGPoint {
        switch i {
        case 4: return CGPoint(x: r.minX, y: r.midY)
        case 5: return CGPoint(x: r.maxX, y: r.midY)
        case 6: return CGPoint(x: r.midX, y: r.minY)
        default: return CGPoint(x: r.midX, y: r.maxY)
        }
    }

    private func nearestHandle(_ p: CGPoint, _ disp: CGRect) -> Int? {
        let r = cropPixels(disp)
        for i in 0..<4 {
            let c = cornerPoint(i, r)
            if hypot(p.x - c.x, p.y - c.y) < 46 { return i }
        }
        // 边：离这条边够近，且落在边的范围内
        if abs(p.y - r.minY) < 34, p.x > r.minX + 30, p.x < r.maxX - 30 { return 6 }
        if abs(p.y - r.maxY) < 34, p.x > r.minX + 30, p.x < r.maxX - 30 { return 7 }
        if abs(p.x - r.minX) < 34, p.y > r.minY + 30, p.y < r.maxY - 30 { return 4 }
        if abs(p.x - r.maxX) < 34, p.y > r.minY + 30, p.y < r.maxY - 30 { return 5 }
        return nil
    }

    private func adjusted(base: CGRect, dx: CGFloat, dy: CGFloat) -> CGRect {
        let minS: CGFloat = 0.06
        if let nr = normRatio {
            return ratioResize(base: base, dx: dx, dy: dy, nr: nr, minS: minS)
        }
        var r = base
        switch activeHandle {
        case 0:
            let nx = min(max(0, base.minX + dx), base.maxX - minS)
            let ny = min(max(0, base.minY + dy), base.maxY - minS)
            r = CGRect(x: nx, y: ny, width: base.maxX - nx, height: base.maxY - ny)
        case 1:
            let nx = max(min(1, base.maxX + dx), base.minX + minS)
            let ny = min(max(0, base.minY + dy), base.maxY - minS)
            r = CGRect(x: base.minX, y: ny, width: nx - base.minX, height: base.maxY - ny)
        case 2:
            let nx = min(max(0, base.minX + dx), base.maxX - minS)
            let ny = max(min(1, base.maxY + dy), base.minY + minS)
            r = CGRect(x: nx, y: base.minY, width: base.maxX - nx, height: ny - base.minY)
        case 3:
            let nx = max(min(1, base.maxX + dx), base.minX + minS)
            let ny = max(min(1, base.maxY + dy), base.minY + minS)
            r = CGRect(x: base.minX, y: base.minY, width: nx - base.minX, height: ny - base.minY)
        case 4:
            let nx = min(max(0, base.minX + dx), base.maxX - minS)
            r = CGRect(x: nx, y: base.minY, width: base.maxX - nx, height: base.height)
        case 5:
            let nx = max(min(1, base.maxX + dx), base.minX + minS)
            r = CGRect(x: base.minX, y: base.minY, width: nx - base.minX, height: base.height)
        case 6:
            let ny = min(max(0, base.minY + dy), base.maxY - minS)
            r = CGRect(x: base.minX, y: ny, width: base.width, height: base.maxY - ny)
        case 7:
            let ny = max(min(1, base.maxY + dy), base.minY + minS)
            r = CGRect(x: base.minX, y: base.minY, width: base.width, height: ny - base.minY)
        default:
            let nx = min(max(0, base.minX + dx), 1 - base.width)
            let ny = min(max(0, base.minY + dy), 1 - base.height)
            r = CGRect(x: nx, y: ny, width: base.width, height: base.height)
        }
        return r
    }

    /// 锁定比例后：拖任意角、任意边，都保持 w/h = nr
    private func ratioResize(base: CGRect, dx: CGFloat, dy: CGFloat, nr: CGFloat, minS: CGFloat) -> CGRect {
        guard let h = activeHandle else {
            let nx = min(max(0, base.minX + dx), 1 - base.width)
            let ny = min(max(0, base.minY + dy), 1 - base.height)
            return CGRect(x: nx, y: ny, width: base.width, height: base.height)
        }

        // 角：对角固定
        if h < 4 {
            let ax = (h == 0 || h == 2) ? base.maxX : base.minX
            let ay = (h == 0 || h == 1) ? base.maxY : base.minY
            let px = (h == 0 || h == 2) ? base.minX + dx : base.maxX + dx
            let py = (h == 0 || h == 1) ? base.minY + dy : base.maxY + dy
            var w = max(abs(px - ax), abs(py - ay) * nr)
            let wLimitX = (px < ax) ? ax : 1 - ax
            let hLimitY = (py < ay) ? ay : 1 - ay
            w = min(w, min(wLimitX, hLimitY * nr))
            w = max(w, minS)
            let hh = w / nr
            let x = (px < ax) ? ax - w : ax
            let y = (py < ay) ? ay - hh : ay
            return CGRect(x: x, y: y, width: w, height: hh)
        }

        // 左右边：对边固定，垂直方向保持中心
        if h == 4 || h == 5 {
            let ax = (h == 4) ? base.maxX : base.minX
            let px = (h == 4) ? base.minX + dx : base.maxX + dx
            var w = abs(px - ax)
            w = min(w, (h == 4) ? ax : 1 - ax)
            w = min(w, nr)                       // 高度不能超过整张图
            w = max(w, minS)
            let hh = w / nr
            let x = (h == 4) ? ax - w : ax
            let y = min(max(0, base.midY - hh / 2), 1 - hh)
            return CGRect(x: x, y: y, width: w, height: hh)
        }

        // 上下边：对边固定，水平方向保持中心
        let ay = (h == 6) ? base.maxY : base.minY
        let py = (h == 6) ? base.minY + dy : base.maxY + dy
        var hh = abs(py - ay)
        hh = min(hh, (h == 6) ? ay : 1 - ay)
        hh = min(hh, 1)
        hh = max(hh, minS)
        var w = hh * nr
        if w > 1 { w = 1; hh = w / nr }
        let y = (h == 6) ? ay - hh : ay
        let x = min(max(0, base.midX - w / 2), 1 - w)
        return CGRect(x: x, y: y, width: w, height: hh)
    }

    /// 选了比例后，把选框设成图里最大的、居中的那个比例框
    private func applyRatio() {
        guard let img = image, img.size.width > 0, img.size.height > 0 else { return }
        guard let nr = normRatio else {
            rect = CGRect(x: 0.03, y: 0.03, width: 0.94, height: 0.94)
            return
        }
        var w: CGFloat = 1
        var h = w / nr
        if h > 1 { h = 1; w = h * nr }
        rect = CGRect(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h)
    }

    // MARK: 读写

    private func loadImage() async {
        do {
            let data = try await SMBStore.shared.readData(server: server, password: password,
                                                          path: item.path, maxSize: 120 * 1024 * 1024)
            guard let img = UIImage(data: data) else {
                err = "这张图打不开"
                return
            }
            image = img
        } catch {
            err = "读取失败：\(error.localizedDescription)"
        }
    }

    private func save() async {
        guard let img = image else { return }
        saving = true
        defer { saving = false }
        let cropped = crop(img, rect)
        let ext = item.fileExtension
        let data: Data?
        if ext == "png" {
            data = cropped.pngData()
        } else if ext == "heic" || ext == "heif" {
            data = cropped.jpegData(compressionQuality: 0.95)
        } else {
            data = cropped.jpegData(compressionQuality: 0.94)
        }
        guard let out = data else {
            err = "生成图片失败"
            return
        }
        do {
            try await SMBStore.shared.writeOverwrite(server: server, password: password, data: out, to: item.path)
            _ = CoverStore.shared.save(out, share: server.share, path: item.path)
            onSaved(cropped, out)
            dismiss()
        } catch {
            err = "保存失败：\(error.localizedDescription)"
        }
    }

    private func crop(_ img: UIImage, _ r: CGRect) -> UIImage {
        // 先把方向摆正（手机拍的图 orientation 不是 .up）
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = img.scale
        let fixed = UIGraphicsImageRenderer(size: img.size, format: fmt).image { _ in
            img.draw(in: CGRect(origin: .zero, size: img.size))
        }
        guard let cg = fixed.cgImage else { return img }
        let px = CGRect(x: r.minX * CGFloat(cg.width),
                        y: r.minY * CGFloat(cg.height),
                        width: max(1, r.width * CGFloat(cg.width)),
                        height: max(1, r.height * CGFloat(cg.height))).integral
        guard let cut = cg.cropping(to: px) else { return img }
        return UIImage(cgImage: cut, scale: img.scale, orientation: .up)
    }
}
