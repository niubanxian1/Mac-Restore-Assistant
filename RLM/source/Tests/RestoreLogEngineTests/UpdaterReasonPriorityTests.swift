import Foundation
import XCTest
@testable import RestoreLogEngine

final class UpdaterReasonPriorityTests: XCTestCase {
    func testActualEmptyDirectoryBeatsSecondarySandboxDenial() {
        let record = UpdaterOutputWatcher.CaptureRecord(
            sourcePath: "/tmp/updater_output-11111111-1111-1111-1111-111111111111",
            destPath: "/evidence/updater-output/x",
            completeness: .emptyDirectory,
            timingNote: "empty-se-or-dir",
            boundToSession: true,
            bindingState: .bound,
            bindingAuthority: "SESSION_UUID_NAME",
            quarantined: false,
            realUpdaterBodyCaptured: "NO")
        let snapshot = UpdaterOutputWatcher.Snapshot(
            earlyWatcherStarted: true,
            readyBarrierPassed: true,
            records: [record],
            attempted: true,
            failedReason: nil,
            sessionBytesCaptured: 0,
            dirsSeen: 1,
            stoppedAtCutoff: false,
            watchRoots: ["/tmp", "/Users/example/Library/Containers/x/Data/tmp"],
            unreadableWatchRoots: ["/Users/example/Library/Containers/x/Data/tmp"],
            watchRootReasons: ["/Users/example/Library/Containers/x/Data/tmp": "sandbox_inaccessible"])
        XCTAssertEqual(
            CaptureCoordinator.updaterReason(status: .emptyDirectory, snapshot: snapshot),
            "empty_directory")
    }

    func testNoHitStillReportsDeniedReason() {
        let snapshot = UpdaterOutputWatcher.Snapshot(
            earlyWatcherStarted: true,
            readyBarrierPassed: true,
            records: [],
            attempted: true,
            failedReason: nil,
            sessionBytesCaptured: 0,
            dirsSeen: 0,
            stoppedAtCutoff: false,
            watchRoots: ["/tmp", "/blocked"],
            unreadableWatchRoots: ["/blocked"],
            watchRootReasons: ["/blocked": "sandbox_inaccessible"])
        XCTAssertEqual(
            CaptureCoordinator.updaterReason(status: .miss, snapshot: snapshot),
            "sandbox_inaccessible")
    }
}

extension UpdaterReasonPriorityTests {
    func testExportedCoverageKeepsEmptyDirectoryWhenSecondaryRootIsDenied() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rlm-reason-export-\(UUID().uuidString)", isDirectory: true)
        let watch = root.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: watch, withIntermediateDirectories: true)
        // A regular file is not a directory; the additional root is unreadable.
        let blocked = root.appendingPathComponent("blocked-root")
        try Data("not-a-directory".utf8).write(to: blocked)
        let engine = CaptureCoordinator(
            backend: SimulatedLogCaptureBackend(),
            store: EvidenceStore(root: root.appendingPathComponent("Sessions", isDirectory: true)))
        let session = try await engine.beginCapture(config: CaptureConfig(
            outputDirectory: root,
            updaterWatchRoot: watch,
            additionalUpdaterWatchRoots: [blocked]))
        let dir = watch.appendingPathComponent("updater_output-\(session.sessionID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try await Task.sleep(nanoseconds: 250_000_000)
        _ = try await engine.stopCapture(sessionID: session.sessionID)
        let exported = try await engine.finalize(sessionID: session.sessionID)
        let coverage = try String(
            contentsOf: URL(fileURLWithPath: exported.sessionJSONPath).deletingLastPathComponent()
                .appendingPathComponent("EVIDENCE_COVERAGE.ini"),
            encoding: .utf8)
        XCTAssertTrue(coverage.contains("UPDATER_OUTPUT_STATUS=emptyDirectory"), coverage)
        XCTAssertTrue(coverage.contains("UPDATER_OUTPUT_REASON=empty_directory"), coverage)
        XCTAssertFalse(coverage.contains("UPDATER_OUTPUT_REASON=sandbox_inaccessible"), coverage)
    }
}
