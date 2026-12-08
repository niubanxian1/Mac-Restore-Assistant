import XCTest
@testable import DeviceCapturePrototype

final class R11_2InteractionTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }
    private func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testPrewarmColumnShowsForEligibleMWithoutMetadataIdentity() throws {
        let text = try source("Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        XCTAssertTrue(text.contains("return true"))
        XCTAssertFalse(text.contains("guard let metadata = entry.metadata else { return false }"))
        XCTAssertTrue(text.contains("FirmwarePrewarmControl("))
        XCTAssertTrue(text.contains("预热此固件"))
        XCTAssertTrue(text.contains("释放预热缓存"))
        let settings = try source("Sources/DeviceCapturePrototype/PrewarmEngineSettingsView.swift")
        XCTAssertTrue(settings.contains("ui.autoPrewarmOnRestore"))
    }

    func testIdleObservationDoesNotRepublishEqualTargetsOrUse30FPSBackdrop() throws {
        let restore = try source("Sources/DeviceCapturePrototype/RestoreWorkspaceModel.swift")
        XCTAssertTrue(restore.contains("if allAvailableTargets != sortedTargets"))
        let design = try source("Sources/DeviceCapturePrototype/WorkbenchDesignSystem.swift")
        XCTAssertFalse(design.contains("minimumInterval: 1.0 / 30.0"))
        XCTAssertFalse(design.contains("TimelineView(.animation"))
    }

    func testCachePermissionBannerAndAlwaysVisibleCleanupButton() throws {
        let text = try source("Sources/DeviceCapturePrototype/RestoreCacheCleanupView.swift")
        XCTAssertTrue(text.contains("x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"))
        XCTAssertTrue(text.contains("前往系统设置授权（完全磁盘访问）"))
        // R11.32A5（Track 2 / 合同 §三.2）取代旧文案断言：`terminate(nil)` 只会
        // 退出应用，按钮必须如实写「退出后手动重新打开」，不得再宣称为重启。
        XCTAssertTrue(text.contains("退出后手动重新打开"))
        XCTAssertFalse(text.contains("L10n.t(\"重启 MRA 以生效\")"))
        XCTAssertTrue(text.contains("一键清理残留"))
        XCTAssertTrue(text.contains("cleanupBlockedReason"))
        XCTAssertTrue(text.contains("humanProcessNames"))
        let scanner = try source("Sources/DeviceCapturePrototype/ConfiguratorStorageScanner.swift")
        XCTAssertFalse(scanner.contains("待白名单核验授权"))
        XCTAssertFalse(scanner.contains("清理 Configurator 数据")) // old disabled button removed
    }

    func testCacheCleanupButtonRemainsWhenZeroCandidates() throws {
        let text = try source("Sources/DeviceCapturePrototype/RestoreCacheCleanupView.swift")
        XCTAssertTrue(text.contains("result.candidates.isEmpty"))
        XCTAssertTrue(text.contains("请先授予完全磁盘访问权限"))
        XCTAssertTrue(text.contains("请先退出 Apple Configurator"))
    }
}
