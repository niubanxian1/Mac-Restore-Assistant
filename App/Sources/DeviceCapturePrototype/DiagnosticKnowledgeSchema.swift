import Foundation

// R11 frozen shared schema. A (knowledge engine) and B (history/diff) both
// import these types. Schema version 1 is immutable for this release; agents may
// add extensions in their own files but must not change these fields.

enum DiagnosticConfidence: String, Codable, Equatable, Sendable {
    case hardwareVerified = "hardware_verified"
    case commonDirection = "common_direction"
}

enum DiagnosticTriggerKind: String, Codable, Equatable, Sendable {
    case logRegex = "log_regex"
    case leafStall = "leaf_stall"
}

struct DiagnosticTrigger: Codable, Equatable, Sendable {
    let kind: DiagnosticTriggerKind
    /// Regex matched against a raw log line for `.logRegex`.
    let regex: String?
    /// Leaf/module name for `.leafStall`; nil means any silent leaf.
    let leafStep: String?
    /// Minimum silent residency in seconds for `.leafStall`.
    let minimumSilenceSeconds: Double?

    init(
        kind: DiagnosticTriggerKind,
        regex: String? = nil,
        leafStep: String? = nil,
        minimumSilenceSeconds: Double? = nil
    ) {
        self.kind = kind
        self.regex = regex
        self.leafStep = leafStep
        self.minimumSilenceSeconds = minimumSilenceSeconds
    }
}

struct DiagnosticRecommendation: Codable, Equatable, Sendable, Identifiable {
    let order: Int
    let category: String
    let text: String
    let confidence: DiagnosticConfidence

    var id: Int { order }
}

struct DiagnosticRule: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let module: String
    let chipFamily: String?
    let triggers: [DiagnosticTrigger]
    let recommendations: [DiagnosticRecommendation]
    let confidence: DiagnosticConfidence
    let notes: String?
    let enabled: Bool?

    init(
        id: String,
        module: String,
        chipFamily: String? = nil,
        triggers: [DiagnosticTrigger],
        recommendations: [DiagnosticRecommendation],
        confidence: DiagnosticConfidence,
        notes: String? = nil,
        enabled: Bool? = nil
    ) {
        self.id = id
        self.module = module
        self.chipFamily = chipFamily
        self.triggers = triggers
        self.recommendations = recommendations
        self.confidence = confidence
        self.notes = notes
        self.enabled = enabled
    }
}

struct DiagnosticRuleFile: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let rules: [DiagnosticRule]
}

struct DiagnosticMatchResult: Codable, Equatable, Sendable, Identifiable {
    let ruleID: String
    let module: String
    let matchedTrigger: DiagnosticTriggerKind
    let lineNumber: Int?
    let anchor: String
    let confidence: DiagnosticConfidence
    let recommendations: [DiagnosticRecommendation]
    let ruleNotes: String?

    var id: String { ruleID + ":" + anchor }

    init(
        ruleID: String,
        module: String,
        matchedTrigger: DiagnosticTriggerKind,
        lineNumber: Int?,
        anchor: String,
        confidence: DiagnosticConfidence,
        recommendations: [DiagnosticRecommendation],
        ruleNotes: String? = nil
    ) {
        self.ruleID = ruleID
        self.module = module
        self.matchedTrigger = matchedTrigger
        self.lineNumber = lineNumber
        self.anchor = anchor
        self.confidence = confidence
        self.recommendations = recommendations
        self.ruleNotes = ruleNotes
    }
}

enum DiagnosticKnowledgeSchema {
    static let currentVersion = 1

    static func decodeRuleFile(_ data: Data) throws -> DiagnosticRuleFile {
        let file = try JSONDecoder().decode(DiagnosticRuleFile.self, from: data)
        guard file.schemaVersion == currentVersion else {
            throw SchemaError.unsupportedVersion(file.schemaVersion)
        }
        return file
    }

    static func encodeRuleFile(_ file: DiagnosticRuleFile) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(file)
    }

    enum SchemaError: LocalizedError, Equatable {
        case unsupportedVersion(Int)
        var errorDescription: String? {
            switch self {
            case .unsupportedVersion(let version):
                return "diagnostic schema version \(version) is not supported"
            }
        }
    }
}
