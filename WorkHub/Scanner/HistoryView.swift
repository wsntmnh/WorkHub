//
//  HistoryView.swift
//  QRScanner
//
//  Created by 史冬亮 on 2026/8/14.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct HistoryView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var historyManager = HistoryManager.shared
    @State private var showClearConfirm = false
    @State private var copiedId: UUID?
    @State private var searchText = ""

    private var filteredRecords: [ScanRecord] {
        historyManager.searchRecords(query: searchText)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(.systemGroupedBackground).ignoresSafeArea()

                VStack(spacing: 0) {
                    SearchBar(text: $searchText)
                        .padding(.horizontal)
                        .padding(.top, 8)
                        .padding(.bottom, 8)

                    if filteredRecords.isEmpty {
                        VStack(spacing: 16) {
                            Image(systemName: searchText.isEmpty ? "barcode.viewfinder" : "magnifyingglass")
                                .font(.system(size: 60))
                                .foregroundColor(.gray.opacity(0.5))
                            Text(searchText.isEmpty ? "暂无扫描记录" : "未找到匹配记录")
                                .font(.system(size: 16))
                                .foregroundColor(.gray)
                        }
                        .frame(maxHeight: .infinity)
                    } else {
                        List {
                            ForEach(filteredRecords) { record in
                                RecordRow(record: record, copiedId: $copiedId)
                            }
                            .onDelete { indexSet in
                                let toDelete = indexSet.map { filteredRecords[$0] }
                                for record in toDelete {
                                    historyManager.deleteRecord(record)
                                }
                            }

                            if searchText.isEmpty {
                                Section {
                                    Button(role: .destructive) {
                                        showClearConfirm = true
                                    } label: {
                                        HStack {
                                            Spacer()
                                            Text("清空所有记录")
                                            Spacer()
                                        }
                                    }
                                }
                            }
                        }
                        .listStyle(.insetGrouped)
                    }
                }
            }
            .navigationTitle("扫描历史")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") {
                        dismiss()
                    }
                }
            }
            .alert("确认清空", isPresented: $showClearConfirm) {
                Button("取消", role: .cancel) {}
                Button("清空", role: .destructive) {
                    historyManager.clearAllRecords()
                }
            } message: {
                Text("此操作不可撤销，确定要清空所有扫描记录吗？")
            }
        }
    }
}

struct SearchBar: UIViewRepresentable {
    @Binding var text: String

    func makeUIView(context: Context) -> UISearchBar {
        let searchBar = UISearchBar()
        searchBar.delegate = context.coordinator
        searchBar.placeholder = "搜索内容、日期或码制..."
        searchBar.searchBarStyle = .minimal
        searchBar.autocapitalizationType = .none
        searchBar.autocorrectionType = .no
        searchBar.returnKeyType = .search
        searchBar.enablesReturnKeyAutomatically = false
        return searchBar
    }

    func updateUIView(_ uiView: UISearchBar, context: Context) {
        // 修复：仅在文本真正变化时赋值，避免 SwiftUI 重绘打断输入、导致光标跳动或中文组词中断
        if uiView.text != text {
            uiView.text = text
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject, UISearchBarDelegate {
        let parent: SearchBar

        init(_ parent: SearchBar) {
            self.parent = parent
        }

        func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
            parent.text = searchText
        }

        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
            searchBar.resignFirstResponder()
        }
    }
}

struct RecordRow: View {
    let record: ScanRecord
    @Binding var copiedId: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(record.content)
                    .font(.system(size: 15))
                    .lineLimit(3)
                    .foregroundColor(.primary)

                Spacer()

                if copiedId == record.id {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.system(size: 18))
                        .transition(.scale.combined(with: .opacity))
                }
            }

            HStack(spacing: 8) {
                Label(record.symbology, systemImage: record.typeIcon)
                    .font(.system(size: 11))
                    .foregroundColor(record.isBarcode ? .orange : .blue)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (record.isBarcode ? Color.orange : Color.blue)
                            .opacity(0.12)
                    )
                    .clipShape(Capsule())

                Label(record.source.rawValue, systemImage: record.source == .camera ? "camera.fill" : "photo.fill")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.gray.opacity(0.12))
                    .clipShape(Capsule())

                if let direction = record.direction {
                    Label(direction.rawValue, systemImage: direction.icon)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(direction == .inbound ? .green : .orange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background((direction == .inbound ? Color.green : Color.orange).opacity(0.12))
                        .clipShape(Capsule())
                }

                Text(record.formattedTime)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)

                Spacer()
            }
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                HistoryManager.shared.deleteRecord(record)
            } label: {
                Label("删除", systemImage: "trash")
            }

            Button {
                HistoryManager.shared.copyToClipboard(record.content)
                withAnimation(.spring(response: 0.3)) {
                    copiedId = record.id
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    withAnimation {
                        copiedId = nil
                    }
                }
            } label: {
                Label("复制", systemImage: "doc.on.doc")
            }
            .tint(.blue)
        }
    }
}


