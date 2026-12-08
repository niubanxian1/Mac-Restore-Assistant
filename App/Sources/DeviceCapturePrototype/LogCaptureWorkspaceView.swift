import SwiftUI
import AppKit
import UniformTypeIdentifiers
import RestoreLogEngine

// MARK: - R11.32A6（Track 3）RLM 页内三分栏 / 中文简略 / 一键清空

/// RLM 页内三段切换（合同 §四.1）：默认「RLM 实时采集」。
enum RLMDiagnosticsPageSection: String, CaseIterable, Identifiable {
    case liveCapture
    case history
    case baseline

    var id: String { rawValue }

    /// 源文案键（由 L10n.t 负责四语翻译）。
    var title: String {
        switch self {
        case .liveCapture: return "RLM 实时采集"
        case .history: return "深度诊断记录"
        case .baseline: return "黄金基准"
        }
    }

    static let defaultSection: RLMDiagnosticsPageSection = .liveCapture
}

/// 预览区三段切换（合同 §四.1）：默认「中文简略」。
///
/// 纯展示投影：`errors` 只是**过滤**（仍显示原文，便于排障）；`chinese` 用
/// 确定性中文摘要；`raw` 逐字节显示原文。三者都不改
/// `capture.previewLines` 的原文数组语义，也不影响 `.log` 导出。
enum RLMPreviewDisplayMode: String, CaseIterable, Identifiable {
    case chinese
    case errors
    case raw

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chinese: return "中文简略"
        case .errors: return "仅看报错"
        case .raw: return "原始原文"
        }
    }

    var showsOnlyErrors: Bool { self == .errors }
    var usesChineseText: Bool { self == .chinese }

    static let defaultMode: RLMPreviewDisplayMode = .chinese
}

/// 「清空本次」可用性的纯投影（不读盘、不改采集状态）。
///
/// 合同 §四.1：非采集中且存在已完成/未保存的本次日志时，一键复位清空。
struct RLMClearSessionAvailability: Equatable {
    let isEnabled: Bool
    let disabledReason: String

    static func make(
        isCapturing: Bool,
        canDiscardUnsavedSession: Bool,
        hasPreviewContent: Bool
    ) -> RLMClearSessionAvailability {
        if isCapturing {
            return RLMClearSessionAvailability(
                isEnabled: false,
                disabledReason: "采集进行中；先停止采集再清空。")
        }
        if canDiscardUnsavedSession {
            return RLMClearSessionAvailability(
                isEnabled: true, disabledReason: "")
        }
        if hasPreviewContent {
            // 预览已在内存但会话已保存/已导出：不允许删证据，只提示不可清空。
            return RLMClearSessionAvailability(
                isEnabled: false,
                disabledReason: "本次日志已保存或已导出，证据不可清空。")
        }
        return RLMClearSessionAvailability(
            isEnabled: false,
            disabledReason: "当前没有可清空的本次日志。")
    }
}

/// NDJSON 单行解析结果（纯值模型）。
struct LogPreviewParsedLine: Equatable {
    let timestampText: String
    let chineseText: String
    let isErrorLine: Bool
    let isCaptureMetadataLine: Bool
}

/// 预览区单行投影：时间 / 中文简略 / 原文 + 两个分类标记。
struct LogPreviewRow: Identifiable, Equatable {
    let id: Int
    let timestampText: String
    let chineseText: String
    let rawOriginalLine: String
    let isErrorLine: Bool
    let isCaptureMetadataLine: Bool
}

/// R11.32A6（Track 3）：RLM 预览的**纯函数 NDJSON 解析器 + 按行缓存**。
///
/// 只把 `capture.previewLines`（原文数组）投影成展示行：
/// - 不改原文数组语义、不参与 `.log` 导出、不做任何磁盘或子进程 I/O；
/// - 行内标红复用 `LogErrorClueClassifier.isErrorLine`；
/// - 首行 `Filtering the log data using "` 复用 Track 1 的
///   `LogErrorClueClassifier.isCaptureMetadataLine`，按中性灰元信息渲染，零假红。
final class LogPreviewFormatter {
    /// 缓存的原文行上限（超限整体丢弃，绝不无界增长）。
    static let maximumCachedLines = 4_000

    private var cache: [String: LogPreviewParsedLine] = [:]
    private(set) var parseCount = 0

    var cachedLineCount: Int { cache.count }

