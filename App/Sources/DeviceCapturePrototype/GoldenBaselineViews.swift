import AppKit
import SwiftUI

/// R11.31（工单 A）：绿色「✓ 日志基准已装载」徽章（未命中显示暂无基准提示）。
struct GoldenBaselineBadge: View {
    let availability: GoldenBaselineAvailability
    let visual: MRAVisualTokens
    var compact = false
    /// 窄容器（快捷卡标题行）用短文案，避免被胶囊截断。
    var preferShort = false

    var body: some View {
        if availability.source != nil {
            let text = preferShort
                ? "✓ 基准已装载 · \(availability.tier.title)"
                : (availability.badgeText ?? "")
            Label {
                Text(L10n.t(text))
                    .font(.system(size: compact ? 9.5 : 10, weight: .semibold))
                    .lineLimit(1)
            } icon: {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: compact ? 9 : 10, weight: .semibold))
            }
            .foregroundStyle(visual.stateSuccess)
            .padding(.horizontal, 7)
            .frame(minHeight: 20)
            .background(visual.stateSuccess.opacity(0.12), in: Capsule())
            .accessibilityIdentifier("golden-baseline-badge")
            .help(L10n.t("已命中同型号脱敏正常刷机基准；仅作参考，不代表本机成功。"))
        } else {
            Text(L10n.t("暂无基准（全通过将自动建档）"))
                .font(.system(size: compact ? 9 : 9.5))
                .foregroundStyle(visual.textTertiary)
                .lineLimit(1)
                .accessibilityIdentifier("golden-baseline-missing")
        }
    }
}

/// R11.31（工单 A）：报错/中断后的同型号基准差异定位卡。
struct GoldenBaselineDiffCard: View {
    let summary: BaselineDiffSummary
    let visual: MRAVisualTokens
    let increaseContrast: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "diff.badge.magnifyingglass")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(visual.stateDFU)
                Text(L10n.t("同型号正常刷机基准差异"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(visual.textSecondary)
                Text(summary.modelIdentifier + " · " + summary.tier.title)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(visual.textTertiary)
                Spacer(minLength: 4)
            }
            ForEach(Array(summary.displayLines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .top, spacing: 5) {
                    Circle()
                        .fill(visual.stateDFU)
                        .frame(width: 4, height: 4)
                        .padding(.top, 5)
                    Text(L10n.t(line))
                        .font(.system(size: 10.5))
                        .foregroundStyle(visual.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            visual.stateDFU.opacity(0.07),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    increaseContrast
                        ? visual.hairlineStrong
                        : visual.stateDFU.opacity(0.30),
                    lineWidth: increaseContrast ? 1 : 0.6)
        }
        .accessibilityIdentifier("golden-baseline-diff-card")
    }
}

/// R11.31（工单 A）：「设置 → 日志存储与清理 → 各型号正常刷机基准包」管理区。
struct GoldenBaselinesSettingsSection: View {
    @ObservedObject private var store = GoldenBaselineStore.shared
    @State private var message = ""
    @State private var pendingDelete: GoldenBaselineListItem?

