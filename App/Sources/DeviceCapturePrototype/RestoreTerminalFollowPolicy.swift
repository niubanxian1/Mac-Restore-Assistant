import Foundation

/// R11.11.5: presentation-only port key retention for the default follow mode.
/// Priority: active physical selection, then the retained follow port, then the
/// selected target's port (used while the host port list is briefly incomplete).
enum RestoreTerminalFollowPolicy {
    static func effectivePortKey(
        selectedLiveKey: String,
        selectedTargetPortKey: String?,
        retainedPortKey: String
    ) -> String? {
        if !selectedLiveKey.isEmpty { return selectedLiveKey }
        if !retainedPortKey.isEmpty { return retainedPortKey }
        if let selectedTargetPortKey, !selectedTargetPortKey.isEmpty {
            return selectedTargetPortKey
        }
        return nil
    }
}
