import Foundation

// R11 B: ECID-keyed history aggregation and one-click redacted repair receipt.
//
// Privacy boundary:
// - A full normalized ECID is retained **only** as the internal aggregation key.
// - Every display/export projection of this file uses a masked tail (4 or 6 hex
//   digits) and never the canonical 16-digit value.
// - Legacy `DeepRestoreSessionRecord` values are read-only and do not contain a
//   full ECID (only a salted session fingerprint). They are never merged under a
//   guessed identity; they are reported as refusals instead.
//
// This file only reads existing history/note types. It does not modify evidence,
// does not touch the network, and does not change any existing source file.

// MARK: - Normalized identity

/// Internal ECID identity key. `canonicalHex` is the normalized 16-digit
/// uppercase form; `description`/`debugDescription` intentionally expose only
/// the masked tail so accidental logging cannot leak the full identifier.
struct ECIDHistoryIdentity: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    static let canonicalHexLength = 16
    static let defaultDisplayTailLength = 6
    static let compactDisplayTailLength = 4

    let canonicalHex: String

    /// Accepts canonical or loosely formatted hexadecimal ECID text
    /// (`0xAB12`, lower case, leading zeros, optional `ECID:` label).
    init?(raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.lowercased().hasPrefix("ecid") {
            text = String(text.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            if text.hasPrefix(":") || text.hasPrefix("=") {
                text.removeFirst()
            }
            text = text.trimmingCharacters(in: .whitespaces)
        }
        // Decimal ECID values are not auto-detected here: callers that have a
        // decimal value must convert it to canonical hexadecimal first. ECID
        // text in the product is hexadecimal, and guessing the radix would be
        // an unsafe identity merge.
        guard let value = ECIDIdentity(hex: text) else { return nil }
        self.canonicalHex = value.canonicalHex
    }

    /// Accepts only an already-normalized 1...16 digit hexadecimal form.
    init?(canonicalHex: String) {
        guard let value = ECIDIdentity(hex: canonicalHex) else { return nil }
        self.canonicalHex = value.canonicalHex
    }

    var canonicalDecimal: String {
        ECIDIdentity(hex: canonicalHex)?.canonicalDecimal ?? ""
    }

    /// Masked display form, e.g. `…A1B2C3`. The tail is bounded to 4...8
    /// digits so this helper can never render the complete 16-digit value.
    func masked(tailLength: Int = defaultDisplayTailLength) -> String {
        let bounded = max(4, min(8, tailLength))
        return "…" + canonicalHex.suffix(bounded)
    }

    var maskedTail4: String { masked(tailLength: Self.compactDisplayTailLength) }
    var maskedTail6: String { masked(tailLength: Self.defaultDisplayTailLength) }
    var maskedECID: String { maskedTail6 }

    /// Compatibility alias for callers that read "masked ECID" explicitly.
    func maskedECID(tailLength: Int = defaultDisplayTailLength) -> String {
        masked(tailLength: tailLength)
    }

    var description: String { maskedTail6 }
    var debugDescription: String { maskedTail6 }
}

extension ECIDHistoryIdentity: Codable {
    private enum CodingKeys: String, CodingKey {
        case canonicalHex
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode(String.self, forKey: .canonicalHex)
        guard let identity = ECIDHistoryIdentity(canonicalHex: raw) else {
            throw DecodingError.dataCorruptedError(
                forKey: .canonicalHex,
                in: container,
                debugDescription: "invalid canonical ECID")
        }
        self = identity
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(canonicalHex, forKey: .canonicalHex)
    }
}

// MARK: - Board identity

/// CPID/BDID/model identity for one session. Used only for grouping/display;
/// it is not a replacement for the ECID identity key.
struct BoardHistoryIdentity: Codable, Hashable, Sendable {
    let cpid: String?
    let bdid: String?
    let model: String?

    init(cpid: String? = nil, bdid: String? = nil, model: String? = nil) {
        self.cpid = Self.normalizedHex(cpid)
        self.bdid = Self.normalizedHex(bdid)
        let trimmedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.model = trimmedModel.isEmpty ? nil : trimmedModel
    }

    var isEmpty: Bool { cpid == nil && bdid == nil && model == nil }

    var displayText: String {
        var parts: [String] = []
        if let model, !model.isEmpty { parts.append(model) }
        if let cpid { parts.append("CPID " + cpid) }
        if let bdid { parts.append("BDID " + bdid) }
        return parts.isEmpty ? "board unknown" : parts.joined(separator: " · ")
    }

