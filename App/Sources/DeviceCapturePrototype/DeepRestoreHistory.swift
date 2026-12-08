import Foundation
import SwiftUI

/// 深度诊断会话的只读历史索引。
///
/// 目的（用户要求 #4）：深度诊断结束后，在顶部「RLM 日志」页可以直接看到该次
/// 会话、完整 `diagnostic_brief.md` 预览与导出入口，而不必回到弹窗里找。
///
/// 只读取会话目录里已经落盘的文件，不写、不重建、不改动任何证据。
struct DeepRestoreSessionRecord: Identifiable, Equatable {
    let id: String                 // 会话目录名
    let directory: URL
    let startedAt: Date?
    let finishedAt: Date?
    let ipswName: String
    let fingerprint: String
    let cpid: String
    let bdid: String
    let deviceResult: String
    let helperExit: Int
    let rawLogBytes: Int
    let briefText: String
    let coverageState: String
    var boardPseudonym: String? = nil
    /// R11.32A5（Track 1）：USB 通道冻结快照（`session-result.json` 可选字段）。
    /// 旧会话目录缺字段时保持 nil，绝不报错、绝不伪造「已测高速」。
    var usbLinkSpeedText: String? = nil
    var usbTopologyText: String? = nil
    var usedHighSpeedChannel: Bool? = nil

    /// 三字段值快照（与普通历史共用 `USBLinkHistoryFields` 口径）。
    var usbChannelFields: USBLinkHistoryFields {
        USBLinkHistoryFields(
            usbLinkSpeedText: usbLinkSpeedText,
            usbTopologyText: usbTopologyText,
            usedHighSpeedChannel: usedHighSpeedChannel)
    }

    var fingerprintShort: String {
        fingerprint.count >= 12 ? String(fingerprint.prefix(12)).uppercased() : fingerprint
    }

    var resultSummary: String {
        let result = deviceResult.isEmpty ? "unknown" : deviceResult
        var parts = ["\(result) · exit \(helperExit)"]
        if rawLogBytes > 0 { parts.append("\(rawLogBytes) B") }
        if !coverageState.isEmpty { parts.append(coverageState) }
        return parts.joined(separator: " · ")
    }
}

@MainActor
final class DeepRestoreHistoryStore: ObservableObject {
    static let shared = DeepRestoreHistoryStore()

    @Published private(set) var records: [DeepRestoreSessionRecord] = []
    @Published private(set) var lastRefresh: Date?

