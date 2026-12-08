import Foundation
import Darwin

/// 跨进程独占租约：Restore 单任务槽的唯一权威互斥。
///
/// ## 设计要点（REV2）
///
/// 1. **单一锁域**：唯一权威路径 `/Users/Shared/MRA-Restore-Slot.lease`。
///    不回退到每用户目录——那会造成两把互不相干的锁。
/// 2. **非阻塞 flock**：`flock(LOCK_EX | LOCK_NB)`；被占用即 `.busy`。
/// 3. **异常退出**：内核在描述符关闭后立即释放锁。Foundation 的 `Process` 会关闭
///    除 stdin/stdout/stderr 外的所有描述符，无法让 cfgutil 继承锁，因此崩溃恢复
///    依赖“在制标记 + cfgutil 存活探测”：App 崩溃后若仍有 cfgutil 进程在运行，
///    重启的实例一律拒绝启动（详见文件末尾的孤儿防护说明）。
/// 4. **路径不可替换**：父目录 `lstat`（真实目录、拒绝符号链接；权威路径额外要求
///    root 拥有且 sticky）、`O_NOFOLLOW` 打开、`fstat` 必须是常规文件、
///    取得锁后复核 `dev+ino` 未变。
/// 5. **跨用户会话**：创建后尽力 `fchmod 0666`，使另一本地用户可打开同一 inode 竞争。
/// 6. 锁文件永不删除；内容仅诊断用，不参与归属判定。
final class RestoreProcessLease {
    enum AcquireOutcome: Equatable {
        case acquired
        case busy
        case unavailable(String)
    }

    static let authoritativeLockPath = "/Users/Shared/MRA-Restore-Slot.lease"

    /// R11.30（P0-1）：显式测试租约路径覆盖。设置后 `shared` 走该路径，
    /// 全量单测因此可以完全避开维修主机真实租约。
    static let testLeasePathEnvironmentVariable = "MRA_TEST_LEASE_PATH"

    /// 进程内共享实例：同一进程的多个模型共用同一把锁。
    ///
    /// R11.30（P0-1）：在 XCTest 运行环境（`XCTestConfigurationFilePath` 存在）
    /// 或显式 `MRA_TEST_LEASE_PATH` 时自动重定向到进程专属临时目录，
    /// 单测绝不触碰 `/Users/Shared/MRA-Restore-Slot.lease` 与 `.inprogress` 标记。
    static let shared = RestoreProcessLease(lockURL: sharedLockURL())

    /// 当前进程是否运行在 XCTest / swift-test 环境。
    ///
    /// `swift test` 在本机并不总是设置 `XCTestConfigurationFilePath`，因此
    /// 同时检查 XCTest 相关环境变量与 XCTestCase 类是否已加载；生产 App
    /// 不链接 XCTest，二者都为假。
    nonisolated static var isRunningInXCTest: Bool {
        let environment = ProcessInfo.processInfo.environment
        if environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil {
            return true
        }
        return NSClassFromString("XCTestCase") != nil
    }

