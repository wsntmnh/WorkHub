//
//  VINOCR.swift
//  QRScanner
//
//  车架号（钢印 / 铭牌）文字识别
//  低对比、竖排、带反光的钢印打刻字，用条码识别拿不到，这里走 Vision 文字识别：
//  多方向旋转 + 增强对比 + 17 位窗口比对（含校验位）挑最可信的一条。
//

import Foundation
import UIKit
import Vision
import CoreImage

enum VINOCR {

    /// 识别图片里的 17 位车架号，识别不到返回 nil
    static func recognizeVin(in image: UIImage, completion: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let vin = recognizeSync(image)
            DispatchQueue.main.async { completion(vin) }
        }
    }

    // MARK: - 主流程

    private static func recognizeSync(_ image: UIImage) -> String? {
        guard let base = normalizedCGImage(image, maxDimension: 1800) else { return nil }

        var variants: [CGImage] = [base]
        if let boosted = boosted(base) { variants.append(boosted) }

        var best: (vin: String, score: Int)?
        for variant in variants {
            for degrees in [0, 90, 270, 180] {
                guard let rotated = rotate(variant, degrees: CGFloat(degrees)) else { continue }
                for (text, confidence) in recognizeLines(rotated) {
                    for candidate in candidates(in: text) {
                        let score = candidate.score + Int(confidence * 3)
                        if best == nil || score > best!.score {
                            best = (candidate.vin, score)
                        }
                    }
                }
            }
        }

        guard let best, best.score >= 10 else { return nil }
        return best.vin
    }

    // MARK: - Vision 文字识别

    private static func recognizeLines(_ cgImage: CGImage) -> [(String, Float)] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]

        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }

        var results: [(String, Float)] = []
        let observations = request.results ?? []
        for observation in observations {
            for candidate in observation.topCandidates(3) {
                let text = candidate.string
                if !text.isEmpty {
                    results.append((text, candidate.confidence))
                }
            }
        }
        // 钢印常被反光切成两段：把同一张图的所有行拼起来再找一次
        let joined = observations.compactMap { $0.topCandidates(1).first?.string }.joined()
        if !joined.isEmpty {
            let maxConfidence = observations.map { $0.confidence }.max() ?? 0
            results.append((joined, maxConfidence))
        }
        return results
    }

    // MARK: - 实时取景用

    struct Match {
        let vin: String
        let score: Int
    }

    /// 一段文字里最可信的车架号（实时取景每帧调用）
    static func bestMatch(in text: String) -> Match? {
        candidates(in: text).first.map { Match(vin: $0.vin, score: $0.score) }
    }

    // MARK: - 候选车架号

    private struct Candidate {
        let vin: String
        let score: Int
    }

    /// 在一段文字里滑动 17 位窗口，按字符合法性 / 校验位 / 结构打分
    private static func candidates(in text: String) -> [Candidate] {
        let upper = text.uppercased()
        // 钢印里 0/O、1/I、0/Q 很容易混，两种读法都试
        let mappings: [[Character: Character]] = [
            [:],
            ["O": "0", "I": "1", "Q": "0"]
        ]

        var found: [String: Int] = [:]
        for mapping in mappings {
            let chars: [Character] = upper.compactMap { ch in
                if ch.isLetter || ch.isNumber {
                    return mapping[ch] ?? ch
                }
                return nil
            }
            guard chars.count >= 17 else { continue }
            for start in 0...(chars.count - 17) {
                let vin = String(chars[start..<(start + 17)])
                guard isVINCharSet(vin) else { continue }
                var score = 10
                if ScanRecord.isValidCheckDigit(vin) { score += 6 }
                if vin.suffix(6).allSatisfy({ $0.isNumber }) { score += 2 }
                if start == 0 { score += 1 }
                found[vin] = max(found[vin] ?? 0, score)
            }
        }

        var sorted = found.map { Candidate(vin: $0.key, score: $0.value) }
            .sorted { $0.score > $1.score }
        // 最好的候选校验位不对时，试一次单字纠错；纠正后分数 15，
        // 低于自然有效的 16，仍需连续两次读到同一个号才放行。
        if let top = sorted.first, !ScanRecord.isValidCheckDigit(top.vin),
           let corrected = correctedVIN(top.vin) {
            sorted.insert(Candidate(vin: corrected, score: 15), at: 0)
        }
        return sorted
    }

    /// 校验位纠错：最好的候选如果校验位不对，试着把单个字符换成钢印 OCR
    /// 常见的混淆字（5↔S、8↔B、2↔Z、6↔G），换完校验位对得上才认。
    /// 校验位是 1/11 的强校验，单个换字能对上基本就是认错了那一位；
    /// 纠正后的分数给 15（低于自然有效的 16），需要连续两次读到同一个号才放行。
    private static func correctedVIN(_ vin: String) -> String? {
        let confusions: [Character: Character] = [
            "5": "S", "S": "5",
            "8": "B", "B": "8",
            "2": "Z", "Z": "2",
            "6": "G", "G": "6",
        ]
        let chars = Array(vin)
        for i in chars.indices {
            guard let alt = confusions[chars[i]] else { continue }
            var fixed = chars
            fixed[i] = alt
            let candidate = String(fixed)
            guard isVINCharSet(candidate) else { continue }
            if ScanRecord.isValidCheckDigit(candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func isVINCharSet(_ vin: String) -> Bool {
        let allowed = Set("ABCDEFGHJKLMNPRSTUVWXYZ0123456789")
        return vin.allSatisfy { allowed.contains($0) }
    }

    // MARK: - 图像预处理

    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// 统一方向 + 限制边长，避免 12MP 原图跑 8 次 OCR
    private static func normalizedCGImage(_ image: UIImage, maxDimension: CGFloat) -> CGImage? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let longest = max(image.size.width, image.size.height)
        let scale = min(1, maxDimension / longest)
        let target = CGSize(width: image.size.width * scale, height: image.size.height * scale)

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        let normalized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return normalized.cgImage
    }

    /// 去色 + 拉对比 + 锐化：把钢印的低对比笔画拉出来
    private static func boosted(_ cgImage: CGImage) -> CGImage? {
        let input = CIImage(cgImage: cgImage)
        let controls = CIFilter(name: "CIColorControls", parameters: [
            kCIInputImageKey: input,
            kCIInputSaturationKey: 0.0,
            kCIInputContrastKey: 2.1,
            kCIInputBrightnessKey: 0.02
        ])?.outputImage
        let sharpened = controls.flatMap {
            CIFilter(name: "CIUnsharpMask", parameters: [
                kCIInputImageKey: $0,
                kCIInputRadiusKey: 2.4,
                kCIInputIntensityKey: 1.1
            ])?.outputImage
        }
        guard let output = sharpened else { return nil }
        return ciContext.createCGImage(output, from: output.extent)
    }

    private static func rotate(_ cgImage: CGImage, degrees: CGFloat) -> CGImage? {
        if degrees == 0 { return cgImage }
        let radians = degrees * .pi / 180
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        let swap = degrees == 90 || degrees == 270
        let newWidth = Int(swap ? height : width)
        let newHeight = Int(swap ? width : height)

        guard let context = CGContext(
            data: nil,
            width: newWidth,
            height: newHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }

        context.interpolationQuality = .high
        context.translateBy(x: CGFloat(newWidth) / 2, y: CGFloat(newHeight) / 2)
        context.rotate(by: radians)
        context.draw(cgImage, in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
        return context.makeImage()
    }
}
