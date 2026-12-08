import Foundation
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif

// R10: 预热 Restore 引擎（预解压目录 + 私有 MobileDevice RestoreBundlePath）。
//
// 设计边界（不要放宽）：
//   * 只服务 **M 系列（Apple Silicon）** 的**抹盘 Restore**。T2（CPID 0x8012）
//     与 Revive 一律不适用；**标准抹盘 Restore 与深度诊断 Restore 两条路径
//     都允许**，复用同一 helper 契约。资格判断集中在
//     `PrewarmRestoreEligibility.allows`，调用方不得绕过。
//   * 预解压目录只读消费：runner 不创建/删除/写入 bundle 内任何文件；helper 的
//     日志、LogData 与租约路径必须位于 bundle 之外。helper 会以 Restore 前后
//     元数据快照证明目录未被改写。
//   * 严格终态语义：`restore_started` 的 `asyncResult` 只是异步启动布尔值，
//     永远不是完成或成功。只有回调终态 `status=Successful` 才算设备成功；
//     runner 的 `succeeded` 也只由该终态决定。
//   * 终态后不长期空等：helper 自己只保留 ≤5 s 的刷盘窗口；runner 在收到终态
//     后再等 `drainTimeout + 1 s` 仍未退出就会终止子进程，并把已锁存的终态
//     作为结果返回。
//   * 隐私：argv/stdout 只出现会话盐派生的指纹，绝不出现原始 ECID。
//
// 可注入 seam：`PrewarmRestoreExecuting`。真实实现是 `PrewarmRestoreRunner`；
// 测试可用 fake helper 脚本或 fake 执行器，不接触真机、不 dlopen 私有框架。

// MARK: - 资格

/// 预热引擎的唯一资格判断。
///
/// - 只允许 `operation == .restore`（Revive 等任何其它操作都返回 false）。
/// - **标准抹盘 Restore 与深度诊断 Restore 都允许**：`isDeep` 只描述调用方
///   当前工作区模式，不是预热资格条件；两条路径复用同一 helper `run` 契约。
/// - CPID `0x8012` 是 T2，不是 Apple Silicon，返回 false；CPID 0 视为未识别，
///   同样 fail-closed 返回 false。
struct PrewarmRestoreEligibility {
    /// T2（BridgeOS）芯片 ID。预热目录通道只验证过 Apple Silicon。
    static let t2CPID: UInt32 = 0x8012

    static func allows(cpid: UInt32, operation: RestoreOperation, isDeep: Bool) -> Bool {
        // isDeep 保留在签名中以兼容标准/深度两条调用路径；二者资格相同。
        _ = isDeep
        guard operation == .restore || operation == .revive else { return false }
        guard cpid != 0, cpid != t2CPID else { return false }
        return true
    }
}

// MARK: - 请求

/// 一次预热 Restore 子进程调用参数。
///
/// 字段刻意与 `DeepRestoreHelperRequest` 对齐；`arguments` 是 helper 的完整
/// 参数表。`outputDirectoryURL` / `sessionSaltHex` 是 helper 现有契约要求的
/// 额外两项（日志目录与指纹盐），调用方从会话证据路径派生即可。
struct PrewarmRestoreRequest: Equatable, Sendable {
    /// helper 可执行文件（`Contents/Helpers/mra-deep-restore-helper`）。
    var helperURL: URL
    /// 预解压 IPSW 目录（`RestoreBundlePath`）。
    var bundleURL: URL
    /// 原 IPSW 文件绝对路径；供 MobileDevice `RestoreBundleOriginalPathOverride`。
    var originalIPSWPath: URL? = nil
    /// Stable host-local anonymous device key; same ECID across attempts must
    /// map to the same lock path. Never logged.
    var stableDeviceKey: String = ""
    /// 框架文件日志（helper 以 O_CREAT|O_APPEND|O_NOFOLLOW 写入）。
    var logURL: URL
    /// helper 的 `--output-dir`（LogData.bin 落盘处）；不得位于 bundle 内。
    var outputDirectoryURL: URL
    /// 16 字节会话盐的 32 位十六进制字符串。
    var sessionSaltHex: String
    /// 「盐 + ECID」派生的 64 位十六进制指纹；永远不是原始 ECID。
    var expectedFingerprint: String
    var cpid: UInt32
    var bdid: UInt32
    /// P1-2: selected IPSW BuildManifest SHA-256 binding.
    var expectedBuildManifestSHA256: String = ""
    /// 等待设备终态的总预算（秒）。真机抹盘 Restore 需要数分钟。
    var terminalTimeout: TimeInterval = 3600
    /// 收到终态后允许子进程刷盘/退出的窗口（秒）。不是总等待预算。
    var drainTimeout: TimeInterval = 5
    /// 缺少该确认时 helper 必须在接触框架前 fail-closed。
    var confirmErase: Bool = false
    /// R11.16: .restore = erase-restore; .revive = local prewarm revive.
    var operation: RestoreOperation = .restore

