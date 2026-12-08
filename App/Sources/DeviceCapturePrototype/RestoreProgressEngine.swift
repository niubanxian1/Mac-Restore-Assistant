import Combine
import Foundation

/// R9B：Restore 进度阶段（只表示展示语义，不表示成功/失败证据）。
enum RestoreProgressPhase: String, Codable, Equatable, Sendable {
    case idle
    case preparing
    case unpacking
    case requestingTSS
    case transitioning
    case formatting
    case writingSystemImage
    case updatingFirmware
    case finalizing
    case completed
    case failed
    case canceled

    var isTerminal: Bool {
        switch self {
        case .completed, .failed, .canceled:
            return true
        case .idle, .preparing, .unpacking, .requestingTSS, .transitioning,
             .formatting, .writingSystemImage, .updatingFirmware, .finalizing:
            return false
        }
    }
}

/// 单个活动检查点的独立计时视图。`secondsWithoutProgress` 只统计该检查点
/// 自己的事件/进度，不共享其他并行检查点的计时。
struct RestoreProgressCheckpoint: Equatable, Sendable, Identifiable {
    let id: String
    let rawID: String
    let name: String
    let kind: String
    let referenceName: String
    let startedAtMonotonicNanoseconds: UInt64
    let lastProgressAtMonotonicNanoseconds: UInt64
    let elapsedSeconds: TimeInterval
    let secondsWithoutProgress: TimeInterval
    let isParentContainer: Bool
    let isFirmware: Bool
    let isWarningEligible: Bool
}

/// 软性琥珀色告警。它只是 UI 提示，不改变 Restore 终态。
struct RestoreProgressWarning: Equatable, Sendable {
    enum Severity: String, Codable, Equatable, Sendable {
        case softAmber
    }

    let severity: Severity
    let checkpointID: String
    let checkpointName: String
    let referenceName: String
    let secondsWithoutProgress: TimeInterval
    let message: String
}

struct RestoreProgressSnapshot: Equatable, Sendable {
    var phase: RestoreProgressPhase = .idle
    var fraction: Double?
    var subtitle = ""
    var elapsedSeconds: TimeInterval = 0
    var asrPercent: Int?
    var activeCheckpoints: [RestoreProgressCheckpoint] = []
    var warnings: [RestoreProgressWarning] = []
    var terminalOutcome: RestoreOutcome?
    var terminalText: String?
    var processExitObserved = false
    var processExitCode: Int32?

    var warning: RestoreProgressWarning? { warnings.first }

    var isIndeterminate: Bool {
        fraction == nil && terminalOutcome == nil
    }

    var percentText: String? {
        guard let fraction else { return nil }
        let percentage = fraction * 100
        if abs(percentage - percentage.rounded()) < 0.05 {
            return "\(Int(percentage.rounded()))%"
        }
        return String(format: "%.1f%%", percentage)
    }
}

/// R9B 增量日志/事件解析 + 平滑总进度引擎。
///
/// 设计约束：
/// - 只读解析，不重写原始日志；不修改 `RestoreOutputParser`，由调用方并行喂入。
/// - 百分比单调不回退；解包/TSS/DFU/格式化等过渡阶段用时间估计，
///   ASR 出现后按 ASR 真实百分比推进；终态成功仍必须来自显式日志证据，
///   进程退出（exit 0）绝不产生成功。
/// - 每个 Started 检查点独立计时，只有匹配的 Completed（同 ID，或唯一的同名）
///   才清除；并行 update_tcon / update_madea / ASR 互不串计时。
/// - 仅“叶子固件步骤”超过 30 s 无自身进度时给出软性琥珀告警；解包、ASR
///   正在上升、父容器（update_device_firmware / perform_restore_installing）
///   均豁免。
final class RestoreProgressEngine: @unchecked Sendable {
    static let defaultStallWarningSeconds: TimeInterval = 30
    static let asrBaseFraction = 0.06
    static let asrSpan = 0.93
    static let maxActiveCheckpoints = 128
    static let maxCheckpointNameLength = 256

    private struct PhaseEstimate {
        let low: Double
        let high: Double
        let expectedSeconds: TimeInterval
    }

    private struct ActiveCheckpoint {
        let key: String
        var rawID: String
        var name: String
        var kind: String
        var startedAt: UInt64
        var lastProgressAt: UInt64
    }

    private enum Activity: Equatable {
        case none
        case unpacking
        case requestingTSS
        case transitioning
        case formatting
        case writingSystemImage
        case finalizing
        case firmware(String)
    }

    private struct State {
        var hasActivity = false
        var firstActivityAt: UInt64?
        var lastActivityAt: UInt64 = 0
        var phase: RestoreProgressPhase = .idle
        var phaseStartedAt: UInt64 = 0
        var fraction: Double = 0
        var activity: Activity = .none
        var asrPercent: Int?
        var asrLastProgressAt: UInt64?
        var firmwareProgressFraction: Double?
        var firmwareProgressAt: UInt64?
        var fallbackFirmwareStartedAt: UInt64?
        var active: [String: ActiveCheckpoint] = [:]
        var activeOrder: [String] = []
        var terminalOutcome: RestoreOutcome?
        var terminalText: String?
        var processExitObserved = false
        var processExitCode: Int32?
    }

