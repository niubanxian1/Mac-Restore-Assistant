import Foundation

// R11 data-driven diagnostic rule engine.
//
// All diagnostic knowledge lives in `diagnostic-rules.json` (built in) and in
// an optional user file at `~/Library/Application Support/MRA/CustomDiagnosticRules.json`.
// This file contains no rule literals: it loads, validates, persists and matches
// rules described by the frozen `DiagnosticKnowledgeSchema` types only.

/// One raw log line together with its 1-based line number in the original log.
struct DiagnosticLogLine: Equatable, Sendable {
    let number: Int
    let text: String

    init(number: Int, text: String) {
        self.number = number
        self.text = text
    }
}

/// Current leaf/updater step and how long it has been silent.
struct LeafStallContext: Equatable, Sendable {
    let leafStep: String
    let silentSeconds: Double

    init(leafStep: String, silentSeconds: Double) {
        self.leafStep = leafStep
        self.silentSeconds = silentSeconds
    }
}

/// A non-fatal problem found while loading, validating or saving rule files.
/// The engine always keeps working: issues are reported for the UI and the
/// built-in rule set is never dropped because a user file is invalid.
struct DiagnosticRuleLoadIssue: Equatable, Sendable {
    enum Scope: String, Equatable, Sendable {
        case builtIn
        case user
    }

    let scope: Scope
    let message: String
}

/// Errors thrown by validated custom-rule mutations.
enum DiagnosticRuleStoreError: LocalizedError, Equatable {
    case invalidRule(id: String, reason: String)
    case duplicateRuleID(String)
    case unknownRuleID(String)
    case notCustomRule(String)
    case cannotPersistUserRules(String)

    var errorDescription: String? {
        switch self {
        case .invalidRule(let id, let reason):
            return "诊断规则 \(id) 无效：\(reason)"
        case .duplicateRuleID(let id):
            return "诊断规则 ID 已存在：\(id)"
        case .unknownRuleID(let id):
            return "诊断规则不存在：\(id)"
        case .notCustomRule(let id):
            return "内置诊断规则不能直接删除，请用同 ID 自定义规则覆盖或禁用：\(id)"
        case .cannotPersistUserRules(let reason):
            return "自定义诊断规则保存失败：\(reason)"
        }
    }
}

/// Loads built-in rules plus an optional user override/append file and matches
/// raw log lines or a silent leaf step against them.
///
/// The engine is a plain reference type and is not synchronized; create it and
/// use it from one isolation domain (for example the main actor).
final class DiagnosticRuleEngine {
    static let builtInResourceName = "diagnostic-rules"
    /// Anchors are bounded so a pathological log line cannot bloat results.
    static let maximumAnchorLength = 300
    static let maximumMatchesPerRulePerScan = 8
    static let defaultUserRulesRelativePath = ["MRA", "CustomDiagnosticRules.json"]

    private struct CompiledRule {
        let rule: DiagnosticRule
        let regexes: [NSRegularExpression]
        let leafTriggers: [DiagnosticTrigger]
    }

    private let fileManager: FileManager
    private let builtInRulesURL: URL?
    private let userRulesURL: URL
    private let maximumMatchesPerRule: Int

    private(set) var builtInRules: [DiagnosticRule] = []
    private(set) var customRules: [DiagnosticRule] = []
    private(set) var loadIssues: [DiagnosticRuleLoadIssue] = []

    private var effectiveRules: [DiagnosticRule] = []
    private var compiledRules: [CompiledRule] = []

    /// - Parameters:
    ///   - builtInRulesURL: Location of the shipped rule file. `nil` makes the
    ///     engine degrade to "no built-in rules" and records an issue.
    ///   - userRulesURL: Optional user override/append file. It does not need to
    ///     exist; a missing file simply means "no custom rules".
    init(
        builtInRulesURL: URL?,
        userRulesURL: URL,
        maximumMatchesPerRule: Int = DiagnosticRuleEngine.maximumMatchesPerRulePerScan,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        self.builtInRulesURL = builtInRulesURL
        self.userRulesURL = userRulesURL
        self.maximumMatchesPerRule = max(1, maximumMatchesPerRule)
        loadBuiltInRules()
        loadUserRules()
        rebuildEffectiveRules()
    }

