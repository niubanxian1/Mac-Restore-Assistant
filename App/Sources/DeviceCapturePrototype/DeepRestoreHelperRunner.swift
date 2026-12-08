import Foundation

/// 一次深度诊断子进程调用参数。
///
/// 隐私约束：这里只有**会话盐**与**指纹**，永远没有原始 ECID。
struct DeepRestoreHelperRequest: Equatable, Sendable {
    var helperURL: URL
    var ipswURL: URL
    var logURL: URL
    var outputDirectoryURL: URL
    var sessionSaltHex: String
    var fingerprint: String
    var cpid: UInt32
    var bdid: UInt32
    /// helper 自己持有的全局租约路径（进程退出由内核释放）。
    var leasePath: String = ""
    /// 绑定用的 IPSW 内容身份：大小 + 采样摘要（头尾各 1 MiB）。
    var expectedIPSWSize: UInt64 = 0
    /// 固件库已缓存的整文件 SHA-256（有则优先整包校验）。
    var expectedIPSWWholeSHA256: String = ""
    var expectedIPSWSampleSHA256: String = ""
    /// 等待设备终态的总预算（真机解包 19.8 GB IPSW 需要几十秒到数分钟）。
    var terminalTimeoutSeconds: Int = 900
    /// 收到终态后的刷盘窗口。
    var drainTimeoutSeconds: Int
    /// Explicit operation; confirmation flags are derived from this value only.
    var operation: DeepRestoreOperation
    /// R10: when set and integrity-verified, the helper consumes this already
    /// unpacked bundle via RestoreBundlePath instead of unpacking the IPSW.
    var prewarmBundleURL: URL? = nil
    var expectedPrewarmBuildManifestSHA256: String = ""

    /// 子进程参数表。顺序固定，便于日志与测试断言。
    var arguments: [String] {
        var args = [
            "run",
            "--mode", operation == .revive ? "revive" : "erase-restore",
            "--ipsw", ipswURL.path,
            "--log-path", logURL.path,
            "--output-dir", outputDirectoryURL.path,
            "--session-salt", sessionSaltHex,
            "--expected-fingerprint", fingerprint,
            "--expected-cpid", String(format: "0x%04X", cpid),
            "--expected-bdid", String(format: "0x%04X", bdid),
            "--expected-ipsw-size", String(expectedIPSWSize),
            "--terminal-timeout", String(terminalTimeoutSeconds),
            "--drain-timeout", String(drainTimeoutSeconds)
        ]
        if !leasePath.isEmpty {
            args.append(contentsOf: ["--lease-path", leasePath])
        }
        if !expectedIPSWWholeSHA256.isEmpty {
            args.append(contentsOf: ["--expected-ipsw-sha256", expectedIPSWWholeSHA256])
        }
        if !expectedIPSWSampleSHA256.isEmpty {
            args.append(contentsOf: [
                "--expected-ipsw-sample-sha256", expectedIPSWSampleSHA256
            ])
        }
        if operation == .revive {
            args.append("--confirm-revive")
        } else {
            args.append("--confirm-erase-restore")
        }
        if let prewarmBundleURL {
            args.append(contentsOf: [
                "--prewarm-bundle",
                PrewarmRestoreRequest.restoreBundlePathArgument(prewarmBundleURL),
                "--original-ipsw-path", ipswURL.path
            ])
            if !expectedPrewarmBuildManifestSHA256.isEmpty {
                args.append(contentsOf: [
                    "--expected-prewarm-build-manifest-sha256",
                    expectedPrewarmBuildManifestSHA256
                ])
            }
        }
        return args
    }
}

struct DeepRestoreProbeRequest: Equatable, Sendable {
    var helperURL: URL
    var timeoutSeconds: Int

    var arguments: [String] {
        ["probe", "--timeout", String(timeoutSeconds)]
    }
}

/// 可注入的执行器。测试用 Fake 实现替换真实 `Process`，绝不枚举真机。
protocol DeepRestoreHelperExecuting: AnyObject {
    /// 运行一次并返回结构化结果。`onEvent` 在主线程回调。
    func run(
        request: DeepRestoreHelperRequest,
        onEvent: @escaping (DeepRestoreHelperEvent) -> Void,
        onChildLaunched: @escaping (Int32) -> Void
    ) async -> DeepRestoreHelperOutcome

    /// 只读探测（`probe --timeout N`），不发起 Restore。
    func probe(request: DeepRestoreProbeRequest) async -> (exit: Int32, output: String)

    /// 只对本软件自己启动的子进程发送 SIGTERM。
    func terminateChild()

