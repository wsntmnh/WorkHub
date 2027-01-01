import SwiftUI

// MARK: - 重复扫码提醒（1.7.51，上汽/鸿讯共用）
//
// 上汽/鸿讯扫码识别出完整 VIN 后、填入网页之前，先对比本机
// 扫码记录（上汽 vwms.scan.records + 鸿讯 hongxun.scan.records
// 两份合并对比，条目标注来源）。已有相同完整 VIN 时弹出之前
// 数据（时间/页面/来源/识别方式，最近 5 次 + 总次数），Ws 点
// 「继续」才走原流程填写/确认，点「取消」不填、不确认、不记
// 本次记录、返回原页面。无重复直接原流程，不弹。
//
// 只在扫码入口（两模块各自唯一的 fillScannedValue）拦截：
// 自动链内部的再次填入（如入库成功后自动进驳运再填后 6 位）
// 不经过扫码入口，不会重复弹；同一次流程后续阶段 Ws 再次
// 手动扫同一辆，则会再弹（Ws 要求）。车架号扫码模块不走这里。

/// 之前扫过的一条记录（弹窗展示用）。
struct DuplicateVinHistoryEntry: Identifiable {
    var id: UUID
    var source: String   // 上汽仓储 / 鸿讯物流
    var page: String
    var method: String
    var date: Date
}

/// 重复提醒弹窗数据：本次扫到的完整 VIN、历史总次数、
/// 最近几次（最多 5 条，按时间倒序）。
struct DuplicateVinPrompt: Identifiable {
    var id = UUID()
    var vin: String
    var totalCount: Int
    var entries: [DuplicateVinHistoryEntry]
}

enum DuplicateVinCheck {
    /// 与两模块 ScanRecord 相同的落盘结构，只读解码对比。
    private struct StoredRecord: Codable {
        var id: UUID
        var vin: String
        var last6: String
        var date: Date
        var page: String
        var method: String
    }

    /// 从扫码原文/记录原文提取 17 位完整 VIN（统一大写）；
    /// 提取不到返回 nil（不弹，按原流程走）。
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

    /// 对比本机两份扫码记录：有相同完整 VIN 返回弹窗数据，
    /// 没有返回 nil。currentRecords 是当前模块内存里的记录
    /// （刚扫完可能还没落盘的也算），按 id 与落盘记录去重，
    /// 不重复计数。
    static func prompt(
        forScannedValue rawValue: String,
        currentSource: String,
        currentRecords: [(id: UUID, vin: String, page: String,
                          method: String, date: Date)]
    ) -> DuplicateVinPrompt? {
        guard let vin = fullVin(from: rawValue) else { return nil }
        var seen = Set<UUID>()
        var matches: [DuplicateVinHistoryEntry] = []
        func consider(id: UUID, recordVin: String, page: String,
                      method: String, date: Date, source: String) {
            guard !seen.contains(id), fullVin(from: recordVin) == vin else { return }
            seen.insert(id)
            matches.append(DuplicateVinHistoryEntry(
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
        guard !matches.isEmpty else { return nil }
        matches.sort { $0.date > $1.date }
        return DuplicateVinPrompt(vin: vin, totalCount: matches.count,
                                  entries: Array(matches.prefix(5)))
    }
}

/// 重复提醒弹窗：列之前数据，必须点「继续」或「取消」
/// （禁止下滑关掉，避免误关后不知道填没填）。
struct DuplicateVinPromptView: View {
    var prompt: DuplicateVinPrompt
    var onContinue: () -> Void
    var onCancel: () -> Void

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
                    Label("这辆车之前扫过", systemImage: "exclamationmark.triangle.fill")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.orange)
                    Text(prompt.vin)
                        .font(.body.weight(.semibold).monospaced())
                        .textSelection(.enabled)
                    Text("本地扫码记录里已有相同车架号，共 \(prompt.totalCount) 次。最近 \(prompt.entries.count) 次：")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(prompt.entries) { entry in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(Self.dateFormatter.string(from: entry.date))
                                    .font(.body.weight(.semibold))
                                Text("\(entry.source) · \(entry.page) · \(entry.method)")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            if entry.id != prompt.entries.last?.id {
                                Divider()
                            }
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 12))
                    if prompt.totalCount > prompt.entries.count {
                        Text("还有 \(prompt.totalCount - prompt.entries.count) 次更早记录未显示，可在「记录」里搜索车架号查看。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Text("点「继续」才填入并走原流程；点「取消」不填入、不确认，返回原页面。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("重复扫码提醒")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 12) {
                    Button("取消", role: .cancel) { onCancel() }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .frame(maxWidth: .infinity)
                    Button("继续") { onContinue() }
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
        .interactiveDismissDisabled(true)
    }
}