    /// `shared` 的唯一路径决策点（纯函数，便于单测覆盖）。
    ///
    /// 优先级：
    /// 1. `MRA_TEST_LEASE_PATH` 显式覆盖；
    /// 2. XCTest 运行环境 → `$TMPDIR/mra-xctest-lease-<pid>/MRA-Restore-Slot.lease`；
    /// 3. 生产 → 权威跨进程路径。
    nonisolated static func sharedLockURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        isXCTest: Bool? = nil
    ) -> URL {
        if let explicit = environment[testLeasePathEnvironmentVariable]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return URL(fileURLWithPath: explicit)
        }
        if isXCTest ?? isRunningInXCTest {
            let temporaryRoot = environment["TMPDIR"]
                ?? NSTemporaryDirectory()
            let directory = URL(
                fileURLWithPath: temporaryRoot, isDirectory: true)
                .appendingPathComponent(
                    "mra-xctest-lease-\(pid)", isDirectory: true)
            // 租约获取会对父目录做 lstat；XCTest 隔离目录先尽力创建。
            try? FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            return directory.appendingPathComponent(
                "MRA-Restore-Slot.lease")
        }
        return URL(fileURLWithPath: authoritativeLockPath)
    }

    let lockURL: URL
    private let requiresProtectedParent: Bool
    /// 新鲜在制标记的宽限期：启动到进程可识别之间存在极短窗口，
    /// 此窗口内的标记不得判为陈旧。
    let launchGrace: TimeInterval
    private let checkOrphanCfgutil: Bool

    private var descriptor: Int32 = -1

    /// - Parameters:
    ///   - lockURL: 权威路径，或测试注入的临时路径。
    ///   - requiresProtectedParent: 是否强制父目录为 root 拥有的 sticky 目录。
    ///     默认仅对权威路径开启，避免影响测试临时目录。
    /// Test-only seam. Production leaves this nil and uses the real
    /// proc_pidpath/sysctl scan.
    private let runningProcessesProvider: (() -> [String]?)?
    /// R11.31.3B（P1-3）测试注入：事务目录探测。nil = 真实文件系统。
    private let transactionDirectoryInspector:
        ((URL) -> RestoreTransactionDirectoryInspection)?

    init(
        lockURL: URL = URL(fileURLWithPath: RestoreProcessLease.authoritativeLockPath),
        requiresProtectedParent: Bool? = nil,
        launchGrace: TimeInterval = 10,
        checkOrphanCfgutil: Bool = true,
        runningProcessesProvider: (() -> [String]?)? = nil,
        transactionDirectoryInspector:
            ((URL) -> RestoreTransactionDirectoryInspection)? = nil
    ) {
        self.runningProcessesProvider = runningProcessesProvider
        self.lockURL = lockURL
        self.requiresProtectedParent = requiresProtectedParent
            ?? (lockURL.path == RestoreProcessLease.authoritativeLockPath)
        self.launchGrace = max(0, launchGrace)
        self.checkOrphanCfgutil = checkOrphanCfgutil
        self.transactionDirectoryInspector = transactionDirectoryInspector
    }

    deinit {
        closeDescriptor()
    }

    var isHeld: Bool { descriptor >= 0 }

    /// A3：每次成功取得租约都递增世代。释放方必须携带自己的世代，
    /// 旧会话迟到的 release 绝不能关闭后续会话的 singleton fd。
    private(set) var acquisitionGeneration: UInt64 = 0

    /// 强制中止后 UNKNOWN 事务标记已锁存：界面横幅立即点亮。
    static let unknownTransactionDidLatchNotification =
        Notification.Name("MRAUnknownRestoreTransactionDidLatch")

    /// R11.31.20（P2-3）：事务目录状态变化通知。
    ///
    /// `writeInProgress` / `clearInProgress` 的**所有出口**（成功、失败、目录不可读）
    /// 都会投递本通知，使界面锁存与权威同步读保持一致。主线程投递：主线程调用
    /// 同步 post，后台线程 `DispatchQueue.main.async`。
    static let transactionStateDidChangeNotification =
        Notification.Name("MRAUnknownRestoreTransactionStateDidChange")

    /// 主线程投递事务状态变化通知（A0/P2-3）。
    ///
    /// 主线程调用时同步投递，调用方返回后即可同步重算；后台线程切回主线程。
    static func postTransactionStateDidChange() {
        let post = {
            NotificationCenter.default.post(
                name: RestoreProcessLease.transactionStateDidChangeNotification,
                object: nil)
        }
        if Thread.isMainThread {
            post()
        } else {
            DispatchQueue.main.async(execute: post)
        }
    }

    /// R11.31.20（P2-3）：只读事务状态快照。
    ///
    /// 唯一读取点集中在此，调用方（模型 / 界面）不得自行猜测。目录不可读时
    /// `hasUnknown` 为 true（fail-closed）。`activeProcesses` 仅在存在未决事务时
    /// 枚举，避免无谓的进程表扫描。
    func restoreTransactionStateSnapshot() -> (
        hasUnknown: Bool, activeProcesses: [String]
    ) {
        let hasUnknown = hasUnknownTransaction()
        guard hasUnknown else { return (false, []) }
        let names = RestoreProcessLease.runningRestoreProcessNames() ?? []
        return (true, names)
    }

    /// R11.31.20b（P1-1）：带「本会话在制尝试」排除的事务状态快照。
    ///
    /// 本会话自己的标准恢复 / T2 在线 / 深度诊断在制事务不属于「外来 UNKNOWN
    /// 事务」：读取时按 `attemptID` 排除这些尝试的事务文件。只有**确实存在他人
    /// 或过期事务**时才枚举进程表；并且本会话有在制尝试时，过滤掉本进程可能
    /// 拥有的 `cfgutil` / `mra-deep-restore-helper` 进程，避免把本会话正在进行的
    /// 刷机误判为「外来活跃刷机进程」而点亮锁定横幅。
    ///
    /// 过滤按 path 的 leaf 精确匹配（`cfgutil` / `mra-deep-restore-helper`），
    /// 绝不做宽泛的源码字符串包含判断；`AMRestore` 等第三方进程仍是活跃证据。
    func restoreTransactionStateSnapshot(
        excluding activeAttemptIDs: Set<UUID>
    ) -> (hasUnknown: Bool, activeProcesses: [String]) {
        let hasUnknown = hasUnknownTransaction(excluding: activeAttemptIDs)
        guard hasUnknown else { return (false, []) }
        let names = RestoreProcessLease.runningRestoreProcessNames() ?? []
        guard !activeAttemptIDs.isEmpty else { return (true, names) }
        let filtered = names.filter { name in
            let leaf = URL(fileURLWithPath: name).lastPathComponent
            return name != "cfgutil" && leaf != "cfgutil"
                && name != "mra-deep-restore-helper"
                && leaf != "mra-deep-restore-helper"
        }
        return (true, filtered)
    }

    /// 尝试取得租约；永不阻塞。
    func acquire() -> AcquireOutcome {
        if descriptor >= 0 { return .busy }

        let parent = lockURL.deletingLastPathComponent()
        var parentStat = stat()
        guard lstat(parent.path, &parentStat) == 0 else {
            return .unavailable("parent lstat errno \(errno)")
        }
        guard (parentStat.st_mode & S_IFMT) == S_IFDIR else {
            return .unavailable("parent is not a directory")
        }
        if requiresProtectedParent {
            guard parentStat.st_uid == 0,
                  (parentStat.st_mode & mode_t(S_ISVTX)) != 0 else {
                return .unavailable("parent is not a root-owned sticky directory")
            }
        }

        var fd: Int32 = -1
        repeat {
            fd = open(
                lockURL.path,
                O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
                0o666)
        } while fd < 0 && errno == EINTR
        guard fd >= 0 else {
            return .unavailable("open errno \(errno)")
        }

        var fileStat = stat()
        guard fstat(fd, &fileStat) == 0 else {
            close(fd)
            return .unavailable("fstat errno \(errno)")
        }
        guard (fileStat.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            return .unavailable("lock path is not a regular file")
        }

        var lockResult: Int32 = -1
        repeat {
            lockResult = flock(fd, LOCK_EX | LOCK_NB)
        } while lockResult != 0 && errno == EINTR
        if lockResult != 0 {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK || code == EAGAIN {
                return .busy
            }
            return .unavailable("flock errno \(code)")
        }

        // 身份复核：取得锁后路径必须仍指向同一 inode，否则说明锁文件被替换。
        var pathStat = stat()
        guard lstat(lockURL.path, &pathStat) == 0,
              (pathStat.st_mode & S_IFMT) == S_IFREG,
              pathStat.st_dev == fileStat.st_dev,
              pathStat.st_ino == fileStat.st_ino else {
            _ = flock(fd, LOCK_UN)
            close(fd)
            return .unavailable("lock file identity changed during acquisition")
        }

        // R11.31.3B（P1-3）：事务目录存在但无法枚举/读取 → fail-closed，
        // 直接给出清晰中文原因，绝不当成「没有未知事务」放行。
        let transactionInspection = inspectUnknownTransactions()
        if let unreadableReason = transactionInspection.failureReason {
            _ = flock(fd, LOCK_UN)
            close(fd)
            return .unavailable(unreadableReason)
        }
        // Normal start: only exclusive restore executors may block. DeviceService
        // is a launchd-persistent XPC and must never block a clean start.
        // UNKNOWN transaction: scan all five names as active evidence, but the
        // marker itself is authoritative and remains until manual acknowledgement.
        let unknownTransaction = transactionInspection.isBlocking
        if checkOrphanCfgutil {
            let activeNames = runningProcessesProvider?()
                ?? Self.runningRestoreProcessNames(
                    includePersistentSystemServices: unknownTransaction)
            guard let activeNames else {
                _ = flock(fd, LOCK_UN)
                close(fd)
                return .unavailable("cannot enumerate processes for orphan detection")
            }
            if unknownTransaction {
                let evidence = activeNames.isEmpty
                    ? ""
                    : " active evidence: " + activeNames.joined(separator: ", ")
                _ = flock(fd, LOCK_UN)
                close(fd)
                return .unavailable(
                    "previous restore state UNKNOWN; operator acknowledgement required" + evidence)
            }
            if !activeNames.isEmpty {
                _ = flock(fd, LOCK_UN)
                close(fd)
                return .unavailable("previous restore may still be running")
            }
        }

        if unknownTransaction {
            _ = flock(fd, LOCK_UN)
            close(fd)
            return .unavailable(
                "previous restore state UNKNOWN; operator acknowledgement required")
        }

        descriptor = fd
        acquisitionGeneration &+= 1
        return .acquired
    }

    func release() {
        closeDescriptor()
    }

    /// 世代作用域释放：只关闭本人取得的 fd。世代不匹配时是无操作。
    func release(generation: UInt64?) {
        guard let generation else { return }
        guard generation == acquisitionGeneration else { return }
        closeDescriptor()
    }

    private func closeDescriptor() {
        guard descriptor >= 0 else { return }
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    private func writeDiagnostics(to fd: Int32) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "pid=\(getpid()) uid=\(getuid()) acquired=\(stamp)\n"
        _ = ftruncate(fd, 0)
        _ = line.withCString { pointer in
            write(fd, pointer, strlen(pointer))
        }
    }
}

