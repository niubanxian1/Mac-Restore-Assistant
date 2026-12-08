import Foundation
import XCTest
@testable import DeviceCapturePrototype

@MainActor
final class R11_7BootabilityTests: XCTestCase {
    func testPrewarmBundleArgumentHasTrailingSlash() {
        let path = URL(fileURLWithPath: "/tmp/MRA-Prewarm-Test", isDirectory: true)
        XCTAssertEqual(
            PrewarmRestoreRequest.restoreBundlePathArgument(path),
            "/tmp/MRA-Prewarm-Test/")
    }

    func testBootabilityBundleGuard() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r117-boot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertFalse(PrewarmEngineRouting.hasBootabilityBundle(root))
        let brain = root.appendingPathComponent(
            "BootabilityBundle/Restore/Bootability/BootabilityBrain.framework",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: brain, withIntermediateDirectories: true)
        let plist = root.appendingPathComponent(
            "BootabilityBundle/Restore/Restore.plist")
        try Data("<plist/>".utf8).write(to: plist)
        XCTAssertTrue(PrewarmEngineRouting.hasBootabilityBundle(root))
    }

    func testVolumeRangeSupportsTwoHundredPercent() {
        XCTAssertEqual(RestoreAlertSoundSetting.clampVolume(2.0), 1.0)
        XCTAssertEqual(RestoreAlertSoundSetting.clampVolume(3.0), 1.0)
        XCTAssertEqual(RestoreAlertSoundSetting.clampVolume(-1), 0)
    }

    func testFailureTailAndAutoNavigationContracts() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let routing = try String(contentsOf: root.appendingPathComponent(
            "Sources/DeviceCapturePrototype/PrewarmEngineRouting.swift"), encoding: .utf8)
        XCTAssertTrue(routing.contains("snapshot.outputTail = lineBuffer.snapshot()"))
        XCTAssertTrue(routing.contains("PrewarmOutputLineBuffer"))
        XCTAssertTrue(routing.contains("hasBootabilityBundle"))
        let workbench = try String(contentsOf: root.appendingPathComponent(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift"), encoding: .utf8)
        // R11.30（P0-2）：恢复启动不再自动切页；DFU 确认后也留在当前页。
        XCTAssertFalse(workbench.contains("if active { activeTab = .restore }"))
        XCTAssertTrue(workbench.contains("已留在当前页"))
        XCTAssertTrue(workbench.contains("DFUAutoNavigationCoordinator"))
    }
}