    /// R11.31.17：宽限期后仍存活时补发 SIGKILL（失败安全，仅本软件子进程）。
    func forceKillChild()

    /// R11.31.20（P2-2/T9）：本软件自有诊断子进程是否仍存活。
    ///
    /// 这是**进程事实**，不是设备终态；仅用于判断强制中止后能否安全释放租约。
    func isChildRunning() -> Bool

    /// Reset the pre-spawn cancel latch for a brand-new attempt.
    func resetCancelLatch()
}

extension DeepRestoreHelperExecuting {
    /// 默认无操作：fake 只需实现既有终止入口；真实 runner 覆盖为 SIGKILL。
    func forceKillChild() {}
}

/// 真实实现：独立签名子进程 + 无缓冲 JSONL stdout。
///
/// 设计要点：
/// - 子进程从 `Contents/Helpers/` 启动，主进程**不** dlopen `MobileDevice.framework`。
/// - 先读完 stdout/stderr 再 `waitUntilExit()`，避免管道写满导致死锁。
/// - `terminateChild()` 只发 `SIGTERM` 给本进程自己 spawn 的子进程；它不代表设备停止。
final class DeepRestoreHelperRunner: DeepRestoreHelperExecuting {
    private let queue = DispatchQueue(label: "com.mra.deeprestore.helper")
    private var currentProcess: Process?
    private var currentIdentity: ProcessStartIdentity?
    private var cancelLatched = false
    private let lock = NSLock()
    private let stderrByteLimit = 8 * 1024
    /// R11.31.20（P2-1）：有界等待预算。超时以 `.unknown` 结束并回收本软件
    /// 子进程，**禁止**在工作线程 `waitUntilExit()` 无限阻塞。
    ///
    /// R11.31.20b（P0-1）：由固定 30s 改为**可推导**。nil 表示按请求自己的
    /// 终态/刷盘预算推导（见 `effectiveWatchdogSeconds`），显式值仍可覆盖
    /// （短探针/测试路径）。
    let watchdogSeconds: TimeInterval?

    init(watchdogSeconds: TimeInterval? = nil) {
        self.watchdogSeconds = watchdogSeconds
    }

    /// R11.31.20b（P0-1）：实际生效的 watchdog 预算（纯函数，可离线单测）。
    ///
    /// 旧实现固定 30s：900s 深度诊断在正常等待设备终态时会被 watchdog 误杀，
    /// 并以 `.unknown` 收尾。默认预算改为
    /// `terminalTimeoutSeconds + drainTimeoutSeconds + 60`（生产 900+60+60=1020s），
    /// 显式传入的预算优先级更高；下限 0.05s 保留原有防御。
    static func effectiveWatchdogSeconds(
        explicit: TimeInterval?,
        request: DeepRestoreHelperRequest
    ) -> TimeInterval {
        let derived = TimeInterval(request.terminalTimeoutSeconds)
            + TimeInterval(request.drainTimeoutSeconds) + 60
        return max(0.05, explicit ?? derived)
    }

    /// 便捷重载：使用本实例的显式配置。
    func effectiveWatchdogSeconds(
        for request: DeepRestoreHelperRequest
    ) -> TimeInterval {
        Self.effectiveWatchdogSeconds(explicit: watchdogSeconds, request: request)
    }

