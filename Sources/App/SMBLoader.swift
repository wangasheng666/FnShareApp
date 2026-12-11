import Foundation
import AVFoundation
import UniformTypeIdentifiers

/// 给 AVPlayer（系统硬解）直接喂 SMB 字节流。
/// 之前 AVPlayer 只能靠飞牛 HTTP 直链 + FnDirectLoader 补 header，那条路一超时就退回 VLC 软解；
/// 这里把同一个「拦截器」换成 AMSMB2 的区间读取，MP4 就能不依赖 HTTP 走硬解。
/// 能被「立刻叫停」的加载器：切集时要让旧片源的读马上收手，不能等它把手上那块读完
protocol FnCancelableLoader: AnyObject {
    func cancel()
}

final class FnSMBLoader: NSObject, AVAssetResourceLoaderDelegate, FnCancelableLoader {

    static let scheme = "fnsmb"
    /// 面板上用来显示真实取流状态（读了多少、从哪读）
    static var diag = ""

    private let server: ServerConfig
    private let password: String
    private let path: String
    private let fileSize: Int64
    /// 这块片源在本机缓存里的键：读之前先看磁盘，读回来顺手写进磁盘
    private let cacheKey: String
    /// 串行队列：AVPlayer 会同时发多条 request，串行保证 SMB 侧不会被打爆
    private let work = DispatchQueue(label: "fn.smb.serve")
    /// 被切集/退出叫停后就彻底不再读
    private var _cancelled = false
    private let cancelLock = NSLock()

    var cancelled: Bool {
        cancelLock.lock(); defer { cancelLock.unlock() }
        return _cancelled
    }

    func cancel() {
        cancelLock.lock()
        _cancelled = true
        cancelLock.unlock()
    }

    init(server: ServerConfig, password: String, path: String, size: Int64) {
        self.server = server
        self.password = password
        self.path = path
        self.fileSize = max(0, size)
        self.cacheKey = FnSMBByteCache.key(server: server, path: path, size: size)
        super.init()
    }

    static func makeAsset(server: ServerConfig, password: String, path: String,
                          size: Int64) -> (AVURLAsset, FnSMBLoader) {
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = "smb"
        comps.path = path.hasPrefix("/") ? path : "/" + path
        let fake = comps.url ?? URL(string: "\(scheme)://smb/\(path)")!
        let asset = AVURLAsset(url: fake)
        let loader = FnSMBLoader(server: server, password: password, path: path, size: size)
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "fn.smb.loader"))
        return (asset, loader)
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        work.async { [weak self] in self?.serve(loadingRequest) }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        // 拖动/跳集时系统会撤销旧请求，这里不额外处理
    }

    private func serve(_ req: AVAssetResourceLoadingRequest) {
        // contentInformationRequest 和 dataRequest 必须都填，只填一个系统会一直等
        if let info = req.contentInformationRequest {
            info.contentLength = fileSize
            if let ut = UTType(filenameExtension: (path as NSString).pathExtension) {
                info.contentType = ut.identifier
            } else {
                info.contentType = "public.mpeg-4"
            }
            info.isByteRangeAccessSupported = true
        }

        guard let dr = req.dataRequest else {
            if !req.isFinished && !req.isCancelled { req.finishLoading() }
            return
        }

        var offset = dr.requestedOffset
        var remaining: Int64 = dr.requestsAllDataToEndOfResource
            ? max(0, fileSize - offset)
            : Int64(dr.requestedLength)

        while remaining > 0 && !req.isCancelled && !req.isFinished && !cancelled {
            let chunk = min(remaining, Int64(Self.chunkSize))
            guard let piece = read(offset: offset, length: Int(chunk)), !piece.isEmpty else {
                req.finishLoading(with: NSError(domain: "fn.smb", code: -1,
                                                userInfo: [NSLocalizedDescriptionKey: "SMB 读取失败 @\(offset)"]))
                return
            }
            dr.respond(with: piece)
            offset += Int64(piece.count)
            remaining -= Int64(piece.count)
            if Int64(piece.count) < chunk { break }
        }
        if !req.isCancelled && !req.isFinished { req.finishLoading() }
    }

    /// 1MB 一块：AVPlayer 的 loader 等不了太久，块太大就是「请求超时」的根源
    private static let chunkSize = 1_048_576

    private func read(offset: Int64, length: Int) -> Data? {
        if cancelled { return nil }
        // 本机缓存命中：直接从磁盘出，不碰 NAS（浅灰区域拖动就是这条捷径）
        if let hit = FnSMBByteCache.shared.readCached(key: cacheKey, at: offset, want: Int64(length)) {
            return hit
        }
        let sem = DispatchSemaphore(value: 0)
        var out: Data?
        let s = server, p = password, f = path
        Task {
            out = try? await SMBStore.shared.readRange(server: s, password: p, path: f,
                                                       offset: UInt64(max(0, offset)),
                                                       length: max(1, length),
                                                       lane: .play)
            sem.signal()
        }
        // 4 秒还没回来就放弃：切集时不能为了旧流这一块让新流排在后面等 15 秒
        _ = sem.wait(timeout: .now() + 4)
        if let o = out, !o.isEmpty {
            FnSMBLoader.diag = "SMB \(o.count)B @\(offset)"
            FnSMBByteCache.shared.store(key: cacheKey, at: offset, data: o)
        } else {
            FnSMBLoader.diag = "SMB 无数据 @\(offset)+\(length)"
        }
        return out
    }
}
