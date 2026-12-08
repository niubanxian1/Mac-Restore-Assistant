import XCTest
@testable import DeviceCapturePrototype

/// R11.29：「当前时序」chip → 设置页「DFU 时序策略」滚动定位的状态传递。
///
/// 纯状态与静态接线检查；不启动窗口、不发送任何设备指令。
final class WorkbenchTimingChipR1129Tests: XCTestCase {

    @MainActor
    func testTimingChipRequestsScrollTargetExactlyOncePerClick() {
        let suite = "mra-r1129-chip-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = WorkbenchAppearancePreferences(
            defaults: defaults,
            storageKey: "test.r1129.chip",
            environment: [:])

        XCTAssertEqual(preferences.settingsScrollRequestID, 0)
        XCTAssertNil(preferences.settingsScrollTarget)

        // 第一次点击：登记目标并递增请求号。
        preferences.requestDFUTimingSectionScroll()
        XCTAssertEqual(preferences.settingsScrollRequestID, 1)
        XCTAssertEqual(preferences.settingsScrollTarget, "dfu-timing-section")

        // 设置页消费后目标清空，请求号保留。
        XCTAssertEqual(preferences.consumeSettingsScrollTarget(),
                       "dfu-timing-section")
        XCTAssertNil(preferences.settingsScrollTarget)
        XCTAssertEqual(preferences.settingsScrollRequestID, 1)
        XCTAssertNil(preferences.consumeSettingsScrollTarget(),
                     "a consumed request must not scroll twice")

        // 第二次点击同一 chip 必须再次递增，SwiftUI onChange 才能再次触发。
        preferences.requestDFUTimingSectionScroll()
        XCTAssertEqual(preferences.settingsScrollRequestID, 2)
        XCTAssertEqual(preferences.settingsScrollTarget, "dfu-timing-section")
    }

    func testChipWiringOpensAppearanceTabRequestsScrollAndConsumesTarget() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let workbench = try String(
            contentsOf: root.appendingPathComponent(
                "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift"),
            encoding: .utf8)
        let chipStart = workbench.range(of: "openTimingSettings: {")!.upperBound
        let chipEnd = workbench.range(
            of: "onPrepareCalibration:",
            range: chipStart..<workbench.endIndex)!.lowerBound
        let chip = String(workbench[chipStart..<chipEnd])
        XCTAssertTrue(chip.contains("settingsTab = .appearance"))
        XCTAssertTrue(chip.contains("appearance.requestDFUTimingSectionScroll()"))
        XCTAssertTrue(chip.contains("showSettings = true"))

        let settings = try String(
            contentsOf: root.appendingPathComponent(
                "Sources/DeviceCapturePrototype/WorkbenchAppearanceSettingsView.swift"),
            encoding: .utf8)
        XCTAssertTrue(settings.contains(".id(\"dfu-timing-section\")"))
        XCTAssertTrue(settings.contains("consumeSettingsScrollTarget()"))
        XCTAssertTrue(settings.contains(
            "onChange(of: appearance.settingsScrollRequestID)"))
    }
}