    private static let phaseEstimates: [RestoreProgressPhase: PhaseEstimate] = [
        .unpacking: PhaseEstimate(low: 0.000, high: 0.020, expectedSeconds: 20),
        .requestingTSS: PhaseEstimate(low: 0.020, high: 0.035, expectedSeconds: 30),
        .transitioning: PhaseEstimate(low: 0.035, high: 0.050, expectedSeconds: 45),
        .formatting: PhaseEstimate(low: 0.050, high: 0.060, expectedSeconds: 30),
        .updatingFirmware: PhaseEstimate(low: 0.050, high: 0.060, expectedSeconds: 90),
        .finalizing: PhaseEstimate(low: 0.990, high: 0.995, expectedSeconds: 10),
    ]

    private static let knownParentContainerNames: Set<String> = [
        "update_device_firmware",
        "perform_restore_installing",
    ]

    private let catalog: RestoreCheckpointCatalog
    private let nowProvider: @Sendable () -> UInt64
    private let warningThresholdSeconds: TimeInterval
    private let lock = NSLock()
    private var state = State()
    private var pending = Data()

    init(
        catalog: RestoreCheckpointCatalog = .bundled(),
        warningThresholdSeconds: TimeInterval = RestoreProgressEngine.defaultStallWarningSeconds,
        now: @escaping @Sendable () -> UInt64 = {
            DispatchTime.now().uptimeNanoseconds
        }
    ) {
        self.catalog = catalog
        self.warningThresholdSeconds = max(0, warningThresholdSeconds)
        self.nowProvider = now
    }

    // MARK: - Public API

