import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.24 polish Task 2：可用空间胶囊从全局右下角浮层移入顶栏头部动作区。
///
/// 纯静态源码契约，不启动 GUI、不渲染 SwiftUI、不读取真实磁盘；因此视觉
/// 结论仍为 GUI_NOT_TESTED。这里只钉住三件事：
/// 1. 全局 bottomTrailing 浮层已移除；
/// 2. `workbench-free-space` 落在顶部 toolbar 的 header actions 内；
/// 3. 点击仍打开 Configurator 只读盘点、低空间仍用橙色告警。
final class FreeSpaceBadgeR1124Tests: XCTestCase {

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

    func testFreeSpaceBadgeLivesInHeaderActionsNotBottomOverlay() throws {
        let workbench = try read(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")

        // 1) 全局右下角浮层已移除，识别符全文件唯一。
        XCTAssertFalse(
            workbench.contains("bottomTrailing"),
            "可用空间不再使用全局 bottomTrailing 浮层")
        XCTAssertEqual(
            workbench.components(
                separatedBy: "accessibilityIdentifier(\"workbench-free-space\")"
            ).count - 1,
            1,
            "可用空间胶囊识别符必须唯一")

        // 2) 主 body 内不再出现浮层胶囊或可用空间状态。
        let body = try sourceSlice(
            workbench,
            from: "var body: some View {",
            to: ".preferredColorScheme(appearance.colorScheme)")
        XCTAssertFalse(
            body.contains("workbench-free-space"),
            "胶囊不应再挂在全局浮层上")
        XCTAssertFalse(
            body.contains("freeSpaceBytes"),
            "可用空间状态不应再注入全局 body")

        // 3) 顶栏把胶囊交给 headerActions，并保留紧凑宽度规则，避免挤压
        //    三段工作区切换与端口药丸。
        let topBar = try sourceSlice(
            workbench,
            from: "private func topBarContent(",
            to: "private func appIdentity(")
        XCTAssertTrue(topBar.contains(
            "headerActions(compact: narrow, freeSpaceCompact: width < 1_260)"))
        XCTAssertTrue(topBar.contains("workspacePicker"))
        XCTAssertTrue(topBar.contains("portStatusPills(compact: compactPills)"))

        // 4) header actions 切片：识别符、点击、橙色告警、材质胶囊。
        let headerActions = try sourceSlice(
            workbench,
            from: "private func headerActions(",
            to: "// MARK: - S3 / S4 / S5 顶部状态药丸")
        XCTAssertEqual(
            headerActions.components(
                separatedBy: "accessibilityIdentifier(\"workbench-free-space\")"
            ).count - 1,
            1,
            "识别符必须位于头部动作区")
        XCTAssertEqual(
            headerActions.components(
                separatedBy: "showConfiguratorStorage = true").count - 1,
            2,
            "胶囊与 Configurator 存储按钮都应打开只读存储盘点")
        XCTAssertTrue(headerActions.contains(
            "DiskSpaceThreshold.isLow(availableBytes: freeSpaceBytes)"))
        XCTAssertTrue(headerActions.contains(
            "? Color.orange : visual.textSecondary"))
        XCTAssertTrue(headerActions.contains(
            ".background(.regularMaterial, in: Capsule())"))

        // 5) 胶囊紧邻 Configurator 存储按钮（在它之前），而不是散落在
        //    工作区切换或端口药丸之间。
        let badge = try XCTUnwrap(
            headerActions.range(of: "accessibilityIdentifier(\"workbench-free-space\")"))
        let storage = try XCTUnwrap(
            headerActions.range(of: "Label(L10n.t(\"Configurator 存储\")"))
        XCTAssertLessThan(
            badge.lowerBound,
            storage.lowerBound,
            "可用空间胶囊应紧邻 Configurator 存储按钮")

        // 6) 宽窗口保留原完整文案；窄窗口压成紧凑容量，二者共用一个格式化入口。
        XCTAssertTrue(headerActions.contains(
            "String(format: \"%.1f GB 可用\", gigabytes)"))
        XCTAssertTrue(headerActions.contains(
            "String(format: \"%.0fG\", gigabytes)"))
        XCTAssertTrue(headerActions.contains("compact: freeSpaceCompact"))
    }
}
