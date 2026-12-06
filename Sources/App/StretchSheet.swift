import SwiftUI
import UIKit

/// 拉伸图片：拖图片的四条边（四个角也行）把画面拉伸变形，点保存按新尺寸覆盖原图
struct StretchSheet: View {
    @Environment(\.dismiss) private var dismiss
    let server: ServerConfig
    let password: String
    let item: FileItem
    var onSaved: (UIImage, Data) -> Void

    @State private var image: UIImage?
    @State private var err: String?
    @State private var saving = false

    @State private var frame = CGRect.zero      // 当前图片在屏幕上的显示框
    @State private var baseFrame = CGRect.zero  // 初始「原比例」框，用来自换算放大倍数
    @State private var area: CGSize = .zero
    @State private var startFrame: CGRect?
    @State private var handle: Int?             // 0-3 角，4 左 5 右 6 上 7 下

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("取消") { dismiss() }
                    .font(.system(size: 15))
                    .foregroundStyle(Color(UIColor.label))
                Spacer()
                Text("拉伸图片").font(.system(size: 16, weight: .semibold))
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

            HStack(spacing: 14) {
                Button {
                    frame = baseFrame
                } label: {
                    Text("还原").font(.system(size: 12, weight: .medium))
                        .foregroundStyle(FnColor.blue)
                }
                .buttonStyle(.plain)
                Text("拖四条边拉伸画面，拖四个角同时拉两边")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 6)

            if let err {
                Text(err).font(.system(size: 13)).foregroundStyle(.secondary).padding(.bottom, 6)
            }