    /// Production entry point. The built-in file resolves from the app/package
    /// bundle once `Package.swift` copies `diagnostic-rules.json`.
    static func defaultEngine(fileManager: FileManager = .default) -> DiagnosticRuleEngine {
        DiagnosticRuleEngine(
            builtInRulesURL: resolveBuiltInRulesURL(),
            userRulesURL: defaultUserRulesURL(fileManager: fileManager),
            fileManager: fileManager
        )
    }

    static func resolveBuiltInRulesURL() -> URL? {
        for bundle in [Bundle.main, Bundle.module] {
            if let url = bundle.url(forResource: builtInResourceName, withExtension: "json") {
                return url
            }
        }
        return nil
    }

    /// `~/Library/Application Support/MRA/CustomDiagnosticRules.json`
    static func defaultUserRulesURL(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        var url = base
        for component in defaultUserRulesRelativePath {
            url.appendPathComponent(component)
        }
        return url
    }

    // MARK: - Read-only state

    /// Built-in rules in file order, with user overrides applied in place, then
    /// rules appended by the user file. Disabled rules are included.
    var allRules: [DiagnosticRule] { effectiveRules }

    var userRulesFileURL: URL { userRulesURL }

    func rule(id: String) -> DiagnosticRule? {
        effectiveRules.first { $0.id == id }
    }

    func rules(forModule module: String) -> [DiagnosticRule] {
        effectiveRules.filter { $0.module == module }
    }

    func isBuiltIn(ruleID: String) -> Bool {
        builtInRules.contains { $0.id == ruleID }
    }

    func isCustom(ruleID: String) -> Bool {
        customRules.contains { $0.id == ruleID }
    }

    // MARK: - Reloading

    /// Re-reads both files. A corrupt user file keeps the built-in rules (and any
    /// previously loaded custom rules) and records an issue instead of crashing.
    func reloadRules() {
        loadIssues.removeAll()
        loadBuiltInRules()
        loadUserRules()
        rebuildEffectiveRules()
    }

    /// Re-reads the user file only; a corrupt file keeps the previously loaded
    /// custom rules and records an issue.
    func reloadUserRules() {
        loadUserRules()
        rebuildEffectiveRules()
    }

    private func loadBuiltInRules() {
        builtInRules = []
        guard let url = builtInRulesURL else {
            loadIssues.append(DiagnosticRuleLoadIssue(
                scope: .builtIn,
                message: "内置诊断规则文件缺失（diagnostic-rules.json 未随包提供）。"))
            return
        }
        do {
            let data = try Data(contentsOf: url)
            let file = try DiagnosticKnowledgeSchema.decodeRuleFile(data)
            builtInRules = sanitize(file.rules, scope: .builtIn)
        } catch {
            loadIssues.append(DiagnosticRuleLoadIssue(
                scope: .builtIn,
                message: "内置诊断规则加载失败，已降级为无内置规则：\(error.localizedDescription)"))
        }
    }

    private func loadUserRules() {
        loadIssues.removeAll { $0.scope == .user }
        guard fileManager.fileExists(atPath: userRulesURL.path) else {
            customRules = []
            return
        }
        do {
            let data = try Data(contentsOf: userRulesURL)
            let file = try DiagnosticKnowledgeSchema.decodeRuleFile(data)
            customRules = sanitize(file.rules, scope: .user)
        } catch {
            loadIssues.append(DiagnosticRuleLoadIssue(
                scope: .user,
                message: "用户诊断规则文件无效（\(userRulesURL.lastPathComponent)），已保留内置规则与上次可用自定义规则：\(error.localizedDescription)"))
        }
    }

    private func sanitize(
        _ rules: [DiagnosticRule],
        scope: DiagnosticRuleLoadIssue.Scope
    ) -> [DiagnosticRule] {
        var accepted: [DiagnosticRule] = []
        var seen = Set<String>()
        for rule in rules {
            do {
                try Self.validate(rule)
            } catch {
                loadIssues.append(DiagnosticRuleLoadIssue(
                    scope: scope,
                    message: "规则 \(rule.id) 已跳过：\(error.localizedDescription)"))
                continue
            }
            guard seen.insert(rule.id).inserted else {
                loadIssues.append(DiagnosticRuleLoadIssue(
                    scope: scope,
                    message: "规则 ID 重复，已保留第一条：\(rule.id)"))
                continue
            }
            accepted.append(rule)
        }
        return accepted
    }

