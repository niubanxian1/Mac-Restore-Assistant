import Foundation
import XCTest
@testable import DeviceCapturePrototype

@MainActor
final class R11_10Tests: XCTestCase {
    func testDefaultPrewarmRootHasNoSpaces() {
        let root = PrewarmPaths.defaultRootURL()
        XCTAssertFalse(root.path.contains(" "))
        XCTAssertTrue(root.path.contains("Library/Caches/com.mra.devicecontrol/PrewarmBundles"))
    }

    func testRealBundlesQuickVerifyWhenPresent() throws {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MRA/PrewarmBundles", isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path) else {
            throw XCTSkip("no legacy real prewarm bundles on this host")
        }
        let manager = PrewarmBundleManager(environment: PrewarmBundleEnvironment(rootURL: root))
        manager.refresh()
        for record in manager.entries {
            let url = root.appendingPathComponent(record.bundleKey, isDirectory: true)
            let result = PrewarmIntegrityChecker.verifyQuick(bundleURL: url, record: record)
            XCTAssertTrue(result.isValid, "\(record.bundleKey): \(result.issues)")
        }
    }
}
