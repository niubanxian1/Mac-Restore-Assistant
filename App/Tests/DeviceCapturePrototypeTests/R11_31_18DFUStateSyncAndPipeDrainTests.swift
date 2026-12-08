import Foundation
import XCTest
@testable import DeviceCapturePrototype

final class R11_31_18DFUStateSyncAndPipeDrainTests: XCTestCase {
    func testFastExitingLargeOutputIsNeverTruncated() throws {
        let before = activeThreadCount()
        for _ in 0..<20 {
            let run = ObservedDeviceReader.runProcessWithHardTimeout(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "for i in $(seq 1 2000); do echo \"line-$i\"; done"],
                timeout: 5)
            XCTAssertFalse(run.timedOut)
            XCTAssertEqual(run.exitCode, 0)
            let text = String(decoding: run.stdout, as: UTF8.self)
            XCTAssertEqual(text.split(separator: "\n").count, 2000,
                           "stdout 被截断：bytes=\(run.stdout.count)")
            XCTAssertTrue(text.hasPrefix("line-1\n"))
            XCTAssertTrue(text.contains("line-2000"))
        }
        XCTAssertLessThanOrEqual(activeThreadCount(), before + 4)
    }

    func testProjectionCacheKeyChangesWhenSamePortEntersDFU() {
        let connected = PanoramaViewModel.projectionCacheKey(
            liveID: "AppleHPM:1",
            deviceSignature: "000158E211A3801C:connected:Apple Mobile Device",
            nodeFingerprint: "10|node:a")
        let dfu = PanoramaViewModel.projectionCacheKey(
            liveID: "AppleHPM:1",
            deviceSignature: "000158E211A3801C:dfu:Apple Mobile Device (DFU Mode)",
            nodeFingerprint: "10|node:a")
        XCTAssertNotEqual(connected, dfu,
                          "同一 live.id 从已连接切到 DFU 必须使投影缓存失效")
    }

    func testProjectionCacheKeyStableForSameMode() {
        let a = PanoramaViewModel.projectionCacheKey(
            liveID: "AppleHPM:2", deviceSignature: "ecid:dfu:DFU",
            nodeFingerprint: "7|node:x")
        let b = PanoramaViewModel.projectionCacheKey(
            liveID: "AppleHPM:2", deviceSignature: "ecid:dfu:DFU",
            nodeFingerprint: "7|node:x")
        XCTAssertEqual(a, b)
    }

    func testIdleObservationDoesNotLeaveCfgutilChild() throws {
        _ = HostPortReader.readResult()
        _ = ObservedDeviceReader.readSnapshotWithTimeout(timeout: 1.0)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-f", "cfgutil"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(),
                            as: UTF8.self)
        let own = output.split(separator: "\n").filter { !$0.isEmpty }
        XCTAssertTrue(own.isEmpty, "空闲观察后残留 cfgutil 子进程：\(own)")
    }

    private func activeThreadCount() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS,
              let list else { return -1 }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list),
                      vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        return Int(count)
    }
}
