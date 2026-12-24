//
//  ScanRecord.swift
//  QRScanner
//
//  Created by 史冬亮 on 2026/8/14.
//

import Foundation

struct ScanRecord: Identifiable, Codable, Equatable {
    let id: UUID
    let content: String
    let timestamp: Date
    let source: ScanSource
    let symbology: String  // 码制类型
    /// 车架号的出入库方向：扫码时选择，未选（或非车架号）为 nil
    let direction: VINDirection?
    
    enum ScanSource: String, Codable {
        case camera = "相机"
        case photoLibrary = "相册"
    }

    /// 出入库方向
    enum VINDirection: String, Codable, CaseIterable, Identifiable {
        case inbound = "入库"
        case outbound = "出库"
        case transfer = "移库"
        case inspection = "电检"
        case maintenance = "维护"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .inbound: return "arrow.down.to.line"
            case .outbound: return "arrow.up.to.line"
            case .transfer: return "arrow.left.arrow.right"
            case .inspection: return "bolt.fill"
            case .maintenance: return "wrench.and.screwdriver.fill"
            }
        }
    }
    
    private static let sharedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        // 格式串只设置一次：原来每次取 formattedTime 都改它，会打断内部缓存，列表滚动和搜索都很慢
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()
    
    init(id: UUID = UUID(), content: String, timestamp: Date = Date(), source: ScanSource, symbology: String = "未知", direction: VINDirection? = nil) {
        self.id = id
        self.content = content
        self.timestamp = timestamp
        self.source = source
        self.symbology = symbology
        self.direction = direction
    }

    /// 从任意扫码内容里取出 17 位车架号：允许前后带 "VIN:"、空格、括号等噪声。
    /// 先按整串严格判定，再清洗出字母数字、找 17 位且不含 I/O/Q 的片段。
    static func vinInText(_ content: String) -> String? {
        if let exact = vinString(from: content) { return exact }

        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        let cleaned = String(content.uppercased().unicodeScalars.filter { allowed.contains($0) }.map(Character.init))
        let chars = Array(cleaned)
        guard chars.count >= 17 else { return nil }
        let banned: Set<Character> = ["I", "O", "Q"]
        var first: String?
        for start in 0...(chars.count - 17) {
            let candidate = String(chars[start..<(start + 17)])
            guard !candidate.contains(where: { banned.contains($0) }) else { continue }
            // 优先返回校验位正确的候选，避免长文本里第一个 17 位恰好是假 VIN
            if isValidCheckDigit(candidate) { return candidate }
            if first == nil { first = candidate }
        }
        return first
    }

    /// 第 9 位校验位（GB 16735 / 北美规则；唯一实现，VINOCR 共用）
    static func isValidCheckDigit(_ vin: String) -> Bool {
        let values: [Character: Int] = [
            "A": 1, "B": 2, "C": 3, "D": 4, "E": 5, "F": 6, "G": 7, "H": 8,
            "J": 1, "K": 2, "L": 3, "M": 4, "N": 5, "P": 7, "R": 9,
            "S": 2, "T": 3, "U": 4, "V": 5, "W": 6, "X": 7, "Y": 8, "Z": 9
        ]
        let weights = [8, 7, 6, 5, 4, 3, 2, 10, 0, 9, 8, 7, 6, 5, 4, 3, 2]
        guard vin.count == 17 else { return false }
        var sum = 0
        for (index, ch) in vin.enumerated() {
            let value: Int
            if let digit = ch.wholeNumberValue {
                value = digit
            } else if let mapped = values[ch] {
                value = mapped
            } else {
                return false
            }
            sum += value * weights[index]
        }
        let check = sum % 11
        let expected = check == 10 ? "X" : String(check)
        let checkIndex = vin.index(vin.startIndex, offsetBy: 8)
        return String(vin[checkIndex]) == expected
    }

    /// 完整车架号判定：17 位、字母数字、不含 I/O/Q（VIN 规范禁用），统一转大写
    static func vinString(from content: String) -> String? {
        let value = content.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard value.count == 17 else { return nil }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHJKLMNPRSTUVWXYZ0123456789")
        guard value.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return value
    }

    /// 车架号完整性校验：17 位、字符合法、校验位正确。
    /// 返回 nil 表示完整；否则返回一条可直接提示用户的缺失原因。
    static func incompleteReason(_ vin: String) -> String? {
        let value = vin.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if value.count != 17 {
            return "车架号不完整，应为 17 位（当前 \(value.count) 位），请重新扫描"
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHJKLMNPRSTUVWXYZ0123456789")
        guard value.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return "车架号有无效字符，请重新扫描"
        }
        guard isValidCheckDigit(value) else {
            return "车架号校验不正确，请重新扫描"
        }
        return nil
    }
    
    var formattedTime: String {
        ScanRecord.sharedFormatter.string(from: timestamp)
    }
    
    // 判断是二维码还是条形码
    var isBarcode: Bool {
        let barcodes = [
            "EAN-8", "EAN-13", "UPC-E", "Code 39", "Code 93", "Code 128",
            "Interleaved 2 of 5", "ITF14",
            "GS1 DataBar", "GS1 DataBar Limited", "GS1 DataBar Expanded"
        ]
        return barcodes.contains(symbology)
    }
    
    var typeIcon: String {
        if symbology.contains("车架号") { return "number.square" }
        return isBarcode ? "barcode" : "qrcode"
    }
    
    var typeName: String {
        if symbology.contains("车架号") { return "车架号" }
        return isBarcode ? "条形码" : "二维码"
    }
}
