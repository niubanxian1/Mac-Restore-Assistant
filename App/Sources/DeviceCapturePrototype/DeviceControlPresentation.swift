import Foundation
import AppKit

// MARK: - R11.32A3（P1-6 UI）：NSSavePanel / NSOpenPanel 非阻塞入口

/// 所有 Track-2 拥有的面板统一走 `NonBlockingPanel`（同一份 AppKit 行为）：
/// - 有可见窗口 → `beginSheetModal(for:)` 绑定发起窗口；
/// - 无窗口 / 窗口已不可见 → 回退 `begin`（应用模态，仍不阻塞主线程）；
/// - 取消（`.cancel` / `.abort`）与窗口关闭都由 AppKit 结束 sheet 后回调；
/// - 绝不再调用同步 `runModal()`。
extension NonBlockingPanel {
    @MainActor
    static func present(
        _ panel: NSSavePanel,
        completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        if let window, window.isVisible {
            panel.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated {
                    completion(response)
                }
            }
        } else {
            panel.begin { response in
                MainActor.assumeIsolated {
                    completion(response)
                }
            }
        }
    }

    /// 异步便捷入口：只有用户确认且选择了 URL 才返回；取消/关窗返回 nil。
    @MainActor
    static func chosenURL(_ panel: NSSavePanel) async -> URL? {
        await withCheckedContinuation { continuation in
            present(panel) { response in
                continuation.resume(
                    returning: response == .OK ? panel.url : nil)
            }
        }
    }
}

struct TechnicalDetailRow: Identifiable, Equatable {
    var id: String { group + "/" + name }
    var group: String
    var name: String
    var value: String
}

struct SelectedHostPortDetail: Equatable {
    var hasSelection: Bool
    var controllerText: String
    var portNumberText: String
    var ridText: String
    var slotText: String
    var builtInCalibrationText: String
    var adoptedCalibrationText: String
    var hostModelText: String
}

struct SelectedPortDetail: Equatable {
    var title: String
    var hasCurrentDevice: Bool
    var currentHeadline: String
    var ecid: String?
    var serial: String?
    var lastIdentified: String?
    var connectionSummary: String?
    var reconnectText: String?
    var technicalRows: [TechnicalDetailRow]
    var recentChanges: [ConnectionChangeEvent]

    var emptyChangesText: String { "本次打开后暂无连接变化" }
}

struct PortIdentityProjection: Equatable {
    let firstLine: String
    let secondLine: String
    let accessibilityLabel: String
}

struct MainPortUSBProjection: Equatable {
    let displayName: String?
    let isMacEvidence: Bool
    let modeText: String
    let evidence: String
    var powerAttribution: PanoramaPowerAttributionResult = .notProvided
}

enum PanoramaUSBStatisticsPresentation {
    static func rows(
        for statistics: PanoramaUSBRootStatistics
    ) -> [TechnicalDetailRow] {
        var rows: [TechnicalDetailRow] = []
        func append(_ name: String, _ value: Int?) {
            guard let value else { return }
            rows.append(TechnicalDetailRow(
                group: "USB 根端口统计",
                name: name,
                value: value == 0xFFFF ? "0xFFFF（饱和/不可用）" : String(value)))
        }
        append("link-error-count", statistics.linkErrorCount)
        append("连接次数", statistics.connectCount)
        append("过流次数", statistics.overcurrentCount)
        append("枚举失败次数", statistics.enumerationFailureCount)
        append("USB3 链路失败次数", statistics.usb3LinkFailureCount)
        return rows
    }
}

enum PhysicalPortListPriority: Int, Comparable {
    case identifiedMac = 0
    case unknownMac = 1
    case usbHubOrPeripheral = 2
    case ownedCable = 3
    case ownedPeerOrPower = 4
    case noDevice = 5

