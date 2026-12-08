import Foundation

struct RestorePinnedFailureCandidate: Equatable, Sendable {
    let id: UUID
    let attemptID: UUID
    let outcome: RestoreOutcome
    let portKey: String?
}

/// R11.21D: pure route policy for pinned failed terminals.
enum RestorePinnedFailurePolicy {
    static func resolve(
        viewedTaskID: UUID?,
        viewedPortKey: String?,
        selectedPortKey: String,
        finished: [RestorePinnedFailureCandidate],
        runningTaskIDs: Set<UUID>,
        runningPortKeys: Set<String>
    ) -> RestorePinnedFailureCandidate? {
        if let id = viewedTaskID {
            if runningTaskIDs.contains(id) { return nil }
            guard let match = finished.first(where: {
                ($0.id == id || $0.attemptID == id) && $0.outcome == .failure
            }) else { return nil }
            if let port = match.portKey, runningPortKeys.contains(port) {
                return nil
            }
            return match
        }
        let port = viewedPortKey ?? selectedPortKey
        guard !port.isEmpty, !runningPortKeys.contains(port) else { return nil }
        return finished.first(where: {
            $0.outcome == .failure && $0.portKey == port
        })
    }
}


struct RestoreActiveTaskRoute: Equatable, Sendable {
    let isPrimary: Bool
    let attemptID: UUID
}

enum RestoreActiveTaskRoutePolicy {
    static func resolve(
        viewedTaskID: UUID?,
        primaryID: UUID?, primaryAttemptID: UUID?,
        secondaryID: UUID?, secondaryAttemptID: UUID?
    ) -> RestoreActiveTaskRoute? {
        guard let viewedTaskID else { return nil }
        if let primaryID, let primaryAttemptID,
           viewedTaskID == primaryID || viewedTaskID == primaryAttemptID {
            return RestoreActiveTaskRoute(
                isPrimary: true, attemptID: primaryAttemptID)
        }
        if let secondaryID, let secondaryAttemptID,
           viewedTaskID == secondaryID || viewedTaskID == secondaryAttemptID {
            return RestoreActiveTaskRoute(
                isPrimary: false, attemptID: secondaryAttemptID)
        }
        return nil
    }
}