    var body: some View {
        GroupBox(L10n.t("各型号正常刷机基准包")) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.t(
                    "仅「无报错成功」的刷机在后台脱敏建档；失败/取消/UNKNOWN 一律丢弃候选。每个型号每个档位只保留 1 份，本机自采优先于软件内置。"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(L10n.t("刷新列表")) {
                        Task { await store.refreshPackages() }
                    }
                    .accessibilityIdentifier("golden-baselines-refresh")
                    if !store.lastCaptureMessage.isEmpty {
                        Text(L10n.t(store.lastCaptureMessage))
                            .font(.system(size: 10))
                            .foregroundStyle(store.lastCaptureFailed
                                ? .orange : .secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                let items = store.packages
                if items.isEmpty {
                    Text(L10n.t("暂无基准包；完成一次无报错的全量刷机后会自动建档。"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("golden-baselines-empty")
                } else {
                    ForEach(items) { item in
                        row(item)
                    }
                }
                if !message.isEmpty {
                    Text(L10n.t(message))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Text(L10n.t(
                    "导出的文件夹可直接放入 `.app/Contents/Resources/GoldenBaselines/<机型>/<档位>/` 作为软件内置回退。"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
        }
        .task { await store.refreshPackages() }
        .confirmationDialog(
            L10n.t("删除这份基准包？"),
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button(L10n.t("删除"), role: .destructive) {
                if let item = pendingDelete {
                    if store.deletePackage(
                        modelIdentifier: item.modelIdentifier,
                        tier: item.tier) {
                        message = "已删除 \(item.modelIdentifier) \(item.tier.title) 基准。"
                        Task { await store.refreshPackages() }
                    } else {
                        message = "删除失败（内置基准不可删除）。"
                    }
                }
                pendingDelete = nil
            }
            Button(L10n.t("取消"), role: .cancel) { pendingDelete = nil }
        }
        .accessibilityIdentifier("golden-baselines-settings")
    }

    private func row(_ item: GoldenBaselineListItem) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.green)
            Text(item.modelIdentifier)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
            Text(item.tier.title + " · " + item.source.title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(firmwareText(item))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
            Text(item.baselineDurationDisplayText)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
            Text(item.logScopeDisplayText)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.tertiary)
            if let detail = item.rawLogDetailText {
                Text(detail)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            Button(L10n.t("导出文件夹…")) {
                export(item)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 10))
            .accessibilityIdentifier(
                "golden-baselines-export-\(item.modelIdentifier)")
            if item.source == .local {
                Button(L10n.t("删除")) {
                    pendingDelete = item
                }
                .buttonStyle(.borderless)
                .font(.system(size: 10))
                .foregroundStyle(.red)
                .accessibilityIdentifier(
                    "golden-baselines-delete-\(item.modelIdentifier)")
            }
        }
        .accessibilityIdentifier("golden-baselines-row")
    }

    private func firmwareText(_ item: GoldenBaselineListItem) -> String {
        let version = item.productVersion ?? ""
        let build = item.productBuild ?? ""
        if version.isEmpty && build.isEmpty { return "版本未知" }
        return build.isEmpty ? version : "\(version) (\(build))"
    }

    private func export(_ item: GoldenBaselineListItem) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue =
            "GoldenBaseline_\(item.modelIdentifier)_\(item.tier.rawValue)"
        // R11.32A3（P1-6 UI）：非阻塞 sheet；取消/关窗不写任何文件。
        NonBlockingPanel.present(panel) { response in
            guard response == .OK,
                  let destination = panel.url else {
                return
            }
            // 保留用户选中的完整 url（含文件名），不再丢弃后拼默认目录名。
            if store.exportPackage(
                modelIdentifier: item.modelIdentifier,
                tier: item.tier,
                to: destination) != nil {
                message = "已导出 \(item.modelIdentifier) \(item.tier.title) 基准。"
                Task { await store.refreshPackages() }
            } else {
                message = store.lastCaptureMessage.isEmpty
                    ? "导出失败。" : store.lastCaptureMessage
            }
        }
    }
}

// MARK: - R11.31.20（C5-UI）RLM 日志页「黄金基准」分栏

/// 展示层的相邻里程碑差分耗时。
///
/// 基准包的 `milestones.json` 只记录每个里程碑的**时间戳**，相邻两条的差值
/// 是展示层推算出来的（不是采集时记录的独立字段），因此界面必须标注「推算」，
/// 不能把它当成权威测量值。
struct GoldenBaselineMilestoneDelta: Equatable, Identifiable, Sendable {
    let id: String
    let fromTitle: String
    let toTitle: String
    let seconds: TimeInterval

    /// 例如 `+12.4s · 推算`；亚秒用 1 位小数，避免 `+0s` 的假精确。
    var displayText: String {
        let value = seconds >= 10
            ? String(format: "%.0f", seconds)
            : String(format: "%.1f", seconds)
        return "+" + value + "s · " + L10n.t("推算")
    }
}

/// 一条已装载基准包在 RLM 页的展示行（全部字段由内存快照派生）。
struct GoldenBaselineWorkspaceRow: Equatable, Identifiable, Sendable {
    let id: String
    let modelIdentifier: String
    let tier: GoldenBaselineTier
    let source: GoldenBaselineSource
    let capturedAt: Date
    let capturedAtText: String
    let totalDurationText: String?
    let milestoneDeltas: [GoldenBaselineMilestoneDelta]

    /// 「本机自采」与「软件内置」必须分开展示，绝不把内置包写成本机结果。
    var sourceLabel: String {
        source == .local ? L10n.t("本机自采") : L10n.t("软件内置")
    }

    var tierTitle: String { tier.title }
}

/// 纯派生：把基准包列表 + 里程碑时间戳转换成展示行。无磁盘 I/O，可单测。
enum GoldenBaselineWorkspaceDerivation {
    static func rows(
        items: [GoldenBaselineListItem],
        milestonesByItemID: [String: [GoldenBaselineMilestone]]
    ) -> [GoldenBaselineWorkspaceRow] {
        items.map { item in
            let milestones = milestonesByItemID[item.id] ?? []
            return GoldenBaselineWorkspaceRow(
                id: item.id,
                modelIdentifier: item.modelIdentifier,
                tier: item.tier,
                source: item.source,
                capturedAt: item.capturedAt,
                capturedAtText: capturedAtText(item.capturedAt),
                totalDurationText: GoldenBaselineDuration.displayText(
                    for: item.totalDurationSeconds),
                milestoneDeltas: adjacentDeltas(milestones))
        }
    }

    /// 相邻里程碑差分：只接受正差值（时间戳乱序/重复时跳过，绝不猜）。
    static func adjacentDeltas(
        _ milestones: [GoldenBaselineMilestone]
    ) -> [GoldenBaselineMilestoneDelta] {
        let ordered = milestones.sorted { $0.sequence < $1.sequence }
        var deltas: [GoldenBaselineMilestoneDelta] = []
        var previous: (milestone: GoldenBaselineMilestone, date: Date)?
        for milestone in ordered {
            guard let date = date(fromTimestampText: milestone.timestampText)
            else { continue }
            if let previous {
                let seconds = date.timeIntervalSince(previous.date)
                if seconds > 0 {
                    deltas.append(GoldenBaselineMilestoneDelta(
                        id: previous.milestone.id + "->" + milestone.id,
                        fromTitle: previous.milestone.title,
                        toTitle: milestone.title,
                        seconds: seconds))
                }
            }
            previous = (milestone, date)
        }
        return deltas
    }

    /// 里程碑时间戳为 `yyyy-MM-dd HH:mm:ss.SSS`；兼容无毫秒与 ISO8601。
    static func date(fromTimestampText text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for format in ["yyyy-MM-dd HH:mm:ss.SSS", "yyyy-MM-dd HH:mm:ss"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "en_US_POSIX")
                ?? TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return date }
        }
        let iso = ISO8601DateFormatter()
        return iso.date(from: trimmed)
    }

    static func capturedAtText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}

/// R11.31.20（C5-UI）：RLM 页的基准刷新模型。
///
/// 约束：SwiftUI `body` 绝不读盘。里程碑文件的读取只在 `.task` 触发的
/// `refresh(from:)` 里发生，且默认 loader 在后台 `Task.detached` 执行；
/// 测试可注入 spy loader 统计调用次数，证明构造视图/模型本身不读盘。
@MainActor
final class GoldenBaselineWorkspaceModel: ObservableObject {
    typealias MilestoneLoader = @Sendable (
        [GoldenBaselineListItem]
    ) async -> [String: [GoldenBaselineMilestone]]