    /// 按显示模式 + 搜索词投影可见行（保持原文顺序与索引稳定）。
    func rows(
        for lines: [String],
        searchText: String = "",
        displayMode: RLMPreviewDisplayMode = .defaultMode
    ) -> [LogPreviewRow] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        var rows: [LogPreviewRow] = []
        rows.reserveCapacity(lines.count)
        for (index, line) in lines.enumerated() {
            let parsed = cachedParse(line)
            if displayMode.showsOnlyErrors, !parsed.isErrorLine { continue }
            if !query.isEmpty,
               !line.localizedCaseInsensitiveContains(query) { continue }
            rows.append(LogPreviewRow(
                id: index,
                timestampText: parsed.timestampText,
                chineseText: parsed.chineseText,
                rawOriginalLine: line,
                isErrorLine: parsed.isErrorLine,
                isCaptureMetadataLine: parsed.isCaptureMetadataLine))
        }
        return rows
    }

    /// 显示文本：中文简略带时间前缀；其余模式逐字节原文。
    func displayText(for row: LogPreviewRow, displayMode: RLMPreviewDisplayMode) -> String {
        switch displayMode {
        case .chinese:
            return row.timestampText.isEmpty
                ? row.chineseText
                : row.timestampText + "  " + row.chineseText
        case .errors, .raw:
            return row.rawOriginalLine
        }
    }

    private func cachedParse(_ line: String) -> LogPreviewParsedLine {
        if let hit = cache[line] { return hit }
        let parsed = Self.parsedLine(from: line)
        parseCount += 1
        if cache.count >= Self.maximumCachedLines {
            cache.removeAll(keepingCapacity: true)
        }
        cache[line] = parsed
        return parsed
    }

    /// 纯函数：单行 → 时间 / 中文简略 / 报错标记 / 采集元信息标记。
    static func parsedLine(from line: String) -> LogPreviewParsedLine {
        let isMetadata = LogErrorClueClassifier.isCaptureMetadataLine(line)
        let json = jsonProjection(line)
        let timestampText = Self.normalizedTimestamp(json?.timestamp)
            ?? Self.leadingTimestamp(in: line)
        let isError = !isMetadata && LogErrorClueClassifier.isErrorLine(line)
        return LogPreviewParsedLine(
            timestampText: timestampText,
            chineseText: chineseBrief(
                for: line, json: json,
                isMetadata: isMetadata, isError: isError),
            isErrorLine: isError,
            isCaptureMetadataLine: isMetadata)
    }

    // MARK: NDJSON 解析（只读、容错、绝不抛错）

    private struct JSONProjection {
        let timestamp: String?
        let message: String?
        let processShortName: String?
        let subsystem: String?
    }

    private static func jsonProjection(_ line: String) -> JSONProjection? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else { return nil }
        func string(_ keys: [String]) -> String? {
            for key in keys {
                if let value = dictionary[key] as? String, !value.isEmpty {
                    return value
                }
            }
            return nil
        }
        let processPath = string([
            "processImagePath", "process", "senderImagePath",
        ])
        let processShortName = processPath.map {
            ($0 as NSString).lastPathComponent
        }
        return JSONProjection(
            timestamp: string(["timestamp", "ts", "time"]),
            message: string(["eventMessage", "message", "event"]),
            processShortName: processShortName,
            subsystem: string(["subsystem", "category"]))
    }

    /// 时间归一化为 `yyyy-MM-dd HH:mm:ss`（截断毫秒与时区；缺失返回空串）。
    private static func normalizedTimestamp(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        var text = raw.replacingOccurrences(of: "T", with: " ")
        if text.count > 19 { text = String(text.prefix(19)) }
        return text
    }

    /// 纯文本行（非 NDJSON）的行首时间戳：`yyyy-MM-dd HH:mm:ss`（缺失返回空串）。
    private static func leadingTimestamp(in line: String) -> String {
        guard line.count >= 19 else { return "" }
        let prefix = String(line.prefix(23))
        let pattern = #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}"#
        guard prefix.range(of: pattern, options: .regularExpression) != nil else {
            return ""
        }
        return String(prefix.prefix(19))
    }

    /// 中文简略：确定性投影，绝不伪造结论。
    ///
    /// - 首行过滤元信息 → 中性「采集元信息（过滤条件）…」；
    /// - NDJSON 有 `eventMessage` → `报错/日志 · 进程：消息`；
    /// - 其余 → 「设备日志：<行首摘要>」。
    private static func chineseBrief(
        for line: String,
        json: JSONProjection?,
        isMetadata: Bool,
        isError: Bool
    ) -> String {
        if isMetadata {
            let detail = compact(json?.message ?? line, limit: 96)
            return "采集元信息（过滤条件）：" + detail
        }
        if let message = json?.message, !message.isEmpty {
            let scope = json?.processShortName
                ?? json?.subsystem
                ?? "设备"
            let marker = isError ? "报错" : "日志"
            return marker + " · " + scope + "：" + compact(message, limit: 110)
        }
        return "设备日志：" + compact(line, limit: 110)
    }

    private static func compact(_ text: String, limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit, limit > 1 else { return trimmed }
        return String(trimmed.prefix(limit - 1)) + "…"
    }
}