            GeometryReader { geo in
                let size = CGSize(width: geo.size.width, height: geo.size.height - 8)
                ZStack(alignment: .topLeading) {
                    Color.black
                    if let image, frame.width > 0 {
                        Image(uiImage: image)
                            .resizable()
                            .frame(width: frame.width, height: frame.height)
                            .position(x: frame.midX, y: frame.midY)
                            .clipped()

                        // 边框
                        Rectangle()
                            .stroke(.white.opacity(0.9), lineWidth: 1)
                            .frame(width: frame.width, height: frame.height)
                            .position(x: frame.midX, y: frame.midY)

                        // 四角
                        ForEach(0..<4, id: \.self) { i in
                            Circle().fill(.white)
                                .frame(width: 16, height: 16)
                                .overlay(Circle().stroke(FnColor.blue, lineWidth: 2))
                                .position(cornerPoint(i))
                        }
                        // 四边
                        ForEach(4..<8, id: \.self) { i in
                            Capsule().fill(.white)
                                .frame(width: (i <= 5) ? 8 : 28, height: (i <= 5) ? 28 : 8)
                                .overlay(Capsule().stroke(FnColor.blue, lineWidth: 1.5))
                                .position(edgePoint(i))
                        }
                    } else if err == nil {
                        ProgressView().tint(.white).position(x: size.width / 2, y: size.height / 2)
                    }
                }
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            guard image != nil, frame.width > 0 else { return }
                            if startFrame == nil {
                                startFrame = frame
                                handle = nearestHandle(v.startLocation)
                            }
                            guard let base = startFrame else { return }
                            frame = adjusted(base: base, dx: v.translation.width, dy: v.translation.height)
                        }
                        .onEnded { _ in
                            startFrame = nil
                            handle = nil
                        }
                )
                .onAppear { setupArea(size) }
                .onChange(of: size) { _, s in setupArea(s) }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
        .background(Color(UIColor.systemBackground))
        .task { await loadImage() }
    }

    // MARK: 布局

    private func setupArea(_ s: CGSize) {
        guard s.width > 1, s.height > 1 else { return }
        let changed = abs(s.width - area.width) > 1 || abs(s.height - area.height) > 1
        area = s
        guard let img = image, changed || frame.width == 0 else { return }
        let m: CGFloat = 24
        let avail = CGSize(width: max(40, s.width - m * 2), height: max(40, s.height - m * 2))
        guard img.size.width > 0, img.size.height > 0 else { return }
        let k = min(avail.width / img.size.width, avail.height / img.size.height)
        let w = img.size.width * k, h = img.size.height * k
        baseFrame = CGRect(x: (s.width - w) / 2, y: (s.height - h) / 2, width: w, height: h)
        frame = baseFrame
    }

    private func cornerPoint(_ i: Int) -> CGPoint {
        switch i {
        case 0: return CGPoint(x: frame.minX, y: frame.minY)
        case 1: return CGPoint(x: frame.maxX, y: frame.minY)
        case 2: return CGPoint(x: frame.minX, y: frame.maxY)
        default: return CGPoint(x: frame.maxX, y: frame.maxY)
        }
    }

    private func edgePoint(_ i: Int) -> CGPoint {
        switch i {
        case 4: return CGPoint(x: frame.minX, y: frame.midY)
        case 5: return CGPoint(x: frame.maxX, y: frame.midY)
        case 6: return CGPoint(x: frame.midX, y: frame.minY)
        default: return CGPoint(x: frame.midX, y: frame.maxY)
        }
    }

    private func nearestHandle(_ p: CGPoint) -> Int? {
        for i in 0..<4 {
            let c = cornerPoint(i)
            if hypot(p.x - c.x, p.y - c.y) < 44 { return i }
        }
        if abs(p.y - frame.minY) < 32, p.x > frame.minX + 28, p.x < frame.maxX - 28 { return 6 }
        if abs(p.y - frame.maxY) < 32, p.x > frame.minX + 28, p.x < frame.maxX - 28 { return 7 }
        if abs(p.x - frame.minX) < 32, p.y > frame.minY + 28, p.y < frame.maxY - 28 { return 4 }
        if abs(p.x - frame.maxX) < 32, p.y > frame.minY + 28, p.y < frame.maxY - 28 { return 5 }
        return nil
    }

    private func adjusted(base: CGRect, dx: CGFloat, dy: CGFloat) -> CGRect {
        let minS: CGFloat = 30
        let maxW = area.width
        let maxH = area.height
        var r = base
        switch handle {
        case 0:
            let nx = min(max(0, base.minX + dx), base.maxX - minS)
            let ny = min(max(0, base.minY + dy), base.maxY - minS)
            r = CGRect(x: nx, y: ny, width: base.maxX - nx, height: base.maxY - ny)
        case 1:
            let nx = max(min(maxW, base.maxX + dx), base.minX + minS)
            let ny = min(max(0, base.minY + dy), base.maxY - minS)
            r = CGRect(x: base.minX, y: ny, width: nx - base.minX, height: base.maxY - ny)
        case 2:
            let nx = min(max(0, base.minX + dx), base.maxX - minS)
            let ny = max(min(maxH, base.maxY + dy), base.minY + minS)
            r = CGRect(x: nx, y: base.minY, width: base.maxX - nx, height: ny - base.minY)
        case 3:
            let nx = max(min(maxW, base.maxX + dx), base.minX + minS)
            let ny = max(min(maxH, base.maxY + dy), base.minY + minS)
            r = CGRect(x: base.minX, y: base.minY, width: nx - base.minX, height: ny - base.minY)
        case 4:
            let nx = min(max(0, base.minX + dx), base.maxX - minS)
            r = CGRect(x: nx, y: base.minY, width: base.maxX - nx, height: base.height)
        case 5:
            let nx = max(min(maxW, base.maxX + dx), base.minX + minS)
            r = CGRect(x: base.minX, y: base.minY, width: nx - base.minX, height: base.height)
        case 6:
            let ny = min(max(0, base.minY + dy), base.maxY - minS)
            r = CGRect(x: base.minX, y: ny, width: base.width, height: base.maxY - ny)
        case 7:
            let ny = max(min(maxH, base.maxY + dy), base.minY + minS)
            r = CGRect(x: base.minX, y: base.minY, width: base.width, height: ny - base.minY)
        default:
            r = base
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
            if area.width > 1 { setupArea(area) }
        } catch {
            err = "读取失败：\(error.localizedDescription)"
        }
    }

    private func save() async {
        guard let img = image, baseFrame.width > 1, baseFrame.height > 1 else { return }
        saving = true
        defer { saving = false }

        // 方向摆正
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = 1
        let fixed = UIGraphicsImageRenderer(size: img.size, format: fmt).image { _ in
            img.draw(in: CGRect(origin: .zero, size: img.size))
        }

        // 按拖出来的框换算目标像素尺寸
        var w = fixed.size.width * (frame.width / baseFrame.width)
        var h = fixed.size.height * (frame.height / baseFrame.height)
        let maxSide: CGFloat = 8000
        let k = min(1, maxSide / max(w, h))
        w = max(16, (w * k).rounded())
        h = max(16, (h * k).rounded())

        let outFmt = UIGraphicsImageRendererFormat.default()
        outFmt.scale = 1
        let out = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: outFmt).image { _ in
            fixed.draw(in: CGRect(x: 0, y: 0, width: w, height: h))
        }

        let ext = item.fileExtension
        let data: Data?
        if ext == "png" {
            data = out.pngData()
        } else if ext == "heic" || ext == "heif" {
            data = out.jpegData(compressionQuality: 0.95)
        } else {
            data = out.jpegData(compressionQuality: 0.94)
        }
        guard let bytes = data else {
            err = "生成图片失败"
            return
        }
        do {
            try await SMBStore.shared.writeOverwrite(server: server, password: password, data: bytes, to: item.path)
            _ = CoverStore.shared.save(bytes, share: server.share, path: item.path)
            onSaved(out, bytes)
            dismiss()
        } catch {
            err = "保存失败：\(error.localizedDescription)"
        }
    }
}
