import XCTest
@testable import DeviceCapturePrototype

final class R11_4SafetyTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }
    private func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testUnknownAndCanceledOutcomesNeverClearMarker() {
        XCTAssertFalse(RestoreTransactionTerminalPolicy.shouldClear(nil))
        XCTAssertFalse(RestoreTransactionTerminalPolicy.shouldClear(.unknown))
        XCTAssertFalse(RestoreTransactionTerminalPolicy.shouldClear(.canceled))
        XCTAssertTrue(RestoreTransactionTerminalPolicy.shouldClear(.success))
        XCTAssertTrue(RestoreTransactionTerminalPolicy.shouldClear(.failure))
    }

    func testDeepNoTerminalAndSignalsNeverClearMarker() {
        for exit in [DeepRestoreHelperExit.noTerminal, .terminated, .unknown, .deviceSuccess] {
            XCTAssertFalse(RestoreTransactionTerminalPolicy.shouldClear(
                exit: exit, terminalDeviceResult: nil), "\(exit)")
        }
        XCTAssertTrue(RestoreTransactionTerminalPolicy.shouldClear(
            exit: .deviceFailure, terminalDeviceResult: nil))
        XCTAssertTrue(RestoreTransactionTerminalPolicy.shouldClear(
            exit: .deviceSuccess, terminalDeviceResult: .success))
        XCTAssertTrue(RestoreTransactionTerminalPolicy.shouldClear(
            exit: .refused, terminalDeviceResult: nil))
        XCTAssertTrue(RestoreTransactionTerminalPolicy.shouldClear(
            exit: .frameworkError, terminalDeviceResult: nil))
    }

    func testThreeBackendsPersistUnknownMarkerAndBlockUntilAck() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("r114-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        for backend in [RestoreTransactionRecord.Backend.cfgutil,
                        .prewarm, .deepHelper] {
            let lock = rootURL.appendingPathComponent("\(backend.rawValue).lease")
            let lease = RestoreProcessLease(
                lockURL: lock, requiresProtectedParent: false,
                launchGrace: 0, checkOrphanCfgutil: false)
            XCTAssertTrue(lease.writeInProgress(backend: backend))
            XCTAssertTrue(lease.hasUnknownTransaction())
            lease.release()
            let second = RestoreProcessLease(
                lockURL: lock, requiresProtectedParent: false,
                launchGrace: 0, checkOrphanCfgutil: false)
            if case .unavailable(let reason) = second.acquire() {
                XCTAssertTrue(reason.contains("UNKNOWN"))
            } else { XCTFail("\(backend) must block") }
            XCTAssertTrue(second.hasUnknownTransaction())
            XCTAssertTrue(second.acknowledgeUnknownTransaction())
            XCTAssertEqual(second.acquire(), .acquired)
            second.release()
        }
        try? FileManager.default.removeItem(at: rootURL)
    }

    func testUnknownBannerHasExplicitTwoStepAck() throws {
        let text = try source("Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        XCTAssertTrue(text.contains("上次刷机状态未知，已禁止新刷机"))
        XCTAssertTrue(text.contains("showUnknownAckConfirmation"))
        XCTAssertTrue(text.contains("acknowledgeUnknownRestoreTransaction()"))
        XCTAssertTrue(text.contains("r11-unknown-ack-button"))
        let model = try source("Sources/DeviceCapturePrototype/RestoreWorkspaceModel.swift")
        XCTAssertTrue(model.contains("RestoreTransactionTerminalPolicy.shouldClear"))
        XCTAssertTrue(model.contains("unknownRestoreTransactionLocked = true"))
        XCTAssertFalse(model.contains("private func releaseLeaseShare() {\n        leaseShareCount = max(0, leaseShareCount - 1)\n        guard leaseShareCount == 0 else { return }\n        processLease.clearInProgress()"))
    }

    func testHistoryPanelObservesStoreAndRefreshesOnAppear() throws {
        let text = try source("Sources/DeviceCapturePrototype/R11ProductionTools.swift")
        XCTAssertTrue(text.contains("@ObservedObject private var store = DeepRestoreHistoryStore.shared"))
        XCTAssertTrue(text.contains("store.refresh()"))
        XCTAssertTrue(text.contains(".onChange(of: store.records)"))
        XCTAssertTrue(text.contains("boardPseudonym"))
    }

    func testThreeRestorePathsUseGuardedSignals() throws {
        let cfg = try source("Sources/DeviceCapturePrototype/CfgutilRestoreEngine.swift")
        let pre = try source("Sources/DeviceCapturePrototype/PrewarmRestoreRunner.swift")
        let deep = try source("Sources/DeviceCapturePrototype/DeepRestoreHelperRunner.swift")
        XCTAssertFalse(cfg.contains("kill(process.processIdentifier, SIGKILL)"))
        XCTAssertFalse(pre.contains("kill(process.processIdentifier, SIGKILL)"))
        XCTAssertFalse(deep.contains("process.terminate()"))
        XCTAssertTrue(pre.contains("ProcessIdentityGuard.signalIfSafe"))
        XCTAssertTrue(deep.contains("ProcessIdentityGuard.signalIfSafe"))
        let lease = try source("Sources/DeviceCapturePrototype/RestoreProcessLease.swift")
        XCTAssertTrue(lease.contains("AMRestore"))
        XCTAssertTrue(lease.contains("mra-deep-restore-helper"))
        XCTAssertTrue(lease.contains("configurator.xpc.DeviceService"))
        let tx = try source("Sources/DeviceCapturePrototype/RestoreTransaction.swift")
        XCTAssertTrue(tx.contains("O_DIRECTORY"))
        XCTAssertTrue(tx.contains("fsync(parentFD)"))
    }
}
