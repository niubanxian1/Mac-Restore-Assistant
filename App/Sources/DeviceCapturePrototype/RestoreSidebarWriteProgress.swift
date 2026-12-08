import Foundation
import SwiftUI

/// R11.30（P1-2）：左栏执行反馈行的纯展示投影。
///
/// 只在「当前选中端口存在活跃恢复任务」（`outcome == nil` 且
/// `task.target.portKey == device.selectedLiveKey`）时接管 `executionFeedback`，
/// 用青色「恢复写入中」压掉设备层可能误报的「DFU 已断开」黄灯。
/// 任务一旦以失败/取消/UNKNOWN/断连等终态结束（`outcome != nil`），
/// 或选中端口不匹配，接管立即撤除，继续透出真实的设备反馈。
///
/// 纯值类型、无副作用：不读 UserDefaults、不发指令、不改任何状态。
enum RestoreSidebarWriteProgress {
    /// 恢复写入的阶段顺序（与 `RestoreProgressPhase` 的进行中分支一致），
    /// 用于把进度快照映射成「第 N/M 步」。
    static let orderedPhases: [RestoreProgressPhase] = [
        .preparing, .unpacking, .requestingTSS, .transitioning,
        .formatting, .writingSystemImage, .updatingFirmware, .finalizing,
    ]

    /// 选中端口正在写入时返回单行摘要；否则返回 nil。
    ///
    /// R11.31.7（P1-3）：接管行的主数据源改为统一的
    /// `RestoreLiveProgressProjection`（与主页快捷卡、详细恢复页同一契约）。
    /// `progress` 必须是该 task `attemptID` 的进度快照；只有任务本身尚未
    /// 携带可信进度时，才把同一 attempt 的进度引擎快照作为补充，绝不跨 attempt。
    static func make(
        selectedPortKey: String,
        task: RestoreTaskSnapshot?,
        progress: RestoreProgressSnapshot
    ) -> String? {
        guard let task,
              task.outcome == nil,
              !selectedPortKey.isEmpty,
              task.target.portKey == selectedPortKey,
              let projection = RestoreLiveProgressProjection.make(
                task: task,
                snapshot: progress) else {
            return nil
        }
        return RestoreLiveProgressLine.text(
            projection: projection,
            fractionFallback: progress.fraction,
            elapsedFallback: progress.elapsedSeconds)
    }

    static func elapsedText(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let minutes = total / 60
        let remainder = total % 60
        return String(format: "%02d:%02d", minutes, remainder)
    }
}

/// R11.31.7（P1-3）：主页快捷卡 / 左下角恢复条 / 详细恢复页三处共用的进度投影。
///
/// 单一数据源：`Restore_task` 的 `attemptID` + `RestoreProgressSnapshot`。
/// - 百分比与进度条**同源**：`RestoreProgressPercent.effectiveFraction`
///   （严格保留 `overall = 0, stage = 0.495 → 50%` 契约）；
/// - 耗时基于 `RestoreLifecycleClock` 单调时钟，终态即冻结；
/// - 只使用 `RestoreTaskSnapshot` 的真实字段（`backendLabel` / `processStartedAt` /
///   `userConfirmedAt` / `lifecycle` / `attemptID`），不引用任何不存在的字段。
struct RestoreLiveProgressProjection: Equatable, Sendable {
    let attemptID: UUID
    let portKey: String?
    let backendLabel: String
    let stepText: String
    let fraction: Double?
    let elapsedSeconds: TimeInterval
    let isTerminal: Bool

    var percentText: String { RestoreProgressPercent.text(for: fraction) }

    var elapsedText: String {
        RestoreSidebarWriteProgress.elapsedText(elapsedSeconds)
    }

    /// 只在有可信数据时返回；`.nil` 表示「未知」，绝不伪造 0%。
    static func make(
        task: RestoreTaskSnapshot?,
        snapshot: RestoreProgressSnapshot,
        now: RestoreLifecycleTimePoint = RestoreLifecycleClock.now()
    ) -> RestoreLiveProgressProjection? {
        guard let task else { return nil }
        let presentation = RestoreStageProgressPresentation(task: task)
        let fraction = RestoreProgressPercent.effectiveFraction(
            overall: task.overallFraction,
            stage: presentation.stageFraction)
        let terminal = task.outcome != nil
        let start = task.lifecycle.processLaunched
            ?? task.lifecycle.userConfirmed
        let end: RestoreLifecycleTimePoint?
        let endWallTime: Date?
        if terminal {
            // R11.32A2（Fix 6 / A1-5）：终态已用时必须定格。
            // 优先权威 outcomeConfirmed → processExited → 任务 finishedAt；
            // 三者都没有时也不得继续按墙钟递增。
            end = task.lifecycle.outcomeConfirmed
                ?? task.lifecycle.processExited
            endWallTime = end?.wallTime
                ?? task.finishedAt
                ?? start.wallTime
        } else {
            end = now
            endWallTime = now.wallTime
        }
        let elapsed = RestoreLifecycleClock.seconds(from: start, to: end)
            ?? max(0, (endWallTime ?? start.wallTime)
                .timeIntervalSince(start.wallTime))
        return RestoreLiveProgressProjection(
            attemptID: task.attemptID,
            portKey: task.target.portKey,
            backendLabel: task.backendLabel,
            stepText: stepText(task: task, snapshot: snapshot),
            fraction: fraction,
            elapsedSeconds: max(0, elapsed),
            isTerminal: terminal)
    }