    /// helper 参数表。顺序固定，便于测试断言。
    ///
    /// 与旧 IPSW 路径的差异只有两处：`--ipsw` 换成 `--prewarm-bundle`，
    /// 且不传任何 `--expected-ipsw-*` 文件身份参数（目录不是 IPSW 文件）。
    var arguments: [String] {
        var args: [String] = [
            "run",
            "--mode", operation == .revive ? "revive" : "erase-restore",
            "--match-by-identity",
            "--prewarm-bundle", Self.restoreBundlePathArgument(bundleURL),
            "--log-path", logURL.path,
            "--output-dir", outputDirectoryURL.path,
            "--session-salt", sessionSaltHex,
            "--expected-fingerprint", expectedFingerprint,
            "--expected-cpid", String(format: "0x%04X", cpid),
            "--expected-bdid", String(format: "0x%04X", bdid),
            "--terminal-timeout", String(Self.wholeSeconds(terminalTimeout)),
            "--drain-timeout", String(Self.wholeSeconds(drainTimeout)),
        ]
        if let originalIPSWPath {
            args.append(contentsOf: [
                "--original-ipsw-path", originalIPSWPath.path
            ])
        }
        if !expectedBuildManifestSHA256.isEmpty {
            args.append(contentsOf: [
                "--expected-prewarm-build-manifest-sha256",
                expectedBuildManifestSHA256
            ])
        }
        if operation == .revive {
            args.append("--confirm-revive")
        } else if confirmErase {
            args.append("--confirm-erase-restore")
        }
        return args
    }

    /// Private MobileDevice's directory mode concatenates `/BootabilityBundle`
    /// onto RestoreBundlePath. Without the trailing slash the bundle segment is
    /// glued to the name and macOS 27 reports "bootability bundle not found".
    static func restoreBundlePathArgument(_ bundleURL: URL) -> String {
        let path = bundleURL.path
        return path.hasSuffix("/") ? path : path + "/"
    }

    private static func wholeSeconds(_ value: TimeInterval) -> Int {
        max(1, Int(value.rounded(.up)))
    }
}

// MARK: - 结果

/// 一次预热 Restore 的结论。
///
/// `succeeded` **只**由最终回调终态 `status=Successful` 决定；退出码 0、
/// `asyncResult == 1`、`final.deviceResult == "success"` 都不能单独构成成功。
struct PrewarmRestoreOutcome: Equatable, Sendable {
    enum Status: String, Equatable, Sendable {
        /// 观察到终态 Successful（唯一成功状态）。
        case succeeded
        /// 观察到终态 Failed；设备结果已知为失败。
        case deviceFailed
        /// helper 正常退出但没有任何终态（设备结果未知）。
        case noTerminal
        /// helper 在前置校验阶段拒绝；未发起 Restore。
        case refused
        /// 私有框架/ABI 错误；未发起 Restore。
        case frameworkError
        /// helper 不存在或不可执行。
        case helperUnavailable
        /// 子进程启动失败。
        case launchFailed
        /// runner 在 terminalTimeout 内没有等到终态并终止了子进程。
        case timedOut
        /// 协议不成立（例如退出 0 但没有终态、无法解析输出）。
        case protocolError
        /// 预解压目录完整性信号无效。
        case bundleInvalid
    }

    var status: Status
    /// 是否建议回退到既有 IPSW/cfgutil 路径。
    ///
    /// 只在「预热通道尚未发起 Restore 或明确不可用」时为 true；设备已在
    /// Restore 中或结果未知（noTerminal/timedOut/deviceFailed）时为 false，
    /// 避免在设备状态未知时盲目回退发起第二次擦除。
    var fallbackSuggested: Bool
    /// 原始终态字符串（如 `Successful` / `Failed`），没有终态时为 nil。
    var terminalStatus: String?
    /// 子进程退出码；被信号终止时可能是信号值。
    var exitCode: Int32?
    var interrupted: Bool
    var malformedLineCount: Int
    /// 仅说明 helper 曾报告异步启动；**不代表成功**。
    var asyncRestoreStarted: Bool
    /// helper 报告的 bundle 只读消费结果；没有该信号时为 nil。
    var bundleUnchanged: Bool?
    /// 供 UI/日志使用的事实说明（不含原始 ECID）。
    var diagnostics: [String]
    var finalReason: String? = nil
    var finalInterrupted: Bool? = nil
    var finalTerminal: Bool? = nil

    /// 只有终态 Successful 才算成功。
    var succeeded: Bool { status == .succeeded }

    /// P2-4: only a pre-device failure may auto-route to official cfgutil.
    /// Any restore_started/terminal/timeout/unknown outcome is ineligible.
    var preDeviceFallbackAllowed: Bool {
        // 终态一旦出现就绝不允许第二次启动（含 final 事件声明的 terminal）。
        guard !asyncRestoreStarted, terminalStatus == nil, finalTerminal != true else {
            return false
        }
        switch status {
        case .helperUnavailable, .launchFailed, .bundleInvalid:
            return true
        case .refused, .frameworkError:
            let reasons = Set(diagnostics.compactMap { line -> String? in
                guard let range = line.range(of: "HELPER_REFUSED:") else { return nil }
                return String(line[range.upperBound...])
            })
            let whitelist: Set<String> = [
                "PREWARM_BUNDLE_NOT_FOUND",
                "PREWARM_BUNDLE_NOT_DIRECTORY", "PREWARM_BUNDLE_NOT_ABSOLUTE",
                "PREWARM_BUNDLE_NOT_READ_ONLY",
                "PREWARM_BUNDLE_SYMLINK", "PREWARM_BUNDLE_UNREADABLE",
                "PREWARM_BUILD_MANIFEST_MISMATCH", "FRAMEWORK_NOT_LOADABLE",
                "FRAMEWORK_VERSION_UNVERIFIED", "DEFAULT_OPTIONS_UNAVAILABLE",
                "ENABLE_FILE_LOGGING_FAILED", "REGISTRATION_FAILED",
            ]
            return !reasons.isEmpty && reasons.isSubset(of: whitelist)
        case .succeeded, .deviceFailed, .noTerminal, .timedOut, .protocolError:
            return false
        }
    }
}

