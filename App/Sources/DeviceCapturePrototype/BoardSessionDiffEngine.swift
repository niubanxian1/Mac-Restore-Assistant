import Foundation

// R11 B: deterministic, non-crashing comparison between any two deep
// diagnostic sessions. Inputs are `ECIDHistorySession` summaries; the only
// diagnostic schema used is the frozen `DiagnosticMatchResult` /
// `DiagnosticRecommendation` schema shared with the knowledge engine (A).
//
// The engine never claims a hardware root cause. It reports only observable
// differences: stuck-step transition, coarse progression, and changed
// diagnostic suggestions (added/removed/retained).

// MARK: - Progression

enum BoardSessionProgression: String, Codable, Sendable, Equatable {
    /// The current session reached a successful device restore outcome.
    case succeeded
    /// The checkpoint that previously stalled is now observed as passed.
    case passedPreviousCheckpoint = "passed_previous_checkpoint"
    /// The current session progresses further and stalls at a later stage.
    case advancedToNewStage = "advanced_to_new_stage"
    /// Both sessions stall at the same stable checkpoint/step key.
    case unchanged
    /// The current session stalls at an earlier stage than the previous one.
    case regressed
    /// Missing/ambiguous evidence: no progression claim is made.
    case insufficientData = "insufficient_data"

    var displayText: String {
        switch self {
        case .succeeded: return "succeeded"
        case .passedPreviousCheckpoint: return "passed previous checkpoint"
        case .advancedToNewStage: return "advanced to new stage"
        case .unchanged: return "unchanged stuck step"
        case .regressed: return "regressed to earlier stage"
        case .insufficientData: return "insufficient comparable evidence"
        }
    }

    var isImprovement: Bool {
        switch self {
        case .succeeded, .passedPreviousCheckpoint, .advancedToNewStage:
            return true
        case .unchanged, .regressed, .insufficientData:
            return false
        }
    }
}

// MARK: - Diff subjects

/// Display-safe projection of one compared session. No full ECID/serial is
/// carried here; only the masked tail is exposed.
struct BoardSessionDiffSubject: Codable, Equatable, Sendable {
    let sessionID: String
    let maskedECID: String
    let model: String?
    let startedAt: Date?
    let outcome: SessionRestoreOutcome
    let stuckStep: SessionStuckStep?

    init(session: ECIDHistorySession, stuckStep: SessionStuckStep?) {
        self.sessionID = session.sessionID
        self.maskedECID = session.maskedECID
        self.model = session.board?.model
        self.startedAt = session.effectiveTimestamp
        self.outcome = session.outcome
        self.stuckStep = stuckStep
    }

    var stuckText: String { stuckStep?.displayText ?? "none" }

    var displayText: String {
        "\(sessionID) · ECID \(maskedECID) · \(outcome.rawValue) · stuck \(stuckText)"
    }
}

// MARK: - Diagnostic suggestion diff

struct DiagnosticRecommendationEntry: Codable, Equatable, Sendable {
    let ruleID: String
    let module: String
    let order: Int
    let category: String
    let text: String
    let confidence: DiagnosticConfidence

    /// Stable set key. U+001F separators keep multi-word recommendation text
    /// from colliding with the field boundaries.
    var stableKey: String {
        [
            ruleID, module, String(order), category, text, confidence.rawValue
        ].joined(separator: "\u{1F}")
    }

    var displayText: String {
        "\(category): \(text) [\(confidence.rawValue)]"
    }
}

struct DiagnosticRuleConfidenceChange: Codable, Equatable, Sendable {
    let ruleID: String
    let previous: DiagnosticConfidence
    let current: DiagnosticConfidence
}

struct DiagnosticSuggestionDelta: Codable, Equatable, Sendable {
    let addedMatches: [DiagnosticMatchResult]
    let removedMatches: [DiagnosticMatchResult]
    let retainedMatches: [DiagnosticMatchResult]
    let addedRecommendations: [DiagnosticRecommendationEntry]
    let removedRecommendations: [DiagnosticRecommendationEntry]
    let confidenceChanges: [DiagnosticRuleConfidenceChange]

    var hasChanges: Bool {
        !addedMatches.isEmpty
            || !removedMatches.isEmpty
            || !addedRecommendations.isEmpty
            || !removedRecommendations.isEmpty
            || !confidenceChanges.isEmpty
    }

    var changedRuleIDs: [String] {
        Set(
            addedMatches.map(\.ruleID)
                + removedMatches.map(\.ruleID)
                + addedRecommendations.map(\.ruleID)
                + removedRecommendations.map(\.ruleID)
                + confidenceChanges.map(\.ruleID))
            .sorted()
    }

