import Foundation
import Darwin

/// R11.31.20（B3）：Restore 结束检测的独立尾部 watcher。
///
/// 契约边界（与既有 `RestoreStartMonitor` 严格分离）：
/// - `RestoreStartMonitor` 保持「一次触发即停」的一次性契约，**不改变**；
/// - 本类型只负责「这一轮 Restore 何时结束」：终态日志行立即结束；
///   外部强退/拔线兜底 = 「日志静默 ≥ 90s」∧「设备离 DFU/Recovery 或
///   Configurator 进程退出」；
/// - 只读 `log stream` 文本，不发任何设备命令、不落盘任何采集内容。
public enum RestoreEndReason: Equatable, Sendable {
    /// 终态日志行（`ACURestoreFirmwareOperation` + succeeded/failed/installFirmware 完成）。
    case terminalLine(String)
    /// 静默 + 设备/进程事实兜底。
    case silenceFallback
}

/// R11.32A4（GPT #8）：静默兜底判定所需的「成对只读事实」快照。
///
/// 由宿主（CaptureModel）在主线程采样后写入一个带锁的轻量原子盒子；watcher
/// 在自己的计时器队列上**只读快照**（短锁，绝不同步跳主线程），
/// 因此主线程再忙也不会把 watcher 队列卡死。`sessionToken` 保证快照与当前
/// 采集会话成对；`sampledAt` 保证新鲜度。
public struct RestoreEndFacts: Equatable, Sendable {
    public var deviceStillInDFU: Bool
    public var configuratorRunning: Bool
    public var sampledAt: Date
    /// 采集会话身份（与宿主 watcher 代次一致）；nil = 旧调用方未提供。
    public var sessionToken: UInt64?

    public init(
        deviceStillInDFU: Bool,
        configuratorRunning: Bool,
        sampledAt: Date,
        sessionToken: UInt64? = nil
    ) {
        self.deviceStillInDFU = deviceStillInDFU
        self.configuratorRunning = configuratorRunning
        self.sampledAt = sampledAt
        self.sessionToken = sessionToken
    }

    /// 新鲜度判定（允许 1s 的时钟回拨容差）。
    public func isFresh(now: Date, maxAge: TimeInterval) -> Bool {
        let age = now.timeIntervalSince(sampledAt)
        return age >= -1 && age <= max(0, maxAge)
    }
}

/// 有界终止：TERM → 有限宽限 → KILL → 有限宽限；绝不无界 `waitUntilExit()`。
public enum RestoreProcessTermination {
    @discardableResult
    public static func terminateAndWait(
        _ process: Process,
        timeout: TimeInterval
    ) -> Bool {
        guard process.isRunning else { return true }
        process.terminate()
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            let hardDeadline = Date().addingTimeInterval(max(0.05, timeout * 0.5))
            while process.isRunning, Date() < hardDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        return !process.isRunning
    }
}

/// 结束检测的纯语义（可离线单测）。
public enum RestoreEndSemantics {
    /// 静默兜底门槛（秒）：任务书 §2-B3 明确 90s。
    public static let silenceThresholdSeconds: TimeInterval = 90

    /// 终态日志行判定。只有恢复命令/安装固件的终态才算结束；
    /// 任何 DFU/USB 出现/消失都**不是**结束证据。
    public static func terminalSignal(in line: String) -> String? {
        let lower = line.lowercased()
        let isRestoreCommand =
            lower.contains("acurestorefirmwareoperation")
            || lower.contains("acurestorefirmwarecommand")
            || lower.contains("installfirmware")
        guard isRestoreCommand else { return nil }
        let markers = [
            "restore succeeded",
            "restore failed",
            "restore complete",
            "restore completed",
            "restore operation succeeded",
            "restore operation failed",
            "installfirmware completed",
            "installfirmware complete",
            "installfirmware succeeded",
            "installfirmware failed",
            "install firmware complete",
            "install firmware failed",
        ]
        for marker in markers where lower.contains(marker) {
            return marker
        }
        return nil
    }

    /// 兜底判定：静默 ≥ 阈值 ∧（设备已离开 DFU/Recovery 或 Configurator 进程已退出）。
    public static func shouldFallback(
        silentFor seconds: TimeInterval,
        deviceStillInDFU: Bool,
        configuratorRunning: Bool,
        silenceThreshold: TimeInterval = silenceThresholdSeconds
    ) -> Bool {
        guard seconds >= silenceThreshold else { return false }
        return !deviceStillInDFU || !configuratorRunning
    }
}

