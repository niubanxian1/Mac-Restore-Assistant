import Foundation

/// 「设备最近结果」区域必须持久展示的失败信息。
///
/// 真实缺陷（任务 7E64BDA9）：Restore 启动前被预检拒绝后，顶部卡片消失即再也
/// 看不到失败原因，用户只看到「失败 · Restore 失败 / 本阶段 未知 · 整体未知」。
/// 这里把失败摘要、阶段与错误码固化为一个纯函数，界面只负责展示，
/// 并可用单元测试对每一种失败形态断言。
enum RestoreFailurePresentation {
    struct Failure: Equatable {
        /// 具体失败摘要（来自快照的 failureText，或由阶段/终态推导的兜底文案）。
        var summary: String
        /// 失败所处阶段。
        var stage: String
        /// 错误码或终态原因；未知时显式写 unknown，不伪造数字。
        var errorCode: String
        /// true 表示摘要来自兜底推导而非真实 failureText。
        var summaryIsFallback: Bool
    }

    /// 纯字段入口：便于在没有完整快照的单元测试里断言每一种失败形态。
    static func failure(
        outcome: RestoreOutcome?,
        failureText: String,
        stage: String,
        terminationReason: RestoreTerminationReason
    ) -> Failure? {
        guard outcome == .failure else { return nil }
        let rawSummary = failureText.trimmingCharacters(in: .whitespacesAndNewlines)
        let stageText = stage.trimmingCharacters(in: .whitespacesAndNewlines)
        let stageValue = stageText.isEmpty ? "启动前" : stageText
        let code = terminationReason.rawValue
        if !rawSummary.isEmpty {
            return Failure(summary: rawSummary, stage: stageValue, errorCode: code,
                           summaryIsFallback: false)
        }
        return Failure(
            summary: "未记录失败摘要；请查看原始日志或重新执行。",
            stage: stageValue,
            errorCode: code,
            summaryIsFallback: true)
    }

    /// 快照入口：界面只调用这一个。
    static func failure(for snapshot: RestoreTaskSnapshot) -> Failure? {
        failure(
            outcome: snapshot.outcome,
            failureText: snapshot.failureText,
            stage: stageText(for: snapshot),
            terminationReason: snapshot.terminationReason)
    }

    /// 阶段文案：映射为可翻译的固定标签，绝不把 Swift 枚举名直接显示给用户。
    static func stageText(for snapshot: RestoreTaskSnapshot) -> String {
        localizedStage(snapshot.attemptStage, processStarted: snapshot.processStartedAt != nil)
    }

    static func localizedStage(
        _ stage: PendingRestoreAttemptStage,
        processStarted: Bool
    ) -> String {
        switch String(describing: stage).lowercased() {
        case let name where name.contains("preflight") || name.contains("readiness"):
            return "启动前"
        case let name where name.contains("launch") || name.contains("spawn")
            || name.contains("started") || name.contains("running"):
            return "已启动"
        case let name where name.contains("finish") || name.contains("complete"):
            return "收尾"
        default:
            return processStarted ? "运行中" : "启动前"
        }
    }
}


/// 「默认固件不可用」提示的显隐策略。
///
/// 真实缺陷：用户手动选中有效固件（或清除失效默认）后，红框仍挂在准备态顶部。
/// 规则：失效默认只是"没有可用默认"的提示；一旦用户已经用有效固件继续，
/// 它就不再成立，必须立即消失。
enum RestorePreferenceIssuePolicy {
    static func visibleIssue(
        computedIssue: String,
        manualSelectionIsValid: Bool
    ) -> String {
        manualSelectionIsValid ? "" : computedIssue
    }
}


/// 清除失效默认时"该清哪一项"的纯计划：`.model` 不动全局默认，`.global` 不动机型默认。
enum PreferenceClearPlan {
    static func clearsGlobal(_ scope: RestoreWorkspaceModel.PreferenceIssueScope) -> Bool {
        scope == .both || scope == .global
    }

    static func clearsModel(_ scope: RestoreWorkspaceModel.PreferenceIssueScope) -> Bool {
        scope == .both || scope == .model
    }
}
