import XCTest
@testable import DeviceCapturePrototype

final class R11_5ProcessScanTests: XCTestCase {
    func testNormalLeaseIsNotBlockedByPersistentDeviceService() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r115-normal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let lease = RestoreProcessLease(
            lockURL: root.appendingPathComponent("slot.lease"),
            requiresProtectedParent: false,
            launchGrace: 0,
            checkOrphanCfgutil: true)
        XCTAssertEqual(lease.acquire(), .acquired,
                       "persistent DeviceService must not block a clean start")
        lease.release()
        let all = RestoreProcessLease.runningRestoreProcessNames() ?? []
        let exclusive = RestoreProcessLease.runningRestoreProcessNames(
            includePersistentSystemServices: false) ?? []
        XCTAssertFalse(exclusive.contains { $0.contains("DeviceService") })
        XCTAssertLessThanOrEqual(exclusive.count, all.count)
    }

    func testLongHelperNameIsFoundInRealProcessTable() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r115-proc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("mra-deep-restore-helper")
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: executable.path)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let child = Process()
        child.executableURL = executable
        child.arguments = ["3"]
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }

        var names: [String] = []
        for _ in 0..<30 {
            names = RestoreProcessLease.runningRestoreProcessNames() ?? []
            if names.contains(where: { $0.contains("mra-deep-restore-helper") }) {
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertTrue(
            names.contains(where: { $0.contains("mra-deep-restore-helper") }),
            "real proc_pidpath scan must find long helper name; got \(names)")
    }
}
