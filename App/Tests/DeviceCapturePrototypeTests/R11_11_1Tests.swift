import Foundation
import XCTest
@testable import DeviceCapturePrototype

final class R11_11_1Tests: XCTestCase {
    func testDisplayedTailIsExactlyLastTwoHundredOrderedLines() {
        let lines = (1...250).map(String.init)
        let displayed = RestoreTailPresentation.displayed(lines)
        XCTAssertEqual(displayed.count, 200)
        XCTAssertEqual(displayed.first, "51")
        XCTAssertEqual(displayed.last, "250")
        XCTAssertEqual(displayed, (51...250).map(String.init))
    }

    func testASRETARequiresStrictlyGreaterThanFivePercentAndDebounce() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        var policy = RestoreProgressPolicy(mode: .mRestore)
        policy.start(now: start)
        policy.observeASR(percent: 5, now: start)
        XCTAssertNil(policy.asrETASeconds(at: start.addingTimeInterval(10)))
        policy.observeASR(percent: 6, now: start.addingTimeInterval(1))
        XCTAssertNil(policy.asrETASeconds(at: start.addingTimeInterval(2)))
        let ready = policy.asrETASeconds(at: start.addingTimeInterval(7))
        XCTAssertNotNil(ready)
        XCTAssertGreaterThan(ready ?? 0, 0)
    }
}

final class R11_11_4Tests: XCTestCase {
    func testDefaultFollowRetainsPortWhenSelectionBecomesEmpty() {
        XCTAssertEqual(
            RestoreTerminalFollowPolicy.effectivePortKey(
                selectedLiveKey: "",
                selectedTargetPortKey: "port-B",
                retainedPortKey: "port-A"),
            "port-A")
        XCTAssertEqual(
            RestoreTerminalFollowPolicy.effectivePortKey(
                selectedLiveKey: "port-B",
                selectedTargetPortKey: "port-B",
                retainedPortKey: "port-A"),
            "port-B")
        XCTAssertEqual(
            RestoreTerminalFollowPolicy.effectivePortKey(
                selectedLiveKey: "",
                selectedTargetPortKey: nil,
                retainedPortKey: "port-A"),
            "port-A")
    }
}

final class R11_12TransactionTests: XCTestCase {
    func testPerAttemptUnknownSurvivesOtherAttemptSuccess() throws {
        let lease = RestoreProcessLease(
            lockURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("r1112-tx-\(UUID().uuidString)"),
            checkOrphanCfgutil: false)
        defer { lease.release() }
        let a = UUID()
        let b = UUID()
        XCTAssertTrue(lease.writeInProgress(attemptID: a))
        XCTAssertTrue(lease.writeInProgress(attemptID: b))
        XCTAssertTrue(lease.hasUnknownTransaction())
        XCTAssertTrue(lease.clearInProgress(attemptID: a))
        XCTAssertTrue(lease.hasUnknownTransaction(),
                      "B unknown/b transaction must survive A success")
        XCTAssertTrue(lease.clearInProgress(attemptID: b))
        XCTAssertFalse(lease.hasUnknownTransaction())
    }

    func testLegacySingleMarkerStillCountsAsUnknown() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("r1112-legacy-\(UUID().uuidString)")
        let lease = RestoreProcessLease(lockURL: url, checkOrphanCfgutil: false)
        defer { lease.release() }
        XCTAssertTrue(FileManager.default.createFile(
            atPath: url.path + ".inprogress", contents: Data("x".utf8)))
        XCTAssertTrue(lease.hasUnknownTransaction())
        XCTAssertTrue(lease.clearInProgress())
        XCTAssertFalse(lease.hasUnknownTransaction())
    }
}

private final class R1112PrewarmRunnerSpy: PrewarmRestoreExecuting, @unchecked Sendable {
    var onLine: (@Sendable (String) -> Void)?
    var onProcessLaunched: (@Sendable () -> Void)?
    var onStderrLine: (@Sendable (String) -> Void)?
    var runCount = 0
    func run(request: PrewarmRestoreRequest) async -> PrewarmRestoreOutcome {
        runCount += 1
        try? Data("prewarm log\n".utf8).write(to: request.logURL)
        return PrewarmRestoreOutcome(
            status: .succeeded,
            fallbackSuggested: false,
            terminalStatus: "Successful",
            exitCode: 0,
            interrupted: false,
            malformedLineCount: 0,
            asyncRestoreStarted: false,
            bundleUnchanged: true,
            diagnostics: ["FAKE_TERMINAL"])
    }
    func terminateChild() {}
}

