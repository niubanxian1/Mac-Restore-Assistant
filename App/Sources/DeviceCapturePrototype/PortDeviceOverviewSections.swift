import AppKit
import SwiftUI

// MARK: - 纯格式化 / 数据投影
//
// 这些类型不读取新的系统数据源，只把 MinimalWorkbenchView 与
// DeviceControlPresentation 已有的 HPM / PD / 链路事实格式化成卡片文本。
// 任何缺失字段都以「未获取」或「—」呈现；没有实时电压/电流波形，
// 也没有从供电合约反推电源角色。

/// USB-PD 电源角色。只有系统明确给出角色时才显示 Source / Sink；
/// 当前 `HostPortLink` 与 `PanoramaPowerContract` 都没有解析该字段，
/// 因此界面默认显示「未获取」，绝不由供电合约猜测。
enum PortPowerRole: String, Equatable, Sendable {
    case source = "Source"
    case sink = "Sink"
}

enum PortOverviewLayout {
    /// USB 设备树默认折叠：卡片优先，完整树按需展开。
    static let usbTreeExpandedByDefault = false
    static let firmwareRowLimit = 4
    static let historyRowLimit = 5
}

enum PortOverviewFormat {
    static let missingValue = "未获取"
    static let absentValue = "—"

    static func hpmState(overcurrentCount: Int?) -> String {
        guard let overcurrentCount, overcurrentCount >= 0 else {
            return missingValue
        }
        return overcurrentCount == 0
            ? "正常"
            : "异常 · 过流 \(overcurrentCount)"
    }

    static func powerRole(_ role: PortPowerRole?) -> String {
        role?.rawValue ?? missingValue
    }

    static func voltage(millivolts: Int?) -> String {
        guard let millivolts, millivolts > 0 else { return absentValue }
        return String(format: "%.1f V", Double(millivolts) / 1_000)
    }

    static func current(milliamps: Int?) -> String {
        guard let milliamps, milliamps > 0 else { return absentValue }
        return String(format: "%.1f A", Double(milliamps) / 1_000)
    }

    static func power(milliwatts: Int?) -> String {
        guard let milliwatts, milliwatts > 0 else { return absentValue }
        return String(format: "%.1f W", Double(milliwatts) / 1_000)
    }

    /// 协商链路速率：优先使用系统给的 bps 数值；字符串回退只接受
    /// 「当前速率」措辞，明确带能力上限（up to / 最高 / capability）
    /// 的文本不冒充当前协商速率。
    static func linkSpeed(linkSpeedBps: Int?, link: HostPortLink?) -> String {
        if let linkSpeedBps, linkSpeedBps > 0 {
            return speedText(bps: linkSpeedBps)
        }
        guard let link else { return absentValue }
        var candidates: [String?] = [
            link.dataRateDescription,
            link.linkRateDescription,
            link.superspeedSignaling,
        ]
        for transport in link.activeTransportDetails {
            candidates.append(transport.dataRateDescription)
            candidates.append(transport.linkRateDescription)
        }
        for candidate in candidates {
            guard let text = trimmed(candidate),
                  !isCapabilityDescription(text) else { continue }
            return text
        }
        return absentValue
    }

    /// PD 合约摘要：供电来源（profile 名称）+ 电压 + 最大电流 + 最大功率。
    /// 该数值是系统登记的「合约上限」，不是实时电压/电流。
    static func pdContract(_ attribution: PanoramaPowerAttributionResult?) -> String {
        guard let attribution else { return missingValue }
        switch attribution {
        case .unique(let contract):
            let source = trimmed(contract.sourceName) ?? "USB-PD"
            return "\(source) · \(voltage(millivolts: contract.voltageMillivolts))"
                + " / \(current(milliamps: contract.maxCurrentMilliamps))"
                + " / \(power(milliwatts: contract.maxPowerMilliwatts))"
        case .conflicting:
            return "归属冲突"
        case .notUSBCOwned:
            return "非 USB-C"
        case .notProvided:
            return missingValue
        }
    }

    static func pdContractNote(
        _ attribution: PanoramaPowerAttributionResult?
    ) -> String? {
        if case .unique? = attribution {
            return "系统登记的 PD 合约上限；非实时电压/电流。"
        }
        return nil
    }

    // MARK: - R11.32A（A1-3）独立 PD 归属口径
    //
    // 只消费物理口快照的 `PortPowerDeliveryAttribution`，与 USB 设备/Hub 是否存在
    // 完全解耦：没有 USB 节点时也照常显示「此口检测到 PD 供电」。

    static func physicalPDContract(_ attribution: PortPowerDeliveryAttribution?) -> String {
        guard let attribution else { return missingValue }
        switch attribution {
        case .unique(let facts):
            let source = trimmed(facts.sourceName) ?? "USB-PD"
            return "\(source) · \(voltage(millivolts: facts.voltageMillivolts))"
                + " / \(current(milliamps: facts.maxCurrentMilliamps))"
                + " / \(power(milliwatts: facts.maxPowerMilliwatts))"
        case .conflicting:
            return "归属冲突（数据状态未知）"
        case .notDetected:
            return "此口未检测到 PD 供电"
        case .unknown:
            return missingValue + "（数据状态未知）"
        case .systemLevelExternalPower:
            return "系统级外接电源"
        }
    }

    static func physicalPDContractNote(
        _ attribution: PortPowerDeliveryAttribution?
    ) -> String? {
        guard let attribution else { return nil }
        switch attribution {
        case .unique(let facts):
            return facts.isDisplayComplete
                ? "此口检测到 PD 供电"
                : "此口检测到 PD 供电（数据状态未知）"
        case .conflicting:
            return "同号口/同根出现多份互相矛盾的合同：宁可未知，也不挑一个。"
        case .unknown:
            return "采样不完整或不可归属；数据状态未知，不猜测。"
        case .systemLevelExternalPower:
            return "系统级外接电源不属于任何一个端口。"
        case .notDetected:
            return nil
        }
    }

    private static func speedText(bps: Int) -> String {
        if bps >= 1_000_000_000 {
            let gbps = Double(bps) / 1_000_000_000
            return gbps == gbps.rounded()
                ? "\(Int(gbps)) Gb/s"
                : String(format: "%.1f Gb/s", gbps)
        }
        if bps >= 1_000_000 {
            let mbps = Double(bps) / 1_000_000
            return mbps == mbps.rounded()
                ? "\(Int(mbps)) Mb/s"
                : String(format: "%.1f Mb/s", mbps)
        }
        return "\(bps) bps"
    }

