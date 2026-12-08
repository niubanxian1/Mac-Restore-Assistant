import Foundation

enum DFUObservationMode: String, Equatable {
    case absent
    case connected
    case recovery
    case dfu
    case unknown
}

enum DFUConfirmationResult: String, Equatable {
    case requestSent = "REQUEST_SENT"
    case observed = "DFU_OBSERVED"
    case confirmed = "DFU_CONFIRMED"
    case unknown = "OUTCOME_UNKNOWN"
}

enum DFUConfirmationScope: String, Equatable {
    case none = "NONE"
    case portTransition = "PORT_TRANSITION"
    case sameDevice = "SAME_DEVICE"
}

struct DFUObservationBatch: Equatable {
    let batchID: UInt64
    let readStartedAt: TimeInterval
    let readCompletedAt: TimeInterval
    let isValid: Bool
    let portKey: String?
    let mode: DFUObservationMode
    let ecid: String?
    let registryID: String?
    /// R11.27: DFU-class identity of the descriptor (0x1227 / 0xF014 / 0x1881).
    var dfuKind: DFUKind = .none

    /// DFU-class evidence: a `.dfu` mode device, or the M4 Debug USB descriptor
    /// which is `.connected` at classification level but is DFU evidence when it
    /// newly appears after the click (the baseline gate below enforces that).
    var isDFUClass: Bool {
        mode == .dfu || dfuKind == .debugUSB || dfuKind == .portDFU
    }
}

private struct DFUDispatchRecord: Equatable {
    let requestID: String
    let dispatchedAt: TimeInterval
    let confirmedSubmit: Bool
    let responseAt: TimeInterval?
}

struct DFUEvaluation: Equatable {
    let result: DFUConfirmationResult
    let scope: DFUConfirmationScope
    let reason: String
    let evidencePort: String?
    let evidenceTime: TimeInterval?
    let baselineAge: TimeInterval?
    let currentTargetState: DFUObservationMode

    static func unknown(
        _ reason: String,
        currentTargetState: DFUObservationMode = .unknown
    ) -> DFUEvaluation {
        DFUEvaluation(
            result: .unknown,
            scope: .none,
            reason: reason,
            evidencePort: nil,
            evidenceTime: nil,
            baselineAge: nil,
            currentTargetState: currentTargetState)
    }
}

/// R11.23: pure decision policy for suppressing the second planned DFU send.
///
/// The policy is deliberately one-way and fail-closed. A `true` decision only
/// permits the caller to suppress a *not yet dispatched* second send; it never
/// authorizes a resend, never upgrades an `UNKNOWN` outcome and never relaxes
/// the fixed two-send maximum. Every input is a plain value, so the rule is
/// unit-testable without a device, a Helper, a clock or a UI.
enum DFUEarlyStopPolicy {
    /// M4 "Debug USB" product ID (R11.21G identity candidate). A 0x1881 node is
    /// admissible as early-stop candidate evidence only after the observation
    /// itself was classified `.dfu` on the frozen target port. A connected,
    /// recovery or unknown-mode 0x1881 node must never suppress the second send.
    static let m4DebugUSBProductID = 0x1881

    /// One passive USB observation reduced to the facts this policy may use.
    struct Candidate: Equatable, Sendable {
        let portKey: String?
        let mode: DFUObservationMode
        let ecid: String?
        let productID: Int?
        let readStartedAt: TimeInterval
        let readCompletedAt: TimeInterval
    }

    /// The frozen operation target. `ecid` stays optional because an offline or
    /// freshly-enumerated target may expose no ECID yet: an unknown target ECID
    /// does not block the decision, while a known one must match exactly.
    struct Target: Equatable, Sendable {
        let portKey: String
        let ecid: String?
        let clickedAt: TimeInterval
    }

    /// Decision plus a stable reason string for action logs and test evidence.
    struct Decision: Equatable, Sendable {
        let shouldStop: Bool
        let reason: String
    }