// MARK: - 注入 seam

/// R11.17: per-device advisory lock. Different fingerprints never conflict;
/// same fingerprint fails closed with LEASE_BUSY.
final class PrewarmDeviceLease: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32 = -1
    let path: String

    init(fingerprint: String, stableDeviceKey: String = "") {
        let stable = stableDeviceKey.isEmpty ? fingerprint : stableDeviceKey
        let digest = SHA256.hash(data: Data(stable.utf8))
        let prefix = digest.map { String(format: "%02x", $0) }.joined().prefix(16)
        path = PrewarmTempPaths.tempRootURL().path
            + "/mra-prewarm-\(prefix).lock"
    }

    func acquire() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard descriptor < 0 else { return false }
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return false
        }
        descriptor = fd
        return true
    }

    func release() {
        lock.lock(); defer { lock.unlock() }
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit { release() }
}

/// 预热 Restore 执行器 seam。真实实现 `PrewarmRestoreRunner`；测试/上层会话
/// 可以注入 fake，不启动真实子进程，也不接触真机。
protocol PrewarmRestoreExecuting: AnyObject {
    var onLine: (@Sendable (String) -> Void)? { get set }
    var onProcessLaunched: (@Sendable () -> Void)? { get set }
    var onStderrLine: (@Sendable (String) -> Void)? { get set }
    func run(request: PrewarmRestoreRequest) async -> PrewarmRestoreOutcome
    /// 只对本次 runner 自己启动的子进程发送 SIGTERM；不代表设备停止。
    func terminateChild()
}

// MARK: - 真实实现