    static func < (lhs: PhysicalPortListPriority, rhs: PhysicalPortListPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

enum DeviceDisplayIdentity {
    /// Serial is only a clearly identified device serial; never a USB product string or ECID.
    static func displaySerial(from device: ObservedDevice) -> String? {
        let raw = device.serial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if raw.localizedCaseInsensitiveContains("Apple Mobile Device") { return nil }
        if raw.range(of: "ECID:", options: .caseInsensitive) != nil { return nil }
        if let ecid = device.ecid, raw.caseInsensitiveCompare(ecid) == .orderedSame { return nil }
        if ECIDIdentity(hex: raw) != nil { return nil }
        return raw
    }

    /// Do not invent a marketing model from USB product text or host calibration.
    /// When DFU is recognized but no identified model is available, say so explicitly
    /// instead of showing 「无设备」 or a bare mode with no model context.
    static func currentHeadline(
        mode: ObservedDeviceMode?,
        identifiedModel: String?,
        modelIsCandidate: Bool = false
    ) -> String {
        // Only an explicit machine identifier is a model. `Mac` or
        // `Apple Mobile Device (DFU Mode)` must never become one.
        let model = TargetModelCatalog.identifier(from: identifiedModel)
        let modelText = model.map(TargetModelCatalog.displayName(for:))
        let candidateSuffix = modelIsCandidate ? " · 候选" : ""
        if let mode {
            switch mode {
            case .connected:
                if let modelText { return "\(modelText) · 已连接\(candidateSuffix)" }
                return "已连接 Mac · 具体机型未知"
            case .dfu:
                if let modelText { return "\(modelText) · DFU\(candidateSuffix)" }
                return "DFU · 机型未识别"
            case .recovery:
                if let modelText { return "\(modelText) · Recovery\(candidateSuffix)" }
                return "Recovery"
            case .unknown:
                if let modelText { return "\(modelText) · 未知模式\(candidateSuffix)" }
                return "未知模式"
            }
        }
        if let modelText { return modelText + candidateSuffix }
        return "当前未识别到设备"
    }

    static func currentHeadline(
        mode: ObservedDeviceMode?,
        resolution: ResolvedMacIdentity?
    ) -> String {
        guard let resolution else {
            return currentHeadline(
                mode: mode, identifiedModel: nil, modelIsCandidate: false)
        }
        let modeText = mode?.title ?? "未知模式"
        switch resolution.state {
        case .confirmedCurrent:
            return marketingHeadline(resolution, mode: modeText)
        case .uniqueCurrentMatch:
            return marketingHeadline(resolution, mode: modeText) + " · 唯一匹配"
        case .candidates:
            if resolution.modelIdentifiers.count == 1 {
                return marketingHeadline(resolution, mode: modeText) + " · 候选"
            }
            return "\(resolution.modelIdentifiers.count) 个机型候选 · \(modeText)"
        case .conflict:
            return "身份冲突 · \(modeText)"
        case .historicalHintOnly:
            return "\(modeText) · 当前无身份证据"
        case .unknown:
            return currentHeadline(
                mode: mode, identifiedModel: nil, modelIsCandidate: false)
        }
    }

    private static func marketingHeadline(
        _ resolution: ResolvedMacIdentity,
        mode: String
    ) -> String {
        if resolution.modelIdentifiers.count == 1,
           let identifier = resolution.modelIdentifiers.first {
            let preferred = TargetModelCatalog.displayName(for: identifier)
            if preferred.caseInsensitiveCompare(identifier) != .orderedSame,
               !preferred.contains("候选") {
                let localized = L10n.code() == "zh-Hans"
                    ? preferred : L10n.t(preferred)
                return "\(localized) · \(mode)"
            }
        }
        let names = Array(Set(resolution.records.map(\.marketingName))).sorted()
        let model = names.count == 1
            ? names[0]
            : resolution.modelIdentifiers.first.map(TargetModelCatalog.displayName(for:))
        if let model, !model.isEmpty {
            return "\(model) · \(mode)"
        }
        return mode
    }
}

extension DeviceControlModel {
    var priorityOrderedDisplayPorts: [LiveHostPort] {
        matchedLivePorts.sorted { lhs, rhs in
            let left = portListPriority(for: lhs)
            let right = portListPriority(for: rhs)
            if left != right { return left < right }
            let leftRank = displayPortRank(lhs)
            let rightRank = displayPortRank(rhs)
            if leftRank != rightRank { return leftRank < rightRank }
            return lhs.id < rhs.id
        }
    }

    func portListPriority(for live: LiveHostPort) -> PhysicalPortListPriority {
        if let device = observedDevice(for: live) {
            if let resolution = device.identityResolution,
               resolution.state == .confirmedCurrent ||
                resolution.state == .uniqueCurrentMatch {
                return .identifiedMac
            }
            return .unknownMac
        }
        if live.link?.isConnected == true {
            let cableOnly = (live.link?.activeCable == true
                || live.link?.opticalCable == true)
                && (live.link?.connectionCount ?? 0) == 0
            if cableOnly { return .ownedCable }
            return .usbHubOrPeripheral
        }
        if (live.link?.powerMode ?? 0) > 0 {
            return .ownedPeerOrPower
        }
        return .noDevice
    }

    func readonlyMainPortLabel(forUSBlocation rawLocation: String) -> String? {
        let location = Self.normalizeUSBlocation(rawLocation)
        guard !location.isEmpty else { return nil }
        let matches = observedDevices.filter {
            Self.normalizeUSBlocation($0.locationID) == location
        }
        let keys = Set(matches.compactMap { observedPortKey(for: $0) })
        guard keys.count == 1, let key = keys.first,
              let live = livePorts.first(where: { $0.id == key }) else {
            return nil
        }
        return label(for: live)
    }

    /// A physical port association is trusted only when a current live
    /// controller/PortNumber/RID can be tied to the same calibrated USB
    /// location without ambiguity. Built-in slots and legacy RID-only rows do
    /// not carry a USB location and therefore cannot establish this proof.
    func trustedTimelineAssignment(forUSBlocation rawLocation: String) -> USBPortTimelineAssignment {
        let location = Self.normalizeUSBlocation(rawLocation)
        guard !location.isEmpty else {
            return .unowned(location: nil)
        }
        let locationEntries = calibration.ports.filter {
            Self.normalizeUSBlocation($0.location) == location
        }
        var matchedPorts: [LiveHostPort] = []
        var matchedEntries: [PortCalibrationEntry] = []
        for entry in locationEntries {
            guard let controller = entry.controller,
                  let portNumber = entry.portNumber,
                  let rid = Int(entry.rid) else { continue }
            let matches = livePorts.filter {
                $0.controller == controller
                    && $0.portNumber == portNumber
                    && $0.rid == rid
            }
            if matches.count == 1 {
                matchedPorts.append(matches[0])
                matchedEntries.append(entry)
            }
        }
        let uniquePorts = Dictionary(grouping: matchedPorts, by: \.id)
            .compactMap { $0.value.first }
        let uniqueEntries = Set(matchedEntries.map {
            "\($0.physicalPort)|\($0.controller ?? "")|\($0.portNumber ?? -1)|\($0.rid)"
        })
        guard uniquePorts.count == 1,
              uniqueEntries.count == 1,
              let live = uniquePorts.first else {
            return .unowned(location: location)
        }
        return USBPortTimelineAssignment(
            portKey: live.id,
            portLabel: label(for: live),
            evidence: "controller + PortNumber + RID + USB location 精确校准一致",
            isConfirmed: true)
    }

    private static func normalizeUSBlocation(_ value: String) -> String {
        USBTimelineLocationNormalizer.normalize(value)
            ?? value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    var selectionHintText: String {
        if let live = selectedLivePort {
            return "已选\(label(for: live))，可进入 DFU 或重启"
        }
        return "请先选择物理端口，再执行进入 DFU 或重启"
    }

    func portSwitchFeedbackTitle(for live: LiveHostPort) -> String {
        "操作目标已切换：\(label(for: live))"
    }

    /// Host-model token when the model is identified. Empty / "unknown" is not a model.
    var statusLineHostModelText: String {
        let raw = calibration.hostModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty || raw.caseInsensitiveCompare("unknown") == .orderedSame {
            return ""
        }
        return raw
    }

    var isHostModelIdentified: Bool { !statusLineHostModelText.isEmpty }

    /// Exact verified record: production `builtInLayout = database[host]`
    /// and that record is still the layout actually in use.
    /// Importing a pack, adding a model, applying a layout, or a tool save
    /// must not flip this to true.
    var hasExactVerifiedHostCalibration: Bool {
        if let overlay = calibration.adoptedOverlay {
            if !overlay.isUsableEffectiveRecord {
                return calibration.builtInLayout != nil
            }
            if overlay.source == .inAppCalibration {
                return overlay.sourceHostModel.caseInsensitiveCompare(calibration.hostModel) == .orderedSame
                    && !overlay.layout.partial
            }
            // A pack for the same host whose complete slot mapping equals the
            // verified builtin record is the same exact hit, not "same mold".
            if overlay.sourceHostModel.caseInsensitiveCompare(calibration.hostModel) == .orderedSame,
               overlay.matchesExactBuiltIn(calibration.builtInLayout) {
                return true
            }
            guard calibration.builtInLayout != nil else { return false }
            return overlay.isExactVerifiedHit
        }
        return calibration.builtInLayout != nil
    }

    /// R11.32A A2-3：完整验证命中。绿灯唯一依据是「`partial == false` 的内置
    /// 记录」或「本机完成全部口的精确校准」。`hasExactVerifiedHostCalibration`
    /// 保留既有语义供旧调用点/摘要文案使用，三态灯改由本属性决定。
    var hasCompleteVerifiedHostCalibration: Bool {
        if let overlay = calibration.adoptedOverlay, overlay.isUsableEffectiveRecord {
            if overlay.source == .inAppCalibration {
                return overlay.sourceHostModel.caseInsensitiveCompare(calibration.hostModel)
                    == .orderedSame && !overlay.layout.partial
            }
            if overlay.sourceHostModel.caseInsensitiveCompare(calibration.hostModel)
                == .orderedSame,
               overlay.matchesExactBuiltIn(calibration.builtInLayout) {
                return !overlay.layout.partial
            }
            if overlay.isExactVerifiedHit {
                return !overlay.layout.partial
                    && calibration.builtInLayout?.partial != true
            }
            return false
        }
        guard let layout = calibration.builtInLayout else { return false }
        return !layout.partial
    }

    /// 当前主机命中内置记录，但该记录是部分校准（`partial == true`，如 Mac16,10）。
    var builtInLayoutIsPartial: Bool { calibration.builtInLayout?.partial == true }

    /// 宿主端口拓扑读取不可用（灰灯）：读失败 ≠ 空集合，也绝不冒充校准结论。
    var hostTopologyReadUnavailable: Bool {
        if case .failed = hostPortReadState { return true }
        return false
    }

    /// Same-mold candidate from existing `sharedLayoutCandidates`.
    /// Settings already labels these “共享布局候选（不自动套用）”.
    var hasSameMoldLayoutCandidate: Bool {
        guard isHostModelIdentified else { return false }
        let host = statusLineHostModelText
        return calibration.sharedLayoutCandidates.contains { candidate in
            candidate.models.contains { $0.caseInsensitiveCompare(host) == .orderedSame }
                && candidate.models.contains { calibration.builtInLayouts[$0] != nil }
        }
    }

    /// Owner-confirmed shared physical layout. This is data-driven and never
    /// inferred from CPU generation, model-number similarity, or display name.
    var confirmedSharedHostLayout: (sourceHost: String, layout: BuiltInLayout)? {
        let host = statusLineHostModelText
        guard !host.isEmpty else { return nil }
        for candidate in calibration.sharedLayoutCandidates where candidate.isConfirmed {
            guard candidate.models.contains(where: { $0.caseInsensitiveCompare(host) == .orderedSame }) else {
                continue
            }
            for source in candidate.models where source.caseInsensitiveCompare(host) != .orderedSame {
                if let layout = calibration.builtInLayouts[source] {
                    return (source, layout)
                }
            }
        }
        return nil
    }

    var hasConfirmedSharedHostCalibration: Bool { confirmedSharedHostLayout != nil }

    struct HostLayoutMappingComparison: Equatable {
        var hasLayout: Bool
        var layoutName: String
        var sourceFile: String
        var expected: [String]
        var expectedWithSlots: [String]
        var actual: [String]
        var expectedOnly: [String]
        var actualOnly: [String]
        var conflict: Bool

        var detail: String {
            guard hasLayout else { return "没有可用于当前主机比较的布局记录" }
            let expectedText = expectedWithSlots.isEmpty ? "—" : expectedWithSlots.joined(separator: "、")
            let actualText = actual.isEmpty ? "—" : actual.joined(separator: "、")
            if conflict {
                var parts = ["布局 \(layoutName)（\(sourceFile)）",
                             "预期 \(expectedText)",
                             "实测 \(actualText)"]
                if !expectedOnly.isEmpty { parts.append("仅预期 \(expectedOnly.joined(separator: "、"))") }
                if !actualOnly.isEmpty { parts.append("仅实测 \(actualOnly.joined(separator: "、"))") }
                return parts.joined(separator: "；")
            }
            return "布局 \(layoutName)（\(sourceFile)）；预期 \(expectedText)；实测 \(actualText)"
        }
    }

    /// Explicit comparison used by both the lamp and the detail. Only mapped
    /// data ports participate; MagSafe/charging HPM nodes are not data slots.
    var hostLayoutMappingComparison: HostLayoutMappingComparison {
        let layout: BuiltInLayout?
        if let shared = confirmedSharedHostLayout {
            layout = shared.layout
        } else {
            layout = calibration.builtInLayout
        }
        let mappedPorts = orderedDisplayPorts
        let expectedWithSlots: [String] = layout?.slots.compactMap { slot in
            guard let portNumber = slot.portNumber else { return nil }
            return "\(slot.slot) \(portNumber):\(slot.rid ?? -1)"
        } ?? []
        let expected = layout?.slots.compactMap { slot -> String? in
            guard let portNumber = slot.portNumber else { return nil }
            return "\(portNumber):\(slot.rid ?? -1)"
        } ?? []
        let actual = mappedPorts.map { "\($0.portNumber):\($0.rid)" }
        let expectedSet = Set(expected)
        let actualSet = Set(actual)
        let conflict = !expected.isEmpty
            && mappedPorts.count >= expected.count
            && actualSet != expectedSet
        return HostLayoutMappingComparison(
            hasLayout: layout != nil,
            layoutName: layout?.displayName ?? "—",
            sourceFile: layout?.sourceFile ?? "—",
            expected: expected,
            expectedWithSlots: expectedWithSlots,
            actual: actual,
            expectedOnly: expected.filter { !actualSet.contains($0) },
            actualOnly: actual.filter { !expectedSet.contains($0) },
            conflict: conflict)
    }

    /// Compare the live controller/PortNumber/RID set with a direct or
    /// Owner-confirmed shared layout. Missing ports are not a conflict; a
    /// complete live set with a different mapping is.
    var hostLayoutMappingConflict: Bool { hostLayoutMappingComparison.conflict }
    var hostLayoutMappingConflictDetail: String { hostLayoutMappingComparison.detail }

    enum HostModelCalibrationKind: Equatable {
        case exactVerifiedRecord
        case confirmedSharedLayout
        case sameMoldLayoutReuse
        case unidentified
        case uncalibrated
    }

    /// Host-model calibration kind. Independent of selected port and DUT presence.
    /// Exact verified hit wins over a same-mold candidate for the same host.
    var hostModelCalibrationKind: HostModelCalibrationKind {
        if !isHostModelIdentified { return .unidentified }
        if hasExactVerifiedHostCalibration { return .exactVerifiedRecord }
        if hasConfirmedSharedHostCalibration { return .confirmedSharedLayout }
        if let overlay = calibration.adoptedOverlay, overlay.source != .addedModelOnly {
            // The same host with a non-matching layout is uncalibrated, not
            // "same mold". A different host may reuse only a same-mold layout.
            if overlay.sourceHostModel.caseInsensitiveCompare(calibration.hostModel) == .orderedSame {
                return .uncalibrated
            }
            if calibration.sameMoldPair(overlay.sourceHostModel) {
                return .sameMoldLayoutReuse
            }
            return .uncalibrated
        }
        if hasSameMoldLayoutCandidate { return .sameMoldLayoutReuse }
        return .uncalibrated
    }

    enum HostCalibrationLampState: Equatable {
        case calibrated
        case uncalibrated
        case layoutNeedsReview
        /// R11.32A A2-3：命中内置布局，但该记录是部分校准（`partial: true`）。
        case partialBuiltInLayout
        case noModel
        case unidentified
        /// 宿主或端口拓扑读取不可用（灰灯）。
        case topologyUnavailable

        var text: String {
            switch self {
            case .calibrated: return "已校准"
            case .uncalibrated: return "未校准"
            case .layoutNeedsReview: return "布局待核对"
            case .partialBuiltInLayout: return "已匹配内置布局，部分口待核对"
            case .noModel: return "无模型"
            case .unidentified: return "机型未识别"
            case .topologyUnavailable: return "拓扑读取不可用"
            }
        }

        /// 三态灯：绿灯 / 琥珀灯（orange = 内置 orange 资源）/ 灰灯。
        var color: String {
            switch self {
            case .calibrated: return "green"
            case .uncalibrated, .layoutNeedsReview,
                 .partialBuiltInLayout, .noModel: return "orange"
            case .unidentified, .topologyUnavailable: return "gray"
            }
        }

        /// 三态语义（Wave 2 / UI 自检直接消费，避免再按颜色字符串猜）。
        enum Level: String {
            case green
            case amber
            case gray
        }

        var level: Level {
            switch self {
            case .calibrated: return .green
            case .uncalibrated, .layoutNeedsReview,
                 .partialBuiltInLayout, .noModel: return .amber
            case .unidentified, .topologyUnavailable: return .gray
            }
        }

        var help: String {
            switch self {
            case .calibrated:
                return "当前主机机型精确命中已有的已验证校准记录（完整布局，未跳过任何口）"
            case .uncalibrated:
                return "当前主机机型已知，但没有精确校准记录"
            case .layoutNeedsReview:
                return "当前主机读到的 PortNumber/RID 映射与库中记录冲突，布局待核对；冲突始终优先于绿灯"
            case .partialBuiltInLayout:
                return "已匹配内置布局，但该记录为部分校准（partial）：部分端口待核对，完成本机精确校准前不会亮绿灯"
            case .noModel:
                return "模型库没有当前主机的可用模型；可只读查看端口状态、按向导校准或改备注，不会弹窗拦路"
            case .unidentified:
                return "未读取到当前主机机型（不代表模型库为空）"
            case .topologyUnavailable:
                return "主机端口拓扑读取失败：当前无法核对布局，不会用默认模板冒充校准结论"
            }
        }
    }

    /// Bottom-bar lamp only. It is host-model based, never selected-port based.
    ///
    /// R11.32A A2-3 三态口径（严格按合同）：
    /// - 绿灯：完整验证命中（`partial == false`）且无布局冲突，或本机完成全部口
    ///   精确校准；
    /// - 琥珀灯：`.noModel`（由灰改琥珀）、部分内置布局（`partial: true`）、
    ///   未完成、同模具复用、布局冲突（**冲突始终优先于绿**）；
    /// - 灰灯：宿主或拓扑读取不可用。
    ///
    /// `noModel` 仍与 `unidentified` 区分：已知宿主但没有可用模型 ≠ 机型读取失败。
    var hostCalibrationLampState: HostCalibrationLampState {
        if !isHostModelIdentified { return .unidentified }
        if hostTopologyReadUnavailable { return .topologyUnavailable }
        // 布局冲突永远优先于绿灯，也优先于「部分布局」。
        if hostLayoutMappingConflict { return .layoutNeedsReview }
        if hasCompleteVerifiedHostCalibration { return .calibrated }
        if builtInLayoutIsPartial { return .partialBuiltInLayout }
        switch hostModelCalibrationKind {
        case .exactVerifiedRecord:
            // partial 的内置记录已在上面拦截；走到这里说明叠加布局不完整。
            return .uncalibrated
        case .confirmedSharedLayout, .sameMoldLayoutReuse:
            return .uncalibrated
        case .uncalibrated:
            let hasUsableModel = calibration.builtInLayout != nil
                || (calibration.adoptedOverlay?.isUsableEffectiveRecord ?? false)
                || hasSameMoldLayoutCandidate
            return hasUsableModel ? .uncalibrated : .noModel
        case .unidentified:
            return .unidentified
        }
    }

    var hostCalibrationLampHelp: String {
        if hostCalibrationLampState == .layoutNeedsReview {
            return hostCalibrationLampState.help
        }
        if hostCalibrationLampState == .partialBuiltInLayout {
            return hostCalibrationLampState.help
        }
        if hostCalibrationLampState == .topologyUnavailable {
            return hostCalibrationLampState.help
        }
        if hostModelCalibrationKind == .sameMoldLayoutReuse {
            return "正在使用同模具布局，当前机型未经精确校准"
        }
        if hostModelCalibrationKind == .confirmedSharedLayout {
            return "已有可复用的已确认共享接口布局，但当前主机未做本机精确校准"
        }
        return hostCalibrationLampState.help
    }

    /// Detail-only distinction. Only a direct/in-App exact record lights green.
    var hostCalibrationMatchDetail: String {
        if !isHostModelIdentified { return "机型未识别" }
        if hostTopologyReadUnavailable { return "拓扑读取不可用" }
        if hostLayoutMappingConflict { return "布局待核对" }
        if builtInLayoutIsPartial && !hasCompleteVerifiedHostCalibration {
            return "已匹配内置布局（部分口待核对）"
        }
        switch hostModelCalibrationKind {
        case .exactVerifiedRecord: return "本机型直接匹配"
        case .confirmedSharedLayout: return "共享接口布局（未精确校准）"
        case .sameMoldLayoutReuse: return "同模具布局（未确认）"
        case .uncalibrated: return "未校准"
        case .unidentified: return "机型未识别"
        }
    }

    var hostCalibrationSummaryText: String {
        switch hostModelCalibrationKind {
        case .exactVerifiedRecord:
            return L10n.hostCalibrationStatus("exact", host: statusLineHostModelText)
        case .confirmedSharedLayout:
            return L10n.hostCalibrationStatus("shared", host: statusLineHostModelText)
        case .sameMoldLayoutReuse:
            return L10n.hostCalibrationStatus("reuse", host: statusLineHostModelText)
        case .unidentified:
            return L10n.hostCalibrationStatus("unidentified", host: statusLineHostModelText)
        case .uncalibrated:
            return L10n.hostCalibrationStatus("uncalibrated", host: statusLineHostModelText)
        }
    }

    /// 「去校准…」only for 未校准 / 未精确校准 (including same-mold). Not for exact hits.
    var shouldOfferGoCalibrate: Bool {
        switch hostModelCalibrationKind {
        case .exactVerifiedRecord:
            return false
        case .confirmedSharedLayout, .sameMoldLayoutReuse, .uncalibrated, .unidentified:
            return hostCalibrationLampState != .layoutNeedsReview
        }
    }

    /// Opens the existing Settings → 模型校准 editor. No nag or confirmation.
    var goCalibrateSettingsTab: SettingsTab { .model }

    static let goCalibrateRequiresConfirmation = false

    /// Full-width spaces and bar between Helper status and the host summary.
    static let statusLineSeparator = "　｜　"

    /// Status phrase for a currently observed device. Never uses USB product text or ECID as a model.
    func observedStatusPhrase(for device: ObservedDevice) -> String {
        playbackHeadline(for: device)
    }

    /// Left-row status only: current observation, never "上次 DFU".
    func compactRowStatus(
        for live: LiveHostPort,
        sharedUSB: MainPortUSBProjection? = nil
    ) -> String {
        if let device = observedDevice(for: live) {
            return observedStatusPhrase(for: device)
        }
        // R11.32A3（P1-5）：观察三态统一口径。
        // - 尚未观察 → 「尚未观察」；
        // - 观察失败 → 「观察受阻 · 待确认」，旧 DFU 必须带「上次观测 + 时间」，
        //   绝不冒充当前状态；
        // - 只有实时观察才继续走共享 USB 投影。
        switch observationAvailability {
        case .notStarted, .failed:
            return observationPresentation(for: live).modeFieldText
        case .live:
            break
        }
        if let sharedUSB {
            if sharedUSB.isMacEvidence {
                return "\(L10n.t(sharedUSB.modeText)) · \(L10n.t("型号待确认"))"
            }
            if let name = sharedUSB.displayName, !name.isEmpty {
                return "USB 设备已连接 · \(name)"
            }
            return "USB 设备已连接 · 身份待识别"
        }
        return "未检测到目标 Mac"
    }

    func compactRowTitle(
        for live: LiveHostPort,
        sharedUSB: MainPortUSBProjection? = nil
    ) -> String {
        L10n.portRowTitle(
            label: label(for: live),
            status: compactRowStatus(for: live, sharedUSB: sharedUSB))
    }

    func compactPortIdentity(
        for live: LiveHostPort,
        sharedUSB: MainPortUSBProjection? = nil
    ) -> PortIdentityProjection {
        let current = observedDevice(for: live)
        let portText = L10n.localizedPortName(label(for: live))
        guard let current else {
            let firstLine: String
            let secondLine: String
            if let sharedUSB {
                if sharedUSB.isMacEvidence {
                    firstLine = "\(portText) · \(macHeadline(modeText: sharedUSB.modeText))"
                    secondLine = L10n.t("当前 Mac 身份证据不足")
                } else {
                    let name = sharedUSB.displayName.flatMap {
                        $0.isEmpty ? nil : $0
                    }
                    firstLine = name.map { "\(portText) · USB 设备已连接 · \($0)" }
                        ?? "\(portText) · USB 设备已连接 · 身份待识别"
                    secondLine = "USB 外设，不冒充目标 Mac"
                }
            } else if observationAvailability.isCurrent {
                firstLine = "\(portText) · 未检测到目标 Mac"
                secondLine = live.link?.isConnected == true
                    ? "端口链路有连接；未枚举到目标设备"
                    : "当前没有目标设备"
            } else if observationIsDegraded {
                // A1：失败观测保留「上次观测」语义，既不宣告未连接，也不宣称 DFU 可刷。
                firstLine = "\(portText) · \(observationDegradedText)"
                secondLine = "上次成功观测的端口状态保留；不认定拔出，也不认定可直接刷机"
            } else {
                firstLine = "\(portText) · 当前观察未知"
                secondLine = "当前读取失败或尚未完成；不认定拔出"
            }
            return PortIdentityProjection(
                firstLine: firstLine,
                secondLine: secondLine,
                accessibilityLabel: "\(firstLine)，\(secondLine)")
        }
        let hasMacEvidence = current.identityResolution != nil
            || current.modelIdentifier != nil
            || current.product.localizedCaseInsensitiveContains("mac")
        if !hasMacEvidence {
            let name = current.product.isEmpty ? nil : current.product
            let firstLine = name.map { "\(portText) · USB 设备已连接 · \($0)" }
                ?? "\(portText) · USB 设备已连接 · 身份待识别"
            return PortIdentityProjection(
                firstLine: firstLine,
                secondLine: "USB 外设，不冒充目标 Mac",
                accessibilityLabel: firstLine + "，USB 外设，不冒充目标 Mac")
        }
        let modeText = current.mode.title
        let resolution = current.identityResolution
        if resolution == nil || resolution?.state == .unknown {
            let firstLine = "\(portText) · \(macHeadline(modeText: current.mode.title))"
            let secondLine = "已确认当前枚举为 Mac；A 型号和年份未确定"
            return PortIdentityProjection(
                firstLine: firstLine,
                secondLine: secondLine,
                accessibilityLabel: "\(firstLine)，\(secondLine)")
        }
        let aText: String
        let yearText: String
        switch resolution?.state {
        case .confirmedCurrent, .uniqueCurrentMatch, .candidates:
            if let resolution,
               !resolution.commonANumbers.isEmpty,
               resolution.commonANumbers.count <= 2 {
                aText = resolution.commonANumbers.joined(separator: "/")
            } else if resolution?.candidateANumbers.isEmpty == false {
                aText = "A 型号待确认"
            } else {
                aText = "A 型号未知"
            }
            if let resolution, resolution.commonYears.count == 1 {
                yearText = String(resolution.commonYears[0])
            } else if let resolution, resolution.candidateYears.count > 1 {
                yearText = "年份待确认"
            } else {
                yearText = "年份未知"
            }
        case .conflict:
            aText = "身份冲突"
            yearText = "A/年份未定"
        case .historicalHintOnly:
            aText = "A 型号未知"
            yearText = "年份未知"
        case .unknown, .none:
            aText = "A 型号未知"
            yearText = "年份未知"
        }
        var status = modeText
        if let resolution {
            switch resolution.state {
            case .uniqueCurrentMatch:
                status += " · 唯一匹配"
            case .candidates:
                let count = max(1, resolution.modelIdentifiers.count)
                status += count > 1 ? " · 候选 \(count)" : " · 候选"
            case .conflict:
                status += " · 身份冲突"
            case .historicalHintOnly:
                status = "当前无身份证据"
            case .confirmedCurrent:
                status += " · 确定"
            case .unknown:
                if resolution.state == .unknown, current.mode == .connected {
                    status = "Mac 设备已连接 · 身份未知"
                }
            }
        }
        let marketing = resolution?.records.map(\.marketingName).first
            .map { L10n.t($0) }
        let accessibility = [portText, aText, yearText, status, marketing]
            .compactMap { $0 }
            .joined(separator: "，")
        return PortIdentityProjection(
            firstLine: "\(portText) · \(aText) · \(yearText)",
            secondLine: status,
            accessibilityLabel: accessibility)
    }

    func lastIdentifiedText(for live: LiveHostPort) -> String? {
        guard observedDevice(for: live) == nil else { return nil }
        guard let slot = uniquelyMappedBuiltInSlot(for: live)?.slot else { return nil }
        let fingerprint = PortHistoryStore.fingerprint(hostModel: calibration.hostModel, layout: calibration.builtInLayout)
        guard portHistory.matchesCurrentMapping(hostModel: calibration.hostModel, fingerprint: fingerprint),
              let record = portHistory.record(forSlot: slot), !record.lastMode.isEmpty else {
            return nil
        }
        let f = ConnectionChangeEngine.timeFormatter()
        return "上次识别：\(f.string(from: record.lastSeenAt)) · \(record.lastMode)"
    }

    var selectedHostPortDetail: SelectedHostPortDetail {
        guard let live = selectedLivePort else {
            return SelectedHostPortDetail(
                hasSelection: false,
                controllerText: "—",
                portNumberText: "—",
                ridText: "—",
                slotText: "尚未选择主机物理端口",
                builtInCalibrationText: "尚未选择主机物理端口",
                adoptedCalibrationText: "尚未选择主机物理端口",
                hostModelText: calibration.hostModel.isEmpty ? "未获取主机型号" : calibration.hostModel)
        }
        let slotText: String
        if let adopted = uniquelyMappedAdoptedSlot(for: live) {
            slotText = "\(adopted.displayLabel) · \(adopted.slot)"
        } else if let built = uniquelyMappedBuiltInSlot(for: live) {
            slotText = "\(built.displayLabel) · \(built.slot)"
        } else if let custom = calibrationEntry(for: live) {
            slotText = "\(custom.label) · \(custom.physicalPort)"
        } else {
            slotText = "未匹配槽位"
        }
        let hostModel = calibration.hostModel.isEmpty ? "未获取主机型号" : calibration.hostModel
        return SelectedHostPortDetail(
            hasSelection: true,
            controllerText: live.controller,
            portNumberText: String(live.portNumber),
            ridText: String(live.rid),
            slotText: slotText,
            builtInCalibrationText: builtInSlotSummary,
            adoptedCalibrationText: selectedSourceText,
            hostModelText: hostModel)
    }

    var selectedPortDetail: SelectedPortDetail {
        selectedPortDetail(sharedUSB: nil)
    }

    func selectedPortDetail(sharedUSB: MainPortUSBProjection?) -> SelectedPortDetail {
        guard let live = selectedLivePort else {
            return SelectedPortDetail(
                title: "未选择 · 设备详情",
                hasCurrentDevice: false,
                currentHeadline: "当前未识别到设备",
                ecid: nil, serial: nil, lastIdentified: nil,
                connectionSummary: nil, reconnectText: nil,
                technicalRows: [], recentChanges: [])
        }
        return detail(for: live, sharedUSB: sharedUSB)
    }

    func detail(
        for live: LiveHostPort,
        sharedUSB: MainPortUSBProjection? = nil
    ) -> SelectedPortDetail {
        let name = label(for: live)
        let current = observedDevice(for: live)
        let linkConnected = live.link?.isConnected == true
        let hasCurrent = current != nil || sharedUSB != nil
        // Only current-generation evidence can drive the current identity.
        let headline: String
        if let current {
            headline = playbackHeadline(for: current)
        } else if let sharedUSB {
            if sharedUSB.isMacEvidence {
                headline = macHeadline(modeText: sharedUSB.modeText)
            } else if let name = sharedUSB.displayName, !name.isEmpty {
                headline = "USB 设备已连接 · \(name)"
            } else {
                headline = "USB 设备已连接 · 身份待识别"
            }
        } else if observationAvailability.isCurrent {
            headline = "当前未检测到目标设备"
        } else if observationIsDegraded {
            headline = observationDegradedText
        } else {
            headline = "当前观察未知"
        }
        let last = hasCurrent ? nil : lastIdentifiedText(for: live)
        var rows: [TechnicalDetailRow] = []
        // Identity evidence actually read from IOUSB and fixed data sources.
        if let current {
            rows.append(contentsOf: identityDetailRows(for: current))
            if !current.locationID.isEmpty {
                rows.append(TechnicalDetailRow(group: "连接路径", name: "USB location", value: current.locationID))
            }
            if let hub = current.hubName, !hub.isEmpty {
                rows.append(TechnicalDetailRow(group: "连接路径", name: "Hub 名称", value: hub))
            }
            if let path = current.topologyPath, !path.isEmpty {
                rows.append(TechnicalDetailRow(group: "连接路径", name: "拓扑路径", value: path))
            }
            if !current.product.isEmpty {
                rows.append(TechnicalDetailRow(group: "连接路径", name: "读取的 USB 产品名", value: current.product))
            }
        }
        if let sharedUSB, current == nil {
            rows.append(TechnicalDetailRow(
                group: "USB 外设",
                name: "当前外设",
                value: sharedUSB.displayName ?? "身份待识别"))
            rows.append(TechnicalDetailRow(
                group: "USB 外设",
                name: "归属证据",
                value: sharedUSB.evidence))
        }
        // Controller/port facts come from the same AppleHPM read as the port row.
        rows.append(TechnicalDetailRow(group: "连接路径", name: "端口控制器", value: live.controller))
        rows.append(TechnicalDetailRow(group: "连接路径", name: "控制器端口",
                                       value: "PortNumber \(live.portNumber) · RID \(live.rid)"))
        if let link = live.link {
            if let location = link.portLocation {
                rows.append(TechnicalDetailRow(
                    group: "连接路径",
                    name: "端口位置",
                    value: location))
            }
            if link.parentPortNumber != nil || link.parentPortTypeDescription != nil {
                let number = link.parentPortNumber.map(String.init) ?? "未知"
                let type = link.parentPortTypeDescription ?? "未知"
                rows.append(TechnicalDetailRow(
                    group: "连接路径",
                    name: "父端口证据",
                    value: "Port \(number) · \(type)"))
            }
            let protocolParts = link.transportsProvisioned.isEmpty
                ? link.transportsActive : link.transportsProvisioned
            if !protocolParts.isEmpty {
                rows.append(TechnicalDetailRow(
                    group: "当前链路", name: "当前协议",
                    value: protocolParts.joined(separator: "、") + "（已配置传输，观察）"))
            }
            rows.append(TechnicalDetailRow(
                group: "当前链路",
                name: "传输支持",
                value: listStateText(link.transportsSupportedState)))
            rows.append(TechnicalDetailRow(
                group: "当前链路",
                name: "传输配置",
                value: listStateText(link.transportsProvisionedState)))
            rows.append(TechnicalDetailRow(
                group: "当前链路",
                name: "传输活动",
                value: listStateText(link.transportsActiveState)))
            for transport in link.activeTransportDetails {
                rows.append(TechnicalDetailRow(
                    group: "当前链路",
                    name: "活动传输 · \(transport.name)",
                    value: activeTransportText(transport)))
            }
            if let speed = negotiatedSpeedText(device: current, link: link) {
                rows.append(TechnicalDetailRow(group: "当前链路", name: "协商速率", value: speed))
            }
            if let superSpeed = link.superSpeedActive {
                rows.append(TechnicalDetailRow(group: "当前链路", name: "USB 超速活动",
                                               value: L10n.yesNo(superSpeed)))
            }
            if let cable = link.cableIdentityText {
                rows.append(TechnicalDetailRow(group: "线材与能力", name: "线材标识", value: cable))
            }
            if !link.transportsSupported.isEmpty {
                rows.append(TechnicalDetailRow(
                    group: "线材与能力", name: "线材/端口能力",
                    value: link.transportsSupported.joined(separator: "、") + "（能力，不代表当前速率）"))
            }
            if let capability = capabilitySpeedText(link.cableSpeed) {
                rows.append(TechnicalDetailRow(group: "线材与能力", name: "线材速率能力", value: capability))
            }
            if let active = link.connectionActive {
                rows.append(TechnicalDetailRow(group: "端口控制器", name: "控制器连接状态",
                                               value: active ? "已连接" : "未连接"))
            }
            if let count = link.connectionCount {
                rows.append(TechnicalDetailRow(group: "端口控制器", name: "连接计数", value: String(count)))
            }
            if let type = link.connectType {
                rows.append(TechnicalDetailRow(group: "端口控制器", name: "连接类型（读取值）", value: String(type)))
            }
            if let count = link.overcurrentCount {
                rows.append(TechnicalDetailRow(
                    group: "端口控制器",
                    name: "HPM 过流计数",
                    value: String(count)))
            }
            appendListStateRow(
                to: &rows,
                group: "端口控制器",
                name: "未授权传输",
                state: link.transportsUnauthorized)
            if let required = link.authorizationRequired {
                rows.append(TechnicalDetailRow(
                    group: "端口控制器",
                    name: "授权要求",
                    value: required ? "是" : "否"))
            }
            if let status = link.userAuthorizationStatusDescription {
                rows.append(TechnicalDetailRow(
                    group: "端口控制器",
                    name: "用户授权状态",
                    value: status))
            }
            appendListStateRow(
                to: &rows,
                group: "端口控制器",
                name: "支持功能",
                state: link.featuresSupported)
            appendListStateRow(
                to: &rows,
                group: "端口控制器",
                name: "启用功能",
                state: link.featuresEnabled)
        }
        if let sharedUSB {
            rows.append(TechnicalDetailRow(
                group: "供电与 PD",
                name: "PD 合约",
                value: powerContractText(sharedUSB.powerAttribution)))
        }
        let connectionSummary: String?
        if let location = current?.locationID, !location.isEmpty {
            connectionSummary = L10n.connectionSummary(location: location)
        } else if let sharedUSB {
            connectionSummary = sharedUSB.evidence
        } else if linkConnected && hasCurrent {
            connectionSummary = "端口控制器已确认连接；当前目标身份待读取"
        } else if linkConnected {
            connectionSummary = "端口控制器连接状态存在；当前未检测到目标设备"
        } else {
            connectionSummary = nil
        }
        let reconnectText = connectionEventsForPort(live.id).compactMap { event -> String? in
            guard event.reconnectSeconds != nil else { return nil }
            return event.fact
        }.first
        // Hub / link speed / cable / board are omitted unless already confirmed. Do not infer 直连.
        return SelectedPortDetail(
            title: "\(L10n.localizedPortName(name)) · 设备详情",
            hasCurrentDevice: hasCurrent,
            currentHeadline: headline,
            ecid: hasCurrent ? current?.ecid : nil,
            serial: hasCurrent ? current.flatMap { DeviceDisplayIdentity.displaySerial(from: $0) } : nil,
            lastIdentified: last,
            connectionSummary: connectionSummary,
            reconnectText: reconnectText,
            technicalRows: rows,
            recentChanges: connectionEventsForPort(live.id))
    }

    /// One presentation-only source for current-device copy shared by the
    /// compact port rows, detail pane, accessibility text and copy summary.
    /// It does not add or change any identity evidence.
    private func playbackHeadline(for device: ObservedDevice) -> String {
        let isMac = device.identityResolution != nil
            || device.modelIdentifier != nil
            || device.product.localizedCaseInsensitiveContains("mac")
        guard isMac else {
            return device.product.isEmpty
                ? "USB 设备已连接 · 身份待识别"
                : "USB 设备已连接 · \(device.product)"
        }
        if device.identityResolution == nil
            || device.identityResolution?.state == .unknown {
            return macHeadline(modeText: device.mode.title)
        }
        return DeviceDisplayIdentity.currentHeadline(
            mode: device.mode,
            resolution: device.identityResolution)
    }

    private func macHeadline(modeText: String) -> String {
        "Mac \(L10n.t(modeText)) · \(L10n.t("型号待确认"))"
    }

    private func listStateText(_ state: HostPortListReadState) -> String {
        switch state {
        case .notProvided:
            return "系统未提供"
        case .provided(let values):
            return values.isEmpty ? "无（空列表）" : values.joined(separator: "、")
        }
    }

    private func appendListStateRow(
        to rows: inout [TechnicalDetailRow],
        group: String,
        name: String,
        state: HostPortListReadState
    ) {
        rows.append(TechnicalDetailRow(
            group: group,
            name: name,
            value: listStateText(state)))
    }

    private func activeTransportText(
        _ transport: HostPortActiveTransport
    ) -> String {
        var parts: [String] = []
        if let rate = transport.dataRateDescription ?? transport.linkRateDescription {
            parts.append(rate)
        }
        if let signaling = transport.superspeedSignalingDescription {
            parts.append("信号 \(signaling)")
        }
        if let role = transport.dataRoleDescription {
            parts.append("数据角色 \(role)")
        }
        if let tunneled = transport.tunneled {
            parts.append("Tunneled \(tunneled ? "是" : "否")")
        }
        if let trm = transport.trmStateDescription {
            parts.append("TRM \(trm)")
        }
        return parts.isEmpty ? "系统未提供附加工程字段" : parts.joined(separator: " · ")
    }

    private func powerContractText(
        _ attribution: PanoramaPowerAttributionResult
    ) -> String {
        switch attribution {
        case .unique(let contract):
            let source = contract.sourceName ?? "USB-PD"
            let voltage = contract.voltageMillivolts.map {
                String(format: "%.3f V", Double($0) / 1_000)
            } ?? "电压未知"
            let current = contract.maxCurrentMilliamps.map {
                String(format: "%.3f A", Double($0) / 1_000)
            } ?? "最大电流未知"
            let power = contract.maxPowerMilliwatts.map {
                String(format: "%.3f W", Double($0) / 1_000)
            } ?? "最大功率未知"
            let limit = contract.isContractLimitOnly
                ? "（合约最大功率上限，非实时功耗）"
                : ""
            return "\(source) · \(voltage) · \(current) · \(power)\(limit)"
        case .conflicting:
            return "归属未证实：存在多个 USB-C 合约"
        case .notUSBCOwned:
            return "仅检测到非 USB-C 供电记录；未挂接"
        case .notProvided:
            return "系统未提供"
        }
    }

    private func identityDetailRows(
        for device: ObservedDevice
    ) -> [TechnicalDetailRow] {
        guard let resolved = device.identityResolution else {
            return [
                TechnicalDetailRow(group: "设备身份", name: "识别状态", value: "未知"),
                TechnicalDetailRow(group: "设备身份", name: "A 型号", value: "未读取"),
                TechnicalDetailRow(group: "设备身份", name: "年份", value: "未读取"),
                TechnicalDetailRow(group: "设备身份", name: "机型标识符", value: "未读取"),
                TechnicalDetailRow(group: "设备身份", name: "ECID", value: device.ecid ?? "未读取"),
                TechnicalDetailRow(
                    group: "设备身份", name: "CPID",
                    value: device.chipID.map { String(format: "0x%04X", $0) } ?? "未读取"),
                TechnicalDetailRow(
                    group: "设备身份", name: "BDID",
                    value: device.boardID.map { String(format: "0x%02X", $0) } ?? "未读取"),
            ]
        }
        let marketingNames: [String]
        if resolved.modelIdentifiers.count == 1,
           let identifier = resolved.modelIdentifiers.first {
            let preferred = TargetModelCatalog.displayName(for: identifier)
            marketingNames = preferred.caseInsensitiveCompare(identifier) == .orderedSame
                ? Array(Set(resolved.records.map(\.marketingName))).sorted()
                : [preferred]
        } else {
            marketingNames = Array(Set(resolved.records.map(\.marketingName))).sorted()
        }
        let category: String
        switch resolved.commonCategory {
        case .notebook: category = "笔记本"
        case .desktop: category = "台式机"
        case .unknown, .none: category = resolved.records.isEmpty ? "未读取" : "待确认"
        }
        let aValue: String
        if !resolved.commonANumbers.isEmpty {
            aValue = resolved.commonANumbers.joined(separator: " / ")
        } else if !resolved.candidateANumbers.isEmpty {
            aValue = "待确认：" + resolved.candidateANumbers.joined(separator: " / ")
        } else {
            aValue = "未读取"
        }
        let yearValue: String
        if resolved.commonYears.count == 1 {
            yearValue = String(resolved.commonYears[0])
        } else if !resolved.candidateYears.isEmpty {
            yearValue = "待确认：" + resolved.candidateYears.map(String.init).joined(separator: " / ")
        } else {
            yearValue = "未读取"
        }
        let bridge = resolved.hardwareRecords.first {
            $0.classification.caseInsensitiveCompare("T2") == .orderedSame
        }
        let bridgeText: String
        if let productType = device.productType,
           productType.lowercased().hasPrefix("ibridge") {
            bridgeText = "\(productType)（当前读取）"
        } else if let bridge {
            bridgeText = "\(bridge.productType)（固定资料匹配）"
        } else if resolved.records.isEmpty {
            bridgeText = "未读取"
        } else if resolved.commonCategory == .desktop &&
                    resolved.records.allSatisfy({ $0.architecture == "apple_silicon" }) {
            bridgeText = "不适用（Apple Silicon 资料）"
        } else {
            bridgeText = "未读取"
        }
        let t2Text: String
        if bridge != nil {
            t2Text = "是（固定资料匹配）"
        } else if !resolved.records.isEmpty &&
                    resolved.records.allSatisfy({ $0.architecture == "apple_silicon" }) {
            t2Text = "否（机型资料）"
        } else if !resolved.records.isEmpty &&
                    resolved.records.allSatisfy({ $0.architecture == "intel" }) {
            t2Text = "未读取 T2 证据"
        } else {
            t2Text = "待确认"
        }
        let stateText = identityStateText(resolved.state)
        var rows: [TechnicalDetailRow] = [
            TechnicalDetailRow(group: "设备身份", name: "识别状态", value: stateText),
            TechnicalDetailRow(
                group: "设备身份", name: "机型",
                value: marketingNames.isEmpty ? "未读取" : marketingNames.joined(separator: " / ")),
            TechnicalDetailRow(group: "设备身份", name: "设备类别", value: category),
            TechnicalDetailRow(
                group: "设备身份", name: "系列",
                value: resolved.commonSeries ?? (resolved.records.isEmpty ? "未读取" : "待确认")),
            TechnicalDetailRow(
                group: "设备身份", name: "尺寸",
                value: resolved.commonSizeLabel ?? (resolved.commonCategory == .desktop ? "—" : "资料未收录")),
            TechnicalDetailRow(
                group: "设备身份", name: "芯片/SoC",
                value: resolved.commonChip ?? (resolved.records.isEmpty ? "未读取" : "待确认")),
            TechnicalDetailRow(group: "设备身份", name: "A 型号", value: aValue),
            TechnicalDetailRow(group: "设备身份", name: "年份", value: yearValue),
            TechnicalDetailRow(
                group: "设备身份", name: "机型标识符",
                value: resolved.modelIdentifiers.isEmpty
                    ? "未读取" : resolved.modelIdentifiers.joined(separator: " / ")),
            TechnicalDetailRow(group: "设备身份", name: "iBridge", value: bridgeText),
            TechnicalDetailRow(group: "设备身份", name: "T2", value: t2Text),
            TechnicalDetailRow(group: "设备身份", name: "ECID", value: device.ecid ?? "未读取"),
            TechnicalDetailRow(
                group: "设备身份", name: "CPID",
                value: device.chipID.map { String(format: "0x%04X", $0) } ?? "未读取"),
            TechnicalDetailRow(
                group: "设备身份", name: "BDID",
                value: device.boardID.map { String(format: "0x%02X", $0) } ?? "未读取"),
            TechnicalDetailRow(
                group: "设备身份", name: "HardwareCode",
                value: device.hardwareCode ?? "未读取"),
            TechnicalDetailRow(
                group: "身份观察", name: "观察代际",
                value: "\(device.connectionGeneration) · \(device.observationID)"),
        ]
        for (index, source) in resolved.sourceSummary.enumerated() {
            rows.append(TechnicalDetailRow(
                group: "识别来源",
                name: "来源 \(index + 1)",
                value: source))
        }
        if !resolved.conflictFields.isEmpty {
            rows.append(TechnicalDetailRow(
                group: "身份冲突",
                name: "冲突字段",
                value: resolved.conflictFields.joined(separator: " / ")))
        }
        if let hint = resolved.historicalHint {
            let formatter = ISO8601DateFormatter()
            rows.append(TechnicalDetailRow(
                group: "历史提示",
                name: "同 ECID 旧记录",
                value: "\(hint.modelIdentifier) · \(formatter.string(from: hint.capturedAt)) · 不参与当前确认"))
        }
        return rows
    }

    private func identityStateText(_ state: MacIdentityState) -> String {
        switch state {
        case .confirmedCurrent: return "确定（当前明确字段）"
        case .uniqueCurrentMatch: return "唯一匹配"
        case .candidates: return "候选"
        case .conflict: return "冲突"
        case .unknown: return "未知"
        case .historicalHintOnly: return "仅历史提示"
        }
    }

    private func negotiatedSpeedText(device: ObservedDevice?, link: HostPortLink) -> String? {
        if let bps = device?.linkSpeedBps, bps > 0 { return speedText(bps) }
        for value in [link.dataRateDescription, link.linkRateDescription,
                      link.superspeedSignaling, link.cableSpeed] {
            guard let value, !value.isEmpty, !isCapabilityText(value) else { continue }
            return value
        }
        return nil
    }

    private func capabilitySpeedText(_ value: String?) -> String? {
        guard let value, !value.isEmpty, isCapabilityText(value) else { return nil }
        return value + "（能力上限，非当前速率）"
    }

    private func isCapabilityText(_ value: String) -> Bool {
        let text = value.lowercased()
        return text.contains("up to") || text.contains("最高") || text.contains("capab")
    }

    private func speedText(_ bps: Int) -> String {
        if bps >= 1_000_000_000 { return "\(bps / 1_000_000_000) Gb/s" }
        if bps >= 1_000_000 { return "\(bps / 1_000_000) Mb/s" }
        return "\(bps) bps"
    }

    var connectionEventsForSelectedPort: [ConnectionChangeEvent] {
        guard let key = selectedLivePort?.id else { return [] }
        return connectionEventsForPort(key)
    }

    func connectionEventsForPort(_ key: String) -> [ConnectionChangeEvent] {
        connectionEngine.eventsForPort(key, limit: 3)
    }

    func copySummaryText(sharedUSB: MainPortUSBProjection? = nil) -> String {
        let detail = selectedPortDetail(sharedUSB: sharedUSB)
        var lines: [String] = []
        lines.append(detail.title)
        if detail.hasCurrentDevice {
            lines.append("当前观察：\(detail.currentHeadline)")
            if let ecid = detail.ecid, !ecid.isEmpty { lines.append("当前 ECID：\(ecid)") }
            if let serial = detail.serial, !serial.isEmpty { lines.append("当前序列号：\(serial)") }
            if let summary = detail.connectionSummary, !summary.isEmpty {
                lines.append(summary)
            }
            if let reconnect = detail.reconnectText, !reconnect.isEmpty {
                lines.append("重连：\(reconnect)")
            }
        } else {
            lines.append("当前观察：当前未识别到设备")
            if let last = detail.lastIdentified {
                lines.append("上次记录：\(last)（不是当前设备）")
            }
        }
        let formatter = ConnectionChangeEngine.timeFormatter()
        if detail.recentChanges.isEmpty {
            lines.append("最近连接变化：本次打开后暂无连接变化")
        } else {
            lines.append("最近连接变化：")
            for event in detail.recentChanges {
                lines.append("  \(event.displayLine(formatter: formatter))")
            }
        }
        return lines.joined(separator: "\n")
    }
}

enum ObservedDeviceReadResult: Equatable {
    case failed(String)
    case success([ObservedDevice])
}

enum DeviceObservationAvailability: Equatable {
    case notStarted
    case live
    case failed(String)

    var isCurrent: Bool {
        if case .live = self { return true }
        return false
    }
}

// MARK: - R11.32A A2-1：独立端口发现展示数据源（只读，不参与控制解析）

/// 端口发现列表的一行。它是**纯展示投影**：
/// - 平铺「运行期可读到的物理口 + 内置布局槽位 + 校准行」，未知机型也开箱可见；
/// - 显式标注三种绑定来源（`syntheticDefault` / `builtInVerified` /
///   `userPersisted`）与「仅发现（未绑定）」；
/// - `controlEligible` 只是把既有控制入口门禁的结论投影出来供 UI 显示，
///   **本类型不承担任何控制决策**：控制仍在 `DeviceControlModel` 控制入口执行。
struct HostPhysicalPortDiscoveryEntry: Identifiable, Hashable {
    enum Availability: String, Hashable {
        /// 当前运行期读取到的物理口。
        case live
        /// 校准行存在，但当前没有对应的运行期端口。
        case calibrationOnly
        /// 只在内置布局里出现、尚未被运行期端口或校准行覆盖。
        case builtInOnly

        var displayText: String {
            switch self {
            case .live: return "运行期可读"
            case .calibrationOnly: return "校准行（当前无运行期端口）"
            case .builtInOnly: return "内置布局槽位（待核对）"
            }
        }
    }

    let id: String
    let label: String
    let physicalPort: String?
    let zone: PortZone
    let side: String
    let order: Int
    let usbLocation: String?
    /// 运行期 IORegistry controller ID（本次开机有效，绝不持久化）。
    let controller: String?
    let portNumber: Int?
    let rid: Int?
    /// 是否有可用 RID。无 RID 的原生 IOPort 只能看状态，绝不可作控制目标。
    let isAddressable: Bool
    let isEnabled: Bool
    let isLive: Bool
    let availability: Availability
    let linkConnected: Bool?
    let busCapability: PortBusCapability
    let stableSlotID: String
    let rootFingerprint: CalibrationRootFingerprint?
    /// 唯一绑定来源；`nil` = 仅发现（没有任何校准绑定）。
    let origin: PortBindingOrigin?
    /// 覆盖该物理口的全部绑定来源（可能同时有内置行与用户行）。
    let allOrigins: [PortBindingOrigin]
    /// 控制入口门禁结论投影（映射 + 启用 + 唯一目标），仅用于展示。
    let controlEligible: Bool
    let controlBlockReason: String?
    /// 同 PortNumber 跨 controller 时的区分说明（附控制器/根，绝不混为同一口）。
    let controllerDistinction: String?

    var originText: String { origin?.displayText ?? "仅发现（未绑定）" }

    var statusText: String {
        if let linkConnected {
            return linkConnected ? "已连接" : "未连接"
        }
        return "状态未知"
    }

    var sourceSummaryText: String {
        var parts = [availability.displayText]
        let originTexts = allOrigins.map(\.displayText)
        if originTexts.isEmpty {
            parts.append("仅发现")
        } else {
            parts.append(originTexts.joined(separator: " + "))
        }
        if !isAddressable { parts.append("无 RID，仅展示") }
        if !isEnabled { parts.append("已停用") }
        return parts.joined(separator: " · ")
    }
}

/// R11.32A2 补充（修补 1）：英雄卡徽章 / 氛围光晕 / 状态字段的唯一映射。
///
/// `isDFUClass` 只是「可探测 DFU 的候选」（M4 Debug USB 0x1881 也为 true），
/// **绝不能**当作已进入 DFU。唯一真源是 `ObservedDevice.mode`；Debug USB 在
/// `mode == .connected` 时只显示「已连接 · Debug USB」，不点亮 DFU 橙灯。
enum ObservedModeDisplay: Equatable {
    case disconnected
    case dfu
    case portDFU
    case recovery
    case connected
    case connectedDebugUSB
    case unknown

    static func resolve(_ observed: ObservedDevice?) -> ObservedModeDisplay {
        guard let observed else { return .disconnected }
        switch observed.mode {
        case .dfu:
            return observed.dfuKind == .portDFU ? .portDFU : .dfu
        case .recovery:
            return .recovery
        case .connected:
            return observed.dfuKind == .debugUSB ? .connectedDebugUSB : .connected
        case .unknown:
            return .unknown
        }
    }

    var badgeText: String {
        switch self {
        case .disconnected: return L10n.t("未连接")
        case .dfu: return L10n.t("DFU 模式")
        case .portDFU: return L10n.t("Port DFU")
        case .recovery: return L10n.t("恢复模式")
        case .connected: return L10n.t("已连接")
        case .connectedDebugUSB: return L10n.t("已连接 · Debug USB")
        case .unknown: return L10n.t("未知模式")
        }
    }

    /// 只有真正进入 DFU 的状态才允许使用 DFU 橙色。
    var isDFUTone: Bool { self == .dfu || self == .portDFU }
    var isRecoveryTone: Bool { self == .recovery }
    var isConnectedTone: Bool {
        self == .connected || self == .connectedDebugUSB
    }

    /// 身份区「模式」字段与徽章共用同一映射。
    var modeFieldText: String {
        switch self {
        case .disconnected: return L10n.t("未连接")
        case .dfu, .portDFU: return L10n.t("DFU")
        case .recovery: return L10n.t("恢复模式")
        case .connected, .connectedDebugUSB: return L10n.t("已连接")
        case .unknown: return L10n.t("未知模式")
        }
    }
}

// MARK: - R11.32A3（P1-5）：观察三态统一展示

/// 观察三态（尚未观察 / 实时 / 观察受阻）的唯一 UI 投影。
///
/// 英雄卡徽章、身份卡「模式」字段与左栏 pill **必须共用本类型**，消除同屏
/// 撕裂：
/// - `.notStarted` → 「尚未观察」，绝不说成「未连接」；
/// - `.live` → 既有 `ObservedModeDisplay` 单一真源；
/// - `.failed` → 「观察受阻 · 待确认」；旧 DFU 只能以
///   「上次观测 HH:mm:ss · DFU」的历史口径展示，绝不被当成当前状态，
///   也绝不据此启用任何设备控制（控制门禁仍在 `DeviceControlModel`）。
struct DeviceObservationPresentation: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case notStarted
        case live(ObservedModeDisplay)
        case failed(retainedMode: ObservedModeDisplay?, retainedAt: Date?)
    }

    let phase: Phase
    let failureReason: String?

    /// 合同文案（测试直接断言同一常量，避免字符串两处漂移）。
    static let notStartedText = "尚未观察"
    static let failedText = "观察受阻 · 待确认"
    static let lastObservedPrefix = "上次观测"

    static func make(
        availability: DeviceObservationAvailability,
        observed: ObservedDevice?,
        retained: ObservedDeviceCard?
    ) -> DeviceObservationPresentation {
        switch availability {
        case .notStarted:
            // 尚未观察时绝不复用上一次运行留下的卡片。
            return DeviceObservationPresentation(
                phase: .notStarted,
                failureReason: nil)
        case .live:
            return DeviceObservationPresentation(
                phase: .live(ObservedModeDisplay.resolve(observed)),
                failureReason: nil)
        case .failed(let reason):
            return DeviceObservationPresentation(
                phase: .failed(
                    retainedMode: retained.map {
                        ObservedModeDisplay.resolve($0.device)
                    },
                    retainedAt: retained?.lastSeen),
                failureReason: reason)
        }
    }

    /// 只有 `.live` 才是当前观察；失败/尚未开始一律不得启用设备控制。
    var isLive: Bool {
        if case .live = phase { return true }
        return false
    }

    /// 当前实时模式（仅 `.live`）；失败时的旧值另见 `retainedMode`。
    var currentMode: ObservedModeDisplay? {
        if case .live(let mode) = phase { return mode }
        return nil
    }

    var retainedMode: ObservedModeDisplay? {
        if case .failed(let mode, _) = phase { return mode }
        return nil
    }

    var retainedAt: Date? {
        if case .failed(_, let at) = phase { return at }
        return nil
    }

    /// 英雄卡徽章文案（三态共用）。
    var badgeText: String {
        switch phase {
        case .notStarted:
            return L10n.t(Self.notStartedText)
        case .live(let mode):
            return mode.badgeText
        case .failed:
            return L10n.t(Self.failedText)
        }
    }

    /// 身份卡「模式」字段；失败时把旧值明确标成「上次观测 + 时间」。
    var modeFieldText: String {
        switch phase {
        case .notStarted:
            return L10n.t(Self.notStartedText)
        case .live(let mode):
            return mode.modeFieldText
        case .failed(let retained, let at):
            guard let retained, let at else {
                return L10n.t(Self.failedText)
            }
            return L10n.t(Self.lastObservedPrefix)
                + " " + Self.clockText(at)
                + " · " + retained.modeFieldText
        }
    }

    /// 左栏 pill 文案；nil 表示该口没有需要展示的设备状态。
    var railPillText: String? {
        switch phase {
        case .notStarted:
            return L10n.t(Self.notStartedText)
        case .live(let mode):
            switch mode {
            case .disconnected:
                return nil
            case .dfu, .portDFU:
                return "DFU · " + L10n.t("就绪")
            case .recovery:
                return L10n.t("恢复模式") + " · " + L10n.t("就绪")
            case .connected, .connectedDebugUSB:
                return L10n.t("已连接")
            case .unknown:
                return L10n.t("模式未知")
            }
        case .failed(let retained, let at):
            guard let retained, let at else {
                return L10n.t(Self.failedText)
            }
            return L10n.t(Self.lastObservedPrefix)
                + " " + Self.clockText(at)
                + " · " + retained.modeFieldText
        }
    }

    /// tooltip：失败时保留原因与「不是当前状态」的明确边界。
    var helpText: String {
        switch phase {
        case .notStarted:
            return L10n.t(Self.notStartedText)
                + " · " + L10n.t("尚未完成首次设备观察；不会启用设备控制。")
        case .live(let mode):
            return mode.badgeText
        case .failed(let retained, let at):
            var text = L10n.t(Self.failedText)
            if let reason = failureReason, !reason.isEmpty {
                text += " · " + reason
            }
            if let retained, let at {
                text += " · " + L10n.t(Self.lastObservedPrefix)
                    + " " + Self.clockText(at)
                    + " · " + retained.modeFieldText
                    + "（" + L10n.t("仅作历史，不是当前状态") + "）"
            }
            text += " · " + L10n.t("不认定拔出，也不认定可直接刷机。")
            return text
        }
    }

    /// 供 View 选择颜色：失败态用告警橙，不得再用 DFU 橙冒充实时 DFU。
    var isDegraded: Bool {
        if case .failed = phase { return true }
        return false
    }

    /// 统一时间口径（与连接变化日志一致）。
    static func clockText(_ date: Date) -> String {
        ConnectionChangeEngine.timeFormatter().string(from: date)
    }
}

extension DeviceControlModel {
    /// 当前端口的观察三态投影：徽章 / 身份「模式」/ 左栏 pill 共用同一份。
    func observationPresentation(
        for live: LiveHostPort
    ) -> DeviceObservationPresentation {
        DeviceObservationPresentation.make(
            availability: observationAvailability,
            observed: observedDevice(for: live),
            retained: retainedObservedDeviceCard(for: live))
    }
}

/// 发现列表快照。`entries` 已按物理顺序稳定排序，不随在线状态跳跃。
struct HostPhysicalPortDiscoverySnapshot: Equatable {
    let hostModel: String
    let isHostModelIdentified: Bool
    /// 宿主是否有可用的生效布局（内置记录 / 已在本机校准 / 已导入套用）。
    /// `false` = 机型未在内置库：同样只读平铺展示，不弹窗拦路。
    let hasUsableHostLayout: Bool
    let portReadUnavailable: Bool
    let entries: [HostPhysicalPortDiscoveryEntry]
    let syntheticDefaultCount: Int
    let builtInVerifiedCount: Int
    let userPersistedCount: Int
    let unboundCount: Int
    let disabledCount: Int
    let nonAddressableCount: Int
    let controlEligibleCount: Int
    let note: String?

