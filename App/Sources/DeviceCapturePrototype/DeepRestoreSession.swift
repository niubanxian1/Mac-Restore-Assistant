import Foundation
import SwiftUI
import Combine
import CryptoKit
import RestoreLogEngine

/// 深度诊断会话的全局登记表：同一时刻只允许一个主会话和一份证据包。
///
/// 被动自动监听与深度模式共享这一事实来源：深度会话存续期间，
/// 被动路径不得再为同一台 Restore 创建第二个任务。
@MainActor
enum DeepRestoreSessionRegistry {
    private(set) static var activeSessionID: String?

    static var isDeepSessionActive: Bool { activeSessionID != nil }

    static func begin(_ id: String) { activeSessionID = id }
    static func end(_ id: String) {
        if activeSessionID == id { activeSessionID = nil }
    }
}

enum DeepRestorePhase: String, Equatable {
    case idle
    case needsConfirmation
    case blocked
    case verifying
    case running
    case stopping
    case finalizing
    case finished
    case refused

    var isBusy: Bool {
        switch self {
        case .verifying, .running, .stopping, .finalizing: return true
        default: return false
        }
    }
}

/// 可注入的环境，便于离线 Fake 测试。
@MainActor
protocol DeepRestoreSessionEnvironment: AnyObject {
    var helperURL: URL { get }
    var sessionRoot: URL { get }
    var runner: DeepRestoreHelperExecuting { get }
    var lease: RestoreProcessLease { get }
    func currentDevices() -> [DeepRestoreDeviceIdentity]
    /// Apple Configurator / cfgutil 是否已有恢复任务；Finder 常驻不算占用。
    func externalRestoreBusy() -> Bool
    /// 本地 IPSW 是否可用（复用既有固件可用性判断的注入点）。
    func isUsableIPSW(_ url: URL) -> Bool
    /// 孤儿判定用的存活探测（可注入，便于离线测试）。
    func isHelperProcessAlive(_ pid: Int32) -> Bool
    /// 固件库已缓存的整文件 SHA-256（没有则返回 nil，退化为三段采样校验）。
    func wholeFileSHA256(for url: URL) -> String?
    /// 写入/更新诊断子进程 PID 到 `.deep-owner` 记录（可注入以便离线测试失败路径）。
    /// `nonisolated`：真实实现是文件 I/O，必须在子进程回调线程执行，不能跳主线程。
    @discardableResult
    nonisolated func recordHelperPID(leaseURL: URL, pid: Int32) -> Bool
    /// R11.31.20b（P1-6）：读取 IPSW 平台元数据（BuildManifest 投影）。
    ///
    /// 默认实现返回 nil：无元数据的非标准/合成固件保持既有「不阻断」行为。
    /// 真实实现是文件 I/O，**只允许在后台**调用，绝不能阻塞主线程。
    nonisolated func firmwareMetadata(for url: URL) -> IPSWMetadata?
}

extension DeepRestoreSessionEnvironment {
    @discardableResult
    nonisolated func recordHelperPID(leaseURL: URL, pid: Int32) -> Bool {
        DeepRestoreOrphanGuard.write(leaseURL: leaseURL, helperPID: pid)
    }

    /// 默认无元数据：既有测试/无网络场景不会被平台硬过滤误伤。
    nonisolated func firmwareMetadata(for url: URL) -> IPSWMetadata? { nil }
}

struct DeepRestoreEvidencePaths: Equatable, Sendable {
    let sessionDirectory: URL
    /// 子进程直接写入的日志（框架持有，App 不能关闭/刷新它）。
    var helperLog: URL { sessionDirectory.appendingPathComponent("helper/device-restore-output.log") }
    /// 权威原始证据：子进程退出后由 App 以 O_EXCL|O_NOFOLLOW 复制并 fsync 的字节副本。
    var rawLog: URL { sessionDirectory.appendingPathComponent("raw/device-restore-output.log") }
    var helperEvents: URL { sessionDirectory.appendingPathComponent("helper-events.jsonl") }
    var brief: URL { sessionDirectory.appendingPathComponent("diagnostic_brief.md") }
    var derivedLog: URL { sessionDirectory.appendingPathComponent("derived/diagnostic.log") }
    var coverage: URL { sessionDirectory.appendingPathComponent("coverage.txt") }
    var result: URL { sessionDirectory.appendingPathComponent("session-result.json") }
    var session: URL { sessionDirectory.appendingPathComponent("session.json") }
}

/// 深度诊断 Restore 的协调器。
///
/// 安全不变量：
/// 1. 开始按钮只有在「唯一 DFU/Recovery 设备 + CPID/BDID 可展示 + 可取得 ECID +
///    本地有效 IPSW + 显式抹盘确认」全部成立时才可用。
/// 2. 取得互斥后必须**重新核验**同一台设备；拓扑变化使确认失效。
/// 3. 只对刚刚核验通过的那一个设备引用发起一次 Restore（由子进程在同一进程中完成绑定）。
/// 4. 首个有效终态锁定设备结果；重复终态/退出码不得改写已成立的结果。
/// 5. 停止按钮只发送 SIGTERM 给本软件的子进程；它不声称设备已停止。
struct DeepRestoreConfirmationToken: Equatable, Sendable {
    let operation: DeepRestoreOperation
    let fingerprint: String
    let cpid: UInt32
    let bdid: UInt32
    let deviceSignature: String
    let ipswPath: String
    let buildManifestSHA256: String
    let fileIdentity: IPSWFileIdentity?
}

enum DeepRestoreOperation: String, CaseIterable, Sendable {
    case revive
    case eraseRestore

    /// R11.32A6（Track 3 / P0-1）：前置勾选门禁的**单一真源**。
    ///
    /// 只有抹盘 Restore 才要求用户在面板上先勾选确认；保资料 Revive 仅保留
    /// 破坏性确认弹窗（freeze → 弹窗 → consume）这一道用户同意。门禁判定一律
    /// 按**冻结时的 operation** 计算，绝不被运行期可变属性翻转。
    var requiresPrefatoryConfirmation: Bool { self == .eraseRestore }
}

/// R11.32A3（P1-3）：子进程终止来源。
///
/// 用户取消、用户强杀、RSD 守卫回收必须分开记录；守卫回收不是设备终态。
enum DeepRestoreChildTerminationReason: String, Equatable, Sendable {
    case notRequested = "NOT_REQUESTED"
    case userCancel = "USER_CANCEL"
    case userForceKill = "USER_FORCE_KILL"
    case rsdGuardReclaim = "RSD_GUARD_RECLAIM"
    case helperExited = "HELPER_EXITED"
}

/// R11.32A3（P1-3）：延迟 SIGKILL 的同一代绑定判定（纯函数，可离线单测）。
///
/// 只有 attemptID + generation 完全相同、会话仍在运行、且启动时捕获的
/// `ProcessIdentityGuard` 仍匹配时，才允许补发 SIGKILL。
enum DeepRestoreGuardedKillDecision {
    static func maySignal(
        scheduledAttemptID: UUID?,
        currentAttemptID: UUID?,
        scheduledGeneration: UInt64,
        currentGeneration: UInt64,
        phaseIsBusy: Bool,
        identity: ProcessStartIdentity?
    ) -> Bool {
        guard let scheduledAttemptID,
              let currentAttemptID,
              scheduledAttemptID == currentAttemptID,
              scheduledGeneration == currentGeneration,
              phaseIsBusy,
              let identity else { return false }
        guard case .matches = ProcessIdentityGuard.decision(
            expected: identity) else { return false }
        return true
    }
}

/// R11.32A2（Fix 1.2）：把同一 `RSDDeadWaitGuard` / `RSDDeadWaitSupervisor`
/// 接到深度诊断子进程的框架日志上。
///
/// 只读追随 helper 自己写入的日志文件，绝不改写、绝不代写证据；守卫命中后
/// 由 supervisor 沿用既有 `terminateChild()`（SIGTERM）并在 0.5s 后由调用方
/// 补 `forceKillChild()`（SIGKILL）兜底，只作用于本软件自己的子进程。
final class DeepRestoreRSDGuardBridge: @unchecked Sendable {
    private let logURL: URL
    private let guardUnit: RSDDeadWaitGuard
    private let supervisor: RSDDeadWaitSupervisor
    private let pollNanoseconds: UInt64
    private let lock = NSLock()
    /// R11.32A3：排空与轮询可能并发读同一日志偏移，必须串行。
    private let readLock = NSLock()
    private let queue = DispatchQueue(
        label: "com.mra.deeprestore.rsd-guard-follow",
        qos: .utility)
    private var generation: UInt64 = 0
    private var offset: UInt64 = 0
    private var residue = Data()
    private var finished = false

    init(
        logURL: URL,
        configuration: RSDDeadWaitGuard.Configuration = .fromEnvironment(),
        pollNanoseconds: UInt64 = 1_000_000_000,
        terminateChild: @escaping @Sendable () -> Void
    ) {
        self.logURL = logURL
        self.pollNanoseconds = max(10_000_000, pollNanoseconds)
        let guardUnit = RSDDeadWaitGuard(configuration: configuration)
        self.guardUnit = guardUnit
        self.supervisor = RSDDeadWaitSupervisor(
            guardUnit: guardUnit,
            terminateChild: terminateChild)
    }

    /// 守卫是否已按严格组合条件收口（helper 已被本软件终止）。
    var isCompleted: Bool { supervisor.isResolved }

    var completionNote: String { guardUnit.completionNote }

    func start() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        generation &+= 1
        let generation = self.generation
        lock.unlock()
        scheduleNext(generation: generation)
    }

    /// 使用专用串行队列而不是 Swift cooperative 线程池：日志 I/O 即使偶发
    /// 阻塞，也不会占用其它异步测试/会话所需的协作线程。
    private func scheduleNext(generation: UInt64) {
        queue.asyncAfter(
            deadline: .now() + .nanoseconds(Int(pollNanoseconds))) {
            [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = !self.finished && self.generation == generation
            self.lock.unlock()
            guard active else { return }
            self.readNewBytes()
            self.scheduleNext(generation: generation)
        }
    }

    /// 解析新增字节（兼容 \n、\r\n、CR-only），供真实 follower 与单测共用。
    func ingest(_ data: Data) {
        lock.lock()
        var buffer = residue
        buffer.append(data)
        var lines: [String] = []
        while let newline = buffer.firstIndex(where: {
            $0 == 0x0A || $0 == 0x0D
        }) {
            let isCR = buffer[newline] == 0x0D
            let after = buffer.index(after: newline)
            if isCR, after == buffer.endIndex { break }
            var consumed = after
            if isCR, buffer[after] == 0x0A {
                consumed = buffer.index(after: after)
            }
            let line = String(decoding: buffer[buffer.startIndex..<newline],
                              as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex..<consumed)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { lines.append(trimmed) }
        }
        residue = buffer
        lock.unlock()
        for line in lines { supervisor.observe(line) }
    }

    /// R11.32A3（P1-3）：`run()` 返回后先同步排空最后一段日志，再停止追随。
    ///
    /// 排空只影响守卫判定与展示，不改变设备终态；必须先于证据落盘执行，
    /// 确保「已收到的终态 + 已排空的输出」都处理完才写文件。
    func drainAndFinish() {
        lock.lock()
        finished = true
        generation &+= 1
        lock.unlock()
        // 排空：此时轮询代次已失效，排空读取由 readLock 与残余轮询串行。
        readNewBytes()
        supervisor.childDidFinish()
    }

    /// R11.32A4：主线程调用方使用的异步排空入口。
    ///
    /// 排空在工作队列完成（`readLock` 与残余轮询串行，语义与 `drainAndFinish()`
    /// 完全一致），主线程 `await` 期间保持可应答，绝不在主线程等 `readLock`
    /// 或读剩余日志。
    func drainAndFinishAsync() async {
        lock.lock()
        finished = true
        generation &+= 1
        lock.unlock()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                guard let self else { continuation.resume(); return }
                self.readNewBytes()
                self.supervisor.childDidFinish()
                continuation.resume()
            }
        }
    }

    /// `run()` 返回后调用：停止追随并让守卫对正常终态让位。
    func finish() {
        lock.lock()
        finished = true
        generation &+= 1
        lock.unlock()
        supervisor.childDidFinish()
    }

    deinit {
        lock.lock()
        finished = true
        generation &+= 1
        lock.unlock()
    }

    private func readNewBytes() {
        readLock.lock()
        defer { readLock.unlock() }
        guard let handle = try? FileHandle(forReadingFrom: logURL) else {
            return
        }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil else { return }
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return }
        offset += UInt64(data.count)
        ingest(data)
    }
}

// MARK: - R11.32A6（Track 3）深度诊断有界内存日志快照
//
// 合同 §四.2：Sheet 需要「中文简略 ｜ 原始原文」双模式预览，但视图 `body`
// 严禁任何同步读盘。因此把后台增量读取（`ingestProgressTail` 的后台流式读）
// 已经拿到的字节在内存里投影成**有界环形缓冲**：最多 400 行、单行 ≤512 字符、
// 按 attemptID 隔离复位；主线程只发布只读快照。
// 导出仍沿用既有 raw / derived / brief 三条链路，切预览不改变任何导出内容。

/// 内存快照里的一行：时间 / 中文简略 / 原文 三元组 + 是否报错。
struct DeepRestoreMemoryLogLine: Identifiable, Equatable, Sendable {
    let id: Int
    let attemptID: UUID
    let timestampText: String
    let chineseText: String
    let rawOriginalLine: String
    let isErrorLine: Bool
}

/// 只读快照（视图直接消费，不持有缓冲内部状态）。
struct DeepRestoreMemoryLogSnapshot: Equatable, Sendable {
    let attemptID: UUID?
    let lines: [DeepRestoreMemoryLogLine]

    static let empty = DeepRestoreMemoryLogSnapshot(attemptID: nil, lines: [])

    var isEmpty: Bool { lines.isEmpty }
    var chineseText: String { lines.map(\.chineseText).joined(separator: "\n") }
    var rawText: String { lines.map(\.rawOriginalLine).joined(separator: "\n") }
}

/// 后台切行结果：完整行 + 上一块未完结的尾行（carry 由下一块续接）。
struct DeepRestoreMemoryLogChunk: Equatable, Sendable {
    let lines: [String]
    let carry: String
}

/// 纯函数 + 有界存储：不读盘、不启动子进程、不接触任何全局可变状态。
///
/// 不变式（单测锁定）：`lines.count <= maximumLines`、每行
/// `rawOriginalLine.count <= maximumCharactersPerLine`、`attemptID` 变化即整体复位。
struct DeepRestoreMemoryLogBuffer: Equatable, Sendable {
    static let maximumLines = 400
    static let maximumCharactersPerLine = 512
    /// 单块最大 carry 上限：避免无换行巨行把内存撑大。
    static let maximumCarryCharacters = 4_096

    private(set) var attemptID: UUID?
    private var storage: [DeepRestoreMemoryLogLine] = []
    private var nextSequence = 0