    // MARK: - Custom rule mutations

    /// Appends a new custom rule. The ID must not collide with any existing
    /// built-in or custom rule; use `updateCustomRule` to override a built-in one.
    @discardableResult
    func addCustomRule(_ rule: DiagnosticRule) throws -> DiagnosticRule {
        try Self.validate(rule)
        guard !effectiveRules.contains(where: { $0.id == rule.id }) else {
            throw DiagnosticRuleStoreError.duplicateRuleID(rule.id)
        }
        let candidate = customRules + [rule]
        try persist(candidate)
        customRules = candidate
        rebuildEffectiveRules()
        return rule
    }

    /// Replaces an existing custom rule, or creates an override for an existing
    /// built-in rule with the same ID.
    @discardableResult
    func updateCustomRule(_ rule: DiagnosticRule) throws -> DiagnosticRule {
        try Self.validate(rule)
        guard effectiveRules.contains(where: { $0.id == rule.id }) else {
            throw DiagnosticRuleStoreError.unknownRuleID(rule.id)
        }
        var candidate = customRules
        if let index = candidate.firstIndex(where: { $0.id == rule.id }) {
            candidate[index] = rule
        } else {
            candidate.append(rule)
        }
        try persist(candidate)
        customRules = candidate
        rebuildEffectiveRules()
        return rule
    }

    /// Deletes one custom rule. Deleting an override restores the built-in rule;
    /// built-in rules that were never overridden cannot be deleted.
    func deleteCustomRule(id: String) throws {
        guard customRules.contains(where: { $0.id == id }) else {
            if builtInRules.contains(where: { $0.id == id }) {
                throw DiagnosticRuleStoreError.notCustomRule(id)
            }
            throw DiagnosticRuleStoreError.unknownRuleID(id)
        }
        let candidate = customRules.filter { $0.id != id }
        try persist(candidate)
        customRules = candidate
        rebuildEffectiveRules()
    }

    /// The exact bytes that would be written to the user rule file.
    func encodedCustomRules() throws -> Data {
        try DiagnosticKnowledgeSchema.encodeRuleFile(DiagnosticRuleFile(
            schemaVersion: DiagnosticKnowledgeSchema.currentVersion,
            rules: customRules))
    }

    private func persist(_ rules: [DiagnosticRule]) throws {
        do {
            for rule in rules {
                try Self.validate(rule)
            }
            let directory = userRulesURL.deletingLastPathComponent()
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try DiagnosticKnowledgeSchema.encodeRuleFile(DiagnosticRuleFile(
                schemaVersion: DiagnosticKnowledgeSchema.currentVersion,
                rules: rules))
            try data.write(to: userRulesURL, options: [.atomic])
        } catch let error as DiagnosticRuleStoreError {
            throw error
        } catch {
            throw DiagnosticRuleStoreError.cannotPersistUserRules(error.localizedDescription)
        }
    }

    // MARK: - Validation

