import Foundation

/// R11.4: only explicit terminal evidence may erase the transaction marker.
enum RestoreTransactionTerminalPolicy {
    static func shouldClear(_ outcome: RestoreOutcome?) -> Bool {
        guard let outcome else { return false }
        return outcome == .success || outcome == .failure
    }

    static func shouldClear(
        exit: DeepRestoreHelperExit,
        terminalDeviceResult: DeepRestoreDeviceResult?
    ) -> Bool {
        if terminalDeviceResult != nil { return true }
        switch exit {
        case .deviceFailure, .refused, .frameworkError: return true
        case .deviceSuccess, .noTerminal, .terminated, .unknown: return false
        }
    }
}
