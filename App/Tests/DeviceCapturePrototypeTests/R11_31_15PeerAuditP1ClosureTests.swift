import Foundation
import XCTest
@testable import DeviceCapturePrototype

@MainActor
final class R11_31_15PeerAuditP1ClosureTests: XCTestCase {
    func testAsyncRefreshRejectsUnsupportedIndexSchemaAndStillScans() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r113115-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(#"{"schemaVersion":999,"records":[]}"#.utf8)
            .write(to: root.appendingPathComponent("index.json"))
        var environment = PrewarmBundleEnvironment(rootURL: root)
        var providerCalls = 0
        environment.externalRootStateProvider = {
            providerCalls += 1
            return .notConfigured
        }
        let manager = PrewarmBundleManager(environment: environment)
        await manager.refreshAsync()
        XCTAssertTrue(manager.lastError?.contains("索引版本不受支持") == true,
                      "非法 schemaVersion 必须被后台 refresh 拒绝：\(manager.lastError ?? "nil")")
        XCTAssertGreaterThan(providerCalls, 0,
                             "index ENOENT/非法时不得跳过外置根状态解析")
    }

    func testMigrationPersistsBuiltinIndexBeforeDeletingSources() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent(
            "App/Sources/DeviceCapturePrototype/PrewarmBundleManager.swift"))
        guard let start = source.range(of: "func migrateInternalBundlesToExternal(")?.lowerBound,
              let end = source.range(of: "func migrateAllInternalBundlesToExternal()")?.lowerBound,
              start < end else {
            return XCTFail("无法定位迁移函数")
        }
        let body = source[start..<end]
        guard let writeIndex = body.range(of: "try writeIndex(")?.lowerBound,
              let removeTree = body.range(of: "environment.removeTree(")?.lowerBound else {
            return XCTFail("迁移函数缺少 writeIndex/removeTree")
        }
        XCTAssertLessThan(writeIndex, removeTree,
                          "必须先写回并回读内置索引，再删除内置源包")
        XCTAssertTrue(body.contains("未删除任何内置源包"))
    }

    func testDrainResidualUsesMonotonicDeadlineAndCheckedNonBlocking() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent(
            "App/Sources/DeviceCapturePrototype/PrewarmRestoreRunner.swift"))
        guard let start = source.range(of: "private static func drainResidual(")?.lowerBound,
              let end = source.range(of: "// MARK: - 子进程退出监视")?.lowerBound else {
            return XCTFail("无法定位 drainResidual")
        }
        let body = source[start..<end]
        XCTAssertTrue(body.contains("deadline: UInt64"))
        XCTAssertTrue(body.contains("guard fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0"))
        XCTAssertTrue(body.contains("while DispatchTime.now().uptimeNanoseconds < deadline"))
        XCTAssertFalse(body.contains("Date() >= deadline"))
        XCTAssertTrue(body.contains("DispatchTime.now().uptimeNanoseconds"))
    }
}