private final class R1119RefusingPrewarmRunner: PrewarmRestoreExecuting, @unchecked Sendable {
    var onLine: (@Sendable (String) -> Void)?
    var onProcessLaunched: (@Sendable () -> Void)?
    var onStderrLine: (@Sendable (String) -> Void)?
    func run(request: PrewarmRestoreRequest) async -> PrewarmRestoreOutcome {
        PrewarmRestoreOutcome(
            status: .refused, fallbackSuggested: true, terminalStatus: nil,
            exitCode: 2, interrupted: false, malformedLineCount: 0,
            asyncRestoreStarted: false, bundleUnchanged: nil,
            diagnostics: ["HELPER_REFUSED:PREWARM_BUNDLE_NOT_FOUND"])
    }
    func terminateChild() {}
}

private final class R1120DirectoryObservingRunner: PrewarmRestoreExecuting, @unchecked Sendable {
    var onLine: (@Sendable (String) -> Void)?
    var onProcessLaunched: (@Sendable () -> Void)?
    var onStderrLine: (@Sendable (String) -> Void)?
    var directoryExistedDuringRun = false
    var logURL: URL?
    func run(request: PrewarmRestoreRequest) async -> PrewarmRestoreOutcome {
        logURL = request.logURL
        directoryExistedDuringRun = FileManager.default.fileExists(
            atPath: request.logURL.deletingLastPathComponent().path)
        return PrewarmRestoreOutcome(
            status: .refused, fallbackSuggested: true, terminalStatus: nil,
            exitCode: 2, interrupted: false, malformedLineCount: 0,
            asyncRestoreStarted: false, bundleUnchanged: nil,
            diagnostics: ["HELPER_REFUSED:PREWARM_BUNDLE_NOT_FOUND"])
    }
    func terminateChild() {}
}

private final class R1119FallbackEngine: RestoreEngineRunning, @unchecked Sendable {
    var isRunning = false
    var cancellationGraceExpired = false
    var recordedOperation: RestoreOperation?
    func run(
        request: CfgutilRestoreRequest,
        launchPermitted: @escaping @MainActor () -> Bool,
        onUpdate: (@MainActor (RestoreOutputSnapshot) -> Void)?
    ) async -> CfgutilRestoreRunResult {
        recordedOperation = request.operation
        return CfgutilRestoreRunResult(
            outcome: .success, exitCode: 0, stdoutURL: nil, stderrURL: nil,
            stdoutSHA256: "", stderrSHA256: "", tailComplete: true,
            cancellationRequested: false, forcedKill: false,
            snapshot: RestoreOutputSnapshot(),
            lifecycle: RestoreLifecycleTimes(
                userConfirmed: RestoreLifecycleClock.now()),
            sentSignals: [], rawEvidence: .notSavedByChoice)
    }
    func cancel() {}
    func forceKill() {}
}