    var summaryText: String {
        "matches +\(addedMatches.count) / -\(removedMatches.count) / =\(retainedMatches.count); "
            + "suggestions +\(addedRecommendations.count) / -\(removedRecommendations.count); "
            + "confidence changes \(confidenceChanges.count)"
    }
}

// MARK: - Diff result

struct BoardSessionDiff: Codable, Equatable, Sendable {
    let previous: BoardSessionDiffSubject
    let current: BoardSessionDiffSubject
    let progression: BoardSessionProgression
    let passedPreviousCheckpoint: Bool
    /// `true` when both sessions carry the same normalized ECID, `false` when
    /// both carry different ones, `nil` when one or both identities are absent.
    let sameIdentity: Bool?
    let diagnosticSuggestions: DiagnosticSuggestionDelta

    var hasDiagnosticChanges: Bool { diagnosticSuggestions.hasChanges }

    var checkpointTransitionText: String {
        "\(previous.stuckText) -> \(current.stuckText) [\(progression.rawValue)]"
    }

    /// Deterministic copy/export text. Dates are intentionally omitted so the
    /// same two sessions always render the same bytes.
    var summaryText: String {
        var lines: [String] = []
        lines.append(
            "Previous: \(previous.sessionID) [ECID \(previous.maskedECID)] "
                + "outcome=\(previous.outcome.rawValue) stuck=\(previous.stuckText)")
        lines.append(
            "Current: \(current.sessionID) [ECID \(current.maskedECID)] "
                + "outcome=\(current.outcome.rawValue) stuck=\(current.stuckText)")
        let passedSuffix = passedPreviousCheckpoint
            ? " (previous checkpoint observed as passed)"
            : ""
        lines.append("Progression: \(progression.displayText)\(passedSuffix)")
        lines.append("Diagnostics: \(diagnosticSuggestions.summaryText)")
        return lines.joined(separator: "\n")
    }
}

// MARK: - Engine

enum BoardSessionDiffEngine {
    /// Compares any two sessions, regardless of ECID/board match. Missing
    /// fields yield `.insufficientData`; no input is force-unwrapped.
    static func compare(
        previous: ECIDHistorySession,
        current: ECIDHistorySession
    ) -> BoardSessionDiff {
        let previousStuck = effectiveStuckStep(for: previous)
        let currentStuck = effectiveStuckStep(for: current)
        let passedPrevious = didPass(
            previousStuck: previousStuck,
            in: current)
        let progression = makeProgression(
            previous: previous,
            current: current,
            previousStuck: previousStuck,
            currentStuck: currentStuck,
            passedPreviousCheckpoint: passedPrevious)
        let sameIdentity: Bool? = {
            switch (previous.identity, current.identity) {
            case let (left?, right?):
                return left == right
            default:
                return nil
            }
        }()

        return BoardSessionDiff(
            previous: BoardSessionDiffSubject(
                session: previous,
                stuckStep: previousStuck),
            current: BoardSessionDiffSubject(
                session: current,
                stuckStep: currentStuck),
            progression: progression,
            passedPreviousCheckpoint: passedPrevious,
            sameIdentity: sameIdentity,
            diagnosticSuggestions: diagnosticDelta(
                previous: previous.diagnosticMatches,
                current: current.diagnosticMatches))
    }

    /// Convenience alias for call sites that read "diff".
    static func diff(
        previous: ECIDHistorySession,
        current: ECIDHistorySession
    ) -> BoardSessionDiff {
        compare(previous: previous, current: current)
    }

    /// Compares the last two sessions in one ECID aggregate. Returns nil when
    /// fewer than two sessions are available.
    static func compareLastTwo(
        in aggregate: ECIDHistoryAggregate
    ) -> BoardSessionDiff? {
        let ordered = aggregate.sessions.sorted(
            by: ECIDHistorySession.timelineAscending)
        guard ordered.count >= 2 else { return nil }
        return compare(
            previous: ordered[ordered.count - 2],
            current: ordered[ordered.count - 1])
    }

    // MARK: Stuck step resolution

    /// Uses the explicit stuck step when present; otherwise derives one from
    /// the last failed/stalled checkpoint. This keeps older summaries useful
    /// without inventing a checkpoint that was never observed.
    static func effectiveStuckStep(
        for session: ECIDHistorySession
    ) -> SessionStuckStep? {
        if let stuckStep = session.stuckStep { return stuckStep }
        guard let checkpoint = session.checkpoints.last(where: {
            $0.result == .failed || $0.result == .stalled
        }) else { return nil }
        return SessionStuckStep(
            checkpoint: checkpoint,
            source: checkpoint.result == .stalled
                ? .leafStall
                : .checkpointFailure)
    }