// MARK: - 今日数据

/// 点扫码页左上角「今日已扫」弹出的今日数据：选品牌 → 总数 + 各方向小计 + 今日记录列表（时间倒序）。
/// 记录行复用 RecordRow，左滑可复制、删除。
struct TodaySummaryView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var historyManager = HistoryManager.shared
    @State private var copiedId: UUID?
    @State private var userBrands: [String: String] = [:]
    @State private var selectedBrand = "全部"

    private var todayRecords: [ScanRecord] {
        historyManager.records
            .filter { Calendar.current.isDateInToday($0.timestamp) }
            .sorted { $0.timestamp > $1.timestamp }
    }

    /// 一条记录的品牌名；不是车架号或认不出归到「未归类」
    private func brand(of record: ScanRecord) -> String {
        BrandLookup.brandName(of: record.content, userBrands: userBrands) ?? "未归类"
    }

    /// 今日各品牌条数（按条数降序），含「未归类」
    private var brandCounts: [(brand: String, count: Int)] {
        var counts: [String: Int] = [:]
        for record in todayRecords {
            counts[brand(of: record), default: 0] += 1
        }
        return counts
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .map { (brand: $0.key, count: $0.value) }
    }

    /// 品牌选项：全部 + 今日出现的品牌（带条数）
    private var brandOptions: [(brand: String, count: Int)] {
        [("全部", todayRecords.count)] + brandCounts
    }

    /// 选品牌后的今日记录
    private var filteredRecords: [ScanRecord] {
        guard selectedBrand != "全部" else { return todayRecords }
        return todayRecords.filter { brand(of: $0) == selectedBrand }
    }

    private var todayTitle: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 EEEE"
        return formatter.string(from: Date())
    }

    private func count(for direction: ScanRecord.VINDirection?) -> Int {
        filteredRecords.filter { $0.direction == direction }.count
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("选择品牌", selection: $selectedBrand) {
                        ForEach(brandOptions, id: \.brand) { item in
                            Text("\(item.brand)（\(item.count) 条）").tag(item.brand)
                        }
                    }
                    .pickerStyle(.menu)
                }

                Section {
                    HStack {
                        Text("今日总计")
                        Spacer()
                        Text("\(filteredRecords.count) 条")
                            .foregroundColor(.secondary)
                    }
                    ForEach(ScanRecord.VINDirection.allCases) { direction in
                        HStack {
                            Label(direction.rawValue, systemImage: direction.icon)
                            Spacer()
                            Text("\(count(for: direction)) 条")
                                .foregroundColor(.secondary)
                        }
                    }
                    HStack {
                        Text("未选方向")
                        Spacer()
                        Text("\(count(for: nil)) 条")
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("今日已扫 · \(todayTitle)")
                }

                Section {
                    if filteredRecords.isEmpty {
                        Text(selectedBrand == "全部" ? "今天还没有扫描记录" : "该品牌今天还没有扫描记录")
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(filteredRecords) { record in
                            RecordRow(record: record, copiedId: $copiedId)
                        }
                    }
                } header: {
                    Text(selectedBrand == "全部" ? "今日记录" : "今日记录 · \(selectedBrand)")
                }
            }
            .navigationTitle("今日已扫")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                userBrands = BrandLookup.loadUserBrands()
            }
            .onChange(of: todayRecords) { _, newValue in
                // 删记录后所选品牌可能没记录了，回到「全部」
                if selectedBrand != "全部", !newValue.contains(where: { brand(of: $0) == selectedBrand }) {
                    selectedBrand = "全部"
                }
            }
        }
    }
}


// MARK: - 品牌识别（今日数据和数据整理共用）

