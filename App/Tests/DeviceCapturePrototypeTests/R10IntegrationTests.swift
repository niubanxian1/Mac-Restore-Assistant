import Foundation
import XCTest
@testable import DeviceCapturePrototype

@MainActor
final class R10IntegrationTests: XCTestCase {
    func testEligibilityIsStandardAndDeepForAppleSiliconOnlyErase() {
        XCTAssertTrue(PrewarmRestoreEligibility.allows(
            cpid: 0x8112, operation: .restore, isDeep: false))
        XCTAssertTrue(PrewarmRestoreEligibility.allows(
            cpid: 0x8112, operation: .restore, isDeep: true))
        XCTAssertFalse(PrewarmRestoreEligibility.allows(
            cpid: 0x8012, operation: .restore, isDeep: false))
        XCTAssertTrue(PrewarmRestoreEligibility.allows(
            cpid: 0x8112, operation: .revive, isDeep: true))
        XCTAssertFalse(PrewarmRestoreEligibility.allows(
            cpid: 0, operation: .restore, isDeep: true))
    }

    func testPrewarmStorageUsesZeroSpaceCachesPath() {
        XCTAssertEqual(
            PrewarmBundleManager.shared.storageRootURL.lastPathComponent,
            "PrewarmBundles")
        XCTAssertTrue(
            PrewarmBundleManager.shared.storageRootURL.path
                .contains("/Library/Caches/com.mra.devicecontrol/PrewarmBundles"))
        XCTAssertEqual(
            PrewarmEnginePreferences.enabledKey,
            "ui.prewarmEngineEnabled")
    }

    func testDFUSynchronousClearAndFirstPermissionActivationSources() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let models = try String(
            contentsOf: root.appendingPathComponent(
                "Sources/DeviceCapturePrototype/Models.swift"),
            encoding: .utf8)
        XCTAssertTrue(models.contains("clearStaleDFUConfirmationIfNeeded"))
        XCTAssertTrue(models.contains("DFU 已断开 · 确认状态已清除"))
        let firstRun = try String(
            contentsOf: root.appendingPathComponent(
                "Sources/DeviceCapturePrototype/FirstRunSetupView.swift"),
            encoding: .utf8)
        XCTAssertTrue(firstRun.contains("installAndAuthorize"))
        XCTAssertTrue(firstRun.contains("activate(ignoringOtherApps: true)"))
        XCTAssertFalse(firstRun.contains(".level = .floating"))
    }

    func testConfirmedDFUFeedbackClearsWhenTargetDisappears() {
        let calibration = CalibrationStore(
            testingDocument: CalibrationDocument(
                models: [], ports: [], selectedPort: ""),
            hostModel: "MacTest,1",
            builtInLayout: nil)
        let model = DeviceControlModel(
            calibration: calibration,
            livePorts: [],
            helperAvailable: false,
            persistPortSelection: false,
            startLiveWork: false)
        model.feedback = ControlFeedback(
            title: "已确认进入 DFU · 同一设备",
            detail: "test",
            tone: .success)
        model.applyObservationResult(.success([]))
        XCTAssertEqual(model.feedback.title, "DFU 已断开 · 确认状态已清除")
    }

    func testHelperTerminalAndManifestSourceContracts() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let helper = try String(contentsOf: root.appendingPathComponent(
            "Helpers/MRADeepRestoreHelper/main.m"), encoding: .utf8)
        XCTAssertTrue(helper.contains(#"@"terminal": @(terminal)"#))
        XCTAssertTrue(helper.contains("buildManifestSHA256"))
        XCTAssertTrue(helper.contains("expected-prewarm-build-manifest-sha256"))
        XCTAssertTrue(helper.contains("prewarm_bundle_mutation"))
        XCTAssertFalse(helper.contains(#"operation caseInsensitiveCompare:@"Restore"]"#))
        let mutation = DeepRestoreHelperJSONL.decode(
            line: #"{"event":"prewarm_bundle_mutation","reason":"BUILD_MANIFEST_CHANGED"}"#)
        XCTAssertEqual(mutation, .prewarmBundleMutation(reason: "BUILD_MANIFEST_CHANGED"))
    }

    func testFallbackPolicyRequiresPreDeviceBoundary() {
        XCTAssertTrue(PrewarmFallbackPolicy.shouldRetryOfficial(
            preDeviceFallbackAllowed: true,
            isCurrent: true,
            launchPermitted: true))
        XCTAssertFalse(PrewarmFallbackPolicy.shouldRetryOfficial(
            preDeviceFallbackAllowed: false,
            isCurrent: true,
            launchPermitted: true))
        XCTAssertFalse(PrewarmFallbackPolicy.shouldRetryOfficial(
            preDeviceFallbackAllowed: true,
            isCurrent: false,
            launchPermitted: true))
        XCTAssertFalse(PrewarmFallbackPolicy.shouldRetryOfficial(
            preDeviceFallbackAllowed: true,
            isCurrent: true,
            launchPermitted: false))
    }

    func testDeepPrewarmReaderLockSource() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let session = try String(contentsOf: root.appendingPathComponent(
            "Sources/DeviceCapturePrototype/DeepRestoreSession.swift"), encoding: .utf8)
        // R11.31.7：深度诊断的缓存占用升级为跨进程共享锁。守卫必须
        // 在诊断会话存续期间持有，并在所有退出路径上显式释放（defer）。
        XCTAssertTrue(session.contains("PrewarmCacheReadGuard.begin("))
        XCTAssertTrue(session.contains("prewarmReadGuard?.end()"))
        XCTAssertTrue(session.contains("holdsPrewarmReader"))
        XCTAssertTrue(session.contains("cleanupAfterStartRefusal"))
        XCTAssertTrue(session.contains("DeepRestoreSessionRegistry.end(identifier)"))
    }

    func testPrewarmProgressTailSource() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let routing = try String(contentsOf: root.appendingPathComponent(
            "Sources/DeviceCapturePrototype/PrewarmEngineRouting.swift"), encoding: .utf8)
        XCTAssertTrue(routing.contains("progressTail"))
        XCTAssertTrue(routing.contains("onUpdate"))
    }

    func testHelperMutationInvalidatesSession() {
        let event = DeepRestoreHelperJSONL.decode(
            line: #"{"event":"prewarm_bundle_mutation","reason":"BUNDLE_CHANGED"}"#)
        XCTAssertEqual(event, .prewarmBundleMutation(reason: "BUNDLE_CHANGED"))
        let manager = PrewarmBundleManager.shared
        manager.invalidate(bundleKey: "pm-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", reason: "BUNDLE_CHANGED")
        XCTAssertTrue(manager.invalidatedBundleKeys.contains("pm-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"))
    }

    func testP1P3SourceContracts() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let manager = try String(contentsOf: root.appendingPathComponent(
            "Sources/DeviceCapturePrototype/PrewarmBundleManager.swift"), encoding: .utf8)
        XCTAssertTrue(manager.contains("fsyncFile"))
        XCTAssertTrue(manager.contains("fsyncDirectory"))
        XCTAssertTrue(manager.contains("cleanupOrphanTempRoot"))
        XCTAssertTrue(manager.contains("PrewarmTempRegistry"))
        let checker = try String(contentsOf: root.appendingPathComponent(
            "Sources/DeviceCapturePrototype/PrewarmIntegrityChecker.swift"), encoding: .utf8)
        XCTAssertTrue(checker.contains("currentSchemaVersion = 2"))
        XCTAssertTrue(checker.contains("verifyQuick"))
    }

    func testP2SourceContracts() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = { (name: String) in
            try String(contentsOf: root.appendingPathComponent(
                "Sources/DeviceCapturePrototype/\(name)"), encoding: .utf8)
        }
        let settings = try source("PrewarmEngineSettingsView.swift")
        XCTAssertTrue(settings.contains("removeAsync"))
        XCTAssertTrue(settings.contains("confirmationDialog"))
        XCTAssertTrue(settings.contains("r10-prewarm-release-all-confirm"))
        XCTAssertFalse(settings.contains("prewarm.remove(bundleKey:"))
        let inline = try source("FirmwareRestoreWorkspaceView.swift")
        XCTAssertTrue(inline.contains("removeAsync"))
        XCTAssertFalse(inline.contains("prewarm.remove(bundleKey:"))
        let routing = try source("PrewarmEngineRouting.swift")
        XCTAssertTrue(routing.contains("progressTail"))
        XCTAssertTrue(routing.contains("lastPreDeviceFallbackAllowed"))
        let runner = try source("PrewarmRestoreRunner.swift")
        XCTAssertTrue(runner.contains("SIGKILL"))
        let model = try source("RestoreWorkspaceModel.swift")
        XCTAssertTrue(model.contains("lastPreDeviceFallbackAllowed"))
        XCTAssertFalse(model.contains("lastFallbackSuggested"))
    }

    func testPrewarmRouteFallsBackWhenNoVerifiedBundleExists() async throws {
        // No bundle is created in this isolated test; resolution must return nil
        // so callers continue with the official cfgutil engine.
        let fake = FileManager.default.temporaryDirectory
            .appendingPathComponent("does-not-exist-\(UUID()).ipsw")
        let result = await PrewarmEngineRouting.resolveBundleURL(
            ipswURL: fake,
            cpid: 0x8112,
            operation: .restore,
            isDeep: false,
            expectedBuildManifestSHA256: String(repeating: "0", count: 64))
        XCTAssertNil(result)
    }
}


