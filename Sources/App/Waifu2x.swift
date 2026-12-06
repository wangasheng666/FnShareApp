import Foundation
import UIKit
import CoreML
import CoreImage
import CoreImage.CIFilterBuiltins

/// 真·Waifu2x（Core ML）
/// 模型来自 imxieyi/waifu2x-ios 的 2 倍 anime 模型：输入 3×H×W 的 float 平面，输出分通道平面
/// 按 7 像素重叠分块推理，避免整页一次性进模型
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

    var available: Bool {
        lock.lock(); defer { lock.unlock() }
        return !cache.isEmpty || lastError == nil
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

    /// 2 倍放大，失败返回 nil 并给出原因
    func upscale(_ cg: CGImage, denoise: Int) -> (UIImage?, String) {
        guard let (model, inputName, outputName) = load(denoise: denoise) else {
            return (nil, lastError ?? "模型不可用")
        }
        let desc = model.modelDescription
        guard let inC = desc.inputDescriptionsByName[inputName]?.multiArrayConstraint,
              let outC = desc.outputDescriptionsByName[outputName]?.multiArrayConstraint,
              inC.shape.count >= 3, outC.shape.count >= 3 else {
            return (nil, "模型输入输出不是多通道数组")
        }
        let inH = inC.shape[inC.shape.count - 2].intValue
        let inW = inC.shape[inC.shape.count - 1].intValue
        let outH = outC.shape[outC.shape.count - 2].intValue
        let outW = outC.shape[outC.shape.count - 1].intValue
        let shrink = 7
        let coreW = max(16, inW - 2 * shrink)
        let coreH = max(16, inH - 2 * shrink)
        let borderX = max(0, outW - coreW * 2)
        let borderY = max(0, outH - coreH * 2)
        let halfX = borderX / 2
        let halfY = borderY / 2

        // 控制耗时/内存：源图最长边超过 1500 先缩一下
        var src = cg
        if max(cg.width, cg.height) > 1500, let small = resize(cg, maxSide: 1500) { src = small }
        let w = src.width, h = src.height
        guard w > 1, h > 1, let planes = rgbPlanes(src) else { return (nil, "取像素失败") }

        let outWImg = w * 2, outHImg = h * 2
        var out = [UInt8](repeating: 255, count: outWImg * outHImg * 4)

        let t0 = Date()
        var blocks = 0
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                autoreleasepool {
                    guard let input = makeInput(planes: planes, w: w, h: h,
                                                x: x, y: y, inW: inW, inH: inH, shrink: shrink) else { return }
                    guard let outArr = predict(model, inputName: inputName, outputName: outputName, input: input) else { return }
                    let ptr = outArr.dataPointer.bindMemory(to: Float.self, capacity: outArr.count)
                    let cw = min(coreW * 2, outWImg - x * 2)
                    let ch = min(coreH * 2, outHImg - y * 2)
                    for c in 0..<3 {
                        let planeBase = c * outH * outW
                        for oy in 0..<ch {
                            let dy = y * 2 + oy
                            let sy = oy + halfY
                            if sy >= outH { continue }
                            var dst = (dy * outWImg + x * 2) * 4 + c
                            var srcIdx = planeBase + sy * outW + halfX
                            for _ in 0..<cw {
                                let v = ptr[srcIdx]
                                out[dst] = UInt8(max(0, min(255, v * 255)))
                                srcIdx += 1
                                dst += 4
                            }
                        }
                    }
                    blocks += 1
                }
                x += coreW
            }
            y += coreH
        }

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
        return (UIImage(cgImage: outCG), "模型 \(inW)×\(inH) → \(outW)×\(outH)，\(blocks) 块，\(ms)ms")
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
        var i = 0
        for p in 0..<(w * h) {
            let o = p * 4
            r[i] = Float(bytes[o]) / 255.0
            g[i] = Float(bytes[o + 1]) / 255.0
            b[i] = Float(bytes[o + 2]) / 255.0
            i += 1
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
}