/// 品牌按车架号前 5 位识别，认不出退回 3 位 WMI；手动添加的优先于内置表。
enum BrandLookup {
    /// 内置品牌表：5 位优先（具体车型系列），认不出再退回 3 位 WMI
    static let builtinBrands: [String: String] = [
        "LSJEM": "尚界",
        "LSJEK": "荣威",
        "LSV": "上汽大众",
        "LFV": "一汽-大众",
        "LSG": "上汽通用",
        "LSJ": "上汽乘用车",
        "LGB": "东风日产",
        "LGW": "长城汽车",
        "LVG": "广汽丰田",
        "LHG": "广汽本田",
        "LFM": "一汽丰田",
        "LZW": "上汽通用五菱",
        "LVS": "长安福特",
        "LDC": "神龙汽车"
    ]

    /// 车架号前缀：17 位 VIN 的前 5 位；不是车架号返回 nil
    static func vinPrefix(of content: String) -> String? {
        ScanRecord.vinString(from: content).map { String($0.prefix(5)) }
    }

    /// 手动添加的优先，其后是内置表；5 位认不出时退回 3 位 WMI
    static func brandName(for prefix: String, userBrands: [String: String]) -> String? {
        if let name = userBrands[prefix] { return name }
        if let name = builtinBrands[prefix] { return name }
        let wmi = String(prefix.prefix(3))
        return userBrands[wmi] ?? builtinBrands[wmi]
    }

    /// 一条记录的品牌名；不是车架号或认不出返回 nil
    static func brandName(of content: String, userBrands: [String: String]) -> String? {
        vinPrefix(of: content).flatMap { brandName(for: $0, userBrands: userBrands) }
    }

    /// 用户手动添加的品牌表：先读 SQLite，空时读旧版 UserDefaults
    static func loadUserBrands() -> [String: String] {
        let stored = RecordStore.shared.brandMap()
        if !stored.isEmpty { return stored }
        return UserDefaults.standard.dictionary(forKey: "vin_brand_map") as? [String: String] ?? [:]
    }
}


// MARK: - 数据整理与导出

/// 导出时间范围
enum ExportTimeRange: String, CaseIterable, Identifiable {
    case today = "今天"
    case week = "近 7 天"
    case month = "近 30 天"
    case day = "指定某一天"
    case all = "全部"

    var id: String { rawValue }

    /// 时间区间（start 含、end 不含；nil 表示该端不限制）
    func interval(selectedDay: Date) -> (start: Date?, end: Date?) {
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: Date())
        switch self {
        case .today: return (todayStart, nil)
        case .week: return (calendar.date(byAdding: .day, value: -6, to: todayStart), nil)
        case .month: return (calendar.date(byAdding: .day, value: -29, to: todayStart), nil)
        case .day:
            let dayStart = calendar.startOfDay(for: selectedDay)
            return (dayStart, calendar.date(byAdding: .day, value: 1, to: dayStart))
        case .all: return (nil, nil)
        }
    }
}

/// 导出格式：TXT 排第一，也是默认格式
enum ExportFormat: String, CaseIterable, Identifiable {
    case txt = "TXT（纯文本）"
    case csv = "CSV（Excel 可打开）"
    case json = "JSON（结构化）"

    var id: String { rawValue }
}

/// 导出内容项目：车架号（或扫码内容）始终导出，这里控制额外附加哪些项目
enum ExportField: String, CaseIterable, Identifiable {
    case brand = "品牌"
    case direction = "入库/出库/移库/电检/维护"
    case time = "扫描时间"

    var id: String { rawValue }
}

/// 出入库筛选
enum DirectionFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case inbound = "仅入库"
    case outbound = "仅出库"
    case transfer = "仅移库"
    case inspection = "仅电检"
    case maintenance = "仅维护"

    var id: String { rawValue }

    var direction: ScanRecord.VINDirection? {
        switch self {
        case .all: return nil
        case .inbound: return .inbound
        case .outbound: return .outbound
        case .transfer: return .transfer
        case .inspection: return .inspection
        case .maintenance: return .maintenance
        }
    }
}

struct DataExportView: View {
    @ObservedObject private var historyManager = HistoryManager.shared
    private let backup = BackupFileManager.shared