    /// 证据根目录（与 DeepRestoreSession 落盘位置一致）。
    nonisolated static func defaultRoot() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("MRA", isDirectory: true)
            .appendingPathComponent("DeepRestore", isDirectory: true)
    }

    /// 缓存完整的简报文本，避免在 SwiftUI body 里反复读盘。
    private var briefCache: [String: String] = [:]
    /// R11.32A4：后台刷新代次（只发布最新一次扫描结果）。
    private var refreshGeneration: UInt64 = 0

    /// R11.32A4（GPT #4）：历史枚举与读取在后台完成，主线程只接收发布。
    ///
    /// 生产调用方（深度诊断收尾）使用本入口，绝不把目录枚举 + 逐会话
    /// `Data(contentsOf:)` 放在主线程。旧 `refresh(root:)` 保留为同步扫描
    /// 原语（供显式传入 root 的确定性调用/测试使用）。
    func refreshInBackground(root: URL? = nil) {
        let rootURL = root ?? Self.defaultRoot()
        refreshGeneration &+= 1
        let generation = refreshGeneration
        lastRefresh = Date()
        Task { [weak self] in
            let scan = await Task.detached(priority: .utility) {
                Self.scan(root: rootURL)
            }.value
            guard let self, self.refreshGeneration == generation else { return }
            for (id, brief) in scan.briefs { self.briefCache[id] = brief }
            self.records = scan.records
            self.lastRefresh = Date()
            self.refreshGeneration = generation
        }
    }

    func refresh(root: URL? = nil) {
        let rootURL = root ?? Self.defaultRoot()
        lastRefresh = Date()
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]) else {
            records = []
            return
        }
        var loaded: [DeepRestoreSessionRecord] = []
        for directory in entries {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: directory.path, isDirectory: &isDirectory),
                isDirectory.boolValue else { continue }
            guard let loadedRecord = Self.loadRecord(directory) else { continue }
            briefCache[loadedRecord.record.id] = loadedRecord.brief
            loaded.append(loadedRecord.record)
        }
        loaded.sort {
            ($0.startedAt ?? .distantPast) > ($1.startedAt ?? .distantPast)
        }
        records = loaded
    }

    /// 纯后台扫描：把目录枚举与逐会话读取全部移出主线程；返回发布所需快照。
    nonisolated static func scan(
        root: URL
    ) -> (records: [DeepRestoreSessionRecord], briefs: [String: String]) {
        var loaded: [DeepRestoreSessionRecord] = []
        var briefs: [String: String] = [:]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]) else {
            return ([], [:])
        }
        for directory in entries {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: directory.path, isDirectory: &isDirectory),
                isDirectory.boolValue else { continue }
            guard let loadedRecord = Self.loadRecord(directory) else { continue }
            briefs[loadedRecord.record.id] = loadedRecord.brief
            loaded.append(loadedRecord.record)
        }
        loaded.sort {
            ($0.startedAt ?? .distantPast) > ($1.startedAt ?? .distantPast)
        }
        return (loaded, briefs)
    }

    func brief(for record: DeepRestoreSessionRecord) -> String {
        if let cached = briefCache[record.id] { return cached }
        let url = record.directory.appendingPathComponent("diagnostic_brief.md")
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? record.briefText
        briefCache[record.id] = text
        return text
    }

    /// 导出副本：写入 `<session>/export-from-rlm-N/`，绝不覆盖原始会话目录。
    @discardableResult
    func exportCopy(_ record: DeepRestoreSessionRecord) -> URL? {
        let manager = FileManager.default
        var index = 1
        var destination = record.directory.appendingPathComponent("export-from-rlm-1")
        while manager.fileExists(atPath: destination.path) {
            index += 1
            destination = record.directory
                .appendingPathComponent("export-from-rlm-\(index)")
        }
        do {
            try manager.createDirectory(
                at: destination,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            let candidates = [
                "diagnostic_brief.md", "session-result.json", "session.json",
                "coverage.txt", "helper-events.jsonl",
                "raw/device-restore-output.log", "helper/device-restore-output.log"
            ]
            for relative in candidates {
                let source = record.directory.appendingPathComponent(relative)
                guard manager.fileExists(atPath: source.path) else { continue }
                let target = destination.appendingPathComponent(
                    (relative as NSString).lastPathComponent)
                try? manager.copyItem(at: source, to: target)
            }
            return destination
        } catch {
            return nil
        }
    }

    // MARK: - 读取单个会话

    private struct SessionFile: Decodable {
        let startedAt: String?
        let ipswName: String?
        let fingerprint: String?
        let cpid: String?
        let bdid: String?
        let boardPseudonym: String?
    }

    private struct ResultFile: Decodable {
        let deviceResult: String?
        let helperExit: Int?
        let rawLogBytes: Int?
        let finishedAt: String?
        /// R11.32A5（Track 1）：向后兼容可选字段（旧 session-result.json 缺字段 → nil）。
        let usbLinkSpeedText: String?
        let usbTopologyText: String?
        let usedHighSpeedChannel: Bool?
    }

    private func load(_ directory: URL) -> DeepRestoreSessionRecord? {
        Self.loadRecord(directory)?.record
    }

    private nonisolated static func loadRecord(
        _ directory: URL
    ) -> (record: DeepRestoreSessionRecord, brief: String)? {
        let manager = FileManager.default
        let sessionURL = directory.appendingPathComponent("session.json")
        let resultURL = directory.appendingPathComponent("session-result.json")
        guard manager.fileExists(atPath: sessionURL.path)
                || manager.fileExists(atPath: resultURL.path) else { return nil }

        let iso = ISO8601DateFormatter()
        let session = Self.decode(SessionFile.self, at: sessionURL)
        let result = Self.decode(ResultFile.self, at: resultURL)
        let coverage = (try? String(
            contentsOf: directory.appendingPathComponent("coverage.txt"),
            encoding: .utf8)) ?? ""
        let state = Self.coverageLines(coverage)["DEVICE_RESTORE_OUTPUT_STATE"] ?? ""
        let briefURL = directory.appendingPathComponent("diagnostic_brief.md")
        let brief = (try? String(contentsOf: briefURL, encoding: .utf8)) ?? ""

        let record = DeepRestoreSessionRecord(
            id: directory.lastPathComponent,
            directory: directory,
            startedAt: session?.startedAt.flatMap { iso.date(from: $0) },
            finishedAt: result?.finishedAt.flatMap { iso.date(from: $0) },
            ipswName: session?.ipswName ?? "",
            fingerprint: session?.fingerprint ?? "",
            cpid: session?.cpid ?? "",
            bdid: session?.bdid ?? "",
            deviceResult: result?.deviceResult ?? "",
            helperExit: result?.helperExit ?? -1,
            rawLogBytes: result?.rawLogBytes ?? 0,
            briefText: brief,
            coverageState: state,
            boardPseudonym: session?.boardPseudonym,
            usbLinkSpeedText: result?.usbLinkSpeedText,
            usbTopologyText: result?.usbTopologyText,
            usedHighSpeedChannel: result?.usedHighSpeedChannel)
        return (record, brief)
    }

    private nonisolated static func decode<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private nonisolated static func coverageLines(_ text: String) -> [String: String] {
        var values: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<equals]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: equals)...])
                .trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { values[key] = value }
        }
        return values
    }
}