    @Published private(set) var rows: [GoldenBaselineWorkspaceRow] = []
    @Published private(set) var isRefreshing = false
    private let milestoneLoader: MilestoneLoader

    init(
        milestoneLoader: @escaping MilestoneLoader = GoldenBaselineWorkspaceModel
            .defaultMilestoneLoader
    ) {
        self.milestoneLoader = milestoneLoader
    }

    /// `.task` 唯一入口：先异步刷新 store 的列表，再后台补里程碑差分。
    func refresh(from store: GoldenBaselineStore) async {
        await store.refreshPackages()
        await apply(items: store.packages)
    }

    /// 可单测入口：注入 items + spy loader，不触碰真实磁盘。
    func apply(items: [GoldenBaselineListItem]) async {
        isRefreshing = true
        let milestones = await milestoneLoader(items)
        guard !Task.isCancelled else {
            isRefreshing = false
            return
        }
        rows = GoldenBaselineWorkspaceDerivation.rows(
            items: items, milestonesByItemID: milestones)
        isRefreshing = false
    }

    /// 默认 loader：后台只读 `milestones.json`，失败该包跳过（不伪造差分）。
    nonisolated static func defaultMilestoneLoader(
        _ items: [GoldenBaselineListItem]
    ) async -> [String: [GoldenBaselineMilestone]] {
        await Task.detached(priority: .utility) {
            var result: [String: [GoldenBaselineMilestone]] = [:]
            let decoder = JSONDecoder()
            for item in items {
                let url = item.directoryURL
                    .appendingPathComponent("milestones.json")
                guard let data = try? Data(contentsOf: url),
                      let milestones = try? decoder.decode(
                        [GoldenBaselineMilestone].self, from: data)
                else { continue }
                result[item.id] = milestones
            }
            return result
        }.value
    }
}

/// R11.31.20（C5-UI）：RLM 日志页「黄金基准」分栏。
///
/// 复用 `GoldenBaselineStore.shared` 与设置页的 `GoldenBaselinesSettingsSection`
/// （管理/导出/删除仍在设置区），这里只读展示：capturedAt、总耗时、
/// 「本机自采/软件内置」来源、相邻里程碑差分（标注「推算」）。
struct GoldenBaselineWorkspaceSection: View {
    @ObservedObject private var store = GoldenBaselineStore.shared
    @StateObject private var model = GoldenBaselineWorkspaceModel()
    @State private var showsManagement = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                header
                if model.isRefreshing, model.rows.isEmpty {
                    Text(L10n.t("正在读取基准包…"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                if model.rows.isEmpty {
                    Text(L10n.t("暂无基准包；完成一次无报错的全量刷机后会自动建档。"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("rlm-golden-baseline-empty")
                } else {
                    ForEach(model.rows) { row in
                        rowView(row)
                    }
                }
                Text(L10n.t(
                    "基准包只在「无报错成功」后后台脱敏建档；差分耗时由相邻里程碑时间戳推算，仅作参考，不代表本机成功。"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                DisclosureGroup(isExpanded: $showsManagement) {
                    GoldenBaselinesSettingsSection()
                        .padding(.top, 6)
                } label: {
                    Text(L10n.t("管理基准包"))
                        .font(.system(size: 10.5, weight: .medium))
                }
                .accessibilityIdentifier("rlm-golden-baseline-manage")
            }
            .padding(8)
        } label: {
            Label(L10n.t("黄金基准"), systemImage: "checkmark.seal")
                .font(.system(size: 12.5, weight: .semibold))
        }
        // 唯一读盘入口：视图出现时异步刷新；body 绝不读盘。
        .task { await model.refresh(from: store) }
        .accessibilityIdentifier("rlm-golden-baseline-section")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("\(model.rows.count) " + L10n.t("个基准包"))
                .font(.system(size: 10.5, weight: .medium))
            Text("· " + L10n.t("本机自采优先，软件内置回退"))
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Button(L10n.t("刷新")) {
                Task { await model.refresh(from: store) }
            }
            .buttonStyle(.borderless)
            .font(.system(size: 10, weight: .medium))
            .disabled(model.isRefreshing)
            .accessibilityIdentifier("rlm-golden-baseline-refresh")
        }
    }

    private func rowView(_ item: GoldenBaselineWorkspaceRow) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.green)
                Text(item.modelIdentifier)
                    .font(.system(size: 10.5, weight: .semibold,
                                  design: .monospaced))
                Text(item.tierTitle)
                    .font(.system(size: 9.5))
                    .padding(.horizontal, 5)
                    .background(Capsule().fill(Color.secondary.opacity(0.12)))
                Text(item.sourceLabel)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(item.source == .local
                                     ? Color.green : Color.secondary)
                    .accessibilityIdentifier("rlm-golden-baseline-source")
                Text(L10n.t("采集于") + " " + item.capturedAtText)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                if let duration = item.totalDurationText {
                    Text(L10n.t("总耗时") + " " + duration)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
            }
            if item.milestoneDeltas.isEmpty {
                Text(L10n.t("该基准包没有可推算的相邻里程碑（阶段过少）。"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
            } else {
                Text(L10n.t("相邻里程碑差分") + "："
                     + item.milestoneDeltas.prefix(3).map {
                         "\($0.fromTitle)→\($0.toTitle) \($0.displayText)"
                     }.joined(separator: " · "))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("rlm-golden-baseline-deltas")
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 5)
            .fill(Color.secondary.opacity(0.05)))
        .accessibilityIdentifier("rlm-golden-baseline-row")
    }
}