    @State private var range: ExportTimeRange = .all
    /// 「指定某一天」用的日期
    @State private var selectedDay = Date()
    @State private var format: ExportFormat = .txt
    @State private var directionFilter: DirectionFilter = .all
    /// 导出内容项目（车架号/内容之外的附加项）
    @State private var fields: Set<ExportField> = [.brand, .direction, .time]
    /// 手动添加的品牌前缀
    @State private var userBrands: [String: String] = [:]
    @State private var newPrefix = ""
    @State private var newBrand = ""
    @State private var copiedCount = 0
    @State private var searchText = ""
    @State private var showCopied = false
    @State private var importMessage = ""
    @State private var importTitle = "导入结果"
    @State private var showImportAlert = false
    /// 备份密码是否已设置（钥匙串里有没有），行尾显示“已设置 / 未设置”
    @State private var backupPasswordSet = BackupPasswordStore.password != nil
    /// 设置备份密码的弹层：两次输入的新密码
    @State private var showSetPasswordAlert = false
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    /// 设完密码后直接去导出（从导出按钮点进来时为 true，单纯改密码时为 false）
    @State private var setPasswordThenExport = false
    /// 导入加密备份时输入密码的弹层
    @State private var showImportPasswordAlert = false
    @State private var importPassword = ""
    /// 等密码的加密备份数据（用户输完密码后拿它解密导入）
    @State private var pendingImportData: Data?
    /// 备份导入进行中（后台解密/解析/写库）：按钮禁用并显示导入中，别让用户重复点
    @State private var isImportingBackup = false
    /// 备份导出进行中（后台编码/加密）：按钮禁用，别让用户重复点
    @State private var isExportingBackup = false
    /// 备份相关弹层统一走一个 sheet，挂在下面的导出按钮上：弹层必须有真实的行视图做宿主，
    /// 挂在 Group 上会被 List 拍平，点了只改状态、弹层一直出不来（之前“导入没反应”就是这个）
    private enum BackupSheet: Identifiable {
        case export(URL)
        case picker
        var id: String {
            switch self {
            case .export(let url): return "export-\(url.lastPathComponent)"
            case .picker: return "picker"
            }
        }
    }
    @State private var backupSheet: BackupSheet?

    private let brandMapKey = "vin_brand_map"

    // MARK: 数据整理

    /// 按「时间范围 + 方向」筛选后的记录（保持最新在前）
    private var exportRecords: [ScanRecord] {
        let bounds = range.interval(selectedDay: selectedDay)
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return historyManager.records.filter { record in
            if let start = bounds.start, record.timestamp < start { return false }
            if let end = bounds.end, record.timestamp >= end { return false }
            if let wanted = directionFilter.direction {
                guard record.direction == wanted else { return false }
            }
            if !keyword.isEmpty {
                // 搜索：车架号 / 扫码内容 / 品牌名 任一命中即可
                let brand = vinPrefix(of: record.content).flatMap { brandName(for: $0) } ?? ""
                let hit = record.content.lowercased().contains(keyword)
                    || brand.lowercased().contains(keyword)
                    || record.symbology.lowercased().contains(keyword)
                if !hit { return false }
            }
            return true
        }
    }

    private func vinPrefix(of content: String) -> String? {
        BrandLookup.vinPrefix(of: content)
    }

    /// 手动添加的优先，其后是内置表；5 位认不出时退回 3 位 WMI（实现见 BrandLookup）
    private func brandName(for prefix: String) -> String? {
        BrandLookup.brandName(for: prefix, userBrands: userBrands)
    }

    /// 当前筛选结果里各品牌的条数（按条数降序，未知品牌归到「未归类」）
    private var brandCounts: [(brand: String, count: Int)] {
        var counts: [String: Int] = [:]
        for record in exportRecords {
            let brand: String
            if let prefix = vinPrefix(of: record.content), let name = brandName(for: prefix) {
                brand = name
            } else {
                brand = "未归类"
            }
            counts[brand, default: 0] += 1
        }
        return counts
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .map { (brand: $0.key, count: $0.value) }
    }

    private var inboundCount: Int { exportRecords.filter { $0.direction == .inbound }.count }
    private var outboundCount: Int { exportRecords.filter { $0.direction == .outbound }.count }
    private var transferCount: Int { exportRecords.filter { $0.direction == .transfer }.count }
    private var inspectionCount: Int { exportRecords.filter { $0.direction == .inspection }.count }
    private var maintenanceCount: Int { exportRecords.filter { $0.direction == .maintenance }.count }

    private var userBrandKeys: [String] { userBrands.keys.sorted() }