/// 「RLM 日志」页顶部的深度诊断记录区。
struct DeepRestoreHistorySection: View {
    @StateObject private var store = DeepRestoreHistoryStore.shared
    @State private var selected: DeepRestoreSessionRecord?
    @State private var exportFeedback = ""
    @State private var exportedPath = ""
    @State private var selectedRecordIDs: Set<String> = []
    @State private var noteEditing: DeepRestoreSessionRecord?
    @State private var noteDraft = ""
    @State private var recordFeedback = ""
    @State private var pendingDeleteIDs: [String] = []
    @State private var showDeleteConfirmation = false
    private let noteStore = DeepRecordNoteStore()
    private let deleter = DeepRestoreRecordDeleter()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(L10n.t("深度诊断记录"))
                    .font(.system(size: 12, weight: .semibold))
                Text(L10n.t("共 \(store.records.count) 次"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button(allSelected ? L10n.t("取消全选") : L10n.t("全选")) {
                    selectedRecordIDs = allSelected
                        ? []
                        : Set(store.records.map(\.id))
                }
                .buttonStyle(.borderless)
                .font(.system(size: 10.5))
                .accessibilityIdentifier("deep-history-select-all")
                Button(L10n.t("删除选中")) {
                    let ids = Array(selectedRecordIDs)
                    if !ids.isEmpty {
                        pendingDeleteIDs = ids
                        showDeleteConfirmation = true
                    }
                }
                .buttonStyle(.borderless)
                .font(.system(size: 10.5))
                .foregroundStyle(.red)
                .disabled(selectedRecordIDs.isEmpty)
                .accessibilityIdentifier("deep-history-delete-selected")
                Button(L10n.t("刷新")) { store.refresh() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10.5, weight: .medium))
                    .accessibilityIdentifier("deep-history-refresh")
            }
            if store.records.isEmpty {
                Text(L10n.t("暂无深度诊断会话。深度诊断结束后会自动出现在这里。"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(store.records) { record in
                    row(record)
                }
            }
            if !exportedPath.isEmpty {
                Text(L10n.t("导出位置：") + exportedPath)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("deep-history-export-path")
            }
            if !exportFeedback.isEmpty {
                Text(exportFeedback)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            if !recordFeedback.isEmpty {
                Text(recordFeedback)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("deep-history-record-feedback")
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.6)))
        .accessibilityIdentifier("deep-restore-history-section")
        .task { store.refresh() }
        .sheet(item: $selected) { record in
            briefSheet(record)
        }
        .sheet(item: $noteEditing) { record in
            noteSheet(record)
        }
        .confirmationDialog(
            L10n.t("确认删除选中的深度诊断记录？"),
            isPresented: $showDeleteConfirmation
        ) {
            Button(L10n.t("移入废纸篓"), role: .destructive) {
                deleteRecords(pendingDeleteIDs)
            }
            Button(L10n.t("取消"), role: .cancel) {
                pendingDeleteIDs = []
            }
        } message: {
            Text(deleteConfirmationMessage(pendingDeleteIDs))
        }
    }

    private var allSelected: Bool {
        !store.records.isEmpty
            && selectedRecordIDs.count == store.records.count
    }

    private func toggleSelection(_ record: DeepRestoreSessionRecord) {
        if selectedRecordIDs.contains(record.id) {
            selectedRecordIDs.remove(record.id)
        } else {
            selectedRecordIDs.insert(record.id)
        }
    }

    private func openNote(_ record: DeepRestoreSessionRecord) {
        noteDraft = (try? noteStore.readNote(sessionID: record.id)) ?? ""
        noteEditing = record
    }

    private func saveNote(_ record: DeepRestoreSessionRecord) {
        do {
            _ = try noteStore.writeNote(noteDraft, sessionID: record.id)
            recordFeedback = L10n.t("备注已保存；原始证据未修改。")
            noteEditing = nil
        } catch {
            recordFeedback = L10n.t("备注保存失败：") + error.localizedDescription
        }
    }

    private func deleteRecords(_ ids: [String]) {
        pendingDeleteIDs = []
        let report = deleter.delete(sessionIDs: ids)
        recordFeedback = localizedDeleteSummary(report)
        selectedRecordIDs.subtract(report.deletedSessionIDs)
        selectedRecordIDs.subtract(report.skippedRunningSessionIDs)
        store.refresh()
    }