    init(attemptID: UUID? = nil) {
        self.attemptID = attemptID
    }

    var snapshot: DeepRestoreMemoryLogSnapshot {
        DeepRestoreMemoryLogSnapshot(attemptID: attemptID, lines: storage)
    }

    mutating func reset(attemptID newAttemptID: UUID? = nil) {
        attemptID = newAttemptID
        storage.removeAll(keepingCapacity: true)
        nextSequence = 0
    }

    /// 按 attemptID 隔离：换代即整体复位，旧会话的行绝不串到新会话。
    mutating func begin(attemptID newAttemptID: UUID) {
        if attemptID != newAttemptID {
            reset(attemptID: newAttemptID)
        }
    }

    /// 追加一块已切好的原文行；返回是否产生了快照变化。
    @discardableResult
    mutating func append(lines rawLines: [String], timestamp: Date) -> Bool {
        guard attemptID != nil, !rawLines.isEmpty else { return false }
        for rawLine in rawLines {
            append(rawLine: rawLine, timestamp: timestamp)
        }
        return !rawLines.isEmpty
    }

    /// 追加单行原文：同时确定性产出时间 + 中文简略，并做双重有界裁剪。
    mutating func append(rawLine: String, timestamp: Date) {
        guard let attemptID else { return }
        let trimmed = rawLine.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else { return }
        let boundedRaw = Self.boundedLine(trimmed)
        let timestampText = RestoreLiveChineseTranslator.timestampText(
            in: boundedRaw, fallback: timestamp)
        let record = DeepRestoreMemoryLogLine(
            id: nextSequence,
            attemptID: attemptID,
            timestampText: timestampText,
            chineseText: Self.chineseBrief(
                for: boundedRaw, timestampText: timestampText),
            rawOriginalLine: boundedRaw,
            isErrorLine: LogErrorClueClassifier.isErrorLine(boundedRaw))
        nextSequence += 1
        storage.append(record)
        if storage.count > Self.maximumLines {
            storage.removeFirst(storage.count - Self.maximumLines)
        }
    }

    /// 单行有界裁剪（保留行首，尾部以省略号收尾），保证 `count <= limit`。
    static func boundedLine(
        _ line: String,
        limit: Int = DeepRestoreMemoryLogBuffer.maximumCharactersPerLine
    ) -> String {
        guard line.count > limit, limit > 1 else { return line }
        return String(line.prefix(limit - 1)) + "…"
    }

    /// 中文简略：复用既有 `RestoreLiveChineseTranslator`（单一真源，不重建词典）。
    /// 未命中已知里程碑时，如实标为「设备日志（未分类）」并附行首摘要，
    /// 绝不伪造中文结论。
    static func chineseBrief(for rawLine: String, timestampText: String) -> String {
        if let translated = RestoreLiveChineseTranslator.translate(
            line: rawLine, source: .prewarmFramework,
            timestampText: timestampText) {
            return translated.text
        }
        let compact = rawLine.count > 120
            ? String(rawLine.prefix(119)) + "…"
            : rawLine
        return "设备日志（未分类）：" + compact
    }

    /// **后台**调用：把新读到的字节按 `\n` 切行，只保留本块最后 `maximumLines` 行，
    /// 并把未完结尾行作为 carry 交给下一块续接。不做任何磁盘 I/O。
    static func splitLines(
        carry: String,
        chunk: Data,
        maximumLines: Int = DeepRestoreMemoryLogBuffer.maximumLines,
        maximumCharactersPerLine: Int = DeepRestoreMemoryLogBuffer.maximumCharactersPerLine
    ) -> DeepRestoreMemoryLogChunk {
        // Swift 的 Character 会把 CRLF 视为单个字素，"\n" 切不开 "\r\n"；
        // 先归一化 CRLF（跨块时 carry 与 chunk 先拼接再归一化，不丢半个换行）。
        let text = (carry + String(decoding: chunk, as: UTF8.self))
            .replacingOccurrences(of: "\r\n", with: "\n")
        var pieces = text.split(
            separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var nextCarry = ""
        if text.hasSuffix("\n") {
            if !pieces.isEmpty { pieces.removeLast() }
        } else if !pieces.isEmpty {
            nextCarry = pieces.removeLast()
        }
        if nextCarry.count > maximumCarryCharacters {
            nextCarry = String(nextCarry.prefix(maximumCarryCharacters))
        }
        var lines: [String] = []
        lines.reserveCapacity(min(pieces.count, maximumLines))
        for piece in pieces {
            var line = piece
            if line.hasSuffix("\r") { line.removeLast() }
            guard !line.isEmpty else { continue }
            lines.append(boundedLine(line, limit: maximumCharactersPerLine))
        }
        if lines.count > maximumLines {
            lines.removeFirst(lines.count - maximumLines)
        }
        return DeepRestoreMemoryLogChunk(lines: lines, carry: nextCarry)
    }
}

@MainActor
final class DeepRestoreSessionModel: ObservableObject {
    @Published private(set) var phase: DeepRestorePhase = .idle
    @Published private(set) var devices: [DeepRestoreDeviceIdentity] = []
    @Published var firmwareURL: URL? {
        didSet {
            frozenConfirmationToken = nil
            secondConfirmationArmed = false
            armedBinding = ""
            eraseConfirmed = false
            // R11.31.20b（P1-6）：切换 IPSW 必须立即丢弃上一份平台判定缓存，
            // 否则旧固件的 .incompatible 会残留在新固件上。
            cachedFirmwarePlatform = nil
            // R11.32A4（P16 回归）：切换 URL 必须**立即作废旧固件的内容身份**。
            // 否则离线/合成 IPSW 或 BuildManifest 读取失败时，权威身份为空，
            // 旧的非 nil 身份会让「回退采样身份」分支永不执行 → 新固件身份
            // 永不发布、旧平台阻断残留、canStart 无法恢复。
            firmwareIdentity = nil
            firmwareIdentityLoadingPath = nil
            scheduleFirmwareIdentityPreload()
        }
    }
    @Published var eraseConfirmed = false
    @Published private(set) var frozenConfirmationToken: DeepRestoreConfirmationToken?
    private(set) var frozenExecutionOperation: DeepRestoreOperation?
    private var isRevertingOperation = false
    @Published var operation: DeepRestoreOperation = .eraseRestore {
        didSet {
            guard oldValue != operation else { return }
            if isRevertingOperation { return }
            if phase.isBusy || frozenExecutionOperation != nil {
                isRevertingOperation = true
                operation = frozenExecutionOperation ?? oldValue
                isRevertingOperation = false
                return
            }
            eraseConfirmed = false
            secondConfirmationArmed = false
            armedBinding = ""
            frozenConfirmationToken = nil
            refreshPreflight()
        }
    }
    /// R11.32A6（Track 3 / P0-1）：前置勾选门禁解耦的唯一投影。
    ///
    /// 抹盘 Restore 仍要求 `eraseConfirmed`；保资料 Revive 不再要求前置勾选。
    /// `eraseConfirmed` 的属性名与默认值 `false` **保持不变**：用户同意只由
    /// 用户点击写入，视图层绝不代填 `true`。
    var requiresPrefatoryConfirmation: Bool {
        operation.requiresPrefatoryConfirmation
    }
    @Published private(set) var fingerprints: [String: String] = [:]
    @Published private(set) var statusText = ""
    @Published private(set) var detailText = ""
    @Published private(set) var deviceResult: DeepRestoreDeviceResult = .unknown
    @Published private(set) var evidence: DeepRestoreEvidencePaths?
    @Published private(set) var callbackCount = 0
    @Published private(set) var lastCallbackStatus = ""
    @Published private(set) var exportCount = 0
    @Published private(set) var canStart = false
    @Published private(set) var blockReason = ""
    @Published private(set) var terminalLatched = false
    @Published private(set) var overallFraction: Double = 0
    @Published private(set) var duplicateTerminalCount = 0
    /// 第二道确认（破坏性动作对话框）绑定的是**具体目标**：指纹 + CPID/BDID + IPSW。
    @Published private(set) var secondConfirmationArmed = false
    /// 被后续事件推翻的终态（保留为证据，不参与判定）。
    @Published private(set) var supersededTerminals: [String] = []
    /// 子进程 final 事件里的真实原因/最后状态/日志字节，用于异常退出时如实展示。
    @Published private(set) var lastFinalReason = ""
    @Published private(set) var lastFinalStatus = ""
    @Published private(set) var lastFinalLogBytes = 0
    /// 运行中遥测：已运行秒数、原始日志实时字节数、当前阶段文案。
    @Published private(set) var elapsedSeconds: Int = 0
    @Published private(set) var liveLogBytes: Int = 0
    @Published private(set) var stageText: String = ""
    @Published private(set) var progressSnapshot = RestoreProgressSnapshot()
    /// R11.32A6（Track 3）：有界内存日志快照（原文 + 中文简略），供弹窗双模式预览。
    /// 只由后台增量读取的已到字节投影而来，`body` 侧零读盘。
    @Published private(set) var memoryLogSnapshot = DeepRestoreMemoryLogSnapshot.empty
    private var memoryLogBuffer = DeepRestoreMemoryLogBuffer()
    private var memoryLogCarry = ""
    private var prewarmBundleURLForSession: URL?
    let progressStore = RestoreProgressStore()
    private var progressCursor: UInt64 = 0
    /// R11.32A4：遥测尾部读取的「一次在飞 + 至多一次待查」合并状态。
    private var telemetryTailInFlight = false
    private var telemetryTailRequested = false
    private var restoreStarted = false
    /// P0-1：子进程在 `g.restore()` 调用前发出的 `restore_submitting` 已锁定。
    /// 一旦为 true，普通 stop() 一律拒绝发送 SIGTERM（设备侧写入已不可中止）。
    private var restoreSubmissionStarted = false
    private var armedBinding: String = ""
    /// 启动时锁定的会话指纹：轮询期间设备可能短暂消失，但结果必须仍可追溯。
    private var sessionFingerprint: String = ""
    private var ownerRecordFailed = false
    /// A3 决策：回填失败且尚未发起 Restore ⇒ 必须终止子进程并拒绝本次会话。
    static func abortsOnOwnerRecordFailure(restoreSubmissionStarted: Bool) -> Bool {
        !restoreSubmissionStarted
    }
    /// 本会话取得的租约世代：释放只对本人世代生效，绝不关闭后续会话的 fd。
    private var leaseGeneration: UInt64?
    /// P2-8：强制中止的延迟 SIGKILL 任务严格绑定 attemptID，finish 时取消。
    private var forcedAbortTask: Task<Void, Never>?
    private var forcedAbortAttemptID: UUID?
    /// 测试可注入；生产固定 1.5s。
    var forcedAbortKillDelay: TimeInterval = 1.5

    /// 本次会话的目标 CPID/BDID（来自已绑定设备；缺失时写 UNVERIFIED）。
    private var sessionCPIDText = ""
    private var sessionBDIDText = ""

    /// 本次会话实际使用的 IPSW 校验方式（如实记录，不夸大范围）。
    private var ipswVerificationMode: String = "none"
    /// 用于确认绑定与 helper 复核的 IPSW 内容身份。
    @Published var firmwareIdentity: IPSWFileIdentity?
    private var sessionIPSWName: String = ""
    private var sessionModel: String = ""

    // MARK: R11.32A5（Track 1）USB 通道快照
    //
    // 详情页只读入口：活动期为实时快照；收尾时在**清空会话标识之前**冻结，
    // 并写入 session-result.json 的三个可选字段。
    /// 实时/冻结的 USB 协商速率展示快照（nil = 尚未取得有效 RestoreOS 速率）。
    @Published private(set) var usbLinkSnapshot: USBLinkSpeedDisplaySnapshot?
    /// 本会话 USB 跟踪绑定的 attemptID（清空前用于冻结样本/晋级）。
    private(set) var usbTrackingAttemptID: UUID?
    /// 收尾冻结的 USB 通道三字段（已净化；缺省为空 = 三字段不写）。
    private var frozenUSBChannelFields: USBLinkHistoryFields = .empty
    private var usbChannelSubscription: AnyCancellable?
    /// 本会话目标 CPID/BDID 的数值形态（晋级回退身份用）。
    private var sessionCPIDValue: UInt32?
    private var sessionBDIDValue: UInt32?
    /// R11.31.20（C5）：同机型标准档脱敏基准提供者。
    /// 默认读取 `GoldenBaselineStore.shared` 的本机自采/内置回退；测试可注入。
    var baselineProvider: (@MainActor (String) -> GoldenBaselinePackage?)?

    private let environment: DeepRestoreSessionEnvironment
    private let salt: Data
    private var runningTask: Task<Void, Never>?
    private var attemptCancelLatched = false
    private var forcedAbortRequested = false
    private var sessionID: String?
    private var transactionAttemptID: UUID?
    private var coordinatorSessionID: UUID?
    private var startedAt: Date?
    private var isFinalizing = false
    private var lastDeviceSignature: String = ""
    private let fileManager = FileManager.default
    private var firmwareIdentityTask: Task<Void, Never>?
    private var firmwareIdentityLoadingPath: String?
    /// R11.32A2（Fix 1.2）：深度诊断 RSD 守卫收口/未确认终态说明（如实展示）。
    private(set) var rsdGuardCompletionNote: String?
    /// R11.32A3（P1-3）：子进程终止来源（用户取消 / 用户强杀 / 守卫回收 / 正常退出）。
    private(set) var childTerminationReason: DeepRestoreChildTerminationReason = .notRequested
    /// R11.32A3（P1-3）：本次 attempt 代次；延迟 SIGKILL 只对同一代生效。
    private var attemptGeneration: UInt64 = 0
    /// R11.32A3（P1-3）：`onChildLaunched` 捕获的子进程启动身份。
    private var childLaunchIdentity: ProcessStartIdentity?
    /// R11.32A3（P1-3）：0.5s 延迟 SIGKILL 定时器（子进程退出/收尾必须撤销）。
    private var delayedKillWorkItem: DispatchWorkItem?

    init(environment: DeepRestoreSessionEnvironment, salt: Data? = nil) {
        self.environment = environment
        self.salt = salt ?? DeepRestoreIdentity.makeSessionSalt()
        refreshPreflight()
        scheduleFirmwareIdentityPreload()
    }

    deinit {
        if let sessionID {
            MainActor.assumeIsolated {
                DeepRestoreSessionRegistry.end(sessionID)
            }
        }
        if let coordinatorSessionID {
            MainActor.assumeIsolated {
                ActiveOperationCoordinator.shared.end(id: coordinatorSessionID)
            }
        }
    }

    var sessionSaltHex: String { DeepRestoreIdentity.hexString(salt) }

    nonisolated static func shouldShowPrewarmBadge(
        enabled: Bool,
        forceOfficial: Bool,
        cpid: UInt32?,
        productVersion: String?,
        hasBundle: Bool
    ) -> Bool {
        guard enabled, !forceOfficial,
              let cpid, cpid != 0, cpid != 0x8012,
              let productVersion,
              PrewarmCompatibility.status(
                productVersion: productVersion).allowsPrewarm,
              hasBundle else { return false }
        return true
    }

