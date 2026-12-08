import XCTest
@testable import DeviceCapturePrototype

final class R11_8ExperienceTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }
    private func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testDiagnosticLocalizationKeepsRawEvidenceUntouched() {
        let raw = "2026-11-24 bootability bundle not found\nAMRestorePerformRestoreModeRestoreWithError failed with error: 11"
        let ui = RestoreDiagnosticLocalizer.failure(raw)
        XCTAssertTrue(ui.contains("bootability bundle not found"))
        XCTAssertTrue(ui.contains("error 11"))
        XCTAssertEqual(raw, "2026-11-24 bootability bundle not found\nAMRestorePerformRestoreModeRestoreWithError failed with error: 11")
        XCTAssertTrue(RestoreDiagnosticLocalizer.stage(
            "operation 78 progress 37 (ASR 37%)").contains("37%"))
        XCTAssertTrue(RestoreDiagnosticLocalizer.stage(
            "amai: _CFDictionaryGetBoolean: dict is NULL").isEmpty)
        XCTAssertTrue(RestoreDiagnosticLocalizer.isNoise(
            "amai: _CFDictionaryGetBoolean: dict is NULL"))
    }

    func testSerialQueueAndProgressRingContracts() throws {
        let manager = try source("Sources/DeviceCapturePrototype/PrewarmBundleManager.swift")
        XCTAssertTrue(manager.contains("queuedPrewarmPaths"))
        XCTAssertTrue(manager.contains("queueDrainTask"))
        XCTAssertTrue(manager.contains("drainPrewarmQueueIfNeeded"))
        XCTAssertTrue(manager.contains("activePrewarmRemainingSeconds"))
        let view = try source("Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        XCTAssertTrue(view.contains("PrewarmProgressRing"))
        XCTAssertTrue(view.contains("排队中…"))
        XCTAssertTrue(view.contains("约剩"))
        XCTAssertTrue(view.contains("已用"))
    }

    func testActiveRestorePinsProgressFirstContract() throws {
        let view = try source("Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        XCTAssertTrue(view.contains("restoreLogPanelFraction"))
        XCTAssertTrue(view.contains("activeRestoreLayout"))
        let stage = try source("Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        // R11.30（P0-2）：自动切页契约已废弃；主页必须原地展示并保留手动入口。
        XCTAssertFalse(stage.contains("if active { activeTab = .restore }"))
        XCTAssertTrue(stage.contains("PortQuickRestoreCard"))
        XCTAssertTrue(stage.contains("openDetailedRestore"))
    }

    func testTestSummarySeparatesNodesFromExecuted() throws {
        let script = try String(contentsOf: root.deletingLastPathComponent()
            .appendingPathComponent("scripts/test_ui_candidate.sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("swift_test_nodes=$test_nodes"))
        XCTAssertTrue(script.contains("swift_executed=$executed_count"))
        XCTAssertFalse(script.contains("Swift test list/execution mismatch"))
    }
}
