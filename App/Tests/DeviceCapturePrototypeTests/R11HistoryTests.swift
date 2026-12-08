import Foundation
import XCTest
@testable import DeviceCapturePrototype

final class R11HistoryTests: XCTestCase {

    // MARK: - Fixtures

    private func date(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: seconds)
    }

    private func board(
        cpid: String = "0x8112",
        bdid: String = "0x0E11",
        model: String = "MacBookPro18,3"
    ) -> BoardHistoryIdentity {
        BoardHistoryIdentity(cpid: cpid, bdid: bdid, model: model)
    }

    private func makeRecord(
        id: String,
        startedAt: Date? = Date(timeIntervalSince1970: 1_000),
        finishedAt: Date? = Date(timeIntervalSince1970: 2_000),
        fingerprint: String = String(repeating: "a", count: 64),
        cpid: String = "0x8112",
        bdid: String = "0x0E11",
        deviceResult: String = "failure",
        briefText: String = ""
    ) -> DeepRestoreSessionRecord {
        DeepRestoreSessionRecord(
            id: id,
            directory: URL(fileURLWithPath: "/tmp/r11-b-build/legacy/\(id)"),
            startedAt: startedAt,
            finishedAt: finishedAt,
            ipswName: "MacBookPro18,3_15.0.ipsw",
            fingerprint: fingerprint,
            cpid: cpid,
            bdid: bdid,
            deviceResult: deviceResult,
            helperExit: 3,
            rawLogBytes: 1_024,
            briefText: briefText,
            coverageState: "complete")
    }

    private func checkpoint(
        id: String,
        name: String,
        result: SessionCheckpointResult,
        ordinal: Int?
    ) -> SessionCheckpoint {
        SessionCheckpoint(
            checkpointID: id,
            name: name,
            result: result,
            ordinal: ordinal)
    }

    private func recommendation(
        _ text: String,
        order: Int = 0,
        category: String = "power",
        confidence: DiagnosticConfidence = .commonDirection
    ) -> DiagnosticRecommendation {
        DiagnosticRecommendation(
            order: order,
            category: category,
            text: text,
            confidence: confidence)
    }

    private func match(
        ruleID: String,
        anchor: String,
        module: String = "mcdp29xx",
        confidence: DiagnosticConfidence = .commonDirection,
        recommendations: [DiagnosticRecommendation]
    ) -> DiagnosticMatchResult {
        DiagnosticMatchResult(
            ruleID: ruleID,
            module: module,
            matchedTrigger: .logRegex,
            lineNumber: 10,
            anchor: anchor,
            confidence: confidence,
            recommendations: recommendations)
    }

    // MARK: - Aggregation / masking

    func testAggregatesByNormalizedECIDAndKeepsTimelineOrder() throws {
        let sharedIdentity = try XCTUnwrap(
            ECIDHistoryIdentity(raw: "0x000000000000a1b2"))
        let otherIdentity = try XCTUnwrap(
            ECIDHistoryIdentity(raw: "00000000000000C3"))
        XCTAssertEqual(sharedIdentity.canonicalHex, "000000000000A1B2")

        let first = ECIDHistorySession(
            sessionID: "20260101-aaaa",
            source: .liveDeepRestore,
            identity: sharedIdentity,
            startedAt: date(100),
            finishedAt: date(200),
            board: board(),
            outcome: .failure,
            stuckStep: SessionStuckStep(
                step: "0x1308 (update_madea)",
                checkpointID: "0x1308",
                name: "update_madea",
                stageOrdinal: 0,
                source: .checkpointFailure))
        let second = ECIDHistorySession(
            sessionID: "20260101-bbbb",
            source: .liveDeepRestore,
            identity: try XCTUnwrap(
                ECIDHistoryIdentity(raw: "000000000000a1b2")),
            startedAt: date(300),
            finishedAt: date(400),
            board: board(),
            outcome: .success)
        let other = ECIDHistorySession(
            sessionID: "20260101-cccc",
            source: .liveDeepRestore,
            identity: otherIdentity,
            startedAt: date(500),
            finishedAt: date(600),
            board: board(cpid: "0x8012", bdid: "0x0E12", model: "MacBookAir10,1"),
            outcome: .failure)

        // Input is intentionally unordered: output must still be deterministic.
        let aggregation = ECIDHistoryAggregator.aggregate([second, other, first])
        XCTAssertEqual(aggregation.refusals, [])
        XCTAssertEqual(aggregation.aggregates.count, 2)
        // Newest aggregate first.
        XCTAssertEqual(aggregation.aggregates.first?.identity, otherIdentity)

        let group = try XCTUnwrap(
            aggregation.aggregates.first { $0.identity == sharedIdentity })
        XCTAssertEqual(group.sessionCount, 2)
        XCTAssertEqual(
            group.sessions.map(\.sessionID),
            ["20260101-aaaa", "20260101-bbbb"])
        XCTAssertEqual(group.firstSession?.outcome, .failure)
        XCTAssertEqual(group.latestOutcome, .success)
        XCTAssertEqual(group.boards.count, 1, "same board must stay one group")
        XCTAssertEqual(group.sessions(forBoard: board()).count, 2)

        // Masking: only tail 4/6 is ever exposed.
        XCTAssertEqual(group.maskedECID, "…00A1B2")
        XCTAssertEqual(group.maskedTail4, "…A1B2")
        XCTAssertEqual(sharedIdentity.masked(tailLength: 99), "…0000A1B2")
        XCTAssertFalse(group.displayLabel.contains("000000000000A1B2"))
        XCTAssertFalse(group.description.contains("000000000000A1B2"))
        XCTAssertFalse(
            group.sessions[0].description.contains("000000000000A1B2"))

        // Codable round-trip for the aggregate types.
        let encoded = try JSONEncoder().encode(aggregation)
        let decoded = try JSONDecoder().decode(
            ECIDHistoryAggregation.self, from: encoded)
        XCTAssertEqual(decoded, aggregation)
    }

    func testReadOnlyLegacyRecordIsRefusedButBriefFactsAreExtracted() throws {
        let record = makeRecord(
            id: "20260101-legacy",
            deviceResult: "failure",
            briefText: """
            # Diagnostic Brief
            - 机型: `MacBookPro18,3`
            - 第一失败 checkpoint: `0x1308 (update_madea)`
            """)
        let legacy = record.ecidHistorySession()

        XCTAssertTrue(legacy.isReadOnlyLegacy)
        XCTAssertNil(legacy.identity)
        XCTAssertEqual(legacy.board?.model, "MacBookPro18,3")
        XCTAssertEqual(legacy.stuckStep?.checkpointID, "0x1308")
        XCTAssertEqual(legacy.outcome, .failure)

        let aggregation = ECIDHistoryAggregator.aggregate([legacy])
        XCTAssertTrue(aggregation.aggregates.isEmpty)
        XCTAssertEqual(aggregation.refusals.count, 1)
        XCTAssertEqual(aggregation.refusals.first?.sessionID, "20260101-legacy")
        XCTAssertEqual(
            aggregation.refusals.first?.reason,
            .readOnlyLegacy)

        // The same record is usable when an authoritative ECID is supplied.
        let imported = record.ecidHistorySession(
            ecidCanonicalHex: "0x00000000000000A1")
        XCTAssertEqual(imported.source, .importedDeepRestore)
        XCTAssertEqual(imported.maskedECID, "…0000A1")
        let importedAggregation = ECIDHistoryAggregator.aggregate([imported])
        XCTAssertEqual(importedAggregation.aggregates.count, 1)
        XCTAssertEqual(importedAggregation.refusals, [])
    }

    func testAmbiguousAndMalformedRecordsAreRefusedNotMerged() throws {
        let identityA = try XCTUnwrap(ECIDHistoryIdentity(raw: "0x00000000000000A1"))
        let identityB = try XCTUnwrap(ECIDHistoryIdentity(raw: "0x00000000000000B2"))

        let malformed = makeRecord(id: "20260101-malformed")
            .ecidHistorySession(ecidCanonicalHex: "not-an-ecid")
        let duplicateA = ECIDHistorySession(
            sessionID: "20260101-duplicate",
            identity: identityA,
            outcome: .failure)
        let duplicateB = ECIDHistorySession(
            sessionID: "20260101-duplicate",
            identity: identityB,
            outcome: .failure)
        let invalidIdentifier = ECIDHistorySession(
            sessionID: "bad/id",
            identity: identityA)
        let missing = ECIDHistorySession(
            sessionID: "20260101-missing",
            source: .liveDeepRestore,
            identity: nil,
            identityIssue: .missingECID)

        let aggregation = ECIDHistoryAggregator.aggregate([
            malformed, duplicateA, duplicateB, invalidIdentifier, missing
        ])

        XCTAssertTrue(aggregation.aggregates.isEmpty)
        let reasons = Dictionary(
            grouping: aggregation.refusals,
            by: \.reason)
        XCTAssertEqual(reasons[.malformedECID]?.first?.sessionID, "20260101-malformed")
        XCTAssertEqual(reasons[.ambiguousIdentity]?.count, 2)
        XCTAssertEqual(
            Set(reasons[.ambiguousIdentity]?.map(\.sessionID) ?? []),
            ["20260101-duplicate"])
        XCTAssertEqual(
            reasons[.invalidSessionIdentifier]?.first?.sessionID,
            "bad/id")
        XCTAssertEqual(reasons[.missingECID]?.first?.sessionID, "20260101-missing")

        // Deterministic refusal order.
        let second = ECIDHistoryAggregator.aggregate([
            missing, duplicateB, malformed, invalidIdentifier, duplicateA
        ])
        XCTAssertEqual(second.refusals, aggregation.refusals)
    }

    func testNoteStoreAdapterAttachesExistingNote() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "r11-note-\(UUID().uuidString)",
                isDirectory: true)
        let sessionID = "20260101-note"
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(sessionID, isDirectory: true),
            withIntermediateDirectories: true)

        let store = DeepRecordNoteStore(root: root)
        _ = try store.writeNote("board was reflowed", sessionID: sessionID)
        let notes = ECIDHistoryAggregator.noteTexts(
            from: store,
            sessionIDs: [sessionID])
        XCTAssertEqual(notes[sessionID], "board was reflowed")

        let session = ECIDHistorySession(
            sessionID: sessionID,
            identity: try XCTUnwrap(ECIDHistoryIdentity(raw: "0xAB12")))
        let attached = ECIDHistoryAggregator.attachingNotes(
            notes,
            to: [session])
        XCTAssertEqual(attached.first?.note, "board was reflowed")
        XCTAssertEqual(
            ECIDHistoryAggregator.noteTexts(
                from: store,
                sessionIDs: ["20260101-absent"]),
            [:])
    }

    // MARK: - Two-session diff

    func testTwoSessionDiffShowsProgressionAndDiagnosticChanges() throws {
        let identity = try XCTUnwrap(
            ECIDHistoryIdentity(raw: "0x00000000000000A1"))
        let previous = ECIDHistorySession(
            sessionID: "20260101-prev",
            identity: identity,
            startedAt: date(100),
            board: board(),
            outcome: .failure,
            stuckStep: SessionStuckStep(
                step: "0x1308 (update_madea)",
                checkpointID: "0x1308",
                name: "update_madea",
                stageOrdinal: 0,
                source: .checkpointFailure),
            checkpoints: [
                checkpoint(
                    id: "0x1308",
                    name: "update_madea",
                    result: .failed,
                    ordinal: 0)
            ],
            diagnosticMatches: [
                match(
                    ruleID: "r1",
                    anchor: "update_mcdp29xx",
                    recommendations: [
                        recommendation("check PP1V8", confidence: .commonDirection)
                    ]),
                match(
                    ruleID: "r3",
                    anchor: "old-signal",
                    recommendations: [recommendation("old suggestion")])
            ])
        let current = ECIDHistorySession(
            sessionID: "20260101-current",
            identity: identity,
            startedAt: date(300),
            board: board(),
            outcome: .failure,
            stuckStep: SessionStuckStep(
                step: "0x1401 (ramrod_execute_command)",
                checkpointID: "0x1401",
                name: "ramrod_execute_command",
                stageOrdinal: 1,
                source: .checkpointFailure),
            checkpoints: [
                checkpoint(
                    id: "0x1308",
                    name: "update_madea",
                    result: .passed,
                    ordinal: 0),
                checkpoint(
                    id: "0x1401",
                    name: "ramrod_execute_command",
                    result: .failed,
                    ordinal: 1)
            ],
            diagnosticMatches: [
                match(
                    ruleID: "r2",
                    anchor: "new-signal",
                    recommendations: [recommendation("replace U4800")]),
                match(
                    ruleID: "r1",
                    anchor: "update_mcdp29xx",
                    confidence: .hardwareVerified,
                    recommendations: [
                        recommendation("check PP1V8", confidence: .hardwareVerified)
                    ])
            ])

        let diff = BoardSessionDiffEngine.compare(
            previous: previous,
            current: current)
        XCTAssertEqual(diff.progression, .passedPreviousCheckpoint)
        XCTAssertTrue(diff.passedPreviousCheckpoint)
        XCTAssertEqual(diff.sameIdentity, true)
        XCTAssertEqual(diff.previous.stuckStep?.checkpointID, "0x1308")
        XCTAssertEqual(diff.current.stuckStep?.checkpointID, "0x1401")
        XCTAssertTrue(diff.summaryText.contains("passed previous checkpoint"))
        XCTAssertTrue(diff.checkpointTransitionText.contains("0x1308"))
        XCTAssertTrue(diff.checkpointTransitionText.contains("0x1401"))

        // Diagnostic suggestions derived from the frozen schema.
        XCTAssertEqual(
            diff.diagnosticSuggestions.addedMatches.map(\.ruleID),
            ["r2"])
        XCTAssertEqual(
            diff.diagnosticSuggestions.removedMatches.map(\.ruleID),
            ["r3"])
        XCTAssertEqual(
            diff.diagnosticSuggestions.retainedMatches.map(\.ruleID),
            ["r1"])
        XCTAssertTrue(
            diff.diagnosticSuggestions.addedRecommendations
                .contains { $0.text == "replace U4800" })
        XCTAssertTrue(
            diff.diagnosticSuggestions.removedRecommendations
                .contains { $0.text == "old suggestion" })
        XCTAssertTrue(
            diff.diagnosticSuggestions.confidenceChanges.contains {
                $0.ruleID == "r1"
                    && $0.previous == .commonDirection
                    && $0.current == .hardwareVerified
            })
        XCTAssertEqual(
            diff.diagnosticSuggestions.changedRuleIDs,
            ["r1", "r2", "r3"])

        // Deterministic output: same sessions and reordered match arrays.
        let currentReordered = ECIDHistorySession(
            sessionID: current.sessionID,
            identity: current.identity,
            startedAt: current.startedAt,
            board: current.board,
            outcome: current.outcome,
            stuckStep: current.stuckStep,
            checkpoints: current.checkpoints,
            diagnosticMatches: current.diagnosticMatches.reversed())
        XCTAssertEqual(
            diff,
            BoardSessionDiffEngine.compare(
                previous: previous,
                current: currentReordered))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(
            try encoder.encode(diff),
            try encoder.encode(BoardSessionDiffEngine.diff(
                previous: previous,
                current: currentReordered)))
    }

    func testDiffHandlesSuccessUnchangedAndMissingEvidence() throws {
        let identity = try XCTUnwrap(
            ECIDHistoryIdentity(raw: "0x00000000000000A1"))
        let failed = ECIDHistorySession(
            sessionID: "20260101-failed",
            identity: identity,
            startedAt: date(100),
            outcome: .failure,
            stuckStep: SessionStuckStep(
                step: "0x1308 (update_madea)",
                checkpointID: "0x1308",
                name: "update_madea",
                stageOrdinal: 0,
                source: .checkpointFailure))
        let succeeded = ECIDHistorySession(
            sessionID: "20260101-succeeded",
            identity: identity,
            startedAt: date(300),
            outcome: .success,
            checkpoints: [
                checkpoint(
                    id: "0x1308",
                    name: "update_madea",
                    result: .passed,
                    ordinal: 0)
            ])
        let succeededDiff = BoardSessionDiffEngine.compare(
            previous: failed,
            current: succeeded)
        XCTAssertEqual(succeededDiff.progression, .succeeded)
        XCTAssertEqual(succeededDiff.current.stuckStep, nil)

        let unchangedDiff = BoardSessionDiffEngine.compare(
            previous: failed,
            current: failed)
        XCTAssertEqual(unchangedDiff.progression, .unchanged)

        let laterStage = ECIDHistorySession(
            sessionID: "20260101-later",
            identity: identity,
            startedAt: date(300),
            outcome: .failure,
            stuckStep: SessionStuckStep(
                step: "0x1401 (ramrod_execute_command)",
                checkpointID: "0x1401",
                name: "ramrod_execute_command",
                stageOrdinal: 1,
                source: .checkpointFailure),
            checkpoints: [
                checkpoint(
                    id: "0x1308",
                    name: "update_madea",
                    result: .failed,
                    ordinal: 0),
                checkpoint(
                    id: "0x1401",
                    name: "ramrod_execute_command",
                    result: .failed,
                    ordinal: 1)
            ])
        let advancedDiff = BoardSessionDiffEngine.compare(
            previous: failed,
            current: laterStage)
        XCTAssertEqual(advancedDiff.progression, .advancedToNewStage)
        XCTAssertFalse(advancedDiff.passedPreviousCheckpoint)

        let regressedDiff = BoardSessionDiffEngine.compare(
            previous: laterStage,
            current: failed)
        XCTAssertEqual(regressedDiff.progression, .regressed)

        let sparseA = ECIDHistorySession(sessionID: "20260101-sparse-a")
        let sparseB = ECIDHistorySession(
            sessionID: "20260101-sparse-b",
            outcome: .failure)
        let sparseDiff = BoardSessionDiffEngine.compare(
            previous: sparseA,
            current: sparseB)
        XCTAssertEqual(sparseDiff.progression, .insufficientData)
        XCTAssertNil(sparseDiff.sameIdentity)
        XCTAssertFalse(sparseDiff.summaryText.isEmpty)
        XCTAssertFalse(sparseDiff.hasDiagnosticChanges)

        let aggregate = ECIDHistoryAggregate(
            identity: identity,
            sessions: [failed, succeeded])
        XCTAssertEqual(
            BoardSessionDiffEngine.compareLastTwo(in: aggregate)?.progression,
            .succeeded)
        XCTAssertNil(BoardSessionDiffEngine.compareLastTwo(
            in: ECIDHistoryAggregate(identity: identity, sessions: [failed])))
    }

    // MARK: - Redacted repair receipt

    func testRedactedReceiptOmitsECIDSerialUserNameAndPaths() throws {
        let canonical = "00000000ABCDEF12"
        let identity = try XCTUnwrap(
            ECIDHistoryIdentity(raw: "0x" + canonical.lowercased()))
        XCTAssertEqual(identity.canonicalHex, canonical)
        let serial = "C02R11TEST99"
        let currentUser = NSUserName()
        let note = """
        board reflowed; serial \(serial); ECID 0x\(canonical) \
        / decimal \(identity.canonicalDecimal); user \(currentUser); \
        path /Users/r11tester/Library/Application Support/MRA/DeepRestore/20260101-abcdef12 \
        /Volumes/Repair/private; mail r11tester@example.com
        """
        let session = ECIDHistorySession(
            sessionID: "20260101-receipt",
            identity: identity,
            board: board(),
            outcome: .failure,
            stuckStep: SessionStuckStep(
                step: "0x1308 (update_madea)",
                checkpointID: "0x1308",
                name: "update_madea",
                source: .checkpointFailure),
            note: note,
            deviceSerialNumber: serial)

        let receipt = RepairReceipt.make(session: session)
        let text = receipt.redactedReceipt()
        let forbidden = [
            canonical,
            canonical.lowercased(),
            "0x" + canonical,
            "0x" + canonical.lowercased(),
            identity.canonicalDecimal,
            serial,
            "r11tester",
            currentUser,
            "/Users/",
            "/Volumes/",
            "Application Support",
            "example.com"
        ]
        for sensitive in forbidden where !sensitive.isEmpty {
            XCTAssertFalse(
                text.contains(sensitive),
                "receipt leaked '\(sensitive)':\n\(text)")
        }

        XCTAssertTrue(text.contains("MRA Repair Receipt"))
        XCTAssertTrue(text.contains("MacBookPro18,3"))
        XCTAssertEqual(receipt.maskedECID, "…CDEF12")
        XCTAssertTrue(text.contains("ECID: …CDEF12"))
        XCTAssertTrue(text.contains("0x1308 (update_madea)"))
        XCTAssertTrue(text.contains("Final restore outcome: failure"))
        XCTAssertTrue(text.contains("Notes:"))
        XCTAssertNotEqual(text, "Notes: none")

        // The receipt model itself is already scrubbed.
        XCTAssertFalse(receipt.notes?.contains(serial) ?? false)
        XCTAssertFalse(receipt.notes?.contains("r11tester") ?? false)
        XCTAssertFalse(receipt.failureCheckpoint?.contains(canonical) ?? false)

        // Deterministic, and aggregate one-click path works.
        XCTAssertEqual(
            receipt.redactedReceipt(),
            RepairReceipt.make(session: session).redactedReceipt())
        let aggregate = ECIDHistoryAggregate(
            identity: identity,
            sessions: [session])
        XCTAssertEqual(
            RepairReceipt.make(aggregate: aggregate)?.redactedReceipt(),
            repairReceiptVariant(session: session, aggregate: aggregate))
        XCTAssertEqual(
            RepairReceipt.redactedReceipt(for: session),
            text)

        // Missing notes/checkpoint never crashes and never invents content.
        let bare = ECIDHistorySession(
            sessionID: "20260101-bare",
            identity: identity,
            outcome: .unknown)
        let bareText = RepairReceipt.make(session: bare).redactedReceipt()
        XCTAssertTrue(bareText.contains("Notes: none"))
        XCTAssertTrue(bareText.contains("Failure checkpoint: none"))
        XCTAssertTrue(bareText.contains("ECID: …CDEF12"))
    }

    func testEmptyAggregationAndReceiptWithoutIdentity() {
        let empty = ECIDHistoryAggregator.aggregate([])
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(empty.aggregates, [])
        XCTAssertEqual(empty.refusals, [])

        let legacy = makeRecord(
            id: "20260101-legacy-empty",
            deviceResult: "unknown")
            .ecidHistorySession()
        XCTAssertEqual(legacy.maskedECID, "unavailable")
        let receipt = RepairReceipt.make(session: legacy)
        XCTAssertEqual(receipt.maskedECID, "unavailable")
        XCTAssertNil(receipt.notes)
        XCTAssertNil(receipt.failureCheckpoint)
        XCTAssertEqual(receipt.finalRestoreOutcome, "unknown")
        XCTAssertTrue(receipt.redactedReceipt().contains("ECID: unavailable"))
        XCTAssertNil(RepairReceipt.make(
            aggregate: ECIDHistoryAggregate(
                identity: ECIDHistoryIdentity(canonicalHex: "00000000000000A1")!,
                sessions: [])))
    }

    // MARK: - Helper

    private func repairReceiptVariant(
        session: ECIDHistorySession,
        aggregate: ECIDHistoryAggregate
    ) -> String? {
        RepairReceipt.make(aggregate: aggregate)?
            .redactedReceipt()
    }
}
