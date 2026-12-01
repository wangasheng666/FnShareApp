import SwiftUI
import ObjectiveC
import MobileVLCKit

// MARK: - 抽帧工具

/// 让播放器把当前画面存成 JPEG。
/// 用运行时调用 `saveVideoSnapshotAt:withWidth:andHeight:`，不依赖具体版本的 Swift 签名，
/// 这样不同版本的 MobileVLCKit 都不会编译不过。
func fnSnapshotFrame(_ player: VLCMediaPlayer, to path: String,
                     width: Int = 1600, height: Int = 1600) -> Bool {
    let sel = NSSelectorFromString("saveVideoSnapshotAt:withWidth:andHeight:")
    guard let cls = object_getClass(player),
          let m = class_getInstanceMethod(cls, sel) else { return false }
    typealias Fn = @convention(c) (AnyObject, Selector, NSString, UInt32, UInt32) -> Void
    let fn = unsafeBitCast(method_getImplementation(m), to: Fn.self)
    try? FileManager.default.removeItem(atPath: path)
    fn(player, sel, path as NSString, UInt32(width), UInt32(height))
    return true
}

/// 等播放器把快照文件写出来（最多 timeout 秒），读到就返回图片
func fnWaitImage(_ path: String, timeout: Double = 2.5) -> UIImage? {
    let fm = FileManager.default
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if fm.fileExists(atPath: path),
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let img = UIImage(data: data) {
            return img
        }
        Thread.sleep(forTimeInterval: 0.05)
    }
    return nil
}

// MARK: - 手动提取封面面板

/// 打开某个视频 → 暂停画面 + 时间轴；拖到哪一帧，卡片封面就临时显示哪一帧；
/// 点「提取」把当前帧写成 JPEG：一份上传到共享目录的 `图片/`，一份镜像到手机 Documents/备份
struct CoverPickView: View {
    let server: ServerConfig
    let password: String
    let item: FileItem
    /// 拖动松手后的临时预览（卡片封面实时看效果）
    var onPreview: (UIImage?) -> Void = { _ in }
    /// 提取完成（保存到共享盘 + 手机备份）
    var onSaved: (UIImage) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller = VLCController()

    @State private var slider: Double = 0
    @State private var dragging = false
    @State private var ready = false
    @State private var busy = false
    @State private var note = "正在打开视频…"

    private var tmpPath: String {
        NSTemporaryDirectory() + "fn_cover_pick.jpg"
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            preview
            timeline
            Spacer(minLength: 0)
        }
        .background(FnColor.bg.ignoresSafeArea())
        .onAppear(perform: start)
        .onDisappear { controller.stop() }
        .onReceive(controller.$position) { p in
            if !dragging && !controller.isUserSeeking { slider = p }
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("手动提取封面")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(FnColor.ink)
                Text(item.name)
                    .font(.system(size: 11))
                    .foregroundStyle(FnColor.meta)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            Button("关闭") { dismiss() }
                .font(.system(size: 15))
                .foregroundStyle(FnColor.blueLight)
                .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.white)
    }

    /// 预览画面：铺满整个区域再裁掉溢出的部分（等于相册的「填充」）
    private var preview: some View {
        GeometryReader { g in
            let vs = controller.player.videoSize
            let vw = vs.width > 1 ? vs.width : 16
            let vh = vs.height > 1 ? vs.height : 9
            let scale = max(g.size.width / vw, g.size.height / vh)
            ZStack {
                Color.black
                VLCVideoView(player: controller.player)
                    .frame(width: vw * scale, height: vh * scale)
                if !ready {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: g.size.width, height: g.size.height)
        }
        .frame(height: 210)
        .clipped()
        .overlay(alignment: .bottomLeading) {
            Text(note)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.42), in: RoundedRectangle(cornerRadius: 6))
                .padding(8)
        }
    }

    private var timeline: some View {
        HStack(spacing: 8) {
            Text(controller.currentText)
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(FnColor.meta)
                .frame(width: 46, alignment: .leading)

            Slider(value: Binding(get: { slider }, set: { v in
                slider = v
                dragging = true
                controller.isUserSeeking = true
                // 拖动时直接把播放器钉到那个时间点：画面停在哪就是哪一帧
                controller.player.position = Float(v)
            }), in: 0...1, onEditingChanged: { editing in
                if !editing {
                    dragging = false
                    controller.player.position = Float(slider)
                    // 松手后等一下让解码器把这一帧画出来，再抓图给卡片当临时封面
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
                        controller.isUserSeeking = false
                        capturePreview()
                    }
                }
            })
            .tint(FnColor.blue)
            .disabled(!ready)

            Text(controller.totalText)
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(FnColor.meta)
                .frame(width: 46, alignment: .trailing)

            Button { extract() } label: {
                Text("提取")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 60, height: 32)
                    .background(FnColor.blue, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(!ready || busy)
            .opacity((!ready || busy) ? 0.45 : 1)
        }
        .padding(.horizontal, 12)
        .padding(.top, 14)
    }

    // MARK: - 动作

    private func start() {
        guard let url = FnUtils.smbURL(server: server, path: item.path, password: password) else {
            note = "路径无效"
            return
        }
        // 先让它跑起来（VLC 只有解码后才出画面），随即暂停到开头
        controller.open(url, autoplay: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            controller.player.pause()
            controller.player.position = 0
            slider = 0
            ready = true
            note = "拖动时间轴选画面，点「提取」保存"
        }
    }

    private func capturePreview() {
        let path = tmpPath
        let player = controller.player
        DispatchQueue.global(qos: .userInitiated).async {
            guard fnSnapshotFrame(player, to: path), let img = fnWaitImage(path) else { return }
            DispatchQueue.main.async { onPreview(img) }
        }
    }

    private func extract() {
        guard ready, !busy else { return }
        busy = true
        note = "正在提取画面…"
        let path = tmpPath
        let player = controller.player
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = fnSnapshotFrame(player, to: path)
            let img = ok ? fnWaitImage(path) : nil
            DispatchQueue.main.async {
                guard let img else {
                    busy = false
                    note = "提取失败，请重试"
                    return
                }
                onPreview(img)
                Task { await save(img) }
            }
        }
    }

    private func save(_ img: UIImage) async {
        guard let data = img.jpegData(compressionQuality: 0.92) else {
            busy = false
            note = "图片编码失败"
            return
        }
        let dir = FnUtils.parentPath(item.path)
        let framesDir = (dir == "/" || dir.isEmpty) ? "/图片" : FnUtils.join(dir, "图片")
        let base = (FnUtils.fileName(item.path) as NSString).deletingPathExtension
        let target = FnUtils.join(framesDir, base + ".jpg")

        var msg = "已保存：图片/\(base).jpg"
        do {
            let dirExists = await SMBStore.shared.exists(server: server, password: password, path: framesDir)
            if !dirExists {
                try await SMBStore.shared.createFolder(server: server, password: password, path: framesDir)
            }
            try await SMBStore.shared.write(server: server, password: password, data: data, to: target)
        } catch {
            msg = "共享盘写入失败（可能没有权限），只存到手机备份"
        }

        // 手机备份：和「更新」扫描落盘的位置完全一致（Documents/备份/共享名/.../图片/xxx.jpg）
        CoverStore.shared.save(data, share: server.share, path: target)
        ImageCache.shared.store(img, for: "cover:" + server.share + ":" + item.path)

        note = msg
        busy = false
        onSaved(img)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { dismiss() }
    }
}
