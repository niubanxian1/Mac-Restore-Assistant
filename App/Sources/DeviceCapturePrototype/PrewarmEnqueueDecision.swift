import Foundation

/// R11.31.7（P1-4）：预热入队的同步决策。
///
/// 设计约束：同步入队路径**绝不**做 20GB 整包 SHA-256。命中「大小 + 采样」候选时
/// 只返回 `.queuedForAliasVerification`，真正的整包哈希与别名绑定在后台完成；
/// 因此 UI 线程不会被长哈希阻塞，也不会在点击路径里产生同步磁盘 I/O。
enum PrewarmEnqueueDecision: Equatable, Sendable {
    /// 新解包任务已进入串行队列。
    case queued
    /// 命中「大小 + 采样」候选：后台核验整包 SHA-256 后绑定别名（0 次 `ditto`）。
    case queuedForAliasVerification(candidateBundleKey: String)
    /// 该固件已有可用缓存，无需重复解包。
    case alreadyPrewarmed(bundleKey: String)
    /// 明确跳过（强制官方 / 已在队列 / 资格不符等）。
    case skipped(reason: String)

    /// 是否占用串行预热队列。
    var occupiesPrewarmQueue: Bool {
        switch self {
        case .queued, .queuedForAliasVerification:
            return true
        case .alreadyPrewarmed, .skipped:
            return false
        }
    }

    /// 是否计入「本次真正排队」数量。
    var countsAsQueued: Bool {
        switch self {
        case .queued, .queuedForAliasVerification:
            return true
        case .alreadyPrewarmed, .skipped:
            return false
        }
    }

    /// 供 UI 直接展示的原因文本；`.queued` 返回 nil（正常无提示）。
    var reasonText: String? {
        switch self {
        case .queued, .queuedForAliasVerification:
            return nil
        case .alreadyPrewarmed:
            return "已有可用预热缓存"
        case .skipped(let reason):
            return reason
        }
    }
}

/// 批量预热时逐条的决策快照（保持输入顺序，便于 UI 逐行展示原因）。
struct PrewarmBatchItemDecision: Equatable, Sendable, Identifiable {
    var id: String { ipswPath }
    let ipswPath: String
    let decision: PrewarmEnqueueDecision
    let reasonText: String

    init(ipswPath: String, decision: PrewarmEnqueueDecision) {
        self.ipswPath = ipswPath
        self.decision = decision
        self.reasonText = decision.reasonText ?? ""
    }
}

/// 批量预热汇总：条数、排队数、跳过数与逐条原因。
struct PrewarmBatchEnqueueSummary: Equatable, Sendable {
    let items: [PrewarmBatchItemDecision]
    let queuedCount: Int
    let skippedCount: Int

    init(items: [PrewarmBatchItemDecision]) {
        self.items = items
        self.queuedCount = items.filter { $0.decision.countsAsQueued }.count
        self.skippedCount = items.count - queuedCount
    }

    var alreadyPrewarmedCount: Int {
        items.filter {
            if case .alreadyPrewarmed = $0.decision { return true }
            return false
        }.count
    }

    /// UI 单行汇总：按原因分类计数，绝不把不同原因混成一个数字。
    var summaryText: String {
        guard !items.isEmpty else { return "没有可预热的条目。" }
        var pieces: [String] = []
        if queuedCount > 0 { pieces.append("已加入串行预热队列 \(queuedCount) 个") }
        if alreadyPrewarmedCount > 0 {
            pieces.append("已有缓存 \(alreadyPrewarmedCount) 个")
        }
        let reasonSkipped = skippedCount - alreadyPrewarmedCount
        if reasonSkipped > 0 { pieces.append("跳过 \(reasonSkipped) 个") }
        return pieces.isEmpty ? "没有可预热的条目。" : pieces.joined(separator: "；") + "。"
    }
}