    var hasPrewarmBundleForSelectedFirmware: Bool {
        guard let firmwareURL else { return false }
        let enabled = UserDefaults.standard.object(
            forKey: PrewarmEnginePreferences.enabledKey) as? Bool
            ?? PrewarmEnginePreferences.defaultEnabled
        let version = PrewarmCompatibility.productVersion(
            fromIPSWFileName: firmwareURL.lastPathComponent)
        return Self.shouldShowPrewarmBadge(
            enabled: enabled,
            forceOfficial: UserDefaults.standard.bool(
                forKey: "ui.forceOfficialCfgutilOnly"),
            cpid: uniqueDFUDevice?.cpid,
            productVersion: version,
            hasBundle: PrewarmBundleManager.shared.bundlePath(
                forIPSWAt: firmwareURL) != nil)
    }

    var sessionIDOrEmpty: String { sessionID ?? "" }

    /// 被动自动监听必须查询此值，避免为同一次 Restore 创建重复任务。
    var suppressesPassiveCapture: Bool { phase.isBusy || phase == .finished }

    // MARK: - 前置检查

    func refreshPreflight() {
        let current = environment.currentDevices()
        // 同一设备从 DFU 走到 Recovery 属于正常恢复流程，不能当作换板。
        // 拓扑身份只用 ECID + CPID + BDID + 设备数量。
        let signature = current
            .map { "\($0.ecidCanonicalHex)|\($0.cpid)|\($0.bdid)" }
            .sorted()
            .joined(separator: ",")
        if signature != lastDeviceSignature {
            // A→空、空→B、换板都会使已冻结令牌失效，不再要求签名同时非空。
            eraseConfirmed = false
            secondConfirmationArmed = false
            armedBinding = ""
            frozenConfirmationToken = nil
            if !phase.isBusy {
                statusText = L10n.t("设备拓扑已变化，确认已失效，请重新核对。")
            }
        }
        lastDeviceSignature = signature
        devices = current

        var fingerprintMap: [String: String] = [:]
        for device in current where device.isDFUOrRecovery {
            if let value = DeepRestoreIdentity.fingerprint(
                salt: salt, ecidCanonicalHex: device.ecidCanonicalHex) {
                fingerprintMap[device.ecidCanonicalHex] = value
            }
        }
        fingerprints = fingerprintMap
        evaluateReadiness()
    }

    private var uniqueDFUDevice: DeepRestoreDeviceIdentity? {
        let candidates = devices.filter { $0.isDFUOrRecovery }
        return candidates.count == 1 ? candidates[0] : nil
    }

    private func evaluateReadiness() {
        guard !environment.lease.hasUnknownTransaction() else {
            blockReason = L10n.t("上次刷机状态未知：请先核实设备状态并手动解除门禁。")
            canStart = false
            return
        }
        guard !phase.isBusy else {
            blockReason = L10n.t("诊断进程正在运行。")
            canStart = false
            return
        }
        let candidates = devices.filter { $0.isDFUOrRecovery }
        if candidates.isEmpty {
            blockReason = L10n.t("未发现处于 DFU/恢复模式的设备。")
            canStart = false
            return
        }
        if candidates.count > 1 {
            blockReason = L10n.t("检出多台 DFU/恢复设备；深度模式只允许唯一目标。")
            canStart = false
            return
        }
        if candidates[0].cpid == 0 || candidates[0].bdid == 0 {
            blockReason = L10n.t("检测到设备但身份不完整（缺 CPID/BDID），已阻断深度诊断。")
            canStart = false
            return
        }
        if candidates[0].cpid == 0x8012 {
            blockReason = L10n.t("T2 不支持深度诊断；请使用标准恢复的联网 Revive/Restore。")
            canStart = false
            return
        }
        if let fingerprint = fingerprints[candidates[0].ecidCanonicalHex] {
            if !DeepRestoreIdentity.isWellFormedFingerprint(fingerprint) {
                blockReason = L10n.t("设备指纹不可用，已禁用开始。")
                canStart = false
                return
            }
        } else {
            blockReason = L10n.t("无法可靠取得设备 ECID，已禁用开始。")
            canStart = false
            return
        }
        guard let firmwareURL else {
            blockReason = L10n.t("请选择本地 IPSW 文件。")
            canStart = false
            return
        }
        guard environment.isUsableIPSW(firmwareURL) else {
            blockReason = L10n.t("所选 IPSW 不可用或不是有效的本地固件。")
            canStart = false
            return
        }
        // R11.31.20b（P1-6）：平台硬过滤。只有缓存命中且判定为 .incompatible 才
        // 阻断；compatible/.unverified/缓存未命中一律保持既有的「不阻断」语义
        // （无网络、非标准 IPSW、测试夹具都不能被误伤）。
        if isFirmwarePlatformIncompatible(firmwareURL) {
            blockReason = L10n.t("固件与目标设备平台不兼容，已阻断深度诊断：")
                + (currentFirmwarePlatformCompatibility(for: firmwareURL)?.message ?? "")
            canStart = false
            return
        }
        // R11.32A6（Track 3 / P0-1）：前置勾选门禁只对抹盘 Restore 生效。
        // 保资料 Revive 不再被 `eraseConfirmed` 死锁，用户同意由确认弹窗承担。
        if requiresPrefatoryConfirmation {
            guard eraseConfirmed else {
                blockReason = L10n.t("需要勾选抹盘确认后才能开始。")
                canStart = false
                return
            }
        }
        blockReason = ""
        canStart = true
        if phase == .idle || phase == .needsConfirmation || phase == .blocked {
            phase = .needsConfirmation
        }
    }

    // MARK: - 第二道确认

    /// 当前目标的确认绑定串：指纹 + CPID + BDID + IPSW 路径。
    /// 任何一项变化都会让已武装的第二次确认失效。
    var confirmationBinding: String {
        guard let device = uniqueDFUDevice,
              let firmwareURL,
              let fingerprint = fingerprints[device.ecidCanonicalHex],
              let identity = firmwareIdentityForBinding(firmwareURL) else { return "" }
        // R11.31.20b（P1-6）：平台不兼容时确认绑定必须失效（返回空串）。
        guard !isFirmwarePlatformIncompatible(firmwareURL) else { return "" }
        return [
            fingerprint,
            device.cpidText,
            device.bdidText,
            firmwareURL.path,
            String(identity.sizeBytes),
            identity.digest
        ].joined(separator: "|")
    }

    /// 绑定用的 IPSW 内容身份：大小 + BuildManifest SHA-256；
    /// 若无法解析 BuildManifest（例如非标准包），退化为采样内容摘要。
    /// 两种都绑定内容，不绑定易变的文件元数据（P0-4）。
    private func firmwareIdentityForBinding(
        _ url: URL
    ) -> (sizeBytes: UInt64, digest: String)? {
        guard let cached = firmwareIdentity,
              cached.canonicalRealpath == url.path else { return nil }
        return (cached.sizeBytes, cached.buildManifestSHA256)
    }

    /// Action-only fallback: never called from SwiftUI body or confirmationBinding.
    ///
    /// R11.32A4（GPT #4）：**禁止**在冻结/武装/启动确认期同步回退重读 IPSW
    /// （BuildManifest 解析要扫 zip 中央目录 + 读最多 32MiB，慢盘上足以彩虹圈）。
    /// 这里只使用：
    /// - 已完成的异步预载身份（权威，含 BuildManifest SHA-256 与平台元数据）；
    /// - 否则用廉价的 stat + 三段采样身份，**同时**把权威预载留在后台完成。
    /// 后台权威身份到达后若与已冻结令牌不一致，会作废旧确认并要求重新核对（fail-closed）。
    private func preloadFirmwareIdentitySynchronouslyIfNeeded() {
        guard let url = firmwareURL else { return }
        if let cached = firmwareIdentity,
           cached.canonicalRealpath == url.path { return }
        firmwareIdentity = Self.sampleIdentity(for: url)
        // 权威身份（BuildManifest SHA-256 + 平台元数据）继续在后台补齐；
        // 本函数不再做任何整文件/zip 读取。
        scheduleFirmwareIdentityPreload()
    }

    private static func sampleIdentity(for url: URL) -> IPSWFileIdentity? {
        var info = stat()
        guard url.path.withCString({ lstat($0, &info) }) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              let sample = IPSWSampleDigest.digest(of: url) else { return nil }
        return IPSWFileIdentity(
            canonicalRealpath: url.resolvingSymlinksInPath().path,
            dev: UInt64(info.st_dev),
            ino: UInt64(info.st_ino),
            sizeBytes: UInt64(max(0, info.st_size)),
            mtimeNs: 0,
            ctimeNs: 0,
            buildManifestSHA256: "sample:" + sample)
    }

    private func scheduleFirmwareIdentityPreload() {
        guard let url = firmwareURL else { return }
        if let cached = firmwareIdentity,
           cached.canonicalRealpath == url.path { return }
        if firmwareIdentityLoadingPath == url.path { return }
        firmwareIdentityLoadingPath = url.path
        firmwareIdentityTask?.cancel()
        firmwareIdentityTask = Task { [weak self] in
            // R11.31.20b（P1-6）：后台同时取内容身份与平台元数据，
            // 绝不把 BuildManifest 读取放到主线程。
            let environment = self?.environment
            let preload = await Task.detached(priority: .utility) {
                () -> (IPSWMetadataReadResult?, IPSWMetadata?) in
                let result = try? IPSWMetadataReader.read(url: url)
                // 同一份读取结果优先：真实环境两者同源，避免对 19.8 GB IPSW
                // 重复解包 BuildManifest；只有读取失败时才回退到环境注入点
                // （离线测试用合成元数据）。
                let metadata = result?.metadata
                    ?? environment?.firmwareMetadata(for: url)
                return (result, metadata)
            }.value
            guard !Task.isCancelled, let self else { return }
            if self.firmwareURL?.path == url.path {
                let previousDigest = self.firmwareIdentity?.buildManifestSHA256
                if let identity = preload.0?.fileIdentity,
                   !identity.buildManifestSHA256.isEmpty {
                    self.firmwareIdentity = identity
                } else {
                    // 权威读取失败（离线/合成 IPSW/慢盘错误）：必须回退到当前
                    // URL 的廉价采样身份，否则新固件身份永不发布（P16 回归）。
                    self.firmwareIdentity = Self.sampleIdentity(for: url)
                }
                let identityChanged =
                    previousDigest != self.firmwareIdentity?.buildManifestSHA256
                if let metadata = preload.1 {
                    self.cacheFirmwarePlatform(metadata: metadata, url: url)
                }
                // 权威内容身份在确认之后才到达（用户点得比 zip 解析快）：
                // 已冻结/已武装的确认绑定的是旧采样摘要，必须作废并要求重新核对，
                // 绝不带着可能变化的固件身份开始抹盘。
                if identityChanged {
                    if self.frozenConfirmationToken != nil
                        || self.secondConfirmationArmed {
                        self.frozenConfirmationToken = nil
                        self.secondConfirmationArmed = false
                        self.armedBinding = ""
                        if !self.phase.isBusy {
                            self.statusText = L10n.t("固件内容校验已完成，确认绑定已刷新，请重新核对后再开始。")
                        }
                    }
                    // 新身份/新平台判定必须立即反映到就绪态，而不是等下一轮轮询。
                    self.evaluateReadiness()
                }
            }
            if self.firmwareIdentityLoadingPath == url.path {
                self.firmwareIdentityLoadingPath = nil
            }
        }
    }

    // MARK: - P1-6 平台固件硬过滤

    /// 后台预载的平台判定缓存（按固件路径 + 目标身份签名）。
    private struct CachedFirmwarePlatform {
        let firmwarePath: String
        let metadata: IPSWMetadata
        let targetSignature: String
        let compatibility: HardwareCompatibility
    }
    private var cachedFirmwarePlatform: CachedFirmwarePlatform?

    /// 平台判定的目标身份：只读投影，不新增任何机型映射表。
    ///
    /// - `productType`：DFU/Recovery 只读解析到的机型标识（与固件库/Restore
    ///   target 的既有语义一致，可缺省）；
    /// - `deviceClass`：**恒为 nil**。BuildIdentity 的 deviceClass 是硬件代号
    ///   （如 `j413ap`），不是机型标识；深度会话拿不到真实 DeviceClass，
    ///   把 modelIdentifier 当 deviceClass 会与固件侧代号错误比较并造成误阻断。
    ///   nil 表示「未读取」，由 evaluator 按唯一 BuildIdentity 补齐；
    /// - `boardID` / `chipID`：DFU/Recovery 上报的 BDID/CPID（Apple Silicon
    ///   CPID 0x81xx 已由 `FirmwarePlatformClassifier` 支持）。
    nonisolated static func restoreTargetIdentity(
        for device: DeepRestoreDeviceIdentity
    ) -> RestoreTargetIdentity {
        RestoreTargetIdentity(
            productType: device.modelIdentifier,
            deviceClass: nil,
            boardID: Int(device.bdid),
            chipID: Int(device.cpid))
    }

    /// 当前唯一 DFU/Recovery 目标的（签名, 身份）。无唯一目标时 target = nil。
    private func currentPlatformTargetDescriptor()
        -> (signature: String, target: RestoreTargetIdentity?) {
        guard let device = uniqueDFUDevice else { return ("", nil) }
        let signature = [
            device.ecidCanonicalHex,
            String(device.cpid),
            String(device.bdid),
            device.modelIdentifier ?? "",
        ].joined(separator: "|")
        return (signature, Self.restoreTargetIdentity(for: device))
    }

    /// 复用后台预载结果：缓存元数据 + 用当前唯一目标身份计算平台判定。
    private func cacheFirmwarePlatform(metadata: IPSWMetadata, url: URL) {
        guard firmwareURL?.path == url.path else { return }
        let descriptor = currentPlatformTargetDescriptor()
        let compatibility: HardwareCompatibility
        if let target = descriptor.target {
            compatibility = IPSWCompatibilityEvaluator.evaluate(
                metadata: metadata, target: target)
        } else {
            compatibility = HardwareCompatibility(
                status: .unverified,
                message: "未发现唯一 DFU/Recovery 目标设备，暂不判定平台一致性。")
        }
        cachedFirmwarePlatform = CachedFirmwarePlatform(
            firmwarePath: url.path,
            metadata: metadata,
            targetSignature: descriptor.signature,
            compatibility: compatibility)
        // 判定结果必须立即反映到就绪态，而不是等界面下一轮 1s 轮询。
        evaluateReadiness()
    }

    /// 缓存命中时的平台判定；目标身份变化则用当前目标重算（不信任过期结论）。
    private func currentFirmwarePlatformCompatibility(
        for url: URL
    ) -> HardwareCompatibility? {
        guard let cached = cachedFirmwarePlatform,
              cached.firmwarePath == url.path else { return nil }
        let descriptor = currentPlatformTargetDescriptor()
        guard let target = descriptor.target else { return nil }
        if descriptor.signature == cached.targetSignature {
            return cached.compatibility
        }
        return IPSWCompatibilityEvaluator.evaluate(
            metadata: cached.metadata, target: target)
    }

