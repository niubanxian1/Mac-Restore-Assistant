import Foundation
import Darwin

// 跨进程夹具：独立可执行文件，用于验证 RestoreProcessLease 的真实两进程竞争。
// 由 scripts/test_ui_candidate.sh 在测试前编译，并通过 P1_LEASE_HOLDER 传给测试。
// 用法：
//   mra-lease-holder hold <lock-path> [seconds]

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    FileHandle.standardError.write(Data("usage: hold|hold-with-child <lock-path> ...\n".utf8))
    exit(64)
}
let path = arguments[2]
let lease = RestoreProcessLease(lockURL: URL(fileURLWithPath: path))

switch lease.acquire() {
case .acquired:
    print("ACQUIRED")
    fflush(stdout)

    let seconds = arguments.count >= 4 ? (Double(arguments[3]) ?? 60) : 60
    Thread.sleep(forTimeInterval: max(0, seconds))
    lease.release()
    print("RELEASED")
    fflush(stdout)
    exit(0)
case .busy:
    print("BUSY")
    fflush(stdout)
    exit(3)
case .unavailable(let reason):
    print("UNAVAILABLE \(reason)")
    fflush(stdout)
    exit(4)
}