    private static func isCapabilityDescription(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("up to")
            || lowered.contains("最高")
            || lowered.contains("capab")
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

/// HPM / PD 卡片的可测试投影。所有输入都来自现有观察模型。
struct PortHPMStatusSnapshot: Equatable {
    let hpmText: String
    let powerRoleText: String
    let linkSpeedText: String
    let pdContractText: String
    let pdContractNote: String?

    static func make(
        overcurrentCount: Int?,
        powerRole: PortPowerRole?,
        attribution: PanoramaPowerAttributionResult?,
        linkSpeedBps: Int?,
        link: HostPortLink?,
        physicalPD: PortPowerDeliveryAttribution? = nil
    ) -> PortHPMStatusSnapshot {
        let pdText: String
        let pdNote: String?
        if let physicalPD {
            pdText = PortOverviewFormat.physicalPDContract(physicalPD)
            pdNote = PortOverviewFormat.physicalPDContractNote(physicalPD)
        } else {
            pdText = PortOverviewFormat.pdContract(attribution)
            pdNote = PortOverviewFormat.pdContractNote(attribution)
        }
        return PortHPMStatusSnapshot(
            hpmText: PortOverviewFormat.hpmState(
                overcurrentCount: overcurrentCount),
            powerRoleText: PortOverviewFormat.powerRole(powerRole),
            linkSpeedText: PortOverviewFormat.linkSpeed(
                linkSpeedBps: linkSpeedBps,
                link: link),
            pdContractText: pdText,
            pdContractNote: pdNote)
    }
}

// MARK: - 固件 / 预热投影

struct PortFirmwareRow: Equatable, Identifiable {
    let id: UUID
    let fileName: String
    let versionAndBuild: String
    let isPrewarmed: Bool

    var prewarmText: String { isPrewarmed ? "已预热" : "未预热" }
}

enum PortFirmwareSummary {
    static let emptyText = "未匹配到该机型的本地 IPSW"

    static func rows(
        matched: [FirmwareLibraryEntry],
        isPrewarmed: (URL) -> Bool
    ) -> [PortFirmwareRow] {
        matched.map { entry in
            let version = trimmed(entry.metadata?.productVersion)
            let build = trimmed(entry.metadata?.productBuild)
            let versionAndBuild: String
            switch (version, build) {
            case let (version?, build?):
                versionAndBuild = "\(version) (\(build))"
            case let (version?, nil):
                versionAndBuild = version
            case let (nil, build?):
                versionAndBuild = build
            case (nil, nil):
                versionAndBuild = PortOverviewFormat.missingValue
            }
            return PortFirmwareRow(
                id: entry.id,
                fileName: entry.url.lastPathComponent,
                versionAndBuild: versionAndBuild,
                isPrewarmed: isPrewarmed(entry.url))
        }
    }

    static func emptyHint(modelIdentifier: String?) -> String {
        guard let modelIdentifier = trimmed(modelIdentifier) else {
            return "当前设备机型未知；无法匹配本地 IPSW。"
        }
        return "本地固件库未找到支持 \(modelIdentifier) 的 IPSW。"
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

// MARK: - 历史卡片格式化

enum PortHistoryFormat {
    static func completionDate(_ record: RestoreHistoryRecord) -> Date {
        if let confirmed = record.lifecycle.outcomeConfirmed?.wallTime {
            return confirmed
        }
        if let exited = record.lifecycle.processExited?.wallTime {
            return exited
        }
        return record.lifecycle.userConfirmed.wallTime
    }

    static func timestampText(_ record: RestoreHistoryRecord) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: completionDate(record))
    }

    static func outcomeTitle(_ outcome: RestoreOutcome) -> String {
        switch outcome {
        case .success: return "成功"
        case .failure: return "失败"
        case .canceled: return "已取消"
        case .unknown: return "结果未知"
        }
    }

    static func firmwareLine(_ record: RestoreHistoryRecord) -> String {
        let version = record.productVersion?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let build = record.productBuild?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch (version?.isEmpty == false ? version : nil,
                build?.isEmpty == false ? build : nil) {
        case let (version?, build?):
            return "\(version) (\(build))"
        case let (version?, nil):
            return version
        case let (nil, build?):
            return build
        case (nil, nil):
            return PortOverviewFormat.missingValue
        }
    }

    /// R11.32A5（Track 3）：历史行展示已记录的通道类型与协商速率。
    ///
    /// 只读 Track 1 落在历史记录里的向后兼容三态字段
    /// （`usbLinkSpeedText` / `usbTopologyText` / `usedHighSpeedChannel`）；
    /// 缺字段时返回 `.hidden`，绝不按机型能力或当前实时链路猜测历史记录。
    static func channelPresentation(
        _ record: RestoreHistoryRecord
    ) -> HighSpeedChannelPresentation {
        HighSpeedChannelPresentation.make(
            HighSpeedChannelObservation.make(record: record))
    }

    /// 历史行紧凑文案；nil 表示该记录没有可展示的通道信息。
    static func channelText(_ record: RestoreHistoryRecord) -> String? {
        channelPresentation(record).displayText
    }
}

// MARK: - R11.32A（A1-3）四路通道迷你灯

/// 单路迷你灯的纯展示投影：严格三态，绝不承诺 CC1/CC2 极性或电气测量。
struct PortChannelLamp: Equatable, Identifiable {
    let kind: PortChannelKind
    let title: String
    let stateText: String
    let state: PortChannelState

    var id: String { kind.rawValue }
    var isActive: Bool { state == .active }
}

enum PortChannelLampPresentation {
    static let channelTitles: [PortChannelKind: String] = [
        .ccConnectionDetection: "CC 连接检测",
        .usb2: "USB2",
        .usb3: "USB3",
        .thunderbolt: "雷雳",
    ]

    static func stateText(_ state: PortChannelState) -> String {
        switch state {
        case .active: return "活跃"
        case .readInactive: return "已读未活跃"
        case .unknown: return "未知"
        }
    }

    static func lamps(for snapshot: PortChannelDisplaySnapshot) -> [PortChannelLamp] {
        PortChannelKind.allCases.map { kind in
            let state = snapshot[kind]
            return PortChannelLamp(
                kind: kind,
                title: L10n.t(channelTitles[kind] ?? kind.rawValue),
                stateText: stateText(state),
                state: state)
        }
    }

    /// 槽位能力另存：`nil`（未知）绝不等同于「不支持」。
    static func capabilityText(_ capability: PortSlotCapability) -> String {
        if capability.isEntirelyUnknown {
            return "槽位能力：未知"
        }
        var parts: [String] = []
        if capability.supportsUSB2 == true { parts.append("USB2") }
        if capability.supportsUSB3 == true { parts.append("USB3") }
        if capability.supportsThunderbolt == true { parts.append("雷雳/USB4") }
        return parts.isEmpty ? "槽位能力：未知" : "槽位能力：" + parts.joined(separator: " / ")
    }

    /// 独立 PD 归属摘要（数据缺失时明确「数据状态未知」）。
    static func powerDeliveryText(_ attribution: PortPowerDeliveryAttribution) -> String? {
        switch attribution {
        case .unique, .conflicting, .systemLevelExternalPower:
            return L10n.t(attribution.summaryText)
        case .notDetected:
            return nil
        case .unknown:
            return L10n.t(attribution.summaryText)
        }
    }
}

extension PortPowerDeliveryAttribution {
    /// 单一文案口径，避免 UI 各处自造措辞。
    var summaryText: String {
        switch self {
        case .unique(let facts):
            return facts.isDisplayComplete
                ? "此口检测到 PD 供电"
                : "此口检测到 PD 供电（数据状态未知）"
        case .conflicting:
            return "归属冲突（数据状态未知）"
        case .notDetected:
            return "此口未检测到 PD 供电"
        case .unknown:
            return "数据状态未知"
        case .systemLevelExternalPower:
            return "系统级外接电源"
        }
    }
}

/// R11.32A（A1-3）：端口英雄卡上的四路迷你灯条。
struct PortChannelLampStrip: View {
    let snapshot: PortChannelDisplaySnapshot
    let visual: MRAVisualTokens
    let increaseContrast: Bool
    /// R11.32A7（Track 2）：`PortCableTransportHint.cableBadgeText` 的只读原文
    /// （当前仅「主动线」）。由英雄卡按「`overviewPort?.link` + 本口观察设备」
    /// 一次性投影后传入；默认 `nil` 不改变其它调用。断线时 Track 1 已保证为
    /// `nil`，界面绝不残留旧徽章。
    var cableBadgeText: String? = nil

    @Environment(\.portDeviceZoomScale) private var zoomScale
    @Environment(\.workbenchFontScale) private var fontScale

    private func font(_ baseSize: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(
            size: PortDeviceZoomMetrics.fontSize(
                fontScale.fontSize(baseSize), scale: zoomScale),
            weight: weight)
    }

    var body: some View {
        let lamps = PortChannelLampPresentation.lamps(for: snapshot)
        let capability = PortChannelLampPresentation.capabilityText(
            snapshot.slotCapability)
        let pd = PortChannelLampPresentation.powerDeliveryText(
            snapshot.powerDelivery)
        // R11.32A7（Track 2）：冻结类型 `PortCableTransportHint` 的原文在渲染前
        // 统一经 `L10n.t` 包裹（四种语言命中翻译；缺词条时才回退中文源串）。
        let cableBadge = cableBadgeText.map { L10n.t($0) }
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 9) {
                ForEach(lamps) { lamp in
                    HStack(spacing: 3) {
                        Circle()
                            .fill(color(for: lamp.state)
                                .opacity(increaseContrast ? 1 : 0.9))
                            .frame(width: 5, height: 5)
                        Text(lamp.title)
                            .font(font(8.6, weight: .medium))
                            .foregroundStyle(visual.textTertiary)
                            .lineLimit(1)
                    }
                    .help(L10n.t("\(lamp.title)：\(lamp.stateText)"))
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(Text(
                        L10n.t("\(lamp.title)：\(lamp.stateText)")))
                    .accessibilityIdentifier("port-channel-lamp-\(lamp.kind.rawValue)")
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Text(L10n.t(capability))
                    .font(font(8.6))
                    .foregroundStyle(visual.textTertiary)
                    .lineLimit(1)
                // R11.32A7（Track 2）：紧凑中性胶囊（「主动线」），紧邻槽位能力。
                // 固定水平尺寸 + 单行，绝不挤压成截断残值。
                if let cableBadge {
                    Text(cableBadge)
                        .font(font(8.6, weight: .semibold))
                        .foregroundStyle(visual.textSecondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(
                            visual.textPrimary.opacity(
                                increaseContrast ? 0.10 : 0.06),
                            in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(
                                visual.textPrimary.opacity(
                                    increaseContrast ? 0.22 : 0.12),
                                lineWidth: 0.6)
                        }
                        .help(cableBadge)
                        .accessibilityIdentifier("port-channel-cable-badge")
                }
                if let pd {
                    Text(pd)
                        .font(font(8.8, weight: .medium))
                        .foregroundStyle(
                            snapshot.powerDelivery.isUnique
                                ? visual.stateSuccess
                                : visual.textTertiary)
                        .lineLimit(1)
                        .help(L10n.t(
                            "PD 归属唯一绑定当前物理根 + 端口；缺数据只显示「数据状态未知」。"))
                        .accessibilityIdentifier("port-channel-pd")
                }
                Spacer(minLength: 0)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("port-channel-lamp-strip")
    }

    private func color(for state: PortChannelState) -> Color {
        switch state {
        case .active: return visual.telemetryCyan
        case .readInactive: return visual.textTertiary
        case .unknown: return visual.stateNeutral
        }
    }
}

// MARK: - HPM / PD 卡片

struct PortHPMStatusCard: View {
    let snapshot: PortHPMStatusSnapshot
    let visual: MRAVisualTokens
    let increaseContrast: Bool
    /// R11.32A6（Track 2）：外接 Hub 简略模式。非 nil 时卡片内容收拢为单行摘要
    /// （保留本 struct 与左列调用点，遵守 `R11_31_1UITests:306-389`）。
    var hubSummary: String? = nil

    /// R11.24：由端口页注入的缩放值；在其他场景默认 1.0，保持原尺寸。
    @Environment(\.portDeviceZoomScale) private var zoomScale

    private func scaled(_ value: CGFloat) -> CGFloat {
        PortDeviceZoomMetrics.scaled(value, scale: zoomScale)
    }

    private func font(
        _ baseSize: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> Font {
        .system(
            size: PortDeviceZoomMetrics.fontSize(baseSize, scale: zoomScale),
            weight: weight,
            design: design)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: scaled(7)) {
            HStack(spacing: scaled(6)) {
                Image(systemName: "bolt.horizontal.circle")
                    .font(font(11.5, weight: .semibold))
                    .foregroundStyle(visual.telemetryCyan)
                Text(L10n.t("HPM / USB-PD"))
                    .font(font(
                        PortDeviceTypography.cardTitleSize,
                        weight: .semibold))
                    .foregroundStyle(visual.textSecondary)
                Spacer(minLength: scaled(4))
                Text(L10n.t("系统登记值"))
                    .font(font(PortDeviceTypography.cardMetaSize))
                    .foregroundStyle(visual.textTertiary)
            }

            if let hubSummary {
                hubSummaryRow(hubSummary)
            } else {
            HStack(alignment: .top, spacing: scaled(10)) {
                metric(
                    title: L10n.t("HPM 状态"),
                    value: snapshot.hpmText,
                    tone: snapshot.hpmText.hasPrefix("异常")
                        ? visual.stateError
                        : visual.textPrimary)
                metric(
                    title: L10n.t("供电角色"),
                    value: snapshot.powerRoleText,
                    tone: visual.textPrimary)
                metric(
                    title: L10n.t("链路速率"),
                    value: snapshot.linkSpeedText,
                    tone: visual.textPrimary)
            }

            HStack(alignment: .firstTextBaseline, spacing: scaled(6)) {
                Text(L10n.t("PD 合约"))
                    .font(font(PortDeviceTypography.cardMetaSize))
                    .foregroundStyle(visual.textTertiary)
                    .frame(width: scaled(60), alignment: .leading)
                Text(snapshot.pdContractText)
                    .font(font(
                        PortDeviceTypography.rowValueSize,
                        weight: .medium,
                        design: .monospaced))
                    .foregroundStyle(visual.textPrimary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }

            if let note = snapshot.pdContractNote {
                Text(L10n.t(note))
                    .font(font(PortDeviceTypography.secondaryBodySize))
                    .foregroundStyle(visual.textTertiary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            }
        }
        .padding(.horizontal, scaled(12))
        .padding(.vertical, scaled(9))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            visual.surfaceSubtle.opacity(increaseContrast ? 1 : 0.55),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    increaseContrast
                        ? visual.hairlineStrong
                        : visual.hairline,
                    lineWidth: increaseContrast ? 1 : 0.6)
        }
        .accessibilityIdentifier("port-hpm-pd-card")
    }

    /// R11.32A6（Track 2）：Hub 简略模式单行摘要。
    private func hubSummaryRow(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: scaled(5)) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(font(10, weight: .semibold))
                .foregroundStyle(visual.telemetryCyan)
            Text(L10n.t(text))
                .font(font(PortDeviceTypography.secondaryBodySize,
                           weight: .medium))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityIdentifier("port-hpm-pd-hub-summary")
    }

    private func metric(title: String, value: String, tone: Color) -> some View {
        VStack(alignment: .leading, spacing: scaled(2)) {
            Text(title)
                .font(font(PortDeviceTypography.cardMetaSize))
                .foregroundStyle(visual.textTertiary)
                .lineLimit(1)
            Text(value)
                .font(font(
                    PortDeviceTypography.metricValueSize,
                    weight: .semibold,
                    design: .monospaced))
                .foregroundStyle(tone)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 固件 / 预热卡片

struct PortFirmwarePrewarmCard: View {
    let modelIdentifier: String?
    let matchedEntries: [FirmwareLibraryEntry]
    let onOpenRestore: () -> Void
    let visual: MRAVisualTokens
    let increaseContrast: Bool

    @ObservedObject private var prewarm = PrewarmBundleManager.shared
    @Environment(\.portDeviceZoomScale) private var zoomScale

    private func scaled(_ value: CGFloat) -> CGFloat {
        PortDeviceZoomMetrics.scaled(value, scale: zoomScale)
    }

    private func font(
        _ baseSize: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> Font {
        .system(
            size: PortDeviceZoomMetrics.fontSize(baseSize, scale: zoomScale),
            weight: weight,
            design: design)
    }

    private var rows: [PortFirmwareRow] {
        PortFirmwareSummary.rows(matched: matchedEntries) { url in
            // 管理器会同时确认记录和缓存目录真实存在；外部删目录后不会
            // 继续显示「已预热」。
            prewarm.record(forIPSWAt: url) != nil
        }
    }

    private var visibleRows: [PortFirmwareRow] {
        Array(rows.prefix(PortOverviewLayout.firmwareRowLimit))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: scaled(6)) {
            HStack(spacing: scaled(6)) {
                Image(systemName: "shippingbox")
                    .font(font(11.5, weight: .semibold))
                    .foregroundStyle(visual.accentPrimary)
                Text(L10n.t("固件与预热"))
                    .font(font(
                        PortDeviceTypography.cardTitleSize,
                        weight: .semibold))
                    .foregroundStyle(visual.textSecondary)
                Spacer(minLength: scaled(4))
                if !matchedEntries.isEmpty {
                    Text(L10n.t("\(matchedEntries.count) 个匹配"))
                        .font(font(PortDeviceTypography.cardMetaSize))
                        .foregroundStyle(visual.textTertiary)
                }
                Button(L10n.t("前往固件与恢复")) { onOpenRestore() }
                    .buttonStyle(.plain)
                    .font(font(12, weight: .medium))
                    .foregroundStyle(visual.accentPrimary)
                    .accessibilityIdentifier("port-firmware-open-restore")
            }

            if rows.isEmpty {
                Text(L10n.t(PortFirmwareSummary.emptyText))
                    .font(font(
                        PortDeviceTypography.detailBodySize,
                        weight: .medium))
                    .foregroundStyle(visual.textSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(L10n.t(PortFirmwareSummary.emptyHint(
                    modelIdentifier: modelIdentifier)))
                    .font(font(PortDeviceTypography.secondaryBodySize))
                    .foregroundStyle(visual.textTertiary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(visibleRows) { row in
                    Button {
                        onOpenRestore()
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: scaled(7)) {
                            Text(row.versionAndBuild)
                                .font(font(
                                    PortDeviceTypography.rowValueSize,
                                    weight: .semibold,
                                    design: .monospaced))
                                .foregroundStyle(visual.textPrimary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            Text(row.fileName)
                                .font(font(PortDeviceTypography.secondaryBodySize))
                                .foregroundStyle(visual.textSecondary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                            Spacer(minLength: scaled(4))
                            Text(L10n.t(row.prewarmText))
                                .font(font(12, weight: .semibold))
                                .foregroundStyle(
                                    row.isPrewarmed
                                        ? visual.stateSuccess
                                        : visual.textTertiary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if rows.count > visibleRows.count {
                    Text(L10n.t("另有 \(rows.count - visibleRows.count) 个匹配未显示"))
                        .font(font(PortDeviceTypography.secondaryBodySize))
                        .foregroundStyle(visual.textTertiary)
                }
            }
        }
        .padding(.horizontal, scaled(12))
        .padding(.vertical, scaled(9))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            visual.surfaceSubtle.opacity(increaseContrast ? 1 : 0.55),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    increaseContrast
                        ? visual.hairlineStrong
                        : visual.hairline,
                    lineWidth: increaseContrast ? 1 : 0.6)
        }
        .accessibilityIdentifier("port-firmware-prewarm-card")
    }
}

// MARK: - 最近恢复历史卡片

struct PortRecentHistoryCard: View {
    let ecid: String?
    let visual: MRAVisualTokens
    let increaseContrast: Bool

    @State private var records: [RestoreHistoryRecord] = []
    @State private var isLoading = false
    @State private var loadFailed = false
    @Environment(\.portDeviceZoomScale) private var zoomScale

    private func scaled(_ value: CGFloat) -> CGFloat {
        PortDeviceZoomMetrics.scaled(value, scale: zoomScale)
    }

    private func font(
        _ baseSize: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> Font {
        .system(
            size: PortDeviceZoomMetrics.fontSize(baseSize, scale: zoomScale),
            weight: weight,
            design: design)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: scaled(6)) {
            HStack(spacing: scaled(6)) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(font(11.5, weight: .semibold))
                    .foregroundStyle(visual.textSecondary)
                Text(L10n.t("最近恢复历史"))
                    .font(font(
                        PortDeviceTypography.cardTitleSize,
                        weight: .semibold))
                    .foregroundStyle(visual.textSecondary)
                Spacer(minLength: scaled(4))
                if let ecid, !ecid.isEmpty {
                    Text(ecid)
                        .font(font(PortDeviceTypography.cardMetaSize, design: .monospaced))
                        .foregroundStyle(visual.textTertiary)
                        .lineLimit(1)
                }
            }

            content

            Text(L10n.t("历史记录只读；不会触发任何恢复操作。"))
                .font(font(PortDeviceTypography.secondaryBodySize))
                .foregroundStyle(visual.textTertiary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, scaled(12))
        .padding(.vertical, scaled(9))
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            visual.surfaceSubtle.opacity(increaseContrast ? 1 : 0.55),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    increaseContrast
                        ? visual.hairlineStrong
                        : visual.hairline,
                    lineWidth: increaseContrast ? 1 : 0.6)
        }
        .task(id: ecid ?? "") { await load() }
        .accessibilityIdentifier("port-recent-history-card")
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            HStack(spacing: scaled(6)) {
                ProgressView().controlSize(.mini)
                Text(L10n.t("正在读取恢复历史…"))
                    .font(font(PortDeviceTypography.cardMetaSize))
                    .foregroundStyle(visual.textTertiary)
                Spacer(minLength: 0)
            }
            .frame(minHeight: scaled(24))
        } else if records.isEmpty {
            Text(L10n.t(loadFailed
                ? "恢复历史暂不可用。"
                : "该设备暂无恢复历史。"))
                .font(font(
                    PortDeviceTypography.detailBodySize,
                    weight: .medium))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            ForEach(records) { record in
                historyRow(record)
            }
        }
    }

    /// R11.32A5（Track 3）：历史行在原有「固件 / 结果 / 时间」下补一行只读通道
    /// 信息（已记录的通道类型 + 协商速率 + 拓扑）；未记录时整行不出现。
    private func historyRow(_ record: RestoreHistoryRecord) -> some View {
        let channel = PortHistoryFormat.channelPresentation(record)
        return VStack(alignment: .leading, spacing: scaled(2)) {
            HStack(alignment: .firstTextBaseline, spacing: scaled(7)) {
                Image(systemName: outcomeSymbol(record.outcome))
                    .font(font(11, weight: .semibold))
                    .foregroundStyle(outcomeTone(record.outcome))
                    .frame(width: scaled(14))
                Text(PortHistoryFormat.firmwareLine(record))
                    .font(font(
                        PortDeviceTypography.rowValueSize,
                        weight: .semibold,
                        design: .monospaced))
                    .foregroundStyle(visual.textPrimary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Text(record.firmwareFileName)
                    .font(font(PortDeviceTypography.secondaryBodySize))
                    .foregroundStyle(visual.textSecondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Spacer(minLength: scaled(4))
                Text(L10n.t(PortHistoryFormat.outcomeTitle(record.outcome)))
                    .font(font(12, weight: .semibold))
                    .foregroundStyle(outcomeTone(record.outcome))
                    .lineLimit(1)
                Text(PortHistoryFormat.timestampText(record))
                    .font(font(PortDeviceTypography.cardMetaSize, design: .monospaced))
                    .foregroundStyle(visual.textTertiary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            if let channelText = channel.displayText {
                HStack(alignment: .firstTextBaseline, spacing: scaled(5)) {
                    Image(systemName: "cable.connector")
                        .font(font(9, weight: .semibold))
                        .foregroundStyle(channelTone(channel))
                    Text(L10n.t(channelText))
                        .font(font(PortDeviceTypography.cardMetaSize, weight: .medium))
                        .foregroundStyle(channelTone(channel))
                        .lineLimit(1)
                    if let topology = channel.detailText {
                        Text(L10n.t(topology))
                            .font(font(PortDeviceTypography.cardMetaSize))
                            .foregroundStyle(visual.textTertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, scaled(14 + 7))
                .accessibilityIdentifier(
                    "port-history-channel-\(record.attemptID.uuidString)")
            }
        }
        .accessibilityIdentifier(
            "port-history-row-\(record.attemptID.uuidString)")
    }

    private func channelTone(
        _ presentation: HighSpeedChannelPresentation
    ) -> Color {
        switch presentation.tone {
        case .highSpeed: return visual.stateSuccess
        case .normal: return visual.textSecondary
        case .neutral: return visual.textTertiary
        case .available: return visual.accentPrimary
        }
    }

    private func load() async {
        guard let ecid, !ecid.isEmpty else {
            records = []
            loadFailed = false
            isLoading = false
            return
        }
        isLoading = true
        loadFailed = false
        // 只读快照：RestoreWorkspaceModel 未公开 historyRecords；这里复用同一
        // RestoreHistoryStore（与 PortRecentTaskSummaryView 一致），不增加写入。
        let store = RestoreHistoryStore()
        do {
            let all = try await store.records()
            records = PortDeviceOverviewLogic.recentHistory(
                records: all,
                ecid: ecid,
                limit: PortOverviewLayout.historyRowLimit)
        } catch {
            records = []
            loadFailed = true
        }
        isLoading = false
    }

    private func outcomeSymbol(_ outcome: RestoreOutcome) -> String {
        switch outcome {
        case .success: return "checkmark.circle"
        case .failure: return "xmark.octagon"
        case .canceled: return "slash.circle"
        case .unknown: return "questionmark.circle"
        }
    }

    private func outcomeTone(_ outcome: RestoreOutcome) -> Color {
        switch outcome {
        case .success: return visual.stateSuccess
        case .failure: return visual.stateError
        case .canceled: return visual.textTertiary
        case .unknown: return visual.stateDFU
        }
    }
}

// MARK: - 底部 USB 设备树（默认折叠）

struct PortUSBTreeDisclosure<Content: View>: View {
    @Binding var isExpanded: Bool
    let detailText: String
    let isBusy: Bool
    let canExport: Bool
    let onRefresh: () -> Void
    let onExport: () -> Void
    let visual: MRAVisualTokens
    let increaseContrast: Bool
    @Environment(\.portDeviceZoomScale) private var zoomScale
    private let content: () -> Content

    private func scaled(_ value: CGFloat) -> CGFloat {
        PortDeviceZoomMetrics.scaled(value, scale: zoomScale)
    }

    private func font(
        _ baseSize: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> Font {
        .system(
            size: PortDeviceZoomMetrics.fontSize(baseSize, scale: zoomScale),
            weight: weight,
            design: design)
    }

    init(
        isExpanded: Binding<Bool>,
        detailText: String,
        isBusy: Bool,
        canExport: Bool,
        onRefresh: @escaping () -> Void,
        onExport: @escaping () -> Void,
        visual: MRAVisualTokens,
        increaseContrast: Bool,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self._isExpanded = isExpanded
        self.detailText = detailText
        self.isBusy = isBusy
        self.canExport = canExport
        self.onRefresh = onRefresh
        self.onExport = onExport
        self.visual = visual
        self.increaseContrast = increaseContrast
        self.content = content
    }

    var body: some View {
        VStack(spacing: 0) {
            // 刷新 / 导出始终可见：折叠完整树时不丢失这两个诊断入口。
            HStack(spacing: scaled(10)) {
                Spacer(minLength: scaled(4))
                Button(action: onRefresh) {
                    Text(L10n.t("刷新"))
                        .font(font(12, weight: .medium))
                        .foregroundStyle(
                            isBusy ? visual.textTertiary : visual.textSecondary)
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
                .help(L10n.t("重新读取系统只读快照"))
                .accessibilityIdentifier("port-usb-tree-refresh")

                Button(action: onExport) {
                    Text(L10n.t("导出诊断 JSON"))
                        .font(font(12, weight: .medium))
                        .foregroundStyle(
                            canExport
                                ? visual.accentPrimary
                                : visual.textTertiary)
                }
                .buttonStyle(.plain)
                .disabled(!canExport)
                .help(L10n.t("导出当前系统只读快照"))
                .accessibilityIdentifier("port-usb-tree-export")
            }
            .padding(.horizontal, scaled(14))
            .padding(.top, scaled(6))
            .padding(.bottom, scaled(2))

            DisclosureGroup(isExpanded: $isExpanded) {
                content()
            } label: {
                HStack(spacing: scaled(6)) {
                    Image(systemName: "list.bullet.indent")
                        .font(font(11.5, weight: .semibold))
                        .foregroundStyle(visual.textTertiary)
                    Text(L10n.t("完整 USB 设备树"))
                        .font(font(
                            PortDeviceTypography.cardTitleSize,
                            weight: .semibold))
                        .foregroundStyle(visual.textSecondary)
                    Text(detailText)
                        .font(font(PortDeviceTypography.cardMetaSize))
                        .foregroundStyle(visual.textTertiary)
                        .lineLimit(1)
                    Spacer(minLength: scaled(4))
                }
                .contentShape(Rectangle())
            }
            .font(font(12))
            .padding(.horizontal, scaled(14))
            .padding(.vertical, scaled(6))
        }
        .background(visual.canvasPrimary)
        .accessibilityIdentifier("port-device-usb-tree")
    }
}

// MARK: - R11.29：端口实时状态 / 排查指引 / 最近连接（全部只读）

/// 「端口实时状态」的纯投影。所有字段都来自既有观察结果，缺值显示「未获取」，
/// 任何一项都不由 UI 猜测，也不触发设备指令。
struct PortLiveStatusSnapshot: Equatable {
    let connectionText: String
    let linkSpeedText: String
    let recentChanges: Int
    let hpmText: String
    let powerRoleText: String
    let portNameText: String
    let observationWindowText: String

    var recentChangesText: String { "\(recentChanges) 次/分" }
    var hpmIsAbnormal: Bool { hpmText.hasPrefix("异常") }

    static func observeWindowText(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "未获取" }
        return String(format: "%.1f 秒", seconds)
    }

    static func make(
        observedMode: ObservedDeviceMode?,
        link: HostPortLink?,
        attribution: PanoramaPowerAttributionResult?,
        linkSpeedBps: Int?,
        recentChanges: Int,
        portName: String,
        observationWindowSeconds: TimeInterval
    ) -> PortLiveStatusSnapshot {
        let connection: String
        if let observedMode {
            connection = observedMode.title
        } else if link?.isConnected == true {
            // R11.30（P2-2）：HPM 控制器在线但目标机未枚举时，不能写「已连接」，
            // 否则与英雄卡「未连接」自相矛盾。
            connection = "未接目标机（HPM 控制器正常）"
        } else {
            connection = "空闲"
        }
        return PortLiveStatusSnapshot(
            connectionText: connection,
            linkSpeedText: PortOverviewFormat.linkSpeed(
                linkSpeedBps: linkSpeedBps, link: link),
            recentChanges: recentChanges,
            hpmText: PortOverviewFormat.hpmState(
                overcurrentCount: link?.overcurrentCount),
            powerRoleText: PortOverviewFormat.powerRole(nil),
            portNameText: portName,
            observationWindowText: observeWindowText(observationWindowSeconds))
    }
}

/// 「排查指引」的纯投影：只把已知状态翻译成只读建议，不做诊断、不承诺结果。
enum PortTroubleshootingGuide {
    static func lines(
        observedMode: ObservedDeviceMode?,
        recentChanges: Int
    ) -> [String] {
        var lines: [String] = []
        switch observedMode {
        case .dfu?:
            lines.append("已观察到 DFU：可继续进入恢复流程；系统观察到 DFU 不等于刷机成功。")
        case .recovery?:
            lines.append("已观察到恢复模式：先在「固件与恢复」确认目标，再执行恢复。")
        case .connected?:
            lines.append("已连接正常态 Mac：进入 DFU 前核对 ECID，确认是本次要操作的那一台。")
        case .unknown?:
            lines.append("当前模式未知：先刷新观察并确认设备身份，再执行任何写入操作。")
        case nil:
            lines.append("目标端口未枚举到设备：确认线缆两端，换已知正常接口后重试。")
        }
        if recentChanges >= 3 {
            lines.append("近 1 分钟重连 \(recentChanges) 次：优先更换线缆或接口，写入期间不要拔插。")
        } else {
            lines.append("连接稳定：操作期间保持线缆与端口不动，避免目标端口被重新枚举。")
        }
        lines.append("只有冻结目标端口上的唯一新 DFU 才触发早停；多设备或非目标端口出现 DFU 时不会早停。")
        lines.append("本页只读展示系统登记值，不发送任何设备指令。")
        return lines
    }
}

// MARK: - R11.32A5（Track 3）排障提效：DFU 口防插错速查 + 手动进 DFU 10 秒节拍器
//
// 两者都只服务现场操作：速查是纯静态只读文案；节拍器只在用户点按后创建
// 唯一一个 1 秒定时器，停止 / 重置 / 关闭 / 离页立即销毁，空闲 0 定时器。
// 不发送任何设备指令，不读写偏好，不创建 IOKit 监听器。

/// DFU 口防插错速查条目（只读静态事实，按机型分组）。
struct PortDFUPlacementEntry: Equatable, Identifiable {
    let id: String
    let modelText: String
    let portText: String
    let isHighlighted: Bool
}

/// DFU 口防插错速查：合同第四节要求高亮 2024 M4 MacBook Pro 14"（标准版 M4）
/// 与 2025 M4 MacBook Air 的「左侧靠前口（远离转轴）」。
enum PortDFUPlacementCheatSheet {
    static let entries: [PortDFUPlacementEntry] = [
        PortDFUPlacementEntry(
            id: "m4-macbook-pro-14-standard",
            modelText: "2024 M4 MacBook Pro 14\"（标准版 M4）",
            portText: "左侧靠前口（远离转轴）",
            isHighlighted: true),
        PortDFUPlacementEntry(
            id: "m4-macbook-air-2025",
            modelText: "2025 M4 MacBook Air",
            portText: "左侧靠前口（远离转轴）",
            isHighlighted: true),
        PortDFUPlacementEntry(
            id: "apple-silicon-other",
            modelText: "其余 Apple Silicon 笔记本",
            portText: "左侧靠转轴口",
            isHighlighted: false),
        PortDFUPlacementEntry(
            id: "intel-t2",
            modelText: "Intel + T2 笔记本",
            portText: "右侧 / 前口",
            isHighlighted: false),
        PortDFUPlacementEntry(
            id: "desktop",
            modelText: "台式机（Mac mini / Mac Studio）",
            portText: "网口 / 电源接口旁",
            isHighlighted: false),
    ]

    static let title = "DFU 口防插错速查"
    static let footnote =
        "DFU 口随机型不同；插错口会迟迟进不了 DFU。先按机型核对，再用下方 10 秒节拍器。"

    /// 紧凑单行文案（供纯文本断言与 tooltip 复用）。
    static var lines: [String] {
        entries.map { "\($0.modelText)：\($0.portText)" }
    }
}

/// 手动进 DFU 10 秒节拍器的阶段。
enum DFUHoldMetronomePhase: Equatable {
    case idle
    case holdFourKeys(second: Int)
    case holdPowerOnly

    var isRunning: Bool {
        if case .idle = self { return false }
        return true
    }
}

/// 手动进 DFU 10 秒节拍器的纯状态机（无定时器、无副作用）。
///
/// 阶段契约：`idle` → 用户启动 → `holdFourKeys(1...)` → 满 10 秒 →
/// `holdPowerOnly`（松开三键、继续按住电源键 5～10 秒直到出现 DFU）。
struct DFUHoldMetronomeMachine: Equatable {
    static let fourKeyHoldSeconds = 10
    static let fourKeyPrompt = "按住左 Ctrl + 左 Opt + 右 Shift + 电源键"
    static let powerOnlyPrompt = "松开三键，继续按住电源键 5～10 秒直到出现 DFU"
    static let idlePrompt =
        "点按「启动 10 秒节拍器」才开始倒计时；不启动不占定时器。"

    private(set) var phase: DFUHoldMetronomePhase = .idle

    var isRunning: Bool { phase.isRunning }

    var promptText: String {
        switch phase {
        case .idle: return Self.idlePrompt
        case .holdFourKeys: return Self.fourKeyPrompt
        case .holdPowerOnly: return Self.powerOnlyPrompt
        }
    }

    var progressText: String? {
        switch phase {
        case .idle, .holdPowerOnly: return nil
        case .holdFourKeys(let second):
            return "第 \(second) / \(Self.fourKeyHoldSeconds) 秒"
        }
    }

    var fraction: Double {
        switch phase {
        case .idle: return 0
        case .holdFourKeys(let second):
            let clamped = min(
                Self.fourKeyHoldSeconds,
                max(0, second))
            return Double(clamped) / Double(Self.fourKeyHoldSeconds)
        case .holdPowerOnly: return 1
        }
    }

    mutating func start() {
        phase = .holdFourKeys(second: 1)
    }

    /// 前进 1 秒；返回值表示「刚满 10 秒、应播放系统短提示音」。
    mutating func advanceOneSecond() -> Bool {
        switch phase {
        case .idle, .holdPowerOnly:
            return false
        case .holdFourKeys(let second):
            if second >= Self.fourKeyHoldSeconds {
                phase = .holdPowerOnly
                return true
            }
            phase = .holdFourKeys(second: second + 1)
            return false
        }
    }

    mutating func stop() {
        phase = .idle
    }

    mutating func reset() {
        phase = .idle
    }

    /// 仅截图夹具使用：直接进入指定展示阶段，不创建定时器。
    mutating func applyFixturePhase(_ phase: DFUHoldMetronomePhase) {
        self.phase = phase
    }
}

/// 截图夹具：`MRA_UI_DFU_METRONOME_FIXTURE` 仅在 `UIFixture.isActive` 时读取。
/// 生产路径不读该变量（`isFixtureActive == false` 时直接返回 nil）。
enum DFUHoldMetronomeFixtureMode: String, Equatable {
    /// 第 0 秒（未启动）。
    case idle = "0"
    /// 第 7 秒（四键期）。
    case seventhSecond = "7"
    /// 满 10 秒后的「松三键保电源」期。
    case done

    var phase: DFUHoldMetronomePhase {
        switch self {
        case .idle: return .idle
        case .seventhSecond: return .holdFourKeys(second: 7)
        case .done: return .holdPowerOnly
        }
    }

    static var knownValues: [String] { ["0", "7", "done"] }

    static func resolve(
        environment: [String: String],
        isFixtureActive: Bool
    ) -> DFUHoldMetronomeFixtureMode? {
        guard isFixtureActive else { return nil }
        let raw = environment["MRA_UI_DFU_METRONOME_FIXTURE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        guard !raw.isEmpty else { return nil }
        return DFUHoldMetronomeFixtureMode(rawValue: raw)
    }

    /// 截图夹具是否要求进入节拍器展示态（纯函数；`isFixtureActive == false` 时
    /// 不读取 `MRA_UI_DFU_METRONOME_FIXTURE`）。
    static func isPreviewRequested(
        environment: [String: String],
        isFixtureActive: Bool
    ) -> Bool {
        resolve(environment: environment, isFixtureActive: isFixtureActive) != nil
    }

    /// 视图 `@State` 初始值可用的非隔离夹具判定（与 `UIFixture.isActive` 同口径）。
    static func isFixtureEnvironmentActive(
        environment: [String: String]
    ) -> Bool {
        let raw = environment["MRA_UI_FIXTURE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !raw.isEmpty
    }
}

/// 节拍器控制器：唯一一个 1 秒 `Timer` 只在用户启动后创建，
/// `stop` / `reset` / `cancelOnDisappear` 立即销毁；空闲 0 定时器。
@MainActor
final class DFUHoldMetronomeController: ObservableObject {
    @Published private(set) var machine = DFUHoldMetronomeMachine()
    private(set) var chimeCount = 0
    private var timer: Timer?
    private let ping: () -> Void
    /// 仅截图夹具进入的静态展示态（不创建定时器；生产恒为 false）。
    private let fixturePreviewApplied: Bool

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isFixtureActive: Bool =
            DFUHoldMetronomeFixtureMode.isFixtureEnvironmentActive(
                environment: ProcessInfo.processInfo.environment),
        ping: @escaping () -> Void = { NSSound.beep() }
    ) {
        self.ping = ping
        let fixture = DFUHoldMetronomeFixtureMode.resolve(
            environment: environment,
            isFixtureActive: isFixtureActive)
        fixturePreviewApplied = fixture != nil
        if let fixture {
            machine.applyFixturePhase(fixture.phase)
        }
    }

    var isTimerActive: Bool { timer != nil }
    var phase: DFUHoldMetronomePhase { machine.phase }
    var isRunning: Bool { machine.isRunning }
    /// 截图夹具只改展示阶段，不创建定时器；用于卡片上如实标注「夹具预览」。
    var isFixturePreview: Bool { fixturePreviewApplied }

    func start() {
        guard timer == nil else { return }
        machine.start()
        let timer = Timer.scheduledTimer(
            withTimeInterval: 1.0,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// 定时器回调；测试可直接调用以确定性地推进 10 秒。
    func tick() {
        guard timer != nil else { return }
        if machine.advanceOneSecond() {
            chimeCount += 1
            ping()
            // 满 10 秒后不再需要 1 秒唤醒：立即停表，等待用户停止/重置。
            cancelTimer()
        }
    }

    func stop() {
        cancelTimer()
        machine.stop()
    }

    func reset() {
        cancelTimer()
        machine.reset()
    }

    /// 关闭弹层 / 离页 / 卡片被移除时调用：销毁定时器并回到空闲。
    func cancelOnDisappear() {
        cancelTimer()
        machine.reset()
    }

    private func cancelTimer() {
        timer?.invalidate()
        timer = nil
    }
}

/// R11.29：端口实时状态卡。与 HPM / 固件卡同一视觉层级。
struct PortLiveStatusCard: View {
    let snapshot: PortLiveStatusSnapshot
    let visual: MRAVisualTokens
    let increaseContrast: Bool
    /// R11.32A6（Track 2）：外接 Hub 简略模式——隐藏重复的「供电角色: 未获取」。
    var viaExternalHub: Bool = false

    @Environment(\.portDeviceZoomScale) private var zoomScale

    private func scaled(_ value: CGFloat) -> CGFloat {
        PortDeviceZoomMetrics.scaled(value, scale: zoomScale)
    }

    private func font(
        _ baseSize: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> Font {
        .system(
            size: PortDeviceZoomMetrics.fontSize(baseSize, scale: zoomScale),
            weight: weight,
            design: design)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: scaled(7)) {
            HStack(spacing: scaled(6)) {
                Image(systemName: "waveform.path.ecg")
                    .font(font(11.5, weight: .semibold))
                    .foregroundStyle(visual.telemetryCyan)
                Text(L10n.t("端口实时状态"))
                    .font(font(PortDeviceTypography.cardTitleSize, weight: .semibold))
                    .foregroundStyle(visual.textSecondary)
                Spacer(minLength: scaled(4))
                Text(L10n.t("只读"))
                    .font(font(PortDeviceTypography.cardMetaSize))
                    .foregroundStyle(visual.textTertiary)
            }

            HStack(alignment: .top, spacing: scaled(10)) {
                metric(L10n.t("连接状态"), snapshot.connectionText,
                       tone: visual.textPrimary)
                metric(L10n.t("链路速率"), snapshot.linkSpeedText,
                       tone: visual.textPrimary)
                metric(L10n.t("近 1 分钟变化"), snapshot.recentChangesText,
                       tone: snapshot.recentChanges >= 3
                           ? visual.stateDFU : visual.textPrimary)
            }
            HStack(alignment: .top, spacing: scaled(10)) {
                metric(L10n.t("HPM 过流"), snapshot.hpmText,
                       tone: snapshot.hpmIsAbnormal
                           ? visual.stateError : visual.textPrimary)
                if !viaExternalHub {
                    // R11.32A6（Track 2）：经由外接 Hub 时无直连 PD / CC 归属，
                    // 不重复渲染「供电角色: 未获取」。
                    metric(L10n.t("供电角色"), snapshot.powerRoleText,
                           tone: visual.textPrimary)
                }
                Spacer(minLength: 0)
            }
            Rectangle()
                .fill(visual.hairline)
                .frame(height: 0.6)
            HStack(alignment: .top, spacing: scaled(10)) {
                metric(L10n.t("目标端口"), snapshot.portNameText,
                       tone: visual.textSecondary)
                metric(L10n.t("DFU 观察窗"), snapshot.observationWindowText,
                       tone: visual.textSecondary)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, scaled(12))
        .padding(.vertical, scaled(9))
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            visual.surfaceSubtle.opacity(increaseContrast ? 1 : 0.55),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    increaseContrast ? visual.hairlineStrong : visual.hairline,
                    lineWidth: increaseContrast ? 1 : 0.6)
        }
        .accessibilityIdentifier("port-live-status-card")
    }

    private func metric(_ title: String, _ value: String, tone: Color) -> some View {
        VStack(alignment: .leading, spacing: scaled(2)) {
            Text(title)
                .font(font(PortDeviceTypography.cardMetaSize))
                .foregroundStyle(visual.textTertiary)
                .lineLimit(1)
            Text(value)
                .font(font(PortDeviceTypography.metricValueSize,
                           weight: .semibold, design: .monospaced))
                .foregroundStyle(tone)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// R11.29：排查指引卡。只读建议，不发送指令、不认定设备状态。
struct PortTroubleshootingGuideCard: View {
    let lines: [String]
    let visual: MRAVisualTokens
    let increaseContrast: Bool

    @Environment(\.portDeviceZoomScale) private var zoomScale
    /// R11.32A5（Track 3）：唯一一个 1 秒定时器随本卡生命周期创建/销毁；
    /// 卡片未创建（折叠）或离页时控制器不存在/已取消，空闲 0 定时器。
    @StateObject private var metronome = DFUHoldMetronomeController()

    private func scaled(_ value: CGFloat) -> CGFloat {
        PortDeviceZoomMetrics.scaled(value, scale: zoomScale)
    }

    private func font(
        _ baseSize: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> Font {
        .system(
            size: PortDeviceZoomMetrics.fontSize(baseSize, scale: zoomScale),
            weight: weight,
            design: design)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: scaled(6)) {
            HStack(spacing: scaled(6)) {
                Image(systemName: "stethoscope")
                    .font(font(11.5, weight: .semibold))
                    .foregroundStyle(visual.stateSuccess)
                Text(L10n.t("排查指引"))
                    .font(font(PortDeviceTypography.cardTitleSize, weight: .semibold))
                    .foregroundStyle(visual.textSecondary)
                Spacer(minLength: scaled(4))
            }

            ForEach(lines, id: \.self) { line in
                HStack(alignment: .top, spacing: scaled(5)) {
                    Image(systemName: "checkmark.circle")
                        .font(font(9.5, weight: .semibold))
                        .foregroundStyle(visual.stateSuccess)
                        .padding(.top, scaled(1))
                    Text(L10n.t(line))
                        .font(font(PortDeviceTypography.secondaryBodySize))
                        .foregroundStyle(visual.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }

            Rectangle()
                .fill(visual.hairline)
                .frame(height: 0.6)

            dfuPlacementSection
            metronomeSection
        }
        .padding(.horizontal, scaled(12))
        .padding(.vertical, scaled(9))
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            visual.surfaceSubtle.opacity(increaseContrast ? 1 : 0.55),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    increaseContrast ? visual.hairlineStrong : visual.hairline,
                    lineWidth: increaseContrast ? 1 : 0.6)
        }
        // 关闭 / 离页 / 卡片被移除：立即销毁定时器并回到空闲（空闲 0 定时器）。
        .onDisappear { metronome.cancelOnDisappear() }
        .accessibilityIdentifier("port-troubleshooting-guide-card")
    }

    /// R11.32A5（Track 3）：DFU 口防插错速查（只读静态事实，零系统调用）。
    private var dfuPlacementSection: some View {
        VStack(alignment: .leading, spacing: scaled(3)) {
            HStack(spacing: scaled(5)) {
                Image(systemName: "cable.connector.horizontal")
                    .font(font(10, weight: .semibold))
                    .foregroundStyle(visual.accentPrimary)
                Text(L10n.t(PortDFUPlacementCheatSheet.title))
                    .font(font(
                        PortDeviceTypography.cardMetaSize,
                        weight: .semibold))
                    .foregroundStyle(visual.textSecondary)
                Spacer(minLength: scaled(4))
                Text(L10n.t("只读速查"))
                    .font(font(9.5, weight: .medium))
                    .foregroundStyle(visual.textTertiary)
            }
            ForEach(PortDFUPlacementCheatSheet.entries) { entry in
                HStack(alignment: .top, spacing: scaled(5)) {
                    Circle()
                        .fill(entry.isHighlighted
                            ? visual.stateDFU
                            : visual.textTertiary)
                        .frame(width: scaled(4), height: scaled(4))
                        .padding(.top, scaled(4))
                    Text(L10n.t(entry.modelText))
                        .font(font(
                            PortDeviceTypography.cardMetaSize,
                            weight: .medium))
                        .foregroundStyle(entry.isHighlighted
                            ? visual.textPrimary
                            : visual.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(L10n.t(entry.portText))
                        .font(font(PortDeviceTypography.cardMetaSize))
                        .foregroundStyle(entry.isHighlighted
                            ? visual.stateDFU
                            : visual.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
            Text(L10n.t(PortDFUPlacementCheatSheet.footnote))
                .font(font(9.5))
                .foregroundStyle(visual.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("port-dfu-placement-cheatsheet")
    }

    /// R11.32A5（Track 3）：手动进 DFU 10 秒节拍器（按需启动，零常驻定时器）。
    private var metronomeSection: some View {
        VStack(alignment: .leading, spacing: scaled(4)) {
            HStack(spacing: scaled(5)) {
                Image(systemName: "metronome")
                    .font(font(10, weight: .semibold))
                    .foregroundStyle(visual.stateDFU)
                Text(L10n.t("手动进 DFU 10 秒节拍器"))
                    .font(font(
                        PortDeviceTypography.cardMetaSize,
                        weight: .semibold))
                    .foregroundStyle(visual.textSecondary)
                Spacer(minLength: scaled(4))
                Text(L10n.t(metronomeStatusText))
                    .font(font(9.5, weight: .medium))
                    .foregroundStyle(visual.textTertiary)
                    .accessibilityIdentifier("port-dfu-metronome-status")
            }
            Text(L10n.t(metronome.machine.promptText))
                .font(font(
                    PortDeviceTypography.cardMetaSize,
                    weight: metronome.isRunning ? .semibold : .regular))
                .foregroundStyle(metronome.isRunning
                    ? visual.textPrimary
                    : visual.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("port-dfu-metronome-prompt")
            if let progress = metronome.machine.progressText {
                HStack(spacing: scaled(6)) {
                    ProgressView(value: metronome.machine.fraction)
                        .progressViewStyle(.linear)
                        .frame(maxWidth: scaled(160))
                    Text(progress)
                        .font(font(10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(visual.textSecondary)
                        .accessibilityIdentifier("port-dfu-metronome-progress")
                }
            }
            HStack(spacing: scaled(8)) {
                if metronome.isRunning {
                    Button(L10n.t("停止")) { metronome.stop() }
                        .controlSize(.small)
                        .accessibilityIdentifier("port-dfu-metronome-stop")
                    Button(L10n.t("重置")) { metronome.reset() }
                        .controlSize(.small)
                        .accessibilityIdentifier("port-dfu-metronome-reset")
                } else {
                    Button(L10n.t("启动 10 秒节拍器")) { metronome.start() }
                        .controlSize(.small)
                        .accessibilityIdentifier("port-dfu-metronome-start")
                }
                Spacer(minLength: 0)
                Text(L10n.t("关闭 / 离页自动取消计时"))
                    .font(font(9.5))
                    .foregroundStyle(visual.textTertiary)
            }
        }
        .accessibilityIdentifier("port-dfu-metronome")
    }

    private var metronomeStatusText: String {
        if metronome.isFixturePreview {
            return "截图夹具预览（未启动定时器）"
        }
        return metronome.isTimerActive ? "计时中" : "未启动 · 不占定时器"
    }
}

/// R11.29：「最近连接」卡。只读复用既有连接变化记录。
struct PortRecentConnectionsCard: View {
    let events: [ConnectionChangeEvent]
    let visual: MRAVisualTokens
    let increaseContrast: Bool

    @Environment(\.portDeviceZoomScale) private var zoomScale

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private func scaled(_ value: CGFloat) -> CGFloat {
        PortDeviceZoomMetrics.scaled(value, scale: zoomScale)
    }

    private func font(
        _ baseSize: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> Font {
        .system(
            size: PortDeviceZoomMetrics.fontSize(baseSize, scale: zoomScale),
            weight: weight,
            design: design)
    }

    private var visibleEvents: [ConnectionChangeEvent] {
        Array(events.prefix(4))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: scaled(6)) {
            HStack(spacing: scaled(6)) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(font(11.5, weight: .semibold))
                    .foregroundStyle(visual.accentPrimary)
                Text(L10n.t("最近连接"))
                    .font(font(PortDeviceTypography.cardTitleSize, weight: .semibold))
                    .foregroundStyle(visual.textSecondary)
                Spacer(minLength: scaled(4))
                Text(L10n.t("只读"))
                    .font(font(PortDeviceTypography.cardMetaSize))
                    .foregroundStyle(visual.textTertiary)
            }

            if visibleEvents.isEmpty {
                Text(L10n.t("暂无连接变化记录。"))
                    .font(font(PortDeviceTypography.detailBodySize, weight: .medium))
                    .foregroundStyle(visual.textSecondary)
                Text(L10n.t("插拔或模式切换后，这里会出现只读的重连/掉线记录。"))
                    .font(font(PortDeviceTypography.secondaryBodySize))
                    .foregroundStyle(visual.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(visibleEvents) { event in
                    HStack(alignment: .firstTextBaseline, spacing: scaled(6)) {
                        Text(Self.timeFormatter.string(from: event.timestamp))
                            .font(font(PortDeviceTypography.cardMetaSize,
                                       design: .monospaced))
                            .foregroundStyle(visual.textTertiary)
                            .fixedSize(horizontal: true, vertical: false)
                        Text(L10n.localizedPortName(event.portLabel))
                            .font(font(PortDeviceTypography.cardMetaSize, weight: .medium))
                            .foregroundStyle(visual.textSecondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Text(L10n.t(event.fact))
                            .font(font(PortDeviceTypography.cardMetaSize))
                            .foregroundStyle(visual.textTertiary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(.horizontal, scaled(12))
        .padding(.vertical, scaled(9))
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            visual.surfaceSubtle.opacity(increaseContrast ? 1 : 0.55),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    increaseContrast ? visual.hairlineStrong : visual.hairline,
                    lineWidth: increaseContrast ? 1 : 0.6)
        }
        .accessibilityIdentifier("port-recent-connections-card")
    }
}

// MARK: - R11.32A6（Track 2）Hub 只读子行 / 简略模式 / 冻结身份 / 左栏通道单行
//
// 本段全部为**纯投影**：只消费既有只读事实（观察设备、恢复任务冻结目标、
// Track 1 链路快照字段），不读 IOKit、不写校准、不做任何持久化。

extension WorkbenchPortListMetrics {
    /// R11.32A6（Track 2）：Hub 下游缩进子行的固定行高（只读展示，不撑破 190pt
    /// 上限的既有语义——子行也参与同一上限累加）。
    static let hubChildRowHeight: CGFloat = 32
    /// 子行缩进（视觉从属于主机口行）。
    static let hubChildIndent: CGFloat = 18

    /// 保留旧 `rowHeight(connected:)` 签名与 `maximumHeight`/190pt 常量，
    /// 新增 Hub 子行高度重载。
    static func rowHeight(connected: Bool, hubChild: Bool) -> CGFloat {
        hubChild ? hubChildRowHeight : rowHeight(connected: connected)
    }

    /// 主机口行 + Hub 子行的混合高度累加（仍受 `cap` 上限约束）。
    static func contentHeight(
        rowHeights: [CGFloat],
        hubChildRowCounts: [Int],
        spacing: CGFloat = rowSpacing,
        cap: CGFloat = maximumHeight
    ) -> CGFloat {
        guard rowHeights.count == hubChildRowCounts.count
                || hubChildRowCounts.isEmpty else {
            return contentHeight(rowHeights: rowHeights, spacing: spacing, cap: cap)
        }
        var heights: [CGFloat] = []
        heights.reserveCapacity(rowHeights.count * 2)
        for (index, row) in rowHeights.enumerated() {
            heights.append(row)
            let children = index < hubChildRowCounts.count
                ? hubChildRowCounts[index] : 0
            for _ in 0..<max(0, children) {
                heights.append(hubChildRowHeight)
            }
        }
        return contentHeight(rowHeights: heights, spacing: spacing, cap: cap)
    }
}

/// R11.32A6（Track 2）：Hub 下游只读设备行投影。
///
/// 与 Track 1 `HubDownstreamDeviceItem` 的稳定三键同构（`parentPortKey` /
/// `hubPortNumber` / `canonicalECID`），视图层只读展示；`restoreTargetID` 存在时
/// 子行点击只更新恢复查看选中（`restore.selectTarget`），绝不调用
/// `device.selectPort` 污染校准。
struct WorkbenchHubDownstreamItem: Identifiable, Equatable, Sendable {
    let parentPortKey: String
    let hubName: String?
    let hubPortNumber: Int?
    let deviceLabel: String
    let canonicalECID: String?
    let restoreTargetID: String?

    var id: String {
        let ecid = canonicalECID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = hubPortNumber.map(String.init) ?? "-"
        return "\(parentPortKey)|\(port)|\(ecid?.isEmpty == false ? ecid! : deviceLabel)"
    }

    var isActiveRestore: Bool { restoreTargetID != nil }
}

extension WorkbenchHubDownstreamItem {
    /// R11.32A6（Track 2）：直接消费 Track 1 冻结纯值模型
    /// `HubDownstreamDeviceItem`（`parentPortKey` / `hubName` / `hubPortNumber` /
    /// `canonicalECID` / `deviceName` / `isActiveRestore`），只补视图层需要的
    /// `restoreTargetID`（由调用方按 ECID 查找，绝不新建第二套身份来源）。
    init(
        _ deviceItem: HubDownstreamDeviceItem,
        restoreTargetID: String? = nil
    ) {
        self.parentPortKey = deviceItem.parentPortKey
        self.hubName = deviceItem.hubName
        self.hubPortNumber = deviceItem.hubPortNumber
        self.deviceLabel = deviceItem.deviceName
        self.canonicalECID = deviceItem.canonicalECID
        self.restoreTargetID = restoreTargetID
    }
}

/// Hub 只读展示的唯一纯投影（子行文案 / 英雄卡标题 / 切换条可见性 / 简略摘要）。
enum WorkbenchHubProjection {
    /// R11.32A6：Hub 简略模式下 HPM / USB-PD 卡的单行干净摘要。
    static let simplifiedPDSummary = "经由外接 Hub · 仅透传 USB 数据，无直连 PD / CC"

    static func isExternalHub(hubName: String?) -> Bool {
        guard let hubName else { return false }
        return !hubName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func childRowText(_ item: WorkbenchHubDownstreamItem) -> String {
        let portText = item.hubPortNumber.map { "Hub 口 \($0)" } ?? "Hub 下游"
        let label = item.deviceLabel.trimmingCharacters(
            in: .whitespacesAndNewlines)
        return "↳ " + portText + " · " + (label.isEmpty ? "未知设备" : label)
    }

    /// 英雄卡标题：`左侧下方 · Hub 口 3`（无 Hub 下游时保持原端口名）。
    static func heroTitle(
        base: String,
        selected: WorkbenchHubDownstreamItem?
    ) -> String {
        guard let selected else { return base }
        let portText = selected.hubPortNumber.map { "Hub 口 \($0)" } ?? "Hub 下游"
        return base + " · " + portText
    }

    /// `经由 <Hub名>`（Hub 名缺失时返回 nil，不渲染第二行）。
    static func hubNameLine(
        _ selected: WorkbenchHubDownstreamItem?
    ) -> String? {
        guard let selected,
              isExternalHub(hubName: selected.hubName),
              let hubName = selected.hubName else { return nil }
        return "经由 " + hubName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 同 Hub ≥2 台才出现横向切换胶囊；拔剩 1 台自动消失。
    static func showsSwitcher(_ items: [WorkbenchHubDownstreamItem]) -> Bool {
        items.count >= 2
    }
}

/// 从既有只读事实投影 Hub 下游行（1 台起；同 Hub 多台时按 canonicalECID 去重）。
enum WorkbenchHubDownstreamProjection {
    static func items(
        portKey: String,
        observed: ObservedDevice?,
        primary: RestoreTaskSnapshot?,
        secondary: RestoreTaskSnapshot?
    ) -> [WorkbenchHubDownstreamItem] {
        let hubName = observed?.hubName
        guard WorkbenchHubProjection.isExternalHub(hubName: hubName) else {
            return []
        }
        var result: [WorkbenchHubDownstreamItem] = []
        let observedECID = normalizedECID(observed?.ecid)
        if let ecid = observedECID {
            let label = observed?.modelIdentifier
                ?? observed?.catalogDisplayName
                ?? observed?.product
                ?? "未知设备"
            result.append(WorkbenchHubDownstreamItem(
                parentPortKey: portKey,
                hubName: hubName,
                hubPortNumber: nil,
                deviceLabel: label,
                canonicalECID: ecid,
                restoreTargetID: nil))
        }
        let tasks = [primary, secondary].compactMap { $0 }
        for task in tasks where task.outcome == nil {
            guard let taskPort = task.target.portKey,
                  taskPort == portKey else { continue }
            let ecid = normalizedECID(task.target.canonicalHex)
            if let ecid,
               result.contains(where: {
                   normalizedECID($0.canonicalECID)
                       .map { $0.caseInsensitiveCompare(ecid) == .orderedSame }
                       ?? false
               }) {
                continue
            }
            let label = task.target.productType
                ?? task.target.machineIdentifier
                ?? task.target.displayName
            result.append(WorkbenchHubDownstreamItem(
                parentPortKey: portKey,
                hubName: hubName,
                hubPortNumber: nil,
                deviceLabel: label,
                canonicalECID: ecid,
                restoreTargetID: task.id.uuidString))
        }
        return result
    }

    private static func normalizedECID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// R11.32A6（Track 2）：英雄卡身份展示的唯一纯投影（不改 `PortIdentitySummary.make`）。
///
/// 实时观察值优先；只有当活跃恢复任务与当前视图设备 `canonicalECID` 严格一致
/// （或调用方已按冻结 `attemptID` 绑定该任务、`observed == nil`）时，才回退到
/// `task.target` 的机型 / A 号与 CPID / BDID，并标记「冻结身份」。
/// 不同 ECID 的空闲机绝不串台显示旧机型。
struct PortHeroIdentityPresentation: Equatable {
    let modelAndANumber: String
    let ecid: String
    let cpidBDID: String
    let mode: String
    let isFrozenIdentity: Bool

    static func make(
        observed: ObservedDevice?,
        activeTask: RestoreTaskSnapshot?,
        modeText: String? = nil
    ) -> PortHeroIdentityPresentation {
        let liveSummary = PortIdentitySummary.make(
            modelIdentifier: observed?.modelIdentifier,
            chipID: observed?.chipID,
            boardID: observed?.boardID,
            ecid: observed?.ecid,
            mode: modeText ?? observed?.mode.title ?? "未连接")
        guard let task = matchedTask(observed: observed, activeTask: activeTask) else {
            return PortHeroIdentityPresentation(
                modelAndANumber: liveSummary.modelAndANumber,
                ecid: liveSummary.ecid,
                cpidBDID: liveSummary.cpidBDID,
                mode: liveSummary.mode,
                isFrozenIdentity: false)
        }
        let frozenSummary = PortIdentitySummary.make(
            modelIdentifier: task.target.productType,
            chipID: task.target.chipID,
            boardID: task.target.boardID,
            ecid: task.target.canonicalHex,
            mode: task.target.mode.title)
        var usedFrozen = false
        let modelAndANumber: String
        if let model = observed?.modelIdentifier,
           !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            modelAndANumber = liveSummary.modelAndANumber
        } else {
            modelAndANumber = frozenSummary.modelAndANumber
            usedFrozen = true
        }
        let cpidBDID: String
        if observed?.chipID != nil || observed?.boardID != nil {
            cpidBDID = liveSummary.cpidBDID
        } else {
            cpidBDID = frozenSummary.cpidBDID
            usedFrozen = true
        }
        let ecid = (observed?.ecid?.isEmpty == false)
            ? liveSummary.ecid
            : frozenSummary.ecid
        let mode = observed == nil ? frozenSummary.mode : liveSummary.mode
        return PortHeroIdentityPresentation(
            modelAndANumber: modelAndANumber,
            ecid: ecid,
            cpidBDID: cpidBDID,
            mode: mode,
            isFrozenIdentity: usedFrozen)
    }

    /// 冻结身份徽标文案（nil 表示当前是实时身份）。
    var frozenBadgeText: String? {
        isFrozenIdentity ? "冻结身份" : nil
    }

    private static func matchedTask(
        observed: ObservedDevice?,
        activeTask: RestoreTaskSnapshot?
    ) -> RestoreTaskSnapshot? {
        guard let activeTask, activeTask.outcome == nil else { return nil }
        guard let observed else {
            // `observed == nil`（RestoreOS 描述符缺失）：调用方只能把「已按冻结
            // attemptID 绑定到当前视图」的任务传进来，否则不传。
            return activeTask
        }
        guard let observedECID = observed.ecid?
            .trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        let taskECID = activeTask.target.canonicalHex
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !observedECID.isEmpty, !taskECID.isEmpty else { return nil }
        // 严格匹配：大小写不敏感但必须完全相等；不同 ECID 空闲机绝不串台。
        return observedECID.caseInsensitiveCompare(taskECID) == .orderedSame
            ? activeTask : nil
    }
}

/// R11.32A6（Track 2）：左栏「快捷控制」区当前选中口的完整通道状态单行投影。
///
/// 数据只来自既有 `USBLinkSpeedCenter.displaySnapshot` / `Track2USBLampPresentation`
/// 语义，不新建第二套通道状态来源；随选中口切换，永不跨口串台。
struct PortRailChannelStatusInput: Equatable {
    let hasSelectedPort: Bool
    let hasDevice: Bool
    let speedText: String?
    let usedHighSpeedChannel: Bool?
    let topologyText: String?
    let verifiedModelText: String?
    let isAvailableHighSpeedModel: Bool
    let isWarning: Bool
}

enum PortRailChannelLineProjection {
    static func line(for input: PortRailChannelStatusInput) -> String {
        guard input.hasSelectedPort else {
            return "通道：未选择物理端口"
        }
        guard input.hasDevice else {
            return "通道：未连接（等待本口设备）"
        }
        if input.isWarning {
            return "通道：协商异常（请重连后重试）"
        }
        let speed = input.speedText?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !speed.isEmpty else {
            return input.isAvailableHighSpeedModel
                ? "通道：可用高速通道（等待协商速率）"
                : "通道：未获取（等待协商速率）"
        }
        let topology = input.topologyText?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let topologySuffix = topology.isEmpty ? "" : " · " + topology
        switch input.usedHighSpeedChannel {
        case .some(true):
            return "通道：高速通道 · " + speed + topologySuffix
        case .some(false):
            let verified = input.verifiedModelText?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let verifiedSuffix = input.isAvailableHighSpeedModel
                && !verified.isEmpty ? "（\(verified)）" : ""
            return "通道：正常刷机 · " + speed + verifiedSuffix
        case .none:
            return "通道：USB 协商速率 " + speed + "（通道类型未确认）"
        }
    }
}