    @discardableResult
    func ingest(_ line: String) -> RestoreProgressSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let now = nowProvider()
        consume(line, now: now)
        state.fraction = max(state.fraction, computedFraction(now: now) ?? state.fraction)
        return makeSnapshot(now: now)
    }

    @discardableResult
    func ingest(_ data: Data) -> RestoreProgressSnapshot {
        lock.lock()
        defer { lock.unlock() }
        pending.append(data)
        while let boundary = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let line = pending[..<boundary]
            pending = pending[pending.index(after: boundary)...]
            if !line.isEmpty {
                consume(String(decoding: line, as: UTF8.self), now: nowProvider())
            }
        }
        if pending.count > 1_048_576 {
            let line = pending
            pending.removeAll(keepingCapacity: true)
            consume(String(decoding: line, as: UTF8.self), now: nowProvider())
        }
        let now = nowProvider()
        state.fraction = max(state.fraction, computedFraction(now: now) ?? state.fraction)
        return makeSnapshot(now: now)
    }

    /// 供顶层 UI 定时器调用：只推进时间估计/计时展示，不产生成功。
    func refresh() -> RestoreProgressSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let now = nowProvider()
        state.fraction = max(state.fraction, computedFraction(now: now) ?? state.fraction)
        return makeSnapshot(now: now)
    }

    var snapshot: RestoreProgressSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return makeSnapshot(now: nowProvider())
    }

    /// 记录进程退出事实。exit 0 绝不产生成功；非零也不单独猜测终态，
    /// 终态必须来自显式日志证据（或上层既有 RestoreOutputParser 证据链）。
    @discardableResult
    func recordProcessExit(exitCode: Int32) -> RestoreProgressSnapshot {
        lock.lock()
        defer { lock.unlock() }
        state.processExitObserved = true
        state.processExitCode = exitCode
        return makeSnapshot(now: nowProvider())
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        state = State()
        pending.removeAll(keepingCapacity: true)
    }

    // MARK: - Line handling

    private func consume(_ rawLine: String, now: UInt64) {
        let content = Self.normalizedContent(rawLine)
        guard !content.isEmpty else { return }
        let lower = content.lowercased()

        markActivity(now: now)

        if applyTerminalMarker(content, lower: lower, now: now) {
            return
        }
        if handleCheckpointLine(content, lower: lower, now: now) {
            return
        }
        if let percent = Self.asrPercent(in: content) {
            handleASR(percent: percent, now: now)
            return
        }
        if handleUnpack(lower: lower, now: now) {
            return
        }
        if handleTSS(lower: lower, now: now) {
            return
        }
        if handleDFUPhase(content, lower: lower, now: now) {
            return
        }
        if handleInitOrFormat(content, now: now) {
            return
        }
        if handleOperationProgress(content, now: now) {
            return
        }
        if handleCallbackProgress(content, lower: lower, now: now) {
            return
        }
        // 兜底：任何提到活动检查点 ID / 名称的行都算该检查点自身活动。
        touchCheckpointsMentioned(in: lower, now: now)
    }

    private func markActivity(now: UInt64) {
        if state.firstActivityAt == nil {
            state.firstActivityAt = now
            state.hasActivity = true
            state.phaseStartedAt = now
            if state.phase == .idle {
                state.phase = .preparing
            }
        }
        state.lastActivityAt = now
    }

    private func enterPhase(
        _ phase: RestoreProgressPhase,
        activity: Activity,
        now: UInt64
    ) {
        if state.phase != phase {
            state.phase = phase
            state.phaseStartedAt = now
        }
        state.activity = activity
    }

    // MARK: Terminal outcomes (explicit evidence only)

    private static let successPatterns: [NSRegularExpression] = [
        #"\brestore succeeded\b"#,
        #"\brestore was successful\b"#,
        #"\brestore complete(?:d)?\b"#,
        #"state machine dump,?\s*status\s*:\s*success"#,
        #"operation\s+"?restore"?\s+succeeded"#,
        #"finished restoreos restore phase\s*:\s*success(?:ful)?"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private static let failurePatterns: [NSRegularExpression] = [
        #"finished restoreos restore phase\s*:\s*fail(?:ed|ure)?"#,
        #"finished dfu restore phase\s*:\s*fail(?:ed|ure)?"#,
        #"\brestore failed\b"#,
        #"state machine dump,?\s*status\s*:\s*fail(?:ed|ure)?"#,
        #"operation\s+"?restore"?\s+failed"#,
        #"failed to restore\b"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private static let cancelPatterns: [NSRegularExpression] = [
        #"\brestore (?:was )?cancel(?:l)?ed\b"#,
        #"operation (?:was )?cancel(?:l)?ed"#,
        #"user cancel(?:l)?ed"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private static let restoreOutcomePattern = try! NSRegularExpression(
        pattern: #"restore-outcome\s*[:=]\s*"?([A-Za-z_]+)"?"#,
        options: [.caseInsensitive])

    private func applyTerminalMarker(
        _ content: String,
        lower: String,
        now: UInt64
    ) -> Bool {
        if Self.matchesAny(Self.successPatterns, in: content) {
            finalizeTerminal(.success, text: content, now: now)
            return true
        }
        if Self.matchesAny(Self.failurePatterns, in: content) {
            finalizeTerminal(.failure, text: content, now: now)
            return true
        }
        if Self.matchesAny(Self.cancelPatterns, in: content) {
            finalizeTerminal(.canceled, text: content, now: now)
            return true
        }
        if lower.contains("restore-outcome"),
           let captures = Self.captures(Self.restoreOutcomePattern, in: content),
           let raw = captures[1]?.lowercased() {
            if raw.hasPrefix("success") || raw.hasPrefix("succeed") {
                finalizeTerminal(.success, text: content, now: now)
                return true
            }
            if raw.hasPrefix("fail") {
                finalizeTerminal(.failure, text: content, now: now)
                return true
            }
            if raw.hasPrefix("cancel") {
                finalizeTerminal(.canceled, text: content, now: now)
                return true
            }
        }
        return false
    }

    private func finalizeTerminal(
        _ outcome: RestoreOutcome,
        text: String,
        now: UInt64
    ) {
        guard state.terminalOutcome == nil else { return }
        let current = computedFraction(now: now) ?? state.fraction
        state.fraction = min(max(state.fraction, current), 0.99)
        state.terminalOutcome = outcome
        let bounded = String(text.prefix(400))
        state.terminalText = bounded
        state.activity = .none
        state.active.removeAll()
        state.activeOrder.removeAll()
        switch outcome {
        case .success:
            state.fraction = 1.0
            state.phase = .completed
        case .failure:
            state.phase = .failed
        case .canceled:
            state.phase = .canceled
        case .unknown:
            break
        }
    }

    // MARK: Checkpoints

    private static let checkpointEventPattern = try! NSRegularExpression(
        pattern: #"checkpoint\s+(begin|end|failure)\s*:[^\[]*\[\s*(0x[0-9A-Fa-f]+)\s*\]\s*([A-Za-z0-9_]+)"#,
        options: [.caseInsensitive])

    private static let checkpointKindPattern = try! NSRegularExpression(
        pattern: #"([A-Za-z_]+)\s*:\s*$"#)

    private static let startedCheckpointPattern = try! NSRegularExpression(
        pattern: #"started\s+checkpoint(?:\s+id\s*:)?\s*(0x[0-9A-Fa-f]+)(?:\s*\(([^)]+)\))?"#,
        options: [.caseInsensitive])

    private static let completedCheckpointPattern = try! NSRegularExpression(
        pattern: #"completed\s+checkpoint(?:\s+id\s*:)?\s*(0x[0-9A-Fa-f]+)(?:\s*\(([^)]+)\))?"#,
        options: [.caseInsensitive])

    private static let checkpointCompletedPattern = try! NSRegularExpression(
        pattern: #"checkpoint\s+(0x[0-9A-Fa-f]+)\s*\(([^)]+)\)\s+(?:completed|complete|end(?:ed)?)"#,
        options: [.caseInsensitive])

    private static let checkpointFailedPattern = try! NSRegularExpression(
        pattern: #"checkpoint\s+(0x[0-9A-Fa-f]+)\s*\(([^)]+)\)\s+failed"#,
        options: [.caseInsensitive])

    private static let checkpointProgressPattern = try! NSRegularExpression(
        pattern: #"checkpoint\s+progress\s*:[^\[]*\[\s*(0x[0-9A-Fa-f]+)\s*\]\s*([A-Za-z0-9_]+)(?:[^\d]*(\d{1,3})\s*%)?"#,
        options: [.caseInsensitive])

    private func handleCheckpointLine(
        _ content: String,
        lower: String,
        now: UInt64
    ) -> Bool {
        if let captures = Self.captures(Self.checkpointEventPattern, in: content) {
            let action = captures[1]?.lowercased() ?? ""
            let rawID = captures[2] ?? ""
            let name = captures[3] ?? ""
            let kind = Self.checkpointKind(from: content)
            switch action {
            case "begin":
                startCheckpoint(rawID: rawID, name: name, kind: kind, now: now)
            case "end":
                completeCheckpoint(rawID: rawID, name: name, now: now)
            case "failure":
                completeCheckpoint(rawID: rawID, name: name, now: now)
                if isParentContainer(rawID: rawID, name: name) {
                    finalizeTerminal(.failure, text: content, now: now)
                }
            default:
                break
            }
            return true
        }
        if let captures = Self.captures(Self.startedCheckpointPattern, in: content) {
            startCheckpoint(
                rawID: captures[1] ?? "",
                name: captures[2] ?? "",
                kind: "",
                now: now)
            return true
        }
        if let captures = Self.captures(Self.completedCheckpointPattern, in: content) {
            completeCheckpoint(
                rawID: captures[1] ?? "",
                name: captures[2] ?? "",
                now: now)
            return true
        }
        if let captures = Self.captures(Self.checkpointCompletedPattern, in: content) {
            completeCheckpoint(
                rawID: captures[1] ?? "",
                name: captures[2] ?? "",
                now: now)
            return true
        }
        if let captures = Self.captures(Self.checkpointFailedPattern, in: content) {
            completeCheckpoint(
                rawID: captures[1] ?? "",
                name: captures[2] ?? "",
                now: now)
            return true
        }
        if lower.contains("checkpoint progress") {
            if let captures = Self.captures(Self.checkpointProgressPattern, in: content) {
                let rawID = captures[1] ?? ""
                let name = captures[2] ?? ""
                touchCheckpoint(rawID: rawID, name: name, now: now)
                if let rawPercent = captures[3], let value = Int(rawPercent) {
                    applyFirmwareProgress(
                        fraction: min(1, max(0, Double(value) / 100)),
                        fallbackStartedAt: now,
                        now: now)
                }
            } else if lower.contains("start") || lower.contains("end") {
                touchActiveFirmware(now: now, promoteActivity: false)
            } else {
                touchActiveFirmware(now: now, promoteActivity: true)
            }
            return true
        }
        return false
    }

    private static func cappedCheckpointName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxCheckpointNameLength else { return trimmed }
        return String(trimmed.prefix(maxCheckpointNameLength))
    }

    private func startCheckpoint(
        rawID: String,
        name: String,
        kind: String,
        now: UInt64
    ) {
        let normalizedID = RestoreCheckpointCatalog.normalizedID(rawID)
        let trimmedName = Self.cappedCheckpointName(name)
        guard !normalizedID.isEmpty || !trimmedName.isEmpty else { return }
        let key: String
        if !normalizedID.isEmpty {
            key = "id:" + normalizedID
        } else {
            key = "name:" + trimmedName.lowercased()
        }
        if state.active[key] == nil {
            while state.active.count >= Self.maxActiveCheckpoints,
                  let oldest = state.activeOrder.first {
                state.active.removeValue(forKey: oldest)
                state.activeOrder.removeFirst()
            }
            state.activeOrder.append(key)
        }
        // 每个 Started 都重新拥有自己的单调计时起点。
        state.active[key] = ActiveCheckpoint(
            key: key,
            rawID: normalizedID,
            name: trimmedName,
            kind: kind.uppercased(),
            startedAt: now,
            lastProgressAt: now)
        state.activity = .firmware(key)
        if state.phase != .updatingFirmware {
            state.phase = .updatingFirmware
            state.phaseStartedAt = now
        }
    }

    private func completeCheckpoint(
        rawID: String,
        name: String,
        now: UInt64
    ) {
        guard let key = resolveCheckpointKey(rawID: rawID, name: name) else {
            return
        }
        state.active.removeValue(forKey: key)
        state.activeOrder.removeAll { $0 == key }
        if state.activity == .firmware(key) {
            if let latest = latestActiveFirmwareKey() {
                state.activity = .firmware(latest)
            } else if state.asrPercent != nil {
                state.activity = state.asrPercent == 100 ? .finalizing : .writingSystemImage
            } else {
                state.activity = .none
            }
        }
    }

    private func resolveCheckpointKey(rawID: String, name: String) -> String? {
        let normalizedID = RestoreCheckpointCatalog.normalizedID(rawID)
        if !normalizedID.isEmpty {
            let idKey = "id:" + normalizedID
            if state.active[idKey] != nil { return idKey }
        }
        let trimmedName = Self.cappedCheckpointName(name)
        guard !trimmedName.isEmpty else { return nil }
        let matches = state.activeOrder.filter { key in
            state.active[key]?.name.caseInsensitiveCompare(trimmedName) == .orderedSame
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private func latestActiveFirmwareKey() -> String? {
        state.activeOrder.reversed().first { key in
            guard let checkpoint = state.active[key] else { return false }
            return isFirmware(checkpoint)
        }
    }

    private func isFirmware(_ checkpoint: ActiveCheckpoint) -> Bool {
        if checkpoint.kind == "FIRMWARE" { return true }
        if isParentContainer(rawID: checkpoint.rawID, name: checkpoint.name) {
            return false
        }
        if catalog.isFirmware(id: checkpoint.rawID, name: checkpoint.name) {
            return true
        }
        return checkpoint.name.lowercased().hasPrefix("update_")
    }

    private func isParentContainer(rawID: String, name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.knownParentContainerNames.contains(trimmed.lowercased()) {
            return true
        }
        if catalog.isParentContainer(id: rawID, name: trimmed) {
            return true
        }
        return false
    }

    private func touchCheckpoint(rawID: String, name: String, now: UInt64) {
        let normalizedID = RestoreCheckpointCatalog.normalizedID(rawID)
        if !normalizedID.isEmpty {
            let key = "id:" + normalizedID
            if var checkpoint = state.active[key] {
                checkpoint.lastProgressAt = now
                state.active[key] = checkpoint
                state.activity = .firmware(key)
                return
            }
        }
        let trimmed = Self.cappedCheckpointName(name).lowercased()
        guard !trimmed.isEmpty else { return }
        for key in state.activeOrder {
            guard var checkpoint = state.active[key],
                  checkpoint.name.lowercased() == trimmed else { continue }
            checkpoint.lastProgressAt = now
            state.active[key] = checkpoint
            state.activity = .firmware(key)
        }
    }

    private func touchCheckpointsMentioned(in lowerContent: String, now: UInt64) {
        for key in state.activeOrder {
            guard var checkpoint = state.active[key] else { continue }
            let nameMatch = !checkpoint.name.isEmpty
                && lowerContent.contains(checkpoint.name.lowercased())
            let idMatch = !checkpoint.rawID.isEmpty
                && lowerContent.contains(checkpoint.rawID.lowercased())
            guard nameMatch || idMatch else { continue }
            checkpoint.lastProgressAt = now
            state.active[key] = checkpoint
            if state.activity != .firmware(key) {
                state.activity = .firmware(key)
            }
        }
    }

    private func touchActiveFirmware(now: UInt64, promoteActivity: Bool) {
        for key in state.activeOrder {
            guard var checkpoint = state.active[key],
                  isFirmware(checkpoint) else { continue }
            checkpoint.lastProgressAt = now
            state.active[key] = checkpoint
            if promoteActivity {
                state.activity = .firmware(key)
            }
        }
    }

    // MARK: ASR / unpack / transitions / firmware progress

    private static let asrPattern = try! NSRegularExpression(
        pattern: #"ASR\s+RESTORE\s+PROGRESS\s*:?\s*(-?\d{1,3})\s*%?"#,
        options: [.caseInsensitive])

    private static let dfuPhasePattern = try! NSRegularExpression(
        pattern: #"finished\s+dfu\s+restore\s+phase\s*:\s*(successful|success|failed|failure)"#,
        options: [.caseInsensitive])

    private static let initFormatPattern = try! NSRegularExpression(
        pattern: #"(?:^|\s)(?:init|initialize|initializing|format|formatting|formatted)\b"#,
        options: [.caseInsensitive])

    private static let operationProgressPattern = try! NSRegularExpression(
        pattern: #"operation\s+(\d+)\s+progress\s+(-?\d+(?:\.\d+)?%?)"#,
        options: [.caseInsensitive])

    private static let callbackProgressPattern = try! NSRegularExpression(
        pattern: #"(?:callback\s+progress|progress\s+callback)\s*[:=]?\s*(-?\d+(?:\.\d+)?%?)"#,
        options: [.caseInsensitive])

    private static func asrPercent(in content: String) -> Int? {
        guard let captures = captures(asrPattern, in: content),
              let raw = captures[1],
              let value = Int(raw),
              (0...100).contains(value) else {
            return nil
        }
        return value
    }

    private func handleASR(percent: Int, now: UInt64) {
        state.asrPercent = max(state.asrPercent ?? percent, percent)
        state.asrLastProgressAt = now
        if percent >= 100 {
            if state.phase != .finalizing {
                state.phase = .finalizing
                state.phaseStartedAt = now
            }
            state.activity = .finalizing
        } else {
            if state.phase != .writingSystemImage {
                state.phase = .writingSystemImage
                state.phaseStartedAt = now
            }
            state.activity = .writingSystemImage
        }
    }

    private func handleUnpack(lower: String, now: UInt64) -> Bool {
        guard lower.contains("attempting to unpack")
                || lower.contains("unpacking")
                || lower.contains("unpack it") else {
            return false
        }
        enterPhase(.unpacking, activity: .unpacking, now: now)
        return true
    }

    private func handleTSS(lower: String, now: UInt64) -> Bool {
        guard lower.contains("tss_submit_job_with_retry")
                || lower.contains("tss submit job with retry") else {
            return false
        }
        enterPhase(.requestingTSS, activity: .requestingTSS, now: now)
        return true
    }

    private func handleDFUPhase(
        _ content: String,
        lower: String,
        now: UInt64
    ) -> Bool {
        guard lower.contains("finished dfu restore phase"),
              let captures = Self.captures(Self.dfuPhasePattern, in: content),
              let status = captures[1]?.lowercased() else {
            return lower.contains("finished dfu restore phase")
        }
        if status.hasPrefix("success") {
            enterPhase(.transitioning, activity: .transitioning, now: now)
        }
        // 失败在终态检测阶段已处理；这里只消耗该行。
        return true
    }

    private func handleInitOrFormat(_ content: String, now: UInt64) -> Bool {
        guard Self.initFormatPattern.firstMatch(
                in: content,
                range: NSRange(location: 0, length: (content as NSString).length)) != nil else {
            return false
        }
        enterPhase(.formatting, activity: .formatting, now: now)
        return true
    }

    private func handleOperationProgress(_ content: String, now: UInt64) -> Bool {
        guard let captures = Self.captures(Self.operationProgressPattern, in: content),
              let operation = captures[1].flatMap(Int.init) else {
            return false
        }
        guard operation == 78 else { return true }
        let fraction = Self.progressFraction(captures[2] ?? "")
        applyFirmwareProgress(fraction: fraction, fallbackStartedAt: now, now: now)
        return true
    }

    private func handleCallbackProgress(
        _ content: String,
        lower: String,
        now: UInt64
    ) -> Bool {
        guard lower.contains("callback progress")
                || lower.contains("progress callback") else {
            return false
        }
        var fraction: Double?
        if let captures = Self.captures(Self.callbackProgressPattern, in: content) {
            fraction = Self.progressFraction(captures[1] ?? "")
        }
        applyFirmwareProgress(fraction: fraction, fallbackStartedAt: now, now: now)
        return true
    }

    private func applyFirmwareProgress(
        fraction: Double?,
        fallbackStartedAt: UInt64,
        now: UInt64
    ) {
        if let fraction {
            state.firmwareProgressFraction = min(1, max(0, fraction))
        }
        state.firmwareProgressAt = now
        if state.fallbackFirmwareStartedAt == nil {
            state.fallbackFirmwareStartedAt = fallbackStartedAt
        }
        let firmwareKeys = state.activeOrder.filter { key in
            guard let checkpoint = state.active[key] else { return false }
            return isFirmware(checkpoint)
        }
        for key in firmwareKeys {
            guard var checkpoint = state.active[key] else { continue }
            checkpoint.lastProgressAt = now
            state.active[key] = checkpoint
        }
        if let key = firmwareKeys.last {
            state.activity = .firmware(key)
        } else {
            state.activity = .firmware("")
        }
        if state.asrPercent == nil || (state.asrPercent ?? 0) >= 100 {
            if state.phase != .updatingFirmware {
                state.phase = .updatingFirmware
                state.phaseStartedAt = now
            }
        }
    }

    // MARK: - Snapshot composition

    private func makeSnapshot(now: UInt64) -> RestoreProgressSnapshot {
        let checkpoints = makeCheckpointSnapshots(now: now)
        let warnings = makeWarnings(now: now, checkpoints: checkpoints)
        return RestoreProgressSnapshot(
            phase: state.phase,
            fraction: computedFraction(now: now),
            subtitle: makeSubtitle(now: now),
            elapsedSeconds: elapsedSeconds(now: now),
            asrPercent: state.asrPercent,
            activeCheckpoints: checkpoints,
            warnings: warnings,
            terminalOutcome: state.terminalOutcome,
            terminalText: state.terminalText,
            processExitObserved: state.processExitObserved,
            processExitCode: state.processExitCode)
    }

    private func makeCheckpointSnapshots(now: UInt64) -> [RestoreProgressCheckpoint] {
        state.activeOrder.compactMap { key -> RestoreProgressCheckpoint? in
            guard let checkpoint = state.active[key] else { return nil }
            let parent = isParentContainer(
                rawID: checkpoint.rawID,
                name: checkpoint.name)
            let firmware = isFirmware(checkpoint)
            let reference = catalog.referenceName(
                id: checkpoint.rawID,
                name: checkpoint.name)
            return RestoreProgressCheckpoint(
                id: checkpoint.key,
                rawID: checkpoint.rawID,
                name: checkpoint.name,
                kind: checkpoint.kind,
                referenceName: reference,
                startedAtMonotonicNanoseconds: checkpoint.startedAt,
                lastProgressAtMonotonicNanoseconds: checkpoint.lastProgressAt,
                elapsedSeconds: Self.seconds(from: checkpoint.startedAt, to: now),
                secondsWithoutProgress: Self.seconds(
                    from: checkpoint.lastProgressAt,
                    to: now),
                isParentContainer: parent,
                isFirmware: firmware,
                isWarningEligible: firmware && !parent)
        }
    }

    private func makeWarnings(
        now: UInt64,
        checkpoints: [RestoreProgressCheckpoint]
    ) -> [RestoreProgressWarning] {
        guard state.terminalOutcome == nil else { return [] }
        // 解包阶段与 ASR 百分比正在上升时不告警（否则会误报）。
        if state.phase == .unpacking { return [] }
        if isASRRising(now: now) { return [] }
        var warnings: [RestoreProgressWarning] = []
        for checkpoint in checkpoints where checkpoint.isWarningEligible {
            guard checkpoint.secondsWithoutProgress > warningThresholdSeconds else {
                continue
            }
            let seconds = Int(checkpoint.secondsWithoutProgress.rounded(.down))
            let idPart = checkpoint.rawID.isEmpty ? "" : " \(checkpoint.rawID)"
            warnings.append(RestoreProgressWarning(
                severity: .softAmber,
                checkpointID: checkpoint.id,
                checkpointName: checkpoint.name,
                referenceName: checkpoint.referenceName,
                secondsWithoutProgress: checkpoint.secondsWithoutProgress,
                message: "checkpoint\(idPart) \(checkpoint.name) has not reported progress for \(seconds)s"))
        }
        return warnings
    }

    private func isASRRising(now: UInt64) -> Bool {
        guard let percent = state.asrPercent,
              percent < 100,
              let last = state.asrLastProgressAt else {
            return false
        }
        return Self.seconds(from: last, to: now) <= warningThresholdSeconds
    }

    private func computedFraction(now: UInt64) -> Double? {
        guard state.hasActivity else { return nil }
        if state.terminalOutcome == .success { return 1.0 }
        if state.terminalOutcome != nil {
            return min(max(state.fraction, 0), 0.99)
        }
        var candidate = state.fraction
        if let percent = state.asrPercent {
            candidate = max(
                candidate,
                Self.asrBaseFraction + Self.asrSpan * Double(percent) / 100)
        } else if let estimate = Self.phaseEstimates[state.phase] {
            let elapsed = Self.seconds(from: state.phaseStartedAt, to: now)
            let timeProgress = min(1, elapsed / estimate.expectedSeconds)
            candidate = max(
                candidate,
                estimate.low + (estimate.high - estimate.low) * timeProgress)
            if let firmware = state.firmwareProgressFraction {
                candidate = max(
                    candidate,
                    estimate.low + (estimate.high - estimate.low) * firmware)
            }
        }
        if state.phase == .finalizing {
            candidate = max(candidate, 0.99)
        }
        return min(max(candidate, state.fraction), 0.99)
    }

    private func makeSubtitle(now: UInt64) -> String {
        if let outcome = state.terminalOutcome {
            switch outcome {
            case .success: return "restore completed"
            case .failure: return "restore failed"
            case .canceled: return "restore canceled"
            case .unknown: return "restore outcome unknown"
            }
        }
        switch state.activity {
        case .writingSystemImage:
            if state.asrPercent == 100 { return "finalizing restore" }
            let percent = state.asrPercent ?? 0
            return "writing system image (ASR \(percent)%)"
        case .firmware(let key):
            if let checkpoint = state.active[key] {
                let elapsed = Self.seconds(from: checkpoint.startedAt, to: now)
                let idPart = checkpoint.rawID.isEmpty ? "" : " \(checkpoint.rawID)"
                return "updating firmware\(idPart) (\(checkpoint.name)) · elapsed \(Self.formattedDuration(elapsed))"
            }
            let startedAt = state.fallbackFirmwareStartedAt ?? now
            let elapsed = Self.seconds(from: startedAt, to: now)
            let progress = state.firmwareProgressFraction.map {
                " (callback Progress \(Int(($0 * 100).rounded()))%)"
            } ?? ""
            return "updating firmware\(progress) · elapsed \(Self.formattedDuration(elapsed))"
        case .unpacking:
            return "unpacking restore image"
        case .requestingTSS:
            return "requesting TSS authorization"
        case .transitioning:
            return "restore phase transition"
        case .formatting:
            return "initializing and formatting storage"
        case .finalizing:
            return "finalizing restore"
        case .none:
            return "preparing restore"
        }
    }

    private func elapsedSeconds(now: UInt64) -> TimeInterval {
        guard let start = state.firstActivityAt else { return 0 }
        return Self.seconds(from: start, to: now)
    }

    // MARK: - Static helpers

    private static let logPrefixPattern = try! NSRegularExpression(
        pattern: #"^\s*(?:\[[^\]]*\]\s*(?:\{\d+>\d+\})?\s*|\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:[+-]\d{4})?\s+)"#)

    private static let eventMessagePattern = try! NSRegularExpression(
        pattern: #""eventMessage"\s*:\s*"((?:[^"\\]|\\.)*)""#)

    /// 归一化一行：处理 JSON 事件行、`[00:42:05.0000-GMT]{5>7}` 前缀与
    /// ISO 时间戳前缀；保留业务正文供正则匹配。
    static func normalizedContent(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("{"), let data = text.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let message = object["eventMessage"] as? String {
                text = message
            } else if let message = object["message"] as? String {
                text = message
            }
        } else if let captures = captures(eventMessagePattern, in: text),
                  let rawMessage = captures[1] {
            text = rawMessage
                .replacingOccurrences(of: "\\n", with: " ")
                .replacingOccurrences(of: "\\\"", with: "\"")
        }
        for _ in 0..<2 {
            let range = NSRange(location: 0, length: (text as NSString).length)
            guard let match = logPrefixPattern.firstMatch(in: text, range: range),
                  match.range.location == 0,
                  match.range.length > 0 else {
                break
            }
            if let swiftRange = Range(match.range, in: text) {
                text = String(text[swiftRange.upperBound...])
            } else {
                break
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func matchesAny(
        _ patterns: [NSRegularExpression],
        in text: String
    ) -> Bool {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        return patterns.contains { $0.firstMatch(in: text, range: range) != nil }
    }

    private static func captures(
        _ regex: NSRegularExpression,
        in text: String
    ) -> [String?]? {
        let ns = text as NSString
        guard let match = regex.firstMatch(
                in: text,
                range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        return (0..<match.numberOfRanges).map { index in
            let range = match.range(at: index)
            guard range.location != NSNotFound,
                  let swiftRange = Range(range, in: text) else {
                return nil
            }
            return String(text[swiftRange])
        }
    }

    private static func checkpointKind(from content: String) -> String {
        guard let colon = content.firstIndex(of: ":"),
              let bracket = content.firstIndex(of: "["),
              colon < bracket else {
            return ""
        }
        let tail = String(content[content.index(after: colon)..<bracket])
        guard let captures = captures(checkpointKindPattern, in: tail),
              let kind = captures[1] else {
            return ""
        }
        return kind.uppercased()
    }

    static func progressFraction(_ raw: String) -> Double? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var isPercent = false
        if text.hasSuffix("%") {
            isPercent = true
            text.removeLast()
        }
        guard let value = Double(text), value >= 0 else { return nil }
        if isPercent { return min(1, value / 100) }
        if value <= 1 { return value }
        if value <= 100 { return value / 100 }
        return nil
    }

    static func formattedDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        if total < 60 { return "\(total)s" }
        let minutes = total / 60
        let remainder = total % 60
        if minutes < 60 {
            return String(format: "%dm %02ds", minutes, remainder)
        }
        let hours = minutes / 60
        return String(format: "%dh %02dm", hours, minutes % 60)
    }

    static func seconds(from start: UInt64, to end: UInt64) -> TimeInterval {
        guard end >= start else { return 0 }
        return TimeInterval(end - start) / 1_000_000_000
    }
}

/// 顶层 UI 可直接持有的长生命周期观察对象；只转发引擎快照，不新增终态语义。
@MainActor
final class RestoreProgressStore: ObservableObject {
    @Published private(set) var snapshot: RestoreProgressSnapshot
    let engine: RestoreProgressEngine

    init(engine: RestoreProgressEngine) {
        self.engine = engine
        self.snapshot = engine.snapshot
    }

    convenience init(
        catalog: RestoreCheckpointCatalog = .bundled(),
        now: @escaping @Sendable () -> UInt64 = {
            DispatchTime.now().uptimeNanoseconds
        }
    ) {
        self.init(engine: RestoreProgressEngine(catalog: catalog, now: now))
    }

    @discardableResult
    func ingest(_ line: String) -> RestoreProgressSnapshot {
        snapshot = engine.ingest(line)
        return snapshot
    }

    @discardableResult
    func ingest(_ data: Data) -> RestoreProgressSnapshot {
        snapshot = engine.ingest(data)
        return snapshot
    }

    @discardableResult
    func refresh() -> RestoreProgressSnapshot {
        snapshot = engine.refresh()
        return snapshot
    }

    @discardableResult
    func recordProcessExit(exitCode: Int32) -> RestoreProgressSnapshot {
        snapshot = engine.recordProcessExit(exitCode: exitCode)
        return snapshot
    }

    func reset() {
        engine.reset()
        snapshot = engine.snapshot
    }
}