    private static func normalizedHex(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.lowercased().hasPrefix("0x") { text = String(text.dropFirst(2)) }
        guard !text.isEmpty,
              text.count <= 8,
              text.allSatisfy({ $0.isHexDigit }),
              let value = UInt64(text, radix: 16) else {
            return nil
        }
        return String(format: "0x%04llX", value)
    }
}

// MARK: - Session outcome / checkpoints

enum SessionRestoreOutcome: String, Codable, Sendable, Equatable, CaseIterable {
    case success
    case failure
    case interrupted
    case unknown

    init(deviceResult: String?) {
        switch deviceResult?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() {
        case "success", "successful", "succeeded":
            self = .success
        case "failure", "failed", "fail":
            self = .failure
        case "interrupted", "interrupt", "cancelled", "canceled":
            self = .interrupted
        default:
            self = .unknown
        }
    }

    var isSuccess: Bool { self == .success }

    var displayText: String { rawValue }
}

enum SessionCheckpointResult: String, Codable, Sendable, Equatable {
    case passed
    case failed
    case stalled
    case observed
}

/// One observed checkpoint in a session's stage trail. `ordinal` is the
/// caller-declared stage position; when nil, the array position is used.
struct SessionCheckpoint: Codable, Hashable, Sendable, Identifiable {
    let checkpointID: String?
    let name: String?
    let module: String?
    let result: SessionCheckpointResult
    let ordinal: Int?

    init(
        checkpointID: String? = nil,
        name: String? = nil,
        module: String? = nil,
        result: SessionCheckpointResult = .observed,
        ordinal: Int? = nil
    ) {
        self.checkpointID = Self.normalizedOptional(checkpointID)
        self.name = Self.normalizedOptional(name)
        self.module = Self.normalizedOptional(module)
        self.result = result
        self.ordinal = ordinal
    }

    var id: String {
        "\(checkpointID ?? name ?? displayText)#\(ordinal.map(String.init) ?? "?")"
    }

    var normalizedCheckpointID: String? {
        checkpointID?.uppercased()
    }

    var displayText: String {
        Self.displayText(checkpointID: checkpointID, name: name, module: module)
    }

    /// Stable cross-session key. Checkpoint IDs win over names, because the
    /// same display name can be reused by different stages.
    var stableKey: String {
        if let normalizedCheckpointID {
            return "id:" + normalizedCheckpointID
        }
        if let name = name?.lowercased(), !name.isEmpty {
            return "name:" + name
        }
        return "step:" + displayText.lowercased()
    }

    static func displayText(
        checkpointID: String?,
        name: String?,
        module: String? = nil
    ) -> String {
        let id = normalizedOptional(checkpointID)
        let label = normalizedOptional(name)
        if let id, let label { return "\(id) (\(label))" }
        if let id { return id }
        if let label { return label }
        if let module = normalizedOptional(module) { return module }
        return ""
    }