    /// True only when this candidate is 0x1881 evidence that may participate in
    /// an early stop at all: the mode is exactly `.dfu` and the port is the
    /// frozen target port. `decision` rejects every other mismatch as well.
    static func isDebugUSBCandidate(
        _ candidate: Candidate,
        targetPortKey: String
    ) -> Bool {
        candidate.productID == m4DebugUSBProductID
            && candidate.mode == .dfu
            && candidate.portKey == targetPortKey
    }

    /// The single early-stop decision. All guards fail closed: a `false` result
    /// leaves the fixed two-send sequence exactly as it was before R11.23.
    static func decision(
        candidate: Candidate,
        target: Target,
        evaluation: DFUEvaluation
    ) -> Decision {
        guard evaluation.result == .confirmed else {
            return Decision(
                shouldStop: false,
                reason: "evaluation \(evaluation.result.rawValue) is not confirmed")
        }
        guard let portKey = candidate.portKey, portKey == target.portKey else {
            return Decision(
                shouldStop: false,
                reason: "observation is not on the frozen target port")
        }
        guard candidate.mode == .dfu else {
            return Decision(
                shouldStop: false,
                reason: "observation mode \(candidate.mode.rawValue) is not dfu")
        }
        guard candidate.readStartedAt >= target.clickedAt else {
            return Decision(
                shouldStop: false,
                reason: "observation started before the operation click")
        }
        if let evidencePort = evaluation.evidencePort,
           evidencePort != target.portKey {
            return Decision(
                shouldStop: false,
                reason: "confirmation evidence belongs to another port")
        }
        if let targetECID = normalizedECID(target.ecid) {
            guard let candidateECID = normalizedECID(candidate.ecid) else {
                return Decision(
                    shouldStop: false,
                    reason: "target ECID is known but the observation has no ECID")
            }
            guard candidateECID == targetECID else {
                return Decision(
                    shouldStop: false,
                    reason: "observation ECID does not match the target ECID")
            }
        }
        return Decision(
            shouldStop: true,
            reason: "confirmed DFU on the frozen target port")
    }

    /// Convenience boolean form for the runner's early-stop probe.
    static func shouldStopSecondSend(
        candidate: Candidate,
        target: Target,
        evaluation: DFUEvaluation
    ) -> Bool {
        decision(candidate: candidate, target: target, evaluation: evaluation)
            .shouldStop
    }

    private static func normalizedECID(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        return normalized.isEmpty ? nil : normalized
    }
}

/// R11.27: pure window-time early-stop probe.
///
/// R11.26 relied on the 1.0 s refresh coordinator's settled frame (and on
/// "exactly one device on the port"), so a DFU that appeared inside the window
/// was never confirmed in time. This probe is fed by an independent, read-only
/// high-frequency sampler and answers one question only:
///
/// "is there DFU-class evidence on the *frozen target port* whose identity was
/// not already present when the operator clicked?"
///
/// Fail-closed rules (all must hold): a target port was frozen, that port was
/// not already in DFU at click, the sample belongs to that port, the device is
/// DFU-class, and its identity key is new. Anything else returns `false` so the
/// caller still sends the second shot exactly as before.
struct DFUWindowProbe {
    /// R11.29: where the click-time baseline came from. A baseline that could
    /// not be read fresh must never be treated as evidence of a transition.
    enum BaselineSource: String, Equatable, Sendable {
        case fresh
        case unavailable
    }

    struct Sample: Equatable, Sendable {
        let locationID: String
        let identityKey: String?
        let isDFUClass: Bool
    }