    /// 平台硬过滤的单一判定点（缓存未命中不阻断，保持既有行为）。
    private func isFirmwarePlatformIncompatible(_ url: URL) -> Bool {
        currentFirmwarePlatformCompatibility(for: url)?.status == .incompatible
    }

    /// 由破坏性确认对话框调用：把第二次确认绑定到**此刻**这一个目标。
    /// 返回 false 表示当前不满足前置条件，禁止武装。
    var frozenTokenSummary: String? {
        guard let token = frozenConfirmationToken else { return nil }
        let operationText = token.operation == .revive ? "保资料 Revive" : "抹盘 Restore"
        return "\(operationText) · CPID 0x\(String(format: "%04X", token.cpid)) · BDID 0x\(String(format: "%04X", token.bdid)) · 指纹 \(String(token.fingerprint.prefix(8))) · \(URL(fileURLWithPath: token.ipswPath).lastPathComponent)"
    }

    @discardableResult
    func freezeConfirmationToken() -> Bool {
        firmwareIdentityTask?.cancel()
        firmwareIdentityLoadingPath = nil
        preloadFirmwareIdentitySynchronouslyIfNeeded()
        // 合同 §四.3：抹盘 Restore 未勾选前置确认时不得武装第二道确认弹窗；
        // 保资料 Revive（requiresPrefatoryConfirmation == false）不受影响。
        guard !requiresPrefatoryConfirmation || eraseConfirmed else {
            frozenConfirmationToken = nil
            return false
        }
        guard let device = uniqueDFUDevice,
              let firmwareURL,
              let fingerprint = fingerprints[device.ecidCanonicalHex],
              let identity = firmwareIdentity,
              identity.canonicalRealpath == firmwareURL.path,
              !identity.buildManifestSHA256.isEmpty else { return false }
        let token = DeepRestoreConfirmationToken(
            operation: operation,
            fingerprint: fingerprint,
            cpid: device.cpid,
            bdid: device.bdid,
            deviceSignature: devices.map { "\($0.ecidCanonicalHex)|\($0.cpid)|\($0.bdid)" }
                .sorted().joined(separator: ","),
            ipswPath: firmwareURL.path,
            buildManifestSHA256: identity.buildManifestSHA256,
            fileIdentity: identity)
        frozenConfirmationToken = token
        return armSecondConfirmation()
    }

    @discardableResult
    func consumeFrozenConfirmationAndStart() -> Bool {
        guard let token = frozenConfirmationToken,
              token == currentConfirmationToken(),
              secondConfirmationArmed,
              armedBinding == confirmationBinding else { return false }
        frozenExecutionOperation = token.operation
        frozenConfirmationToken = nil
        start()
        return true
    }

    private func currentConfirmationToken() -> DeepRestoreConfirmationToken? {
        guard let device = uniqueDFUDevice,
              let firmwareURL,
              let fingerprint = fingerprints[device.ecidCanonicalHex],
              let identity = firmwareIdentity,
              identity.canonicalRealpath == firmwareURL.path else { return nil }
        return DeepRestoreConfirmationToken(
            operation: operation, fingerprint: fingerprint,
            cpid: device.cpid, bdid: device.bdid,
            deviceSignature: devices.map { "\($0.ecidCanonicalHex)|\($0.cpid)|\($0.bdid)" }
                .sorted().joined(separator: ","),
            ipswPath: firmwareURL.path,
            buildManifestSHA256: identity.buildManifestSHA256,
            fileIdentity: identity)
    }

    @discardableResult
    func armSecondConfirmation() -> Bool {
        firmwareIdentityTask?.cancel()
        firmwareIdentityLoadingPath = nil
        preloadFirmwareIdentitySynchronouslyIfNeeded()
        let binding = confirmationBinding
        guard !binding.isEmpty, canStart else { return false }
        armedBinding = binding
        secondConfirmationArmed = true
        return true
    }

    func disarmSecondConfirmation() {
        secondConfirmationArmed = false
        armedBinding = ""
    }

    // MARK: - 启动

    func start() {
        preloadFirmwareIdentitySynchronouslyIfNeeded()
        guard canStart, !phase.isBusy, runningTask == nil else {
            guard phase != .finished else {
                frozenExecutionOperation = nil
                return
            }
            statusText = blockReason.isEmpty ? L10n.t("当前无法开始。") : blockReason
            frozenExecutionOperation = nil
            return
        }
        attemptCancelLatched = false
        environment.runner.resetCancelLatch()
        // 第二道确认必须已武装，且绑定串与当前目标完全一致。
        if UserDefaults.standard.bool(forKey: "ui.forceOfficialCfgutilOnly") {
            refuse(L10n.t(
                "已启用强制官方 cfgutil；请前往「固件与恢复」准备区使用标准 cfgutil 流程。"))
            return
        }
        guard secondConfirmationArmed else {
            statusText = L10n.t("需要再次确认对当前这一个目标抹盘执行。")
            frozenExecutionOperation = nil
            return
        }
        guard armedBinding == confirmationBinding, !armedBinding.isEmpty else {
            secondConfirmationArmed = false
            armedBinding = ""
            refuse(L10n.t("确认绑定的目标已变化，请重新确认。"))
            return
        }
        let targetDevice = uniqueDFUDevice
        let firmware = firmwareURL
        let confirmedFingerprint = targetDevice.flatMap { fingerprints[$0.ecidCanonicalHex] }
        guard let targetDevice, let firmware,
              let fingerprint = confirmedFingerprint,
              let digest = firmwareIdentityForBinding(firmware)?.digest,
              let snapshot = ActiveOperationCoordinator.shared.begin(
                  kind: .deepDiagnosis,
                  ecidCanonicalHex: targetDevice.ecidCanonicalHex,
                  cpid: targetDevice.cpid,
                  bdid: targetDevice.bdid,
                  payload: .localIPSW(url: firmware, contentDigest: digest),
                  portDescription: targetDevice.displayIdentity(fingerprint: fingerprint)) else {
            refuse(L10n.t("已有恢复或诊断会话在进行中，已拒绝开始。"))
            return
        }
        coordinatorSessionID = snapshot.id
        // 双击防护：同步占用阶段，第二次点击直接返回。
        let executionOperation = frozenExecutionOperation ?? operation
        phase = .verifying
        statusText = L10n.t("正在取得互斥并复核设备…")
        runningTask = Task { [weak self] in
            await self?.performStart(
                expected: targetDevice,
                firmware: firmware,
                fingerprint: fingerprint,
                operation: executionOperation)
        }
    }

    private func performStart(
        expected: DeepRestoreDeviceIdentity?,
        firmware: URL?,
        fingerprint: String?,
        operation frozenOperation: DeepRestoreOperation
    ) async {
        rsdGuardCompletionNote = nil
        // R11.32A3（P1-3）：新 attempt = 新代次；上一代延迟 KILL 一律失效。
        attemptGeneration &+= 1
        childLaunchIdentity = nil
        childTerminationReason = .notRequested
        cancelDelayedForceKill()
        defer {
            frozenExecutionOperation = nil
            runningTask = nil
            if let coordinatorSessionID {
                ActiveOperationCoordinator.shared.end(id: coordinatorSessionID)
                self.coordinatorSessionID = nil
            }
        }

        // 0. 孤儿子进程防护：App 崩溃后仍存活的深度子进程必须拦住新会话。
        switch DeepRestoreOrphanGuard.probe(
            leaseURL: environment.lease.lockURL,
            isAlive: environment.isHelperProcessAlive,
            allowPendingSpawnRecovery: true) {
        case .orphanHelper(let pid):
            refuse(L10n.t("检测到上一次诊断子进程仍在运行（PID ") + "\(pid)" + L10n.t("）；已拒绝开始。"))
            return
        case .pendingSpawn:
            refuse(L10n.t("上一次诊断子进程可能尚在启动；已拒绝开始以防并发抹盘。"))
            return
        case .unreadable:
            refuse(L10n.t("诊断所有者记录不可读；已拒接开始以防并发抹盘。"))
            return
        case .clear:
            break
        }

        // R11.31.20c（FE-1）：取得租约前再按真实平台元数据 fail-closed 拦截一次。
        // 不依赖 `canStart`：`evaluateReadiness()` 的 busy 守卫会在 phase=.verifying
        // 时先短路平台判定，且界面确认路径可能取消异步预载导致缓存缺失。
        if let firmware, isFirmwarePlatformIncompatible(firmware) {
            refuse(L10n.t("固件与目标设备平台不兼容，已阻断深度诊断：")
                + (currentFirmwarePlatformCompatibility(for: firmware)?.message ?? ""))
            return
        }

        // 1. 互斥：优先复用现有刷机任务互斥（跨进程 flock + 在制标记）。
        switch environment.lease.acquire() {
        case .busy:
            refuse(L10n.t("已有刷机或诊断任务在进行中。"))
            return
        case .unavailable(let reason):
            refuse(L10n.t("无法取得刷机互斥：") + reason)
            return
        case .acquired:
            break
        }
        // 记录本会话的租约世代：finish/强制中止只释放本人世代。
        leaseGeneration = environment.lease.acquisitionGeneration

        let transactionID = UUID()
        transactionAttemptID = transactionID
        guard environment.lease.writeInProgress(
            backend: .deepHelper, attemptID: transactionID) else {
            environment.lease.release()
            refuse(L10n.t("无法写入在制标记，已拒绝开始。"))
            return
        }

        // 2. 二次重验：重启后设备可能已换板/断连。
        refreshPreflight()
        guard !environment.externalRestoreBusy() else {
            environment.lease.clearInProgress()
            environment.lease.release()
            refuse(L10n.t("检测到 Apple Configurator / cfgutil 恢复任务占用，已拒绝。"))
            return
        }
        let reverified = devices.filter { $0.isDFUOrRecovery }
        guard reverified.count == 1,
              let current = reverified.first,
              let expected,
              current.ecidCanonicalHex == expected.ecidCanonicalHex,
              current.cpid == expected.cpid,
              current.bdid == expected.bdid,
              let fingerprint,
              fingerprints[current.ecidCanonicalHex] == fingerprint else {
            environment.lease.clearInProgress()
            environment.lease.release()
            refuse(L10n.t("复核失败：设备身份或数量已变化，确认已失效。"))
            return
        }

        // R11.32A6（Track 3 / P0-1）：前置勾选只对抹盘 Restore 要求，且判定使用
        // **冻结时的 operation**（`frozenOperation`），绝不被运行期可变属性影响。
        let prefatoryConfirmationSatisfied =
            !frozenOperation.requiresPrefatoryConfirmation || eraseConfirmed
        guard let firmware, environment.isUsableIPSW(firmware),
              prefatoryConfirmationSatisfied else {
            environment.lease.clearInProgress()
            environment.lease.release()
            refuse(blockReason.isEmpty ? L10n.t("前置条件不再成立。") : blockReason)
            return
        }

        // 3. 独立、私有、固定日志名的证据目录。已存在即拒绝。
        let identifier = Self.makeSessionID()
        let paths = DeepRestoreEvidencePaths(
            sessionDirectory: environment.sessionRoot.appendingPathComponent(identifier))
        do {
            try DeepRestoreEvidenceIO.makePrivateDirectory(environment.sessionRoot)
            try DeepRestoreEvidenceIO.makePrivateDirectory(paths.sessionDirectory)
            try DeepRestoreEvidenceIO.makePrivateDirectory(
                paths.rawLog.deletingLastPathComponent())
            try DeepRestoreEvidenceIO.makePrivateDirectory(
                paths.helperLog.deletingLastPathComponent())
            try DeepRestoreEvidenceIO.makePrivateDirectory(
                paths.derivedLog.deletingLastPathComponent())
        } catch {
            environment.lease.clearInProgress()
            environment.lease.release()
            refuse(L10n.t("无法创建会话证据目录：") + error.localizedDescription)
            return
        }

        sessionID = identifier
        sessionFingerprint = fingerprint
        sessionIPSWName = firmware.lastPathComponent
        sessionModel = current.modelIdentifier ?? ""
        sessionCPIDValue = current.cpid
        sessionBDIDValue = current.bdid
        let wholeSHA = environment.wholeFileSHA256(for: firmware) ?? ""
        ipswVerificationMode = wholeSHA.count == 64
            ? "full-sha256"
            : (IPSWSampleDigest.digest(of: firmware) == nil
                ? "size-only"
                : "size+head-middle-tail-sample")
        evidence = paths
        startedAt = Date()
        progressStore.reset()
        progressSnapshot = progressStore.snapshot
        // R11.32A6（Track 3）：新 attempt 从未日内存日志开始，旧行一律作废。
        resetMemoryLog(attemptID: transactionID)
        overallFraction = 0
        progressCursor = 0
        deviceResult = .unknown
        terminalLatched = false
        duplicateTerminalCount = 0
        supersededTerminals = []
        callbackCount = 0
        lastCallbackStatus = ""
        exportCount = 0
        DeepRestoreSessionRegistry.begin(identifier)
        // R11.32A5（Track 1）：把本会话绑定到唯一 USB 协调器（attemptID + 冻结 ECID）。
        beginUSBChannelTracking(
            attemptID: transactionID, canonicalECID: current.ecidCanonicalHex)
        writeSessionRecord(paths: paths, device: current, firmware: firmware,
                           fingerprint: fingerprint, operation: frozenOperation)

        phase = .running
        restoreStarted = false
        restoreSubmissionStarted = false
        stageText = L10n.t("枚举设备与前置校验")
        elapsedSeconds = 0
        liveLogBytes = 0
        statusText = L10n.t("诊断进程已启动；设备可能仍在恢复。")
        detailText = ""

        let bindingDigest = firmwareIdentityForBinding(firmware)?.digest ?? ""
        self.prewarmBundleURLForSession = nil
        let productVersion = PrewarmCompatibility.productVersion(
            fromIPSWFileName: firmware.lastPathComponent)
        // R11.31.7：目录恢复资格必须走 `directoryRestoreStatus` 契约入口
        // （12/13/14 只有在缓存通过客观结构校验后才能走目录恢复）。
        let directoryRestoreStatus = PrewarmCompatibility.directoryRestoreStatus(
            productVersion: productVersion)
        let prewarmBundleURL = await PrewarmEngineRouting.resolveBundleURL(
            ipswURL: firmware,
            cpid: current.cpid,
            operation: frozenOperation == .revive ? .revive : .restore,
            isDeep: true,
            expectedBuildManifestSHA256: bindingDigest,
            productVersion: productVersion)
        if prewarmBundleURL == nil {
            if case .requiresStructureValidation = directoryRestoreStatus {
                stageText = L10n.t("深度诊断 · 完整 IPSW（12/13/14 缓存结构校验未通过）")
            } else {
                stageText = L10n.t("深度诊断 · 完整 IPSW")
            }
        }
        if attemptCancelLatched {
            cleanupAfterStartRefusal(identifier: identifier)
            refuse(L10n.t("启动前已取消，未创建诊断子进程。"))
            return
        }
        var holdsPrewarmReader = false
        var prewarmReadGuard: PrewarmCacheReadGuard?
        if prewarmBundleURL != nil {
            // R11.31.7（A3-2/A4-3）：预热读占用必须同时持跨进程共享锁。
            // 另一任务持排他锁（清理/索引写）时立即拒绝，绝不无锁读缓存。
            guard let readGuard = PrewarmCacheReadGuard.begin(
                rootURL: PrewarmBundleManager.shared.storageRootURL) else {
                cleanupAfterStartRefusal(identifier: identifier)
                refuse(L10n.t("预热缓存正被另一任务清理，已拒绝启动诊断。"))
                return
            }
            prewarmReadGuard = readGuard
            holdsPrewarmReader = true
        }
        defer {
            if holdsPrewarmReader {
                prewarmReadGuard?.end()
                prewarmReadGuard = nil
            }
        }
        if attemptCancelLatched {
            cleanupAfterStartRefusal(identifier: identifier)
            refuse(L10n.t("启动前已取消，未创建诊断子进程。"))
            return
        }
        let request = DeepRestoreHelperRequest(
            helperURL: environment.helperURL,
            ipswURL: firmware,
            logURL: paths.helperLog,
            outputDirectoryURL: paths.sessionDirectory,
            sessionSaltHex: sessionSaltHex,
            fingerprint: fingerprint,
            cpid: current.cpid,
            bdid: current.bdid,
            leasePath: environment.lease.lockURL.path + ".deep-helper",
            expectedIPSWSize: firmwareIdentityForBinding(firmware)?.sizeBytes ?? 0,
            expectedIPSWWholeSHA256: environment.wholeFileSHA256(for: firmware) ?? "",
            expectedIPSWSampleSHA256: IPSWSampleDigest.digest(of: firmware) ?? "",
            terminalTimeoutSeconds: 900,
            drainTimeoutSeconds: 15,
            operation: frozenOperation,
            prewarmBundleURL: prewarmBundleURL,
            expectedPrewarmBuildManifestSHA256: bindingDigest)
        prewarmBundleURLForSession = prewarmBundleURL

        let leaseURL = environment.lease.lockURL
        guard DeepRestoreOrphanGuard.write(leaseURL: leaseURL, helperPID: 0) else {
            environment.lease.clearInProgress()
            environment.lease.release()
            cleanupAfterStartRefusal(identifier: identifier)
            refuse(L10n.t("无法写入诊断所有者记录，已拒绝开始。"))
            return
        }
        // R11.32A2（Fix 1.2）：深度诊断路径接入同一 RSD 死等守卫。
        // 只读追随 helper 自己的框架日志；守卫命中只终止本软件子进程。
        let rsdRunner = environment.runner
        // R11.32A3（P1-3）：0.5s 延迟 SIGKILL 绑定本次 attemptID + 代次 +
        // 启动时捕获的 ProcessStartIdentity；换会话/子进程已退出一律不补刀。
        let killAttemptID = transactionAttemptID
        let killGeneration = attemptGeneration
        let rsdBridge = DeepRestoreRSDGuardBridge(
            logURL: paths.helperLog,
            terminateChild: { [weak self] in
                rsdRunner.terminateChild()
                Task { @MainActor [weak self] in
                    self?.scheduleDelayedForceKill(
                        attemptID: killAttemptID,
                        generation: killGeneration,
                        reason: .rsdGuardReclaim)
                }
            })
        rsdBridge.start()
        defer { rsdBridge.finish() }
        let outcome = await environment.runner.run(
            request: request,
            onEvent: { [weak self] event in self?.consume(event) },
            onChildLaunched: { [weak self] pid in
                // R11.32A3（P1-3）：启动即捕获子进程身份，作为延迟 KILL 的守卫。
                let identity = pid > 0
                    ? ProcessStartIdentity.current(pid: pid)
                    : nil
                // P1-8：文件 I/O 保持在回调线程；对 @MainActor 状态（ownerRecordFailed /
                // restoreSubmissionStarted）的读写与处置统一回到主线程，杜绝与 consume 竞态。
                // 子进程一旦启动就把 PID 记入所有者记录；失败必须让本次会话失败，
                // 不能留下无法判定的孤儿窗口（P0-3）。
                let recorded = self?.environment.recordHelperPID(
                    leaseURL: leaseURL, pid: pid) ?? false
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.attemptGeneration == killGeneration {
                        self.childLaunchIdentity = identity
                    }
                    guard !recorded else { return }
                    self.ownerRecordFailed = true
                    // A3：回填失败必须真正处置；但 restore_submitting 之后绝不发 TERM。
                    if Self.abortsOnOwnerRecordFailure(
                        restoreSubmissionStarted: self.restoreSubmissionStarted) {
                        self.environment.runner.terminateChild()
                    }
                }
            })
        // R11.32A3（P1-3）：先处理已收到的终态，再同步排空守卫跟随的尾部输出，
        // 最后才由 finish() 落盘证据。守卫判定只读已排空日志，绝不改写设备终态。
        await rsdBridge.drainAndFinishAsync()
        let rsdGuardCompleted = rsdBridge.isCompleted
        if rsdGuardCompleted {
            let terminalConfirmed = outcome.terminalDeviceResult == .success
            let cancelled = forcedAbortRequested || attemptCancelLatched
            rsdGuardCompletionNote = PrewarmEngineRouting.rsdCompletionNote(
                base: rsdBridge.completionNote,
                authoritative: !cancelled
                    && outcome.terminalDeviceResult != .failure,
                terminalConfirmed: terminalConfirmed,
                cancelled: cancelled)
        }
        await finish(outcome: outcome, paths: paths)
    }