    static func normalizedOptional(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

enum SessionStuckStepSource: String, Codable, Sendable, Equatable {
    case checkpointFailure = "checkpoint_failure"
    case leafStall = "leaf_stall"
    case restoreFailure = "restore_failure"
    case unknown
}

/// The step where a session stopped making progress. Missing fields are
/// tolerated: display falls back to whatever identity text is available.
struct SessionStuckStep: Codable, Hashable, Sendable {
    let step: String
    let checkpointID: String?
    let name: String?
    let module: String?
    let stageOrdinal: Int?
    let source: SessionStuckStepSource

    init(
        step: String? = nil,
        checkpointID: String? = nil,
        name: String? = nil,
        module: String? = nil,
        stageOrdinal: Int? = nil,
        source: SessionStuckStepSource = .unknown
    ) {
        let explicit = step?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let derived = SessionCheckpoint.displayText(
            checkpointID: checkpointID,
            name: name,
            module: module)
        let display = explicit.isEmpty ? derived : explicit
        self.step = display.isEmpty ? "unidentified step" : display
        self.checkpointID = SessionCheckpoint.normalizedOptional(checkpointID)
        self.name = SessionCheckpoint.normalizedOptional(name)
        self.module = SessionCheckpoint.normalizedOptional(module)
        self.stageOrdinal = stageOrdinal
        self.source = source
    }

    init(checkpoint: SessionCheckpoint, source: SessionStuckStepSource) {
        self.init(
            step: checkpoint.displayText,
            checkpointID: checkpoint.checkpointID,
            name: checkpoint.name,
            module: checkpoint.module,
            stageOrdinal: checkpoint.ordinal,
            source: source)
    }

    var displayText: String { step }

    var normalizedCheckpointID: String? {
        checkpointID?.uppercased()
    }

    var stableKey: String {
        if let normalizedCheckpointID {
            return "id:" + normalizedCheckpointID
        }
        if let name = name?.lowercased(), !name.isEmpty {
            return "name:" + name
        }
        return "step:" + step.lowercased()
    }
}

// MARK: - Session summary

enum ECIDHistoryIdentityIssue: String, Codable, Sendable, Equatable {
    /// Existing read-only history record: no full ECID is recoverable.
    case readOnlyLegacy = "read_only_legacy"
    case missingECID = "missing_ecid"
    case malformedECID = "malformed_ecid"
}

enum ECIDHistorySessionSource: String, Codable, Sendable, Equatable {
    case liveDeepRestore = "live_deep_restore"
    case importedDeepRestore = "imported_deep_restore"
    case legacyHistoryReadOnly = "legacy_history_read_only"
}

/// Codable, display-safe summary of one deep diagnostic session. The full
/// ECID lives only in `identity`; every text projection uses `maskedECID`.
struct ECIDHistorySession: Codable, Equatable, Sendable,
    Identifiable, CustomStringConvertible {
    let sessionID: String
    let source: ECIDHistorySessionSource
    let identity: ECIDHistoryIdentity?
    let identityIssue: ECIDHistoryIdentityIssue?
    let startedAt: Date?
    let finishedAt: Date?
    let board: BoardHistoryIdentity?
    let ipswName: String?
    let outcome: SessionRestoreOutcome
    let stuckStep: SessionStuckStep?
    let checkpoints: [SessionCheckpoint]
    let diagnosticMatches: [DiagnosticMatchResult]
    let note: String?
    /// Internal only. Never rendered by this file or by `RepairReceipt`.
    let deviceSerialNumber: String?

    var id: String { sessionID }

    var maskedECID: String {
        identity?.maskedTail6 ?? "unavailable"
    }

    var isReadOnlyLegacy: Bool {
        source == .legacyHistoryReadOnly || identityIssue == .readOnlyLegacy
    }

    var effectiveTimestamp: Date? {
        startedAt ?? finishedAt
    }

    var displayLabel: String {
        let model = board?.model ?? "unknown model"
        return "\(model) · ECID \(maskedECID)"
    }

    var description: String {
        "ECIDHistorySession(id: \(sessionID), ecid: \(maskedECID), outcome: \(outcome.rawValue))"
    }

    init(
        sessionID: String,
        source: ECIDHistorySessionSource = .liveDeepRestore,
        identity: ECIDHistoryIdentity? = nil,
        identityIssue: ECIDHistoryIdentityIssue? = nil,
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        board: BoardHistoryIdentity? = nil,
        ipswName: String? = nil,
        outcome: SessionRestoreOutcome = .unknown,
        stuckStep: SessionStuckStep? = nil,
        checkpoints: [SessionCheckpoint] = [],
        diagnosticMatches: [DiagnosticMatchResult] = [],
        note: String? = nil,
        deviceSerialNumber: String? = nil
    ) {
        self.sessionID = sessionID
        self.source = source
        self.identity = identity
        self.identityIssue = identityIssue ?? (identity == nil ? .missingECID : nil)
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.board = board
        let trimmedIPSW = ipswName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.ipswName = trimmedIPSW.isEmpty ? nil : trimmedIPSW
        self.outcome = outcome
        self.stuckStep = stuckStep
        self.checkpoints = checkpoints
        self.diagnosticMatches = diagnosticMatches
        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.note = trimmedNote.isEmpty ? nil : note
        let trimmedSerial = deviceSerialNumber?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.deviceSerialNumber = trimmedSerial.isEmpty ? nil : trimmedSerial
    }

    /// Immutable copy with a note attached (used by the note-store adapter).
    func withNote(_ note: String?) -> ECIDHistorySession {
        ECIDHistorySession(
            sessionID: sessionID,
            source: source,
            identity: identity,
            identityIssue: identityIssue,
            startedAt: startedAt,
            finishedAt: finishedAt,
            board: board,
            ipswName: ipswName,
            outcome: outcome,
            stuckStep: stuckStep,
            checkpoints: checkpoints,
            diagnosticMatches: diagnosticMatches,
            note: note,
            deviceSerialNumber: deviceSerialNumber)
    }

    /// Deterministic oldest-to-newest order. Missing timestamps sort last and
    /// session IDs break ties so equal timestamps never reorder run to run.
    static func timelineAscending(
        _ lhs: ECIDHistorySession,
        _ rhs: ECIDHistorySession
    ) -> Bool {
        switch (lhs.effectiveTimestamp, rhs.effectiveTimestamp) {
        case let (left?, right?):
            if left != right { return left < right }
        case (nil, .some):
            return false
        case (.some, nil):
            return true
        case (nil, nil):
            break
        }
        return lhs.sessionID < rhs.sessionID
    }
}

// MARK: - Adapters for existing read-only data

/// Best-effort extraction from the already-rendered diagnostic brief. This is
/// display data only: the brief is derived evidence and the raw log remains
/// authoritative. Absence of a match simply yields `nil`.
enum ECIDHistoryBriefParser {
    static func model(in briefText: String?) -> String? {
        guard let briefText, !briefText.isEmpty else { return nil }
        let patterns = [
            #"机型:\s*`([^`]+)`"#,
            #"Model:\s*`([^`]+)`"#
        ]
        for pattern in patterns {
            if let value = firstCapture(pattern, in: briefText) {
                return value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    static func failureCheckpoint(in briefText: String?) -> SessionStuckStep? {
        guard let briefText, !briefText.isEmpty else { return nil }
        let patterns = [
            #"第一失败 checkpoint:\s*`([^`]+)`"#,
            #"First failing checkpoint:\s*`([^`]+)`"#
        ]
        for pattern in patterns {
            guard let raw = firstCapture(pattern, in: briefText) else { continue }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let parts = checkpointParts(text)
            return SessionStuckStep(
                step: text,
                checkpointID: parts.id,
                name: parts.name,
                source: .checkpointFailure)
        }
        return nil
    }

    /// Parses the common `0x1308 (update_madea)` shape.
    static func checkpointParts(_ text: String) -> (id: String?, name: String?) {
        let pattern = #"^\s*(0x[0-9A-Fa-f]+)\s*\(([^)]+)\)\s*$"#
        if let capture = captureGroups(pattern, in: text), capture.count >= 2 {
            return (capture[0], capture[1])
        }
        if let capture = captureGroups(#"^\s*(0x[0-9A-Fa-f]+)\s*$"#, in: text),
           let id = capture.first {
            return (id, nil)
        }
        return (nil, text.isEmpty ? nil : text)
    }

    private static func firstCapture(_ pattern: String, in text: String) -> String? {
        captureGroups(pattern, in: text)?.first
    }

    private static func captureGroups(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else {
            return nil
        }
        var values: [String] = []
        for group in 1..<match.numberOfRanges {
            guard let groupRange = Range(match.range(at: group), in: text) else {
                return nil
            }
            values.append(String(text[groupRange]))
        }
        return values
    }
}

extension ECIDHistorySession {
    /// Adapter from the existing read-only `DeepRestoreHistory` record.
    ///
    /// The record has no full ECID (only a salted fingerprint), so a call with
    /// `ecidCanonicalHex == nil` is intentionally marked read-only legacy and
    /// will be refused by the aggregator. A caller that can authoritatively
    /// supply the ECID (for example from the live device identity) passes it
    /// here; otherwise the record is never merged under a guessed identity.
    init(
        record: DeepRestoreSessionRecord,
        ecidCanonicalHex: String? = nil,
        deviceSerialNumber: String? = nil,
        model: String? = nil,
        stuckStep: SessionStuckStep? = nil,
        checkpoints: [SessionCheckpoint] = [],
        diagnosticMatches: [DiagnosticMatchResult] = [],
        note: String? = nil
    ) {
        let suppliedECID = ecidCanonicalHex?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasSuppliedECID = !suppliedECID.isEmpty
        let identity = hasSuppliedECID
            ? ECIDHistoryIdentity(raw: suppliedECID)
            : nil
        let resolvedModel = model ?? ECIDHistoryBriefParser.model(in: record.briefText)
        let resolvedBoard = BoardHistoryIdentity(
            cpid: record.cpid,
            bdid: record.bdid,
            model: resolvedModel)
        let parsedStuck = stuckStep
            ?? ECIDHistoryBriefParser.failureCheckpoint(in: record.briefText)
            ?? Self.inferredStuckStep(from: checkpoints)

        self.init(
            sessionID: record.id,
            source: hasSuppliedECID ? .importedDeepRestore : .legacyHistoryReadOnly,
            identity: identity,
            identityIssue: hasSuppliedECID
                ? (identity == nil ? .malformedECID : nil)
                : .readOnlyLegacy,
            startedAt: record.startedAt,
            finishedAt: record.finishedAt,
            board: resolvedBoard.isEmpty ? nil : resolvedBoard,
            ipswName: record.ipswName,
            outcome: SessionRestoreOutcome(deviceResult: record.deviceResult),
            stuckStep: parsedStuck,
            checkpoints: checkpoints,
            diagnosticMatches: diagnosticMatches,
            note: note,
            deviceSerialNumber: deviceSerialNumber)
    }

    private static func inferredStuckStep(
        from checkpoints: [SessionCheckpoint]
    ) -> SessionStuckStep? {
        guard let checkpoint = checkpoints.last(where: {
            $0.result == .failed || $0.result == .stalled
        }) else { return nil }
        return SessionStuckStep(
            checkpoint: checkpoint,
            source: checkpoint.result == .stalled ? .leafStall : .checkpointFailure)
    }
}

extension DeepRestoreSessionRecord {
    /// Convenience adapter; see `ECIDHistorySession.init(record:...)`.
    func ecidHistorySession(
        ecidCanonicalHex: String? = nil,
        deviceSerialNumber: String? = nil,
        model: String? = nil,
        stuckStep: SessionStuckStep? = nil,
        checkpoints: [SessionCheckpoint] = [],
        diagnosticMatches: [DiagnosticMatchResult] = [],
        note: String? = nil
    ) -> ECIDHistorySession {
        ECIDHistorySession(
            record: self,
            ecidCanonicalHex: ecidCanonicalHex,
            deviceSerialNumber: deviceSerialNumber,
            model: model,
            stuckStep: stuckStep,
            checkpoints: checkpoints,
            diagnosticMatches: diagnosticMatches,
            note: note)
    }
}

// MARK: - Aggregation result

enum ECIDHistoryRefusalReason: String, Codable, Sendable, Equatable {
    case readOnlyLegacy = "read_only_legacy"
    case missingECID = "missing_ecid"
    case malformedECID = "malformed_ecid"
    case ambiguousIdentity = "ambiguous_identity"
    case invalidSessionIdentifier = "invalid_session_identifier"
}

struct ECIDHistoryRefusal: Codable, Equatable, Sendable {
    let sessionID: String
    let reason: ECIDHistoryRefusalReason
}

/// All sessions for one normalized ECID. `sessions` is oldest-to-newest and
/// may contain many sessions for the same board (the normal repair history).
struct ECIDHistoryAggregate: Codable, Equatable, Sendable,
    CustomStringConvertible {
    let identity: ECIDHistoryIdentity
    let sessions: [ECIDHistorySession]

    var maskedECID: String { identity.maskedTail6 }
    var maskedTail4: String { identity.maskedTail4 }
    var sessionCount: Int { sessions.count }
    var firstSession: ECIDHistorySession? { sessions.first }
    var latestSession: ECIDHistorySession? { sessions.last }
    var latestOutcome: SessionRestoreOutcome? { sessions.last?.outcome }

    var boards: [BoardHistoryIdentity] {
        let unique = Set(sessions.compactMap(\.board))
        return unique.sorted { $0.displayText < $1.displayText }
    }

    var displayLabel: String {
        let model = latestSession?.board?.model
            ?? boards.first?.model
            ?? "unknown model"
        return "\(model) · ECID \(maskedECID)"
    }

    var description: String {
        "ECIDHistoryAggregate(ecid: \(maskedECID), sessions: \(sessions.count))"
    }

    func sessions(forBoard board: BoardHistoryIdentity) -> [ECIDHistorySession] {
        sessions.filter { $0.board == board }
    }
}

struct ECIDHistoryAggregation: Codable, Equatable, Sendable {
    /// Sorted by latest activity (newest aggregate first), then by normalized
    /// identity so equal timestamps are deterministic.
    let aggregates: [ECIDHistoryAggregate]
    let refusals: [ECIDHistoryRefusal]

    var isEmpty: Bool { aggregates.isEmpty && refusals.isEmpty }
    var refusedSessionIDs: [String] { refusals.map(\.sessionID) }

    func aggregate(for identity: ECIDHistoryIdentity) -> ECIDHistoryAggregate? {
        aggregates.first { $0.identity == identity }
    }
}

// MARK: - Aggregator

enum ECIDHistoryAggregator {
    /// Groups deep diagnostic sessions by normalized ECID.
    ///
    /// Refusal is deliberate and fail-closed:
    /// - read-only legacy records (no full ECID) are never merged;
    /// - malformed/missing ECIDs are never guessed;
    /// - duplicate session identifiers with conflicting identity data are
    ///   treated as ambiguous instead of being double-counted or merged.
    static func aggregate(_ sessions: [ECIDHistorySession]) -> ECIDHistoryAggregation {
        guard !sessions.isEmpty else {
            return ECIDHistoryAggregation(aggregates: [], refusals: [])
        }

        let orderedInput = sessions.sorted {
            if $0.sessionID != $1.sessionID { return $0.sessionID < $1.sessionID }
            return $0.source.rawValue < $1.source.rawValue
        }
        let countsByID = Dictionary(grouping: orderedInput, by: \.sessionID)
            .mapValues(\.count)

        var refusals: [ECIDHistoryRefusal] = []
        var accepted: [ECIDHistorySession] = []

        for session in orderedInput {
            if !DeepRestoreRecordIdentifier.isValidSessionID(session.sessionID) {
                refusals.append(ECIDHistoryRefusal(
                    sessionID: session.sessionID,
                    reason: .invalidSessionIdentifier))
                continue
            }
            if (countsByID[session.sessionID] ?? 0) > 1 {
                refusals.append(ECIDHistoryRefusal(
                    sessionID: session.sessionID,
                    reason: .ambiguousIdentity))
                continue
            }
            switch session.identityIssue {
            case .readOnlyLegacy:
                refusals.append(ECIDHistoryRefusal(
                    sessionID: session.sessionID,
                    reason: .readOnlyLegacy))
            case .malformedECID:
                refusals.append(ECIDHistoryRefusal(
                    sessionID: session.sessionID,
                    reason: .malformedECID))
            case .missingECID:
                refusals.append(ECIDHistoryRefusal(
                    sessionID: session.sessionID,
                    reason: .missingECID))
            case nil:
                if session.source == .legacyHistoryReadOnly {
                    refusals.append(ECIDHistoryRefusal(
                        sessionID: session.sessionID,
                        reason: .readOnlyLegacy))
                } else if let identity = session.identity {
                    _ = identity // full value stays the internal key only
                    accepted.append(session)
                } else {
                    refusals.append(ECIDHistoryRefusal(
                        sessionID: session.sessionID,
                        reason: .missingECID))
                }
            }
        }

        var grouped: [ECIDHistoryIdentity: [ECIDHistorySession]] = [:]
        for session in accepted {
            guard let identity = session.identity else { continue }
            grouped[identity, default: []].append(session)
        }

        let aggregates: [ECIDHistoryAggregate] = grouped.map { identity, group in
            ECIDHistoryAggregate(
                identity: identity,
                sessions: group.sorted(by: ECIDHistorySession.timelineAscending))
        }
        .sorted { lhs, rhs in
            let leftDate = lhs.latestSession?.effectiveTimestamp ?? .distantPast
            let rightDate = rhs.latestSession?.effectiveTimestamp ?? .distantPast
            if leftDate != rightDate { return leftDate > rightDate }
            return lhs.identity.canonicalHex < rhs.identity.canonicalHex
        }

        refusals.sort {
            if $0.sessionID != $1.sessionID { return $0.sessionID < $1.sessionID }
            return $0.reason.rawValue < $1.reason.rawValue
        }
        return ECIDHistoryAggregation(aggregates: aggregates, refusals: refusals)
    }

    /// Adapter for the existing `DeepRestoreHistoryStore` records. Records are
    /// read-only and carry no full ECID, so they are attached as explicit
    /// refusals unless the caller supplies an authoritative ECID per record.
    static func aggregate(
        records: [DeepRestoreSessionRecord],
        ecidBySessionID: [String: String] = [:],
        serialBySessionID: [String: String] = [:],
        notesBySessionID: [String: String] = [:],
        matchesBySessionID: [String: [DiagnosticMatchResult]] = [:],
        checkpointsBySessionID: [String: [SessionCheckpoint]] = [:]
    ) -> ECIDHistoryAggregation {
        let sessions = records.map { record in
            record.ecidHistorySession(
                ecidCanonicalHex: ecidBySessionID[record.id],
                deviceSerialNumber: serialBySessionID[record.id],
                checkpoints: checkpointsBySessionID[record.id] ?? [],
                diagnosticMatches: matchesBySessionID[record.id] ?? [],
                note: notesBySessionID[record.id])
        }
        return aggregate(sessions)
    }

    /// Best-effort note-store adapter. A missing/unreadable note is ignored
    /// (the note store is read-only here and never modified by aggregation).
    static func noteTexts(
        from store: DeepRecordNoteStore,
        sessionIDs: [String]
    ) -> [String: String] {
        var notes: [String: String] = [:]
        for sessionID in sessionIDs {
            guard let note = (try? store.readNote(sessionID: sessionID)) ?? nil,
                  !note.isEmpty else { continue }
            notes[sessionID] = note
        }
        return notes
    }

    static func attachingNotes(
        _ notes: [String: String],
        to sessions: [ECIDHistorySession]
    ) -> [ECIDHistorySession] {
        sessions.map { session in
            guard let note = notes[session.sessionID] else { return session }
            return session.withNote(note)
        }
    }
}

// MARK: - Redacted repair receipt

/// One-click redacted repair receipt. Every field is scrubbed before it is
/// stored here: full ECID / serial / user names / absolute personal paths
/// never enter the receipt model or its rendered text.
struct RepairReceipt: Codable, Equatable, Sendable {
    static let maximumNotesCharacters = 2_000

    let model: String
    let maskedECID: String
    let failureCheckpoint: String?
    let notes: String?
    let finalRestoreOutcome: String

    /// Deterministic, copy/export-friendly single string. No timestamp, host
    /// name, home path, serial, or full ECID is included.
    func redactedReceipt() -> String {
        let safeModel = RepairReceiptRedactor.scrub(model, secrets: [])
        let safeCheckpoint = failureCheckpoint.map {
            RepairReceiptRedactor.scrub($0, secrets: [])
        }
        let safeNotes = notes.map {
            RepairReceiptRedactor.scrub($0, secrets: [])
        }
        let safeMasked = Self.normalizedMaskedECID(maskedECID)
        let safeOutcome = RepairReceiptRedactor.scrub(
            finalRestoreOutcome,
            secrets: [])
        return [
            "MRA Repair Receipt",
            "Model: \(safeModel)",
            "ECID: \(safeMasked)",
            "Failure checkpoint: \(safeCheckpoint ?? "none")",
            "Final restore outcome: \(safeOutcome)",
            "Notes: \(safeNotes ?? "none")"
        ].joined(separator: "\n")
    }

    var copyText: String { redactedReceipt() }
    var exportText: String { redactedReceipt() }

    static func make(
        session: ECIDHistorySession,
        notes: String? = nil,
        additionalSensitiveValues: [String] = []
    ) -> RepairReceipt {
        let secrets = sensitiveValues(for: session)
            + additionalSensitiveValues
        let rawNotes = notes ?? session.note
        let sanitizedNotes: String? = {
            guard let rawNotes else { return nil }
            let scrubbed = RepairReceiptRedactor.scrub(rawNotes, secrets: secrets)
            guard !scrubbed.isEmpty else { return nil }
            return truncate(scrubbed, to: maximumNotesCharacters)
        }()
        let checkpoint = session.stuckStep?.displayText
        return RepairReceipt(
            model: RepairReceiptRedactor.scrub(
                session.board?.model ?? "unknown model",
                secrets: secrets),
            maskedECID: session.identity?.maskedTail6 ?? "unavailable",
            failureCheckpoint: checkpoint.map {
                RepairReceiptRedactor.scrub($0, secrets: secrets)
            },
            notes: sanitizedNotes,
            finalRestoreOutcome: session.outcome.rawValue)
    }

    static func make(
        aggregate: ECIDHistoryAggregate,
        notes: String? = nil,
        additionalSensitiveValues: [String] = []
    ) -> RepairReceipt? {
        guard let latest = aggregate.latestSession else { return nil }
        return make(
            session: latest,
            notes: notes ?? latest.note,
            additionalSensitiveValues: additionalSensitiveValues)
    }

    /// One-call convenience for UI copy buttons.
    static func redactedReceipt(
        for session: ECIDHistorySession,
        notes: String? = nil,
        additionalSensitiveValues: [String] = []
    ) -> String {
        make(
            session: session,
            notes: notes,
            additionalSensitiveValues: additionalSensitiveValues).redactedReceipt()
    }

    private static func sensitiveValues(
        for session: ECIDHistorySession
    ) -> [String] {
        var values: [String] = []
        if let identity = session.identity {
            values.append(contentsOf: DeepRestorePrivacy.canonicalForms(
                ecidCanonicalHex: identity.canonicalHex))
        }
        if let serial = session.deviceSerialNumber {
            values.append(serial)
            values.append(serial.uppercased())
            values.append(serial.lowercased())
        }
        values.append(contentsOf: RepairReceiptRedactor.userNames())
        return Array(Set(values)).sorted { $0.count > $1.count }
    }

    private static func truncate(_ text: String, to limit: Int) -> String {
        guard limit > 0, text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }

    /// Rejects anything that is not the displayed `…Tail` form, so a manually
    /// constructed receipt cannot render a full ECID even if a caller passes
    /// one by mistake.
    private static func normalizedMaskedECID(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("…") else { return "unavailable" }
        let tail = trimmed.dropFirst()
        guard (4...8).contains(tail.count),
              tail.allSatisfy({ $0.isHexDigit }) else {
            return "unavailable"
        }
        return trimmed
    }
}

/// Defense-in-depth text scrubber for receipt display fields.
enum RepairReceiptRedactor {
    static func userNames() -> [String] {
        var names: [String] = []
        let current = NSUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty { names.append(current) }
        let homeName = FileManager.default.homeDirectoryForCurrentUser
            .lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !homeName.isEmpty { names.append(homeName) }
        return Array(Set(names)).sorted()
    }

    static func scrub(_ text: String, secrets: [String]) -> String {
        var value = text
        // Known values first (longest form first), so a shorter decimal form
        // cannot split a longer hexadecimal form.
        let known = Set(
            secrets
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.count >= 4 })
        for secret in known.sorted(by: { $0.count > $1.count }) {
            value = value.replacingOccurrences(of: secret, with: "[REDACTED]")
        }

        // Labeled ECIDs and complete identity tokens.
        value = replace(
            #"(?i)\bECID\s*[:=]\s*0x?[0-9A-Fa-f]{4,}"#,
            in: value,
            with: "ECID=[REDACTED]")
        value = replace(
            #"\b[0-9A-Fa-f]{12,64}\b"#,
            in: value,
            with: "[device id]")
        value = replace(
            #"(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b"#,
            in: value,
            with: "[device id]")

        // URLs before absolute-path handling, so `https://` is not mangled
        // into a bogus path.
        value = replace(
            #"(?i)\b(?:https?|file)://[^\s"'`<>]+"#,
            in: value,
            with: "[link]")
        value = replace(
            #"(?i)(?:/Users|/home)/[^\n\r;"'`<>]*"#,
            in: value,
            with: "[personal path]")
        value = replace(
            #"(?i)[A-Za-z]:\\[^\n\r;"'`<>]*"#,
            in: value,
            with: "[personal path]")
        value = replace(
            #"~[A-Za-z0-9._-]*/[^\n\r;"'`<>]*"#,
            in: value,
            with: "[personal path]")
        value = replace(
            #"(?<![\w:"'`])/(?:[A-Za-z0-9._-]+/)+[A-Za-z0-9._-]+"#,
            in: value,
            with: "[path]")
        value = replace(
            #"\b[\w.+-]+@[\w-]+\.[\w.-]+\b"#,
            in: value,
            with: "[email]")

        // Conservative Apple-serial shape: 10-12 upper-case letters/digits
        // containing at least one letter and one digit.
        value = replace(
            #"\b(?=[A-Z0-9]{10,12}\b)(?=[A-Z0-9]*\d)(?=[A-Z0-9]*[A-Z])[A-Z0-9]{10,12}\b"#,
            in: value,
            with: "[serial]")

        for name in userNames() where name.count >= 3 {
            let escaped = NSRegularExpression.escapedPattern(for: name)
            value = replace(
                "(?i)(?<![A-Za-z0-9._-])\(escaped)(?![A-Za-z0-9._-])",
                in: value,
                with: "[user]")
        }
        return value
    }

    private static func replace(
        _ pattern: String,
        in text: String,
        with replacement: String
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(
            in: text,
            options: [],
            range: range,
            withTemplate: replacement)
    }
}