    /// Validates one rule before it is accepted from either file or a mutation.
    static func validate(_ rule: DiagnosticRule) throws {
        let id = rule.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id == rule.id else {
            throw DiagnosticRuleStoreError.invalidRule(id: rule.id, reason: "规则 ID 不能为空或包含首尾空白")
        }
        let module = rule.module.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !module.isEmpty, module == rule.module else {
            throw DiagnosticRuleStoreError.invalidRule(id: rule.id, reason: "module 不能为空或包含首尾空白")
        }
        guard !rule.triggers.isEmpty else {
            throw DiagnosticRuleStoreError.invalidRule(id: rule.id, reason: "至少需要一个触发器")
        }
        for trigger in rule.triggers {
            switch trigger.kind {
            case .logRegex:
                let pattern = trigger.regex?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !pattern.isEmpty else {
                    throw DiagnosticRuleStoreError.invalidRule(id: rule.id, reason: "log_regex 触发器缺少 regex")
                }
                do {
                    _ = try NSRegularExpression(pattern: pattern)
                } catch {
                    throw DiagnosticRuleStoreError.invalidRule(
                        id: rule.id,
                        reason: "正则表达式无效：\(pattern)")
                }
            case .leafStall:
                if let leaf = trigger.leafStep {
                    guard !leaf.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw DiagnosticRuleStoreError.invalidRule(
                            id: rule.id,
                            reason: "leaf_step 不能为空字符串；匹配任意静默叶子请省略该字段")
                    }
                }
                if let seconds = trigger.minimumSilenceSeconds, !(seconds >= 0) {
                    throw DiagnosticRuleStoreError.invalidRule(
                        id: rule.id,
                        reason: "minimumSilenceSeconds 必须为非负数")
                }
            }
        }
        guard !rule.recommendations.isEmpty else {
            throw DiagnosticRuleStoreError.invalidRule(id: rule.id, reason: "至少需要一条建议")
        }
        var orders = Set<Int>()
        for recommendation in rule.recommendations {
            guard recommendation.order >= 0 else {
                throw DiagnosticRuleStoreError.invalidRule(id: rule.id, reason: "建议 order 必须为非负数")
            }
            guard orders.insert(recommendation.order).inserted else {
                throw DiagnosticRuleStoreError.invalidRule(
                    id: rule.id,
                    reason: "建议 order 重复：\(recommendation.order)")
            }
            guard !recommendation.category.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !recommendation.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DiagnosticRuleStoreError.invalidRule(
                    id: rule.id,
                    reason: "建议 category/text 不能为空")
            }
        }
    }

    // MARK: - Rule composition

    private func rebuildEffectiveRules() {
        var overrides: [String: DiagnosticRule] = [:]
        for rule in customRules {
            overrides[rule.id] = rule
        }
        let builtInIDs = Set(builtInRules.map(\.id))
        var effective: [DiagnosticRule] = []
        for rule in builtInRules {
            effective.append(overrides[rule.id] ?? rule)
        }
        for rule in customRules where !builtInIDs.contains(rule.id) {
            effective.append(rule)
        }
        effectiveRules = effective
        compiledRules = effective.map(Self.compile)
    }

    private static func compile(_ rule: DiagnosticRule) -> CompiledRule {
        var regexes: [NSRegularExpression] = []
        var leafTriggers: [DiagnosticTrigger] = []
        for trigger in rule.triggers {
            switch trigger.kind {
            case .logRegex:
                if let pattern = trigger.regex,
                   let regex = try? NSRegularExpression(pattern: pattern) {
                    regexes.append(regex)
                }
            case .leafStall:
                leafTriggers.append(trigger)
            }
        }
        return CompiledRule(rule: rule, regexes: regexes, leafTriggers: leafTriggers)
    }

    // MARK: - Matching

    /// Matches a sequence of raw log lines. Line numbers are caller supplied and
    /// echoed back unchanged (the `[String]` convenience numbers from 1).
    func match(logLines: [DiagnosticLogLine]) -> [DiagnosticMatchResult] {
        var results: [DiagnosticMatchResult] = []
        var matchedCounts: [String: Int] = [:]
        for line in logLines {
            let anchor = Self.boundedAnchor(line.text)
            for compiled in compiledRules where Self.isEnabled(compiled.rule) {
                guard !compiled.regexes.isEmpty else { continue }
                let ruleID = compiled.rule.id
                guard matchedCounts[ruleID, default: 0] < maximumMatchesPerRule else { continue }
                guard Self.matchesAny(compiled.regexes, in: line.text) else { continue }
                matchedCounts[ruleID, default: 0] += 1
                results.append(Self.makeResult(
                    rule: compiled.rule,
                    trigger: .logRegex,
                    lineNumber: line.number,
                    anchor: anchor))
            }
        }
        return results
    }

    /// Convenience for callers that already hold raw log text.
    func match(rawLogText: String) -> [DiagnosticMatchResult] {
        var lines = rawLogText.components(separatedBy: "\n")
        if lines.last?.isEmpty == true {
            lines.removeLast()
        }
        let numbered = lines.enumerated().map { index, text in
            DiagnosticLogLine(number: index + 1, text: text)
        }
        return match(logLines: numbered)
    }

    /// Convenience for callers with a plain string array; lines are numbered 1...n.
    func match(logLines: [String]) -> [DiagnosticMatchResult] {
        let numbered = logLines.enumerated().map { index, text in
            DiagnosticLogLine(number: index + 1, text: text)
        }
        return match(logLines: numbered)
    }

    /// Matches one explicit raw line and its original line number.
    func match(line: String, lineNumber: Int) -> [DiagnosticMatchResult] {
        match(logLines: [DiagnosticLogLine(number: lineNumber, text: line)])
    }

    /// Matches the current leaf/updater step against its silence duration.
    /// The result has no line number and a synthetic bounded anchor.
    func match(leafStall: LeafStallContext) -> [DiagnosticMatchResult] {
        guard leafStall.silentSeconds.isFinite, leafStall.silentSeconds >= 0,
              !leafStall.leafStep.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        let anchor = Self.boundedAnchor(
            "leaf_stall leaf=\(leafStall.leafStep) silent=\(Self.formatSeconds(leafStall.silentSeconds))s")
        var results: [DiagnosticMatchResult] = []
        for compiled in compiledRules where Self.isEnabled(compiled.rule) {
            guard compiled.leafTriggers.contains(where: { Self.matches($0, leafStall: leafStall) }) else {
                continue
            }
            results.append(Self.makeResult(
                rule: compiled.rule,
                trigger: .leafStall,
                lineNumber: nil,
                anchor: anchor))
        }
        return results
    }

    /// Regex results from the raw log followed by leaf-stall results.
    func match(logLines: [DiagnosticLogLine], leafStall: LeafStallContext?) -> [DiagnosticMatchResult] {
        var results = match(logLines: logLines)
        if let leafStall {
            results.append(contentsOf: match(leafStall: leafStall))
        }
        return results
    }

    private static func isEnabled(_ rule: DiagnosticRule) -> Bool {
        rule.enabled ?? true
    }

    private static func matchesAny(_ regexes: [NSRegularExpression], in text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regexes.contains { $0.firstMatch(in: text, options: [], range: range) != nil }
    }

    private static func matches(_ trigger: DiagnosticTrigger, leafStall: LeafStallContext) -> Bool {
        guard leafStall.silentSeconds >= (trigger.minimumSilenceSeconds ?? 0) else { return false }
        guard let expected = trigger.leafStep else { return true }
        return leafNamesMatch(expected: expected, observed: leafStall.leafStep)
    }

    /// Case-insensitive leaf comparison that also accepts updater suffixes such as
    /// `update_mcdp29xx_retry`, without letting `sensor` match `sensorless`.
    static func leafNamesMatch(expected: String, observed: String) -> Bool {
        let expectedName = normalizeLeaf(expected)
        let observedName = normalizeLeaf(observed)
        guard !expectedName.isEmpty, !observedName.isEmpty else { return false }
        if expectedName == observedName { return true }
        guard observedName.count > expectedName.count else { return false }
        let boundary = observedName.index(observedName.startIndex, offsetBy: expectedName.count)
        guard String(observedName[..<boundary]) == expectedName else { return false }
        let separators: Set<Character> = ["_", "-", ".", "(", " ", "/", "\\"]
        return separators.contains(observedName[boundary])
    }

    private static func normalizeLeaf(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func formatSeconds(_ seconds: Double) -> String {
        String(format: "%.1f", seconds)
    }

    private static func makeResult(
        rule: DiagnosticRule,
        trigger: DiagnosticTriggerKind,
        lineNumber: Int?,
        anchor: String
    ) -> DiagnosticMatchResult {
        DiagnosticMatchResult(
            ruleID: rule.id,
            module: rule.module,
            matchedTrigger: trigger,
            lineNumber: lineNumber,
            anchor: anchor,
            confidence: rule.confidence,
            recommendations: rule.recommendations.sorted { $0.order < $1.order },
            ruleNotes: rule.notes)
    }

    /// Trims a trailing carriage return and bounds the anchor to `maximumAnchorLength`.
    static func boundedAnchor(_ text: String) -> String {
        var value = text
        if value.hasSuffix("\r") {
            value.removeLast()
        }
        guard value.count > maximumAnchorLength else { return value }
        return String(value.prefix(maximumAnchorLength - 1)) + "…"
    }
}
