import Foundation

/// R11.31.9A — 预热 Restore UI 更新合并器（R2 返工版）。
///
/// 只合并 `onUpdate` 的普通展示快照；原始 stdout/stderr/framework 日志由调用方
/// 在进入本类型之前逐行追加，不经过这里。
///
/// R2 返工闭环：
/// - 序号 0 的 `processLaunched`（`.immediate`）绝不被序号过滤；
/// - 普通窗口使用字段级 `merge`，不因后一条普通日志吞掉前一条有效进度；
/// - R11.31.10（A-01）：`failureText` 按 `incomingIsNewer` 合并——新序号非空
///   覆盖旧值，旧序号非空只在 base 为空时补齐；`.terminal` 之外的序号门闩
///   （旧的 `lastTerminalSequence`）已删除，不再保留只写不读的死状态；
/// - 关键事件（immediate/terminal）在锁内按提交顺序直接派发主队列强引用闭包，
///   `finish()` 不会撤销已入队关键事件，也不会因实例释放静默丢弃；
/// - generation/task 隔离；旧 generation 新提交丢弃；模型侧 attemptID 仍二次防护。
final class PrewarmUIUpdateCoalescer: @unchecked Sendable {
    typealias Delivery = @MainActor (RestoreOutputSnapshot) -> Void

    enum Mode {
        case normal
        /// 立即展示但不代表终态（如 processLaunched）。
        case immediate
        /// 真正 terminal / final / refused：立即展示并关闭普通更新。
        case terminal
    }

    enum PriorityLine: Equatable {
        case none
        case immediate
        case terminal
    }

    static let defaultInterval: TimeInterval = 0.1

    static var defaultEnabled: Bool {
        ProcessInfo.processInfo.environment["MRA_DISABLE_UI_COALESCING"] != "1"
    }

    private let taskID: UUID
    private let generation: UInt64
    private let interval: TimeInterval
    private let delivery: Delivery?
    private let isEnabled: Bool
    private let timerQueue: DispatchQueue
    private let lock = NSLock()
    private var pending: RestoreOutputSnapshot?
    private var workItem: DispatchWorkItem?
    private var finished = false
    private var terminalSeen = false
    private var lastDelivered: RestoreOutputSnapshot?

    init(
        taskID: UUID,
        generation: UInt64 = 1,
        interval: TimeInterval = PrewarmUIUpdateCoalescer.defaultInterval,
        enabled: Bool = PrewarmUIUpdateCoalescer.defaultEnabled,
        timerQueue: DispatchQueue = DispatchQueue(
            label: "com.mra.prewarm.ui-coalescer",
            qos: .utility),
        delivery: Delivery?
    ) {
        self.taskID = taskID
        self.generation = generation
        self.interval = max(0, interval)
        self.isEnabled = enabled
        self.timerQueue = timerQueue
        self.delivery = delivery
    }

    func submit(
        _ snapshot: RestoreOutputSnapshot,
        generation: UInt64,
        mode: Mode = .normal
    ) {
        guard generation == self.generation else { return }

        var keyDelivery: RestoreOutputSnapshot?
        lock.lock()
        guard !finished else { lock.unlock(); return }
        switch mode {
        case .terminal:
            terminalSeen = true
            pending = nil
            workItem?.cancel()
            workItem = nil
            keyDelivery = snapshot
        case .immediate:
            // `.immediate` 永不走序号过滤（含序号 0 的 processLaunched）。
            pending = nil
            workItem?.cancel()
            workItem = nil
            keyDelivery = snapshot
        case .normal:
            if terminalSeen { lock.unlock(); return }
            if !isEnabled {
                keyDelivery = snapshot
            } else {
                let merged = Self.merge(pending: pending, incoming: snapshot)
                if merged == pending || (pending == nil && lastDelivered == merged) {
                    lock.unlock(); return
                }
                pending = merged
                scheduleLocked()
                lock.unlock(); return
            }
        }
        // 关键事件在锁内按提交顺序派发；强引用 delivery/snapshot，finish 不撤销。
        if let keyDelivery, let delivery {
            DispatchQueue.main.async {
                delivery(keyDelivery)
            }
        }
        lock.unlock()
    }

    /// 取消/结束：阻断此后新提交与未触发普通定时器；已入队关键事件仍按序送达。
    func finish() {
        lock.lock()
        finished = true
        pending = nil
        workItem?.cancel()
        workItem = nil
        lock.unlock()
    }