    private var canAddBrand: Bool {
        let prefix = newPrefix.trimmingCharacters(in: .whitespaces).uppercased()
        let brand = newBrand.trimmingCharacters(in: .whitespaces)
        guard brand.count > 0, prefix.count == 3 || prefix.count == 5 else { return false }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHJKLMNPRSTUVWXYZ0123456789")
        return prefix.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    // MARK: 文本生成

    /// 当前勾选的附加项目（按固定顺序）
    private var selectedFields: [ExportField] {
        ExportField.allCases.filter { fields.contains($0) }
    }

    private var exportHeader: [String] {
        var titles = ["内容"]
        for field in selectedFields { titles.append(field.rawValue) }
        return titles
    }

    private func exportRow(_ record: ScanRecord) -> [String] {
        var values = [record.content]
        for field in selectedFields {
            switch field {
            case .brand:
                if let prefix = vinPrefix(of: record.content), let brand = brandName(for: prefix) {
                    values.append(brand)
                } else {
                    values.append("")
                }
            case .direction: values.append(record.direction?.rawValue ?? "未标记")
            case .time: values.append(record.formattedTime)
            }
        }
        return values
    }

    private var exportText: String {
        let records = exportRecords
        guard !records.isEmpty else { return "" }
        switch format {
        case .csv: return csvText(records)
        case .json: return jsonText(records)
        case .txt: return txtText(records)
        }
    }

    private func csvText(_ records: [ScanRecord]) -> String {
        var lines = [exportHeader.map(csvField).joined(separator: ",")]
        for record in records {
            lines.append(exportRow(record).map(csvField).joined(separator: ","))
        }
        lines.append("合计,\(records.count) 条")
        return lines.joined(separator: "\n")
    }

    private func txtText(_ records: [ScanRecord]) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "zh_CN")

