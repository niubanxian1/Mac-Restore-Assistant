import XCTest
@testable import DeviceCapturePrototype

final class R11_3SafetyTests: XCTestCase {
    private func temporaryLease() -> (RestoreProcessLease, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r113-lease-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("slot.lease")
        return (RestoreProcessLease(
            lockURL: url, requiresProtectedParent: false,
            launchGrace: 0, checkOrphanCfgutil: false), url)
    }

    func testUnknownTransactionPersistsAndBlocksNewRestore() throws {
        let (lease, url) = temporaryLease()
        XCTAssertTrue(lease.writeInProgress(backend: .prewarm, operation: .restore))
        lease.release()
        XCTAssertTrue(lease.hasUnknownTransaction())
        Thread.sleep(forTimeInterval: 1.1)
        let second = RestoreProcessLease(
            lockURL: url, requiresProtectedParent: false,
            launchGrace: 0, checkOrphanCfgutil: false)
        if case .unavailable(let reason) = second.acquire() {
            XCTAssertTrue(reason.contains("UNKNOWN"))
        } else {
            XCTFail("UNKNOWN transaction must block Restore on startup")
        }
        XCTAssertTrue(second.hasUnknownTransaction())
        XCTAssertTrue(second.acknowledgeUnknownTransaction())
        XCTAssertEqual(second.acquire(), .acquired)
        second.release()
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    func testCorruptTransactionIsUnknownAndNotAutoCleared() throws {
        let (_, url) = temporaryLease()
        let marker = URL(fileURLWithPath: url.path + ".inprogress")
        try Data("{broken".utf8).write(to: marker)
        let lease = RestoreProcessLease(
            lockURL: url, requiresProtectedParent: false,
            launchGrace: 0, checkOrphanCfgutil: false)
        if case .unavailable = lease.acquire() {} else {
            XCTFail("corrupt transaction must fail closed")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(lease.acknowledgeUnknownTransaction() == false)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    func testProcessIdentityGuardRejectsDrift() throws {
        guard let identity = ProcessStartIdentity.current() else {
            XCTFail("cannot read own identity"); return
        }
        XCTAssertEqual(ProcessIdentityGuard.decision(expected: identity), .matches)
        let reused = ProcessStartIdentity(
            pid: identity.pid, startSeconds: identity.startSeconds + 1,
            startMicroseconds: identity.startMicroseconds,
            executablePath: identity.executablePath, uid: identity.uid)
        if case .mismatch = ProcessIdentityGuard.decision(expected: reused) {} else {
            XCTFail("start-time drift must reject signal")
        }
        let wrongUID = ProcessStartIdentity(
            pid: identity.pid, startSeconds: identity.startSeconds,
            startMicroseconds: identity.startMicroseconds,
            executablePath: identity.executablePath, uid: identity.uid &+ 1)
        if case .mismatch = ProcessIdentityGuard.decision(expected: wrongUID) {} else {
            XCTFail("uid drift must reject signal")
        }
    }

    func testPseudonymousBoardKeyIsStableAndNotFullECID() {
        let salt = Data(repeating: 0x5A, count: 32)
        let a = ECIDHistorySaltStore.boardPseudonym(
            ecidCanonicalHex: "0012682E0CFB401E", salt: salt)
        let b = ECIDHistorySaltStore.boardPseudonym(
            ecidCanonicalHex: "0012682E0CFB401E", salt: salt)
        XCTAssertEqual(a, b)
        XCTAssertEqual(a?.count, 16)
        XCTAssertNotEqual(a, "0012682E0CFB401E")
        let other = ECIDHistorySaltStore.boardPseudonym(
            ecidCanonicalHex: "0012682E0CFB401F", salt: salt)
        XCTAssertNotEqual(a, other)
    }

    func testPostRestoreObservationActuallyAwaitsAndSummarizes() async throws {
        let config = PostRestoreObservationConfiguration(
            windowSeconds: 0.12, pollIntervalSeconds: 0.02)
        let observation = PostRestoreObservation(
            configuration: config,
            environment: PostRestoreObservation.Environment(
                readPorts: { date in
                    PostRestorePortReadResult.success([
                        PostRestorePortObservation(
                            portKey: "p1", displayName: "USB", mode: .connected)
                    ], at: date)
                },
                nap: { _ in },
                now: { Date() }))
        let summary = await observation.start().value
        XCTAssertGreaterThan(summary.sampleCount, 0)
        XCTAssertGreaterThanOrEqual(summary.elapsedSeconds, 0)
    }

    func testUIAndManagerGuardContracts() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let firmware = try String(contentsOf: root.appendingPathComponent(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift"),
            encoding: .utf8)
        XCTAssertTrue(firmware.contains("|| isRestoreTaskActive"))
        let manager = try String(contentsOf: root.appendingPathComponent(
            "Sources/DeviceCapturePrototype/PrewarmBundleManager.swift"),
            encoding: .utf8)
        XCTAssertTrue(manager.contains("@MainActor"))
        XCTAssertTrue(manager.contains("ActiveOperationCoordinator.shared.isBusy"))
        let nav = try String(contentsOf: root.appendingPathComponent(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift"),
            encoding: .utf8)
        XCTAssertTrue(nav.contains("if autoNavigationPaused || navigation.viewedPortKey != nil"))
        let tools = try String(contentsOf: root.appendingPathComponent(
            "Sources/DeviceCapturePrototype/R11ProductionTools.swift"), encoding: .utf8)
        XCTAssertTrue(tools.contains("await task?.value"))
        XCTAssertTrue(tools.contains("running = false"))
        XCTAssertTrue(tools.contains("boardPseudonym"))
    }
}
