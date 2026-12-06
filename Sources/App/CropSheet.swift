import SwiftUI
import UIKit

/// 裁剪图片：跟相册「编辑」里的裁剪一样，四条边可以随便拖，点保存直接覆盖服务器上这张图
struct CropSheet: View {
    @Environment(\.dismiss) private var dismiss
    let server: ServerConfig
    let password: String
    let item: FileItem
    var onSaved: (UIImage, Data) -> Void

    @State private var image: UIImage?
    @State private var err: String?
    @State private var rect = CGRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
    @State private var startRect: CGRect?
    @State private var activeCorner: Int?      // 0 左上 1 右上 2 左下 3 右下，nil = 整体拖动
    @State private var saving = false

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

                        // 四个角把手
                        ForEach(0..<4, id: \.self) { i in
                            let p = cornerPoint(i, cr)
                            Circle()
                                .fill(.white)
                                .frame(width: 18, height: 18)
                                .overlay(Circle().stroke(FnColor.blue, lineWidth: 2))
                                .position(p)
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
                                activeCorner = nearestCorner(v.startLocation, disp)
                            }
                            guard let base = startRect else { return }
                            let dx = v.translation.width / disp.width
                            let dy = v.translation.height / disp.height
                            rect = adjusted(base: base, dx: dx, dy: dy)
                        }
                        .onEnded { _ in
                            startRect = nil
                            activeCorner = nil
                        }
                )
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
        .background(Color(UIColor.systemBackground))
        .task { await loadImage() }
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

    private func nearestCorner(_ p: CGPoint, _ disp: CGRect) -> Int? {
        let r = cropPixels(disp)
        for i in 0..<4 {
            let c = cornerPoint(i, r)
            if hypot(p.x - c.x, p.y - c.y) < 46 { return i }
        }
        return nil
    }

    private func adjusted(base: CGRect, dx: CGFloat, dy: CGFloat) -> CGRect {
        let minSize: CGFloat = 0.06
        var r = base
        if let c = activeCorner {
            switch c {
            case 0:
                let nx = min(max(0, base.minX + dx), base.maxX - minSize)
                let ny = min(max(0, base.minY + dy), base.maxY - minSize)
                r = CGRect(x: nx, y: ny, width: base.maxX - nx, height: base.maxY - ny)
            case 1:
                let nx = max(min(1, base.maxX + dx), base.minX + minSize)
                let ny = min(max(0, base.minY + dy), base.maxY - minSize)
                r = CGRect(x: base.minX, y: ny, width: nx - base.minX, height: base.maxY - ny)
            case 2:
                let nx = min(max(0, base.minX + dx), base.maxX - minSize)
                let ny = max(min(1, base.maxY + dy), base.minY + minSize)
                r = CGRect(x: nx, y: base.minY, width: base.maxX - nx, height: ny - base.minY)
            default:
                let nx = max(min(1, base.maxX + dx), base.minX + minSize)
                let ny = max(min(1, base.maxY + dy), base.minY + minSize)
                r = CGRect(x: base.minX, y: base.minY, width: nx - base.minX, height: ny - base.minY)
            }
        } else {
            let nx = min(max(0, base.minX + dx), 1 - base.width)
            let ny = min(max(0, base.minY + dy), 1 - base.height)
            r = CGRect(x: nx, y: ny, width: base.width, height: base.height)
        }
        return r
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