    private func consume(_ event: DeepRestoreHelperEvent) {
        switch event {
        case .callback(let sequence, let status, let operation, _, let bytes):
            callbackCount += 1
            lastCallbackStatus = "\(status) · \(operation) · \(bytes)B"
            if sequence > 0 { detailText = "回调 #\(sequence) · \(lastCallbackStatus)" }
        case .terminal(let sequence, let status):
            if terminalLatched {
                duplicateTerminalCount += 1
                // 被推翻的终态保留为证据，不参与判定。
                supersededTerminals.append("seq=#\(sequence) status=\(status)")
            } else {
                terminalLatched = true
                deviceResult = status.lowercased() == "successful" ? .success : .failure
                if deviceResult == .success { overallFraction = 1.0 }
            }
        case .prewarmBundleMutation(let reason):
            if let prewarmBundleURLForSession {
                PrewarmBundleManager.shared.invalidate(
                    bundleKey: prewarmBundleURLForSession.lastPathComponent,
                    reason: reason)
                statusText = L10n.t("预热缓存校验失败，已标记失效：") + reason
            }
        case .refused(let reason):
            statusText = L10n.t("子进程拒绝执行：") + reason
        case .restoreSubmitting:
            // P0-1：从这一刻起子进程已锁存 gRestoreInFlight，设备侧写入不可中止。
            // 若此前用户已请求停止（SIGTERM 可能落后于锁存），必须如实说明并恢复监控。
            restoreSubmissionStarted = true
            overallFraction = max(overallFraction, 0.40)
            if phase == .stopping { phase = .running }
            stageText = L10n.t("已发起 Restore，等待框架解包与设备终态")
            statusText = L10n.t("已请求停止；但 Restore 已发起，设备侧写入将继续，以终态为准。")
        case .restoreStarted(let asyncResult):
            restoreSubmissionStarted = true
            restoreStarted = true
            overallFraction = max(overallFraction, 0.45)
            stageText = L10n.t("已发起 Restore，等待框架解包与设备终态")
            detailText = "restore_result=\(asyncResult)（异步启动，非完成）"
        case .waiting(let seconds):
            statusText = L10n.t("已启动，正在等待设备终态（最长 ") + "\(seconds)" + L10n.t(" 秒）…")
        case .keptAlive:
            detailText += detailText.isEmpty ? "kept_alive" : " · kept_alive"
        case .optionsEffective(let behavior):
            detailText += detailText.isEmpty ? "behavior=\(behavior)" : " · behavior=\(behavior)"
        case .final(_, let interrupted, let logBytes, _, let reason, let lastStatus):
            lastFinalReason = reason
            lastFinalStatus = lastStatus
            lastFinalLogBytes = logBytes
            if interrupted { detailText = "final: \(reason) · \(lastStatus) · \(logBytes)B" }
        default:
            break
        }
    }

    /// A refusal after the session registry/coordinator were acquired must
    /// release every acquired owner, or passive monitoring stays suppressed.
    private func cleanupAfterStartRefusal(identifier: String) {
        DeepRestoreSessionRegistry.end(identifier)
        // R11.32A5（Track 1）：拒绝路径必须解绑 USB 跟踪（否则 5s 兜底定时器泄漏）。
        stopUSBChannelTracking()
        if let coordinatorSessionID {
            ActiveOperationCoordinator.shared.end(id: coordinatorSessionID)
            self.coordinatorSessionID = nil
        }
        DeepRestoreOrphanGuard.clear(leaseURL: environment.lease.lockURL)
        disarmSecondConfirmation()
        if let transactionAttemptID {
            environment.lease.clearInProgress(attemptID: transactionAttemptID)
        }
        environment.lease.release(generation: leaseGeneration)
        leaseGeneration = nil
        sessionID = nil
        transactionAttemptID = nil
    }

