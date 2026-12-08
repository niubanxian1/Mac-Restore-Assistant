import Foundation

/// R11.13: the label and the bar must always use the same fraction source.
enum RestoreProgressPercent {
    static func text(for fraction: Double?) -> String {
        guard let fraction, fraction.isFinite else { return "—" }
        let clamped = min(1, max(0, fraction))
        return "\(Int((clamped * 100).rounded()))%"
    }
}

extension RestoreProgressPercent {
    static func effectiveFraction(
        overall: Double?,
        stage: Double?
    ) -> Double? {
        if let overall, overall > 0 { return overall }
        if let stage { return stage }
        return overall
    }
}
