import SwiftUI

// MARK: - 扫码查库（1.7.52，上汽/鸿讯共用）
//
// Ws 纠正 1.7.51 的做法：打开扫描才有这个查库显示，其它
// 正常。正常扫码流程识别到 VIN 后查本地记录库（上汽
// vwms.scan.records + 鸿讯 hongxun.scan.records 两份合并查，
// 条目标注来源）：有相同完整 VIN 显示之前数据（总次数 +
// 最近几次时间/来源/页面），没有不显示任何查库提示；显示
// 非阻塞（返回后底部小卡片，8 秒自动消失、可关），填入/
// 确认/驳运流程照常走，不拦截、不延迟，也不是只查不填。
// 查库显示本身不新增记录（正常流程该记的照常记，查询在
// 记本次之前做，免得把本次算进之前数据）。
// 另外扫码记录页保留「扫码查库」按钮作只查入口：扫到只查
// 显示（有数据/无记录都显示），不填入、不记新记录。

/// 之前扫过的一条记录（查库结果展示用）。
struct ScanVinLookupEntry: Identifiable {
    var id: UUID
    var source: String   // 上汽仓储 / 鸿讯物流
    var page: String
    var method: String
    var date: Date
}

/// 查库结果：本次扫到的完整 VIN、历史总次数（0 = 无记录）、
/// 最近几次（最多 5 条，按时间倒序）。
struct ScanVinLookupResult: Identifiable {
    var id = UUID()
    var vin: String
    var totalCount: Int
    var entries: [ScanVinLookupEntry]
}

enum ScanVinLookup {
    /// 与两模块 ScanRecord 相同的落盘结构，只读解码查询。
    private struct StoredRecord: Codable {
        var id: UUID
        var vin: String
        var last6: String
        var date: Date
        var page: String
        var method: String
    }

    /// 从扫码原文/记录原文提取 17 位完整 VIN（统一大写）；
    /// 提取不到返回 nil。
    static func fullVin(from raw: String) -> String? {
        let upper = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard let re = try? NSRegularExpression(
                pattern: "(?<![A-Z0-9])[A-HJ-NPR-Z0-9]{17}(?![A-Z0-9])"),
              let m = re.firstMatch(
                in: upper, range: NSRange(upper.startIndex..., in: upper)),
              let r = Range(m.range, in: upper) else { return nil }
        return String(upper[r])
    }

    private static func storedRecords(key: String, source: String)
        -> [(record: StoredRecord, source: String)] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let records = try? JSONDecoder().decode([StoredRecord].self, from: data)
        else { return [] }
        return records.map { ($0, source) }
    }

    /// 查本机两份扫码记录：有相同完整 VIN 返回之前数据，
    /// 没有返回总次数 0（无记录）。currentRecords 是当前模块
    /// 内存里的记录（刚扫完可能还没落盘的也算），按 id 与
    /// 落盘记录去重，不重复计数。只读查询，不写任何记录。
    static func lookup(
        scannedValue rawValue: String,
        currentSource: String,
        currentRecords: [(id: UUID, vin: String, page: String,
                          method: String, date: Date)]
    ) -> ScanVinLookupResult {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let vin = fullVin(from: rawValue) else {
            return ScanVinLookupResult(vin: trimmed.uppercased(),
                                       totalCount: 0, entries: [])
        }
        var seen = Set<UUID>()
        var matches: [ScanVinLookupEntry] = []
        func consider(id: UUID, recordVin: String, page: String,
                      method: String, date: Date, source: String) {
            guard !seen.contains(id), fullVin(from: recordVin) == vin else { return }
            seen.insert(id)
            matches.append(ScanVinLookupEntry(
                id: id, source: source, page: page, method: method, date: date))
        }
        for item in storedRecords(key: "vwms.scan.records", source: "上汽仓储") {
            consider(id: item.record.id, recordVin: item.record.vin,
                     page: item.record.page, method: item.record.method,
                     date: item.record.date, source: item.source)
        }
        for item in storedRecords(key: "hongxun.scan.records", source: "鸿讯物流") {
            consider(id: item.record.id, recordVin: item.record.vin,
                     page: item.record.page, method: item.record.method,
                     date: item.record.date, source: item.source)
        }
        for record in currentRecords {
            consider(id: record.id, recordVin: record.vin, page: record.page,
                     method: record.method, date: record.date, source: currentSource)
        }
        matches.sort { $0.date > $1.date }
        return ScanVinLookupResult(vin: vin, totalCount: matches.count,
                                   entries: Array(matches.prefix(5)))
    }
}

/// 查库结果：有记录显示之前数据，无记录显示无记录；
/// 底部「关闭」回记录页，「再扫一辆」直接连查下一辆。
struct ScanVinLookupResultView: View {
    var result: ScanVinLookupResult
    var onRescan: () -> Void
    var onClose: () -> Void

    private static let dateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_Hans")
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return fmt
    }()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if result.totalCount > 0 {
                        Label("查到记录", systemImage: "checkmark.circle.fill")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.green)
                    } else {
                        Label("无记录", systemImage: "questionmark.circle.fill")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                    Text(result.vin)
                        .font(.body.weight(.semibold).monospaced())
                        .textSelection(.enabled)
                    if result.totalCount > 0 {
                        Text("本地扫码记录里已有相同车架号，共 \(result.totalCount) 次。最近 \(result.entries.count) 次：")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(result.entries) { entry in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(Self.dateFormatter.string(from: entry.date))
                                        .font(.body.weight(.semibold))
                                    Text("\(entry.source) · \(entry.page) · \(entry.method)")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                if entry.id != result.entries.last?.id {
                                    Divider()
                                }
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemBackground),
                                    in: RoundedRectangle(cornerRadius: 12))
                        if result.totalCount > result.entries.count {
                            Text("还有 \(result.totalCount - result.entries.count) 次更早记录未显示，可在「扫码记录」里搜索车架号查看。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("本地扫码记录（上汽 + 鸿讯）里没有这辆车。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Text("扫码查库只查不填：没有填入网页，也没有记新记录。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("扫码查库")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 12) {
                    Button("关闭") { onClose() }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .frame(maxWidth: .infinity)
                    Button("再扫一辆") { onRescan() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(.bar)
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// 正常扫码查库小卡片（非阻塞）：只在查到之前数据时出现，
/// 底部浮层显示总次数 + 最近 3 次，8 秒自动消失或点 × 关闭；
/// 不挡填入/确认流程（卡片外区域照常可点）。
struct ScanVinLookupBannerView: View {
    var result: ScanVinLookupResult
    var onClose: () -> Void

    private static let dateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_Hans")
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return fmt
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Label("之前扫过 · 共 \(result.totalCount) 次",
                      systemImage: "clock.arrow.circlepath")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.orange)
                Spacer()
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            Text(result.vin)
                .font(.footnote.weight(.semibold).monospaced())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            ForEach(Array(result.entries.prefix(3))) { entry in
                Text("\(Self.dateFormatter.string(from: entry.date)) · \(entry.source) · \(entry.page)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            if result.totalCount > 3 {
                Text("还有 \(result.totalCount - 3) 次更早记录，可在「记录」里搜索查看。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemBackground).opacity(0.96),
                    in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.orange.opacity(0.55), lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }
}
