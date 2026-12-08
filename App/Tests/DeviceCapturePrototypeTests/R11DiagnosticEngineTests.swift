import Foundation
import XCTest
@testable import DeviceCapturePrototype

final class R11DiagnosticEngineTests: XCTestCase {
    private var temporaryDirectories: [URL] = []

    override func tearDownWithError() throws {
        for url in temporaryDirectories {
            try? FileManager.default.removeItem(at: url)
        }
        temporaryDirectories.removeAll()
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("r11-engine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        temporaryDirectories.append(url)
        return url
    }

    /// The shipped rule file is a source-tree file until Package.swift registers
    /// it as a resource; tests resolve it from this test file's own path.
    private func shippedRulesURL() throws -> URL {
        let appRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // DeviceCapturePrototypeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // App
        let url = appRoot
            .appendingPathComponent("Sources", isDirectory: true)
            .appendingPathComponent("DeviceCapturePrototype", isDirectory: true)
            .appendingPathComponent("diagnostic-rules.json")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: url.path),
            "built-in diagnostic rules missing at \(url.path)")
        return url
    }

    private func makeEngine(
        builtInURL: URL? = nil,
        userRulesURL: URL? = nil
    ) throws -> DiagnosticRuleEngine {
        let directory = try makeTemporaryDirectory()
        let resolvedBuiltIn: URL
        if let builtInURL {
            resolvedBuiltIn = builtInURL
        } else {
            resolvedBuiltIn = try shippedRulesURL()
        }
        let resolvedUser = userRulesURL ?? directory.appendingPathComponent("CustomDiagnosticRules.json")
        return DiagnosticRuleEngine(
            builtInRulesURL: resolvedBuiltIn,
            userRulesURL: resolvedUser)
    }

    private func makeRule(
        id: String,
        module: String,
        regex: String,
        leafStep: String,
        silence: Double,
        notes: String? = nil
    ) -> DiagnosticRule {
        DiagnosticRule(
            id: id,
            module: module,
            chipFamily: nil,
            triggers: [
                DiagnosticTrigger(kind: .logRegex, regex: regex),
                DiagnosticTrigger(kind: .leafStall, leafStep: leafStep, minimumSilenceSeconds: silence)
            ],
            recommendations: [
                DiagnosticRecommendation(order: 0, category: "power", text: "检查供电", confidence: .commonDirection),
                DiagnosticRecommendation(order: 1, category: "bus", text: "检查总线", confidence: .commonDirection),
                DiagnosticRecommendation(order: 2, category: "chip", text: "检查芯片", confidence: .commonDirection)
            ],
            confidence: .commonDirection,
            notes: notes)
    }

    private func writeRuleFile(_ rules: [DiagnosticRule], to url: URL) throws {
        let data = try DiagnosticKnowledgeSchema.encodeRuleFile(DiagnosticRuleFile(
            schemaVersion: DiagnosticKnowledgeSchema.currentVersion,
            rules: rules))
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
    }

    private func writeRawJSON(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: [.atomic])
    }

    // MARK: - Built-in knowledge

    func testBuiltInRuleFileCoversRequiredModulesAndBothTriggerKinds() throws {
        let engine = try makeEngine()
        XCTAssertTrue(engine.loadIssues.isEmpty, "unexpected issues: \(engine.loadIssues)")

        let requiredModules = ["mcdp29xx", "ace", "ans2", "sep", "pmu", "sensor"]
        XCTAssertGreaterThanOrEqual(engine.builtInRules.count, 10)
        XCTAssertTrue(Set(requiredModules).isSubset(of: Set(engine.builtInRules.map(\.module))))
        for module in requiredModules {
            XCTAssertGreaterThanOrEqual(engine.rules(forModule: module).count, 1, "module \(module)")
        }
        XCTAssertEqual(
            Set(engine.builtInRules.map(\.id)).count,
            engine.builtInRules.count,
            "rule IDs must be unique")

        var confidences = Set<String>()
        for rule in engine.builtInRules {
            confidences.insert(rule.confidence.rawValue)
            XCTAssertFalse(rule.id.isEmpty)
            XCTAssertFalse(rule.module.isEmpty)
            XCTAssertEqual(rule.enabled ?? true, true)
            XCTAssertNotNil(rule.chipFamily)

            XCTAssertTrue(rule.triggers.contains { $0.kind == .logRegex }, rule.id)
            XCTAssertTrue(rule.triggers.contains { $0.kind == .leafStall }, rule.id)
            for trigger in rule.triggers where trigger.kind == .logRegex {
                let pattern = try XCTUnwrap(trigger.regex, rule.id)
                XCTAssertNoThrow(try NSRegularExpression(pattern: pattern), rule.id)
            }
            for trigger in rule.triggers where trigger.kind == .leafStall {
                XCTAssertNotNil(trigger.leafStep, rule.id)
                let minimum = try XCTUnwrap(trigger.minimumSilenceSeconds, rule.id)
                XCTAssertGreaterThan(minimum, 0, rule.id)
            }

            let ordered = rule.recommendations.sorted { $0.order < $1.order }
            XCTAssertEqual(ordered.map(\.order), Array(0..<rule.recommendations.count), rule.id)
            XCTAssertEqual(ordered.map(\.category), ["power", "bus", "chip"], rule.id)
            for recommendation in rule.recommendations {
                confidences.insert(recommendation.confidence.rawValue)
                XCTAssertFalse(recommendation.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        XCTAssertTrue(confidences.contains(DiagnosticConfidence.commonDirection.rawValue))
        XCTAssertTrue(confidences.contains(DiagnosticConfidence.hardwareVerified.rawValue))
    }

    // MARK: - Regex trigger

    func testRegexTriggerMatchesRawLogLineWithLineNumberAndAnchor() throws {
        let engine = try makeEngine()
        XCTAssertTrue(engine.loadIssues.isEmpty, "unexpected issues: \(engine.loadIssues)")

        let lines = [
            "Restore started",
            "checkpoint 0x1308 update_madea",
            "update_mcdp29xx failed with result: -1",
            "device disconnected"
        ]
        let results = engine.match(logLines: lines)
        XCTAssertEqual(results.count, 1, "unexpected matches: \(results.map(\.ruleID))")

        let result = try XCTUnwrap(results.first)
        XCTAssertEqual(result.ruleID, "mcdp29xx.firmware-update-failed")
        XCTAssertEqual(result.module, "mcdp29xx")
        XCTAssertEqual(result.matchedTrigger, .logRegex)
        XCTAssertEqual(result.lineNumber, 3)
        XCTAssertEqual(result.anchor, lines[2])
        XCTAssertEqual(result.confidence, .commonDirection)
        XCTAssertEqual(result.recommendations.map(\.order), [0, 1, 2])
        XCTAssertEqual(result.recommendations.map(\.category), ["power", "bus", "chip"])
        XCTAssertEqual(
            result.ruleNotes,
            engine.rule(id: "mcdp29xx.firmware-update-failed")?.notes)
    }

    // MARK: - Leaf silent-stall trigger

    func testLeafStallTriggerMatchesSilenceAndReportsNoLineNumber() throws {
        let engine = try makeEngine()
        XCTAssertTrue(engine.loadIssues.isEmpty, "unexpected issues: \(engine.loadIssues)")

        let results = engine.match(leafStall: LeafStallContext(leafStep: "update_ans2", silentSeconds: 120))
        XCTAssertFalse(results.isEmpty)
        XCTAssertTrue(results.allSatisfy { $0.matchedTrigger == .leafStall })
        XCTAssertTrue(results.allSatisfy { $0.lineNumber == nil })

        let severe = try XCTUnwrap(
            results.first { $0.ruleID == "ans2.firmware-update-failed" },
            "severe ANS2 stall rule did not match: \(results.map(\.ruleID))")
        XCTAssertEqual(severe.module, "ans2")
        XCTAssertEqual(severe.recommendations.map(\.category), ["power", "bus", "chip"])
        XCTAssertTrue(severe.anchor.contains("leaf=update_ans2"), severe.anchor)
        XCTAssertTrue(severe.anchor.contains("120.0s"), severe.anchor)

        // Below every configured threshold and unknown leaves produce nothing.
        XCTAssertTrue(
            engine.match(leafStall: LeafStallContext(leafStep: "update_ans2", silentSeconds: 5)).isEmpty)
        XCTAssertTrue(
            engine.match(leafStall: LeafStallContext(leafStep: "update_unknown", silentSeconds: 600)).isEmpty)
    }

    // MARK: - Custom override / append / mutation APIs

    func testCustomFileOverridesAndAppendsAndMutationAPIsPersist() throws {
        let directory = try makeTemporaryDirectory()
        let userURL = directory.appendingPathComponent("MRA/CustomDiagnosticRules.json")

        let override = DiagnosticRule(
            id: "mcdp29xx.i2c-bus-timeout",
            module: "mcdp29xx",
            triggers: [DiagnosticTrigger(kind: .logRegex, regex: "(?i)mcdp29xx custom override hit")],
            recommendations: [
                DiagnosticRecommendation(order: 0, category: "power", text: "覆盖后的供电建议", confidence: .commonDirection)
            ],
            confidence: .commonDirection,
            notes: "override")
        let appended = makeRule(
            id: "custom.sensor.smoke",
            module: "sensor",
            regex: "(?i)custom smoke line",
            leafStep: "update_sensor_custom",
            silence: 12,
            notes: "appended")
        try writeRuleFile([override, appended], to: userURL)

        let engine = try makeEngine(userRulesURL: userURL)
        XCTAssertTrue(engine.loadIssues.isEmpty, "unexpected issues: \(engine.loadIssues)")
        XCTAssertEqual(engine.allRules.count, engine.builtInRules.count + 1)
        XCTAssertEqual(engine.allRules.filter { $0.id == "mcdp29xx.i2c-bus-timeout" }.count, 1)
        XCTAssertEqual(engine.rule(id: "mcdp29xx.i2c-bus-timeout")?.notes, "override")
        XCTAssertEqual(engine.allRules.last?.id, "custom.sensor.smoke")
        XCTAssertTrue(engine.isCustom(ruleID: "custom.sensor.smoke"))
        XCTAssertFalse(engine.isBuiltIn(ruleID: "custom.sensor.smoke"))
        XCTAssertEqual(
            engine.match(logLines: ["custom smoke line"]).first { $0.ruleID == "custom.sensor.smoke" }?.lineNumber,
            1)

        // Validated mutations persist atomically to the user file.
        let added = makeRule(
            id: "custom.pmu.added",
            module: "pmu",
            regex: "(?i)custom pmu line",
            leafStep: "update_pmu_custom",
            silence: 5,
            notes: "added")
        XCTAssertThrowsError(try engine.addCustomRule(override)) { error in
            XCTAssertEqual(error as? DiagnosticRuleStoreError, .duplicateRuleID("mcdp29xx.i2c-bus-timeout"))
        }
        try engine.addCustomRule(added)
        XCTAssertThrowsError(try engine.addCustomRule(added)) { error in
            XCTAssertEqual(error as? DiagnosticRuleStoreError, .duplicateRuleID("custom.pmu.added"))
        }
        XCTAssertThrowsError(try engine.addCustomRule(
            makeRule(id: "custom.bad.regex", module: "pmu", regex: "([", leafStep: "update_pmu", silence: 1)))
        let ghost = makeRule(
            id: "custom.ghost", module: "pmu", regex: "(?i)ghost", leafStep: "update_pmu", silence: 1)
        XCTAssertThrowsError(try engine.updateCustomRule(ghost)) { error in
            XCTAssertEqual(error as? DiagnosticRuleStoreError, .unknownRuleID("custom.ghost"))
        }

        let updated = makeRule(
            id: "custom.pmu.added",
            module: "pmu",
            regex: "(?i)custom pmu line",
            leafStep: "update_pmu_custom",
            silence: 5,
            notes: "updated")
        try engine.updateCustomRule(updated)
        XCTAssertEqual(engine.rule(id: "custom.pmu.added")?.notes, "updated")

        try engine.deleteCustomRule(id: "custom.pmu.added")
        XCTAssertNil(engine.rule(id: "custom.pmu.added"))
        XCTAssertThrowsError(try engine.deleteCustomRule(id: "custom.pmu.added")) { error in
            XCTAssertEqual(error as? DiagnosticRuleStoreError, .unknownRuleID("custom.pmu.added"))
        }
        XCTAssertThrowsError(try engine.deleteCustomRule(id: "mcdp29xx.firmware-update-failed")) { error in
            XCTAssertEqual(
                error as? DiagnosticRuleStoreError,
                .notCustomRule("mcdp29xx.firmware-update-failed"))
        }

        // A fresh engine sees exactly the persisted state.
        let reloaded = DiagnosticRuleEngine(
            builtInRulesURL: try shippedRulesURL(),
            userRulesURL: userURL)
        XCTAssertTrue(reloaded.loadIssues.isEmpty, "unexpected issues: \(reloaded.loadIssues)")
        XCTAssertNil(reloaded.rule(id: "custom.pmu.added"))
        XCTAssertEqual(reloaded.rule(id: "custom.sensor.smoke")?.notes, "appended")
        XCTAssertEqual(reloaded.rule(id: "mcdp29xx.i2c-bus-timeout")?.notes, "override")

        // Deleting the override restores the shipped built-in rule.
        try reloaded.deleteCustomRule(id: "mcdp29xx.i2c-bus-timeout")
        XCTAssertEqual(
            reloaded.rule(id: "mcdp29xx.i2c-bus-timeout"),
            reloaded.builtInRules.first { $0.id == "mcdp29xx.i2c-bus-timeout" })
    }

    // MARK: - Corrupt / invalid files degrade gracefully

    func testCorruptedUserFileKeepsBuiltInRulesAndReportsIssue() throws {
        let directory = try makeTemporaryDirectory()
        let userURL = directory.appendingPathComponent("CustomDiagnosticRules.json")
        try writeRawJSON("{ this is not valid json ", to: userURL)

        let engine = DiagnosticRuleEngine(
            builtInRulesURL: try shippedRulesURL(),
            userRulesURL: userURL)
        XCTAssertGreaterThanOrEqual(engine.builtInRules.count, 10)
        XCTAssertTrue(engine.customRules.isEmpty)
        XCTAssertTrue(engine.loadIssues.contains { $0.scope == .user })
        XCTAssertEqual(
            engine.match(logLines: ["update_mcdp29xx failed with result: -1"]).first?.lineNumber,
            1,
            "built-in rules must keep working after a corrupt user file")

        // Unsupported schema versions are rejected the same way.
        try writeRawJSON(#"{"schemaVersion":99,"rules":[]}"#, to: userURL)
        let versionEngine = DiagnosticRuleEngine(
            builtInRulesURL: try shippedRulesURL(),
            userRulesURL: userURL)
        XCTAssertTrue(versionEngine.loadIssues.contains { $0.scope == .user })
        XCTAssertGreaterThanOrEqual(versionEngine.builtInRules.count, 10)

        // An individually invalid rule is skipped; its valid sibling still loads.
        let invalid = makeRule(
            id: "custom.invalid.regex",
            module: "sensor",
            regex: "([",
            leafStep: "update_sensor",
            silence: 30)
        let valid = makeRule(
            id: "custom.valid.sibling",
            module: "sensor",
            regex: "(?i)valid sibling line",
            leafStep: "update_sensor",
            silence: 30)
        try writeRuleFile([invalid, valid], to: userURL)
        let partiallyValid = DiagnosticRuleEngine(
            builtInRulesURL: try shippedRulesURL(),
            userRulesURL: userURL)
        XCTAssertEqual(partiallyValid.customRules.map(\.id), ["custom.valid.sibling"])
        XCTAssertTrue(partiallyValid.loadIssues.contains {
            $0.scope == .user && $0.message.contains("custom.invalid.regex")
        })
        XCTAssertEqual(
            partiallyValid.match(logLines: ["valid sibling line"]).first?.ruleID,
            "custom.valid.sibling")

        // A missing built-in file leaves an empty but usable engine.
        let missingBuiltIn = DiagnosticRuleEngine(
            builtInRulesURL: nil,
            userRulesURL: directory.appendingPathComponent("Nowhere/CustomDiagnosticRules.json"))
        XCTAssertTrue(missingBuiltIn.loadIssues.contains { $0.scope == .builtIn })
        XCTAssertTrue(missingBuiltIn.allRules.isEmpty)
        XCTAssertTrue(missingBuiltIn.match(logLines: ["anything"]).isEmpty)
        XCTAssertTrue(missingBuiltIn.match(
            leafStall: LeafStallContext(leafStep: "update_ans2", silentSeconds: 600)).isEmpty)
    }

    // MARK: - Line numbers and anchors

    func testLineNumbersAndAnchorsTrackOriginalRawLines() throws {
        let directory = try makeTemporaryDirectory()
        let builtInURL = directory.appendingPathComponent("diagnostic-rules.json")
        let rule = makeRule(
            id: "custom.anchor.broad",
            module: "sensor",
            regex: "ANCHOR-[0-9]+",
            leafStep: "update_sensor",
            silence: 60)
        try writeRuleFile([rule], to: builtInURL)
        let engine = DiagnosticRuleEngine(
            builtInRulesURL: builtInURL,
            userRulesURL: directory.appendingPathComponent("CustomDiagnosticRules.json"))
        XCTAssertTrue(engine.loadIssues.isEmpty, "unexpected issues: \(engine.loadIssues)")

        let longLine = "ANCHOR-123 " + String(repeating: "padding ", count: 80)
        let lines = [
            "noise",
            "ANCHOR-001 original",
            "noise again",
            "prefix ANCHOR-123 original middle suffix",
            longLine
        ]
        let results = engine.match(logLines: lines)
        XCTAssertEqual(results.map(\.lineNumber), [2, 4, 5])
        XCTAssertEqual(results[0].anchor, lines[1])
        XCTAssertEqual(results[1].anchor, lines[3])
        let bounded = DiagnosticRuleEngine.boundedAnchor(longLine)
        XCTAssertEqual(results[2].anchor, bounded)
        XCTAssertLessThanOrEqual(results[2].anchor.count, DiagnosticRuleEngine.maximumAnchorLength)
        XCTAssertTrue(results[2].anchor.hasPrefix("ANCHOR-123 "))
        XCTAssertNotEqual(results[2].anchor, longLine, "long anchors must be bounded")

        // Explicit original line numbers are echoed unchanged.
        XCTAssertEqual(engine.match(line: "ANCHOR-777", lineNumber: 42).first?.lineNumber, 42)

        // rawLogText numbering is 1-based and CRLF terminators never leak into anchors.
        let crlfResults = engine.match(rawLogText: "noise\r\nANCHOR-009 tail\r\n")
        XCTAssertEqual(crlfResults.count, 1)
        XCTAssertEqual(crlfResults.first?.lineNumber, 2)
        XCTAssertEqual(crlfResults.first?.anchor, "ANCHOR-009 tail")
    }

    func testDefaultUserRuleLocationMatchesDocumentedPath() {
        let url = DiagnosticRuleEngine.defaultUserRulesURL()
        XCTAssertTrue(
            url.path.hasSuffix("/Library/Application Support/MRA/CustomDiagnosticRules.json"),
            url.path)
    }
}
