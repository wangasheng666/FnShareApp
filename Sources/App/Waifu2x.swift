import Foundation
import UIKit
import CoreML
import CoreImage
import CoreImage.CIFilterBuiltins

/// 真·Waifu2x（Core ML）
/// 模型来自 imxieyi/waifu2x-ios 的 2 倍 anime 模型：输入 3×156×156 float32（142 有效区 + 7px 边）
/// 输出 conv7 = 3×284×284，正好是有效区 2 倍。按 142 步进分块，边缘取样做钳位
final class FnWaifu2x {

    static let shared = FnWaifu2x()

    private let lock = NSLock()
    private var cache: [Int: MLModel] = [:]
    private var featureNames: [Int: (String, String)] = [:]
    private(set) var lastError: String?

    static func modelName(denoise: Int) -> String {
        switch denoise {
        case 0: return "up_anime_scale2x_model"
        case 1: return "up_anime_noise1_scale2x_model"
        case 2: return "up_anime_noise2_scale2x_model"
        default: return "up_anime_noise3_scale2x_model"
        }
    }

    private func load(denoise: Int) -> (MLModel, String, String)? {
        let level = min(3, max(0, denoise))
        lock.lock()
        if let m = cache[level], let n = featureNames[level] {
            lock.unlock()
            return (m, n.0, n.1)
        }
        lock.unlock()

        let name = FnWaifu2x.modelName(denoise: level)
        guard let url = Bundle.main.url(forResource: name, withExtension: "mlmodelc") else {
            lock.lock(); lastError = "包里没有 \(name).mlmodelc"; lock.unlock()
            return nil
        }
        do {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = .all
            let m = try MLModel(contentsOf: url, configuration: cfg)
            let inputName = m.modelDescription.inputDescriptionsByName.keys.first ?? "input"
            let outputName = m.modelDescription.outputDescriptionsByName.keys.first ?? "conv7"
            lock.lock()
            cache[level] = m
            featureNames[level] = (inputName, outputName)
            lastError = nil
            lock.unlock()
            return (m, inputName, outputName)
        } catch {
            lock.lock(); lastError = "加载模型失败：\(error.localizedDescription)"; lock.unlock()
            return nil
        }
    }

    static var statusText: String {
        let e = FnWaifu2x.shared.lastError
        return e ?? "就绪（2 倍 anime，降噪 0–3）"
    }

    private let runLock = NSLock()

    /// 2 倍放大，失败返回 nil 并给出原因。务必在后台线程调用
    /// 内部串行（同一时刻只跑一个推理）：预读会同时排进来好几页，
    /// 并发跑 ANE 反而互相抢资源、发热、变慢，还容易内存峰值炸掉
    func upscale(_ cg: CGImage, denoise: Int) -> (UIImage?, String) {
        runLock.lock()
        defer { runLock.unlock() }
        return upscaleLocked(cg, denoise: denoise)
    }

    private func upscaleLocked(_ cg: CGImage, denoise: Int) -> (UIImage?, String) {
        guard let (model, inputName, outputName) = load(denoise: denoise) else {
            return (nil, lastError ?? "模型不可用")
        }
        let desc = model.modelDescription
        guard let inC = desc.inputDescriptionsByName[inputName]?.multiArrayConstraint,
              inC.shape.count >= 3 else {
            return (nil, "模型输入不是多通道数组")
        }
        let inH = inC.shape[inC.shape.count - 2].intValue
        let inW = inC.shape[inC.shape.count - 1].intValue
        let shrink = 7
        let coreW = max(16, inW - 2 * shrink)
        let coreH = max(16, inH - 2 * shrink)

        // 控制耗时/内存：改按「像素总量」限制（原来是按最长边 1500）
        // 条漫是 640×3733 这种 1:6 的长条，按最长边缩会把宽度压到 257，2 倍后也才 514，
        // 摊满 1179 宽的屏就糊了。按像素总量限制能保住原始宽度，AI 超分才有效果。
        var src = cg
        let budget = 5_000_000.0
        if Double(cg.width) * Double(cg.height) > budget, let small = resize(cg, maxPixels: budget) {
            src = small
        }
        let w = src.width, h = src.height
        guard w > 1, h > 1, let planes = rgbPlanes(src) else { return (nil, "取像素失败") }

        let outWImg = w * 2, outHImg = h * 2
        var out = [UInt8](repeating: 255, count: outWImg * outHImg * 4)

        let t0 = Date()
        var blocks = 0
        var blockOutW = coreW * 2
        var blockOutH = coreH * 2
        var halfX = 0
        var halfY = 0

        var y = 0
        while y < h {
            var x = 0
            while x < w {
                let gx = x, gy = y
                autoreleasepool {
                    guard let input = makeInput(planes: planes, w: w, h: h,
                                                x: gx, y: gy, inW: inW, inH: inH, shrink: shrink) else { return }
                    guard let outArr = predict(model, inputName: inputName, outputName: outputName, input: input) else { return }
                    let shape = outArr.shape
                    if blocks == 0, shape.count >= 2 {
                        blockOutH = shape[shape.count - 2].intValue
                        blockOutW = shape[shape.count - 1].intValue
                        halfX = max(0, blockOutW - coreW * 2) / 2
                        halfY = max(0, blockOutH - coreH * 2) / 2
                    }
                    let cw = min(coreW * 2, outWImg - gx * 2)
                    let ch = min(coreH * 2, outHImg - gy * 2)
                    let isDouble = (outArr.dataType == .double)
                    if isDouble {
                        let ptr = outArr.dataPointer.bindMemory(to: Double.self, capacity: outArr.count)
                        for c in 0..<3 {
                            let planeBase = c * blockOutH * blockOutW
                            for oy in 0..<ch {
                                let sy = oy + halfY
                                if sy >= blockOutH { continue }
                                var dst = ((gy * 2 + oy) * outWImg + gx * 2) * 4 + c
                                var srcIdx = planeBase + sy * blockOutW + halfX
                                for _ in 0..<cw {
                                    let v = ptr[srcIdx] * 255
                                    out[dst] = UInt8(max(0, min(255, v)))
                                    srcIdx += 1
                                    dst += 4
                                }
                            }
                        }
                    } else {
                        let ptr = outArr.dataPointer.bindMemory(to: Float.self, capacity: outArr.count)
                        for c in 0..<3 {
                            let planeBase = c * blockOutH * blockOutW
                            for oy in 0..<ch {
                                let sy = oy + halfY
                                if sy >= blockOutH { continue }
                                var dst = ((gy * 2 + oy) * outWImg + gx * 2) * 4 + c
                                var srcIdx = planeBase + sy * blockOutW + halfX
                                for _ in 0..<cw {
                                    let v = ptr[srcIdx] * 255
                                    out[dst] = UInt8(max(0, min(255, v)))
                                    srcIdx += 1
                                    dst += 4
                                }
                            }
                        }
                    }
                    blocks += 1
                }
                x += coreW
            }
            y += coreH
        }

        guard blocks > 0 else { return (nil, "没有跑出任何分块") }
        guard let provider = CGDataProvider(data: Data(out) as CFData),
              let outCG = CGImage(width: outWImg, height: outHImg, bitsPerComponent: 8,
                                  bitsPerPixel: 32, bytesPerRow: outWImg * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true,
                                  intent: .defaultIntent) else {
            return (nil, "输出图生成失败")
        }
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        return (UIImage(cgImage: outCG), "输入 \(inW)×\(inH)，输出块 \(blockOutW)×\(blockOutH)，\(blocks) 块，\(ms)ms")
    }

