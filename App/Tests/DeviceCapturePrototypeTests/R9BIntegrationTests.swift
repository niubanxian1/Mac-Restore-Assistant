import Foundation
import XCTest
@testable import DeviceCapturePrototype

@MainActor
final class R9BIntegrationTests: XCTestCase {
    func testNewCleanerAndProgressCopyHaveFourLanguages() {
        let defaults = UserDefaults.standard
        let prior = defaults.object(forKey: "ui.languageMode")
        defer {
            if let prior { defaults.set(prior, forKey: "ui.languageMode") }
            else { defaults.removeObject(forKey: "ui.languageMode") }
        }
        let source = "刷机缓存与安全清理"
        for code in ["zh-Hant", "en", "ja", "ko"] {
            defaults.set(code, forKey: "ui.languageMode")
            XCTAssertNotEqual(L10n.t(source), source, code)
        }
        defaults.set("zh-Hans", forKey: "ui.languageMode")
        XCTAssertEqual(L10n.t(source), source)
        XCTAssertTrue(
            RestoreLiveProgressCopy.localizedSubtitle(
                "writing system image (ASR 54%)")
                .contains("ASR 54%"))
    }

    func testUIOnlySkipIOKITIsAnExplicitPolicy() {
        let skipped = DeviceRefreshPolicy(
            environment: ["UI_ONLY_SKIP_IOKIT": "1"],
            uiFixtureIsActive: false)
        XCTAssertEqual(skipped.iOKitAvailability, .skippedByEnvironment)
        XCTAssertFalse(skipped.usesIOKit)
        let explicitOff = DeviceRefreshPolicy(
            environment: ["UI_ONLY_SKIP_IOKIT": "0"],
            uiFixtureIsActive: false)
        XCTAssertTrue(explicitOff.usesIOKit)
    }

    func testLiveProgressPanelSourceContainsWarningAndSubtitleIdentifiers() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent(
                "Sources/DeviceCapturePrototype/RestoreLiveProgressView.swift"),
            encoding: .utf8)
        XCTAssertTrue(source.contains("r9b-progress-stall-warning"))
        XCTAssertTrue(source.contains("等待偏久"))
        XCTAssertTrue(source.contains("最终以结束报错为准"))
    }
}
