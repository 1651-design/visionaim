
import Foundation
import CoreML
import UIKit
import Accelerate

/// YOLO26 端到端推理：输入 [1,3,S,S] float32，输出 [1,300,6]
/// 每行 = [x1,y1,x2,y2,conf,cls]，NMS 已内置在模型里
final class Yolo26 {
    struct Det {
        var x1: Float, y1: Float, x2: Float, y2: Float
        var conf: Float
        var cls: Int
        var cx: Float { (x1 + x2) * 0.5 }
        var cy: Float { (y1 + y2) * 0.5 }
        var w: Float { x2 - x1 }
        var h: Float { y2 - y1 }
    }

    // 手游模型类别（来自 ONNX metadata 的 names）
    static let names: [Int: String] = [
        0: "敌人", 1: "头部", 2: "队友", 3: "倒地",
        4: "人机", 5: "Capoo DFM", 6: "QQ Group: 286759789"
    ]
    static let clsEnemy = 0, clsHead = 1, clsTeam = 2, clsDown = 3, clsBot = 4

    private let model: MLModel
    private let inputName: String
    let imgsz: Int
    var confThreshold: Float = 0.35
    var targetClasses: Set<Int> = [0, 1]

    init?(modelURL: URL, imgsz: Int = 640) throws {
        let cfg = MLModelConfiguration()
        // 关键：用 ANE。CPU 上 640 要 600ms，ANE 上约 8-15ms
        cfg.computeUnits = .all
        cfg.allowLowPrecisionAccumulationOnGPU = true
        self.model = try MLModel(contentsOf: modelURL, configuration: cfg)
        self.imgsz = imgsz
        guard let d = model.modelDescription.inputDescriptionsByName.first else {
            return nil
        }
        self.inputName = d.key
    }

    /// letterbox 到 imgsz×imgsz，返回 (MLMultiArray, 比例, padX, padY)
    private func preprocess(_ image: CGImage) -> (MLMultiArray, Float, Float, Float)? {
        let S = imgsz
        let w = image.width, h = image.height
        let r = min(Float(S) / Float(h), Float(S) / Float(w))
        let nw = Int((Float(w) * r).rounded()), nh = Int((Float(h) * r).rounded())
        let px = (S - nw) / 2, py = (S - nh) / 2

        guard let arr = try? MLMultiArray(shape: [1, 3, NSNumber(value: S), NSNumber(value: S)],
                                          dataType: .float32) else { return nil }
        let p = arr.dataPointer.bindMemory(to: Float.self, capacity: 3 * S * S)
        // 填充 114/255
        let pad: Float = 114.0 / 255.0
        for i in 0..<(3 * S * S) { p[i] = pad }

        // 画到 S×S 的 RGBA 缓冲
        var buf = [UInt8](repeating: 0, count: S * S * 4)
        guard let ctx = CGContext(data: &buf, width: S, height: S,
                                  bitsPerComponent: 8, bytesPerRow: S * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: px, y: py, width: nw, height: nh))

        // RGBA -> CHW，归一化 /255
        for y in 0..<S {
            for x in 0..<S {
                let o = (y * S + x) * 4
                let idx = y * S + x
                p[idx]                 = Float(buf[o])     / 255.0  // R
                p[S * S + idx]         = Float(buf[o + 1]) / 255.0  // G
                p[2 * S * S + idx]     = Float(buf[o + 2]) / 255.0  // B
            }
        }
        return (arr, r, Float(px), Float(py))
    }

    func detect(_ image: CGImage) -> [Det] {
        guard let (arr, r, px, py) = preprocess(image) else { return [] }
        guard let input = try? MLDictionaryFeatureProvider(
            dictionary: [inputName: MLFeatureValue(multiArray: arr)]) else { return [] }
        guard let out = try? model.prediction(from: input) else { return [] }
        guard let feat = out.featureValue(for: out.featureNames.first!),
              let multi = feat.multiArrayValue else { return [] }

        let n = multi.shape[1].intValue      // 300
        let stride = multi.shape[2].intValue // 6
        let p = multi.dataPointer.bindMemory(to: Float.self,
                                             capacity: multi.count)
        let ow = Float(image.width), oh = Float(image.height)

        var dets: [Det] = []
        dets.reserveCapacity(32)
        for i in 0..<n {
            let b = i * stride
            let conf = p[b + 4]
            if conf < confThreshold { continue }
            let cls = Int(p[b + 5].rounded())
            if !targetClasses.contains(cls) { continue }

            // 反 letterbox
            var x1 = (p[b]     - px) / r
            var y1 = (p[b + 1] - py) / r
            var x2 = (p[b + 2] - px) / r
            var y2 = (p[b + 3] - py) / r
            x1 = min(max(x1, 0), ow - 1); x2 = min(max(x2, 0), ow - 1)
            y1 = min(max(y1, 0), oh - 1); y2 = min(max(y2, 0), oh - 1)
            if x2 - x1 < 2 || y2 - y1 < 2 { continue }
            dets.append(Det(x1: x1, y1: y1, x2: x2, y2: y2, conf: conf, cls: cls))
        }
        dets.sort { $0.conf > $1.conf }
        return dets
    }
}