/// 独立尾部 watcher：消费与 `RestoreStartMonitor` 同源的 `log stream` 行，
/// 命中终态立即回调一次；否则按兜底周期复核静默 + 设备/进程事实。
public final class RestoreEndWatcher: @unchecked Sendable {
    public struct Config: Sendable {
        public var executableURL: URL
        public var predicate: String
        public var silenceThresholdSeconds: TimeInterval
        public var fallbackCheckIntervalSeconds: TimeInterval
        /// 事实快照最大可接受年龄（秒）：超过即视为未知 → 延后静默兜底判定。
        public var factsMaxAgeSeconds: TimeInterval
        /// stop() 终止子进程的有限等待上限（秒）。
        public var terminateWaitTimeout: TimeInterval
        /// 测试注入：覆盖 `log stream` 参数（例如用 `/bin/sh -c` 造一个
        /// 忽略 SIGTERM 的子进程来验证「stop 有界、不阻塞」）。
        public var argumentsOverride: [String]?

        public init(
            executableURL: URL = URL(fileURLWithPath: "/usr/bin/log"),
            // R11.31.20b（P1-5）：默认谓词必须覆盖全部恢复终态家族，否则
            // `ACURestoreFirmwareOperation` / `installFirmware` 的终态行会被
            // `log stream` 在源头过滤掉，watcher 只能退化成 90s 静默兜底。
            // 仍保持单流轻量：只匹配 configurator 进程的恢复命令/安装固件事件。
            predicate: String = #"process CONTAINS[c] "configurator" AND (eventMessage CONTAINS[c] "ACURestoreFirmwareCommand" OR eventMessage CONTAINS[c] "ACURestoreFirmwareOperation" OR eventMessage CONTAINS[c] "installFirmware")"#,
            silenceThresholdSeconds: TimeInterval = RestoreEndSemantics.silenceThresholdSeconds,
            fallbackCheckIntervalSeconds: TimeInterval = 5,
            factsMaxAgeSeconds: TimeInterval = 10,
            terminateWaitTimeout: TimeInterval = 1.5,
            argumentsOverride: [String]? = nil
        ) {
            self.executableURL = executableURL
            self.predicate = predicate
            self.silenceThresholdSeconds = silenceThresholdSeconds
            self.fallbackCheckIntervalSeconds = fallbackCheckIntervalSeconds
            self.factsMaxAgeSeconds = factsMaxAgeSeconds
            self.terminateWaitTimeout = terminateWaitTimeout
            self.argumentsOverride = argumentsOverride
        }

        public var arguments: [String] {
            if let argumentsOverride { return argumentsOverride }
            return ["stream", "--style", "compact", "--level", "debug",
                    "--no-backtrace", "--no-signpost", "--predicate", predicate]
        }
    }

    public typealias EndHandler = @Sendable (RestoreEndReason) -> Void
    public typealias DeviceProbe = @Sendable () -> Bool

    private let config: Config
    private let onEnd: EndHandler
    private let queue = DispatchQueue(label: "com.mra.rlm.end-watcher")
    private let lock = NSLock()
    private var process: Process?
    private var pipe: Pipe?
    private var carry = Data()
    private var lastActivityAt: Date
    private var ended = false
    private var stopped = false
    private var timer: DispatchSourceTimer?
    private let now: () -> Date
    private let deviceStillInDFUProbe: DeviceProbe
    private let configuratorRunningProbe: DeviceProbe
    /// R11.32A4：成对事实快照读取入口（短锁，绝不跳主线程）。
    private let factsProvider: (@Sendable () -> RestoreEndFacts?)?
    /// 本次 watcher 所属采集会话身份：快照 token 不一致 → 视为未知。
    private let expectedSessionToken: UInt64?