    // MARK: Progression

    private static func makeProgression(
        previous: ECIDHistorySession,
        current: ECIDHistorySession,
        previousStuck: SessionStuckStep?,
        currentStuck: SessionStuckStep?,
        passedPreviousCheckpoint: Bool
    ) -> BoardSessionProgression {
        if current.outcome == .success {
            return .succeeded
        }
        if previous.outcome == .success, current.outcome != .success {
            return .regressed
        }
        guard let previousStuck else {
            // No baseline stuck step: never invent a "new stage" claim.
            return .insufficientData
        }
        guard let currentStuck else {
            return passedPreviousCheckpoint
                ? .passedPreviousCheckpoint
                : .insufficientData
        }
        if previousStuck.stableKey == currentStuck.stableKey {
            return .unchanged
        }
        let previousOrdinal = stageOrdinal(for: previousStuck, in: previous)
        let currentOrdinal = stageOrdinal(for: currentStuck, in: current)
        if let previousOrdinal, let currentOrdinal {
            if currentOrdinal > previousOrdinal {
                return passedPreviousCheckpoint
                    ? .passedPreviousCheckpoint
                    : .advancedToNewStage
            }
            if currentOrdinal < previousOrdinal {
                return .regressed
            }
            // Same stage slot but a different settled step: ambiguous, keep
            // the weaker claim unless the previous checkpoint explicitly
            // passed.
            return passedPreviousCheckpoint
                ? .advancedToNewStage
                : .insufficientData
        }
        return passedPreviousCheckpoint
            ? .passedPreviousCheckpoint
            : .insufficientData
    }

    /// Stage position of a stuck step. Explicit `stageOrdinal` wins; otherwise
    /// the checkpoint's array position (or declared ordinal) is used.
    static func stageOrdinal(
        for stuckStep: SessionStuckStep?,
        in session: ECIDHistorySession
    ) -> Int? {
        guard let stuckStep else { return nil }
        if let ordinal = stuckStep.stageOrdinal { return ordinal }
        let key = stuckStep.stableKey
        guard let index = session.checkpoints.firstIndex(where: {
            $0.stableKey == key
        }) else { return nil }
        return session.checkpoints[index].ordinal ?? index
    }

    private static func didPass(
        previousStuck: SessionStuckStep?,
        in current: ECIDHistorySession
    ) -> Bool {
        guard let previousStuck else { return false }
        let key = previousStuck.stableKey
        return current.checkpoints.contains {
            $0.result == .passed && $0.stableKey == key
        }
    }

    // MARK: Diagnostic delta

    private static func diagnosticDelta(
        previous: [DiagnosticMatchResult],
        current: [DiagnosticMatchResult]
    ) -> DiagnosticSuggestionDelta {
        let previousMatches = uniqueMatches(previous)
        let currentMatches = uniqueMatches(current)
        let previousIDs = Set(previousMatches.map(\.id))
        let currentIDs = Set(currentMatches.map(\.id))

        let addedMatches = currentMatches.filter { !previousIDs.contains($0.id) }
        let removedMatches = previousMatches.filter { !currentIDs.contains($0.id) }
        let retainedMatches = currentMatches.filter { previousIDs.contains($0.id) }

        let previousEntries = recommendationEntries(from: previousMatches)
        let currentEntries = recommendationEntries(from: currentMatches)
        let previousKeys = Set(previousEntries.map(\.stableKey))
        let currentKeys = Set(currentEntries.map(\.stableKey))

        let addedRecommendations = currentEntries
            .filter { !previousKeys.contains($0.stableKey) }
        let removedRecommendations = previousEntries
            .filter { !currentKeys.contains($0.stableKey) }

        let confidenceChanges = ruleConfidenceChanges(
            previousMatches: previousMatches,
            currentMatches: currentMatches)

        return DiagnosticSuggestionDelta(
            addedMatches: addedMatches,
            removedMatches: removedMatches,
            retainedMatches: retainedMatches,
            addedRecommendations: addedRecommendations,
            removedRecommendations: removedRecommendations,
            confidenceChanges: confidenceChanges)
    }

    /// Deduplicates by the schema's stable `DiagnosticMatchResult.id`
    /// (`ruleID:anchor`) and sorts deterministically.
    static func uniqueMatches(
        _ matches: [DiagnosticMatchResult]
    ) -> [DiagnosticMatchResult] {
        var seen = Set<String>()
        var result: [DiagnosticMatchResult] = []
        for match in matches.sorted(by: matchOrderedBefore)
        where seen.insert(match.id).inserted {
            result.append(match)
        }
        return result
    }

