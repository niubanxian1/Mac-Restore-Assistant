import Foundation

/// R11.31.1B（Track B / B1）：「同型号正常刷机参考耗时」的唯一纯函数实现。
///
/// 修复根因：真机终态 `userConfirmed → outcomeConfirmed` 差值缺失或为 0 时，
/// 旧实现直接把 0 写进 `manifest.totalDurationSeconds`，随后快捷卡 / 差异卡
/// 显示 `参考耗时 00:00`。现在统一走三级回退，且**只有正数有限值**才算有效
/// 耗时；缺失一律返回 `nil`（manifest 写 `null`，UI 显示 `—` 或整行省略）：
/// 1. `lifecycle.processWallDurationSeconds`（processLaunched → processExited）
/// 2. `finishedAt - processStartedAt`（墙钟）
/// 3. `finishedAt - userConfirmedAt`（墙钟）
enum GoldenBaselineDuration {
    /// 正值归一：nil / 0 / 负数 / NaN / 无限大一律返回 nil。
    static func positive(_ seconds: TimeInterval?) -> TimeInterval? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    /// 三级回退（纯值版本，便于单测逐条覆盖每条链路）。
    static func restoreDuration(
        processWallDurationSeconds: TimeInterval?,
        finishedAt: Date?,
        processStartedAt: Date?,
        userConfirmedAt: Date?
    ) -> TimeInterval? {
        if let wall = positive(processWallDurationSeconds) {
            return wall
        }
        if let finishedAt, let processStartedAt {
            if let delta = positive(
                finishedAt.timeIntervalSince(processStartedAt)) {
                return delta
            }
        }
        if let finishedAt, let userConfirmedAt {
            if let delta = positive(
                finishedAt.timeIntervalSince(userConfirmedAt)) {
                return delta
            }
        }
        return nil
    }

    /// 任务快照版本：`GoldenBaselinePackageBuilder` 建档与
    /// `GoldenBaselineStore` 差异摘要共用，杜绝第二套回退实现。
    static func restoreDuration(of task: RestoreTaskSnapshot) -> TimeInterval? {
        restoreDuration(
            processWallDurationSeconds: task.lifecycle.processWallDurationSeconds,
            finishedAt: task.finishedAt,
            processStartedAt: task.processStartedAt,
            userConfirmedAt: task.userConfirmedAt)
    }

    /// 统一可显示耗时纯函数：`>0 且 <1s` 显示 `<1s`；0/负/nil 返回 nil。
    /// `mm:ss` 只用于 >= 1s 的值，绝不显示 `00:00`。
    static func displayText(for seconds: TimeInterval?) -> String? {
        guard let seconds = positive(seconds) else { return nil }
        if seconds < 1 { return "<1s" }
        let total = Int(seconds.rounded())
        guard total > 0 else { return nil }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    /// 设置列表占位：非正数基准耗时显示 `—`。
    static func listDisplayText(for seconds: TimeInterval?) -> String {
        displayText(for: seconds) ?? "—"
    }

    /// 本次实际与基准的偏差文案；缺少任一正数耗时返回 nil。
    static func deltaText(
        actual: TimeInterval?,
        expected: TimeInterval?
    ) -> String? {
        guard let actual = positive(actual),
              let expected = positive(expected) else { return nil }
        let delta = actual - expected
        let sign = delta >= 0 ? "+" : "−"
        let magnitude = abs(delta)
        if magnitude < 1 { return sign + "<1s" }
        let total = Int(magnitude.rounded())
        return String(format: "\(sign)%02d:%02d", total / 60, total % 60)
    }
}

// MARK: - 展示层（R11.31.1B B1）

extension BaselineDiffSummary {
    /// 差异卡展示行：只有基准耗时为**正数**时才显示「正常耗时 / 本次偏差」，
    /// 否则整行省略。`GoldenBaselineViews.swift` 的差异卡只渲染本属性，
    /// 因此历史 `0` 基准不会再被渲染成 `参考耗时 00:00`。
    var displayLines: [String] {
        var result: [String] = []
        result.append("最后通过里程碑：" + (lastPassedMilestone ?? "未记录"))
        result.append("中断位置：" + (interruptionMilestone ?? "未识别"))
        result.append("同型号正常下一步：" + (expectedNextStep ?? "无基准后续阶段"))
        if let expected = GoldenBaselineDuration.positive(
            expectedDurationSeconds) {
            var line = "正常耗时："
                + BaselineDiffSummary.durationText(expected)
            if let delta = GoldenBaselineDuration.deltaText(
                actual: actualDurationSeconds,
                expected: expected) {
                line += " · 本次偏差 \(delta)"
            }
            result.append(line)
        }
        if !failureText.isEmpty {
            result.append("失败摘要：" + failureText)
        }
        return result
    }
}

extension GoldenBaselineListItem {
    /// 设置列表参考耗时：nil / 0 / 负数显示 `—`，绝不显示 `00:00`。
    var baselineDurationDisplayText: String {
        GoldenBaselineDuration.listDisplayText(for: totalDurationSeconds)
    }
}
