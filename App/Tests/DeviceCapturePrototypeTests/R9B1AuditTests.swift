import Foundation
import XCTest
@testable import DeviceCapturePrototype

final class R9B1AuditTests: XCTestCase {
    func testPanoramaSkipPolicyCreatesNoNotificationPort() {
        let watch = PanoramaWatch()
        watch.start(
            sessionID: UUID(),
            policy: PanoramaRuntimePolicy(skipsIOKit: true))
        XCTAssertFalse(watch.isActive)
        XCTAssertEqual(watch.iokitPortCreationAttempts, 0)
        XCTAssertTrue(PanoramaRuntimePolicy(
            environment: ["UI_ONLY_SKIP_IOKIT": "1"],
            uiFixtureActive: false).skipsIOKit)
        XCTAssertTrue(PanoramaRuntimePolicy(
            environment: [:],
            uiFixtureActive: true).skipsIOKit)
        XCTAssertFalse(PanoramaRuntimePolicy(
            environment: ["UI_ONLY_SKIP_IOKIT": "0"],
            uiFixtureActive: false).skipsIOKit)
    }

    func testTimeoutPathKillsTermIgnoringChildWithSIGKILL() {
        let started = Date()
        let result = ObservedDeviceReader.runProcessWithHardTimeout(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; sleep 5"],
            timeout: 0.2)
        XCTAssertTrue(result.timedOut)
        XCTAssertTrue(result.sigkillSent)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3.0)
    }

    func testTimeoutPathDoesNotBlockOnLargeStderr() {
        let started = Date()
        let result = ObservedDeviceReader.runProcessWithHardTimeout(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [
                "-c",
                "i=0; while [ $i -lt 200000 ]; do echo x >&2; i=$((i+1)); done; sleep 5"
            ],
            timeout: 0.2)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3.0)
    }

    func testStaleCoordinatorTokenIsRejected() {
        let current = UUID()
        XCTAssertTrue(DeviceRefreshSnapshotIdentityGate.accepts(
            currentToken: current, incomingToken: current))
        XCTAssertFalse(DeviceRefreshSnapshotIdentityGate.accepts(
            currentToken: current, incomingToken: UUID()))
        XCTAssertFalse(DeviceRefreshSnapshotIdentityGate.accepts(
            currentToken: nil, incomingToken: current))
    }
}