/// 真实执行器：独立签名 helper 子进程 + JSONL stdout 解析。
///
/// 安全性：
/// - 启动前先在 App 侧复核资格、确认抹盘、bundle 真实性（目录/非 symlink/
///   只读路径重叠）与 helper 可执行性；不满足时绝不启动子进程。
/// - 以 `Process` + 独立 Pipe 读取 stdout/stderr；先取尽输出，再以
///   `terminationHandler` 条件变量确定性等待退出，避免管道写满死锁与
///   `waitUntilExit()` 在异步上下文中的挂起。
/// - 收到终态后最多等待 `drainTimeout + 1 s`；仍未退出则 SIGTERM（再 1 s
///   仍未退出则 SIGKILL），已锁存的终态不受影响。
final class PrewarmRestoreRunner: PrewarmRestoreExecuting,
    PrewarmRawByteEmitting, @unchecked Sendable {
    /// R10 integration seam: every raw JSONL line is forwarded here before
    /// parsing, so the App can feed `RestoreProgressEngine` in real time.
    /// Called from the pipe reader thread; callers must hop to MainActor.
    var onLine: (@Sendable (String) -> Void)?
    var onProcessLaunched: (@Sendable () -> Void)?
    var onStderrLine: (@Sendable (String) -> Void)?
    /// R11.31.11（P0）：原始管道字节 seam。stdout/stderr 上读到的 `Data` **原样**
    /// 回调——不裁剪、不补换行、不按 UTF-8 重编码；退出后的残余排空同样透传。
    /// 只用于 `PrewarmRestoreEngine` 的 stdout.raw/stderr.raw 原始证据。
    var onRawBytes: (@Sendable (PrewarmRawByteStream, Data) -> Void)?
    private let lock = NSLock()
    private var cancelRequested = false
    private var activeProcess: Process?
    private var activeIdentity: ProcessStartIdentity?
    private let stderrByteLimit = 8 * 1024
    private let stderrLineLock = NSLock()
    private var stderrLineResidue = ""
    private static let maximumLineBytes = 256 * 1024

    func run(request: PrewarmRestoreRequest) async -> PrewarmRestoreOutcome {
        if let refusal = Self.preflight(request) { return refusal }
        let deviceLease = PrewarmDeviceLease(
            fingerprint: request.expectedFingerprint,
            stableDeviceKey: request.stableDeviceKey)
        guard deviceLease.acquire() else {
            return PrewarmRestoreOutcome(
                status: .refused,
                fallbackSuggested: false,
                terminalStatus: nil,
                exitCode: 2,
                interrupted: false,
                malformedLineCount: 0,
                asyncRestoreStarted: false,
                bundleUnchanged: nil,
                diagnostics: ["LEASE_BUSY"])
        }
        defer { deviceLease.release() }

        let process = Process()
        process.executableURL = request.helperURL
        process.arguments = request.arguments
        process.currentDirectoryURL = request.outputDirectoryURL
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        let collector = EventCollector()
        collector.lineHandler = onLine
        // R11.31.11（P0）：在启动子进程前锁定原始字节回调，读线程只读到本地
        // 捕获值，绝不与调用方后续的 property 赋值竞争。
        let rawByteEmitter = onRawBytes
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            collector.append(data)
            rawByteEmitter?(.stdout, data)
        }
        let stderrBox = StderrBox(limit: stderrByteLimit)
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            stderrBox.append(data)
            rawByteEmitter?(.stderr, data)
            guard let self else { return }
            self.consumeStderrLines(data)
        }

        let exitMonitor = ProcessExitMonitor()
        exitMonitor.install(on: process)

        lock.lock()
        guard !cancelRequested else {
            lock.unlock()
            return Self.refusal(.refused, "CANCEL_REQUESTED_BEFORE_LAUNCH")
        }
        activeProcess = process
        activeIdentity = ProcessStartIdentity.current(
            pid: process.processIdentifier)
        do {
            try process.run()
            activeIdentity = ProcessStartIdentity.current(
                pid: process.processIdentifier)
            let revokedAtLaunch = cancelRequested
            lock.unlock()
            if !revokedAtLaunch {
                onProcessLaunched?()
            }
            if revokedAtLaunch {
                terminateChild()
                return Self.refusal(.refused, "CANCEL_REQUESTED_AT_LAUNCH")
            }
        } catch {
            lock.unlock()
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            storeActiveProcess(nil)
            return Self.refusal(.launchFailed,
                                "HELPER_LAUNCH_FAILED: \(error.localizedDescription)")
        }

        let startedAt = Date()
        let childIdentity = ProcessStartIdentity.current(
            pid: process.processIdentifier)
        let terminalTimeout = max(0.2, request.terminalTimeout)
        let drainWatchdog = max(0.2, request.drainTimeout) + 1.0
        var didTimeOut = false
        var terminatedAfterTerminal = false

        while !exitMonitor.hasExited {
            // 20 ms 轮询：既能让终态后尽快返回，也不长期占用线程。
            try? await Task.sleep(for: .milliseconds(20))
            let now = Date()
            let snapshot = collector.snapshot()
            if let observed = snapshot.terminalObservedAt,
               now.timeIntervalSince(observed) >= drainWatchdog {
                // 终态已锁存；helper 却迟迟不退出。短窗口后强制收尾。
                terminatedAfterTerminal = true
                await Self.terminateAndWait(process, identity: childIdentity, monitor: exitMonitor, grace: 1.0)
                break
            }
            if now.timeIntervalSince(startedAt) >= terminalTimeout {
                didTimeOut = true
                await Self.terminateAndWait(process, identity: childIdentity, monitor: exitMonitor, grace: 1.0)
                break
            }
        }
        // 不用 waitUntilExit()：它依赖 run loop 通知，在异步测试/后台队列组合下
        // 可能在子进程已退出后仍不返回。terminationHandler + NSCondition 是
        // 确定性的等待方式。
        var didFailToReap = false
        if !exitMonitor.wait(until: Date().addingTimeInterval(2.0)) {
            didFailToReap = true
        }

        // 终止后关闭读端，取尽残余字节，再结束 readabilityHandler。
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        if didFailToReap {
            // 最后手段：关闭读端，绝不因一个失控的 helper 永久挂住 App。
            stdoutPipe.fileHandleForReading.closeFile()
            stderrPipe.fileHandleForReading.closeFile()
        } else {
            // R11.31.11（P0）：绝不使用无超时的 `readToEnd()`。子进程派生的
            // 后台孙进程可能继承管道写端，`readToEnd()` 会永久阻塞并把一次
            // 普通点击卡成彩虹球。改为 O_NONBLOCK 读尽 + 共享 ≤1.5s 有界轮询，
            // 正常退出（无孙进程）立即读到 EOF，零丢字节；异常继承时必然返回。
            let drainDeadline = DispatchTime.now().uptimeNanoseconds
                + UInt64(Self.residualDrainTimeout * 1_000_000_000)
            await Self.drainResidual(
                stdoutPipe.fileHandleForReading,
                deadline: drainDeadline
            ) { data in
                collector.append(data)
                rawByteEmitter?(.stdout, data)
            }
            await Self.drainResidual(
                stderrPipe.fileHandleForReading,
                deadline: drainDeadline
            ) { data in
                stderrBox.append(data)
                rawByteEmitter?(.stderr, data)
            }
            stdoutPipe.fileHandleForReading.closeFile()
            stderrPipe.fileHandleForReading.closeFile()
        }
        collector.finish()
        storeActiveProcess(nil)
        storeActiveIdentity(nil)

        let state = collector.snapshot()
        let exitSnapshot = exitMonitor.snapshot()
        let terminatedBySignal = exitSnapshot?.reason == .uncaughtSignal
        let exitCode = exitSnapshot?.status ?? -1
        let structuredCancelExit = exitCode == 143
            || (terminatedBySignal && (exitCode == SIGTERM || exitCode == SIGINT))
        let structuredUserCancel = state.finalInterrupted == true
            && state.finalTerminal == false
            && structuredCancelExit
            && state.finalReason == "STOPPED_BY_SIGNAL"
        let interrupted = (terminatedBySignal
            && (exitCode == SIGTERM || exitCode == SIGINT))
            || structuredUserCancel
        let stderrText = stderrBox.text().trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.makeOutcome(
            state: state,
            exitCode: exitCode,
            interrupted: interrupted,
            didTimeOut: didTimeOut,
            terminatedAfterTerminal: terminatedAfterTerminal,
            didFailToReap: didFailToReap,
            stderrText: stderrText)
    }

    func terminateChild() {
        lock.lock()
        cancelRequested = true
        lock.unlock()
        guard let process = activeProcessSnapshot(), process.isRunning else { return }
        let identity = activeIdentitySnapshot()
        // Script helpers are exec'd by /bin/sh; allow executable-path refresh but
        // still require pid + exact start time + uid.
        guard ProcessIdentityGuard.signalIfSafe(
            SIGTERM, expected: identity,
            allowExecutableReplacement: true) else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
            guard process.isRunning else { return }
            _ = ProcessIdentityGuard.signalIfSafe(
                SIGKILL, expected: identity,
                allowExecutableReplacement: true)
        }
    }

    private func storeActiveIdentity(_ identity: ProcessStartIdentity?) {
        lock.lock(); activeIdentity = identity; lock.unlock()
    }

    private func activeIdentitySnapshot() -> ProcessStartIdentity? {
        lock.lock(); defer { lock.unlock() }; return activeIdentity
    }

    /// 同步方法内持锁：避免在 async 上下文中直接调用 NSLock（Swift 6 起为错误）。
    private func storeActiveProcess(_ process: Process?) {
        lock.lock(); defer { lock.unlock() }
        activeProcess = process
    }

    private func activeProcessSnapshot() -> Process? {
        lock.lock(); defer { lock.unlock() }
        return activeProcess
    }

    // MARK: - 启动前复核（绝不接触真机）

    private struct BundleFacts {
        var exists = false
        var isDirectory = false
        var isSymlink = false
        var readable = false
    }

    private static func preflight(_ request: PrewarmRestoreRequest) -> PrewarmRestoreOutcome? {
        // 标准抹盘 Restore 与深度诊断 Restore 共用本 runner；isDeep 不构成资格差异。
        guard PrewarmRestoreEligibility.allows(
            cpid: request.cpid, operation: .restore, isDeep: true) else {
            return refusal(.refused, "PREWARM_INELIGIBLE_CPID")
        }
        guard request.confirmErase else {
            return refusal(.refused, "MISSING_ERASE_CONFIRMATION")
        }
        guard isHex(request.sessionSaltHex, length: 32),
              isHex(request.expectedFingerprint, length: 64) else {
            return refusal(.refused, "INVALID_ARGUMENT")
        }
        guard FileManager.default.isExecutableFile(atPath: request.helperURL.path) else {
            return refusal(.helperUnavailable, "HELPER_MISSING")
        }
        guard request.bundleURL.isFileURL, request.bundleURL.path.hasPrefix("/") else {
            return refusal(.bundleInvalid, "PREWARM_BUNDLE_NOT_ABSOLUTE")
        }
        let facts = inspectBundle(request.bundleURL)
        guard facts.exists else {
            return refusal(.bundleInvalid, "PREWARM_BUNDLE_NOT_FOUND")
        }
        guard !facts.isSymlink else {
            return refusal(.bundleInvalid, "PREWARM_BUNDLE_SYMLINK")
        }
        guard facts.isDirectory else {
            return refusal(.bundleInvalid, "PREWARM_BUNDLE_NOT_DIRECTORY")
        }
        guard facts.readable else {
            return refusal(.bundleInvalid, "PREWARM_BUNDLE_UNREADABLE")
        }
        // runner 不写 bundle；helper 的日志/输出都不允许落在 bundle 内。
        if isInside(request.logURL, request.bundleURL)
            || isInside(request.outputDirectoryURL, request.bundleURL) {
            return refusal(.bundleInvalid, "PREWARM_BUNDLE_NOT_READ_ONLY")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
                atPath: request.outputDirectoryURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return refusal(.refused, "OUTPUT_DIRECTORY_UNAVAILABLE")
        }
        let logDirectory = request.logURL.deletingLastPathComponent()
        guard FileManager.default.fileExists(
                atPath: logDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return refusal(.refused, "LOG_DIRECTORY_UNAVAILABLE")
        }
        return nil
    }

    private static func inspectBundle(_ url: URL) -> BundleFacts {
        var facts = BundleFacts()
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &info)
        }
        guard result == 0 else { return facts }
        facts.exists = true
        let type = info.st_mode & mode_t(S_IFMT)
        facts.isSymlink = type == mode_t(S_IFLNK)
        facts.isDirectory = type == mode_t(S_IFDIR)
        facts.readable = FileManager.default.isReadableFile(atPath: url.path)
        return facts
    }

    /// 路径比较：优先 realpath 自身，其次解析父目录（日志文件可能尚不存在）。
    private static func comparablePath(_ url: URL) -> String {
        let standard = url.standardizedFileURL.path
        if let resolved = standard.withCString({ realpath($0, nil) }) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let parent = url.standardizedFileURL.deletingLastPathComponent()
        if let resolvedParent = parent.path.withCString({ realpath($0, nil) }) {
            defer { free(resolvedParent) }
            return (String(cString: resolvedParent) as NSString)
                .appendingPathComponent(url.lastPathComponent)
        }
        return standard
    }

    private static func isInside(_ child: URL, _ parent: URL) -> Bool {
        let childPath = comparablePath(child)
        let parentPath = comparablePath(parent)
        if childPath == parentPath { return true }
        let prefix = parentPath.hasSuffix("/") ? parentPath : parentPath + "/"
        return childPath.hasPrefix(prefix)
    }

    private static func isHex(_ text: String, length: Int) -> Bool {
        guard text.utf8.count == length else { return false }
        return text.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39)   // 0-9
                || (byte >= 0x41 && byte <= 0x46) // A-F
                || (byte >= 0x61 && byte <= 0x66) // a-f
        }
    }

    private static func refusal(
        _ status: PrewarmRestoreOutcome.Status, _ diagnostic: String
    ) -> PrewarmRestoreOutcome {
        PrewarmRestoreOutcome(
            status: status,
            fallbackSuggested: true,
            terminalStatus: nil,
            exitCode: nil,
            interrupted: false,
            malformedLineCount: 0,
            asyncRestoreStarted: false,
            bundleUnchanged: nil,
            diagnostics: [diagnostic])
    }

    // MARK: - 终态判定

    private static func isSuccessfulTerminal(_ status: String?) -> Bool {
        guard let status else { return false }
        return status.caseInsensitiveCompare("Successful") == .orderedSame
    }

    private static func bundleIntegrityInvalid(_ state: CollectedState) -> Bool {
        if state.bundleIsDirectory == false { return true }
        if state.bundleIsSymlink == true { return true }
        if state.bundleReadable == false { return true }
        if state.bundleReadOnlyConsumed == false { return true }
        if state.bundleUnchanged == false { return true }
        return false
    }

    private static func makeOutcome(
        state: CollectedState,
        exitCode: Int32,
        interrupted: Bool,
        didTimeOut: Bool,
        terminatedAfterTerminal: Bool,
        didFailToReap: Bool,
        stderrText: String
    ) -> PrewarmRestoreOutcome {
        let terminalSuccessful = isSuccessfulTerminal(state.terminalStatus)
        let terminalObserved = state.terminalStatus != nil
        let integrityInvalid = bundleIntegrityInvalid(state)

        var diagnostics: [String] = []
        if let reason = state.refusedReason {
            diagnostics.append("HELPER_REFUSED:\(reason)")
        }
        if let finalReason = state.finalReason {
            diagnostics.append("HELPER_FINAL:\(finalReason)")
        }
        if let deviceResult = state.finalDeviceResult {
            diagnostics.append("HELPER_DEVICE_RESULT:\(deviceResult)")
        }
        if state.malformedLines > 0 {
            diagnostics.append("JSONL_MALFORMED_LINES:\(state.malformedLines)")
        }
        if state.duplicateTerminals > 0 {
            diagnostics.append("DUPLICATE_TERMINALS:\(state.duplicateTerminals)")
        }
        if didTimeOut { diagnostics.append("TERMINAL_TIMEOUT") }
        if terminatedAfterTerminal { diagnostics.append("TERMINATED_AFTER_TERMINAL") }
        if interrupted { diagnostics.append("INTERRUPTED") }
        if state.asyncRestoreStarted {
            diagnostics.append("ASYNC_RESTORE_STARTED_IS_NOT_SUCCESS")
        }
        if integrityInvalid {
            diagnostics.append(terminalSuccessful
                ? "PREWARM_BUNDLE_INTEGRITY_WARNING_AFTER_TERMINAL"
                : "PREWARM_BUNDLE_INTEGRITY_INVALID")
        }
        if let unchanged = state.bundleUnchanged {
            diagnostics.append("PREWARM_BUNDLE_UNCHANGED:\(unchanged)")
        }
        if !stderrText.isEmpty {
            diagnostics.append("STDERR:\(stderrText.suffix(2048))")
        }

        var status: PrewarmRestoreOutcome.Status
        var fallback = false
        if terminalSuccessful {
            // 唯一成功路径：回调终态 Successful。退出码/异步启动值都不能改写。
            status = .succeeded
        } else if terminalObserved {
            // 有终态但不是 Successful：设备结果已知为失败。
            status = .deviceFailed
        } else if integrityInvalid {
            if state.asyncRestoreStarted {
                status = .noTerminal
                fallback = false
                diagnostics.append("ASYNC_RESTORE_STARTED_WITH_BUNDLE_CHANGE")
            } else {
                status = .bundleInvalid
                fallback = true
            }
        } else if didTimeOut {
            // 设备结果未知；此时建议回退可能触发第二次擦除，必须为 false。
            status = .timedOut
            fallback = false
        } else if didFailToReap {
            // helper 在 SIGKILL 后仍未退出：设备状态未知，不给出回退建议。
            status = .protocolError
            fallback = false
            diagnostics.append("HELPER_DID_NOT_EXIT")
        } else if interrupted {
            // Signal termination is never a normal exit-code refusal.
            status = .noTerminal
            fallback = false
        } else if state.refusedReason != nil || exitCode == 2 {
            status = .refused
            fallback = true
        } else if exitCode == 5 {
            status = .frameworkError
            fallback = true
        } else if exitCode == 4 {
            status = .noTerminal
            fallback = false
        } else if exitCode == 0 {
            // 退出 0 但没有终态：helper 契约被违反，绝不当成功。
            status = .protocolError
            fallback = true
            diagnostics.append("EXIT_ZERO_WITHOUT_TERMINAL")
        } else {
            status = .protocolError
            fallback = true
            diagnostics.append("UNEXPECTED_EXIT_CODE:\(exitCode)")
        }

        return PrewarmRestoreOutcome(
            status: status,
            fallbackSuggested: fallback,
            terminalStatus: state.terminalStatus,
            exitCode: exitCode,
            interrupted: interrupted,
            malformedLineCount: state.malformedLines,
            asyncRestoreStarted: state.asyncRestoreStarted,
            bundleUnchanged: state.bundleUnchanged,
            diagnostics: diagnostics,
            finalReason: state.finalReason,
            finalInterrupted: state.finalInterrupted,
            finalTerminal: state.finalTerminal)
    }

    private func consumeStderrLines(_ data: Data) {
        stderrLineLock.lock()
        stderrLineResidue += String(decoding: data, as: UTF8.self)
        let pieces = stderrLineResidue.split(
            separator: "\n", omittingEmptySubsequences: false)
        stderrLineResidue = pieces.last.map(String.init) ?? ""
        let lines = Array(pieces.dropLast())
        stderrLineLock.unlock()
        for line in lines where !line.isEmpty {
            onStderrLine?(String(line))
        }
    }

    private static func terminateAndWait(
        _ process: Process,
        identity: ProcessStartIdentity?,
        monitor: ProcessExitMonitor,
        grace: TimeInterval
    ) async {
        guard !monitor.hasExited else { return }
        _ = ProcessIdentityGuard.signalIfSafe(
            SIGTERM, expected: identity,
            allowExecutableReplacement: true)
        if monitor.wait(until: Date().addingTimeInterval(grace)) { return }
        _ = ProcessIdentityGuard.signalIfSafe(
            SIGKILL, expected: identity,
            allowExecutableReplacement: true)
        _ = monitor.wait(until: Date().addingTimeInterval(1.0))
    }

    // MARK: - 退出后残余排空（有界 / 非阻塞）

    /// R11.31.11（P0）：退出后残余字节排空的总预算。`stdout` 与 `stderr`
    /// 共享同一个截止时间，因此异常继承 FD 时整体最多 1.5s 必然返回。
    static let residualDrainTimeout: TimeInterval = 1.5

    /// 有界、非阻塞的残余排空。
    ///
    /// 先对读端 `O_NONBLOCK` 读尽内核缓冲区；若写端仍被后台孙进程持有，
    /// 在截止时间前以 20ms 间隔轮询，到期立即返回（调用方随后关闭读端）。
    /// 正常退出时写端随子进程关闭，会立即读到 EOF —— 零丢字节且不额外等待。
    private static func drainResidual(
        _ handle: FileHandle,
        deadline: UInt64,
        deliver: @Sendable (Data) -> Void
    ) async {
        let descriptor = handle.fileDescriptor
        guard descriptor >= 0 else { return }
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0 else { return }
        guard fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            return
        }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while DispatchTime.now().uptimeNanoseconds < deadline {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return read(descriptor, base, raw.count)
            }
            if count > 0 {
                deliver(Data(buffer[0..<count]))
                continue
            }
            if count == 0 { return }  // EOF：所有写端已关闭
            if errno == EINTR { continue }
            if errno != EAGAIN && errno != EWOULDBLOCK { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: - 子进程退出监视

    /// 用 `terminationHandler` + `NSCondition` 确定性等待子进程退出。
    ///
    /// 刻意不用 `Process.waitUntilExit()`：它依赖 run loop 通知，在 Swift
    /// 并发测试线程与 Pipe readabilityHandler 并存时，可能在子进程已退出后
    /// 仍不返回（本 runner 的测试已实际复现）。这里改为显式条件变量等待。
    private final class ProcessExitMonitor: @unchecked Sendable {
        private let condition = NSCondition()
        private var exited = false
        private var status: Int32 = -1
        private var reason: Process.TerminationReason = .exit

        func install(on process: Process) {
            process.terminationHandler = { [weak self] finished in
                guard let self else { return }
                self.condition.lock()
                if !self.exited {
                    self.exited = true
                    self.status = finished.terminationStatus
                    self.reason = finished.terminationReason
                }
                self.condition.broadcast()
                self.condition.unlock()
            }
        }

        var hasExited: Bool {
            condition.lock(); defer { condition.unlock() }
            return exited
        }

        /// 等到 `deadline`；返回子进程是否已退出。
        func wait(until deadline: Date) -> Bool {
            condition.lock(); defer { condition.unlock() }
            while !exited {
                if !condition.wait(until: deadline) { break }
            }
            return exited
        }

        func snapshot() -> (status: Int32, reason: Process.TerminationReason)? {
            condition.lock(); defer { condition.unlock() }
            guard exited else { return nil }
            return (status, reason)
        }
    }

    // MARK: - JSONL 收集

    private struct CollectedState {
        var terminalStatus: String?
        var terminalObservedAt: Date?
        var ignoredNonTerminalEvents: Int = 0
        var bundleMutationDetected: Bool = false
        var duplicateTerminals = 0
        var asyncRestoreStarted = false
        var asyncResult: Int32?
        var refusedReason: String?
        var finalDeviceResult: String?
        var finalReason: String?
        var finalInterrupted: Bool?
        var finalTerminal: Bool?
        var bundleIsDirectory: Bool?
        var bundleIsSymlink: Bool?
        var bundleReadable: Bool?
        var bundleReadOnlyConsumed: Bool?
        var bundleUnchanged: Bool?
        var callbackCount = 0
        var malformedLines = 0
    }

    private final class EventCollector: @unchecked Sendable {
        var lineHandler: (@Sendable (String) -> Void)?
        private let lock = NSLock()
        private var buffer = Data()
        private var state = CollectedState()

        func append(_ data: Data) {
            var lines: [String] = []
            lock.lock()
            // P2-3: cap a single unterminated line at 1 MiB; discard overflow
            // but keep any complete lines that follow in the same chunk.
            buffer.append(data)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                if lineData.count <= 1_048_576 {
                    lines.append(String(decoding: lineData, as: UTF8.self))
                } else {
                    state.malformedLines += 1
                }
            }
            if buffer.count > 1_048_576 {
                buffer.removeAll(keepingCapacity: true)
                state.malformedLines += 1
            }
            lock.unlock()
            for line in lines { ingest(line) }
        }

        /// 结尾半行按 malformed 计，绝不当成合法事件。
        func finish() {
            lock.lock()
            let rest = buffer
            buffer.removeAll()
            if !rest.isEmpty { state.malformedLines += 1 }
            lock.unlock()
        }

        func snapshot() -> CollectedState {
            lock.lock(); defer { lock.unlock() }
            return state
        }

        private func ingest(_ line: String) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            lineHandler?(trimmed)
            guard trimmed.utf8.count <= maximumLineBytes,
                  let data = trimmed.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let kind = object["event"] as? String else {
                lock.lock(); state.malformedLines += 1; lock.unlock()
                return
            }
            lock.lock()
            defer { lock.unlock() }
            switch kind {
            case "prewarm_bundle_mutation":
                state.bundleMutationDetected = true
                state.bundleUnchanged = false
            case "terminal":
                // P0: terminal event is only valid with explicit terminal=true.
                guard Self.boolValue(object["terminal"]) == true else {
                    state.ignoredNonTerminalEvents += 1
                    break
                }
                let status = object["status"] as? String ?? ""
                if state.terminalStatus == nil {
                    state.terminalStatus = status
                    state.terminalObservedAt = Date()
                } else {
                    state.duplicateTerminals += 1
                }
            case "restore_started":
                state.asyncRestoreStarted = true
                state.asyncResult = (object["asyncResult"] as? NSNumber)?.int32Value
            case "refused":
                state.refusedReason = object["reason"] as? String ?? "UNKNOWN"
            case "final":
                state.finalDeviceResult = (object["deviceResult"] as? String)?.lowercased()
                state.finalReason = object["reason"] as? String
                state.finalInterrupted = Self.boolValue(object["interrupted"])
                state.finalTerminal = Self.boolValue(object["terminal"])
                if let unchanged = Self.boolValue(object["bundleUnchanged"]) {
                    state.bundleUnchanged = unchanged
                }
            case "prewarm_bundle":
                if let value = Self.boolValue(object["isDirectory"]) {
                    state.bundleIsDirectory = value
                }
                if let value = Self.boolValue(object["isSymlink"]) {
                    state.bundleIsSymlink = value
                }
                if let value = Self.boolValue(object["readable"]) {
                    state.bundleReadable = value
                }
            case "prewarm_bundle_result":
                if let value = Self.boolValue(object["unchanged"]) {
                    state.bundleUnchanged = value
                    state.bundleReadOnlyConsumed = value
                }
                if let value = Self.boolValue(object["readOnlyConsumed"]) {
                    state.bundleReadOnlyConsumed = value
                }
            case "callback":
                state.callbackCount += 1
            default:
                break
            }
        }

        private static func boolValue(_ any: Any?) -> Bool? {
            if let number = any as? NSNumber { return number.boolValue }
            if let text = any as? String {
                switch text.lowercased() {
                case "true", "yes", "1": return true
                case "false", "no", "0": return false
                default: return nil
                }
            }
            return nil
        }
    }

    private final class StderrBox: @unchecked Sendable {
        private let limit: Int
        private var data = Data()
        private let lock = NSLock()

        init(limit: Int) {
            self.limit = limit
        }

        func append(_ chunk: Data) {
            lock.lock(); defer { lock.unlock() }
            guard data.count < limit else { return }
            data.append(chunk.prefix(limit - data.count))
        }

        func text() -> String {
            lock.lock(); defer { lock.unlock() }
            return String(decoding: data, as: UTF8.self)
        }
    }
}