    private static func recommendationEntries(
        from matches: [DiagnosticMatchResult]
    ) -> [DiagnosticRecommendationEntry] {
        var seen = Set<String>()
        var entries: [DiagnosticRecommendationEntry] = []
        for match in matches {
            let sortedRecommendations = match.recommendations.sorted(
                by: recommendationOrderedBefore)
            for recommendation in sortedRecommendations {
                let entry = DiagnosticRecommendationEntry(
                    ruleID: match.ruleID,
                    module: match.module,
                    order: recommendation.order,
                    category: recommendation.category,
                    text: recommendation.text,
                    confidence: recommendation.confidence)
                guard seen.insert(entry.stableKey).inserted else { continue }
                entries.append(entry)
            }
        }
        entries.sort(by: entryOrderedBefore)
        return entries
    }

    private static func ruleConfidenceChanges(
        previousMatches: [DiagnosticMatchResult],
        currentMatches: [DiagnosticMatchResult]
    ) -> [DiagnosticRuleConfidenceChange] {
        let previousByRule = strongestConfidenceByRule(previousMatches)
        let currentByRule = strongestConfidenceByRule(currentMatches)
        return previousByRule.keys
            .filter { currentByRule[$0] != nil }
            .sorted()
            .compactMap { ruleID in
                guard let previous = previousByRule[ruleID],
                      let current = currentByRule[ruleID],
                      previous != current else { return nil }
                return DiagnosticRuleConfidenceChange(
                    ruleID: ruleID,
                    previous: previous,
                    current: current)
            }
    }

    private static func strongestConfidenceByRule(
        _ matches: [DiagnosticMatchResult]
    ) -> [String: DiagnosticConfidence] {
        var result: [String: DiagnosticConfidence] = [:]
        for match in matches {
            if let existing = result[match.ruleID],
               confidenceRank(existing) >= confidenceRank(match.confidence) {
                continue
            }
            result[match.ruleID] = match.confidence
        }
        return result
    }

    private static func confidenceRank(_ confidence: DiagnosticConfidence) -> Int {
        switch confidence {
        case .hardwareVerified: return 2
        case .commonDirection: return 1
        }
    }

    // MARK: Deterministic ordering

    static func matchOrderedBefore(
        _ lhs: DiagnosticMatchResult,
        _ rhs: DiagnosticMatchResult
    ) -> Bool {
        if lhs.ruleID != rhs.ruleID { return lhs.ruleID < rhs.ruleID }
        if lhs.anchor != rhs.anchor { return lhs.anchor < rhs.anchor }
        if lhs.module != rhs.module { return lhs.module < rhs.module }
        let leftLine = lhs.lineNumber ?? Int.max
        let rightLine = rhs.lineNumber ?? Int.max
        if leftLine != rightLine { return leftLine < rightLine }
        if lhs.matchedTrigger.rawValue != rhs.matchedTrigger.rawValue {
            return lhs.matchedTrigger.rawValue < rhs.matchedTrigger.rawValue
        }
        if lhs.confidence.rawValue != rhs.confidence.rawValue {
            return lhs.confidence.rawValue < rhs.confidence.rawValue
        }
        return recommendationSortKey(lhs.recommendations)
            < recommendationSortKey(rhs.recommendations)
    }

    private static func recommendationOrderedBefore(
        _ lhs: DiagnosticRecommendation,
        _ rhs: DiagnosticRecommendation
    ) -> Bool {
        if lhs.order != rhs.order { return lhs.order < rhs.order }
        if lhs.category != rhs.category { return lhs.category < rhs.category }
        if lhs.text != rhs.text { return lhs.text < rhs.text }
        return lhs.confidence.rawValue < rhs.confidence.rawValue
    }

    private static func entryOrderedBefore(
        _ lhs: DiagnosticRecommendationEntry,
        _ rhs: DiagnosticRecommendationEntry
    ) -> Bool {
        if lhs.ruleID != rhs.ruleID { return lhs.ruleID < rhs.ruleID }
        if lhs.module != rhs.module { return lhs.module < rhs.module }
        if lhs.order != rhs.order { return lhs.order < rhs.order }
        if lhs.category != rhs.category { return lhs.category < rhs.category }
        if lhs.text != rhs.text { return lhs.text < rhs.text }
        return lhs.confidence.rawValue < rhs.confidence.rawValue
    }

    private static func recommendationSortKey(
        _ recommendations: [DiagnosticRecommendation]
    ) -> String {
        recommendations
            .sorted(by: recommendationOrderedBefore)
            .map {
                [
                    String($0.order), $0.category, $0.text, $0.confidence.rawValue
                ].joined(separator: "\u{1F}")
            }
            .joined(separator: "\u{1E}")
    }
}