    func flushForTesting() {
        flush()
    }

    /// 普通窗口字段级合并。纯函数，便于离线断言。
    static func merge(
        pending: RestoreOutputSnapshot?,
        incoming: RestoreOutputSnapshot
    ) -> RestoreOutputSnapshot {
        guard var base = pending else {
            return incoming
        }
        let incomingIsNewer = incoming.outputSequence >= base.outputSequence
        if incomingIsNewer {
            base.outputSequence = incoming.outputSequence
            base.outputTail = incoming.outputTail
            base.lastOutputAt = incoming.lastOutputAt ?? base.lastOutputAt
        }
        // 进度字段只允许“更新者”覆盖；旧序号回调即使带非 nil 进度也不能回退。
        if incomingIsNewer {
            if !incoming.stepText.isEmpty {
                base.stepText = incoming.stepText
            }
            base.overallFraction = incoming.overallFraction ?? base.overallFraction
            base.stageFraction = incoming.stageFraction ?? base.stageFraction
        } else {
            if base.stepText.isEmpty, !incoming.stepText.isEmpty {
                base.stepText = incoming.stepText
            }
            base.overallFraction = base.overallFraction ?? incoming.overallFraction
            base.stageFraction = base.stageFraction ?? incoming.stageFraction
        }
        base.stepCompleted = base.stepCompleted || incoming.stepCompleted
        base.restoreActivityObserved =
            base.restoreActivityObserved || incoming.restoreActivityObserved
        base.sawRestoredSystemForTarget =
            base.sawRestoredSystemForTarget || incoming.sawRestoredSystemForTarget
        base.sawSuccessSummary =
            base.sawSuccessSummary || incoming.sawSuccessSummary
        base.sawFailure = base.sawFailure || incoming.sawFailure
        base.sawIndependentFailure =
            base.sawIndependentFailure || incoming.sawIndependentFailure
        base.sawCancellationInterruptionFailure =
            base.sawCancellationInterruptionFailure
            || incoming.sawCancellationInterruptionFailure
        base.terminalSummarySeen =
            base.terminalSummarySeen || incoming.terminalSummarySeen
        base.processLaunched = base.processLaunched ?? incoming.processLaunched
        base.firstRestoreActivityTime =
            base.firstRestoreActivityTime ?? incoming.firstRestoreActivityTime
        base.firstFailureObservedTime =
            base.firstFailureObservedTime ?? incoming.firstFailureObservedTime
        // R11.31.10（A-01）：failureText 是失败证据，不能按“最后到达者胜出”。
        // 新序号非空才覆盖；旧序号非空只在 base 为空时补齐，绝不回卷新值。
        if incomingIsNewer {
            if !incoming.failureText.isEmpty {
                base.failureText = incoming.failureText
            }
        } else if base.failureText.isEmpty, !incoming.failureText.isEmpty {
            base.failureText = incoming.failureText
        }
        return base
    }

    /// 仅解析 `{` 开头 helper JSON 的结构化 event；坏 JSON/非 JSON 返回 none，
    /// 原始行仍由调用方逐行追加，绝不丢弃。
    static func priority(forLine line: String) -> PriorityLine {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") else { return .none }
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let event = object["event"] as? String else {
            return .none
        }
        switch event {
        case "terminal":
            let isTerminal = (object["terminal"] as? NSNumber)?.boolValue
                ?? (object["terminal"] as? Bool)
                ?? false
            return isTerminal ? .terminal : .none
        case "final", "refused":
            return .terminal
        case "error", "ipsw_identity_mismatch",
             "prewarm_bundle_mutation", "terminal_superseded", "internal":
            return .immediate
        default:
            return .none
        }
    }

    private func scheduleLocked() {
        guard workItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.flush()
        }
        workItem = item
        timerQueue.asyncAfter(deadline: .now() + interval, execute: item)
    }

    private func flush() {
        var snapshot: RestoreOutputSnapshot?
        lock.lock()
        guard !finished, !terminalSeen else {
            workItem = nil
            lock.unlock()
            return
        }
        workItem = nil
        snapshot = pending
        pending = nil
        if let snapshot {
            lastDelivered = snapshot
        }
        lock.unlock()
        guard let snapshot else { return }
        let delivery = self.delivery
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let allowed = !self.finished && !self.terminalSeen
            self.lock.unlock()
            if allowed {
                delivery?(snapshot)
            }
        }
    }
}