        var lines: [String] = [
            "# QRScanner 扫描记录导出",
            "# 范围：\(range.rawValue) 方向：\(directionFilter.rawValue) 条数：\(records.count)",
            "# 导出时间：\(formatter.string(from: Date()))",
            "# " + exportHeader.joined(separator: "\t")
        ]
        for record in records {
            lines.append(exportRow(record).joined(separator: "\t"))
        }
        lines.append("# 合计：\(records.count) 条")
        return lines.joined(separator: "\n")
    }

    private func jsonText(_ records: [ScanRecord]) -> String {
        let header = exportHeader
        let items = records.map { record -> [String: String] in
            var dict: [String: String] = [:]
            let values = exportRow(record)
            for (index, key) in header.enumerated() where index < values.count {
                dict[key] = values[index]
            }
            return dict
        }
        let payload: [String: Any] = ["total": records.count, "items": items]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }

    /// CSV 字段转义：含逗号、引号、换行时用双引号包裹
    private func csvField(_ value: String) -> String {
        if value.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) {
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return value
    }

    // MARK: 品牌前缀管理

    private func loadBrands() {
        let stored = RecordStore.shared.brandMap()
        if !stored.isEmpty {
            userBrands = stored
            return
        }
        // 首次升级：把 UserDefaults 里的品牌表搬进 SQLite
        let legacy = UserDefaults.standard.dictionary(forKey: brandMapKey) as? [String: String] ?? [:]
        if !legacy.isEmpty {
            RecordStore.shared.saveBrandMap(legacy)
            userBrands = legacy
            UserDefaults.standard.removeObject(forKey: brandMapKey)
        }
    }

    /// 导入备份文件：读取 →（加密的先解密）→ 合并 → 提示结果。
    /// 读文件/解密/解析/写库全在后台，大备份导入时界面不卡死
    private func handleImport(_ url: URL) {
        guard !isImportingBackup else { return }
        isImportingBackup = true
        DispatchQueue.global(qos: .userInitiated).async {
            let data = try? Data(contentsOf: url)
            // DocumentPicker asCopy 给的是沙盒副本，读完立刻删，
            // 明文备份不能留在临时目录里
            try? FileManager.default.removeItem(at: url)
            DispatchQueue.main.async {
                guard let data else {
                    isImportingBackup = false
                    importMessage = "文件读取失败，请确认选中的是本 App 导出的备份"
                    showImportAlert = true
                    return
                }
                if BackupCrypto.isEncrypted(data) {
                    // 加密备份：先试钥匙串里的密码
                    if let password = BackupPasswordStore.password {
                        backup.importBackupDataAsync(data, password: password) { outcome in
                            isImportingBackup = false
                            if let outcome {
                                finishImport(outcome)
                            } else {
                                // 钥匙串密码不对，让用户输入
                                pendingImportData = data
                                importPassword = ""
                                showImportPasswordAlert = true
                            }
                        }
                        return
                    }
                    isImportingBackup = false
                    pendingImportData = data
                    importPassword = ""
                    showImportPasswordAlert = true
                    return
                }
                backup.importBackupDataAsync(data, password: nil) { outcome in
                    isImportingBackup = false
                    if let outcome {
                        finishImport(outcome)
                    } else {
                        importMessage = "这个文件不是本 App 的备份格式"
                        showImportAlert = true
                    }
                }
            }
        }
    }

    private func finishImport(_ outcome: BackupFileManager.ImportOutcome) {
        loadBrands()
        importTitle = "导入结果"
        importMessage = "导入完成：新增 \(outcome.added) 条记录、\(outcome.brands) 个品牌前缀、\(outcome.settings) 项设置；备份文件共 \(outcome.total) 条"
        showImportAlert = true
    }

    /// 导出备份文件：后台生成加密备份，好了再弹分享 / 保存；
    /// 生成失败（没密码/加密失败）报错，不降级明文
    private func exportBackup() {
        guard !isExportingBackup else { return }
        isExportingBackup = true
        backup.makeBackupFileAsync { url in
            isExportingBackup = false
            if let url {
                backupSheet = .export(url)
            } else {
                importTitle = "备份失败"
                importMessage = "备份文件生成失败，请确认已设置备份密码后重试"
                showImportAlert = true
            }
        }
    }

    /// 保存备份密码（设密码 / 改密码共用）：两次输入要一致，存钥匙串。
    /// 从导出按钮点进来时，设完直接去导出。
    private func saveBackupPassword() {
        let password = newPassword.trimmingCharacters(in: .whitespaces)
        guard !password.isEmpty else {
            importTitle = "设置失败"
            importMessage = "备份密码不能为空"
            showImportAlert = true
            setPasswordThenExport = false
            return
        }
        guard password == confirmPassword else {
            importTitle = "设置失败"
            importMessage = "两次输入的密码不一致"
            showImportAlert = true
            setPasswordThenExport = false
            return
        }
        if BackupPasswordStore.save(password) {
            backupPasswordSet = true
            newPassword = ""
            confirmPassword = ""
            if setPasswordThenExport {
                setPasswordThenExport = false
                // 弹层刚关，直接弹分享会顶掉，下一轮再弹
                DispatchQueue.main.async { exportBackup() }
            } else {
                importTitle = "已设置"
                importMessage = "备份密码已设置，今后导出的备份都会加密。改密码后，旧备份仍需用旧密码打开。"
                showImportAlert = true
            }
        } else {
            importTitle = "设置失败"
            importMessage = "密码保存失败，请稍后重试"
            showImportAlert = true
            setPasswordThenExport = false
        }
    }

    /// 用户输完导入密码：解密成功就导入，并把密码存进钥匙串（下次不用再输）；
    /// 解密失败就是密码不对。解密/导入在后台，不卡界面
    private func submitImportPassword() {
        guard let data = pendingImportData, !isImportingBackup else { return }
        let password = importPassword
        importPassword = ""
        isImportingBackup = true
        backup.importBackupDataAsync(data, password: password) { outcome in
            isImportingBackup = false
            if let outcome {
                BackupPasswordStore.save(password)
                backupPasswordSet = true
                pendingImportData = nil
                finishImport(outcome)
            } else {
                importMessage = "密码不正确，这个备份打不开"
                showImportAlert = true
            }
        }
    }

    private func persistBrands() {
        RecordStore.shared.saveBrandMap(userBrands)
    }

    private func addBrand() {
        let prefix = newPrefix.trimmingCharacters(in: .whitespaces).uppercased()
        let brand = newBrand.trimmingCharacters(in: .whitespaces)
        guard canAddBrand else { return }
        userBrands[prefix] = brand
        persistBrands()
        newPrefix = ""
        newBrand = ""
    }

    // MARK: 复制 / 分享

    private func copyToClipboard() {
        let text = exportText
        guard !text.isEmpty else { return }
        UIPasteboard.general.string = text
        copiedCount = exportRecords.count
        let feedback = UINotificationFeedbackGenerator()
        feedback.notificationOccurred(.success)
        withAnimation { showCopied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            withAnimation { showCopied = false }
        }
    }


    /// 数据页的全部内容（直接嵌在设置「数据」分栏下面，不再跳转新页面）
    var body: some View {
        Group {
            Section(header: Text("搜索"),
                    footer: Text(searchText.isEmpty
                                 ? "可按车架号、扫码内容、品牌名或码制搜索，结果同时作用到预览、条数和导出。"
                                 : "已按「\(searchText)」筛选，命中 \(exportRecords.count) 条。")) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.secondary)
                    TextField("搜索车架号 / 内容 / 品牌", text: $searchText)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled(true)
                        .submitLabel(.search)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Section(header: Text("时间范围"),
                    footer: Text(range == .day ? "只导出所选那一天（00:00 至次日 00:00）的记录。" : "按时间范围筛选要导出的记录。")) {
                Picker("选择时间", selection: $range) {
                    ForEach(ExportTimeRange.allCases) { Text($0.rawValue).tag($0) }
                }

                if range == .day {
                    DatePicker("选择日期", selection: $selectedDay, displayedComponents: .date)
                        .datePickerStyle(.compact)
                        .environment(\.locale, Locale(identifier: "zh_CN"))
                }
            }

            Section(header: Text("入库 / 出库 / 移库 / 电检 / 维护"),
                    footer: Text("入库、出库、移库、电检、维护分开记录，可分别导出，也可以一次导出全部。")) {
                Picker("选择方向", selection: $directionFilter) {
                    ForEach(DirectionFilter.allCases) { Text($0.rawValue).tag($0) }
                }
            }

            Section(header: Text("品牌前缀（可手动添加）"),
                    footer: Text("填车架号前 5 位（或前 3 位 WMI）+ 品牌名。手动添加的排在内置表前面，左滑可删除。")) {
                ForEach(userBrandKeys, id: \.self) { prefix in
                    HStack(spacing: 8) {
                        Text(prefix)
                            .font(.system(size: 14, weight: .medium, design: .monospaced))
                        Text(userBrands[prefix] ?? "")
                            .font(.system(size: 14))
                            .foregroundColor(.secondary)
                        Spacer()
                        Image(systemName: "minus.circle.fill")
                            .foregroundColor(.red)
                            .onTapGesture {
                                userBrands.removeValue(forKey: prefix)
                                persistBrands()
                            }
                    }
                }

                HStack(spacing: 8) {
                    TextField("前缀（3 或 5 位）", text: $newPrefix)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(size: 14))
                        .frame(width: 120)
                    TextField("品牌名", text: $newBrand)
                        .font(.system(size: 14))
                    Button("添加") { addBrand() }
                        .font(.system(size: 14, weight: .semibold))
                        .disabled(!canAddBrand)
                }
            }

            Section(header: Text("导出内容项目"),
                    footer: Text("扫码内容始终导出，上面勾选的是附加项目。")) {
                ForEach(ExportField.allCases) { field in
                    Toggle(field.rawValue, isOn: Binding(
                        get: { fields.contains(field) },
                        set: { isOn in
                            if isOn { fields.insert(field) } else { fields.remove(field) }
                        }
                    ))
                }
            }

            Section(header: Text("文件格式")) {
                Picker("选择格式", selection: $format) {
                    ForEach(ExportFormat.allCases) { Text($0.rawValue).tag($0) }
                }
            }

            Section(header: Text("数据概览")) {
                HStack {
                    Text("可导出")
                    Spacer()
                    Text("\(exportRecords.count) 条").foregroundColor(.secondary)
                }
                HStack { Text("入库"); Spacer(); Text("\(inboundCount) 条").foregroundColor(.secondary) }
                HStack { Text("出库"); Spacer(); Text("\(outboundCount) 条").foregroundColor(.secondary) }
                HStack { Text("移库"); Spacer(); Text("\(transferCount) 条").foregroundColor(.secondary) }
                HStack { Text("电检"); Spacer(); Text("\(inspectionCount) 条").foregroundColor(.secondary) }
                HStack { Text("维护"); Spacer(); Text("\(maintenanceCount) 条").foregroundColor(.secondary) }
                if !brandCounts.isEmpty {
                    ForEach(brandCounts, id: \.brand) { item in
                        HStack {
                            Text(item.brand)
                                .foregroundColor(item.brand == "未归类" ? .secondary : .primary)
                            Spacer()
                            Text("\(item.count) 条").foregroundColor(.secondary)
                        }
                    }
                }
            }

            Section(header: Text("内容预览"),
                    footer: Text("预览只显示开头部分，复制时是完整数据。")) {
                if exportText.isEmpty {
                    Text("当前筛选条件下暂无可导出的记录")
                        .font(.system(size: 14))
                        .foregroundColor(.secondary)
                } else {
                    Text(String(exportText.prefix(700)))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }

            Section {
                Button {
                    copyToClipboard()
                } label: {
                    Label("复制到剪贴板", systemImage: "doc.on.doc")
                }
                .disabled(exportText.isEmpty)
            }
            .overlay {
                if showCopied {
                    Text("已复制 \(copiedCount) 条记录到剪贴板")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .background(Capsule().fill(Color.black.opacity(0.8)))
                        .transition(.opacity)
                }
            }

            Section(header: Text("备份文件"),
                    footer: Text("备份文件已加密，没有密码打不开。导出的文件存到「文件」App 或发给自己；换机 / 重装后用「导入备份文件」恢复，第一次导入要输入备份密码。旧的明文 JSON 备份照常能导入。")) {
                Button {
                    if BackupPasswordStore.password == nil {
                        // 没设过备份密码，先设密码再导出
                        newPassword = ""
                        confirmPassword = ""
                        setPasswordThenExport = true
                        showSetPasswordAlert = true
                    } else {
                        exportBackup()
                    }
                } label: {
                    if isExportingBackup {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在生成备份…")
                        }
                    } else {
                        Label("导出备份文件", systemImage: "square.and.arrow.up")
                    }
                }
                .disabled(isExportingBackup)
                // 弹层挂在按钮这一真实行视图上：两个按钮共用同一个 backupSheet 状态，点哪个都能弹出来
                // 弹层关闭后删掉临时目录里的备份文件，不留残留
                .sheet(item: $backupSheet, onDismiss: {
                    BackupFileManager.cleanupTempBackups()
                }) { sheet in
                    switch sheet {
                    case .export(let url):
                        ExportPicker(url: url)
                    case .picker:
                        DocumentPicker(contentTypes: [.json, .data]) { url in
                            handleImport(url)
                        }
                    }
                }
                .alert(importTitle, isPresented: $showImportAlert) {
                    Button("好", role: .cancel) {}
                } message: {
                    Text(importMessage)
                }
                .alert("设置备份密码", isPresented: $showSetPasswordAlert) {
                    SecureField("备份密码", text: $newPassword)
                    SecureField("再输入一次", text: $confirmPassword)
                    Button("确定") {
                        saveBackupPassword()
                    }
                    Button("取消", role: .cancel) {
                        setPasswordThenExport = false
                        newPassword = ""
                        confirmPassword = ""
                    }
                } message: {
                    Text("备份文件将用这个密码加密，没有密码打不开。请记好密码，忘了就恢复不了。")
                }
                .alert("输入备份密码", isPresented: $showImportPasswordAlert) {
                    SecureField("备份密码", text: $importPassword)
                    Button("确定") {
                        submitImportPassword()
                    }
                    Button("取消", role: .cancel) {
                        pendingImportData = nil
                        importPassword = ""
                    }
                } message: {
                    Text("这个备份文件已加密，请输入导出时设置的备份密码。")
                }

                Button {
                    backupSheet = .picker
                } label: {
                    if isImportingBackup {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在导入备份…")
                        }
                    } else {
                        Label("导入备份文件", systemImage: "square.and.arrow.down")
                    }
                }
                .disabled(isImportingBackup)

                Button {
                    newPassword = ""
                    confirmPassword = ""
                    setPasswordThenExport = false
                    showSetPasswordAlert = true
                } label: {
                    HStack {
                        Label("备份密码", systemImage: "lock")
                        Spacer()
                        Text(backupPasswordSet ? "已设置" : "未设置")
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .onAppear {
            loadBrands()
        }
    }

}

// MARK: - 文档选择器（导入备份文件用；asCopy 直接拿到沙盒副本，免权限问题）
struct DocumentPicker: UIViewControllerRepresentable {
    let contentTypes: [UTType]
    let onPick: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            onPick(url)
        }
    }
}

// MARK: - 导出选择器（存到「文件」/ iCloud 云盘，不需要 iCloud 容器权限）
struct ExportPicker: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
}