// MARK: - 崩溃/强退后的孤儿 Restore 防护
//
// Foundation 的 Process 会关闭除 stdin/stdout/stderr 外的描述符，无法让 cfgutil
// 继承锁，因此改用“在制标记 + cfgutil 存活探测”：
//
// - 启动 cfgutil 前写入最小在制标记（版本 / App PID / 写入时间）。
//   **不记录 ECID、IPSW 路径、设备名或任何客户信息。**
// - 正常结束（成功/失败/取消）后删除标记。
// - 取得锁时若发现标记：App PID 仍存活 → busy；App 已死但有 cfgutil → 拒绝；
//   App 已死且无 cfgutil，但标记仍在启动宽限期内 → 拒绝（spawn 到进程可识别之间
//   的窗口）；超出宽限期且确实无 cfgutil → 清陈旧标记后继续。
// - 标记的读写都用 O_NOFOLLOW + fstat 常规文件检查 + 4 KiB 上限；
//   不可读、非普通文件（含符号链接）、超限或枚举进程失败 → fail-closed。
//
// 说明：这是尽力而为的孤儿检测，不改变 flock 的权威互斥语义。

struct RestoreInProgressMarker: Equatable {
    static let schemaVersion = 1

    let appPID: Int32
    let createdAt: Date
}