    func run(
        request: DeepRestoreHelperRequest,
        onEvent: @escaping (DeepRestoreHelperEvent) -> Void,
        onChildLaunched: @escaping (Int32) -> Void
    ) async -> DeepRestoreHelperOutcome {
        let helperURL = request.helperURL
        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else {
            return DeepRestoreHelperOutcome(
                exit: .frameworkError,
                terminalDeviceResult: nil,
                interrupted: false,
                logFilePath: request.logURL.path,
                logBytes: 0,
                callbackCount: 0,
                duplicateTerminalCount: 0,
                malformedLineCount: 0,
                events: [],
                stderrTail: "HELPER_MISSING")
        }

        let process = Process()
        process.executableURL = helperURL
        process.arguments = request.arguments
        process.currentDirectoryURL = request.outputDirectoryURL
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice

        var outcome = DeepRestoreHelperOutcome(
            exit: .unknown,
            terminalDeviceResult: nil,
            interrupted: false,
            logFilePath: request.logURL.path,
            logBytes: 0,
            callbackCount: 0,
            duplicateTerminalCount: 0,
            malformedLineCount: 0,
            events: [],
            stderrTail: "")

        let collector = EventCollector(onEvent: onEvent)
        let buffer = LineBuffer(collector: collector)
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { return }
            buffer.append(data)
        }
        let stderrBox = StderrBox(limit: stderrByteLimit)
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            stderrBox.append(data)
        }

        lock.lock()
        if cancelLatched {
            lock.unlock()
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            outcome.exit = .terminated
            outcome.interrupted = true
            return outcome
        }
        currentProcess = process
        // P1-2/P2-5：不要用 Process.waitUntilExit + readabilityHandler 的组合——
        // 子进程退出与管道读端可能互相等待，在部分 macOS 版本会永久挂起。
        //
        // P2-1（R11.31.20）：**run 前**安装 exactly-once resume 状态机。
        // `terminationHandler` 与 watchdog 竞争，但只有第一个信号能唤醒等待；
        // 若 terminationHandler 早于 continuation 建立，信号被锁存而不会丢失。
        let onceResume = HelperRunResumeSignal()
        let watchdogFired = HelperRunFlag()
        process.terminationHandler = { _ in
            onceResume.fire()
        }
        var launchIdentity: ProcessStartIdentity?
        do {
            try process.run()
            let identity = ProcessStartIdentity.current(
                pid: process.processIdentifier)
            launchIdentity = identity
            currentIdentity = identity
            lock.unlock()
            onChildLaunched(process.processIdentifier)
        } catch {
            process.terminationHandler = nil
            lock.unlock()
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            currentProcess = nil
            outcome.exit = .frameworkError
            outcome.stderrTail = "HELPER_LAUNCH_FAILED: \(error.localizedDescription)"
            return outcome
        }

        // 有界 watchdog：到点先 SIGTERM、再 SIGKILL（只操作本软件自己的子进程），
        // 然后以超时事实唤醒等待；唤醒后调用方不会在 worker 线程等待退出。
        // R11.31.20b（P0-1）：预算来自请求本身，绝不再用固定 30s 误杀长时诊断。
        let watchdogBudget = Self.effectiveWatchdogSeconds(
            explicit: watchdogSeconds, request: request)
        queue.asyncAfter(deadline: .now() + watchdogBudget) { [weak self] in
            guard let self else { return }
            guard !onceResume.hasFired else { return }
            watchdogFired.set()
            if process.isRunning {
                if let launchIdentity {
                    _ = ProcessIdentityGuard.signalIfSafe(
                        SIGTERM, expected: launchIdentity,
                        allowExecutableReplacement: true)
                }
                // 有界回收：0.5s 后仍存活则 SIGKILL，绝不无限等待。
                self.queue.asyncAfter(deadline: .now() + 0.5) {
                    if process.isRunning, let launchIdentity {
                        _ = ProcessIdentityGuard.signalIfSafe(
                            SIGKILL, expected: launchIdentity,
                            allowExecutableReplacement: true)
                    }
                    // P1-2：SIGKILL 之后必须有界轮询确认真实退出，再唤醒等待；
                    // 绝不把「信号已发出」当成「进程已回收」。
                    self.confirmChildExitThenResume(
                        process: process, signal: onceResume)
                }
            } else {
                onceResume.fire()
            }
        }
        // 短兜底：terminationHandler 在个别 macOS 版本可能不触发；2s 后
        // 复核进程真实状态，已退出则同样只唤醒一次。
        queue.asyncAfter(deadline: .now() + 2) {
            if !process.isRunning { onceResume.fire() }
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            onceResume.install(continuation)
        }

        // 终止后关闭读端。**watchdog 超时路径绝不再 readToEnd**：宿主脚本可能
        // 留下继承写端的孙进程，readToEnd 会无限阻塞（P2-1 有界返回的硬要求）。
        stdout.fileHandleForReading.readabilityHandler = nil
        stderr.fileHandleForReading.readabilityHandler = nil
        if !watchdogFired.isSet {
            if let rest = try? stdout.fileHandleForReading.readToEnd(), !rest.isEmpty {
                buffer.append(rest)
            }
            if let rest = try? stderr.fileHandleForReading.readToEnd(), !rest.isEmpty {
                stderrBox.append(rest)
            }
        }
        buffer.flush()
        buffer.drain(
            into: &outcome,
            stderrTail: stderrBox.text())
        process.terminationHandler = nil
        lock.lock()
        // R11.31.20b（P1-2）：只有确认子进程**已退出**才清空跟踪。若 watchdog
        // 超时且回收未确认，保留 currentProcess/currentIdentity，让
        // `isChildRunning()` 能如实报告存活，供 finish() 的租约回收判定使用。
        let childStillRunning = process.isRunning
        if !childStillRunning {
            currentProcess = nil
            currentIdentity = nil
        }
        lock.unlock()
        if childStillRunning {
            clearTrackingAfterExit(process: process)
        }

        if watchdogFired.isSet {
            // P2-1：watchdog 到期 = 未确认终态，绝不当成功；exit 统一为 .unknown。
            // 不得读取仍在运行进程的 terminationStatus / terminationReason。
            outcome.exit = .unknown
            outcome.interrupted = false
            outcome.stderrTail += "\nwatchdog timeout after \(watchdogBudget)s"
        } else {
            // 显式 exit(143) 与「被本进程 SIGTERM 杀掉」(terminationStatus 15) 都要
            // 归为「被停止」；两者都不代表设备停止，也都不得改写已锁存的终态。
            if process.terminationReason == .uncaughtSignal {
                // 只有 SIGTERM(15)/SIGINT(2) 算"被停止"；SIGSEGV(11)/SIGBUS(10) 等
                // 属于异常崩溃，必须与用户停止区分（P1-3）。
                let status = process.terminationStatus
                outcome.exit = (status == SIGTERM || status == SIGINT)
                    ? .terminated
                    : .unknown
                if outcome.exit == .unknown {
                    outcome.stderrTail += "\nterminated by signal \(status)"
                }
            } else {
                outcome.exit = DeepRestoreHelperExit(code: process.terminationStatus)
            }
            outcome.interrupted = outcome.exit == .terminated
        }
        // 首个有效终态锁存：重复终态只计数，不改变设备结果。
        var latched: DeepRestoreDeviceResult?
        var duplicates = 0
        var callbacks = 0
        for event in outcome.events {
            switch event {
            case .terminal(_, let status):
                let mapped: DeepRestoreDeviceResult =
                    status.lowercased() == "successful" ? .success : .failure
                if latched == nil { latched = mapped } else { duplicates += 1 }
            case .callback:
                callbacks += 1
            case .logFile(_, let bytes):
                outcome.logBytes = bytes
            default:
                break
            }
        }
        outcome.terminalDeviceResult = latched
        outcome.duplicateTerminalCount = duplicates
        outcome.callbackCount = callbacks
        return outcome
    }

    func probe(request: DeepRestoreProbeRequest) async -> (exit: Int32, output: String) {
        let process = Process()
        process.executableURL = request.helperURL
        process.arguments = request.arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return (-1, "PROBE_LAUNCH_FAILED")
        }
        let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        return (process.terminationStatus, String(text.suffix(4 * 1024)))
    }

    func resetCancelLatch() {
        lock.lock()
        cancelLatched = false
        lock.unlock()
    }

    func terminateChild() {
        lock.lock()
        cancelLatched = true
        let process = currentProcess
        let identity = currentIdentity
        lock.unlock()
        guard let process, process.isRunning else { return }
        // 只终止本软件自己的子进程；语义是「停止诊断进程」，不是「停止设备」。
        _ = ProcessIdentityGuard.signalIfSafe(
            SIGTERM, expected: identity,
            allowExecutableReplacement: true)
    }

    func forceKillChild() {
        lock.lock()
        let process = currentProcess
        let identity = currentIdentity
        lock.unlock()
        guard let process, process.isRunning else { return }
        _ = ProcessIdentityGuard.signalIfSafe(
            SIGKILL, expected: identity,
            allowExecutableReplacement: true)
    }

    /// R11.31.20b（P1-2）：SIGKILL 之后的有界退出确认参数（0.05s × ≤40 ≈ 2s）。
    private let watchdogExitPollIntervalSeconds: TimeInterval = 0.05
    private let watchdogExitPollMaxSeconds: TimeInterval = 2

    /// 有界轮询确认子进程真实退出后再唤醒等待（P1-2）。
    ///
    /// 到点仍存活则**照样**唤醒（有界返回不可协商），但此时不会清空跟踪，
    /// `isChildRunning()` 仍会报告存活，`finish()` 据此保留租约。
    private func confirmChildExitThenResume(
        process: Process,
        signal: HelperRunResumeSignal
    ) {
        pollChildExit(
            process: process,
            signal: signal,
            deadline: Date().addingTimeInterval(watchdogExitPollMaxSeconds))
    }

    private func pollChildExit(
        process: Process,
        signal: HelperRunResumeSignal,
        deadline: Date
    ) {
        guard process.isRunning, Date() < deadline else {
            signal.fire()
            return
        }
        queue.asyncAfter(deadline: .now() + watchdogExitPollIntervalSeconds) { [weak self] in
            guard let self else {
                signal.fire()
                return
            }
            self.pollChildExit(
                process: process, signal: signal, deadline: deadline)
        }
    }

    /// 后台有界清理：run 返回时子进程尚未确认退出，则在其后真实退出时再清空
    /// 跟踪。绝不覆盖后一次 run 建立的当代跟踪（按进程实例身份比较）。
    private func clearTrackingAfterExit(process: Process, attempts: Int = 40) {
        queue.asyncAfter(deadline: .now() + watchdogExitPollIntervalSeconds) { [weak self] in
            guard let self else { return }
            lock.lock()
            let stillTracked = self.currentProcess === process
            lock.unlock()
            guard stillTracked else { return }
            if !process.isRunning || attempts <= 0 {
                lock.lock()
                if self.currentProcess === process {
                    self.currentProcess = nil
                    self.currentIdentity = nil
                }
                lock.unlock()
                return
            }
            self.clearTrackingAfterExit(process: process, attempts: attempts - 1)
        }
    }

    /// P2-2/T9：只读取本软件子进程的存活事实（进程事实 ≠ 设备状态）。
    ///
    /// R11.31.20b（P1-2）：`process.isRunning` 为真即真；否则用启动时保存的
    /// `ProcessStartIdentity` 做真实存活探测（pid + 启动时间 + 可执行路径 + uid）。
    /// 已回收/僵尸进程不再匹配身份 → false；PID 复用因启动时间不同 → false。
    /// 这样 `currentProcess = nil` 不再把「子进程仍存活」短路成「已回收」。
    func isChildRunning() -> Bool {
        lock.lock()
        let process = currentProcess
        let identity = currentIdentity
        lock.unlock()
        if let process, process.isRunning { return true }
        guard let identity else { return false }
        return identity.stillMatches()
    }

    // MARK: - stderr

    private final class StderrBox {
        private let limit: Int
        private var data = Data()
        private let lock = NSLock()

        init(limit: Int) { self.limit = limit }

        func append(_ chunk: Data) {
            lock.lock(); defer { lock.unlock() }
            guard data.count < limit else { return }
            data.append(chunk)
        }

        func text() -> String {
            lock.lock(); defer { lock.unlock() }
            return String(decoding: data, as: UTF8.self)
        }
    }

    // MARK: - 行缓冲

    private final class EventCollector {
        let onEvent: (DeepRestoreHelperEvent) -> Void
        private var pending: [DeepRestoreHelperEvent] = []
        private let lock = NSLock()
        private var malformedCount = 0

        func noteMalformed() {
            lock.lock(); malformedCount += 1; lock.unlock()
        }

        func malformedTotal() -> Int {
            lock.lock(); defer { lock.unlock() }
            return malformedCount
        }

        init(onEvent: @escaping (DeepRestoreHelperEvent) -> Void) {
            self.onEvent = onEvent
        }

        func deliver(_ event: DeepRestoreHelperEvent) {
            // 数组写必须在锁内：deliver 会被 stdout 读线程调用（P1-3）。
            lock.lock()
            pending.append(event)
            lock.unlock()
            DispatchQueue.main.async { [weak self] in
                self?.onEvent(event)
            }
        }

        func takeAll() -> [DeepRestoreHelperEvent] {
            lock.lock(); defer { lock.unlock() }
            let copy = pending
            pending.removeAll()
            return copy
        }
    }

    private final class LineBuffer {
        private let collector: EventCollector
        private var data = Data()
        private let lock = NSLock()

        init(collector: EventCollector) {
            self.collector = collector
        }

        func append(_ chunk: Data) {
            lock.lock()
            data.append(chunk)
            var lines: [String] = []
            while let newline = data.firstIndex(of: 0x0A) {
                let lineData = data[data.startIndex..<newline]
                data.removeSubrange(data.startIndex...newline)
                lines.append(String(decoding: lineData, as: UTF8.self))
            }
            lock.unlock()
            for line in lines { feed(line) }
        }

        func flush() {
            lock.lock()
            let rest = data
            data.removeAll()
            lock.unlock()
            guard !rest.isEmpty else { return }
            // 半行：按 malformed 计，绝不当成合法事件。
            let text = String(decoding: rest, as: UTF8.self)
            collector.noteMalformed()
            collector.deliver(.unknown(kind: "partial-line:\(text.prefix(64))"))
        }

        func drain(into outcome: inout DeepRestoreHelperOutcome, stderrTail: String) {
            outcome.events.append(contentsOf: collector.takeAll())
            outcome.stderrTail = stderrTail
            outcome.malformedLineCount += collector.malformedTotal()
        }

        private func feed(_ line: String) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            guard trimmed.utf8.count <= DeepRestoreHelperJSONL.maximumLineBytes else {
                maybeMalformed()
                return
            }
            guard let event = DeepRestoreHelperJSONL.decode(line: trimmed) else {
                maybeMalformed()
                return
            }
            collector.deliver(event)
        }

        private func maybeMalformed() {
            collector.noteMalformed()
            collector.deliver(.unknown(kind: "malformed"))
        }
    }
}


