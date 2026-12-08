import AppKit
import SwiftUI

/// R11.1 production-entry surfaces. These are reachable from Settings, About,
/// Firmware and Deep sheets; none changes success qualification or device state.
struct R11DiagnosticRulesManagerView: View {
    @State private var engine = DiagnosticRuleEngine.defaultEngine()
    @State private var feedback = ""
    @State private var newRuleID = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.t("诊断规则库管理"))
                    .font(.system(size: 10.5, weight: .semibold))
                Spacer()
                Text("\(engine.allRules.count) " + L10n.t("条规则"))
                    .font(.system(size: 9)).foregroundStyle(.secondary)
            }
            Text(L10n.t("内置规则只读；自定义规则可追加、覆盖或删除。"))
                .font(.system(size: 9)).foregroundStyle(.secondary)
            HStack {
                TextField(L10n.t("新规则 ID"), text: $newRuleID)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 150)
                Button(L10n.t("追加最小规则")) {
                    addMinimalRule()
                }
                .controlSize(.small)
            }
            ForEach(engine.customRules) { rule in
                HStack {
                    Text(rule.id + " · " + rule.module)
                        .font(.system(size: 9, design: .monospaced)).lineLimit(1)
                    Spacer()
                    Button(L10n.t("删除")) { delete(rule) }
                        .buttonStyle(.borderless).font(.system(size: 9))
                }
            }
            if let issue = engine.loadIssues.first {
                Text(String(describing: issue)).font(.system(size: 9)).foregroundStyle(.orange)
            }
            if !feedback.isEmpty {
                Text(feedback).font(.system(size: 9)).foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("r11-diagnostic-rules-manager")
    }

    private func addMinimalRule() {
        let id = newRuleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        let rule = DiagnosticRule(
            id: id, module: "custom",
            triggers: [DiagnosticTrigger(kind: .logRegex, regex: "error")],
            recommendations: [DiagnosticRecommendation(
                order: 0, category: "check", text: L10n.t("检查供电与总线"),
                confidence: .commonDirection)],
            confidence: .commonDirection)
        do {
            _ = try engine.addCustomRule(rule)
            newRuleID = ""
            feedback = L10n.t("已追加自定义规则")
        } catch { feedback = error.localizedDescription }
    }

    private func delete(_ rule: DiagnosticRule) {
        do {
            try engine.deleteCustomRule(id: rule.id)
            feedback = L10n.t("已删除自定义规则")
        } catch { feedback = error.localizedDescription }
    }
}

struct R11SoundSettingsView: View {
    @ObservedObject private var sounds = RestoreAlertSounds.shared
    private var names: [String] { RestoreAlertSounds.systemSoundNames() }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.t("提示音设置")).font(.system(size: 10.5, weight: .semibold))
                Spacer()
                Toggle(L10n.t("总静音"), isOn: Binding(
                    get: { sounds.isMuted },
                    set: { sounds.setMuted($0) }))
                    .toggleStyle(.switch).controlSize(.mini)
            }
            ForEach(RestoreAlertEvent.allCases, id: \.self) { event in
                eventRow(event)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("r11-sound-settings")
    }

    private func eventRow(_ event: RestoreAlertEvent) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Toggle(L10n.t(event.title), isOn: Binding(
                    get: { sounds.settings[event].isEnabled },
                    set: { sounds.setEnabled($0, for: event) }))
                    .toggleStyle(.checkbox).font(.system(size: 9.5))
                Picker("", selection: Binding(
                    get: { sounds.settings[event].soundName },
                    set: { sounds.setSoundName($0, for: event) })) {
                    ForEach(names, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().frame(width: 90)
                Slider(value: Binding(
                    get: { sounds.settings[event].clampedVolume },
                    set: { sounds.setVolume($0, for: event) }), in: 0...1)
                    .frame(width: 90)
                Text("\(Int(sounds.settings[event].clampedVolume * 100))%")
                    .font(.system(size: 9, design: .monospaced)).frame(width: 34)
                Button(L10n.t("试听")) { _ = sounds.preview(event) }
                    .buttonStyle(.borderless).font(.system(size: 9))
            }
        }
    }
}

struct R11EnvironmentExportButtons: View {
    var body: some View {
        HStack(spacing: 8) {
            Button(L10n.t("复制脱敏环境信息")) {
                let snapshot = EnvironmentExport.liveSnapshot(
                    helperVersion: Bundle.main.object(
                        forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
                    socketPath: nil, connectedDevice: nil, hostPort: nil,
                    recentErrors: [])
                _ = EnvironmentExport.copyToPasteboard(snapshot: snapshot)
            }
            .controlSize(.small)
            .accessibilityIdentifier("r11-env-export-copy")
            Text(L10n.t("不含完整 ECID/序列号/用户名/个人路径"))
                .font(.system(size: 9)).foregroundStyle(.secondary)
        }
    }
}

struct R11FirmwareSigningView: View {
    let modelIdentifier: String?
    @State private var result: AppleSigningLookupResult?
    @State private var isLooking = false

