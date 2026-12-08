import XCTest
@testable import DeviceCapturePrototype

final class R11VersionTests: XCTestCase {
    func testOwnerFacingVersionIsSingleTwoZeroZero() throws {
        XCTAssertEqual(VersionSource.current, "2.0.0")
        XCTAssertEqual(VersionSource.dmgBaseName, "牛半仙Mac维修辅助工具-2.0.0")
        XCTAssertEqual(AboutSoftwareInfo.productVersion, "2.0.0")
        let appRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let plist = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: appRoot.appendingPathComponent("Info.plist")),
            options: [], format: nil) as? [String: Any]
        XCTAssertEqual(plist?["CFBundleShortVersionString"] as? String, "2.0.0")
        let about = try String(contentsOf: appRoot.appendingPathComponent(
            "Sources/DeviceCapturePrototype/AboutSoftware.swift"), encoding: .utf8)
        XCTAssertFalse(about.contains("1.0.7.2"))
        XCTAssertTrue(about.contains("VersionSource.current"))
    }
}