struct LogCaptureWorkspaceView: View {
    @EnvironmentObject private var capture: CaptureModel
    @EnvironmentObject private var preferences: LogWorkspacePreferences
    @EnvironmentObject private var language: LanguageStore
    @EnvironmentObject private var previewSettings: LogPreviewSettings

    @State private var searchText = ""
    @State private var previewPaused = false
    @State private var showAdvancedSettings = false
    @State private var showImportSection = false
    @State private var previewMode: RLMPreviewDisplayMode = .defaultMode
    /// R11.32A6（Track 3）：RLM 页内三分栏，默认「RLM 实时采集」。
    @State private var pageSection: RLMDiagnosticsPageSection = .defaultSection
    /// R11.32A6（Track 3）：`RLMReadinessProbe` 的只读结果快照（nil = 尚未检测）。
    @State private var readinessStatus: RLMReadinessStatus?
    @State private var readinessChecking = false
    /// 纯展示解析器：按行缓存 NDJSON 投影，不在渲染期读盘。
    @State private var previewFormatter = LogPreviewFormatter()

    private var previewRows: [LogPreviewRow] {
        previewFormatter.rows(
            for: capture.previewLines,
            searchText: searchText,
            displayMode: previewMode)
    }

    private var previewVisibleTexts: [String] {
        previewRows.map {
            previewFormatter.displayText(for: $0, displayMode: previewMode)
        }
    }

    private var errorSummary: LogErrorClueSummary {
        LogErrorClueClassifier.summarize(capture.previewLines)
    }

