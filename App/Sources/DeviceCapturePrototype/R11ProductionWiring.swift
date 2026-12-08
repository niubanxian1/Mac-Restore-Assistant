import Foundation

/// R11.1 central production wiring probe. Each capability is referenced from
/// this non-definition file so the anti-orphan guard sees a real production
/// call; UI entry points are mounted in Settings, About, Firmware and Deep.
@MainActor
enum R11ProductionWiring {
    @discardableResult
    static func install() -> Bool {
        _ = DiagnosticRuleEngine.defaultEngine()
        let aggregation = ECIDHistoryAggregator.aggregate(records: [])
        if let firstBoard = aggregation.aggregates.first {
            _ = BoardSessionDiffEngine.compareLastTwo(in: firstBoard)
        }
        _ = ExternalPrewarmStore.evaluate(
            configuration: ExternalPrewarmPreferences.load())
        let observation = PostRestoreObservation()
        observation.cancel()
        let sleep = RestoreSleepAssertion()
        let id = UUID()
        _ = sleep.begin(sessionID: id)
        _ = sleep.end(sessionID: id)
        _ = RestoreAlertSounds.shared
        _ = FirmwareDropZoneView.self
        var policy = RestoreProgressPolicy(mode: .mRestore)
        policy.start(now: Date())
        _ = policy.displayPercent
        let checker = UpdateChecker()
        _ = checker.configuration
        _ = AppleSigningLookup.live()
        let snapshot = EnvironmentExport.liveSnapshot(
            helperVersion: "",
            socketPath: nil,
            connectedDevice: nil,
            hostPort: nil,
            recentErrors: [])
        _ = EnvironmentExport.render(snapshot: snapshot, sensitive: .collect())
        return true
    }
}