    let targetPortKey: String
    let targetLocationKeys: Set<String>
    /// R11.29: identities of devices that were **already DFU** on the target
    /// port at click. A merely-connected Mac must never land here, because its
    /// ECID is identical before and after entering DFU.
    let baselineIdentityKeys: Set<String>
    let baselineWasDFU: Bool
    /// R11.29: ECIDs observed on the target port at click, in ANY mode. When
    /// non-empty, the confirming DFU identity must be one of them (guards
    /// against a swapped target while still allowing connected→DFU).
    let baselineTargetECIDs: Set<String>
    let baselineSource: BaselineSource
    private(set) var ticks: Int = 0
    /// R11.29 diagnostics: how many DFU-class samples were seen, and how many
    /// samples had no usable location (distinguishes the E2 shapes at retest).
    private(set) var dfuSampleCount: Int = 0
    private(set) var samplesMissingLocation: Int = 0
    private(set) var lastBlockReason: String = "no samples yet"
    private(set) var confirmedAt: TimeInterval?

    init(targetPortKey: String,
         targetLocationKeys: Set<String>,
         baselineIdentityKeys: Set<String>,
         baselineWasDFU: Bool,
         baselineTargetECIDs: Set<String> = [],
         baselineSource: BaselineSource = .fresh) {
        self.targetPortKey = targetPortKey
        self.targetLocationKeys = Set(targetLocationKeys.map(Self.normalize))
        self.baselineIdentityKeys = baselineIdentityKeys
        self.baselineWasDFU = baselineWasDFU
        self.baselineTargetECIDs = baselineTargetECIDs
        self.baselineSource = baselineSource
    }

    mutating func evaluate(_ samples: [Sample],
                           now: TimeInterval = Date().timeIntervalSinceReferenceDate) -> Bool {
        ticks += 1
        dfuSampleCount += samples.filter { $0.isDFUClass }.count
        samplesMissingLocation += samples.filter {
            Self.normalize($0.locationID).isEmpty
        }.count
        // R11.29: without a fresh click-time baseline there is no evidence of a
        // transition, so never early-stop (fail closed, no cached fallback).
        guard baselineSource == .fresh else {
            lastBlockReason = "baseline unavailable at click"
            return false
        }
        if baselineWasDFU {
            lastBlockReason = "target port was already DFU at click"
            return false
        }
        // A DFU that is not on the frozen port can never justify an early stop.
        let offPortDFU = samples.contains {
            $0.isDFUClass && !targetLocationKeys.contains(Self.normalize($0.locationID))
        }
        if offPortDFU {
            lastBlockReason = "DFU observed on another port"
            return false
        }
        guard !targetLocationKeys.isEmpty else {
            lastBlockReason = "no location evidence for the target port"
            return false
        }
        let onPort = samples.filter {
            targetLocationKeys.contains(Self.normalize($0.locationID))
        }
        guard !onPort.isEmpty else {
            lastBlockReason = "no device on the target port"
            return false
        }
        let dfuDevices = onPort.filter { $0.isDFUClass }
        guard !dfuDevices.isEmpty else {
            lastBlockReason = "no DFU-class device on the target port"
            return false
        }
        // Ambiguity is fail-closed: two DFU identities on one port prove nothing.
        guard dfuDevices.count == 1 else {
            lastBlockReason = "multiple DFU devices on the target port"
            return false
        }
        let dfu = dfuDevices[0]
        // An identity-less DFU cannot prove a *new* transition.
        guard let key = dfu.identityKey else {
            lastBlockReason = "DFU identity missing"
            return false
        }
        if baselineIdentityKeys.contains(key) {
            lastBlockReason = "DFU identity was already present at click"
            return false
        }
        // The confirming device must still be the target we clicked on.
        if !baselineTargetECIDs.isEmpty, !baselineTargetECIDs.contains(key) {
            lastBlockReason = "DFU identity does not match the target ECID"
            return false
        }
        lastBlockReason = "confirmed DFU on the frozen target port"
        confirmedAt = now
        return true
    }

    /// Normalizes USB location IDs to the 8-hex form used across the project.
    static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("0x"),
           let value = Int(trimmed.dropFirst(2), radix: 16) {
            return String(format: "%08X", value)
        }
        if let value = Int(trimmed) {
            return String(format: "%08X", value)
        }
        return trimmed.uppercased()
    }

    var diagnostics: (ticks: Int, blockReason: String) {
        (ticks, lastBlockReason)
    }
}