    var hasLiveEntries: Bool { entries.contains { $0.isLive } }
}

extension DeviceControlModel {
    /// 端口发现数据源：平铺全部可读内置物理口与校准行，未知机型同样可用。
    /// 该属性只读、无副作用，绝不修改校准、绝不发送任何设备指令。
    var hostPortDiscovery: HostPhysicalPortDiscoverySnapshot {
        let zoneRank: [PortZone: Int] = [
            .left: 0, .right: 1, .front: 2, .back: 3, .top: 4, .custom: 5,
        ]
        // R11.32A2（Fix 5.1）：防御性二次过滤，显式非 USB-C 链路不进入发现列表。
        let displayableLivePorts = livePorts.filter {
            HostPortDataPortFilter.isDisplayableUSBDataPort($0)
        }
        let portNumberCounts = Dictionary(
            grouping: displayableLivePorts, by: \.portNumber).mapValues(\.count)
        var entries: [HostPhysicalPortDiscoveryEntry] = []
        var consumedRowIDs = Set<UUID>()
        var consumedBuiltInSlots = Set<String>()

        for live in displayableLivePorts {
            let builtInSlot = uniquelyMappedBuiltInSlot(for: live)
                ?? calibration.builtInSlot(for: live)
            let adoptedSlot = uniquelyMappedAdoptedSlot(for: live)
            let rawMatchedRow = discoveryCalibrationRow(for: live)
            // R11.32A2（Fix 5.3）：内置槽位已命中时，旧 `.syntheticDefault`
            // 模板行不得再并入 allOrigins，消除「仅发现（未绑定）· 内置已验证
            // + 合成默认行」的矛盾文案。该行仍标记为已消费，避免重复展示。
            let matchedRow: PortCalibrationEntry?
            if let rawMatchedRow {
                consumedRowIDs.insert(rawMatchedRow.id)
                if builtInSlot != nil,
                   calibration.bindingOrigin(for: rawMatchedRow)
                    == .syntheticDefault {
                    matchedRow = nil
                } else {
                    matchedRow = rawMatchedRow
                }
            } else {
                matchedRow = nil
            }
            if let builtInSlot { consumedBuiltInSlots.insert(builtInSlot.slot) }

            var origins: [PortBindingOrigin] = []
            if builtInSlot != nil || adoptedSlot != nil {
                let isBuiltInEvidence = calibration.builtInSlot(for: live) != nil
                origins.append(isBuiltInEvidence ? .builtInVerified : .userPersisted)
            }
            if let matchedRow {
                let origin = calibration.bindingOrigin(for: matchedRow)
                if !origins.contains(origin) { origins.append(origin) }
            }
            let primaryOrigin = origins.count == 1 ? origins[0] : nil

            let zone: PortZone
            let order: Int
            let usbLocation: String?
            let labelText: String
            let physicalPort: String?
            let stableSlotID: String
            let rootFingerprint: CalibrationRootFingerprint?
            let busCapability: PortBusCapability
            if let matchedRow {
                zone = matchedRow.resolvedZone
                order = matchedRow.order ?? 0
                usbLocation = matchedRow.location.isEmpty
                    ? Self.discoveryNormalizedLocation(live.link?.portLocation)
                    : UnassignedDFULocationBinding.normalizedLocation(matchedRow.location)
                labelText = matchedRow.label
                physicalPort = matchedRow.physicalPort
                stableSlotID = matchedRow.resolvedStableSlotID
                rootFingerprint = matchedRow.rootFingerprint
                busCapability = matchedRow.resolvedBusCapability == .unknown
                    ? Self.discoveryBusCapability(live.link) : matchedRow.resolvedBusCapability
            } else if let builtInSlot {
                zone = PortZone.from(side: builtInSlot.faceText)
                order = builtInSlot.portNumber ?? 0
                usbLocation = Self.discoveryNormalizedLocation(live.link?.portLocation)
                labelText = builtInSlot.displayLabel
                physicalPort = builtInSlot.slot
                stableSlotID = "slot/\(builtInSlot.slot)"
                rootFingerprint = nil
                busCapability = Self.discoveryBusCapability(live.link)
            } else {
                zone = .custom
                order = live.portNumber
                usbLocation = Self.discoveryNormalizedLocation(live.link?.portLocation)
                labelText = label(for: live)
                physicalPort = nil
                stableSlotID = "runtime/\(live.controller.lowercased())/\(live.portNumber)"
                rootFingerprint = nil
                busCapability = Self.discoveryBusCapability(live.link)
            }

            let mapped = isMapped(live)
            let enabled = isPortEnabled(live)
            let uniqueTarget = isCompleteUniqueTarget(live)
            let eligible = mapped && enabled && uniqueTarget
            let blockReason: String?
            if !mapped {
                if origins.contains(.syntheticDefault) && origins.count == 1 {
                    blockReason = "合成默认行不参与控制解析；请先完成本机端口校准"
                } else if let builtInSlot,
                          builtInSlot.defaultLocation?
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .isEmpty != false,
                          matchedRow == nil {
                    blockReason = "该内置槽位缺少 USB location；请在未归属 DFU 卡片一键绑定到本口"
                } else {
                    blockReason = "未绑定校准行：请先完成机型/端口校准"
                }
            } else if !enabled {
                blockReason = "该端口已停用"
            } else if !uniqueTarget {
                blockReason = "端口身份不完整或不唯一"
            } else {
                blockReason = nil
            }

            entries.append(HostPhysicalPortDiscoveryEntry(
                id: live.id,
                label: labelText,
                physicalPort: physicalPort,
                zone: zone,
                side: matchedRow?.side ?? builtInSlot?.faceText ?? "",
                order: order,
                usbLocation: usbLocation,
                controller: live.controller,
                portNumber: live.portNumber,
                rid: live.rid,
                isAddressable: true,
                isEnabled: enabled,
                isLive: true,
                availability: .live,
                linkConnected: live.link?.isConnected,
                busCapability: busCapability,
                stableSlotID: stableSlotID,
                rootFingerprint: rootFingerprint,
                origin: primaryOrigin,
                allOrigins: origins,
                controlEligible: eligible,
                controlBlockReason: blockReason,
                controllerDistinction: (portNumberCounts[live.portNumber] ?? 0) > 1
                    ? "同端口号 \(live.portNumber) · 控制器 \(live.controller)（按运行期控制器/物理根区分）"
                    : nil))
        }

        // 校准行里当前没有对应运行期端口的（含合成默认行、已停用行）。
        for (index, row) in calibration.ports.enumerated() where !consumedRowIDs.contains(row.id) {
            let origin = calibration.bindingOrigin(for: row)
            let numericRID = Int(row.rid.trimmingCharacters(
                in: .whitespacesAndNewlines))
            entries.append(HostPhysicalPortDiscoveryEntry(
                id: "row:\(row.id.uuidString)",
                label: row.label,
                physicalPort: row.physicalPort,
                zone: row.resolvedZone,
                side: row.side,
                order: row.order ?? index,
                usbLocation: row.location.isEmpty
                    ? nil : UnassignedDFULocationBinding.normalizedLocation(row.location),
                controller: row.controller,
                portNumber: row.portNumber,
                rid: numericRID,
                isAddressable: numericRID != nil,
                isEnabled: row.isEnabled,
                isLive: false,
                availability: .calibrationOnly,
                linkConnected: nil,
                busCapability: row.resolvedBusCapability,
                stableSlotID: row.resolvedStableSlotID,
                rootFingerprint: row.rootFingerprint,
                origin: origin,
                allOrigins: [origin],
                controlEligible: false,
                controlBlockReason: "当前未读到对应的运行期端口",
                controllerDistinction: nil))
        }

        // 内置布局里尚未被运行期端口或校准行覆盖的槽位（含无 RID 原生槽位）。
        if let layout = calibration.adoptedLayout {
            let coveredSlots = consumedBuiltInSlots
                .union(calibration.ports.map(\.physicalPort))
            for (index, slot) in layout.slots.enumerated()
            where !coveredSlots.contains(slot.slot) {
                entries.append(HostPhysicalPortDiscoveryEntry(
                    id: "builtin:\(slot.slot)",
                    label: slot.physicalName ?? slot.displayLabel,
                    physicalPort: slot.slot,
                    zone: PortZone.from(side: slot.faceText),
                    side: slot.faceText,
                    order: slot.portNumber ?? index,
                    usbLocation: slot.defaultLocation.map {
                        UnassignedDFULocationBinding.normalizedLocation($0)
                    },
                    controller: nil,
                    portNumber: slot.portNumber,
                    rid: slot.rid,
                    isAddressable: slot.rid != nil && slot.portNumber != nil,
                    isEnabled: true,
                    isLive: false,
                    availability: .builtInOnly,
                    linkConnected: nil,
                    busCapability: .unknown,
                    stableSlotID: "slot/\(slot.slot)",
                    rootFingerprint: nil,
                    origin: .builtInVerified,
                    allOrigins: [.builtInVerified],
                    controlEligible: false,
                    controlBlockReason: slot.rid == nil
                        ? "内置布局未提供 RID：只能展示，不可作为控制目标"
                        : "内置布局槽位尚未匹配到运行期端口",
                    controllerDistinction: nil))
            }
        }

        let sorted = entries.sorted { lhs, rhs in
            let left = (zoneRank[lhs.zone] ?? 9, lhs.order, lhs.label, lhs.id)
            let right = (zoneRank[rhs.zone] ?? 9, rhs.order, rhs.label, rhs.id)
            if left.0 != right.0 { return left.0 < right.0 }
            if left.1 != right.1 { return left.1 < right.1 }
            if left.2 != right.2 { return left.2 < right.2 }
            return left.3 < right.3
        }

        let hasUsableHostLayout = calibration.builtInLayout != nil
            || (calibration.adoptedOverlay?.isUsableEffectiveRecord ?? false)
        var notes: [String] = []
        if !isHostModelIdentified {
            notes.append("未读取到宿主机型：只读平铺展示端口，不弹窗拦路；可查看状态、按向导校准或改备注，完成校准前不作为控制目标。")
        } else if !hasUsableHostLayout {
            notes.append("未知机型（内置库无该机型）：只读平铺展示端口，不弹窗拦路；可查看状态、按向导校准或改备注，完成校准前不作为控制目标。")
        }
        if hostTopologyReadUnavailable {
            notes.append("主机端口拓扑读取失败：端口状态未知（读取失败不等于空集合）。")
        }
        if sorted.contains(where: { $0.origin == .syntheticDefault }) {
            notes.append("合成默认行只用于展示，严禁参与控制解析。")
        }
        if sorted.contains(where: { !$0.isAddressable }) {
            notes.append("存在无 RID 端口/槽位：只可查看，不能作为控制目标。")
        }
        // R11.32A2（Fix 4.3）：仅在 sharedCandidates 中的机型明确提示。
        if hostModelCalibrationKind == .confirmedSharedLayout
            || hasSameMoldLayoutCandidate {
            notes.append("已匹配共享布局候选，可一键套用或完成两步校准。")
        }

        let origins = sorted.flatMap(\.allOrigins)
        return HostPhysicalPortDiscoverySnapshot(
            hostModel: calibration.hostModel,
            isHostModelIdentified: isHostModelIdentified,
            hasUsableHostLayout: hasUsableHostLayout,
            portReadUnavailable: hostTopologyReadUnavailable,
            entries: sorted,
            syntheticDefaultCount: origins.filter { $0 == .syntheticDefault }.count,
            builtInVerifiedCount: origins.filter { $0 == .builtInVerified }.count,
            userPersistedCount: origins.filter { $0 == .userPersisted }.count,
            unboundCount: sorted.filter { $0.origin == nil }.count,
            disabledCount: sorted.filter { !$0.isEnabled }.count,
            nonAddressableCount: sorted.filter { !$0.isAddressable }.count,
            controlEligibleCount: sorted.filter(\.controlEligible).count,
            note: notes.isEmpty ? nil : notes.joined(separator: "\n"))
    }

