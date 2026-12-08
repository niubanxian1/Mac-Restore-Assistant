import Foundation
import Darwin

/// 深度诊断子进程的孤儿防护。
///
/// 背景（独立评审 F2）：共享的 `RestoreProcessLease` 在 App 崩溃后只能探测
/// `cfgutil`。深度模式的子进程名是 `mra-deep-restore-helper`，因此「App 已死、
/// 子进程仍在抹盘」这一窗口用现有探测抓不到，第二个实例可能被判为空闲。
///
/// 本守卫用独立的所有者记录补上这一环：
/// - App 取得互斥后、spawn 子进程**之前**写入所有者记录（App PID + 占位）；
/// - 子进程启动成功后回填 helper PID；
/// - 任何新会话在开始前读取该记录：若记录的 helper 仍存活 ⇒ 拒绝开始；
/// - 记录只含 PID 与时间戳，不含 ECID、序列号或固件路径。
///
/// 已知限制（不夸大）：PID 可能被复用，因此探测结果为「可疑」而不是「确定」。
/// 因此策略是**拒绝开始**（fail-closed），而不是自动清理别人的会话。
enum DeepRestoreOrphanGuard {
    struct Record: Equatable {
        let appPID: Int32
        let helperPID: Int32
        let createdAt: Date
    }

    enum Probe: Equatable {
        case clear
        /// 记录里已有 helper PID 且该进程仍存活。
        case orphanHelper(pid: Int32)
        /// 记录已写入但 helper PID 尚未回填：spawn 与回填之间存在窗口，
        /// 此时无法证明没有孤儿，必须按可疑处理（fail-closed，评审 F17）。
        case pendingSpawn
        case unreadable
    }

    static let schemaVersion = 2

    static func ownerURL(for leaseURL: URL) -> URL {
        URL(fileURLWithPath: leaseURL.path + ".deep-owner")
    }

    /// 写入/覆盖所有者记录（原子替换，避免半截文件）。
    @discardableResult
    static func write(leaseURL: URL, helperPID: Int32) -> Bool {
        let payload: [String: Any] = [
            "v": schemaVersion,
            "appPid": Int(getpid()),
            "helperPid": Int(helperPID),
            "createdAt": ISO8601DateFormatter().string(from: Date())
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload, options: [.sortedKeys]) else { return false }
        let url = ownerURL(for: leaseURL)
        let temporary = URL(fileURLWithPath: url.path + ".tmp.\(getpid())")
        var descriptor: Int32 = -1
        repeat {
            descriptor = open(
                temporary.path,
                O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW,
                0o666)
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { return false }
        let written = data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.write(descriptor, base, raw.count)
        }
        _ = fsync(descriptor)
        close(descriptor)
        guard written == data.count else {
            _ = unlink(temporary.path)
            return false
        }
        guard rename(temporary.path, url.path) == 0 else {
            _ = unlink(temporary.path)
            return false
        }
        return true
    }

    static func clear(leaseURL: URL) {
        _ = unlink(ownerURL(for: leaseURL).path)
    }

    /// 读取并判定。`isAlive` 可注入，便于在没有真机/真子进程的情况下测试。
    /// - Parameter allowPendingSpawnRecovery: `.pendingSpawn` 只代表"记录已写、
    ///   PID 尚未回填"。若所有者记录已陈旧且其中 App PID 已不存在，说明那次启动早已
    ///   消失，可以在存活校验后安全恢复，绝不永久锁死（P0-3）。
    static func probe(
        leaseURL: URL,
        isAlive: (Int32) -> Bool = defaultIsAlive,
        allowPendingSpawnRecovery: Bool = false
    ) -> Probe {
        let url = ownerURL(for: leaseURL)
        // 以 O_NOFOLLOW + fstat 读取，拒绝被替换成符号链接/非常规文件。
        var descriptor: Int32 = -1
        repeat {
            descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else {
            return errno == ENOENT ? .clear : .unreadable
        }
        defer { close(descriptor) }
        var fileStat = stat()
        guard fstat(descriptor, &fileStat) == 0,
              (fileStat.st_mode & S_IFMT) == S_IFREG,
              fileStat.st_size > 0,
              fileStat.st_size <= 4096 else { return .unreadable }
        var buffer = [UInt8](repeating: 0, count: Int(fileStat.st_size))
        let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.read(descriptor, base, raw.count)
        }
        guard bytesRead == buffer.count else { return .unreadable }
        let data = Data(buffer)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["v"] as? NSNumber,
              version.intValue == schemaVersion,
              let helperPID = object["helperPid"] as? NSNumber else {
            return .unreadable
        }
        let pid = helperPID.int32Value
        // helper PID 尚未回填：默认 fail-closed；若允许恢复，则用记录里的
        // App PID 做存活校验——App 已不存在说明那次启动已消失，可安全清理。
        guard pid > 0 else {
            if allowPendingSpawnRecovery {
                let appPID = (object["appPid"] as? NSNumber)?.int32Value ?? 0
                // 只允许"记录的 App 已确实不存在"时清理；自家的或在活的都 fail-closed。
                guard appPID > 0, appPID != getpid(), !isAlive(appPID) else {
                    return .pendingSpawn
                }
                clear(leaseURL: leaseURL)
                return .clear
            }
            return .pendingSpawn
        }
        // 自己的 PID 说明记录属于本进程，不是孤儿。
        if pid == getpid() { return .clear }
        guard pid != Int32(getpid()) else { return .clear }
        return isAlive(pid) ? .orphanHelper(pid: pid) : .clear
    }

    /// 默认存活判定：`kill(pid, 0)` 成功即认为存活（PID 复用是已知限制）。
    static func defaultIsAlive(_ pid: Int32) -> Bool {
        guard pid > 0, pid != getpid() else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
}
