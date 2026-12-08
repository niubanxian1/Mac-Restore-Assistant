import Foundation

// MARK: - R11 Restore 进度策略
//
// 只做「展示层百分比」的确定性策略，不产生成功证据：
// - 模式权重：M 系列 Restore 10 / 80 / 10；Revive(T2) 20 / 65 / 15（准备/执行/收尾）。
// - 预热引擎已就绪时从准备阶段就直接开始累计；否则等待首个真实阶段。
// - 整体进度单调不回退；非权威成功前最多显示 99%。
// - 失败/取消冻结在最后进度；只有「权威成功」才允许 100%。
// - ASR ETA 只在 ASR ≥5% 且连续 5 s 之后才发布。
// - 叶子步骤 >30 s 无自身进展 → 软性琥珀提示；全程静默 15–20 s → 心跳说明。
// - 记录可导航的锚点（准备/执行/ASR/叶活动/收尾/终态）。

enum RestoreProgressMode: String, Codable, Equatable, CaseIterable, Sendable {
    case mRestore
    case reviveOrT2

    var title: String {
        switch self {
        case .mRestore: return "M 系列 Restore"
        case .reviveOrT2: return "Revive / T2"
        }
    }
}

struct RestoreProgressWeights: Equatable, Sendable {
    let preparation: Double
    let execution: Double
    let finalization: Double

    var total: Double { preparation + execution + finalization }

    static let mRestore = RestoreProgressWeights(
        preparation: 0.10,
        execution: 0.80,
        finalization: 0.10)
    static let reviveOrT2 = RestoreProgressWeights(
        preparation: 0.20,
        execution: 0.65,
        finalization: 0.15)

    static func weights(for mode: RestoreProgressMode) -> RestoreProgressWeights {
        switch mode {
        case .mRestore: return .mRestore
        case .reviveOrT2: return .reviveOrT2
        }
    }

    func weight(for stage: RestoreProgressStage) -> Double {
        switch stage {
        case .preparation: return preparation
        case .execution: return execution
        case .finalization: return finalization
        }
    }
}

enum RestoreProgressStage: String, Codable, Equatable, CaseIterable, Sendable {
    case preparation
    case execution
    case finalization

    var title: String {
        switch self {
        case .preparation: return "准备"
        case .execution: return "恢复"
        case .finalization: return "收尾"
        }
    }

    var order: Int {
        switch self {
        case .preparation: return 0
        case .execution: return 1
        case .finalization: return 2
        }
    }
}

enum RestoreProgressTerminal: String, Codable, Equatable, Sendable {
    case success
    case failure
    case cancelled
}

enum RestoreProgressNoticeSeverity: String, Codable, Equatable, Sendable {
    case info
    case amber
}

struct RestoreProgressNotice: Equatable, Sendable, Identifiable {
    enum Kind: String, Equatable, Sendable {
        case silentHeartbeat
        case leafStallAmber
    }

    let kind: Kind
    let severity: RestoreProgressNoticeSeverity
    let text: String
    let seconds: TimeInterval

    var id: String { kind.rawValue }
}

struct RestoreProgressAnchor: Equatable, Sendable, Identifiable {
    enum Kind: String, Codable, Equatable, Sendable {
        case preparation
        case execution
        case asr
        case leafActivity
        case finalization
        case terminal
    }

    let kind: Kind
    let stage: RestoreProgressStage
    let label: String
    let recordedAt: Date

    var id: String { "\(kind.rawValue)@\(recordedAt.timeIntervalSince1970)" }
}

/// 纯值类型进度策略。所有入口都要求显式 `Date`，便于测试完全确定。
struct RestoreProgressPolicy: Equatable, Sendable {
    /// 非权威成功前的显示上限。
    static let displayCapUntilAuthoritativeSuccess = 0.99
    static let asrETAMinimumPercent = 5
    static let asrETADebounceSeconds: TimeInterval = 5
    static let leafStallAmberSeconds: TimeInterval = 30
    static let silentHeartbeatSeconds: TimeInterval = 15
    static let silentHeartbeatEscalationSeconds: TimeInterval = 20

    let mode: RestoreProgressMode
    let weights: RestoreProgressWeights
    let prewarmEnabled: Bool

    private(set) var stage: RestoreProgressStage = .preparation
    private(set) var stageFraction: Double?
    private(set) var overallFraction: Double?
    private(set) var terminal: RestoreProgressTerminal?
    private(set) var isAuthoritativeSuccess = false
    private(set) var terminalAt: Date?
    private(set) var startedAt: Date?
    private(set) var lastProgressAt: Date?
    private(set) var leafLastActivityAt: Date?
    private(set) var asrPercent: Int?
    private(set) var asrStartedAt: Date?
    private(set) var asrLastSampleAt: Date?
    private(set) var anchors: [RestoreProgressAnchor] = []