    /// 发现列表用的校准行匹配：包含 `syntheticDefault` 行（只用于标注来源），
    /// 优先级为 内置/叠加槽位 → 精确 (controller, PortNumber) → 唯一 (PortNumber, RID)
    /// → 唯一 RID。绝不按列表顺序猜。
    private func discoveryCalibrationRow(for live: LiveHostPort) -> PortCalibrationEntry? {
        if let exact = calibration.ports.first(where: {
            $0.controller == live.controller && $0.portNumber == live.portNumber
        }) {
            return exact
        }
        let legacyMatches = calibration.ports.filter {
            $0.controller == nil
                && $0.portNumber == live.portNumber
                && $0.rid == String(live.rid)
        }
        if legacyMatches.count == 1 { return legacyMatches[0] }
        let sameRIDLive = livePorts.filter { $0.rid == live.rid }
        let ridMatches = calibration.ports.filter { $0.rid == String(live.rid) }
        if ridMatches.count == 1 && sameRIDLive.count == 1 { return ridMatches[0] }
        return nil
    }

    private static func discoveryNormalizedLocation(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let normalized = UnassignedDFULocationBinding.normalizedLocation(raw)
        return normalized.isEmpty ? nil : normalized
    }

    /// 展示用总线能力：只读已有链路事实，缺数据一律 unknown。
    private static func discoveryBusCapability(_ link: HostPortLink?) -> PortBusCapability {
        guard let link else { return .unknown }
        let values = (link.transportsSupportedState.values ?? [])
            + (link.transportsProvisionedState.values ?? [])
            + (link.transportsActiveState.values ?? [])
        let lowered = values.map { $0.lowercased() }
        if lowered.contains(where: { $0.contains("thunderbolt") || $0.contains("usb4")
            || $0.contains("cio") }) {
            return .thunderbolt
        }
        if lowered.contains(where: { $0.contains("usb3") || $0.contains("superspeed") }) {
            return .usb3
        }
        if lowered.contains(where: { $0.contains("usb2") }) {
            return .usb2
        }
        if !values.isEmpty { return .cc }
        return .unknown
    }
}
