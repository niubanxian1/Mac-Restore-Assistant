import XCTest
import Foundation
@testable import DeviceCapturePrototype

/// R3 四项实机问题的离线回归。
final class DeepRestoreR3Tests: XCTestCase {

    // MARK: - #3 默认固件不可用红框

    func testStaleDefaultIssueDisappearsOnceValidFirmwareIsSelected() {
        XCTAssertEqual(
            RestorePreferenceIssuePolicy.visibleIssue(
                computedIssue: "当前机型默认固件不可用。",
                manualSelectionIsValid: true),
            "")
        // 未选中有效固件时提示仍在（不能把真实问题也吞掉）。
        XCTAssertEqual(
            RestorePreferenceIssuePolicy.visibleIssue(
                computedIssue: "当前机型默认固件不可用。",
                manualSelectionIsValid: false),
            "当前机型默认固件不可用。")
    }

    // MARK: - #2 深度弹窗 IPSW 继承与固件库过滤

    func testUsableIPSWFileFilter() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("r3-ipsw-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let good = dir.appendingPathComponent("UniversalMac_26.6_25G72_Restore.1.ipsw")
        try Data("ipsw".utf8).write(to: good)
        XCTAssertTrue(AppDeepRestoreEnvironment.isUsableIPSWFile(good))

        let wrongExtension = dir.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: wrongExtension)
        XCTAssertFalse(AppDeepRestoreEnvironment.isUsableIPSWFile(wrongExtension))

        let empty = dir.appendingPathComponent("empty.ipsw")
        try Data().write(to: empty)
        XCTAssertFalse(AppDeepRestoreEnvironment.isUsableIPSWFile(empty))

