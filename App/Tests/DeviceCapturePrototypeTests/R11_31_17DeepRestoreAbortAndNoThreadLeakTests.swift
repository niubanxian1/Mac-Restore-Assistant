import Foundation
import XCTest
@testable import DeviceCapturePrototype

final class R11_31_17DeepRestoreAbortAndNoThreadLeakTests: XCTestCase {
    func testTwentyTimedOutChildrenDoNotLeakThreadsOrProcesses() throws {
        let before = activeThreadCount()
        for _ in 0..<20 {
            let started = Date()
            let run = ObservedDeviceReader.runProcessWithHardTimeout(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["30"],
                timeout: 0.15)
            XCTAssertTrue(run.timedOut)
            XCTAssertLessThan(Date().timeIntervalSince(started), 2.5)
        }
        let after = activeThreadCount()
        XCTAssertGreaterThan(before, 0, "线程计数必须可读，否则断言无意义")
        XCTAssertLessThanOrEqual(after, before + 1,
                                 "线程数不得随超时次数线性增长：before=\(before) after=\(after)")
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

    func testSigtermIgnoringChildIsSIGKILLedWithinFourSeconds() throws {
        let before = activeThreadCount()
        for _ in 0..<5 {
            let started = Date()
            let run = ObservedDeviceReader.runProcessWithHardTimeout(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "trap '' TERM; sleep 60"],
                timeout: 0.15)
            let elapsed = Date().timeIntervalSince(started)
            XCTAssertTrue(run.timedOut)
            XCTAssertTrue(run.sigkillSent, "忽略 SIGTERM 的子进程必须收到 SIGKILL")
            XCTAssertLessThan(elapsed, 4.0)
            XCTAssertNotNil(run.exitCode)
        }
        let after = activeThreadCount()
        XCTAssertGreaterThan(before, 0, "线程计数必须可读，否则断言无意义")
        XCTAssertLessThanOrEqual(after, before + 1,
                                 "忽略 SIGTERM 子进程不得泄漏线程：before=\(before) after=\(after)")
    }
}
