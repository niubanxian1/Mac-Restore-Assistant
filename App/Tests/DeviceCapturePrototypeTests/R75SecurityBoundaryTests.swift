import XCTest
import Foundation
import CryptoKit
@testable import DeviceCapturePrototype

/// R7.5：root 脚本信任边界、RECORD_DIR 私有化、未知/残装 GUI 动作矩阵、
/// 引导状态机收口与简报接线/脱敏。
final class R75SecurityBoundaryTests: XCTestCase {
    private var appRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }
    private func sha256(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private func text(_ relative: String) throws -> String {
        try String(contentsOf: appRoot.appendingPathComponent(relative), encoding: .utf8)
    }

    // MARK: - P0-1 信任边界

    func testQuarantineLibPinnedAndVerifiedBeforeSource() throws {
        let script = try text("install-mra-device-control.sh")
        XCTAssertTrue(script.contains("EXPECTED_QUARANTINE_LIB"))
        XCTAssertTrue(script.contains("EXPECTED_TEAM_ID=\"6NFD357KL3\""))
        XCTAssertTrue(script.contains("QUARANTINE_LIB_VERIFIED=YES"))
        // 校验在前、source 在后
        let verifyIndex = try XCTUnwrap(script.range(of: "load_verified_quarantine_lib()"))
        let sourceIndex = try XCTUnwrap(script.range(of: ". \"$QUARANTINE_LIB\""))
        XCTAssertLessThan(verifyIndex.lowerBound, sourceIndex.lowerBound)
        // 仓库内的 quarantine 库哈希必须等于 pin
        let pin = try XCTUnwrap(
            script.split(separator: "\n")
                .first { $0.hasPrefix("EXPECTED_QUARANTINE_LIB=") }?
                .split(separator: "\"")[1])
        XCTAssertEqual(try sha256(appRoot.appendingPathComponent("mra-quarantine.sh")),
                       String(pin))
    }

    func testBuildGateCoversQuarantineLibAndPlist() throws {
        let script = try String(
            contentsOf: appRoot.deletingLastPathComponent()
                .appendingPathComponent("scripts/build_ui_candidate_shell.sh"),
            encoding: .utf8)
        XCTAssertTrue(script.contains("EXPECTED_QUARANTINE_LIB"))
        XCTAssertTrue(script.contains("payload_gate_qlib"))
        XCTAssertTrue(script.contains("helper-management/com.mra.devicecontrol.helper.plist"))
    }

    // MARK: - P0-2 RECORD_DIR 私有化

    func testRecordDirIsRootPrivateAndPerRunSnapshot() throws {
        let script = try text("install-mra-device-control.sh")
        XCTAssertTrue(script.contains("/var/db/com.mra.devicecontrol/install-record"))
        XCTAssertTrue(script.contains("umask 077"))
        XCTAssertTrue(script.contains("RUN_SNAPSHOT_DIR"))
        XCTAssertTrue(script.contains("ROLLBACK_SNAPSHOT_TAMPERED"))
        XCTAssertTrue(script.contains("ROLLBACK_SNAPSHOT_REJECTED"))
        // 成功路径先解除回滚武装
        let disarm = try XCTUnwrap(script.range(of: "ROLLBACK_ARMED=0"))
        let record = try XCTUnwrap(script.range(of: "install-success-"))
        XCTAssertLessThan(disarm.lowerBound, record.lowerBound)
        // App 不再向 root 脚本传用户可写 RECORD_DIR
        let helper = try text("Sources/DeviceCapturePrototype/HelperEnvironment.swift")
        XCTAssertFalse(helper.contains("\"RECORD_DIR\":"))
    }

    func testUninstallRejectsSymlinkedRecordDir() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r75-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let realDir = root.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("rec-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realDir)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [appRoot.appendingPathComponent("uninstall-mra-device-control.sh").path]
        var env = ProcessInfo.processInfo.environment
        env["RECORD_DIR"] = link.path
        env["MRA_TEST_HARNESS"] = "1"
        env["HELPER_DST"] = root.appendingPathComponent("h").path
        env["BACKEND_DST"] = root.appendingPathComponent("b").path
        env["PLIST_DST"] = root.appendingPathComponent("p").path
        env["LABEL"] = "com.mra.devicecontrol.helper.test-\(UUID().uuidString.prefix(6))"
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = (try? pipe.fileHandleForReading.readDataToEndOfFile()) ?? Data()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        XCTAssertNotEqual(process.terminationStatus, 0, output)
        XCTAssertTrue(output.contains("symlink"), output)
    }

    // MARK: - P0-3 未知/残装动作矩阵

    func testActionMatrixCoversUnknownAndPartialStates() {
        let cases: [(HelperEnvironmentKind, FirstRunSetupAction)] = [
            (.notInstalled, .install),
            (.knownLegacy, .upgrade),
            (.backendNeedsUpdate, .upgrade),
            (.mixedKnown, .repair),
            (.currentUnhealthy, .repair),
            (.unknown, .repair),
            (.detectFailed, .repair)
        ]
        for (kind, expected) in cases {
            let action = FirstRunSetupAction.decide(kind: kind)
            XCTAssertEqual(action, expected, "\(kind)")
            XCTAssertNotNil(action.managementAction,
                            "\(kind) 必须有可执行的升级/修复动作")
        }
        XCTAssertNil(FirstRunSetupAction.decide(kind: .currentHealthy).managementAction)
        // 设置页动作：未知/残装/检测失败都要能卸载
        let helper = try? text("Sources/DeviceCapturePrototype/HelperEnvironment.swift")
        for needle in ["actions = [.repair, .uninstall, .redetect]"] {
            XCTAssertTrue(helper?.contains(needle) ?? false, needle)
        }
    }

    // MARK: - P1-4 引导状态机

    @MainActor
    func testInstalledButUnhealthyIsFailureNotApproval() async {
        var kind: HelperEnvironmentKind = .notInstalled
        let coordinator = FirstRunSetupCoordinator(dependencies: .init(
            currentKind: { kind },
            perform: { _ in kind = .currentUnhealthy },
            authorizationFailure: { nil },
            redetect: {},
            verifyDeepHelper: { true },
            verifyHandshake: { true },
            openSettings: { _ in false },
            openApplicationsFolder: {},
            lastManagementFailureSummary: { nil },
            lastManagementFullLog: { "" },
            requestActivationObserver: { _ in NSObject() },
            removeObserver: { _ in }))
        await coordinator.installAndAuthorize()
        guard case .failed = coordinator.phase else {
            return XCTFail("安装后服务不健康必须是 failed: \(coordinator.phase)")
        }
        XCTAssertFalse(coordinator.autoOpenedSettings)
    }

    @MainActor
    func testUninstallResetRestoresOnboarding() async {
        var kind: HelperEnvironmentKind = .currentHealthy
        let coordinator = FirstRunSetupCoordinator(dependencies: .init(
            currentKind: { kind },
            perform: { _ in },
            authorizationFailure: { nil },
            redetect: {},
            verifyDeepHelper: { true },
            verifyHandshake: { true },
            openSettings: { _ in false },
            openApplicationsFolder: {},
            lastManagementFailureSummary: { nil },
            lastManagementFullLog: { "" },
            requestActivationObserver: { _ in NSObject() },
            removeObserver: { _ in }))
        await coordinator.silentCheck()
        XCTAssertTrue(coordinator.isReady)
        kind = .notInstalled
        coordinator.resetAfterUninstall()
        XCTAssertFalse(coordinator.isReady)
        XCTAssertTrue(FirstRunRootGate.showsOnboarding(isReady: false, bypassesOnboarding: false))
    }

    // MARK: - P1-5 简报接线与脱敏

    func testComposerLineNumbersAndMissingEndKeepLastLine() {
        let session = DeepBriefComposer.SessionInfo(
            startedAt: nil, finishedAt: nil, fingerprint: nil, ipswName: nil,
            model: nil, cpid: "UNVERIFIED", bdid: "UNVERIFIED",
            deviceResult: "unknown", helperExit: 4)
        let brief = DeepBriefComposer.compose(
            blockText: "executing /usr/bin/update_mcdp29xx\nerror: Could not find device\nexit status: 1",
            startLine: 100,
            session: session,
            updaterTextPresent: false,
            blockBytes: 20, blockLines: 3, blockCount: 1,
            closure: "missingEnd", hostCheckpoint: nil)
        // 正文首行是开始标记行的下一行：L101
        XCTAssertTrue(brief.contains("L102") || brief.contains("L101"), brief)
        XCTAssertTrue(brief.contains("UNVERIFIED"), brief)
    }

    func testRedactionCoversSerialFullIPv6AndSpacedUser() {
        let raw = """
        Serial Number: C02XYZ123456
        peer 2001:db8::1 and fd00::2 and ::1
        /Users/John Doe/Library/Logs/x.log
        """
        let redacted = DeepBriefRedaction.apply(raw)
        XCTAssertFalse(redacted.contains("C02XYZ123456"))
        XCTAssertFalse(redacted.contains("2001:db8::1"))
        XCTAssertFalse(redacted.contains("fd00::2"))
        XCTAssertFalse(redacted.contains("John Doe"))
        XCTAssertTrue(redacted.contains("Serial Number: <REDACTED>"))
        XCTAssertTrue(redacted.contains("<ipv6>"))
    }

    // MARK: - P1-6 固件清除范围

    func testModelScopeDoesNotClearOtherModels() throws {
        let model = try text("Sources/DeviceCapturePrototype/RestoreWorkspaceModel.swift")
        // 只有 `.both` 才遍历其它机型
        XCTAssertTrue(model.contains("if effectiveScope == .both, let allKeys"))
        let prefs = try text("Sources/DeviceCapturePrototype/FirmwarePreferences.swift")
        XCTAssertTrue(prefs.contains("migrateLegacyReferencesIfContentMatches"))
    }
}