    init(
        mode: RestoreProgressMode,
        prewarmEnabled: Bool = false
    ) {
        self.mode = mode
        self.weights = RestoreProgressWeights.weights(for: mode)
        self.prewarmEnabled = prewarmEnabled
    }

    /// 预热已就绪时，准备阶段从 0% 立即开始累计；否则等待真实阶段输出。
    var startsAtPreparation: Bool { prewarmEnabled }

    var isFrozen: Bool { terminal != nil }

    var isTerminalSuccess: Bool { terminal == .success }

    /// 显示百分比：权威成功前永远不超过 99%；失败/取消冻结在最后值。
    var displayPercent: Int? {
        guard let overallFraction else { return nil }
        if isAuthoritativeSuccess { return 100 }
        let capped = min(
            Self.displayCapUntilAuthoritativeSuccess,
            max(0, overallFraction))
        return min(99, Int((capped * 100).rounded(.down)))
    }

    var displayFraction: Double? {
        guard let percent = displayPercent else { return nil }
        return Double(percent) / 100
    }

    mutating func start(now: Date) {
        guard startedAt == nil else { return }
        startedAt = now
        lastProgressAt = now
        stage = .preparation
        if prewarmEnabled {
            stageFraction = 0
            overallFraction = 0
        }
        recordAnchor(.preparation, at: now)
    }

    /// 喂入解析到的阶段进度。返回是否被接受（冻结后一律忽略）。
    @discardableResult
    mutating func update(
        stage newStage: RestoreProgressStage,
        stageFraction newFraction: Double?,
        now: Date
    ) -> Bool {
        guard terminal == nil else { return false }
        if startedAt == nil { start(now: now) }
        guard newStage.order >= stage.order else { return false }
        let clampedFraction = validFraction(newFraction)
        if newStage != stage {
            stage = newStage
            stageFraction = clampedFraction ?? 0
        } else if let clampedFraction {
            stageFraction = clampedFraction
        }
        if stage == .finalization {
            recordAnchor(.finalization, at: now)
        } else if stage == .execution {
            recordAnchor(.execution, at: now)
        }
        let candidate = overallCandidate(
            stage: stage,
            fraction: stageFraction ?? 0)
        overallFraction = monotonicMax(overallFraction, candidate)
        lastProgressAt = now
        return true
    }

    /// 只接受 ASR 真实百分比；单调不回退。
    mutating func observeASR(percent: Int, now: Date) {
        guard terminal == nil else { return }
        if startedAt == nil { start(now: now) }
        let clamped = min(100, max(0, percent))
        asrPercent = max(asrPercent ?? 0, clamped)
        asrLastSampleAt = now
        if clamped >= Self.asrETAMinimumPercent, asrStartedAt == nil {
            asrStartedAt = now
            recordAnchor(.asr, at: now)
        }
        lastProgressAt = now
    }

    /// 叶子步骤自身有新活动；用于 30 s 琥珀判定。
    mutating func noteLeafActivity(now: Date) {
        guard terminal == nil else { return }
        if startedAt == nil { start(now: now) }
        leafLastActivityAt = now
        lastProgressAt = now
        recordAnchor(.leafActivity, at: now)
    }

    /// 终态。失败/取消冻结；只有权威成功才允许 100%。
    mutating func finish(
        _ terminal: RestoreProgressTerminal,
        authoritativeSuccess: Bool = false,
        now: Date
    ) {
        guard self.terminal == nil else { return }
        if startedAt == nil { start(now: now) }
        self.terminal = terminal
        terminalAt = now
        if terminal == .success, authoritativeSuccess {
            isAuthoritativeSuccess = true
            overallFraction = 1
            stageFraction = 1
            stage = .finalization
        }
        recordAnchor(.terminal, at: now)
    }

    /// ASR ETA 状态：5% 前不可用，5% 后先静默 5 s（去抖）再发布。
    enum ASRETAState: Equatable, Sendable {
        case unavailable
        case debouncing(remainingSeconds: TimeInterval)
        case ready(seconds: TimeInterval)
    }

    func asrETAState(at now: Date) -> ASRETAState {
        guard terminal == nil,
              let asrStartedAt,
              let asrPercent,
              asrPercent >= Self.asrETAMinimumPercent,
              asrPercent < 100 else {
            return .unavailable
        }
        let elapsed = now.timeIntervalSince(asrStartedAt)
        if elapsed < Self.asrETADebounceSeconds {
            return .debouncing(
                remainingSeconds: Self.asrETADebounceSeconds - elapsed)
        }
        let gained = Double(asrPercent - Self.asrETAMinimumPercent)
        guard gained > 0, elapsed > 0 else { return .unavailable }
        let ratePerSecond = gained / elapsed
        guard ratePerSecond > 0 else { return .unavailable }
        let remaining = Double(100 - asrPercent) / ratePerSecond
        guard remaining.isFinite, remaining >= 0 else { return .unavailable }
        return .ready(seconds: remaining)
    }