extension R10IntegrationTests {
    func testTerminalFlagIsRequiredForProtocolSuccess() {
        let falseTerminal = DeepRestoreHelperJSONL.decode(
            line: #"{"event":"terminal","seq":1,"status":"Successful","terminal":false}"#)
        XCTAssertEqual(falseTerminal, .unknown(kind: "terminal_without_true"))
        let trueTerminal = DeepRestoreHelperJSONL.decode(
            line: #"{"event":"terminal","seq":1,"status":"Successful","terminal":true}"#)
        XCTAssertEqual(trueTerminal, .terminal(sequence: 1, status: "Successful"))
    }

    func testDeepRunnerDoesNotLatchFinalSuccessWithoutTerminal() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("r101-deep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = directory.appendingPathComponent("fake-helper.sh")
        let script = """
        #!/bin/sh
        printf '%s\\n' '{"event":"final","deviceResult":"success","interrupted":false,"logBytes":0}'
        exit 0
        """
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let request = DeepRestoreHelperRequest(
            helperURL: helper,
            ipswURL: directory.appendingPathComponent("fake.ipsw"),
            logURL: directory.appendingPathComponent("raw.log"),
            outputDirectoryURL: directory,
            sessionSaltHex: String(repeating: "0", count: 32),
            fingerprint: String(repeating: "a", count: 64),
            cpid: 0x8112,
            bdid: 0x0028,
            terminalTimeoutSeconds: 1,
            drainTimeoutSeconds: 1,
            operation: .eraseRestore)
        let outcome = await DeepRestoreHelperRunner().run(
            request: request, onEvent: { _ in }, onChildLaunched: { _ in })
        XCTAssertNil(outcome.terminalDeviceResult,
                     "final.deviceResult must not substitute for terminal")
        XCTAssertNotEqual(outcome.deviceResult, .success)
    }
}
