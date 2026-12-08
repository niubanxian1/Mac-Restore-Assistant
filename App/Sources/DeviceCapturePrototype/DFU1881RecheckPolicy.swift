import Foundation

/// R11.22B: pure policy for the DFU observation window recheck.
enum DFU1881RecheckPolicy {
    static func isInsideWindow(
        now: TimeInterval, clickedAt: TimeInterval, windowSeconds: TimeInterval
    ) -> Bool {
        guard now >= clickedAt else { return false }
        return now - clickedAt <= windowSeconds
    }

    static func shouldRecheck(
        productID: Int?, ecid: String?, alreadyRechecked: Bool, insideWindow: Bool
    ) -> Bool {
        insideWindow && !alreadyRechecked && productID == 0x1881
            && !(ecid ?? "").isEmpty
    }

    static func allowsIdleRetry(
        lastQueried: Date?, now: Date, steadyInterval: TimeInterval = 30
    ) -> Bool {
        guard let lastQueried else { return true }
        return now.timeIntervalSince(lastQueried) >= steadyInterval
    }
}