/// R11.31.20（P2-1）：exactly-once resume 状态机。
///
/// `terminationHandler`、watchdog 与短兜底可能竞争；只有第一个信号生效。
/// 若信号早于 `continuation` 建立，则先锁存，`install` 时立即 resume，绝不丢信号。
final class HelperRunResumeSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var continuation: CheckedContinuation<Void, Never>?

    var hasFired: Bool {
        lock.lock(); defer { lock.unlock() }
        return fired
    }

    func fire() {
        lock.lock()
        guard !fired else { lock.unlock(); return }
        fired = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }

    func install(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if fired {
            lock.unlock()
            continuation.resume()
            return
        }
        self.continuation = continuation
        lock.unlock()
    }
}

/// 线程安全布尔标记（watchdog 事实）。
final class HelperRunFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

// MARK: - R11.32A Track A1-7：RestoreOS 成功后 RSD 10 分钟死等守卫（纯 Swift 侧）
//
// 实机缺陷：`mra-deep-restore-helper` 在 RestoreOS 写入成功后可能卡在苹果
// `Creating a timer for 10 minutes` + `Failed to create ecid key for RSD device`
// 的 RSD 重连等待，界面死停 96%。
//
// 安全底线（合同原文）：
// - 必须**同时**命中「明确成功信号 + 过渡态 + 过渡期断开/RSD 异常」且期间无失败终态；
// - 缺少明确成功信号时**绝不触发**；只有断开/RSD 报错而无 RestoreOS 成功时绝不误判；
// - 宽限窗口 15–20 秒可配置（单测注入 0.2s）；宽限期内 helper 正常返回则按原终态。
//
// 本类型只做**纯状态判定**：不启动进程、不发信号、不改设备状态；由
// `RSDDeadWaitSupervisor` 在宽限期满后沿用既有 SIGTERM→SIGKILL 回收子进程。

