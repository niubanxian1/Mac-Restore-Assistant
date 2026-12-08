import Foundation
import XCTest
@testable import DeviceCapturePrototype

@MainActor
final class R11_9AuditTests: XCTestCase {
    func testBootabilityRequiresDirectoryAndNonEmptyRegularPlist() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r119-boot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let brain = root.appendingPathComponent(
            "BootabilityBundle/Restore/Bootability/BootabilityBrain.framework",
            isDirectory: true)
        try FileManager.default.createDirectory(at: brain, withIntermediateDirectories: true)
        let plist = root.appendingPathComponent("BootabilityBundle/Restore/Restore.plist")
        try Data().write(to: plist)
        XCTAssertFalse(PrewarmEngineRouting.hasBootabilityBundle(root))
        try Data("{}".utf8).write(to: plist)
        XCTAssertFalse(PrewarmEngineRouting.hasBootabilityBundle(root))
        try Data("<plist/>".utf8).write(to: plist)
        XCTAssertTrue(PrewarmEngineRouting.hasBootabilityBundle(root))
        // Brain must be a directory, not a same-named regular file.
        try FileManager.default.removeItem(at: brain)
        try Data("x".utf8).write(to: brain)
        XCTAssertFalse(PrewarmEngineRouting.hasBootabilityBundle(root))
    }

    func testPrewarmQueueHeadIsPreservedWhenRestoreIsBusy() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r119-queue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var env = PrewarmBundleEnvironment(rootURL: root)
        env.operationBusy = { true }
        let manager = PrewarmBundleManager(environment: env)
        let fake = root.appendingPathComponent(
            "UniversalMac_26.0_26A428_Restore.ipsw")
        try Data(repeating: 1, count: 1024).write(to: fake)
        manager.enqueuePrewarm(ipswURL: fake)
        XCTAssertTrue(manager.queuedPrewarmPaths.isEmpty == false
                      || manager.activePrewarmPath != nil,
                      "busy restore must not drop queued prewarm")
    }
}