    func asrETASeconds(at now: Date) -> TimeInterval? {
        if case .ready(let seconds) = asrETAState(at: now) { return seconds }
        return nil
    }

    /// 叶子步骤无进展秒数；超过 30 s 才返回。
    func leafStallSeconds(at now: Date) -> TimeInterval? {
        guard terminal == nil, let leafLastActivityAt else { return nil }
        let seconds = now.timeIntervalSince(leafLastActivityAt)
        guard seconds > Self.leafStallAmberSeconds else { return nil }
        return seconds
    }

    /// 全程无进展秒数；超过 15 s 才返回（20 s 后升级为琥珀）。
    func silentSeconds(at now: Date) -> TimeInterval? {
        guard terminal == nil, let lastProgressAt else { return nil }
        let seconds = now.timeIntervalSince(lastProgressAt)
        guard seconds >= Self.silentHeartbeatSeconds else { return nil }
        return seconds
    }

    /// UI 提示：静默心跳（15 s 起，20 s 转琥珀）+ 叶子卡顿（>30 s 琥珀）。
    func notices(at now: Date) -> [RestoreProgressNotice] {
        var result: [RestoreProgressNotice] = []
        if let silent = silentSeconds(at: now) {
            let escalated = silent >= Self.silentHeartbeatEscalationSeconds
            result.append(RestoreProgressNotice(
                kind: .silentHeartbeat,
                severity: escalated ? .amber : .info,
                text: escalated
                    ? "已 \(Int(silent.rounded())) 秒没有新进度；Restore 可能仍在等待设备响应，请查看原始日志。"
                    : "已 \(Int(silent.rounded())) 秒没有新进度；进程仍在运行，等待下一阶段输出。",
                seconds: silent))
        }
        if let stall = leafStallSeconds(at: now) {
            result.append(RestoreProgressNotice(
                kind: .leafStallAmber,
                severity: .amber,
                text: "当前叶子步骤已 \(Int(stall.rounded())) 秒没有自身进展；最终仍以结束报错/日志为准。",
                seconds: stall))
        }
        return result
    }

    // MARK: 锚点导航

    var currentAnchorIndex: Int? {
        anchors.isEmpty ? nil : anchors.count - 1
    }

    /// 下一行/下一锚点；nil 表示已到末尾。
    func nextAnchorIndex(after index: Int?) -> Int? {
        Self.nextAnchorIndex(after: index, count: anchors.count)
    }

    func previousAnchorIndex(before index: Int?) -> Int? {
        Self.previousAnchorIndex(before: index, count: anchors.count)
    }

    static func nextAnchorIndex(after index: Int?, count: Int) -> Int? {
        guard count > 0 else { return nil }
        let candidate = (index ?? -1) + 1
        return candidate < count ? candidate : nil
    }

    static func previousAnchorIndex(before index: Int?, count: Int) -> Int? {
        guard count > 0 else { return nil }
        guard let index else { return count - 1 }
        let candidate = index - 1
        return candidate >= 0 ? candidate : nil
    }

    // MARK: 私有

    private func validFraction(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(1, max(0, value))
    }

    private func overallCandidate(
        stage: RestoreProgressStage,
        fraction: Double
    ) -> Double {
        let completed: Double
        switch stage {
        case .preparation: completed = 0
        case .execution: completed = weights.preparation
        case .finalization: completed = weights.preparation + weights.execution
        }
        let value = completed + weights.weight(for: stage) * fraction
        return min(1, max(0, value))
    }

    private func monotonicMax(_ previous: Double?, _ candidate: Double) -> Double {
        guard let previous else { return candidate }
        return max(previous, candidate)
    }

    private mutating func recordAnchor(
        _ kind: RestoreProgressAnchor.Kind,
        at date: Date
    ) {
        // 每个关键锚点只记录一次；终态由 finish 保证只进入一次。
        if kind != .terminal,
           anchors.contains(where: { $0.kind == kind }) {
            return
        }
        let label: String
        switch kind {
        case .preparation: label = "准备阶段"
        case .execution: label = "恢复阶段"
        case .asr: label = "ASR 进度"
        case .leafActivity: label = "叶子步骤活动"
        case .finalization: label = "收尾阶段"
        case .terminal:
            switch terminal {
            case .success: label = "终态：成功"
            case .failure: label = "终态：失败"
            case .cancelled: label = "终态：取消"
            case nil: label = "终态"
            }
        }
        anchors.append(RestoreProgressAnchor(
            kind: kind,
            stage: stage,
            label: label,
            recordedAt: date))
    }
}