    public init(
        config: Config = Config(),
        now: @escaping () -> Date = Date.init,
        deviceStillInDFU: @escaping DeviceProbe,
        configuratorRunning: @escaping DeviceProbe,
        onEnd: @escaping EndHandler,
        factsProvider: (@Sendable () -> RestoreEndFacts?)? = nil,
        expectedSessionToken: UInt64? = nil
    ) {
        self.config = config
        self.now = now
        self.deviceStillInDFUProbe = deviceStillInDFU
        self.configuratorRunningProbe = configuratorRunning
        self.onEnd = onEnd
        self.factsProvider = factsProvider
        self.expectedSessionToken = expectedSessionToken
        self.lastActivityAt = now()
    }

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return process?.isRunning == true && !stopped
    }

    public var hasEnded: Bool {
        lock.lock(); defer { lock.unlock() }
        return ended
    }

    /// 启动 watcher（`log stream` + 兜底计时器）。
    public func start() throws {
        lock.lock()
        guard !stopped, process == nil else { lock.unlock(); return }
        let p = Process()
        p.executableURL = config.executableURL
        p.arguments = config.arguments
        p.standardInput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardOutput = pipe
        process = p
        self.pipe = pipe
        lastActivityAt = now()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.consume(data)
        }
        do {
            try p.run()
        } catch {
            process = nil
            self.pipe = nil
            lock.unlock()
            throw error
        }
        lock.unlock()
        startFallbackTimer()
    }

    public func stop() {
        lock.lock()
        stopped = true
        let p = process
        let pipe = self.pipe
        process = nil
        self.pipe = nil
        lock.unlock()
        timer?.cancel()
        timer = nil
        pipe?.fileHandleForReading.readabilityHandler = nil
        if let p {
            // R11.32A4：有界终止（TERM→宽限→KILL→宽限），绝不无界 waitUntilExit()。
            RestoreProcessTermination.terminateAndWait(
                p, timeout: config.terminateWaitTimeout)
        }
    }

    deinit { stop() }

    /// 行缓冲消费（供 `log stream` 读回调与离线测试共用）。
    public func consume(_ data: Data) {
        lock.lock()
        if ended { lock.unlock(); return }
        carry.append(data)
        var lines: [String] = []
        while let newline = carry.firstIndex(of: 0x0A) {
            let lineData = carry[carry.startIndex..<newline]
            carry = carry[carry.index(after: newline)...]
            if let line = String(data: lineData, encoding: .utf8) {
                lines.append(line)
            }
        }
        lastActivityAt = now()
        lock.unlock()
        for line in lines {
            consume(line: line)
        }
    }

    /// 单行消费：终态立即结束；其他事件行只刷新静默计时。
    public func consume(line: String) {
        guard line.range(
            of: #"^\d{4}-\d{2}-\d{2} "#, options: .regularExpression) != nil
        else { return }
        let signal: String?
        lock.lock()
        if ended || stopped {
            lock.unlock()
            return
        }
        lastActivityAt = now()
        lock.unlock()
        signal = RestoreEndSemantics.terminalSignal(in: line)
        if let signal {
            finish(.terminalLine(signal))
        }
    }

    /// 兜底复核（timer 与测试共用）。返回是否真正结束。
    @discardableResult
    public func evaluateFallback() -> Bool {
        lock.lock()
        if ended || stopped { lock.unlock(); return false }
        let silentFor = now().timeIntervalSince(lastActivityAt)
        lock.unlock()
        let inDFU: Bool
        let running: Bool
        if let factsProvider {
            // R11.32A4（GPT #8）：只用成对事实快照，watcher 队列绝不 `main.sync`。
            guard let facts = factsProvider(),
                  facts.isFresh(now: now(), maxAge: config.factsMaxAgeSeconds),
                  facts.sessionToken == nil
                    || expectedSessionToken == nil
                    || facts.sessionToken == expectedSessionToken else {
                // 快照未知 / 过期 / 会话身份不匹配：延后静默终态判定，绝不提前归档。
                return false
            }
            inDFU = facts.deviceStillInDFU
            running = facts.configuratorRunning
        } else {
            inDFU = deviceStillInDFUProbe()
            running = configuratorRunningProbe()
        }
        guard RestoreEndSemantics.shouldFallback(
            silentFor: silentFor,
            deviceStillInDFU: inDFU,
            configuratorRunning: running,
            silenceThreshold: config.silenceThresholdSeconds) else {
            return false
        }
        finish(.silenceFallback)
        return true
    }

    private func startFallbackTimer() {
        let interval = max(0.05, config.fallbackCheckIntervalSeconds)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            _ = self?.evaluateFallback()
        }
        timer.resume()
        self.timer = timer
    }

    private func finish(_ reason: RestoreEndReason) {
        lock.lock()
        guard !ended, !stopped else { lock.unlock(); return }
        ended = true
        lock.unlock()
        stop()
        onEnd(reason)
    }
}
