import Foundation
import AppKit
import CryptoKit

// MARK: - R11.32A4（Track 3 / GPT #13）非阻塞告警呈现 seam

/// 告警呈现的唯一入口：**禁止** NSAlert 的 runModal 同步阻塞主线程。
///
/// - 生产实现优先 `beginSheetModal(for:)` 绑定可见窗口后立即返回；
/// - 无可用窗口时回调 `.abort`，由调用方按 fail-closed 处理（导出=零导出、
///   退出=不丢弃不退出），绝不回退到同步 `runModal()`；
/// - 测试注入假 presenter，真实断言「关窗/取消 → 零导出」「等待选择期间不退出」。
@MainActor
protocol NonBlockingAlertPresenting {
    func present(
        _ alert: NSAlert,
        completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    )
}

/// 生产实现：非阻塞 sheet（不抢前台、不 `runModal`）。
@MainActor
struct WindowSheetAlertPresenter: NonBlockingAlertPresenting {
    static func presentingWindow() -> NSWindow? {
        for candidate in [NSApp.keyWindow, NSApp.mainWindow] {
            if let candidate, candidate.isVisible, candidate.canBecomeKey {
                return candidate
            }
        }
        return NSApp.windows.first { $0.isVisible && $0.canBecomeKey }
    }

    func present(
        _ alert: NSAlert,
        completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        guard let window = Self.presentingWindow() else {
            // 没有可绑定窗口：不弹同步模态，直接按取消/关窗处理。
            completion(.abort)
            return
        }
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                completion(response)
            }
        }
    }
}

/// 进程级注入点：测试用假 presenter 覆盖，`defer` 复位。
@MainActor
enum NonBlockingAlert {
    static var presenter: NonBlockingAlertPresenting =
        WindowSheetAlertPresenter()

    static func present(
        _ alert: NSAlert,
        completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        presenter.present(alert, completion: completion)
    }
}

/// 深度诊断证据导出。
///
/// 用户要求（R4 #1）：点击「导出证据副本」必须弹出系统保存/目录选择器（默认桌面），
/// 支持导出独立文件夹或 ZIP，**绝不覆盖原始会话目录**；导出成功后显示路径并用
/// 访达高亮打开结果。
enum DeepRestoreEvidenceExporter {
    enum ExportError: LocalizedError {
        case destinationInsideSession
        case sourceMissing
        case zipFailed(Int32)
        case copyFailed(String)

        var errorDescription: String? {
            switch self {
            case .destinationInsideSession:
                return L10n.t("导出目标不能位于原始会话目录内；请选择桌面或其它位置。")
            case .sourceMissing:
                return L10n.t("找不到会话目录，可能已被移动或删除。")
            case .zipFailed(let code):
                return L10n.t("ZIP 打包失败（exit ") + "\(code)" + L10n.t("）。")
            case .copyFailed(let reason):
                return L10n.t("复制失败：") + reason
            }
        }
    }

    /// 需要导出的文件（相对会话目录）。
    /// 全量导出：只保留**一份**权威原始日志（raw/），helper/ 同内容不再重复。
    static let exportedRelativePaths = [
        "diagnostic_brief.md",
        "session-result.json",
        "session.json",
        "coverage.txt",
        "helper-events.jsonl",
        "raw/device-restore-output.log",
        "derived/diagnostic.log"
    ]

    /// 各文件的分享级别（写入 MANIFEST，供分享前决策）。
    static func sharingLevel(for relative: String) -> String {
        switch relative {
        case "raw/device-restore-output.log", "derived/diagnostic.log",
             "helper-events.jsonl":
            return "local-only"
        default:
            return "shareable"
        }
    }