/// R11.32A（A1-7）RSD 死等守卫。
final class RSDDeadWaitGuard: @unchecked Sendable {
    struct Configuration: Equatable, Sendable {
        /// 宽限窗口秒数；合同要求 15–20s，生产默认 15s（R11.32A3 定档）。
        var graceSeconds: TimeInterval
        /// 上位机 UI 标注（不参与判定）。
        var completionNote: String

        /// R11.32A2（Fix 1.3）：生产宽限期只允许 15...20s。单测通过构造参数
        /// 注入短窗口，绝不走环境变量放宽生产边界。
        static let productionGraceRange: ClosedRange<TimeInterval> = 15...20
        /// R11.32A3（P1-3）：生产默认宽限期定档 15s。
        static let productionDefaultGraceSeconds: TimeInterval = 15

        init(
            graceSeconds: TimeInterval = 15,
            completionNote: String = L10n.t(
                "RestoreOS 写入成功，已跳过 RSD 10 分钟等待")
        ) {
            self.graceSeconds = max(0.05, graceSeconds)
            self.completionNote = completionNote
        }

        static func fromEnvironment(
            _ environment: [String: String] =
                ProcessInfo.processInfo.environment
        ) -> Configuration {
            let raw = environment["MRA_RSD_GUARD_GRACE_SECONDS"] ?? ""
            let parsed = TimeInterval(raw.trimmingCharacters(
                in: .whitespacesAndNewlines))
                ?? productionDefaultGraceSeconds
            let clamped = min(
                productionGraceRange.upperBound,
                max(productionGraceRange.lowerBound, parsed))
            return Configuration(graceSeconds: clamped)
        }
    }

