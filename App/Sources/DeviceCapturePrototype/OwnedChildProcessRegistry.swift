import Foundation

/// P1-6：App 退出时的自有子进程清理登记表。
///
/// 安全边界（必须永远成立）：
/// - 只登记**本软件自己 spawn 的辅助子进程**（Helper 管理脚本 / osascript）；
/// - **绝不登记**深度 Restore helper、cfgutil 恢复引擎或任何 DFU/Restore 子进程——
///   P0-1 之后 helper 在 `restore_submitting` 时忽略 SIGTERM，若这里升级 SIGKILL
///   就会绕过 `forceAbortAfterUserConfirmation()` 的二次确认；
/// - 信号一律走 `ProcessIdentityGuard`（pid + 启动时间 + uid），绝不 pkill/killall；
/// - 管理脚本只发 SIGTERM，不升级 SIGKILL（避免 root 安装/卸载中途留下半安装状态）。
enum OwnedChildProcessRegistry {
    private struct Entry {
        let process: Process
        let identity: ProcessStartIdentity?
        let allowsSIGKILL: Bool
    }

    private static let lock = NSLock()
    private static var entries: [Int32: Entry] = [:]
    private static var terminating = false

    /// 登记一个自有辅助进程。重复登记同一 PID 以最后一次为准。
    static func register(_ process: Process, allowsSIGKILL: Bool) {
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        let identity = ProcessStartIdentity.current(pid: pid)
        lock.lock()
        entries[pid] = Entry(
            process: process,
            identity: identity,
            allowsSIGKILL: allowsSIGKILL)
        lock.unlock()
    }

    static func unregister(_ process: Process) {
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        lock.lock()
        entries.removeValue(forKey: pid)
        lock.unlock()
    }

    /// 同步清理：先 TERM，最多等待 timeout；仅 `allowsSIGKILL` 的条目才升级 SIGKILL。
    /// 返回实际发送过信号的 PID 列表（供测试断言，绝不用于猜测设备状态）。
    @discardableResult
    static func terminateAllSync(timeout: TimeInterval = 1.0) -> [Int32] {
        lock.lock()
        if terminating {
            lock.unlock()
            return []
        }
        terminating = true
        let snapshot = entries
        lock.unlock()
        defer {
            lock.lock()
            terminating = false
            lock.unlock()
        }
        var signalled: [Int32] = []
        for (pid, entry) in snapshot where entry.process.isRunning {
            if ProcessIdentityGuard.signalIfSafe(
                SIGTERM, expected: entry.identity,
                allowExecutableReplacement: true) {
                signalled.append(pid)
            }
        }
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while Date() < deadline,
              snapshot.values.contains(where: { $0.process.isRunning }) {
            Thread.sleep(forTimeInterval: 0.02)
        }
        for (pid, entry) in snapshot
        where entry.allowsSIGKILL && entry.process.isRunning {
            if ProcessIdentityGuard.signalIfSafe(
                SIGKILL, expected: entry.identity,
                allowExecutableReplacement: true) {
                signalled.append(pid)
            }
        }
        lock.lock()
        for (pid, entry) in snapshot where !entry.process.isRunning {
            entries.removeValue(forKey: pid)
        }
        lock.unlock()
        return signalled
    }

    /// 测试/诊断用：当前登记数量，不泄露进程内容。
    static var registeredCount: Int {
        lock.lock(); defer { lock.unlock() }
        return entries.count
    }
}