    private func predict(_ model: MLModel, inputName: String, outputName: String, input: MLMultiArray) -> MLMultiArray? {
        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: input)]) else {
            return nil
        }
        guard let result = try? model.prediction(from: provider),
              let arr = result.featureValue(for: outputName)?.multiArrayValue else {
            return nil
        }
        return arr
    }

    private func makeInput(planes: [[Float]], w: Int, h: Int,
                           x: Int, y: Int, inW: Int, inH: Int, shrink: Int) -> MLMultiArray? {
        guard let arr = try? MLMultiArray(shape: [3, NSNumber(value: inH), NSNumber(value: inW)],
                                          dataType: .float32) else { return nil }
        let ptr = arr.dataPointer.bindMemory(to: Float.self, capacity: arr.count)
        let planeSize = inH * inW
        for c in 0..<3 {
            let plane = planes[c]
            let base = c * planeSize
            for i in 0..<inH {
                var sy = y - shrink + i
                if sy < 0 { sy = 0 }
                if sy >= h { sy = h - 1 }
                let rowBase = sy * w
                var idx = base + i * inW
                for j in 0..<inW {
                    var sx = x - shrink + j
                    if sx < 0 { sx = 0 }
                    if sx >= w { sx = w - 1 }
                    ptr[idx] = plane[rowBase + sx]
                    idx += 1
                }
            }
        }
        return arr
    }

    private func rgbPlanes(_ cg: CGImage) -> [[Float]]? {
        let w = cg.width, h = cg.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = bytes.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var r = [Float](repeating: 0, count: w * h)
        var g = [Float](repeating: 0, count: w * h)
        var b = [Float](repeating: 0, count: w * h)
        for p in 0..<(w * h) {
            let o = p * 4
            r[p] = Float(bytes[o]) / 255.0
            g[p] = Float(bytes[o + 1]) / 255.0
            b[p] = Float(bytes[o + 2]) / 255.0
        }
        return [r, g, b]
    }

    private func resize(_ cg: CGImage, maxSide: CGFloat) -> CGImage? {
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let scale = maxSide / max(w, h)
        guard scale < 1 else { return cg }
        let img = CIImage(cgImage: cg)
        let f = CIFilter.lanczosScaleTransform()
        f.inputImage = img
        f.scale = Float(scale)
        f.aspectRatio = 1
        guard let out = f.outputImage else { return nil }
        return CIContext().createCGImage(out, from: out.extent)
    }

    /// 按像素总量缩（保住长宽比，不按最长边一刀切）
    private func resize(_ cg: CGImage, maxPixels: Double) -> CGImage? {
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        guard w > 1, h > 1 else { return cg }
        let scale = sqrt(maxPixels / (Double(w) * Double(h)))
        guard scale < 1 else { return cg }
        let img = CIImage(cgImage: cg)
        let f = CIFilter.lanczosScaleTransform()
        f.inputImage = img
        f.scale = Float(scale)
        f.aspectRatio = 1
        guard let out = f.outputImage else { return nil }
        return CIContext().createCGImage(out, from: out.extent)
    }
}