    enum LineVerdict: Equatable, Sendable {
        case ignored
        case successSignal
        case transitionSignal
        case rsdAnomaly
        case failureSignal
        /// 本次输入补齐了全部条件，宽限窗口已开始计时。
        case graceStarted
    }

    enum Observation: Equatable, Sendable {
        case notTriggered
        case waitingForGrace(deadlineNanoseconds: UInt64)
        case completed
        case bypassedByNormalTerminal
    }

    private let configuration: Configuration
    private let nowNanoseconds: () -> UInt64
    private let lock = NSLock()

    private var sawFinishedRestoreOSSuccess = false
    private var sawDeviceReturnedSuccess = false
    private var sawRestoreSucceeded = false
    private var sawTransition = false
    private var sawRSDAnomaly = false
    private var sawFailure = false
    private var graceDeadlineNanoseconds: UInt64?
    private var completed = false
    private var bypassed = false

    init(
        configuration: Configuration = Configuration(),
        nowNanoseconds: @escaping () -> UInt64 = {
            MonotonicClock.nowNanoseconds()
        }
    ) {
        self.configuration = configuration
        self.nowNanoseconds = nowNanoseconds
    }

    var graceSeconds: TimeInterval { configuration.graceSeconds }
    var completionNote: String { configuration.completionNote }

