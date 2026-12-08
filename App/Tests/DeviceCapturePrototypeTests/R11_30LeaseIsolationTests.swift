import XCTest
@testable import DeviceCapturePrototype
import Foundation

/// R11.30（P0-1）：XCTest 租约隔离。
///
/// 全量单测绝不触碰维修主机真实的
/// `/Users/Shared/MRA-Restore-Slot.lease` 与其 `.inprogress` 标记；
/// 这里的断言只读取真实文件的元数据（不获取、不释放、不核销）。
final class R11_30LeaseIsolationTests: XCTestCase {

    private let realLeasePath = RestoreProcessLease.authoritativeLockPath

    /// 真实租约文件的只读快照：(mtime, size, inode)。文件不存在时返回 nil。
    private func realLeaseSnapshot() -> (mtime: Double, size: Int64, inode: UInt64)? {
        var info = stat()
        guard lstat(realLeasePath, &info) == 0 else { return nil }
        return (
            TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000,
            Int64(info.st_size),
            UInt64(info.st_ino)
        )
    }

    private func realMarkerNames() -> Set<String> {
        let directory = URL(fileURLWithPath: realLeasePath)
            .deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(
            atPath: directory.path) else { return [] }
        return Set(names.filter {
            $0.hasPrefix("MRA-Restore-Slot.lease")
        })
    }

    // MARK: - 路径决策

    @MainActor
    func testSharedLeaseIsRedirectedUnderXCTestEnvironment() {
        // XCTest 运行环境必须被识别，否则隔离就失效了。
        XCTAssertTrue(
            RestoreProcessLease.isRunningInXCTest,
            "XCTest 运行时未被识别，租约隔离前提不成立")

        let path = RestoreProcessLease.shared.lockURL.path
        XCTAssertNotEqual(
            path, realLeasePath,
            "XCTest 下 shared 租约绝不能指向维修主机真实租约")
        let temporaryRoot = ProcessInfo.processInfo.environment["TMPDIR"]
            ?? NSTemporaryDirectory()
        XCTAssertTrue(
            path.hasPrefix(temporaryRoot),
            "shared 租约应落在进程专属临时目录，实际=\(path)")
        XCTAssertTrue(
            path.contains("mra-xctest-lease-"),
            "shared 租约目录必须带 XCTest 专属前缀，实际=\(path)")
        XCTAssertTrue(
            path.hasSuffix("MRA-Restore-Slot.lease"),
            "隔离租约文件名应保持与权威租约同名，实际=\(path)")
    }

    func testSharedLockURLHonorsExplicitTestOverride() {
        let override = "/tmp/mra-r1130-explicit/MRA-Restore-Slot.lease"
        let url = RestoreProcessLease.sharedLockURL(
            environment: [
                RestoreProcessLease.testLeasePathEnvironmentVariable: override,
                "XCTestConfigurationFilePath": "/tmp/xctest.plist",
                "TMPDIR": "/tmp/",
            ],
            pid: 4242)
        XCTAssertEqual(url.path, override)
    }

    func testSharedLockURLFallsBackToAuthoritativePathOutsideTests() {
        let url = RestoreProcessLease.sharedLockURL(
            environment: [:],
            pid: 4242,
            isXCTest: false)
        XCTAssertEqual(url.path, realLeasePath)
    }

    func testSharedLockURLUsesPidScopedTemporaryDirectoryInsideTests() {
        let url = RestoreProcessLease.sharedLockURL(
            environment: [
                "XCTestConfigurationFilePath": "/tmp/xctest.plist",
                "TMPDIR": "/tmp/",
            ],
            pid: 4242,
            isXCTest: true)
        XCTAssertNotEqual(url.path, realLeasePath)
        XCTAssertTrue(url.path.contains("mra-xctest-lease-4242"))
        XCTAssertTrue(url.path.hasPrefix("/tmp/"))
    }

    // MARK: - 零触碰真实租约

    @MainActor
    func testAcquiringSharedLeaseNeverTouchesRealLeaseOrMarkers() throws {
        let beforeFile = realLeaseSnapshot()
        let beforeMarkers = realMarkerNames()

        // 走 shared（XCTest 下已被重定向），获取/释放/核销都必须只发生在临时目录。
        let outcome = RestoreProcessLease.shared.acquire()
        if case .acquired = outcome {
            RestoreProcessLease.shared.release()
        }
        _ = RestoreProcessLease.shared.acknowledgeUnknownTransaction()

        let afterFile = realLeaseSnapshot()
        let afterMarkers = realMarkerNames()

        XCTAssertEqual(beforeMarkers, afterMarkers,
                       "单测不得在真实租约目录创建/删除任何 .inprogress 标记")
        XCTAssertEqual(beforeFile?.size, afterFile?.size,
                       "单测不得改写真实租约文件内容")
        XCTAssertEqual(beforeFile?.inode, afterFile?.inode,
                       "单测不得替换真实租约文件 inode")
        XCTAssertEqual(beforeFile?.mtime, afterFile?.mtime,
                       "单测不得刷新真实租约文件 mtime")
    }
}