    var body: some View {
        HStack(spacing: 8) {
            Button(L10n.t("查官方最新签名")) {
                guard let modelIdentifier, !modelIdentifier.isEmpty else { return }
                isLooking = true
                Task {
                    let lookup = AppleSigningLookup.live()
                    result = await lookup.lookup(modelIdentifier: modelIdentifier)
                    isLooking = false
                }
            }
            .controlSize(.small)
            .disabled(isLooking || modelIdentifier == nil)
            if isLooking { ProgressView().controlSize(.mini) }
            if let result {
                Text(result.latestSignedVersionText ?? L10n.t("暂无签名信息"))
                    .font(.system(size: 9)).lineLimit(1)
                if result.copyableIPSWURLText != nil {
                    Button(L10n.t("复制 Apple 官方直链")) {
                        result.copyIPSWURLToPasteboard()
                    }
                    .controlSize(.small)
                }
            }
        }
        .accessibilityIdentifier("r11-firmware-signing")
    }
}

struct R11HistoryPanelView: View {
    @ObservedObject private var store = DeepRestoreHistoryStore.shared
    @State private var aggregate = ECIDHistoryAggregator.aggregate(
        records: DeepRestoreHistoryStore.shared.records)
    @State private var feedback = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(L10n.t("按主板（ECID）聚合")).font(.system(size: 10.5, weight: .semibold))
                Spacer()
                Text("\(aggregate.aggregates.count) " + L10n.t("块主板"))
                    .font(.system(size: 9)).foregroundStyle(.secondary)
            }
            ForEach(aggregate.aggregates, id: \.maskedECID) { board in
                HStack {
                    Text(board.displayLabel).font(.system(size: 9.5))
                    Spacer()
                    if let diff = BoardSessionDiffEngine.compareLastTwo(in: board) {
                        Text(diff.summaryText).font(.system(size: 9)).lineLimit(2)
                    }
                    Button(L10n.t("复制凭证")) {
                        if let session = board.sessions.last {
                            let receipt = RepairReceipt.make(session: session)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(
                                receipt.redactedReceipt(), forType: .string)
                            feedback = L10n.t("已复制脱敏维修凭证")
                        }
                    }.buttonStyle(.borderless).font(.system(size: 9))
                }
            }
            if aggregate.aggregates.isEmpty {
                Text(L10n.t("暂无带权威 ECID 的历史记录；旧记录保持只读拒绝聚合。"))
                    .font(.system(size: 9)).foregroundStyle(.secondary)
            }
            if !feedback.isEmpty { Text(feedback).font(.system(size: 9)).foregroundStyle(.secondary) }
        }
        .padding(8)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("r11-history-panel")
        .onAppear {
            store.refresh()
            refreshAggregate()
        }
        .onChange(of: store.records) { _, _ in
            refreshAggregate()
        }
    }

    private func refreshAggregate() {
        let records = store.records
        let map = Dictionary(uniqueKeysWithValues: records.compactMap {
            record -> (String, String)? in
            guard let key = record.boardPseudonym, !key.isEmpty else { return nil }
            return (record.id, key)
        })
        aggregate = ECIDHistoryAggregator.aggregate(
            records: records, ecidBySessionID: map)
    }
}

struct R11PostRestoreObservationView: View {
    @State private var observation = PostRestoreObservation()
    @State private var summary = ""
    @State private var running = false
    @State private var observationTask: Task<PostRestoreObservationSummary, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(L10n.t("60 秒术后观察")).font(.system(size: 10, weight: .semibold))
                Spacer()
                Button(running ? L10n.t("停止观察") : L10n.t("开始观察")) {
                    if running {
                        observation.cancel()
                        let task = observationTask
                        Task {
                            if let result = await task?.value {
                                summary = Self.summaryText(result)
                            }
                            running = false
                            observationTask = nil
                        }
                    } else {
                        running = true
                        observationTask = observation.start()
                        let task = observationTask
                        Task {
                            if let result = await task?.value {
                                summary = Self.summaryText(result)
                            }
                            running = false
                            observationTask = nil
                        }
                    }
                }.controlSize(.mini)
            }
            Text(running ? L10n.t("纯被动观察中；不占用 Restore 锁。") : L10n.t("仅展示端口状态流转。"))
                .font(.system(size: 9)).foregroundStyle(.secondary)
            if !summary.isEmpty { Text(summary).font(.system(size: 9)).lineLimit(2) }
        }
        .padding(8)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("r11-post-restore-observation")
        .onDisappear {
            observation.cancel()
            observationTask?.cancel()
        }
    }

    private static func summaryText(_ summary: PostRestoreObservationSummary) -> String {
        let modes = summary.finalModes.map(\.rawValue).joined(separator: "、")
        return "观察 \(Int(summary.elapsedSeconds))s · 样本 \(summary.sampleCount)"
            + " · 流转 \(summary.transitions.count)"
            + (modes.isEmpty ? "" : " · 当前 \(modes)")
    }
}