        XCTAssertFalse(AppDeepRestoreEnvironment.isUsableIPSWFile(
            dir.appendingPathComponent("missing.ipsw")))
    }

    // MARK: - #4 RLM 日志页联动（历史索引 + 简报预览 + 导出不覆盖）

    @MainActor
    func testHistoryStoreListsSessionBriefAndExportsWithoutOverwrite() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r3-deep-history-\(UUID().uuidString)", isDirectory: true)
        let sessionID = "20261122-124736-f57aea10"
        let sessionDir = root.appendingPathComponent(sessionID, isDirectory: true)
        try FileManager.default.createDirectory(
            at: sessionDir.appendingPathComponent("raw"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionJSON = """
        {"schemaVersion":1,"mode":"deep-erase-restore",
         "startedAt":"2026-11-22T04:47:36Z","cpid":"0x6001","bdid":"0x000A",
         "fingerprint":"cc252b62f93881c7c3d184c0173cf7d75337815c0638edc33e3824777c066320",
         "ipswName":"UniversalMac_26.6_25G72_Restore.1.ipsw"}
        """
        let resultJSON = """
        {"schemaVersion":1,"deviceResult":"unknown","helperExit":4,
         "rawLogBytes":3358,"finishedAt":"2026-11-22T04:47:56Z",
         "fingerprint":"cc252b62f93881c7c3d184c0173cf7d75337815c0638edc33e3824777c066320"}
        """
        try Data(sessionJSON.utf8).write(to: sessionDir.appendingPathComponent("session.json"))
        try Data(resultJSON.utf8).write(to: sessionDir.appendingPathComponent("session-result.json"))
        try Data("DEEP_DIAGNOSTIC_MODE=YES\nDEVICE_RESTORE_OUTPUT_STATE=noMarkers\n".utf8)
            .write(to: sessionDir.appendingPathComponent("coverage.txt"))
        let brief = "# Diagnostic Brief\n\n## 1. 设备与任务概览\n- CPS: test\n"
        try Data(brief.utf8).write(to: sessionDir.appendingPathComponent("diagnostic_brief.md"))
        let rawBytes = Data("raw-line-1\n".utf8)
        try rawBytes.write(to: sessionDir.appendingPathComponent("raw/device-restore-output.log"))

        let store = DeepRestoreHistoryStore()
        store.refresh(root: root)
        XCTAssertEqual(store.records.count, 1)
        let record = try XCTUnwrap(store.records.first)
        XCTAssertEqual(record.id, sessionID)
        XCTAssertEqual(record.deviceResult, "unknown")
        XCTAssertEqual(record.helperExit, 4)
        XCTAssertEqual(record.rawLogBytes, 3358)
        XCTAssertEqual(record.coverageState, "noMarkers")
        XCTAssertTrue(record.resultSummary.contains("exit 4"))
        XCTAssertTrue(store.brief(for: record).contains("Diagnostic Brief"))

        // 导出副本不得覆盖原始证据，且第二次导出另开目录。
        let first = try XCTUnwrap(store.exportCopy(record))
        XCTAssertEqual(first.lastPathComponent, "export-from-rlm-1")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: first.appendingPathComponent("diagnostic_brief.md").path))
        XCTAssertEqual(
            try Data(contentsOf: sessionDir.appendingPathComponent("raw/device-restore-output.log")),
            rawBytes)
        let second = try XCTUnwrap(store.exportCopy(record))
        XCTAssertEqual(second.lastPathComponent, "export-from-rlm-2")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: sessionDir.appendingPathComponent("session-result.json").path))
    }

    /// 没有会话目录时不能崩，列表为空且有明确文案由视图负责。
    @MainActor
    func testHistoryStoreHandlesMissingRoot() {
        let store = DeepRestoreHistoryStore()
        store.refresh(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("r3-missing-\(UUID().uuidString)"))
        XCTAssertTrue(store.records.isEmpty)
    }

    // MARK: - #6 Helper 授权位置策略

    @MainActor
    func testAuthorizationAllowedFromAnyNormalFolder() async throws {
        let sandbox = try makeSandbox()
        let executor = MockHelperCommandExecutor()
        executor.handler = { _ in CommandResult(exitCode: 0, stdout: "ok", stderr: "") }
        let model = makeModel(sandbox: sandbox, executor: executor)
        for allowed in ["/Users/someone/Desktop/MRA.app",
                        "/Users/someone/Downloads/MRA.app",
                        "/Users/Shared/x/y/MRA.app"] {
            model.appPathOverride = allowed
            model.redetect()
            await model.perform(.install, quarantineConfirmed: true)
            XCTAssertNil(model.authorizationFailure,
                         "正常目录不得被拦截: \(allowed) / \(model.managementMessage)")
        }
        XCTAssertEqual(executor.runs.count, 3)
    }

    @MainActor
    func testReadOnlyMountIsStillBlockedWithGuidance() async throws {
        let sandbox = try makeSandbox()
        let executor = MockHelperCommandExecutor()
        let model = makeModel(sandbox: sandbox, executor: executor)
        model.appPathOverride = "/Volumes/MRA Installer/MRA.app"
        await model.perform(.install, quarantineConfirmed: true)
        XCTAssertEqual(model.authorizationFailure?.kind, .notInApplications)
        XCTAssertTrue(model.managementMessage.contains("只读挂载卷"))
        XCTAssertTrue(executor.runs.isEmpty)
    }

    // MARK: - 夹具（与 HelperAuthorizationTests 同形，独立以便单独运行）

    @MainActor
    private func makeSandbox() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r3-auth-\(UUID().uuidString)", isDirectory: true)
        let package = root.appendingPathComponent("helper-management", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        for name in ["install-mra-device-control.sh", "uninstall-mra-device-control.sh"] {
            try Data("#!/bin/sh\nexit 0\n".utf8)
                .write(to: package.appendingPathComponent(name))
        }
        return root
    }

    @MainActor
    private func makeModel(
        sandbox: URL,
        executor: MockHelperCommandExecutor
    ) -> HelperEnvironmentModel {
        let destinations = HelperDestinations(
            helper: sandbox.appendingPathComponent("helper"),
            backend: sandbox.appendingPathComponent("backend"),
            plist: sandbox.appendingPathComponent("plist"),
            socket: sandbox.appendingPathComponent("socket"),
            logDirectory: sandbox.appendingPathComponent("logs", isDirectory: true),
            packageDirectory: sandbox.appendingPathComponent(
                "helper-management", isDirectory: true))
        let io = MockHelperEnvironmentIO()
        io.macos = "macOS 26.1"
        io.minOS = "26.0"
        let model = HelperEnvironmentModel(
            destinations: destinations, io: io, executor: executor, requireExecutor: true)
        model.redetect()
        return model
    }
}