extension RestoreProcessLease {
    enum InProgressState {
        case absent
        case unreadable
        case present(RestoreInProgressMarker)
    }

    private enum MarkerReadResult {
        case absent
        case unreadable
        case present(RestoreInProgressMarker)
    }

    var markerURL: URL {
        URL(fileURLWithPath: lockURL.path + ".inprogress")
    }

    func inProgressState() -> InProgressState {
        switch Self.readMarker(at: markerURL) {
        case .absent: return .absent
        case .unreadable: return .unreadable
        case .present(let marker): return .present(marker)
        }
    }

    /// R11.3: write the unified persistent transaction record. The record is
    /// atomic + fsynced. `lastTrustedState=started` is not terminal evidence.
    @discardableResult
    func writeInProgress(
        backend: RestoreTransactionRecord.Backend = .cfgutil,
        operation: RestoreTransactionRecord.Operation = .restore,
        portKey: String? = nil,
        ecidIdentity: String? = nil,
        attemptID: UUID = UUID()
    ) -> Bool {
        let record = RestoreTransactionRecord(
            sessionID: UUID().uuidString,
            attemptID: attemptID.uuidString,
            backend: backend,
            operation: operation,
            portKey: portKey,
            ecidIdentity: ecidIdentity,
            processStartIdentity: ProcessStartIdentity.current(),
            startedAt: ISO8601DateFormatter().string(from: Date()),
            lastTrustedState: "started")
        let written = RestoreTransactionStore.write(
            record,
            to: RestoreTransactionStore.transactionURL(
                for: lockURL, attemptID: attemptID))
        // P2-3：成功与失败出口都投递；界面在返回后重新同步权威读。
        Self.postTransactionStateDidChange()
        return written
    }