    private static func stepText(
        task: RestoreTaskSnapshot,
        snapshot: RestoreProgressSnapshot
    ) -> String {
        if !task.stepText.isEmpty { return task.stepText }
        if !snapshot.subtitle.isEmpty { return snapshot.subtitle }
        if let index = RestoreSidebarWriteProgress.orderedPhases
            .firstIndex(of: snapshot.phase) {
            return "第 \(index + 1)/\(RestoreSidebarWriteProgress.orderedPhases.count) 步"
        }
        return ""
    }
}

/// R11.31.7（P1-3）：三处消费点（主页快捷卡 / 左下角恢复条 / 详细恢复页）
/// 共用的单行状态文案。
///
/// 百分比只认 `projection.fraction`（与进度条同源）；`fractionFallback`
/// 仅用于同一 attempt 的进度引擎快照，在任务本身尚未携带可信进度时补充，
/// 绝不读全局或其它 attempt 的快照。耗时只认投影的单调时钟（终态冻结）。
enum RestoreLiveProgressLine {
    static func text(
        projection: RestoreLiveProgressProjection,
        fractionFallback: Double? = nil,
        elapsedFallback: TimeInterval = 0
    ) -> String {
        var pieces: [String] = ["恢复写入中"]
        if !projection.stepText.isEmpty {
            pieces.append(projection.stepText)
        }
        if let fraction = projection.fraction ?? fractionFallback {
            pieces.append(RestoreProgressPercent.text(for: fraction))
        }
        let elapsed = max(projection.elapsedSeconds, elapsedFallback)
        if elapsed >= 1 {
            pieces.append(RestoreSidebarWriteProgress.elapsedText(elapsed))
        }
        return pieces.joined(separator: " · ")
    }
}

/// R11.31.7（P1-3）：左栏恢复写入行的 1 秒刷新外壳。
///
/// 只在调用方确认「选中端口存在可见活动任务」时实例化；任务结束、切端口
/// 或离页后调用方立即移除本视图，`TimelineView` 随视图销毁而停止唤醒，
/// 空闲状态零常驻定时器。文案由调用方闭包按当前 attempt 作用域重新计算。
struct RestoreSidebarWriteProgressTicker<Content: View>: View {
    private let text: () -> String?
    private let content: (String) -> Content

    init(
        text: @escaping () -> String?,
        @ViewBuilder content: @escaping (String) -> Content
    ) {
        self.text = text
        self.content = content
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            if let line = text() {
                content(line)
            }
        }
    }
}

/// R11.31.7（P1-3）：按 `attemptID` 隔离的独立进度引擎。
///
/// 主任务与 `secondaryTask` 共用同一个 `RestoreWorkspaceModel`，但两路引擎的
/// 输出序列必须各自增量解析：本类型为每个 attempt 维护独立的
/// `RestoreProgressStore` 与输出序号，同一 attempt 只消费新增行，
/// 不同 attempt 的百分比/阶段绝不串台。
@MainActor
final class RestoreAttemptProgressTracker {
    private var stores: [UUID: RestoreProgressStore] = [:]
    private var sequences: [UUID: UInt64] = [:]

    /// 把某 attempt 的最新输出快照并入该 attempt 专属的进度引擎。
    @discardableResult
    func ingest(
        _ output: RestoreOutputSnapshot,
        attemptID: UUID
    ) -> RestoreProgressSnapshot {
        let store: RestoreProgressStore
        if let existing = stores[attemptID] {
            store = existing
        } else {
            store = RestoreProgressStore()
            stores[attemptID] = store
        }
        let previous = sequences[attemptID] ?? 0
        if output.outputSequence != previous {
            sequences[attemptID] = output.outputSequence
            let tail = output.outputTail
            let delta = output.outputSequence >= previous
                ? Int(min(UInt64(tail.count),
                          output.outputSequence - previous))
                : tail.count
            let lines = delta > 0 ? Array(tail.suffix(delta)) : tail
            for line in lines where !RestoreDiagnosticLocalizer.isNoise(line) {
                _ = store.ingest(line)
            }
        }
        return store.refresh()
    }

    func snapshot(for attemptID: UUID) -> RestoreProgressSnapshot? {
        stores[attemptID]?.snapshot
    }

    func remove(attemptID: UUID) {
        stores[attemptID] = nil
        sequences[attemptID] = nil
    }

    func reset() {
        stores.removeAll(keepingCapacity: true)
        sequences.removeAll(keepingCapacity: true)
    }
}

/// R11.31.7（P1-3）：attempt 进度回退的令牌校验。
///
/// `progressSnapshotsByAttempt` 缺失该 attempt 时，只有全局兼容快照确实由
/// 同一 attempt 写入（令牌一致）才允许回退；否则返回「未知」空快照，
/// 宁可显示未知，也不把主任务的进度串到次任务行上。
enum RestoreAttemptProgressFallback {
    static func resolve(
        requestedAttemptID: UUID?,
        byAttempt: [UUID: RestoreProgressSnapshot],
        globalSnapshot: RestoreProgressSnapshot,
        globalSnapshotAttemptID: UUID?
    ) -> RestoreProgressSnapshot {
        guard let requestedAttemptID else { return globalSnapshot }
        if let stored = byAttempt[requestedAttemptID] { return stored }
        if globalSnapshotAttemptID == requestedAttemptID {
            return globalSnapshot
        }
        return RestoreProgressSnapshot()
    }
}