@MainActor
final class R11_12PrewarmLogTests: XCTestCase {
    func testPrimaryPrewarmPreDeviceFailureKeepsTempDirDuringRun() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r1120-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let helper = root.appendingPathComponent("helper")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let bundle = root.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let spy = R1120DirectoryObservingRunner()
        let engine = PrewarmRestoreEngine(
            helperURL: helper, bundleURL: bundle, outputDirectory: nil,
            targetCPID: 0x8112, targetBDID: 0x28,
            expectedBuildManifestSHA256: "", runner: spy)
        let request = CfgutilRestoreRequest(
            taskID: UUID(), executableURL: URL(fileURLWithPath: "/usr/bin/true"),
            ipswURL: root.appendingPathComponent("fake.ipsw"),
            targetECID: 1, canonicalECID: "0x0000000000000001",
            targetCPID: 0x8112, operation: .restore, outputDirectory: nil)
        let result = await engine.run(
            request: request, launchPermitted: { true }, onUpdate: nil)
        XCTAssertTrue(spy.directoryExistedDuringRun)
        XCTAssertEqual(result.outcome, .failure)
        let dir = try XCTUnwrap(spy.logURL?.deletingLastPathComponent())
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    func testPrewarmWhitelistFailureFallsBackWithSameReviveOperation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r1119-fallback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let helper = root.appendingPathComponent("helper")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let bundle = root.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let fallback = R1119FallbackEngine()
        var reason: String?
        let engine = PrewarmRestoreEngine(
            helperURL: helper, bundleURL: bundle, outputDirectory: root,
            targetCPID: 0x8112, targetBDID: 0x28,
            expectedBuildManifestSHA256: "",
            runner: R1119RefusingPrewarmRunner(),
            fallbackEngine: fallback,
            onFallbackToOfficial: { reason = $0 })
        let request = CfgutilRestoreRequest(
            taskID: UUID(), executableURL: URL(fileURLWithPath: "/usr/bin/true"),
            ipswURL: root.appendingPathComponent("fake.ipsw"),
            targetECID: 1, canonicalECID: "0x0000000000000001",
            targetCPID: 0x8112, operation: .revive, outputDirectory: root)
        let result = await engine.run(
            request: request, launchPermitted: { true }, onUpdate: nil)
        XCTAssertEqual(fallback.recordedOperation, .revive)
        XCTAssertEqual(result.outcome, .success)
        XCTAssertTrue(reason?.contains("PREWARM_BUNDLE_NOT_FOUND") == true)
    }

    func testUnknownTransactionsCanExcludeActiveAttempt() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r1119-lease-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lease = RestoreProcessLease(
            lockURL: root.appendingPathComponent("slot.lease"),
            checkOrphanCfgutil: false)
        defer { _ = lease.clearInProgress(); lease.release() }
        let active = UUID()
        let other = UUID()
        XCTAssertTrue(lease.writeInProgress(attemptID: active))
        XCTAssertFalse(lease.hasUnknownTransaction(excluding: [active]))
        XCTAssertTrue(lease.writeInProgress(attemptID: other))
        XCTAssertTrue(lease.hasUnknownTransaction(excluding: [active]))
        XCTAssertFalse(lease.hasUnknownTransaction(excluding: [active, other]))
        XCTAssertTrue(lease.clearInactiveUnknownTransactions(
            activeAttemptIDs: [active]))
        XCTAssertTrue(lease.hasUnknownTransaction(excluding: []))
    }
    func testPrewarmEngineExposesHelperLogForStandardArchive() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r1112-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let helper = root.appendingPathComponent("helper")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let bundle = root.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let spy = R1112PrewarmRunnerSpy()
        let engine = PrewarmRestoreEngine(
            helperURL: helper, bundleURL: bundle, outputDirectory: root,
            targetCPID: 0x8112, targetBDID: 0x28,
            expectedBuildManifestSHA256: "", runner: spy)
        let request = CfgutilRestoreRequest(
            taskID: UUID(), executableURL: URL(fileURLWithPath: "/usr/bin/true"),
            ipswURL: root.appendingPathComponent("fake.ipsw"),
            targetECID: 1, canonicalECID: "0x0000000000000001",
            targetCPID: 0x8112, operation: .restore, outputDirectory: root)
        let result = await engine.run(
            request: request, launchPermitted: { true }, onUpdate: nil)
        XCTAssertEqual(spy.runCount, 1)
        XCTAssertEqual(result.stdoutURL?.lastPathComponent, "stdout.raw")
        XCTAssertEqual(result.stderrURL?.lastPathComponent, "stderr.raw")
        XCTAssertTrue(result.tailComplete)
        XCTAssertEqual(result.rawEvidence.status, .complete)
        XCTAssertEqual(result.rawEvidence.stdoutURL?.lastPathComponent, "stdout.raw")
        XCTAssertEqual(result.rawEvidence.stderrURL?.lastPathComponent, "stderr.raw")
    }
    func testPrewarmCancelAndForceKillFlagsAreReal() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r1119-kill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let helper = root.appendingPathComponent("helper")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let bundle = root.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let spy = R1112PrewarmRunnerSpy()
        let engine = PrewarmRestoreEngine(
            helperURL: helper, bundleURL: bundle, outputDirectory: nil,
            targetCPID: 0x8112, targetBDID: 0x28,
            expectedBuildManifestSHA256: "", runner: spy)
        engine.cancel()
        engine.forceKill()
        let request = CfgutilRestoreRequest(
            taskID: UUID(), executableURL: URL(fileURLWithPath: "/usr/bin/true"),
            ipswURL: root.appendingPathComponent("fake.ipsw"),
            targetECID: 1, canonicalECID: "0x0000000000000001",
            targetCPID: 0x8112, operation: .revive, outputDirectory: nil)
        let result = await engine.run(
            request: request, launchPermitted: { true }, onUpdate: nil)
        XCTAssertTrue(result.cancellationRequested)
        XCTAssertTrue(result.forcedKill)
        XCTAssertFalse(result.sentSignals.isEmpty)
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("MRA-Prewarm-\(request.taskID.uuidString)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
    }

}
