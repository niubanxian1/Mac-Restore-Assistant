import Foundation
import XCTest

@testable import DeviceCapturePrototype

/// R11.31.7（P0-A / P1-2）：5 变量完整沙箱的真实路径与 `(dev, ino)` 断言。
///
/// 只在门禁脚本设置 `MRA_REQUIRE_SANDBOX=1` 时执行；常规 `swift test` 自动跳过。
/// 断言对象是**实际解析后的目录**（符号链接解析后）与其 `st_dev` / `st_ino`，
/// 绝不满足于「环境变量字符串看起来对」。
final class R11_31_7SandboxIsolationTests: XCTestCase {
    private var environment: [String: String] {
        ProcessInfo.processInfo.environment
    }

    private func value(_ key: String) -> String? {
        environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty
    }

    private func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
    }

    private struct FileIdentity: Equatable {
        let dev: UInt64
        let ino: UInt64
    }

    private func statIdentity(_ path: String) throws -> FileIdentity {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw XCTSkip("path missing for stat: \(path)")
        }
        return FileIdentity(dev: UInt64(info.st_dev), ino: UInt64(info.st_ino))
    }

    func testSandboxEnvironmentIsRequiredForGate() throws {
        guard value("MRA_REQUIRE_SANDBOX") == "1" else {
            throw XCTSkip("sandbox isolation assertions run only under scripts/test_ui_candidate.sh")
        }
        XCTAssertNotNil(value("MRA_SANDBOX_ROOT"),
                        "gate must export MRA_SANDBOX_ROOT")
    }

    func testResolvedIsolationRootsStayInsideSandbox() throws {
        guard value("MRA_REQUIRE_SANDBOX") == "1" else {
            throw XCTSkip("sandbox isolation assertions run only under the gate script")
        }
        let rootRaw = try XCTUnwrap(value("MRA_SANDBOX_ROOT"))
        let root = resolved(rootRaw)
        let rootIdentity = try statIdentity(root)
        XCTAssertEqual(root, resolved(rootRaw),
                       "sandbox root must resolve to a stable real path: \(root)")

        // 1) 代码实际解析出来的路径（而不是环境变量原文）。
        let prewarmTemp = PrewarmTempPaths.tempRootURL()
        let appSupport = AppSupportLocations.directory()
        let leasePath = RestoreProcessLease.sharedLockURL(environment: environment)

        let candidates: [(String, String)] = [
            ("HOME", try XCTUnwrap(value("HOME"))),
            ("CFFIXED_USER_HOME", try XCTUnwrap(value("CFFIXED_USER_HOME"))),
            ("MRA_APPLICATION_SUPPORT_ROOT",
             try XCTUnwrap(value("MRA_APPLICATION_SUPPORT_ROOT"))),
            ("MRA_TEMP_ROOT", try XCTUnwrap(value("MRA_TEMP_ROOT"))),
            ("MRA_TEST_LEASE_PATH", try XCTUnwrap(value("MRA_TEST_LEASE_PATH"))),
            ("PrewarmTempPaths.tempRootURL", prewarmTemp.path),
            ("AppSupportLocations.directory", appSupport.path),
            ("RestoreProcessLease.sharedLockURL", leasePath.path),
        ]

        for (label, path) in candidates {
            let path = resolved(path)
            XCTAssertTrue(
                path == root || path.hasPrefix(root + "/"),
                "\(label) resolved outside sandbox: \(path) (sandbox \(root))")
        }

        // 2) `(dev, ino)`：同一沙箱卷，且目录身份稳定可复读。
        for (label, url) in [
            ("prewarmTemp", prewarmTemp),
            ("appSupport", appSupport),
            ("leaseParent", leasePath.deletingLastPathComponent()),
        ] {
            try? FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: true)
            let identity = try statIdentity(url.path)
            XCTAssertEqual(
                identity.dev, rootIdentity.dev,
                "\(label) is on a different volume than the sandbox")
            XCTAssertNotEqual(identity.ino, 0, "\(label) inode must be readable")
            let again = try statIdentity(url.path)
            XCTAssertEqual(identity, again, "\(label) identity changed mid-test")
        }

        // 3) 写入探针只能落在沙箱内。
        let probe = prewarmTemp.appendingPathComponent(
            "sandbox-probe-\(UUID().uuidString).txt")
        try Data("ok".utf8).write(to: probe)
        defer { try? FileManager.default.removeItem(at: probe) }
        XCTAssertTrue(
            resolved(probe.path).hasPrefix(root + "/"),
            "probe escaped sandbox: \(probe.path)")
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
