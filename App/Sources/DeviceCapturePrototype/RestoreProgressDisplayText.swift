import Foundation

/// Pure display text shared by the port pill, task overview, and tests.
enum RestoreProgressDisplayText {
    static func portPercent(overall: Double?, stage: Double?) -> Int? {
        guard let fraction = RestoreProgressPercent.effectiveFraction(
            overall: overall, stage: stage) else { return nil }
        return Int((fraction * 100).rounded())
    }

    static func portLine(overall: Double?, stage: Double?) -> String? {
        portPercent(overall: overall, stage: stage).map { "Restore \($0)%" }
    }

    static func overviewLine(
        overallFraction: Double?,
        stageFraction: Double?
    ) -> String {
        if let overallFraction, overallFraction > 0 {
            return L10n.t("整体") + " \(Int((overallFraction * 100).rounded()))%"
        }
        let stageText = stageFraction.map { "\(Int(($0 * 100).rounded()))%" } ?? "未知"
        return L10n.t("本阶段") + " \(stageText) · " + L10n.t("整体未知")
    }

    static func overviewLine(overall: Double?, stage: Double?) -> String {
        overviewLine(overallFraction: overall, stageFraction: stage)
    }

    static func ignoresLateProgress(
        outcome: RestoreOutcome?,
        currentFraction: Double?
    ) -> Bool {
        outcome != nil || currentFraction == 1.0
    }

    static func terminalFraction(
        for outcome: RestoreOutcome,
        current: Double?
    ) -> Double? {
        outcome == .success ? 1.0 : current
    }
}