    /// Explicit operator acknowledgement. The only non-terminal transition that
    /// may clear an unresolved transaction; callers must confirm the target and
    /// device state manually.
    @discardableResult
    func acknowledgeUnknownTransaction(
        activeAttemptIDs: Set<UUID> = []
    ) -> Bool {
        guard hasUnknownTransaction() else { return true }
        return clearInactiveUnknownTransactions(activeAttemptIDs: activeAttemptIDs)
    }

    /// R11.31.3B（P1-3）：未知事务目录三态探测（测试可注入失败）。
    func inspectUnknownTransactions() -> RestoreTransactionDirectoryInspection {
        if let inspector = transactionDirectoryInspector {
            return inspector(lockURL)
        }
        return RestoreTransactionStore.inspectTransactionDirectory(for: lockURL)
    }

    /// R11.31.3B（P1-3）：目录不存在 / 确认空 → false；存在未决事务或
    /// **目录存在但读取失败** → true（fail-closed 阻断新刷机）。
    func hasUnknownTransaction() -> Bool {
        inspectUnknownTransactions().isBlocking
    }

    /// True when an unresolved transaction exists for an attempt that is not
    /// the caller's own currently active attempt. 读取失败同样 fail-closed。
    func hasUnknownTransaction(excluding activeAttemptIDs: Set<UUID>) -> Bool {
        let inspection = inspectUnknownTransactions()
        if case .unreadable = inspection { return true }
        for url in inspection.files {
            let result = RestoreTransactionStore.read(from: url)
            if let record = result.record,
               let attempt = UUID(uuidString: record.attemptID) {
                if activeAttemptIDs.contains(attempt) { continue }
                return true
            }
            return true
        }
        return false
    }