    var isCompleted: Bool {
        lock.lock(); defer { lock.unlock() }
        return completed
    }

    var isBypassed: Bool {
        lock.lock(); defer { lock.unlock() }
        return bypassed
    }

    /// 当前是否已开始宽限计时（尚未到期）。
    var isWaitingForGrace: Bool {
        lock.lock(); defer { lock.unlock() }
        return graceDeadlineNanoseconds != nil && !completed && !bypassed
    }

    /// 喂入一行 helper/framework 日志，按子串匹配（不依赖行尾换行）。
    @discardableResult
    func ingest(_ line: String) -> LineVerdict {
        let lowered = line
            .lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
        lock.lock()
        defer { lock.unlock() }
        if completed || bypassed { return .ignored }

        // 1) RSD 异常优先：它本身包含 "failed" 字样，绝不能被失败检测误伤。
        if Self.isRSDAnomaly(lowered) {
            sawRSDAnomaly = true
            return startGraceIfEligible() ? .graceStarted : .rsdAnomaly
        }
        // 2) 失败/报错终态：一旦出现，本次 attempt 永不触发守卫。
        if Self.isFailureSignal(lowered) {
            sawFailure = true
            graceDeadlineNanoseconds = nil
            return .failureSignal
        }
        // 3) 明确成功信号（子串匹配，兼容任意行尾/前缀）。
        if lowered.contains("finished restoreos restore phase: successful") {
            sawFinishedRestoreOSSuccess = true
            return startGraceIfEligible() ? .graceStarted : .successSignal
        }
        if lowered.contains("device returned success") {
            sawDeviceReturnedSuccess = true
            return startGraceIfEligible() ? .graceStarted : .successSignal
        }
        if lowered.contains("restore succeeded") {
            sawRestoreSucceeded = true
            return startGraceIfEligible() ? .graceStarted : .successSignal
        }
        // 4) 过渡态。
        if lowered.contains("changing state from 'restoring' to 'transitioning'")
            || lowered.contains("waiting for device to connect back to host")
            || lowered.contains("to send restore complete event") {
            sawTransition = true
            return startGraceIfEligible() ? .graceStarted : .transitionSignal
        }
        return .ignored
    }

    /// 轮询/到点判定。只有宽限期满且条件仍全部成立时才返回 `.completed`。
    func evaluate(nowNanoseconds nowOverride: UInt64? = nil) -> Observation {
        lock.lock()
        defer { lock.unlock() }
        if completed { return .completed }
        if bypassed { return .bypassedByNormalTerminal }
        guard let deadline = graceDeadlineNanoseconds else {
            return .notTriggered
        }
        let now = nowOverride ?? nowNanoseconds()
        guard now >= deadline else {
            return .waitingForGrace(deadlineNanoseconds: deadline)
        }
        guard isEligibleLocked else {
            graceDeadlineNanoseconds = nil
            return .notTriggered
        }
        completed = true
        return .completed
    }

    /// helper 在宽限期内正常返回：按原终态走，守卫永久让位。
    func markNormalTerminal() {
        lock.lock()
        defer { lock.unlock() }
        guard !completed else { return }
        bypassed = true
        graceDeadlineNanoseconds = nil
    }

    // MARK: - 判定细节

    private var sawExplicitSuccessLocked: Bool {
        sawFinishedRestoreOSSuccess
            || (sawDeviceReturnedSuccess && sawRestoreSucceeded)
    }

    private var isEligibleLocked: Bool {
        sawExplicitSuccessLocked && sawTransition && sawRSDAnomaly && !sawFailure
    }

    /// 返回 true 表示本次调用新开启了宽限窗口。
    private func startGraceIfEligible() -> Bool {
        guard graceDeadlineNanoseconds == nil,
              !completed, !bypassed, isEligibleLocked else { return false }
        graceDeadlineNanoseconds = nowNanoseconds()
            &+ UInt64(configuration.graceSeconds * 1_000_000_000)
        return true
    }