    private func localizedDeleteSummary(_ report: DeepRestoreRecordDeleteReport) -> String {
        if let rootFailure = report.rootFailure {
            return L10n.t("无法枚举深度诊断记录；未删除任何记录。")
                + " (" + String(describing: rootFailure) + ")"
        }
        var parts: [String] = []
        if !report.deletedSessionIDs.isEmpty {
            parts.append(L10n.t("已删除") + " \(report.deletedSessionIDs.count) " + L10n.t("条"))
        }
        if !report.skippedRunningSessionIDs.isEmpty {
            parts.append(L10n.t("已跳过") + " \(report.skippedRunningSessionIDs.count) " + L10n.t("条运行中记录"))
        }
        if !report.failures.isEmpty {
            parts.append(L10n.t("失败") + " \(report.failures.count) " + L10n.t("条"))
        }
        return parts.isEmpty ? L10n.t("没有可删除的会话记录。") : parts.joined(separator: "，") + "。"
    }

    private func deleteConfirmationMessage(_ ids: [String]) -> String {
        let paths = ids.compactMap { id in
            store.records.first { $0.id == id }?.directory.path
        }
        return paths.isEmpty
            ? L10n.t("目标路径不可用；不会删除。")
            : paths.prefix(8).joined(separator: "\n")
    }

    @ViewBuilder
    private func row(_ record: DeepRestoreSessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Button {
                    toggleSelection(record)
                } label: {
                    Image(systemName: selectedRecordIDs.contains(record.id)
                        ? "checkmark.circle.fill" : "circle")
                }
                .buttonStyle(.borderless)
                .help(L10n.t("选择"))
                Text(record.id)
                    .font(.system(size: 10.5, design: .monospaced))
                Text(record.resultSummary)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(resultColor(record))
                if !record.fingerprintShort.isEmpty {
                    Text("指纹 \(record.fingerprintShort)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button(L10n.t("查看简报")) { selected = record }
                    .buttonStyle(.link)
                    .font(.system(size: 10.5))
                    .accessibilityIdentifier("deep-history-brief")
                Button(L10n.t("备注")) { openNote(record) }
                    .buttonStyle(.link)
                    .font(.system(size: 10.5))
                    .accessibilityIdentifier("deep-history-note")
                Button(L10n.t("删除")) {
                    pendingDeleteIDs = [record.id]
                    showDeleteConfirmation = true
                }
                .buttonStyle(.link)
                .font(.system(size: 10.5))
                .foregroundStyle(.red)
                .accessibilityIdentifier("deep-history-delete")
                Button(L10n.t("打开证据目录")) {
                    NSWorkspace.shared.open(record.directory)
                }
                .buttonStyle(.link)
                .font(.system(size: 10.5))
                Button(L10n.t("导出副本")) {
                    Task { @MainActor in
                        let choice = await DeepRestoreEvidenceExporter.runExportPanel(
                            for: record.directory, sessionName: record.id)
                        switch choice {
                        case .folder(let url), .zip(let url), .summary(let url):
                            exportedPath = url.path
                            exportFeedback = L10n.t("已导出：") + url.path
                            DeepRestoreEvidenceExporter.reveal(url)
                        case .cancelled:
                            break
                        }
                    }
                }
                .buttonStyle(.link)
                .font(.system(size: 10.5))
                .accessibilityIdentifier("deep-history-export")
            }
            if !record.ipswName.isEmpty {
                Text(record.ipswName)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(0.35)))
    }

    private func resultColor(_ record: DeepRestoreSessionRecord) -> Color {
        switch record.deviceResult {
        case "success": return .green
        case "failure": return .orange
        default: return .secondary
        }
    }

    private func noteSheet(_ record: DeepRestoreSessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("记录备注"))
                    .font(.system(size: 14, weight: .semibold))
                Text(record.id)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L10n.t("取消")) { noteEditing = nil }
                    .keyboardShortcut(.cancelAction)
            }
            TextEditor(text: $noteDraft)
                .font(.system(size: 12))
                .frame(minHeight: 170)
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Color.secondary.opacity(0.3)))
            Text(L10n.t("备注仅作为独立 sidecar 保存，不写入原始证据/分享摘要；上限 4 KB。"))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(L10n.t("保存备注")) { saveNote(record) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(noteDraft.utf8.count > 4096)
            }
        }
        .padding(14)
        .frame(minWidth: 460, minHeight: 270)
    }

    private func briefSheet(_ record: DeepRestoreSessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.t("诊断简报"))
                    .font(.system(size: 14, weight: .semibold))
                Text(record.id)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L10n.t("关闭")) { selected = nil }
                    .keyboardShortcut(.cancelAction)
            }
            ScrollView {
                Text(store.brief(for: record))
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(
                RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
        }
        .padding(14)
        .frame(minWidth: 640, minHeight: 520)
    }
}