    /// 默认导出位置：桌面（用户明确要求），不存在时退回主目录。
    nonisolated static func defaultDirectory() -> URL {
        let desktop = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop", isDirectory: true)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: desktop.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return desktop
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// 目标是否落在原始会话目录内部（含相等）。
    static func isInsideSession(_ destination: URL, session: URL) -> Bool {
        let target = destination.standardizedFileURL.resolvingSymlinksInPath().path
        let root = session.standardizedFileURL.resolvingSymlinksInPath().path
        return target == root || target.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// 导出独立文件夹（复制，不移动、不改动原始证据）。
    @discardableResult
    /// P1-4：导出复制与 SHA-256 全部在后台执行，绝不阻塞主线程。
    static func exportFolder(
        session: URL,
        to parentDirectory: URL,
        folderName: String? = nil
    ) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try exportFolderSynchronously(
                session: session,
                to: parentDirectory,
                folderName: folderName)
        }.value
    }

    private static func exportFolderSynchronously(
        session: URL,
        to parentDirectory: URL,
        folderName: String? = nil
    ) throws -> URL {
        guard !isInsideSession(parentDirectory, session: session) else {
            throw ExportError.destinationInsideSession
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: session.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw ExportError.sourceMissing }

        let name = folderName ?? "MRA-深度诊断-\(session.lastPathComponent)"
        let destination = uniqueDestination(
            parentDirectory.appendingPathComponent(name, isDirectory: true))
        do {
            try FileManager.default.createDirectory(
                at: destination,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        } catch {
            throw ExportError.copyFailed(error.localizedDescription)
        }
        var manifest: [String: String] = [:]
        for relative in exportedRelativePaths {
            let source = session.appendingPathComponent(relative)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            // 保留目录层级（raw/、helper/、derived/），不再压平成同名文件（P1-1）。
            let target = destination.appendingPathComponent(relative)
            let parent = target.deletingLastPathComponent()
            if parent.path != destination.path {
                try? FileManager.default.createDirectory(
                    at: parent, withIntermediateDirectories: true)
            }
            do {
                try FileManager.default.copyItem(at: source, to: target)
                // R11.32A5（Track 1）：导出副本落盘前净化 USB 名称
                //（去序列号/ECID/控制字符/换行）；原始会话目录绝不改动。
                if isUSBChannelJSON(relative) {
                    sanitizeExportedUSBFieldsIfNeeded(at: target)
                }
                manifest[relative] = sha256Hex(target)
            } catch {
                throw ExportError.copyFailed(error.localizedDescription)
            }
        }
        writeManifest(
            to: destination,
            session: session,
            files: manifest,
            kind: "folder",
            includesRawLogs: true)
        return destination
    }

    /// 导出 ZIP（`ditto -c -k`），同样不触碰原始目录。
    @discardableResult
    /// P1-4：`ditto` 打包同样移到后台，避免主线程彩虹圈。
    static func exportZip(
        session: URL,
        to zipURL: URL
    ) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try exportZipSynchronously(session: session, to: zipURL)
        }.value
    }

    private static func exportZipSynchronously(
        session: URL,
        to zipURL: URL
    ) throws -> URL {
        guard !isInsideSession(zipURL, session: session) else {
            throw ExportError.destinationInsideSession
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: session.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw ExportError.sourceMissing }
        let destination = uniqueFileDestination(zipURL)
        // ZIP 也先复制到临时目录再打包：排除历史 export-* 目录，避免递归膨胀（P1-1）。
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("mra-deep-zip-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.createDirectory(
            at: staging, withIntermediateDirectories: true)
        let staged = try exportFolderSynchronously(
            session: session,
            to: staging,
            folderName: session.lastPathComponent)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = [
            "-c", "-k", "--sequesterRsrc", "--keepParent",
            staged.path, destination.path
        ]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              FileManager.default.fileExists(atPath: destination.path) else {
            throw ExportError.zipFailed(process.terminationStatus)
        }
        return destination
    }

    /// 导出后高亮显示结果（用户要求：自动调用访达）。
    @MainActor
    static func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - 不覆盖

    /// R11.32A5（Track 1）：只有这两个 JSON 可能携带 USB 名称。
    static func isUSBChannelJSON(_ relative: String) -> Bool {
        relative == "session.json" || relative == "session-result.json"
    }

    /// 导出副本落盘前对 USB 名称执行净化：去序列号 / ECID / 控制字符 / 换行。
    ///
    /// 只改**导出副本**；原始会话目录保持不变。未知/空值直接移除字段，
    /// 绝不保留可能含标识的原始串。
    static func sanitizeExportedUSBFieldsIfNeeded(at url: URL) {
        guard let data = try? Data(contentsOf: url),
              var object = try? JSONSerialization.jsonObject(
                with: data) as? [String: Any] else { return }
        var changed = false
        if let raw = object["usbLinkSpeedText"] {
            if let cleaned = USBLinkPrivacy.sanitizedSpeedText(raw as? String) {
                object["usbLinkSpeedText"] = cleaned
            } else {
                object.removeValue(forKey: "usbLinkSpeedText")
            }
            changed = true
        }
        if let raw = object["usbTopologyText"] {
            if let cleaned = USBLinkPrivacy.sanitizedTopologyText(raw as? String) {
                object["usbTopologyText"] = cleaned
            } else {
                object.removeValue(forKey: "usbTopologyText")
            }
            changed = true
        }
        guard changed,
              let sanitized = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys]) else { return }
        try? sanitized.write(to: url, options: .atomic)
    }

    static func sha256Hex(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let optional: Data? = try? handle.read(upToCount: 1 << 20)
            guard let chunk = optional, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 导出清单：区分「原始本地证据」与「可分享脱敏副本」（P0-5）。
    static func writeManifest(
        to destination: URL,
        session: URL,
        files: [String: String],
        kind: String,
        includesRawLogs: Bool
    ) {
        let payload: [String: Any] = [
            "schemaVersion": 1,
            "exportKind": kind,
            "exportedAt": ISO8601DateFormatter().string(from: Date()),
            "sourceSession": "<session>",
            "includesRawDeviceLogs": includesRawLogs,
            "privacy": [
                "rawDeviceLogs":
                    "本地原始证据：含框架写入的设备标识，仅本地留存，不得公开分享。",
                "shareableDerived":
                    "可分享脱敏副本：仅简报 / 覆盖率 / 相对路径元数据，不含原始日志、ECID 或绝对用户路径。"
            ],
            "files": files,
            "fileSharingLevels": files.keys.reduce(into: [String: String]()) {
                $0[$1] = sharingLevel(for: $1)
            },
            "helperRawLogMapping": includesRawLogs ? [
                "authoritative": "raw/device-restore-output.log",
                "helperSource": "helper/device-restore-output.log (not duplicated in export)",
                "note": "两份文件由同一次写入产生，导出仅保留权威副本"
            ] : [:],
            "skippedArtifacts": skipNotes(session: session),
            "product": productIdentity()
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else { return }
        _ = try? DeepRestoreEvidenceIO.writeNew(
            data, to: destination.appendingPathComponent("MANIFEST.json"))
    }

    /// 0 字节 LogData.bin 不导出，只在清单中记录状态（R6 瘦身）。
    static func skipNotes(session: URL) -> [String] {
        var notes: [String] = []
        let logData = session.appendingPathComponent("LogData.bin")
        if let attributes = try? FileManager.default.attributesOfItem(atPath: logData.path),
           let size = attributes[.size] as? NSNumber, size.intValue == 0 {
            notes.append("LogData.bin: 0 bytes (callback LogData channel empty) — not exported")
        }
        return notes
    }

    /// 产品版本与构建 commit（能取到就写，取不到标 UNKNOWN，不编造）。
    static func productIdentity() -> [String: String] {
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "UNKNOWN"
        let build = (info?["CFBundleVersion"] as? String) ?? "UNKNOWN"
        let commit = (info?["MRABuildCommit"] as? String)
            ?? UserDefaults.standard.string(forKey: "MRA.build.commit")
            ?? "UNKNOWN"
        return ["version": version, "build": build, "commit": commit]
    }

    static func uniqueDestination(_ url: URL) -> URL {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension()
        let ext = url.pathExtension
        var index = 2
        while true {
            let candidate = ext.isEmpty
                ? url.deletingLastPathComponent()
                    .appendingPathComponent("\(url.lastPathComponent)-\(index)")
                : base.deletingLastPathComponent()
                    .appendingPathComponent("\(base.lastPathComponent)-\(index)")
                    .appendingPathExtension(ext)
            if !manager.fileExists(atPath: candidate.path) { return candidate }
            index += 1
        }
    }

    private static func uniqueFileDestination(_ url: URL) -> URL {
        uniqueDestination(url)
    }

    // MARK: - 交互式入口

    /// 弹出保存/目录选择器并把结果返回给调用方。
    enum InteractionChoice {
        case folder(URL)
        case zip(URL)
        /// 仅导出可分享的脱敏摘要（简报 + 覆盖率 + 元数据，不含原始日志）。
        case summary(URL)
        case cancelled
    }

    /// 可分享脱敏副本：严格允许清单（绝不含 raw/、helper/、derived/diagnostic.log）。
    static let shareableRelativePaths = [
        "diagnostic_brief.md",
        "coverage.txt",
        "session-result.json",
        "session.json"
    ]

    /// 导出脱敏摘要文件夹（P0-5 分级导出）。
    ///
    /// R11.32A4（Track 3 / GPT #13）：UI 分支走
    /// `exportShareableSummaryAsync`，复制/脱敏/写文件/算哈希全在后台；
    /// 本同步入口仅为既有单测保留（行为完全一致）。
    @discardableResult
    static func exportShareableSummary(
        session: URL,
        to parentDirectory: URL,
        folderName: String? = nil
    ) throws -> URL {
        try exportShareableSummarySynchronously(
            session: session,
            to: parentDirectory,
            folderName: folderName)
    }

    /// R11.32A4（Track 3 / GPT #13）：脱敏摘要的异步导出入口。
    ///
    /// 复制、最终脱敏、写文件与 SHA-256 全部在 `Task.detached` 执行；
    /// 主线程只 await 结果，绝不阻塞。
    @discardableResult
    static func exportShareableSummaryAsync(
        session: URL,
        to parentDirectory: URL,
        folderName: String? = nil
    ) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try exportShareableSummarySynchronously(
                session: session,
                to: parentDirectory,
                folderName: folderName)
        }.value
    }

    private static func exportShareableSummarySynchronously(
        session: URL,
        to parentDirectory: URL,
        folderName: String? = nil
    ) throws -> URL {
        guard !isInsideSession(parentDirectory, session: session) else {
            throw ExportError.destinationInsideSession
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: session.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw ExportError.sourceMissing }
        let name = folderName ?? "MRA-深度诊断脱敏摘要-\(session.lastPathComponent)"
        let destination = uniqueDestination(
            parentDirectory.appendingPathComponent(name, isDirectory: true))
        try FileManager.default.createDirectory(
            at: destination,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        var manifest: [String: String] = [:]
        for relative in shareableRelativePaths {
            let source = session.appendingPathComponent(relative)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            let target = destination.appendingPathComponent(relative)
            if relative == "diagnostic_brief.md" {
                // P1-5：可分享副本落盘前再跑一次最终脱敏（纵深防御）。
                let text = try String(contentsOf: source, encoding: .utf8)
                try Data(DeepBriefRedaction.apply(text).utf8).write(to: target)
            } else {
                try FileManager.default.copyItem(at: source, to: target)
                // R11.32A5（Track 1）：可分享副本的 session.json /
                // session-result.json 同样净化 USB 名称后再算哈希。
                if isUSBChannelJSON(relative) {
                    sanitizeExportedUSBFieldsIfNeeded(at: target)
                }
            }
            manifest[relative] = sha256Hex(target)
        }
        writeManifest(
            to: destination,
            session: session,
            files: manifest,
            kind: "shareable-summary",
            includesRawLogs: false)
        return destination
    }

    @MainActor
    static func runExportPanel(
        for session: URL,
        sessionName: String
    ) async -> InteractionChoice {
        let alert = NSAlert()
        alert.messageText = L10n.t("导出证据副本")
        alert.informativeText = L10n.t("选择导出形式：独立文件夹，或单个 ZIP。默认位置为桌面，且不会覆盖原始会话目录。")
        alert.addButton(withTitle: L10n.t("导出为文件夹…"))
        alert.addButton(withTitle: L10n.t("导出为 ZIP…"))
        alert.addButton(withTitle: L10n.t("仅导出脱敏摘要…"))
        alert.addButton(withTitle: L10n.t("取消"))
        switch await presentAlert(alert) {
        case .alertFirstButtonReturn:
            // 导出原始证据前必须显式确认敏感内容（P0-5）。
            guard await confirmRawEvidenceExport() else { return .cancelled }
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.directoryURL = defaultDirectory()
            panel.prompt = L10n.t("导出到此文件夹")
            panel.message = L10n.t("选择导出位置（默认桌面）。会在其中新建一个独立文件夹。")
            // R11.32A3（P1-6 UI）：非阻塞 sheet；取消/关窗返回 .cancelled。
            guard let parent = await NonBlockingPanel.chosenURL(panel)
            else { return .cancelled }
            do {
                return .folder(try await exportFolder(
                    session: session,
                    to: parent,
                    folderName: "MRA-深度诊断-\(sessionName)"))
            } catch {
                await presentError(error)
                return .cancelled
            }
        case .alertSecondButtonReturn:
            guard await confirmRawEvidenceExport() else { return .cancelled }
            let panel = NSSavePanel()
            panel.title = L10n.t("导出证据 ZIP")
            panel.nameFieldStringValue = "MRA-深度诊断-\(sessionName).zip"
            panel.directoryURL = defaultDirectory()
            panel.canCreateDirectories = true
            // R11.32A3（P1-6 UI）：非阻塞 sheet；取消/关窗返回 .cancelled。
            guard let target = await NonBlockingPanel.chosenURL(panel)
            else { return .cancelled }
            do {
                return .zip(try await exportZip(session: session, to: target))
            } catch {
                await presentError(error)
                return .cancelled
            }
        case .alertThirdButtonReturn:
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.directoryURL = defaultDirectory()
            panel.prompt = L10n.t("导出脱敏摘要")
            // R11.32A3（P1-6 UI）：非阻塞 sheet；取消/关窗返回 .cancelled。
            guard let parent = await NonBlockingPanel.chosenURL(panel)
            else { return .cancelled }
            do {
                return .summary(try await exportShareableSummaryAsync(
                    session: session, to: parent, folderName: nil))
            } catch {
                await presentError(error)
                return .cancelled
            }
        default:
            return .cancelled
        }
    }

    /// 导出原始证据前必须显式确认敏感内容（P0-5）。
    ///
    /// R11.32A4（Track 3 / GPT #13）：改为非阻塞 sheet + 异步回调；
    /// 关窗/无窗口/取消一律返回 false（零导出），绝不默认导出原始证据。
    @MainActor
    static func confirmRawEvidenceExport() async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.t("导出包含原始设备日志的证据")
        alert.informativeText = L10n.t("原始日志可能含设备标识（ECID / 序列号）。仅用于本地排障，请勿公开分享；如需对外提供，请改用「仅导出脱敏摘要」。")
        alert.addButton(withTitle: L10n.t("仍要导出原始证据"))
        alert.addButton(withTitle: L10n.t("取消"))
        return await presentAlert(alert) == .alertFirstButtonReturn
    }

    /// 非阻塞呈现 NSAlert 并等待用户真实选择（关窗/无窗口返回 `.abort`）。
    @MainActor
    private static func presentAlert(
        _ alert: NSAlert
    ) async -> NSApplication.ModalResponse {
        await withCheckedContinuation { continuation in
            NonBlockingAlert.present(alert) { response in
                continuation.resume(returning: response)
            }
        }
    }

    @MainActor
    static func presentError(_ error: Error) async {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.t("导出未完成")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: L10n.t("好"))
        await presentAlert(alert)
    }
}