    static func isRSDAnomaly(_ lowered: String) -> Bool {
        lowered.contains("restoreos mode device disconnected")
            || lowered.contains("device disconnected during transition")
            || lowered.contains("failed to create ecid key for rsd device")
    }

    static func isFailureSignal(_ lowered: String) -> Bool {
        // R11.32A2（Fix 1.1）：结构化终态失败 JSON 优先识别。
        if isStructuredTerminalFailure(lowered) { return true }
        // 只认明确的终态失败；宽泛的 "error: " / "failed with" 会因框架常规
        // 告警永久毒化守卫，已按合同移除。
        return lowered.contains("finished restoreos restore phase: failed")
            || lowered.contains("restore failed")
            || lowered.contains("amrestoreerrordomain")
            || lowered.contains("bootability bundle not found")
    }

    /// `{"event":"terminal","status":"Failed","terminal":true}`、
    /// `{"event":"final",...,"deviceResult":"failed"}` 等结构化终态失败。
    /// 输入已小写化，但 JSON 结构（括号/引号）保持合法。
    static func isStructuredTerminalFailure(_ lowered: String) -> Bool {
        let trimmed = lowered.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let event = object["event"] as? String else { return false }
        switch event.lowercased() {
        case "terminal":
            // 没有 terminal:true 的过渡回调不是终态，绝不据此判失败。
            if let terminal = object["terminal"],
               Self.boolValue(terminal) == false {
                return false
            }
            guard let status = object["status"] as? String else { return true }
            return status.lowercased() != "successful"
        case "final":
            if Self.boolValue(object["interrupted"]) == true { return true }
            for key in ["deviceResult", "status", "result", "reason"] {
                if let value = object[key] as? String,
                   value.lowercased().contains("fail") {
                    return true
                }
            }
            return false
        default:
            return false
        }
    }

    /// JSON 布尔值兼容 true / "true" / 1。
    private static func boolValue(_ raw: Any?) -> Bool? {
        if let value = raw as? Bool { return value }
        if let value = raw as? String {
            switch value.lowercased() {
            case "true", "yes", "1": return true
            case "false", "no", "0": return false
            default: return nil
            }
        }
        if let value = raw as? NSNumber { return value.boolValue }
        return nil
    }
}

/// R11.32A（A1-7）：把守卫接到真实 runner 上的薄监督器。
///
/// 宽限期满 → 标记本任务 100% 完成 → 调用既有 `terminateChild()`
/// （SIGTERM，随后既有实现补 SIGKILL），让 `run()` 有界返回并释放租约。
final class RSDDeadWaitSupervisor: @unchecked Sendable {
    private let guardUnit: RSDDeadWaitGuard
    private let terminateChild: () -> Void
    private let lock = NSLock()
    private var graceTask: Task<Void, Never>?
    private var childFinished = false
    private var resolved = false

    init(
        guardUnit: RSDDeadWaitGuard,
        terminateChild: @escaping () -> Void
    ) {
        self.guardUnit = guardUnit
        self.terminateChild = terminateChild
    }

    var completionNote: String { guardUnit.completionNote }

    var isResolved: Bool {
        lock.lock(); defer { lock.unlock() }
        return resolved
    }

    /// 每读到一行 helper/framework 日志都调用（线程安全、幂等）。
    func observe(_ line: String) {
        let verdict = guardUnit.ingest(line)
        guard verdict == .graceStarted else { return }
        lock.lock()
        guard graceTask == nil, !childFinished, !resolved else {
            lock.unlock()
            return
        }
        let task = Task.detached { [weak self] in
            guard let self else { return }
            let nanoseconds = UInt64(
                max(0.05, self.guardUnit.graceSeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            guard self.guardUnit.evaluate() == .completed else { return }
            self.lock.lock()
            let shouldTerminate = !self.childFinished && !self.resolved
            if shouldTerminate { self.resolved = true }
            self.lock.unlock()
            guard shouldTerminate else { return }
            // 沿用既有 SIGTERM → SIGKILL 优雅回收残留 helper，绝不广播。
            self.terminateChild()
        }
        graceTask = task
        lock.unlock()
    }

    /// `run()` 返回后调用：宽限期内正常完成则让位给原终态。
    func childDidFinish() {
        lock.lock()
        childFinished = true
        let task = graceTask
        graceTask = nil
        let alreadyResolved = resolved
        lock.unlock()
        task?.cancel()
        if !alreadyResolved {
            guardUnit.markNormalTerminal()
        }
    }
}