/// R11.27: read-only fast sampler for `DFUWindowProbe`.
///
/// Runs only while a send window is open (100 ms cadence, hard duration cap),
/// spawns `ioreg` through the existing `ObservedDeviceReader`, and never sends
/// a device command. It is intentionally independent from the 1.0 s refresh
/// coordinator so a DFU transition is seen inside the window.
final class DFUWindowSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var probe: DFUWindowProbe
    private var task: Task<Void, Never>?

    init(probe: DFUWindowProbe) {
        self.probe = probe
    }

    func start(intervalSeconds: TimeInterval = 0.1,
               durationSeconds: TimeInterval,
               reader: @escaping @Sendable () -> ObservedDeviceReadSnapshot = {
                   ObservedDeviceReader.readSnapshot()
               }) {
        let deadline = Date().addingTimeInterval(durationSeconds)
        task = Task.detached(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled, Date() < deadline {
                let snapshot = reader()
                if case .success(let devices) = snapshot.result {
                    let samples = devices.map {
                        DFUWindowProbe.Sample(
                            locationID: $0.locationID,
                            identityKey: $0.ecid ?? $0.registryID,
                            isDFUClass: $0.isDFUClass)
                    }
                    if self?.record(samples) == true { return }
                } else {
                    if self?.record([]) == true { return }
                }
                try? await Task.sleep(
                    nanoseconds: UInt64(max(0.02, intervalSeconds) * 1_000_000_000))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    private func record(_ samples: [DFUWindowProbe.Sample]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return probe.evaluate(samples)
    }

    var status: (confirmed: Bool, ticks: Int, blockReason: String) {
        lock.lock()
        defer { lock.unlock() }
        return (probe.confirmedAt != nil, probe.ticks, probe.lastBlockReason)
    }
}

struct DFUObservationWatch {
    var operationID: UUID
    let targetPortKey: String
    let clickedAt: TimeInterval
    let windowSeconds: TimeInterval
    let maxBaselineAgeSeconds: TimeInterval
    let maxBufferedBatches: Int
    private(set) var baseline: DFUObservationBatch?
    private(set) var evaluation: DFUEvaluation
    private var dispatches: [DFUDispatchRecord] = []
    private var samples: [DFUObservationBatch] = []
    private var terminalAt: TimeInterval?
    private var confirmed: DFUEvaluation?
    private var projectionPublished = false
    private(set) var droppedBatchCount = 0

    init(
        operationID: UUID,
        targetPortKey: String,
        clickedAt: TimeInterval,
        baseline: DFUObservationBatch?,
        windowSeconds: TimeInterval = 15,
        maxBaselineAgeSeconds: TimeInterval = 5,
        maxBufferedBatches: Int = 30
    ) {
        self.operationID = operationID
        self.targetPortKey = targetPortKey
        self.clickedAt = clickedAt
        self.baseline = baseline
        self.windowSeconds = windowSeconds
        self.maxBaselineAgeSeconds = maxBaselineAgeSeconds
        self.maxBufferedBatches = max(1, maxBufferedBatches)
        self.evaluation = .unknown("no command dispatch recorded")
    }

    mutating func noteDispatch(
        requestID: String,
        dispatchedAt: TimeInterval,
        confirmedSubmit: Bool,
        responseAt: TimeInterval? = nil
    ) -> DFUEvaluation {
        if let index = dispatches.firstIndex(where: { $0.requestID == requestID }) {
            let previous = dispatches[index]
            dispatches[index] = DFUDispatchRecord(
                requestID: requestID,
                dispatchedAt: min(previous.dispatchedAt, dispatchedAt),
                confirmedSubmit: previous.confirmedSubmit || confirmedSubmit,
                responseAt: responseAt ?? previous.responseAt)
        } else {
            dispatches.append(DFUDispatchRecord(
                requestID: requestID,
                dispatchedAt: dispatchedAt,
                confirmedSubmit: confirmedSubmit,
                responseAt: responseAt))
        }
        return evaluate(final: false)
    }

    mutating func observe(_ batch: DFUObservationBatch) -> DFUEvaluation {
        guard batch.readStartedAt >= clickedAt else {
            return evaluate(final: false)
        }
        samples.append(batch)
        if samples.count > maxBufferedBatches {
            let overflow = samples.count - maxBufferedBatches
            samples.removeFirst(overflow)
            droppedBatchCount += overflow
        }
        if batch.portKey == targetPortKey {
            currentTargetState = batch.isValid ? batch.mode : .unknown
        }
        return evaluate(final: false)
    }

    mutating func noteActionTerminal(at: TimeInterval) -> DFUEvaluation {
        terminalAt = terminalAt.map { min($0, at) } ?? at
        return evaluate(final: true)
    }

    mutating func expireIfNeeded(at: TimeInterval) -> DFUEvaluation {
        guard confirmed == nil else {
            return evaluationWithCurrentState(confirmed!)
        }
        guard let floor = dispatchFloor else {
            return evaluate(final: false)
        }
        let deadline = min(floor + windowSeconds, terminalAt ?? .greatestFiniteMagnitude)
        if at >= deadline {
            terminalAt = terminalAt.map { min($0, deadline) } ?? deadline
            return evaluate(final: true)
        }
        return evaluate(final: false)
    }

    mutating func finalize(at: TimeInterval? = nil) -> DFUEvaluation {
        if let at {
            terminalAt = terminalAt.map { min($0, at) } ?? at
        }
        return evaluate(final: true)
    }

    private var currentTargetState: DFUObservationMode {
        get { evaluation.currentTargetState }
        set {
            evaluation = DFUEvaluation(
                result: evaluation.result,
                scope: evaluation.scope,
                reason: evaluation.reason,
                evidencePort: evaluation.evidencePort,
                evidenceTime: evaluation.evidenceTime,
                baselineAge: evaluation.baselineAge,
                currentTargetState: newValue)
        }
    }

    private var dispatchFloor: TimeInterval? {
        dispatches.map(\.dispatchedAt).min()
    }

    private var hasConfirmedSubmit: Bool {
        dispatches.contains { $0.confirmedSubmit }
    }

    private func baselineIsValidAndFresh(
        dispatchFloor: TimeInterval
    ) -> (valid: Bool, age: TimeInterval?) {
        guard let baseline = self.baseline, baseline.isValid else {
            return (false, nil)
        }
        let age = dispatchFloor - baseline.readCompletedAt
        guard baseline.portKey == targetPortKey,
              baseline.mode != .dfu,
              baseline.readCompletedAt <= dispatchFloor else {
            return (false, age)
        }
        return (age >= 0 && age <= maxBaselineAgeSeconds, age)
    }

    private func postDispatchSamples(dispatchFloor: TimeInterval) -> [DFUObservationBatch] {
        let windowEnd = min(
            dispatchFloor + windowSeconds,
            terminalAt ?? .greatestFiniteMagnitude)
        return samples.filter {
            $0.isValid
                && $0.portKey == targetPortKey
                && $0.readStartedAt >= dispatchFloor
                && $0.readCompletedAt <= windowEnd
        }
    }

    private func allPostDispatchSamples(dispatchFloor: TimeInterval) -> [DFUObservationBatch] {
        let windowEnd = min(
            dispatchFloor + windowSeconds,
            terminalAt ?? .greatestFiniteMagnitude)
        return samples.filter {
            $0.isValid
                && $0.readStartedAt >= dispatchFloor
                && $0.readCompletedAt <= windowEnd
        }
    }

    private mutating func evaluate(final: Bool) -> DFUEvaluation {
        if let confirmed {
            return evaluationWithCurrentState(confirmed)
        }
        guard let floor = dispatchFloor else {
            let result = DFUEvaluation.unknown(
                "no command dispatch recorded",
                currentTargetState: evaluation.currentTargetState)
            evaluation = result
            return result
        }

        let post = postDispatchSamples(dispatchFloor: floor)
        let dfuSamples = post.filter { $0.isDFUClass }
        let allPost = allPostDispatchSamples(dispatchFloor: floor)
        let freshness = baselineIsValidAndFresh(dispatchFloor: floor)

        if let baseline,
           baseline.isValid,
           baseline.portKey == targetPortKey,
           baseline.isDFUClass {
            let result = DFUEvaluation(
                result: .observed,
                scope: .none,
                reason: "target port was already DFU before dispatch",
                evidencePort: targetPortKey,
                evidenceTime: baseline.readCompletedAt,
                baselineAge: freshness.age,
                currentTargetState: evaluation.currentTargetState)
            evaluation = result
            return result
        }

        let conflicts = post.filter { sample in
            guard let baselineECID = baseline?.ecid,
                  let sampleECID = sample.ecid else {
                return false
            }
            return normalizedECID(baselineECID) != normalizedECID(sampleECID)
        }
        if let conflict = conflicts.first {
            let result = DFUEvaluation(
                result: .observed,
                scope: .none,
                reason: "same port showed a conflicting ECID before/after dispatch",
                evidencePort: targetPortKey,
                evidenceTime: conflict.readCompletedAt,
                baselineAge: freshness.age,
                currentTargetState: evaluation.currentTargetState)
            evaluation = result
            return result
        }

        let distinctDFUECIDs = Set(
            dfuSamples.compactMap(\.ecid).map(normalizedECID))
        if distinctDFUECIDs.count > 1 {
            let result = DFUEvaluation(
                result: .observed,
                scope: .none,
                reason: "multiple DFU identities appeared on the frozen port",
                evidencePort: targetPortKey,
                evidenceTime: dfuSamples.last?.readCompletedAt,
                baselineAge: freshness.age,
                currentTargetState: evaluation.currentTargetState)
            evaluation = result
            return result
        }

        if hasConfirmedSubmit && freshness.valid {
            for sample in dfuSamples {
                guard sample.readCompletedAt <= terminalAt ?? .greatestFiniteMagnitude else {
                    continue
                }
                let scope: DFUConfirmationScope
                let reason: String
                if let baselineECID = baseline?.ecid,
                   let sampleECID = sample.ecid {
                    guard normalizedECID(baselineECID) == normalizedECID(sampleECID) else {
                        continue
                    }
                    scope = .sameDevice
                    reason = "post-dispatch DFU on frozen port with matching ECID"
                } else {
                    scope = .portTransition
                    let kind = sample.dfuKind == .none ? "" : " (\(sample.dfuKind.rawValue))"
                    reason = "post-dispatch DFU transition on frozen port; device identity not proven\(kind)"
                }
                let candidate = DFUEvaluation(
                    result: .confirmed,
                    scope: scope,
                    reason: reason,
                    evidencePort: targetPortKey,
                    evidenceTime: sample.readCompletedAt,
                    baselineAge: freshness.age,
                    currentTargetState: evaluation.currentTargetState)
                let settled = final || samples.contains {
                    $0.isValid && $0.readCompletedAt > sample.readCompletedAt
                }
                if settled {
                    confirmed = candidate
                    evaluation = candidate
                    publishConfirmationProjection(candidate)
                    return candidate
                }
                let result = DFUEvaluation(
                    result: .observed,
                    scope: .none,
                    reason: "qualified DFU transition pending one settled observation frame",
                    evidencePort: targetPortKey,
                    evidenceTime: sample.readCompletedAt,
                    baselineAge: freshness.age,
                    currentTargetState: evaluation.currentTargetState)
                evaluation = result
                return result
            }
        }

        if let current = dfuSamples.last {
            let reason: String
            if !hasConfirmedSubmit {
                reason = "DFU observed before a confirmed command receipt"
            } else if baseline == nil {
                reason = "baseline unavailable"
            } else if baseline?.isValid == false {
                reason = "baseline read was invalid"
            } else if baseline?.portKey != targetPortKey {
                reason = "baseline was not from the frozen physical port"
            } else if baseline?.mode == .dfu {
                reason = "target port was already DFU before dispatch"
            } else if let baseline, baseline.readCompletedAt > floor {
                reason = "baseline did not complete before dispatch"
            } else if let age = freshness.age, age > maxBaselineAgeSeconds {
                reason = "baseline is stale for this operation"
            } else if current.readCompletedAt > floor + windowSeconds {
                reason = "DFU arrived outside the observation window"
            } else {
                reason = "DFU observed without a qualified transition"
            }
            let result = DFUEvaluation(
                result: .observed,
                scope: .none,
                reason: reason,
                evidencePort: targetPortKey,
                evidenceTime: current.readCompletedAt,
                baselineAge: freshness.age,
                currentTargetState: evaluation.currentTargetState)
            evaluation = result
            return result
        }

        if !hasConfirmedSubmit {
            let result = DFUEvaluation.unknown(
                "no confirmed command receipt",
                currentTargetState: evaluation.currentTargetState)
            evaluation = result
            return result
        }

        if final {
            if allPost.contains(where: { $0.portKey == nil && $0.mode == .dfu }) {
                let result = DFUEvaluation.unknown(
                    "DFU appeared but could not be assigned to exactly one physical port",
                    currentTargetState: evaluation.currentTargetState)
                evaluation = result
                return result
            }
            if allPost.contains(where: {
                $0.portKey != nil && $0.portKey != targetPortKey && $0.mode == .dfu
            }) {
                let result = DFUEvaluation.unknown(
                    "DFU appears only on another physical port",
                    currentTargetState: evaluation.currentTargetState)
                evaluation = result
                return result
            }
            let result = DFUEvaluation.unknown(
                "observation window ended without qualified DFU evidence",
                currentTargetState: evaluation.currentTargetState)
            evaluation = result
            return result
        }

        let result = DFUEvaluation(
            result: .requestSent,
            scope: .none,
            reason: "observation window in progress",
            evidencePort: targetPortKey,
            evidenceTime: nil,
            baselineAge: freshness.age,
            currentTargetState: evaluation.currentTargetState)
        evaluation = result
        return result
    }

    private func evaluationWithCurrentState(
        _ historical: DFUEvaluation
    ) -> DFUEvaluation {
        DFUEvaluation(
            result: historical.result,
            scope: historical.scope,
            reason: historical.reason,
            evidencePort: historical.evidencePort,
            evidenceTime: historical.evidenceTime,
            baselineAge: historical.baselineAge,
            currentTargetState: evaluation.currentTargetState)
    }

    private func normalizedECID(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    private mutating func publishConfirmationProjection(
        _ evaluation: DFUEvaluation
    ) {
        guard !projectionPublished else { return }
        projectionPublished = true
        let projection = DFUConfirmationProjection(
            operationID: operationID,
            targetPortKey: targetPortKey,
            scope: evaluation.scope,
            reason: evaluation.reason,
            evidenceTime: evaluation.evidenceTime,
            publishedAt: Date())
        NotificationCenter.default.post(
            name: .mraDFUConfirmationProjected,
            object: projection)
    }
}

struct DFUObservationRouter {
    private var activeOperationID: UUID?
    private var activeWatch: DFUObservationWatch?

    mutating func begin(_ watch: DFUObservationWatch) {
        activeOperationID = watch.operationID
        activeWatch = watch
    }

    mutating func observe(
        operationID: UUID,
        batch: DFUObservationBatch
    ) -> DFUEvaluation? {
        guard operationID == activeOperationID else { return nil }
        return activeWatch?.observe(batch)
    }

    mutating func finalize(
        operationID: UUID,
        at: TimeInterval
    ) -> DFUEvaluation? {
        guard operationID == activeOperationID else { return nil }
        return activeWatch?.finalize(at: at)
    }
}
