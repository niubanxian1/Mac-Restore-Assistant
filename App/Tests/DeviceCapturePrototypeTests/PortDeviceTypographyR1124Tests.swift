import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.24 Task A：端口与设备页三级字号缩放 + 标准字号层级。
///
/// 只覆盖纯映射（级别 / 钳制 / 最近级别 / 尺寸换算 / 布局辅助）、持久化
/// 与视图接线字符串；不启动 GUI、不渲染 SwiftUI、不触达真实设备，因此
/// 所有视觉结论在本轮仍为 GUI_NOT_TESTED。
@MainActor
final class PortDeviceTypographyR1124Tests: XCTestCase {

    // MARK: - 夹具

    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "PortDeviceTypographyR1124Tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func read(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(
            contentsOf: root.appendingPathComponent(relative),
            encoding: .utf8)
    }

    private func sourceSlice(
        _ source: String,
        from start: String,
        to end: String
    ) throws -> String {
        let startRange = try XCTUnwrap(source.range(of: start))
        let endRange = try XCTUnwrap(
            source.range(of: end, range: startRange.upperBound..<source.endIndex))
        return String(source[startRange.lowerBound..<endRange.lowerBound])
    }

    // MARK: - 三级级别

    func testThreeZoomLevelsExposeStableScales() {
        XCTAssertEqual(
            PortDeviceZoom.allCases,
            [.standard, .large, .extraLarge])
        XCTAssertEqual(PortDeviceZoom.standard.scale, 1.0, accuracy: 0.0001)
        XCTAssertEqual(PortDeviceZoom.large.scale, 1.15, accuracy: 0.0001)
        XCTAssertEqual(PortDeviceZoom.extraLarge.scale, 1.30, accuracy: 0.0001)

        XCTAssertEqual(PortDeviceZoom.standard.percentText, "100%")
        XCTAssertEqual(PortDeviceZoom.large.percentText, "115%")
        XCTAssertEqual(PortDeviceZoom.extraLarge.percentText, "130%")
    }

    func testZoomedInAndOutStopAtTheTwoBounds() {
        XCTAssertEqual(PortDeviceZoom.standard.zoomedIn, .large)
        XCTAssertEqual(PortDeviceZoom.large.zoomedIn, .extraLarge)
        XCTAssertEqual(PortDeviceZoom.extraLarge.zoomedIn, .extraLarge)

        XCTAssertEqual(PortDeviceZoom.standard.zoomedOut, .standard)
        XCTAssertEqual(PortDeviceZoom.large.zoomedOut, .standard)
        XCTAssertEqual(PortDeviceZoom.extraLarge.zoomedOut, .large)
    }

    func testClampedScaleRejectsOutOfRangeAndNonFiniteValues() {
        XCTAssertEqual(
            PortDeviceZoom.clampedScale(0.5), 1.0, accuracy: 0.0001)
        XCTAssertEqual(
            PortDeviceZoom.clampedScale(1.15), 1.15, accuracy: 0.0001)
        XCTAssertEqual(
            PortDeviceZoom.clampedScale(1.29), 1.29, accuracy: 0.0001)
        XCTAssertEqual(
            PortDeviceZoom.clampedScale(2.4), 1.30, accuracy: 0.0001)
        XCTAssertEqual(
            PortDeviceZoom.clampedScale(-1), 1.0, accuracy: 0.0001)
        XCTAssertEqual(
            PortDeviceZoom.clampedScale(.nan), 1.0, accuracy: 0.0001)
        XCTAssertEqual(
            PortDeviceZoom.clampedScale(.infinity), 1.30, accuracy: 0.0001)
        XCTAssertEqual(
            PortDeviceZoom.clampedScale(-.infinity), 1.0, accuracy: 0.0001)
    }

    func testNearestZoomRecoversASaneLevelFromAnyScale() {
        XCTAssertEqual(PortDeviceZoom.nearest(toScale: 0.2), .standard)
        XCTAssertEqual(PortDeviceZoom.nearest(toScale: 1.0), .standard)
        XCTAssertEqual(PortDeviceZoom.nearest(toScale: 1.10), .large)
        XCTAssertEqual(PortDeviceZoom.nearest(toScale: 1.18), .large)
        XCTAssertEqual(PortDeviceZoom.nearest(toScale: 1.25), .extraLarge)
        XCTAssertEqual(PortDeviceZoom.nearest(toScale: 2.0), .extraLarge)
        XCTAssertEqual(PortDeviceZoom.nearest(toScale: .nan), .standard)
    }

    func testStoredValueParsingFallsBackToStandard() {
        XCTAssertEqual(
            PortDeviceZoom.zoom(fromStoredValue: "large"), .large)
        XCTAssertEqual(
            PortDeviceZoom.zoom(fromStoredValue: "extraLarge"), .extraLarge)
        XCTAssertEqual(
            PortDeviceZoom.zoom(fromStoredValue: "huge"), .standard)
        XCTAssertEqual(
            PortDeviceZoom.zoom(fromStoredValue: nil), .standard)
    }

    // MARK: - 纯尺寸映射

    func testScaledSizesAreMonotonicAndHalfPointRounded() {
        XCTAssertEqual(PortDeviceZoomMetrics.scaled(12, scale: 1.0), 12)
        XCTAssertEqual(PortDeviceZoomMetrics.scaled(12, scale: 1.15), 14)
        XCTAssertEqual(PortDeviceZoomMetrics.scaled(12, scale: 1.30), 15.5)
        XCTAssertEqual(PortDeviceZoomMetrics.scaled(16, scale: 1.30), 21)

        XCTAssertEqual(PortDeviceZoomMetrics.scaled(0, scale: 1.30), 0)
        XCTAssertEqual(PortDeviceZoomMetrics.scaled(-4, scale: 1.30), 0)
        XCTAssertEqual(PortDeviceZoomMetrics.scaled(.nan, scale: 1.30), 0)
        XCTAssertEqual(PortDeviceZoomMetrics.scaled(12, scale: .nan), 12)

        for base in [10.5, 12.0, 13.5, 16.0] {
            let standard = PortDeviceZoomMetrics.scaled(base, scale: 1.0)
            let large = PortDeviceZoomMetrics.scaled(base, scale: 1.15)
            let extraLarge = PortDeviceZoomMetrics.scaled(base, scale: 1.30)
            XCTAssertGreaterThan(large, standard)
            XCTAssertGreaterThan(extraLarge, large)
        }
    }

    func testFontSizeNeverDropsBelowReadableFloor() {
        XCTAssertEqual(
            PortDeviceZoomMetrics.fontSize(8, scale: 1.0), 9)
        XCTAssertEqual(
            PortDeviceZoomMetrics.fontSize(8, scale: 1.30), 10.5)
        XCTAssertEqual(
            PortDeviceZoomMetrics.fontSize(12, scale: 1.0), 12)
    }

    func testStandardTypographyKeyValuesStayInTwelveToSixteenPointBand() {
        let keyValues: [CGFloat] = [
            PortDeviceTypography.portNameSize,
            PortDeviceTypography.identityValueSize,
            PortDeviceTypography.metricValueSize,
            PortDeviceTypography.rowValueSize,
            PortDeviceTypography.detailTitleSize,
            PortDeviceTypography.detailBodySize,
        ]
        for size in keyValues {
            XCTAssertGreaterThanOrEqual(size, 12, "\(size) 低于关键数值下限")
            XCTAssertLessThanOrEqual(size, 16, "\(size) 高于关键数值上限")
        }
        // 层级关系：标签 < 值；卡片标题 < 端口名。
        XCTAssertLessThan(
            PortDeviceTypography.identityLabelSize,
            PortDeviceTypography.identityValueSize)
        XCTAssertLessThan(
            PortDeviceTypography.cardTitleSize,
            PortDeviceTypography.portNameSize)
        XCTAssertLessThanOrEqual(
            PortDeviceTypography.secondaryBodySize, 12)
    }

    // MARK: - 布局辅助（1100×720 / 最小宽度可滚动）

    func testTreeHeightLeavesAScrollableViewportAtTypicalWindow() {
        // 1100×720 扣除顶栏、工作区标题与分隔后，端口页可用高度约 600–620pt。
        let standard = PortDevicePageLayout.treeHeight(
            availableHeight: 620, scale: 1.0)
        XCTAssertEqual(standard, 285.2, accuracy: 0.001)
        XCTAssertLessThan(
            standard, 620 - 120,
            "概览区必须保留可滚动视口，而不是被设备树挤没")

        let extraLarge = PortDevicePageLayout.treeHeight(
            availableHeight: 620, scale: 1.30)
        XCTAssertEqual(extraLarge, 273, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(
            extraLarge,
            PortDeviceZoomMetrics.scaled(210, scale: 1.30))
        XCTAssertLessThan(
            extraLarge, 620 - 120,
            "130% 下仍需保留概览滚动视口")

        XCTAssertEqual(
            PortDevicePageLayout.treeHeight(
                availableHeight: 0, scale: 1.0),
            210)
        XCTAssertEqual(
            PortDevicePageLayout.treeHeight(
                availableHeight: 0, scale: 1.30),
            273)
    }

    func testIdentityColumnCountWrapsInsteadOfClippingKeyFields() {
        // 1100 宽窗口：1100 - 294 侧栏 - 1 分隔 = 805；身份卡左右各 14pt。
        let wide = 1100.0 - 294 - 1 - 28
        XCTAssertEqual(
            PortDevicePageLayout.identityColumnCount(
                availableWidth: wide, scale: 1.0),
            4)
        XCTAssertEqual(
            PortDevicePageLayout.identityColumnCount(
                availableWidth: wide, scale: 1.30),
            4)

        // 920 最小宽度：920 - 288 侧栏 - 1 分隔 = 631；身份卡左右各 14pt。
        let narrow = 920.0 - 288 - 1 - 28
        XCTAssertEqual(
            PortDevicePageLayout.identityColumnCount(
                availableWidth: narrow, scale: 1.0),
            4)
        XCTAssertEqual(
            PortDevicePageLayout.identityColumnCount(
                availableWidth: narrow, scale: 1.30),
            2,
            "130% 下必须换行成两列，避免截断 ECID / CPID / BDID")

        XCTAssertEqual(
            PortDevicePageLayout.identityColumnCount(
                availableWidth: 0, scale: 1.0),
            2)
    }

    // MARK: - 持久化

    func testZoomDefaultsToStandardAndPersistsWithoutChangingPreset() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let storageKey = "port-device-zoom-test"

        let first = WorkbenchAppearancePreferences(
            defaults: defaults,
            storageKey: storageKey,
            environment: [:])
        XCTAssertEqual(first.portDeviceZoom, .standard)
        XCTAssertEqual(first.currentPreset, .balanced)

        first.portDeviceZoom = .extraLarge
        XCTAssertEqual(first.portDeviceZoom, .extraLarge)
        XCTAssertEqual(
            first.currentPreset, .balanced,
            "字号缩放是独立尺寸偏好，不应把视觉预设标记为自定义")

        let restored = WorkbenchAppearancePreferences(
            defaults: defaults,
            storageKey: storageKey,
            environment: [:])
        XCTAssertEqual(restored.portDeviceZoom, .extraLarge)
        XCTAssertEqual(restored.currentPreset, .balanced)
    }

    func testResetToDefaultsRestoresStandardZoom() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let storageKey = "port-device-zoom-reset-test"

        let preferences = WorkbenchAppearancePreferences(
            defaults: defaults,
            storageKey: storageKey,
            environment: [:])
        preferences.visualStyle = .spatial
        preferences.appearanceMode = .dark
        preferences.applyPreset(.immersive)
        preferences.portDeviceZoom = .extraLarge

        preferences.resetToDefaults()

        XCTAssertEqual(preferences.portDeviceZoom, .standard)
        XCTAssertEqual(preferences.visualStyle, .precision)
        XCTAssertEqual(preferences.appearanceMode, .system)
        XCTAssertEqual(preferences.currentPreset, .balanced)

        let restored = WorkbenchAppearancePreferences(
            defaults: defaults,
            storageKey: storageKey,
            environment: [:])
        XCTAssertEqual(restored.portDeviceZoom, .standard)
    }

    func testLegacyV1SnapshotWithoutZoomStillDecodes() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let storageKey = "port-device-zoom-legacy-test"

        // 旧版 v1 快照没有 portDeviceZoom 字段；必须兼容为「标准」。
        let legacy: [String: Any] = [
            "schemaVersion": 1,
            "visualStyle": "spatial",
            "appearanceMode": "dark",
            "preset": "immersive",
            "glassStrength": 0.68,
            "edgeGlowStrength": 0.38,
            "floatingDepth": 0.58,
            "motionStrength": 0.64,
            "ambientBreathingEnabled": true,
            "particlesEnabled": false,
            "parallaxEnabled": true,
            "advanced3DEnabled": true,
        ]
        defaults.set(
            try JSONSerialization.data(withJSONObject: legacy),
            forKey: storageKey)

        let preferences = WorkbenchAppearancePreferences(
            defaults: defaults,
            storageKey: storageKey,
            environment: [:])
        XCTAssertEqual(preferences.portDeviceZoom, .standard)
        XCTAssertEqual(preferences.visualStyle, .spatial)
        XCTAssertEqual(preferences.appearanceMode, .dark)
        XCTAssertEqual(preferences.currentPreset, .immersive)
        XCTAssertEqual(preferences.glassStrength, 0.68, accuracy: 0.0001)
    }

    func testLaunchOverrideDoesNotPersistZoomIntoUserDefaults() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let storageKey = "port-device-zoom-override-test"

        let overridden = WorkbenchAppearancePreferences(
            defaults: defaults,
            storageKey: storageKey,
            environment: ["MRA_UI_PORT_DEVICE_ZOOM": "extraLarge"])
        XCTAssertEqual(overridden.portDeviceZoom, .extraLarge)
        XCTAssertNil(defaults.data(forKey: storageKey))

        let restored = WorkbenchAppearancePreferences(
            defaults: defaults,
            storageKey: storageKey,
            environment: [:])
        XCTAssertEqual(restored.portDeviceZoom, .standard)
    }

    // MARK: - 视图接线（静态检查，不是渲染验证）

    func testZoomEnvironmentIsOnlyAppliedAroundThePortDevicePage() throws {
        let workbench = try read(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        XCTAssertTrue(workbench.contains(
            ".environment(\\.portDeviceZoomScale, portDeviceZoom.scale)"))
        XCTAssertEqual(
            workbench.components(
                separatedBy: ".environment(\\.portDeviceZoomScale").count - 1,
            1,
            "缩放环境值只应注入端口与设备页一次")

        // 顶栏与左栏不读取缩放值。
        let topBar = try sourceSlice(
            workbench,
            from: "private func topBarContent(",
            to: "private func appIdentity(")
        XCTAssertFalse(topBar.contains("zoomScale"))
        XCTAssertFalse(topBar.contains("portDeviceZoom"))
        let sidebar = try sourceSlice(
            workbench,
            from: "private struct MinimalControlSidebar",
            to: "private enum MRAPortState")
        XCTAssertFalse(sidebar.contains("zoomScale"))
        XCTAssertFalse(sidebar.contains("portDeviceZoom"))

        // 端口页本身与四张卡片/设备树外壳都读取同一环境值。
        XCTAssertTrue(workbench.contains(
            "@Environment(\\.portDeviceZoomScale) private var zoomScale"))
        let sections = try read(
            "Sources/DeviceCapturePrototype/PortDeviceOverviewSections.swift")
        for declaration in [
            "struct PortHPMStatusCard",
            "struct PortFirmwarePrewarmCard",
            "struct PortRecentHistoryCard",
            "struct PortUSBTreeDisclosure",
        ] {
            XCTAssertTrue(sections.contains(declaration))
        }
        XCTAssertGreaterThanOrEqual(
            sections.components(
                separatedBy: "@Environment(\\.portDeviceZoomScale)").count - 1,
            4,
            "HPM / 固件 / 历史 / 设备树外壳都应读取缩放")

        // 详情 pane 与 USB 时序视图同样通过环境值缩放，且不新增 TimelineView。
        let content = try read(
            "Sources/DeviceCapturePrototype/ContentView.swift")
        for declaration in [
            "struct SelectedPortDetailPane",
            "struct USBConnectionTimingView",
        ] {
            XCTAssertTrue(content.contains(declaration))
        }
        XCTAssertGreaterThanOrEqual(
            content.components(
                separatedBy: "@Environment(\\.portDeviceZoomScale)").count - 1,
            2)
        XCTAssertEqual(
            content.components(separatedBy: "TimelineView(").count - 1,
            1,
            "R11.24 不新增 TimelineView；仅保留既有 USB 时序刷新")
    }

    func testZoomShortcutsAreInstalledOnlyWhilePortDeviceTabIsActive() throws {
        let content = try read(
            "Sources/DeviceCapturePrototype/ContentView.swift")
        // 四条缩放快捷键必须全部位于 workspaceTab == .device 的条件块内，
        // 切到其他工作区后不应再占用这些组合键。
        let zoomBlock = try sourceSlice(
            content,
            from: "if workspaceTab == .device {",
            to: ".frame(width: 0, height: 0)")
        // 条件块之外（其他工作区仍可用时）不得再出现缩放快捷键。
        let outsideZoomBlock = content.replacingOccurrences(
            of: zoomBlock, with: "")
        for shortcut in [
            ".keyboardShortcut(\"+\", modifiers: .command)",
            ".keyboardShortcut(\"=\", modifiers: .command)",
            ".keyboardShortcut(\"-\", modifiers: .command)",
            ".keyboardShortcut(\"0\", modifiers: .command)",
        ] {
            XCTAssertTrue(
                zoomBlock.contains(shortcut),
                "端口页缩放快捷键块内缺少 \(shortcut)")
            XCTAssertFalse(
                outsideZoomBlock.contains(shortcut),
                "\(shortcut) 不得出现在 workspaceTab == .device 分支之外")
        }
        // 放大键改用 ⌘+；不得再绑定 ⌘,（系统“设置”快捷键）。
        XCTAssertFalse(
            zoomBlock.contains(".keyboardShortcut(\",\""),
            "放大快捷键不得再绑定 ⌘,，应使用 ⌘+ / ⌘=")
        XCTAssertFalse(
            content.contains(".keyboardShortcut(\",\", modifiers: .command)"),
            "ContentView 中不得残留 ⌘, 缩放绑定")
        XCTAssertEqual(
            zoomBlock.components(
                separatedBy: "appearance.zoomPortDeviceIn()").count - 1,
            2,
            "⌘+ 与 ⌘= 都应放大")
        XCTAssertTrue(zoomBlock.contains("appearance.zoomPortDeviceOut()"))
        XCTAssertTrue(zoomBlock.contains("appearance.resetPortDeviceZoom()"))
        // 既有工作区快捷键保持不变。
        for existing in [
            ".keyboardShortcut(\"1\", modifiers: .command)",
            ".keyboardShortcut(\"2\", modifiers: .command)",
            ".keyboardShortcut(\"3\", modifiers: .command)",
            ".keyboardShortcut(\"r\", modifiers: .command)",
        ] {
            XCTAssertTrue(content.contains(existing))
        }
    }

    func testSettingsExposeThreeZoomLevels() throws {
        let view = try read(
            "Sources/DeviceCapturePrototype/WorkbenchAppearanceSettingsView.swift")
        XCTAssertTrue(view.contains("端口与设备字号"))
        XCTAssertTrue(view.contains("PortDeviceZoom.allCases"))
        XCTAssertTrue(view.contains("appearance.portDeviceZoom"))
        XCTAssertTrue(view.contains("只放大「端口与设备」页"))
    }
}