    /// Clear only unresolved transactions whose attempt is not active.
    @discardableResult
    func clearInactiveUnknownTransactions(activeAttemptIDs: Set<UUID>) -> Bool {
        let inspection = inspectUnknownTransactions()
        // 无法读取时绝不伪报清理成功；必须等权限/磁盘恢复后重试。
        if case .unreadable = inspection { return false }
        var ok = true
        for url in inspection.files {
            let result = RestoreTransactionStore.read(from: url)
            if let record = result.record,
               let attempt = UUID(uuidString: record.attemptID),
               activeAttemptIDs.contains(attempt) {
                continue
            }
            do { try FileManager.default.removeItem(at: url) }
            catch { ok = ok && !FileManager.default.fileExists(atPath: url.path) }
        }
        return ok
    }

    /// Startup gate read: returns an unresolved record or corruption reason.
    static func startupUnknownTransaction(lockURL: URL = URL(
        fileURLWithPath: RestoreProcessLease.authoritativeLockPath
    )) -> (record: RestoreTransactionRecord?, error: String?) {
        let inspection = RestoreTransactionStore
            .inspectTransactionDirectory(for: lockURL)
        switch inspection {
        case .absent, .empty:
            return (nil, nil)
        case .unreadable(let reason):
            // 启动门禁同样 fail-closed：给 UI 一个可读的中文原因。
            return (nil, reason)
        case .present(let files):
            guard let first = files.first else { return (nil, nil) }
            return RestoreTransactionStore.read(from: first)
        }
    }

    /// 标记文件的 mtime 年龄（秒）；无法 `lstat` 时返回 nil。
    static func markerAge(at url: URL) -> TimeInterval? {
        var fileStat = stat()
        guard lstat(url.path, &fileStat) == 0 else { return nil }
        let modified = TimeInterval(fileStat.st_mtimespec.tv_sec)
            + TimeInterval(fileStat.st_mtimespec.tv_nsec) / 1_000_000_000
        return max(0, Date().timeIntervalSince1970 - modified)
    }

    /// 删除在制标记；返回是否已不存在（删除失败且仍存在则为 false）。
    ///
    /// P2-3：成功、失败、目录不可读三种出口都投递事务状态变化通知。
    @discardableResult
    func clearInProgress(attemptID: UUID? = nil) -> Bool {
        let cleared: Bool
        if let attemptID {
            let url = RestoreTransactionStore.transactionURL(
                for: lockURL, attemptID: attemptID)
            do {
                try FileManager.default.removeItem(at: url)
                cleared = !FileManager.default.fileExists(atPath: url.path)
            } catch {
                cleared = !FileManager.default.fileExists(atPath: url.path)
            }
            Self.postTransactionStateDidChange()
            return cleared
        }
        let inspection = inspectUnknownTransactions()
        // 目录存在但读不了时无法确认清理结果 → fail-closed。
        if case .unreadable = inspection {
            Self.postTransactionStateDidChange()
            return false
        }
        var ok = true
        for url in inspection.files {
            do { try FileManager.default.removeItem(at: url) }
            catch { ok = ok && !FileManager.default.fileExists(atPath: url.path) }
        }
        Self.postTransactionStateDidChange()
        return ok
    }

