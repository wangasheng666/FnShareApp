import Foundation
import Photos
import UIKit

/// 把 NAS 上的文件「下载到手机」的落盘 / 存相册逻辑
enum FnDownload {

    /// 存到「文件」App 里的位置：我的 iPhone › 飞牛共享 › 下载 › <当前文件夹名>
    static var rootDir: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("下载", isDirectory: true)
    }

    /// 目标路径：同名文件已存在时自动加 (2)、(3)…，绝不覆盖手机里已有的文件
    static func destination(for name: String, folder: String?) -> URL {
        let fm = FileManager.default
        var dir = rootDir
        let f = sanitize(folder ?? "")
        if !f.isEmpty { dir = dir.appendingPathComponent(f, isDirectory: true) }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let ns = name as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        var url = dir.appendingPathComponent(name)
        var n = 2
        while fm.fileExists(atPath: url.path) {
            let newName = ext.isEmpty ? "\(base)(\(n))" : "\(base)(\(n)).\(ext)"
            url = dir.appendingPathComponent(newName)
            n += 1
            if n > 999 { break }
        }
        return url
    }

    /// 文件夹名里的非法字符换成下划线
    static func sanitize(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|")
        return s.components(separatedBy: bad).joined(separator: "_").trimmingCharacters(in: .whitespaces)
    }

    /// 存进系统相册（只要「添加」权限）。图片解码失败（比如某些 webp/heic）时先转成 JPEG 再存
    static func saveToPhotos(_ url: URL, isVideo: Bool) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(domain: "FnDownload", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "没有相册写入权限：设置 › 飞牛共享 › 照片 › 允许添加照片"])
        }

        func add(_ u: URL) async throws {
            try await PHPhotoLibrary.shared().performChanges {
                if isVideo {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: u)
                } else {
                    PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: u)
                }
            }
        }

        do {
            try await add(url)
        } catch {
            guard !isVideo else { throw error }
            // 兜底：相册不认这个格式时，转一张 JPEG 再存
            guard let img = UIImage(contentsOfFile: url.path),
                  let jpeg = img.jpegData(compressionQuality: 0.92) else { throw error }
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("photo_\(UUID().uuidString).jpg")
            try jpeg.write(to: tmp)
            defer { try? FileManager.default.removeItem(at: tmp) }
            try await add(tmp)
        }
    }
}