    private var rawDirectoryExists: Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(
            atPath: preferences.rawLogDirectory,
            isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private var clearAvailability: RLMClearSessionAvailability {
        RLMClearSessionAvailability.make(
            isCapturing: capture.isCapturing,
            canDiscardUnsavedSession: capture.canDiscardUnsavedSession,
            hasPreviewContent: !capture.previewLines.isEmpty)
    }

    var body: some View {
        VStack(spacing: 0) {
            pageSectionPicker
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    switch pageSection {
                    case .liveCapture:
                        liveCaptureSection
                    case .history:
                        // R11.32A6（Track 3）：页内「深度诊断记录」子页。
                        DeepRestoreHistorySection()
                    case .baseline:
                        // R11.31.20（C5-UI）/ R11.32A6：RLM 页内「黄金基准」只读分栏。
                        // 读盘只发生在该视图自己的 `.task` 里（异步），本页 body
                        // 不做任何同步文件读取。
                        GoldenBaselineWorkspaceSection()
                    }
                }
                .padding(12)
            }
            Divider()
            bottomActionBar
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.72))
            if capture.isExporting || capture.exportProgress != nil {
                Divider()
                exportProgressPanel
                    .padding(12)
                    .background(Color(nsColor: .controlBackgroundColor).opacity(0.72))
            }
        }
        .onAppear { capture.setPreviewVisible(true) }
        .onDisappear { capture.setPreviewVisible(false) }
        .task {
            // R11.32A6（Track 3）：就绪绿灯只在后台异步探测，body 零同步 I/O。
            await refreshReadiness()
        }
    }

    // MARK: - 页内三分栏

    private var pageSectionPicker: some View {
        Picker("", selection: $pageSection) {
            ForEach(RLMDiagnosticsPageSection.allCases) { section in
                Text(L10n.t(section.title)).tag(section)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .accessibilityIdentifier("rlm-page-sections")
    }

    @ViewBuilder
    private var liveCaptureSection: some View {
        compactControlBar
        telemetryBar
        if !errorSummary.isEmpty { errorClueBar }
        previewSection
        // R11.32A6（Track 3）：两个低频区块默认收起为紧凑折叠区，把主视野留给预览。
        importSection
        exportAndSettingsSection
    }

    // MARK: - 就绪绿灯（RLMReadinessProbe，Track 1 冻结接口）

    private func refreshReadiness() async {
        readinessChecking = true
        readinessStatus = await RLMReadinessProbe.run(
            rawLogDirectory: preferences.rawLogDirectory,
            autoMonitorEnabled: preferences.autoMonitorEnabled)
        readinessChecking = false
    }

    private var readinessLampText: String {
        guard let readinessStatus else {
            return readinessChecking ? "RLM 就绪检测中…" : "RLM 未检测"
        }
        switch readinessStatus {
        case .ready:
            return "RLM 就绪"
        case .warning(let reason):
            return "RLM 未就绪：" + reason
        }
    }

    private var readinessLampColor: Color {
        guard let readinessStatus else { return .secondary }
        switch readinessStatus {
        case .ready: return .green
        case .warning: return .orange
        }
    }

    private var readinessButton: some View {
        Button {
            Task { await refreshReadiness() }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(readinessLampColor)
                    .frame(width: 7, height: 7)
                Text(L10n.t(readinessLampText))
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .disabled(readinessChecking)
        .help(L10n.t("点按重新检查 /usr/bin/log 与原始日志目录是否可用。"))
        .accessibilityIdentifier("rlm-readiness-lamp")
    }

    // MARK: - 顶部控制条

    private var compactControlBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(stateColor)
                    .frame(width: 7, height: 7)
                Text(L10n.t(capture.stateText))
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                Image(systemName: "info.circle")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .help(L10n.t(monitorSummary) + "\n" + L10n.t("日志是 Apple Configurator / DeviceService 的系统采集范围，可能包含多台设备；当前左侧设备选择不决定日志归属。"))
                    .accessibilityLabel(L10n.t("采集说明"))
                Spacer(minLength: 6)
                Toggle(L10n.t("自动监控 Restore 开始"), isOn: Binding(
                    get: { preferences.autoMonitorEnabled },
                    set: { capture.setAutoMonitorEnabled($0) }))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .disabled(capture.isCapturing)
                    .accessibilityIdentifier("auto-monitor-restore")
                captureButton
            }
            HStack(spacing: 10) {
                readinessButton
                clearCurrentSessionButton
                Spacer(minLength: 0)
            }
        }
        .accessibilityIdentifier("rlm-control-header")
    }

    /// R11.32A6（Track 3）：显眼「清空本次」——非采集中且存在本次未保存日志时一键复位清空。
    private var clearCurrentSessionButton: some View {
        Button {
            clearCurrentSession()
        } label: {
            Label(L10n.t("清空本次"), systemImage: "trash")
                .font(.system(size: 11.5, weight: .semibold))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(.red)
        .disabled(!clearAvailability.isEnabled)
        .help(clearAvailability.disabledReason.isEmpty
            ? L10n.t("清空本次尚未保存的采集日志并复位预览（不删除已保存证据）。")
            : L10n.t(clearAvailability.disabledReason))
        .accessibilityIdentifier("rlm-clear-session")
    }

    private func clearCurrentSession() {
        guard clearAvailability.isEnabled else { return }
        if capture.canDiscardUnsavedSession {
            capture.discardUnsavedSession()
        }
        searchText = ""
        previewMode = .defaultMode
        previewPaused = false
    }

    private var telemetryBar: some View {
        HStack(spacing: 12) {
            Text(CaptureDisplayFormat.duration(seconds: capture.elapsedSeconds))
            Text("·")
            Text(CaptureDisplayFormat.dataSize(bytes: Int64(capture.byteCount)))
            Text("·")
            Text("\(capture.lineCount) " + L10n.t("行"))
            Text("·")
            Text("\(errorSummary.hitCount) " + L10n.t("命中报错"))
            Spacer(minLength: 0)
            Text(L10n.t("内存预览 · 非完整原始日志"))
                .foregroundStyle(.tertiary)
        }
        .font(.system(size: 10.5, design: .monospaced))
        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
        .lineLimit(1)
        .accessibilityIdentifier("rlm-telemetry-bar")
    }

    private var errorClueBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.orange)
            Text(L10n.t("线索：") + errorSummary.groups.map {
                "\($0.title) \($0.count)"
            }.joined(separator: " · "))
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
            Text(L10n.t("仅基于日志原文关键词归类，不替代实测诊断"))
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button(L10n.t(previewMode == .errors ? "查看全部" : "仅看报错")) {
                previewMode = previewMode == .errors ? .defaultMode : .errors
            }
            .buttonStyle(.borderless)
            .font(.system(size: 10, weight: .medium))
            .accessibilityIdentifier("rlm-error-clue-filter")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Color.orange.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityIdentifier("rlm-error-clue-bar")
    }

    @ViewBuilder
    private var captureButton: some View {
        if capture.isCapturing {
            Button(L10n.t("停止采集")) { capture.stop() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(capture.state == .stopping || capture.state == .finalizing)
                .accessibilityIdentifier("capture-stop")
        } else {
            Button(L10n.t("开始采集")) { capture.start() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(capture.state == .finalizing || capture.isDiscarding)
                .accessibilityIdentifier("capture-start")
        }
    }

    private var statePill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(stateColor)
                .frame(width: 7, height: 7)
            Text(L10n.t(capture.stateText))
                .font(.system(size: 12, weight: .medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.secondary.opacity(0.10)))
    }

    private var stateColor: Color {
        switch capture.state {
        case .recording: return .green
        case .starting, .stopping, .finalizing: return .accentColor
        case .failed, .interrupted: return .orange
        default: return .secondary
        }
    }

    private var monitorSummary: String {
        if capture.isCapturing { return "采集中 · 监听已暂停" }
        if capture.isListening {
            return capture.monitorState == "WAITING_FOR_RESTORE"
                ? "监听中 · 等待 Configurator Restore"
                : "监听中 · \(capture.monitorState)"
        }
        return preferences.autoMonitorEnabled
            ? "自动监控已开启，但当前未监听"
            : "未监听 · 手动采集仍可用"
    }

    private var monitorColor: Color {
        capture.monitorError.isEmpty
            ? (capture.isListening ? .green : .secondary)
            : .orange
    }

    private var previewSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    previewTitle
                    Spacer(minLength: 8)
                    previewTools
                }
                VStack(alignment: .leading, spacing: 7) {
                    previewTitle
                    HStack(spacing: 8) { previewTools }
                }
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if previewRows.isEmpty {
                            Text(L10n.t(capture.previewLines.isEmpty
                                ? "尚无日志内容"
                                : (previewMode == .errors
                                    ? "当前没有命中报错的日志"
                                    : "搜索没有匹配项")))
                                .font(.system(size: 12))
                                .foregroundStyle(Color.white.opacity(0.55))
                                .padding(8)
                        } else {
                            ForEach(previewRows) { row in
                                Text(previewFormatter.displayText(
                                    for: row, displayMode: previewMode))
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(previewRowColor(row))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(row.id)
                            }
                        }
                    }
                    .padding(8)
                }
                .frame(minHeight: 190, idealHeight: 300, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color(nsColor: .textBackgroundColor)))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.8))
                .onChange(of: previewRows.count) { _, count in
                    guard preferences.previewAutoScroll,
                          !previewPaused,
                          count > 0 else { return }
                    proxy.scrollTo(previewRows.last?.id ?? count - 1, anchor: .bottom)
                }
            }
            if capture.previewTruncated {
                Text(L10n.t("预览已截取末尾；采集和保存始终使用完整原始日志。"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// 中性灰渲染采集元信息行，真实报错才标红（零假红）。
    private func previewRowColor(_ row: LogPreviewRow) -> Color {
        if row.isCaptureMetadataLine {
            return Color(nsColor: .tertiaryLabelColor)
        }
        return row.isErrorLine
            ? Color(nsColor: .systemRed)
            : Color(nsColor: .labelColor)
    }

    private var previewTitle: some View {
        HStack(spacing: 8) {
            Text(L10n.t("终端预览"))
                .font(.system(size: 12, weight: .semibold))
            Text("\(L10n.t("最多")) \(preferences.previewLineLimit) \(L10n.t("行 · 完整原始日志不受影响"))")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
    }

    private var previewTools: some View {
        HStack(spacing: 7) {
            // R11.32A6（Track 3）：中文简略（默认）｜ 仅看报错 ｜ 原始原文。
            Picker("", selection: $previewMode) {
                ForEach(RLMPreviewDisplayMode.allCases) { mode in
                    Text(L10n.t(mode.title)).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 208)
            .accessibilityIdentifier("rlm-preview-filter")
            TextField(L10n.t("搜索"), text: $searchText)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 100, idealWidth: 150, maxWidth: 190)
            Toggle(L10n.t("自动滚动"), isOn: $preferences.previewAutoScroll)
                .toggleStyle(.switch)
                .controlSize(.small)
            Button(L10n.t(previewPaused ? "继续预览" : "暂停预览")) {
                previewPaused.toggle()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button(L10n.t("复制预览")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(
                    previewVisibleTexts.joined(separator: "\n"), forType: .string)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(previewRows.isEmpty)
        }
    }

    private var bottomActionBar: some View {
        HStack(spacing: 8) {
            Button(L10n.t("在 Finder 中打开原始目录")) {
                NSWorkspace.shared.open(
                    URL(fileURLWithPath: preferences.rawLogDirectory,
                        isDirectory: true))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!rawDirectoryExists)
            .help(rawDirectoryExists
                ? preferences.rawLogDirectory
                : L10n.t("原始日志目录不存在"))
            .accessibilityIdentifier("rlm-open-raw-directory")
            Spacer(minLength: 6)
            Button(L10n.t("导出 .log…")) { chooseRawExportDestination() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!capture.canStartRawExport)
            Button(L10n.t("导出本次证据包")) {
                capture.exportEvidencePackage(
                    directory: URL(fileURLWithPath: preferences.evidencePackageDirectory,
                                   isDirectory: true),
                    baseName: effectiveBaseName)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!capture.canExportEvidencePackage)
        }
        .accessibilityIdentifier("rlm-bottom-actions")
    }

    // MARK: - 低频区块（默认收起）

    private var importSection: some View {
        DisclosureGroup(L10n.t("历史日志分析"), isExpanded: $showImportSection) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Text(L10n.t(capture.importState.title))
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Color.secondary.opacity(0.10)))
                    Spacer()
                    Button(L10n.t("导入历史 .log…")) { chooseHistoricalLog() }
                        .buttonStyle(.bordered)
                        .disabled(capture.importState == .analyzing)
                    if capture.importedDiagnosticURL != nil {
                        Button(L10n.t("打开诊断报告")) {
                            if let url = capture.importedDiagnosticURL {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }
                Text(L10n.t(capture.importStatus))
                    .font(.system(size: 11))
                    .foregroundStyle(capture.importState == .failed ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let analysis = capture.importedAnalysis {
                    HStack(spacing: 18) {
                        Text("\(L10n.t("原始")) \(CaptureDisplayFormat.dataSize(bytes: Int64(analysis.rawBytes)))")
                        Text("\(L10n.t("行数")) \(analysis.rawLines)")
                        Text("\(L10n.t("终态")) \(analysis.terminalKind.rawValue.uppercased())")
                        Text("\(L10n.t("保留")) \(analysis.keptLines) / \(L10n.t("丢弃")) \(analysis.droppedLines)")
                    }
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 8)
        }
        .font(.system(size: 12))
        .accessibilityIdentifier("rlm-import-section")
    }

    /// R11.32A6（Track 3）：「日志与导出设置」默认收起为紧凑折叠区。
    private var exportAndSettingsSection: some View {
        DisclosureGroup(L10n.t("日志与导出设置"), isExpanded: $showAdvancedSettings) {
            VStack(alignment: .leading, spacing: 10) {
                saveAndExportSection
                Divider()
                advancedSettingsContent
            }
            .padding(.top, 8)
        }
        .font(.system(size: 12))
        .accessibilityIdentifier("rlm-export-settings")
    }

    private var saveAndExportSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Text(L10n.t("文件名"))
                    .font(.system(size: 12, weight: .medium))
                TextField(L10n.t("默认文件名"), text: $capture.exportBaseName)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 280)
                Spacer(minLength: 8)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    savePendingButtons
                    rawExportButtons
                    packageExportButtons
                    if capture.isExporting {
                        Button(L10n.t("取消导出")) { capture.cancelExport() }
                            .buttonStyle(.bordered)
                    }
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack { savePendingButtons }
                    HStack { rawExportButtons }
                    HStack { packageExportButtons }
                    if capture.isExporting {
                        Button(L10n.t("取消导出")) { capture.cancelExport() }
                    }
                }
            }

            if !capture.saveMessage.isEmpty {
                Text(L10n.t(capture.saveMessage))
                    .font(.system(size: 11))
                    .foregroundStyle(capture.saveMessage.contains("失败") || capture.saveMessage.contains("取消")
                                     ? .orange : .secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !capture.captureError.isEmpty {
                Text(L10n.t(capture.captureError))
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 14) {
                Text("\(L10n.t("原始日志："))\(preferences.rawLogDirectory)")
                    .lineLimit(1).truncationMode(.middle)
                Text("\(L10n.t("证据包："))\(preferences.evidencePackageDirectory)")
                    .lineLimit(1).truncationMode(.middle)
            }
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var savePendingButtons: some View {
        if capture.canSave {
            Button(L10n.t("保存原始日志")) {
                capture.saveRawLog()
            }
            .buttonStyle(.borderedProminent)
            .disabled(capture.isExporting || capture.isDiscarding)
            Button(L10n.t("丢弃本次日志")) {
                capture.discardUnsavedSession()
            }
            .buttonStyle(.bordered)
            .disabled(!capture.canDiscardUnsavedSession)
        }
    }

    @ViewBuilder
    private var rawExportButtons: some View {
        Button(L10n.t("导出 .log…")) { chooseRawExportDestination() }
            .buttonStyle(.bordered)
            .disabled(!capture.canStartRawExport)
        if capture.lastRawExportURL != nil {
            Button(L10n.t("打开日志位置")) { capture.openLastRawExport() }
                .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private var packageExportButtons: some View {
        Button(L10n.t("导出本次证据包")) {
            capture.exportEvidencePackage(
                directory: URL(fileURLWithPath: preferences.evidencePackageDirectory, isDirectory: true),
                baseName: effectiveBaseName)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!capture.canExportEvidencePackage)
        Button(L10n.t("证据包另存为…")) { chooseEvidencePackageDestination() }
            .buttonStyle(.bordered)
            .disabled(!capture.canExportEvidencePackage)
        if capture.lastEvidencePackageURL != nil {
            Button(L10n.t("打开证据包位置")) { capture.openLastEvidencePackage() }
                .buttonStyle(.bordered)
        }
    }

    private var effectiveBaseName: String {
        let value = capture.exportBaseName.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? preferences.defaultFileBaseName : value
    }

    private var advancedSettingsContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            settingPathRow(
                title: "原始日志默认目录",
                path: preferences.rawLogDirectory,
                choose: chooseRawDirectory,
                reveal: { revealPath(preferences.rawLogDirectory) })
            settingPathRow(
                title: "证据包默认目录",
                path: preferences.evidencePackageDirectory,
                choose: choosePackageDirectory,
                reveal: { revealPath(preferences.evidencePackageDirectory) })
            HStack(spacing: 14) {
                Stepper(
                    "\(L10n.t("预览行数")) \(preferences.previewLineLimit)",
                    value: $preferences.previewLineLimit,
                    in: 20...1000,
                    step: 20)
                TextField(L10n.t("默认文件名"), text: $preferences.defaultFileBaseName)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 240)
            }
            Divider()
            Toggle(L10n.t("证据包包含 timeline.json"), isOn: $capture.includeTimeline)
            Toggle(L10n.t("证据包包含 diagnostic_summary.md"), isOn: $capture.includeDiagnosticSummary)
            Toggle(L10n.t("证据包包含实际捕获的 updater output"), isOn: $capture.includeUpdaterOutput)
            Divider()
            HStack {
                Toggle(L10n.t("启用预览过滤（仅预览，不改原始日志）"), isOn: $previewSettings.isEnabled)
                if previewSettings.isEnabled {
                    Picker(L10n.t("范围"), selection: $previewSettings.scope) {
                        ForEach(LogPreviewScope.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .frame(maxWidth: 220)
                }
            }
        }
    }

    private func settingPathRow(
        title: String,
        path: String,
        choose: @escaping () -> Void,
        reveal: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Text(L10n.t(title))
                .frame(width: 118, alignment: .leading)
            Text(path)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(path)
            Spacer(minLength: 8)
            Button(L10n.t("选择…"), action: choose).buttonStyle(.bordered).controlSize(.small)
            Button(L10n.t("显示"), action: reveal).buttonStyle(.bordered).controlSize(.small)
        }
    }

    @ViewBuilder
    private var exportProgressPanel: some View {
        if let progress = capture.exportProgress {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(L10n.t(progress.operation == .rawLog ? "原始日志导出" : "证据包导出"))
                        .font(.system(size: 13, weight: .semibold))
                    Text(L10n.t(progress.stage.displayName))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if capture.isExporting {
                        Button(L10n.t("取消")) { capture.cancelExport() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                if let fraction = progress.fraction {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }
                HStack(spacing: 16) {
                    if let processed = progress.processedBytes,
                       let total = progress.totalBytes, total > 0 {
                        Text("\(CaptureDisplayFormat.dataSize(bytes: processed)) / \(CaptureDisplayFormat.dataSize(bytes: total))")
                    } else {
                        Text(L10n.t("当前阶段工作量无法可靠计算"))
                    }
                    Text(String(format: "%.1f", progress.elapsedSeconds) + " " + L10n.t("秒"))
                    if let speed = progress.bytesPerSecond, speed > 0 {
                        Text("\(CaptureDisplayFormat.dataSize(bytes: Int64(speed)))/\(L10n.t("秒"))")
                    }
                    if let fraction = progress.fraction {
                        Text(String(format: "%.0f%%", fraction * 100))
                    }
                }
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                if !progress.message.isEmpty {
                    Text(L10n.t(progress.message))
                        .font(.system(size: 11))
                        .foregroundStyle(progress.stage == .failed ? .orange : .secondary)
                }
                HStack(spacing: 10) {
                    if let url = capture.lastRawExportURL {
                        Button(L10n.t("复制日志路径")) { capture.copyPath(url) }
                        Button(L10n.t("打开日志位置")) { capture.openLastRawExport() }
                    }
                    if let url = capture.lastEvidencePackageURL {
                        Button(L10n.t("复制证据包路径")) { capture.copyPath(url) }
                        Button(L10n.t("打开证据包位置")) { capture.openLastEvidencePackage() }
                    }
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11))
            }
        }
    }

    private func chooseHistoricalLog() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText, .log, .json]
        panel.prompt = "分析"
        panel.message = "选择历史原始日志进行只读分析"
        // R11.32A3（P1-6 UI）：非阻塞 sheet，取消/关窗直接返回。
        NonBlockingPanel.present(panel) { response in
            guard response == .OK, let url = panel.url else { return }
            capture.importHistoricalLog(url: url)
        }
    }

    private func chooseRawDirectory() {
        chooseDirectory(
            title: "选择原始日志默认目录",
            current: preferences.rawLogDirectory
        ) { preferences.rawLogDirectory = $0.path }
    }

    private func choosePackageDirectory() {
        chooseDirectory(
            title: "选择证据包默认目录",
            current: preferences.evidencePackageDirectory
        ) { preferences.evidencePackageDirectory = $0.path }
    }

    private func chooseRawExportDestination() {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.log]
        panel.directoryURL = URL(fileURLWithPath: preferences.rawLogDirectory, isDirectory: true)
        panel.nameFieldStringValue = effectiveBaseName + ".log"
        panel.prompt = "导出"
        // R11.32A3（P1-6 UI）：非阻塞 sheet，取消/关窗直接返回。
        NonBlockingPanel.present(panel) { response in
            guard response == .OK, let url = panel.url else { return }
            capture.saveRawLog(
                directory: url.deletingLastPathComponent(),
                baseName: url.deletingPathExtension().lastPathComponent)
        }
    }

    private func chooseEvidencePackageDestination() {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.zip]
        panel.directoryURL = URL(fileURLWithPath: preferences.evidencePackageDirectory, isDirectory: true)
        panel.nameFieldStringValue = effectiveBaseName + ".zip"
        panel.prompt = "导出"
        // R11.32A3（P1-6 UI）：非阻塞 sheet，取消/关窗直接返回。
        NonBlockingPanel.present(panel) { response in
            guard response == .OK, let url = panel.url else { return }
            capture.exportEvidencePackage(
                directory: url.deletingLastPathComponent(),
                baseName: url.deletingPathExtension().lastPathComponent)
        }
    }

    private func chooseDirectory(
        title: String,
        current: String,
        completion: @escaping (URL) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        panel.message = title
        panel.directoryURL = URL(fileURLWithPath: current, isDirectory: true)
        // R11.32A3（P1-6 UI）：非阻塞 sheet，取消/关窗直接返回。
        NonBlockingPanel.present(panel) { response in
            guard response == .OK, let url = panel.url else { return }
            completion(url)
        }
    }

    private func revealPath(_ path: String) {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }
}