    private static func readMarker(at url: URL) -> MarkerReadResult {
        var fd: Int32 = -1
        repeat {
            fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        } while fd < 0 && errno == EINTR
        if fd < 0 {
            return errno == ENOENT ? .absent : .unreadable
        }
        defer { close(fd) }

        var fileStat = stat()
        guard fstat(fd, &fileStat) == 0,
              (fileStat.st_mode & S_IFMT) == S_IFREG,
              fileStat.st_size > 0,
              fileStat.st_size <= 4096 else {
            return .unreadable
        }

        var buffer = [UInt8](repeating: 0, count: Int(fileStat.st_size))
        let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.read(fd, base, raw.count)
        }
        guard bytesRead == buffer.count,
              let object = try? JSONSerialization.jsonObject(with: Data(buffer)),
              let dictionary = object as? [String: Any],
              let version = dictionary["v"] as? NSNumber,
              version.intValue == RestoreInProgressMarker.schemaVersion,
              let pid = dictionary["appPid"] as? NSNumber,
              let created = dictionary["createdAt"] as? String,
              let date = ISO8601DateFormatter().date(from: created) else {
            return .unreadable
        }
        return .present(RestoreInProgressMarker(
            appPID: pid.int32Value,
            createdAt: date))
    }

    /// 枚举内核进程表，统计进程名恰为 `cfgutil` 的进程数；失败返回 nil。
    ///
    /// 进程表在两次 `sysctl` 之间可能变大（测试/构建期间尤其明显），
    /// 此时 `sysctl` 返回 `ENOMEM` 并回填所需大小；这里按内核惯用做法扩充重试，
    /// 避免把"进程表正在变化"误判为"无法保证独占"而拒绝 Restore。
    static func runningCfgutilProcessCount() -> Int? {
        // DeviceService XPC is launchd-persistent even when Configurator's UI
        // is closed; it is only meaningful when a transaction already exists.
        runningRestoreProcessNames(
            includePersistentSystemServices: false)?.count
    }

    /// R11.5: `p_comm` is capped at MAXCOMLEN (16), so long helper names are
    /// truncated. Prefer the full executable path from proc_pidpath, then fall
    /// back to p_comm only when that syscall is unreadable.
    static func runningRestoreProcessNames(
        includePersistentSystemServices: Bool = true
    ) -> [String]? {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        let stride = MemoryLayout<kinfo_proc>.stride
        var processes: [kinfo_proc] = []
        var obtained = false
        for _ in 0..<3 {
            var size = 0
            let first = mib.withUnsafeMutableBufferPointer { buffer in
                sysctl(buffer.baseAddress, u_int(buffer.count), nil, &size, nil, 0)
            }
            guard first == 0, size > 0 else { return nil }
            let capacity = max(1, size / stride + 16)
            var actual = capacity * stride
            processes = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
            let second = processes.withUnsafeMutableBufferPointer { procBuffer in
                mib.withUnsafeMutableBufferPointer { mibBuffer in
                    sysctl(mibBuffer.baseAddress, u_int(mibBuffer.count),
                           procBuffer.baseAddress, &actual, nil, 0)
                }
            }
            if second == 0 {
                processes = Array(processes.prefix(min(actual / stride, capacity)))
                obtained = true
                break
            }
            guard errno == ENOMEM else { return nil }
        }
        guard obtained else { return nil }

        var matches: [String] = []
        for info in processes {
            let pid = info.kp_proc.p_pid
            guard pid > 0, pid != getpid() else { continue }

            var candidateNames: [String] = []
            var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let pathLength = proc_pidpath(pid, &pathBuffer, UInt32(MAXPATHLEN))
            if pathLength > 0 {
                let fullPath = String(cString: pathBuffer)
                candidateNames.append(fullPath)
                candidateNames.append(
                    URL(fileURLWithPath: fullPath).lastPathComponent)
            }

            var comm = info.kp_proc.p_comm
            let commName = withUnsafeBytes(of: &comm) { raw -> String in
                guard let base = raw.baseAddress?
                    .assumingMemoryBound(to: CChar.self) else { return "" }
                return String(cString: base)
            }
            if !commName.isEmpty { candidateNames.append(commName) }

            let matched = candidateNames.first { name in
                let leaf = URL(fileURLWithPath: name).lastPathComponent
                return name == "cfgutil" || leaf == "cfgutil"
                    || name == "AMRestore" || leaf == "AMRestore"
                    || name == "mra-deep-restore-helper"
                    || leaf == "mra-deep-restore-helper"
                    || (includePersistentSystemServices && (
                        name.contains("com.apple.configurator.xpc.DeviceService")
                        || leaf == "DeviceService"
                        || leaf == "com.apple.configurator.xpc.DeviceService"))
            }
            if let matched { matches.append(matched) }
        }
        return matches
    }

}
