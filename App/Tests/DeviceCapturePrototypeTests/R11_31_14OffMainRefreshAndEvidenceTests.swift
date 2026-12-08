import Foundation
import XCTest
@testable import DeviceCapturePrototype

@MainActor
final class R11_31_14OffMainRefreshAndEvidenceTests: XCTestCase {
    func testRefreshAsyncComputesOffMainAndPublishesSameEntries() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r113114-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lock = NSLock()
        var providerOffMain = false
        var providerCallCount = 0
        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.externalRootStateProvider = {
            lock.lock()
            providerCallCount += 1
            if !Thread.isMainThread { providerOffMain = true }
            lock.unlock()
            usleep(80_000)
            return .notConfigured
        }
        let manager = PrewarmBundleManager(environment: environment)
        let syncEntries = manager.entries
        await manager.refreshAsync()
        lock.lock(); let offMain = providerOffMain; lock.unlock()
        XCTAssertTrue(offMain, "refreshAsync 的 externalRootStateProvider 必须在非主线程执行")
        XCTAssertEqual(manager.entries, syncEntries)
        XCTAssertGreaterThan(providerCallCount, 0)
    }

    func testExportFolderDoesNotBlockMainActor() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r113114-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = root.appendingPathComponent("session", isDirectory: true)
        try FileManager.default.createDirectory(
            at: session.appendingPathComponent("raw"), withIntermediateDirectories: true)
        // 32 MiB 原始日志：若导出在主线程同步执行，主线程 tick 一定被推迟。
        let raw = Data(repeating: 0x41, count: 32 * 1024 * 1024)
        try raw.write(to: session.appendingPathComponent("raw/device-restore-output.log"))
        let out = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        let started = Date()
        var mainTick: Date?
        Task { @MainActor in mainTick = Date() }
        _ = try await DeepRestoreEvidenceExporter.exportFolder(
            session: session, to: out, folderName: "export-main")
        let finished = Date()
        let tick = try XCTUnwrap(mainTick)
        XCTAssertLessThan(tick.timeIntervalSince(started),
                          finished.timeIntervalSince(started),
                          "导出必须在后台执行：主线程 tick 不能等到导出结束才运行")
    }
}