    private func finish(
        outcome: DeepRestoreHelperOutcome,
        paths: DeepRestoreEvidencePaths
    ) async {
        guard !isFinalizing else { return }
        isFinalizing = true
        phase = .finalizing
        // P2-2/P2-8：收尾时若强制中止的 SIGKILL 尚未发出，先补发一次。
        // R11.31.20（P2-2）：这里**不**再用 `isChildRunning()` 做门控 —— 强制中止
        // 的契约是「宽限期后恰好一次 KILL」，而 runner.forceKillChild 自身已用
        // process.isRunning + ProcessIdentityGuard 做失败安全，对已退出子进程是
        // 无操作。若此处因竞态（finish 先于延迟任务到达）跳过，就会出现
        // 「SIGKILL 一次都没发」的状态未知缺口。exactly-once 仍由
        // forcedAbortForceKillIssued 保证（跨会话误杀防线保留）。
        if forcedAbortRequested, !forcedAbortForceKillIssued {
            environment.runner.forceKillChild()
            forcedAbortForceKillIssued = true
        }
        // 强制中止语义：无论延迟任务是否来得及运行，收尾都必须锁存 UNKNOWN。
        if forcedAbortRequested {
            latchUnknownTransactionAfterForcedAbort()
        }
        forcedAbortTask?.cancel()
        forcedAbortTask = nil
        defer {
            isFinalizing = false
            DeepRestoreSessionRegistry.end(sessionID ?? "")
            // R11.32A5（Track 1）：收尾后再解绑一次（幂等），确保最后任务
            // 结束后 5s 兜底定时器立即停表。
            stopUSBChannelTracking()
            if let coordinatorSessionID {
                ActiveOperationCoordinator.shared.end(id: coordinatorSessionID)
                self.coordinatorSessionID = nil
            }
            if !forcedAbortRequested {
                DeepRestoreOrphanGuard.clear(leaseURL: environment.lease.lockURL)
            }
            disarmSecondConfirmation()
            // A3：强制中止是人工声明「状态未知」，绝不清除 inProgress 标记；
            // 正常终态才按既有策略清理。
            if !forcedAbortRequested,
               RestoreTransactionTerminalPolicy.shouldClear(
                exit: outcome.exit,
                terminalDeviceResult: outcome.terminalDeviceResult) {
                if let transactionAttemptID {
                    environment.lease.clearInProgress(attemptID: transactionAttemptID)
                }
            }
            if forcedAbortRequested, environment.runner.isChildRunning() {
                // P2-2：finish 时子进程仍未回收 → 不释放租约，保留横幅与有界重试。
                beginLeaseReclaimAfterForcedAbort(generation: leaseGeneration)
            } else {
                // 子进程已退出（或非强制中止）：正常释放并清空回收告警。
                forcedAbortReclaimUnconfirmed = false
                forcedAbortReclaimExhausted = false
                environment.lease.release(generation: leaseGeneration)
                leaseGeneration = nil
            }
            sessionID = nil
            transactionAttemptID = nil
        }

        // R11.32A3（P1-3）：子进程已退出 —— 撤销延迟 SIGKILL，避免跨 attempt 补刀。
        cancelDelayedForceKill()
        if childTerminationReason == .notRequested, childLaunchIdentity != nil {
            childTerminationReason = .helperExited
        }
        // 首个有效终态优先：退出码不得改写已经成立的设备成功。
        if let latched = outcome.terminalDeviceResult {
            if !terminalLatched {
                deviceResult = latched
                terminalLatched = true
            }
        } else if !terminalLatched {
            deviceResult = outcome.exit == .deviceFailure ? .failure : .unknown
        }
        duplicateTerminalCount = max(duplicateTerminalCount, outcome.duplicateTerminalCount)

        // R11.32A5（Track 1）：在清空会话标识之前冻结 USB 通道样本并尝试晋级。
        // 拒绝 RSD 推定完成：守卫推定只能记日志/历史，绝不写抹盘基准。
        freezeUSBChannelSnapshotAndMaybePromote(
            deviceResult: deviceResult,
            inferredOnly: rsdGuardCompletionNote != nil)

        // 原始证据归档顺序（评审 F6）：
        // 1) 子进程退出后，框架已自行关闭/刷新其日志；
        // 2) App 以 O_EXCL|O_NOFOLLOW 复制为权威副本并 fsync；
        // 3) 副本的 SHA-256 才是权威摘要，子进程自报字节数仅作参考。
        // P1-3：归档 / SHA-256 / 解析 / 简报原文全部在 nonisolated 后台流式执行，
        // 禁止在 @MainActor 对整文件 Data(contentsOf:) 读。
        let archived = await Task.detached(priority: .utility) {
            DeepRestoreEvidenceIO.archiveRawLog(paths: paths)
        }.value
        let rawBytes = archived?.bytes ?? (DeepRestoreEvidenceIO.fileSize(paths.helperLog) ?? 0)
        let rawSHA = archived?.sha256 ?? ""

        let eventLines = outcome.events.map(Self.encodeEvent).joined(separator: "\n")
        var finalizeErrors: [String] = []
        do {
            _ = try DeepRestoreEvidenceIO.writeNew(
                Data((eventLines.isEmpty ? "" : eventLines + "\n").utf8),
                to: paths.helperEvents)
        } catch {
            finalizeErrors.append("helper-events: \(error.localizedDescription)")
        }

        let parsed = await Task.detached(priority: .utility) { () -> (DeviceRestoreOutputResult?, String?) in
            let deep = try? DeviceRestoreOutputParser.parse(url: paths.rawLog)
            let rawText = try? String(contentsOf: paths.rawLog, encoding: .utf8)
            return (deep, rawText)
        }.value
        let deep = parsed.0
        writeCoverage(paths: paths, deep: deep, outcome: outcome, errors: &finalizeErrors)
        // P2-4：简报派生与写盘在后台完成；主线程只回收错误串。
        finalizeErrors.append(contentsOf: await writeBrief(
            paths: paths,
            deep: deep,
            rawText: parsed.1,
            outcome: outcome))

        writeResult(
            paths: paths,
            finalizeErrors: finalizeErrors,
            deviceResult: deviceResult,
            outcome: outcome,
            rawBytes: rawBytes,
            rawSHA: rawSHA,
            fingerprint: sessionFingerprint.isEmpty
                ? (fingerprints.values.first ?? "")
                : sessionFingerprint,
            usbChannelFields: frozenUSBChannelFields)

        overallFraction = deviceResult == .success ? 1.0 : overallFraction
        frozenExecutionOperation = nil
        phase = .finished
        evidence = paths
        if forcedAbortRequested {
            let marker = "\n\n> 已由维修师强制中止，以下为中止前已捕获日志。\n"
            if let handle = try? FileHandle(forWritingTo: paths.brief) {
                try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(marker.utf8))
                try? handle.close()
            }
        }
        statusText = Self.terminalStatusText(
            deviceResult: deviceResult,
            interrupted: outcome.interrupted || outcome.exit == .terminated,
            hasEvidence: rawBytes > 0)
        if let rsdGuardCompletionNote {
            statusText = rsdGuardCompletionNote + "\n" + statusText
        }
        if forcedAbortRequested {
            statusText = forcedAbortNotice + "\n" + statusText
        }
        if !finalizeErrors.isEmpty {
            // 不再只写 JSON：收尾写入失败必须在界面上可见（B4 收尾）。
            statusText += "\n" + L10n.t("证据写入不完整：")
                + finalizeErrors.joined(separator: "；")
        }
        if ownerRecordFailed {
            // 明文展示：这是安全降级，不是普通失败；已发起 Restore 时不得谎称「未发起」。
            statusText = (restoreSubmissionStarted
                ? L10n.t("诊断所有者记录写入失败；Restore 已发起，未发送停止信号，以设备终态为准。")
                : L10n.t("诊断所有者记录写入失败，已中止本次会话（未发起 Restore）。"))
                + "\n" + statusText
        }
        if deviceResult == .unknown {
            // 必须显示具体退出码/原因/最后回调，不能只说"设备结果未知"。
            statusText += "\n" + Self.abnormalExitDetail(
                outcome: outcome,
                reason: lastFinalReason,
                lastStatus: lastFinalStatus,
                logBytes: rawBytes)
        }
        if outcome.exit == .refused {
            phase = .refused
        }
        // 让「RLM 日志」页立即看到这次会话（用户要求 #4）。
        DeepRestoreHistoryStore.shared.refreshInBackground()
    }

    // 供 UI 在状态栏展示的证据路径（不改变会话身份）。
    var evidenceDirectoryPath: String { evidence?.sessionDirectory.path ?? "" }
    var liveRawLogURL: URL? { evidence?.rawLog }
    var liveSessionDirectoryURL: URL? { evidence?.sessionDirectory }
    var canForceAbort: Bool { phase == .running && !forcedAbortRequested }
    /// A3：强制中止后 UNKNOWN 事务横幅必须立刻点亮（即使租约已释放）。
    @Published private(set) var forcedAbortUnknownLatched = false
    /// R11.31.20（P2-2）：子进程回收未确认（横幅展示用；租约仍保留）。
    @Published private(set) var forcedAbortReclaimUnconfirmed = false
    /// R11.31.20（P2-10）：有界重试窗口耗尽仍存活 → 租约滞留（诚实状态）。
    @Published private(set) var forcedAbortReclaimExhausted = false
    /// R11.31.20（P2-2）：世代化有界重试参数（测试可注入更短窗口）。
    var forcedAbortReclaimRetryInterval: TimeInterval = 0.5
    var forcedAbortReclaimRetryCount = 6
    private var forcedAbortReclaimTask: Task<Void, Never>?
    /// P2-2：强制中止的 SIGKILL 是否已经发出（finish 早于延迟任务时的补发判定）。
    private var forcedAbortForceKillIssued = false
    var forcedAbortNotice: String {
        "已由维修师强制中止，以下为中止前已捕获日志。"
    }
    /// R11.31.20（P2-2）：强制中止横幅；子进程仍存活时升级为诚实告警。
    var forcedAbortReclaimBanner: String? {
        forcedAbortReclaimUnconfirmed
            ? L10n.t("子进程回收未确认，请检查目标机连接")
            : nil
    }
    /// R11.31.20b（P1-2）：有界重试耗尽 → 红色可执行告警。
    ///
    /// 与橙色「回收未确认」分开：此时窗口已用尽、租约仍被占用，必须明确要求
    /// 维修师手动检查目标机，而不是无限重复同一句提示。
    var forcedAbortReclaimExhaustedBanner: String? {
        forcedAbortReclaimExhausted
            ? L10n.t("子进程仍未退出，租约保持占用，请手动检查目标机")
            : nil
    }

    /// R11.31.17：与普通 stop() 严格分离的人工二次确认强制中止。
    ///
    /// P2-8：延迟 SIGKILL 严格绑定本次 attemptID，并在 finish() 时显式取消，
    /// 杜绝跨会话误杀。A3：SIGKILL 后立即释放**本会话世代**的租约，但保留
    /// inProgress 未知事务标记与 `.deep-owner` 记录，并立刻点亮 UNKNOWN 横幅。
    func forceAbortAfterUserConfirmation() {
        guard phase == .running, !forcedAbortRequested,
              let attempt = transactionAttemptID else { return }
        forcedAbortRequested = true
        forcedAbortAttemptID = attempt
        phase = .stopping
        statusText = forcedAbortNotice
        childTerminationReason = .userForceKill
        environment.runner.terminateChild()
        let runner = environment.runner
        let delay = max(0, forcedAbortKillDelay)
        forcedAbortTask?.cancel()
        forcedAbortTask = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(delay * 1_000_000_000))
            // R11.31.20（P2-2）：即使 finish 已经进入收尾，也**必须**补发这一次
            // SIGKILL —— 强制中止的契约是「宽限期后恰好一次 KILL」。runner 的
            // forceKillChild 自身已用 process.isRunning + ProcessIdentityGuard
            // 做失败安全，因此重复/滞后调用不会误杀；exactly-once 由
            // forcedAbortForceKillIssued 保证。
            guard let self, !Task.isCancelled,
                  self.forcedAbortAttemptID == attempt else { return }
            if !self.forcedAbortForceKillIssued {
                runner.forceKillChild()
                self.forcedAbortForceKillIssued = true
            }
            // P2-2/T9：仅当子进程确实已退出才释放租约；仍存活则保留并重试。
            self.beginLeaseReclaimAfterForcedAbort(
                generation: self.leaseGeneration)
            self.latchUnknownTransactionAfterForcedAbort()
        }
    }

    /// R11.31.20（P2-2/T9）：强制中止后的租约回收。
    ///
    /// - 子进程**已退出** → 立即释放本会话世代租约（幂等）；
    /// - 子进程**仍存活** → **不释放**租约，点亮「子进程回收未确认」横幅，并做
    ///   世代化有界重试（默认 0.5s × 6）；子进程稍后退出时自动释放；
    /// - 窗口耗尽仍存活 → 保留租约与滞留状态，绝不伪报回收成功（P2-10）。
    private func beginLeaseReclaimAfterForcedAbort(generation: UInt64?) {
        guard let generation,
              generation == environment.lease.acquisitionGeneration,
              leaseGeneration == generation else { return }
        let runner = environment.runner
        if !runner.isChildRunning() {
            forcedAbortReclaimUnconfirmed = false
            forcedAbortReclaimExhausted = false
            environment.lease.release(generation: generation)
            leaseGeneration = nil
            return
        }
        forcedAbortReclaimUnconfirmed = true
        forcedAbortReclaimTask?.cancel()
        let interval = max(0.01, forcedAbortReclaimRetryInterval)
        let attempts = max(1, forcedAbortReclaimRetryCount)
        forcedAbortReclaimTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for _ in 0..<attempts {
                try? await Task.sleep(
                    nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled else { return }
                guard self.leaseGeneration == generation else { return }
                if !runner.isChildRunning() {
                    self.forcedAbortReclaimUnconfirmed = false
                    self.forcedAbortReclaimExhausted = false
                    self.environment.lease.release(generation: generation)
                    self.leaseGeneration = nil
                    return
                }
            }
            guard !Task.isCancelled else { return }
            self.forcedAbortReclaimExhausted = true
        }
    }

    private func latchUnknownTransactionAfterForcedAbort() {
        guard !forcedAbortUnknownLatched else { return }
        forcedAbortUnknownLatched = true
        NotificationCenter.default.post(
            name: RestoreProcessLease.unknownTransactionDidLatchNotification,
            object: nil)
    }

    private func refuse(_ reason: String) {
        frozenExecutionOperation = nil
        phase = .refused
        statusText = reason
        blockReason = reason
        canStart = false
    }

    /// 运行中每秒刷新：耗时 / 阶段 / 原始日志实时大小（用文件大小，不用回调 LogData 的 0B）。
    func refreshLiveTelemetry() {
        guard phase.isBusy || phase == .finished else { return }
        if let startedAt {
            elapsedSeconds = max(0, Int(Date().timeIntervalSince(startedAt)))
        }
        if let evidence {
            if let size = DeepRestoreEvidenceIO.fileSize(evidence.helperLog) {
                liveLogBytes = size
            } else if let size = DeepRestoreEvidenceIO.fileSize(evidence.rawLog) {
                liveLogBytes = size
            }
        }
        ingestProgressTail()
        if phase == .running {
            stageText = restoreStarted
                ? L10n.t("等待设备终态（框架解包/刷写中）")
                : L10n.t("枚举设备与前置校验")
        } else if phase == .stopping {
            stageText = L10n.t("正在停止诊断进程")
        } else if phase == .finalizing {
            stageText = L10n.t("收尾并归档证据")
        }
    }

    /// R11.32A4：1 秒遥测的日志读取移到后台；主线程只做「一次在飞 + 只取最新」，
    /// 绝不每秒在主线程 `seek` + 读最多 1 MiB。
    private func ingestProgressTail() {
        guard let evidence else { return }
        guard !telemetryTailInFlight else {
            telemetryTailRequested = true
            return
        }
        let candidates = [evidence.helperLog, evidence.rawLog]
        guard let url = candidates.first(where: {
            (try? FileManager.default.attributesOfItem(atPath: $0.path)) != nil
        }) else { return }
        let size = UInt64(max(0, DeepRestoreEvidenceIO.fileSize(url) ?? 0))
        guard size > progressCursor else { return }
        telemetryTailInFlight = true
        let cursor = progressCursor
        // R11.32A6（Track 3）：切行与单行裁剪也在后台完成；主线程只做有界追加。
        let carry = memoryLogCarry
        Task { [weak self] in
            let read = await Task.detached(priority: .utility) {
                () -> (Data, UInt64, DeepRestoreMemoryLogChunk)? in
                guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
                defer { try? handle.close() }
                guard (try? handle.seek(toOffset: cursor)) != nil else { return nil }
                let remaining = size - cursor
                let cap = min(remaining, 1_048_576)
                guard let data = try? handle.read(upToCount: Int(cap)),
                      !data.isEmpty else { return nil }
                let chunk = DeepRestoreMemoryLogBuffer.splitLines(
                    carry: carry, chunk: data)
                return (data, cursor + UInt64(data.count), chunk)
            }.value
            guard let self else { return }
            self.telemetryTailInFlight = false
            if let read {
                self.progressCursor = read.1
                _ = self.progressStore.ingest(read.0)
                self.progressSnapshot = self.progressStore.snapshot
                self.memoryLogCarry = read.2.carry
                self.appendMemoryLogLines(read.2.lines)
            }
            if self.telemetryTailRequested {
                self.telemetryTailRequested = false
                self.ingestProgressTail()
            }
        }
    }

    /// R11.32A6（Track 3）：按 attemptID 隔离复位有界内存日志（新会话/新 attempt）。
    private func resetMemoryLog(attemptID: UUID?) {
        memoryLogBuffer.reset(attemptID: attemptID)
        memoryLogCarry = ""
        memoryLogSnapshot = memoryLogBuffer.snapshot
    }

    /// R11.32A6（Track 3）：把后台切好的原文行追加进有界环形缓冲并发布只读快照。
    private func appendMemoryLogLines(_ lines: [String]) {
        guard let attemptID = transactionAttemptID, !lines.isEmpty else { return }
        memoryLogBuffer.begin(attemptID: attemptID)
        memoryLogBuffer.append(lines: lines, timestamp: Date())
        memoryLogSnapshot = memoryLogBuffer.snapshot
    }

    /// 遥测展示用的格式化文本。
    static func elapsedText(_ seconds: Int) -> String {
        String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    static func logSizeText(_ bytes: Int) -> String {
        String(format: "%.1f KB", Double(bytes) / 1024.0)
    }

    // MARK: - 停止（诚实的取消语义）

    var stopButtonTitle: String {
        L10n.t("停止诊断进程")
    }

    var stopNotice: String {
        L10n.t("停止只会结束本机诊断进程；设备可能仍在恢复，请以子进程最终退出的设备结果为准。")
    }

    /// restore 已发起后，"停止"只能退出监控，不能中止设备侧恢复。
    var canStop: Bool { phase == .running && !restoreSubmissionStarted }
    var stopIsExitOnly: Bool { phase == .running && restoreSubmissionStarted }

    func stop() {
        if phase != .running && phase != .verifying && phase != .stopping {
            return
        }
        attemptCancelLatched = true
        guard !restoreSubmissionStarted else {
            // 已锁存 restore_submitting / restore_started：不发送任何信号，避免中途断管；
            // 只记录用户意图，由正常终态/超时收尾（P0-1）。
            statusText = L10n.t("Restore 已发起：无法中止设备侧恢复，将继续监控到终态或超时。")
            return
        }
        phase = .stopping
        // 诚实文案：stop 与 restore_submitting 可能在同一毫秒交错，设备侧可能已开始写入。
        statusText = L10n.t("已请求停止诊断进程；若框架已发起 Restore，设备侧写入将继续，以终态为准。")
        childTerminationReason = .userCancel
        environment.runner.terminateChild()
    }

    // MARK: - R11.32A3（P1-3）同一代子进程的延迟 SIGKILL

    /// 安排 0.5s 后的守卫补刀：只对 `attemptID + generation` 完全相同的
    /// attempt 生效，并在子进程退出/收尾时撤销。
    private func scheduleDelayedForceKill(
        attemptID: UUID?,
        generation: UInt64,
        reason: DeepRestoreChildTerminationReason
    ) {
        guard let attemptID,
              attemptID == transactionAttemptID,
              generation == attemptGeneration else { return }
        cancelDelayedForceKill()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.performGuardedForceKill(
                    attemptID: attemptID,
                    generation: generation,
                    reason: reason)
            }
        }
        delayedKillWorkItem = item
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + 0.5,
            execute: item)
    }

    /// 撤销延迟 SIGKILL（子进程退出 / 收尾 / 新 attempt）。
    private func cancelDelayedForceKill() {
        delayedKillWorkItem?.cancel()
        delayedKillWorkItem = nil
    }

    /// 守卫补刀：代次 + 启动身份全部一致且子进程确实仍存活才发 SIGKILL。
    private func performGuardedForceKill(
        attemptID: UUID,
        generation: UInt64,
        reason: DeepRestoreChildTerminationReason
    ) {
        // 子进程已退出 / PID 被复用 / 换 attempt 时 decision != .matches：绝不补刀。
        guard DeepRestoreGuardedKillDecision.maySignal(
            scheduledAttemptID: attemptID,
            currentAttemptID: transactionAttemptID,
            scheduledGeneration: generation,
            currentGeneration: attemptGeneration,
            phaseIsBusy: phase.isBusy,
            identity: childLaunchIdentity) else { return }
        environment.runner.forceKillChild()
        if childTerminationReason == .notRequested {
            childTerminationReason = reason
        }
    }

    // MARK: - 导出重试（不覆盖原始会话目录）

    @discardableResult
    func exportAgain() -> URL? {
        guard let evidence else { return nil }
        exportCount += 1
        let destination = evidence.sessionDirectory
            .appendingPathComponent("export-\(exportCount)", isDirectory: true)
        do {
            try DeepRestoreEvidenceIO.makePrivateDirectory(destination)
            for source in [evidence.rawLog, evidence.brief, evidence.helperEvents,
                           evidence.coverage, evidence.result, evidence.session] {
                guard fileManager.fileExists(atPath: source.path) else { continue }
                let data = try Data(contentsOf: source)
                _ = try DeepRestoreEvidenceIO.writeNew(
                    data, to: destination.appendingPathComponent(source.lastPathComponent))
            }
            return destination
        } catch {
            // 导出失败不回滚、不删除原始证据；返回 nil 由 UI 提示可重试。
            return nil
        }
    }

    // MARK: - R11.32A5（Track 1）USB 通道跟踪与冻结

    /// 绑定本会话到全应用唯一 USB 协调器；订阅 revision 只在展示字段变化时更新。
    private func beginUSBChannelTracking(
        attemptID: UUID,
        canonicalECID: String
    ) {
        usbTrackingAttemptID = attemptID
        USBLinkSpeedCenter.shared.startTracking(
            attemptID: attemptID, canonicalECID: canonicalECID)
        usbChannelSubscription = USBLinkSpeedCenter.shared.$revision
            .sink { [weak self] _ in
                guard let self else { return }
                self.refreshUSBLinkSnapshotLive()
            }
        refreshUSBLinkSnapshotLive()
    }

    /// 活动期实时快照（未取得有效速率时保持 nil，绝不显示伪造的「未知高速」）。
    private func refreshUSBLinkSnapshotLive() {
        guard let attemptID = usbTrackingAttemptID else { return }
        let snapshot = USBLinkSpeedCenter.shared.displaySnapshot(
            attemptID: attemptID,
            canonicalECID: nil,
            modelIdentifier: sessionModel.isEmpty ? nil : sessionModel)
        guard snapshot.linkSpeedBps != nil
            || snapshot.usedHighSpeedChannel != nil else { return }
        usbLinkSnapshot = snapshot
    }

    /// 解绑（幂等）：拒绝路径 / 收尾都必须调用，避免 5s 兜底定时器泄漏。
    private func stopUSBChannelTracking() {
        usbChannelSubscription?.cancel()
        usbChannelSubscription = nil
        if let attemptID = usbTrackingAttemptID {
            USBLinkSpeedCenter.shared.stopTracking(attemptID: attemptID)
        }
        usbTrackingAttemptID = nil
    }

    /// 在清空会话标识之前冻结样本，并按晋级红线决定是否写抹盘基准。
    private func freezeUSBChannelSnapshotAndMaybePromote(
        deviceResult: DeepRestoreDeviceResult,
        inferredOnly: Bool
    ) {
        guard let attemptID = usbTrackingAttemptID else { return }
        let snapshot = USBLinkSpeedCenter.shared.frozenSnapshot(
            attemptID: attemptID)
        usbLinkSnapshot = snapshot
        frozenUSBChannelFields = USBLinkHistoryFields(
            usbLinkSpeedText: snapshot?.speedText,
            usbTopologyText: snapshot?.topologyText,
            usedHighSpeedChannel: snapshot?.usedHighSpeedChannel).sanitized
        // 晋级红线：仅真实抹盘 Restore + 明确设备成功终态 + 非 RSD 推定/取消/未知。
        let isEraseRestore = (frozenExecutionOperation ?? .eraseRestore)
            == .eraseRestore
        let duration = startedAt.map { Date().timeIntervalSince($0) }
        USBLinkSpeedCenter.shared.considerDeepDiagnosticPromotion(
            attemptID: attemptID,
            isEraseRestore: isEraseRestore,
            deviceSucceeded: deviceResult == .success && !forcedAbortRequested,
            inferredOnly: inferredOnly,
            modelIdentifier: sessionModel.isEmpty ? nil : sessionModel,
            cpid: sessionCPIDValue,
            bdid: sessionBDIDValue,
            firmwareVersion: PrewarmCompatibility.productVersion(
                fromIPSWFileName: sessionIPSWName),
            productBuild: nil,
            durationSeconds: duration)
        stopUSBChannelTracking()
    }

    // MARK: - 证据写入

    private func writeSessionRecord(
        paths: DeepRestoreEvidencePaths,
        device: DeepRestoreDeviceIdentity,
        firmware: URL,
        fingerprint: String,
        operation: DeepRestoreOperation
    ) {
        sessionCPIDText = device.cpidText
        sessionBDIDText = device.bdidText
        let payload: [String: Any] = [
            "schemaVersion": 1,
            "mode": operation == .revive ? "deep-revive" : "deep-erase-restore",
            "startedAt": ISO8601DateFormatter().string(from: Date()),
            "cpid": device.cpidText,
            "bdid": device.bdidText,
            "fingerprint": fingerprint,
            "boardPseudonym": ECIDHistorySaltStore.loadOrCreate().flatMap {
                ECIDHistorySaltStore.boardPseudonym(
                    ecidCanonicalHex: device.ecidCanonicalHex, salt: $0)
            } ?? "",
            "ipswName": firmware.lastPathComponent,
            "ipswVerification": ipswVerificationMode,
            "privacy": [
                "rawDeviceLogs":
                    "本地原始证据：框架写入的设备标识（ECID/序列号）可能存在于 raw/ 与 helper/ 日志中，仅本地留存，不随脱敏副本分享。",
                "derivedArtifacts":
                    "派生证据（简报 / coverage / session-result）不含原始 ECID：仅会话盐派生指纹与相对路径。",
                "usbChannel":
                    "USB 通道速率/拓扑记录在 session-result.json；写入前已去除序列号、ECID、控制字符与换行。"
            ]
        ]
        if let data = try? JSONSerialization.data(
            withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            _ = try? DeepRestoreEvidenceIO.writeNew(data, to: paths.session)
        }
    }

    private func writeCoverage(
        paths: DeepRestoreEvidencePaths,
        deep: DeviceRestoreOutputResult?,
        outcome: DeepRestoreHelperOutcome,
        errors: inout [String]
    ) {
        let bytes = deep?.blocks.reduce(0) { $0 + $1.bodyByteCount } ?? 0
        let lines = deep?.blocks.reduce(0) { $0 + $1.bodyLineCount } ?? 0
        let state = deep?.state.rawValue ?? "noMarkers"
        let complete = (deep?.state == .complete) ? "YES" : "NO"
        let content = """
        DEEP_DIAGNOSTIC_MODE=YES
        IPSW_NAME=\(sessionIPSWName)
        SESSION_STARTED_AT=\(ISO8601DateFormatter().string(from: startedAt ?? Date()))
        SESSION_FINISHED_AT=\(ISO8601DateFormatter().string(from: Date()))
        MACHINE_MODEL=\(sessionModel.isEmpty ? "UNVERIFIED" : sessionModel)
        SESSION_FINGERPRINT=\(sessionFingerprint)
        DEVICE_RESTORE_OUTPUT_STATE=\(state)
        DEVICE_RESTORE_OUTPUT_BLOCKS=\(deep?.blockCount ?? 0)
        DEVICE_RESTORE_OUTPUT_BYTES=\(bytes)
        DEVICE_RESTORE_OUTPUT_LINES=\(lines)
        DEVICE_RESTORE_OUTPUT_COMPLETE=\(complete)
        DEVICE_RESULT=\(deviceResult.rawValue)
        HELPER_EXIT=\(outcome.exit.rawValue)
        INTERRUPTED=\(outcome.interrupted ? "YES" : "NO")
        CHILD_TERMINATION=\(childTerminationReason.rawValue)
        """
        do {
            _ = try DeepRestoreEvidenceIO.writeNew(
                Data((content + "\n").utf8), to: paths.coverage)
        } catch {
            errors.append("coverage: \(error.localizedDescription)")
        }
    }

    /// R11.31.20（P2-4）：简报派生整体移入后台 utility 任务。
    ///
    /// 主线程只做**值类型快照**（参数 / 时间 / 会话指纹 / 盐 / 已锁存设备结果），
    /// 然后把 `DiagnosticLogBuilder.build`、`DiagnosticBriefBuilder.build`、
    /// `DeepBriefComposer.compose`、`DeepRestorePrivacy.redactArtifacts` 与文件写入
    /// 全部放进 `Task.detached(priority: .utility)`；后台只回传错误串，绝不触碰
    /// `@MainActor` 状态。
    @discardableResult
    private func writeBrief(
        paths: DeepRestoreEvidencePaths,
        deep: DeviceRestoreOutputResult?,
        rawText: String?,
        outcome: DeepRestoreHelperOutcome
    ) async -> [String] {
        // C5：在主线程取一次基准（读取命中缓存；不是文件重扫）。
        let baseline: GoldenBaselinePackage?
        if let baselineProvider {
            baseline = baselineProvider(sessionModel)
        } else if !sessionModel.isEmpty {
            baseline = GoldenBaselineStore.shared.load(
                modelIdentifier: sessionModel, tier: .standard)
        } else {
            baseline = nil
        }
        let snapshot = DeepBriefWriteSnapshot(
            paths: paths,
            deep: deep,
            rawText: rawText,
            outcome: outcome,
            deviceResult: deviceResult,
            baseline: baseline,
            startedAt: startedAt,
            finishedAt: Date(),
            sessionFingerprint: sessionFingerprint,
            ipswName: sessionIPSWName,
            model: sessionModel,
            cpidText: sessionCPIDText.isEmpty ? "UNVERIFIED" : sessionCPIDText,
            bdidText: sessionBDIDText.isEmpty ? "UNVERIFIED" : sessionBDIDText,
            ecidCanonicalHexes: Array(fingerprints.keys),
            fingerprints: Array(fingerprints.values),
            sessionSaltHex: sessionSaltHex)
        return await Task.detached(priority: .utility) {
            Self.renderBrief(snapshot)
        }.value
    }

    /// 后台渲染（nonisolated static）：输入全部是快照值，输出只有错误串。
    nonisolated private static func renderBrief(
        _ snapshot: DeepBriefWriteSnapshot
    ) -> [String] {
        var errors: [String] = []
        let paths = snapshot.paths
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: paths.rawLog.path) else {
            return errors
        }
        // R6：深度模式使用按优先级渲染的合成器（原始证据仍是 raw/ 日志）。
        if let deep = snapshot.deep,
           let block = deep.blocks.first,
           let rawText = snapshot.rawText,
           let blockText = extractBlockBody(rawText, block: block) {
            let info = DeepBriefComposer.SessionInfo(
                startedAt: snapshot.startedAt,
                finishedAt: snapshot.finishedAt,
                fingerprint: snapshot.sessionFingerprint,
                ipswName: snapshot.ipswName,
                model: snapshot.model,
                cpid: snapshot.cpidText,
                bdid: snapshot.bdidText,
                deviceResult: snapshot.deviceResult.rawValue,
                helperExit: snapshot.outcome.exit.rawValue)
            let hostCheckpoint = extractHostCheckpoint(rawText)
            let composed = DeepBriefComposer.compose(
                blockText: blockText,
                startLine: block.startLine,
                session: info,
                updaterTextPresent:
                    blockText.localizedCaseInsensitiveContains("update_mcdp29xx"),
                blockBytes: deep.blocks.reduce(0) { $0 + $1.bodyByteCount },
                blockLines: deep.blocks.reduce(0) { $0 + $1.bodyLineCount },
                blockCount: deep.blockCount,
                closure: block.closure.rawValue,
                hostCheckpoint: hostCheckpoint,
                baseline: snapshot.baseline)
            let sanitizedDeep = DeepRestorePrivacy.redactArtifacts(
                composed,
                ecidCanonicalHexes: snapshot.ecidCanonicalHexes,
                sessionSaltHex: snapshot.sessionSaltHex,
                fingerprints: snapshot.fingerprints)
            do {
                _ = try DeepRestoreEvidenceIO.writeNew(
                    Data(sanitizedDeep.utf8), to: paths.brief)
            } catch {
                errors.append("brief: \(error.localizedDescription)")
            }
            return errors
        }
        guard let metrics = try? DiagnosticLogBuilder.build(
            fromRaw: paths.rawLog, to: paths.derivedLog) else { return errors }
        let coverageText =
            (try? String(contentsOf: paths.coverage, encoding: .utf8)) ?? ""
        guard let brief = try? DiagnosticBriefBuilder.build(
            rawURL: paths.rawLog,
            metrics: metrics,
            coverageText: coverageText,
            deepCoverage: snapshot.deep) else { return errors }
        // 派生文本（简报）按本会话规范 ECID 的值级形态脱敏；原始日志保持原字节。
        let sanitized = DeepRestorePrivacy.redactArtifacts(
            brief,
            ecidCanonicalHexes: snapshot.ecidCanonicalHexes,
            sessionSaltHex: snapshot.sessionSaltHex,
            fingerprints: snapshot.fingerprints)
        do {
            _ = try DeepRestoreEvidenceIO.writeNew(
                Data(sanitized.utf8), to: paths.brief)
        } catch {
            errors.append("brief: \(error.localizedDescription)")
        }
        return errors
    }

    private func writeResult(
        paths: DeepRestoreEvidencePaths,
        finalizeErrors: [String],
        deviceResult: DeepRestoreDeviceResult,
        outcome: DeepRestoreHelperOutcome,
        rawBytes: Int,
        rawSHA: String,
        fingerprint: String?,
        usbChannelFields: USBLinkHistoryFields = .empty
    ) {
        var payload: [String: Any] = [
            "schemaVersion": 1,
            "deviceResult": deviceResult.rawValue,
            "helperExit": outcome.exit.rawValue,
            "interrupted": outcome.interrupted,
            "terminalLatched": terminalLatched,
            "duplicateTerminalCount": duplicateTerminalCount,
            "callbackCount": outcome.callbackCount,
            "malformedLineCount": outcome.malformedLineCount,
            "supersededTerminals": supersededTerminals,
            "finalizeErrors": finalizeErrors,
            "ownerRecordFailed": ownerRecordFailed,
            "childTermination": childTerminationReason.rawValue,
            "ipswVerification": ipswVerificationMode,
            "rawLogBytes": rawBytes,
            "rawLogSHA256": rawSHA,
            "fingerprint": fingerprint ?? "UNKNOWN",
            "finishedAt": ISO8601DateFormatter().string(from: Date())
        ]
        // R11.32A5（Track 1）：USB 通道三字段（可选、已净化；缺省不写）。
        let sanitizedUSB = usbChannelFields.sanitized
        if let speedText = sanitizedUSB.usbLinkSpeedText {
            payload["usbLinkSpeedText"] = speedText
        }
        if let topologyText = sanitizedUSB.usbTopologyText {
            payload["usbTopologyText"] = topologyText
        }
        if let usedHighSpeed = sanitizedUSB.usedHighSpeedChannel {
            payload["usedHighSpeedChannel"] = usedHighSpeed
        }
        if let data = try? JSONSerialization.data(
            withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            _ = try? DeepRestoreEvidenceIO.writeNew(data, to: paths.result)
        }
    }

    static func encodeEvent(_ event: DeepRestoreHelperEvent) -> String {
        var object: [String: Any] = [:]
        switch event {
        case .hello(let version, let resolved, let missing):
            object = ["event": "hello", "frameworkVersion": version,
                      "symbolsResolved": resolved, "symbolsMissing": missing]
        case .device(let fingerprint, let cpid, let bdid, let state):
            object = ["event": "device", "fingerprint": fingerprint,
                      "cpid": cpid, "bdid": bdid, "state": state]
        case .coverage(let count, let fp, let cpid, let bdid):
            object = ["event": "coverage", "deviceCount": count,
                      "fingerprintMatched": fp, "cpidMatched": cpid, "bdidMatched": bdid]
        case .restoreSubmitting:
            object = ["event": "restore_submitting", "inFlight": true,
                      "treatAsSuccess": false]
        case .restoreStarted(let result):
            object = ["event": "restore_started", "asyncResult": Int(result)]
        case .callback(let sequence, let status, let operation, let logType, let bytes):
            object = ["event": "callback", "seq": sequence, "status": status,
                      "operation": operation, "logType": logType, "bytes": bytes]
        case .terminal(let sequence, let status):
            object = ["event": "terminal", "seq": sequence,
                      "status": status, "terminal": true]
        case .prewarmBundleMutation(let reason):
            object = ["event": "prewarm_bundle_mutation", "reason": reason]
        case .logFile(let path, let bytes):
            // 只记录相对位置，避免把绝对用户路径写进可分享的事件流（P0-5）。
            let relative = path.contains("/helper/")
                ? "helper/" + (path as NSString).lastPathComponent
                : (path as NSString).lastPathComponent
            object = ["event": "log_file", "path": relative, "bytes": bytes]
        case .refused(let reason):
            object = ["event": "refused", "reason": reason]
        case .final(let result, let interrupted, let logBytes, let fingerprint,
                    let reason, let lastStatus):
            object = ["event": "final", "deviceResult": result.rawValue,
                      "interrupted": interrupted, "logBytes": logBytes,
                      "fingerprint": fingerprint ?? "UNKNOWN",
                      "reason": reason, "lastStatus": lastStatus]
        case .waiting(let seconds):
            object = ["event": "waiting", "timeoutSeconds": seconds]
        case .options(let keys):
            object = ["event": "options", "keys": keys]
        case .keptAlive:
            object = ["event": "kept_alive"]
        case .optionsEffective(let behavior):
            object = ["event": "options_effective", "restoreBehavior": behavior]
        case .unknown(let kind):
            object = ["event": "unknown", "kind": kind]
        }
        guard let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    static func makeSessionID() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let suffix = DeepRestoreIdentity.hexString(DeepRestoreIdentity.makeSessionSalt())
            .prefix(8)
        return "\(stamp)-\(suffix)"
    }

    /// 取深度块的**正文**（不含标记行），用于简报合成器。
    nonisolated private static func extractBlockBody(
        _ rawText: String,
        block: DeviceRestoreOutputBlock
    ) -> String? {
        let lines = rawText.split(separator: "\n", omittingEmptySubsequences: false)
        guard block.startLine < block.endLine ?? lines.count else { return nil }
        let start = block.startLine            // 1-based 标记行
        let safeCount = lines.count
        guard start >= 0, start < safeCount else { return nil }
        if let endLine = block.endLine {
            // 1-based 结束标记行：正文是 (start, endLine) 半开区间。
            let end = min(endLine, safeCount)
            guard start + 1 <= end - 1 else { return nil }
            return lines[start..<(end - 1)].joined(separator: "\n")
        }
        // missingEnd：没有结束标记，末行不能被丢掉。
        return lines[(start + 1)..<safeCount].joined(separator: "\n")
    }

    /// 主机侧首个 checkpoint 失败（Started / Failed 行号与时间）。
    nonisolated private static func extractHostCheckpoint(_ rawText: String) -> (
        id: String?, name: String?, startLine: Int?, startDate: Date?,
        failLine: Int?, failDate: Date?)? {
        let started = try? NSRegularExpression(
            pattern: #"Started checkpoint id:\s*(0x[0-9A-Fa-f]+)\s*\(([^)]+)\)"#)
        let failed = try? NSRegularExpression(
            pattern: #"Checkpoint\s+(0x[0-9A-Fa-f]+)\s*\(([^)]+)\)\s+failed with result"#)
        guard let started, let failed else { return nil }
        var result: (String?, String?, Int?, Date?, Int?, Date?) = (nil, nil, nil, nil, nil, nil)
        var lastStart: (id: String, name: String, line: Int, date: Date?)?
        let formatter = ISO8601DateFormatter()
        let linePattern = try? NSRegularExpression(
            pattern: #"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{6}[+-]\d{4})"#)
        for (index, slice) in rawText.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = String(slice)
            let date: Date? = {
                guard let linePattern,
                      let match = linePattern.firstMatch(
                        in: line, range: NSRange(line.startIndex..., in: line)),
                      let range = Range(match.range(at: 1), in: line) else { return nil }
                return formatter.date(from: String(line[range]))
            }()
            if let match = started.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               match.numberOfRanges >= 3,
               let idRange = Range(match.range(at: 1), in: line),
               let nameRange = Range(match.range(at: 2), in: line) {
                lastStart = (String(line[idRange]), String(line[nameRange]), index + 1, date)
                continue
            }
            if let match = failed.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               match.numberOfRanges >= 2,
               let idRange = Range(match.range(at: 1), in: line) {
                let id = String(line[idRange])
                if result.0 == nil {
                    result = (id,
                              lastStart?.name,
                              lastStart?.line,
                              lastStart?.date,
                              index + 1,
                              date)
                }
                break
            }
        }
        guard result.0 != nil else { return nil }
        return (result.0, result.1, result.2, result.3, result.4, result.5)
    }

    /// 异常退出的可操作说明（真机 R3：用户只看到"已中断"，无法判断是超时还是崩溃）。
    static func abnormalExitDetail(
        outcome: DeepRestoreHelperOutcome,
        reason: String,
        lastStatus: String,
        logBytes: Int
    ) -> String {
        var parts: [String] = []
        switch outcome.exit {
        case .noTerminal:
            parts.append(L10n.t("原因：等待设备终态超时（未收到 Successful/Failed）。"))
        case .terminated:
            parts.append(L10n.t("原因：诊断进程被停止（SIGTERM）。"))
        case .refused:
            parts.append(L10n.t("原因：前置校验拒绝，未发起 Restore。"))
        case .frameworkError:
            parts.append(L10n.t("原因：框架或符号不可用。"))
        case .unknown:
            parts.append(L10n.t("原因：子进程异常退出（可能有崩溃）。"))
        default:
            break
        }
        parts.append(L10n.t("退出码：") + "\(outcome.exit.rawValue)")
        if !reason.isEmpty, reason != "UNKNOWN" {
            parts.append(L10n.t("终态原因：") + reason)
        }
        if !lastStatus.isEmpty, lastStatus != "-" {
            parts.append(L10n.t("最后回调：") + lastStatus)
        }
        parts.append(L10n.t("原始日志：") + "\(logBytes) " + L10n.t("字节"))
        if outcome.exit == .noTerminal {
            parts.append(L10n.t("提示：真实抹盘 Restore 可能仍在设备上继续；请以设备实际状态为准，勿立即重试。"))
        }
        return parts.joined(separator: "\n")
    }

    static func terminalStatusText(
        deviceResult: DeepRestoreDeviceResult,
        interrupted: Bool,
        hasEvidence: Bool
    ) -> String {
        let suffix = hasEvidence ? "" : "（未捕获到日志正文）"
        switch deviceResult {
        case .success:
            return interrupted
                ? L10n.t("设备已报告 Successful；诊断进程随后被停止，设备成功结果仍保留。") + suffix
                : L10n.t("设备已报告 Successful。") + suffix
        case .failure:
            return interrupted
                ? L10n.t("设备已报告 Failed；诊断进程随后被停止，设备失败结果仍保留。") + suffix
                : L10n.t("设备已报告 Failed。") + suffix
        case .unknown:
            return L10n.t("已中断，设备结果未知。") + suffix
        }
    }
}

/// 证据目录的路径安全写入：拒绝符号链接、拒绝已存在目标、目录私有。
enum DeepRestoreEvidenceIO {
    struct WriteError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func makePrivateDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw WriteError(message: "not a directory: \(url.lastPathComponent)")
            }
            return
        }
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
    }

    /// 新建目录；已存在即失败（不覆盖既有会话）。
    static func makeExclusiveDirectory(_ url: URL) throws {
        guard mkdir(url.path, 0o700) == 0 else {
            throw WriteError(message: "directory exists or cannot be created")
        }
    }

    /// 原子新建文件：`O_CREAT|O_EXCL|O_NOFOLLOW`，绝不覆盖、绝不跟随符号链接。
    @discardableResult
    static func writeNew(_ data: Data, to url: URL) throws -> URL {
        var descriptor: Int32 = -1
        repeat {
            descriptor = open(
                url.path,
                O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW,
                0o600)
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else {
            throw WriteError(message: "cannot create \(url.lastPathComponent) errno \(errno)")
        }
        defer { close(descriptor) }
        var offset = 0
        let bytes = [UInt8](data)
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
            }
            if written <= 0 {
                throw WriteError(message: "short write \(url.lastPathComponent)")
            }
            offset += written
        }
        return url
    }

    /// 把子进程写出的日志复制为权威原始证据：新建、不覆盖、不跟随符号链接、fsync。
    /// P1-3：分块流式复制 + 流式 SHA-256，禁止在主线程整文件 Data(contentsOf:)。
    static func archiveRawLog(paths: DeepRestoreEvidencePaths) -> (bytes: Int, sha256: String)? {
        if fileSize(paths.rawLog) == nil {
            var descriptor: Int32 = -1
            repeat {
                descriptor = open(
                    paths.rawLog.path,
                    O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW,
                    0o600)
            } while descriptor < 0 && errno == EINTR
            guard descriptor >= 0 else {
                // 已存在（重试/重复收尾）时直接复用既有副本，不覆盖、不重复打包。
                guard fileSize(paths.rawLog) != nil else { return nil }
                let bytes = fileSize(paths.rawLog) ?? 0
                return (bytes, sha256Hex(paths.rawLog))
            }
            guard let source = try? FileHandle(forReadingFrom: paths.helperLog) else {
                close(descriptor)
                try? FileManager.default.removeItem(at: paths.rawLog)
                return nil
            }
            defer { try? source.close() }
            var hasher = SHA256()
            var copied = 0
            while true {
                let chunk = (try? source.read(upToCount: 1 << 20)) ?? nil
                guard let chunk, !chunk.isEmpty else { break }
                guard appendAll(chunk, to: descriptor) else {
                    close(descriptor)
                    try? FileManager.default.removeItem(at: paths.rawLog)
                    return nil
                }
                hasher.update(data: chunk)
                copied += chunk.count
            }
            _ = fsync(descriptor)
            close(descriptor)
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            return (copied, digest)
        }
        guard let bytes = fileSize(paths.rawLog) else { return nil }
        return (bytes, sha256Hex(paths.rawLog))
    }

    /// 全量写入一个描述符；任何短写都失败关闭，绝留下半截证据。
    private static func appendAll(_ data: Data, to descriptor: Int32) -> Bool {
        let bytes = [UInt8](data)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
            }
            if written <= 0 {
                if errno == EINTR { continue }
                return false
            }
            offset += written
        }
        return true
    }

    static func fsyncFile(_ url: URL) {
        // 用可写描述符 fsync，避免在只读 fd 上依赖平台行为（评审 F21）。
        let descriptor = open(url.path, O_RDWR | O_NOFOLLOW)
        guard descriptor >= 0 else { return }
        _ = fsync(descriptor)
        close(descriptor)
    }

    static func fileSize(_ url: URL) -> Int? {
        var fileStat = stat()
        guard lstat(url.path, &fileStat) == 0,
              (fileStat.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Int(fileStat.st_size)
    }

    static func sha256Hex(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = (try? handle.read(upToCount: 1 << 20)) ?? nil
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 会话目录内除固定日志名以外的候选日志（子进程异常时尽力发现，不合成）。
    static func discoverAlternateRawLog(paths: DeepRestoreEvidencePaths) -> URL? {
        guard fileSize(paths.rawLog) == nil else { return nil }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: paths.sessionDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]) else { return nil }
        let candidates = entries.filter {
            $0.pathExtension.lowercased() == "log" && fileSize($0) != nil
        }
        return candidates.count == 1 ? candidates[0] : nil
    }
}


/// R11.31.20（P2-4）：`writeBrief` 的主线程 → 后台值类型快照。
///
/// 全部字段都是值类型；后台任务只读它，绝不回读 `@MainActor` 模型。
struct DeepBriefWriteSnapshot: Sendable {
    let paths: DeepRestoreEvidencePaths
    let deep: DeviceRestoreOutputResult?
    let rawText: String?
    let outcome: DeepRestoreHelperOutcome
    let deviceResult: DeepRestoreDeviceResult
    /// R11.31.20（C5）：同机型标准档脱敏基准（nil = 无基准，输出与旧版一致）。
    let baseline: GoldenBaselinePackage?
    let startedAt: Date?
    let finishedAt: Date
    let sessionFingerprint: String
    let ipswName: String
    let model: String
    let cpidText: String
    let bdidText: String
    let ecidCanonicalHexes: [String]
    let fingerprints: [String]
    let sessionSaltHex: String
}
