import Foundation
import XCTest
@testable import DeviceCapturePrototype
import RestoreLogEngine

final class DiagnosticBriefBuilderTests: XCTestCase {
    func testSyntheticBriefIsBoundedAndContainsFailureChainWithoutProgress() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("brief-synthetic-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let raw = root.appendingPathComponent("restore.log")
        let eventLines = [
            jsonEvent("2026-11-21 18:23:44.000000+0800", "Started checkpoint id: 0x1308 (update_madea)"),
            jsonEvent("2026-11-21 18:24:00.000000+0800", "operation 2 progress 50"),
            jsonEvent("2026-11-21 18:25:44.000000+0800", "Checkpoint 0x1308 (update_madea) failed with result: -1"),
            jsonEvent("2026-11-21 18:25:44.800000+0800", "CFError domain:AMRestoreErrorDomain code:-1 description:failed to update device firmware"),
            jsonEvent("2026-11-21 18:25:44.810000+0800", "CFError domain:RamrodErrorDomain code:7 description:update_madea: /usr/bin/update_mcdp29xx returned 1"),
            jsonEvent("2026-11-21 18:25:46.000000+0800", "==== device restore output ====\ncould not complete\n<…>")
        ]
        try Data((eventLines.joined(separator: "\n") + "\n").utf8).write(to: raw)
        let diagnostic = root.appendingPathComponent("diagnostic.log")
        let metrics = try DiagnosticLogBuilder.build(fromRaw: raw, to: diagnostic)
        let coverage = "UPDATER_OUTPUT_STATUS=permission_denied\nUPDATER_STDOUT_PRESENT=NO\n"
        let brief = try DiagnosticBriefBuilder.build(rawURL: raw, metrics: metrics, coverageText: coverage)
        XCTAssertLessThanOrEqual(Data(brief.utf8).count, DiagnosticBriefBuilder.maximumBytes)
        XCTAssertTrue(brief.contains("0x1308 (update_madea)"))
        XCTAssertTrue(brief.contains("AMRestoreErrorDomain"))
        XCTAssertTrue(brief.contains("RamrodErrorDomain"))
        XCTAssertTrue(brief.contains("update_mcdp29xx returned 1"))
        XCTAssertFalse(brief.contains("operation 2 progress"))
        XCTAssertTrue(brief.contains("## 5. 设备端 Restore Output"))
        XCTAssertEqual(metrics.deviceRestoreBlocks, 1)
    }

    func testBoundUpdaterErrorsEnterBriefWithinCap() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("brief-updater-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let raw = root.appendingPathComponent("restore.log")
        let line = jsonEvent("2026-11-21 18:25:44.000000+0800", "Checkpoint 0x1308 (update_madea) failed with result: -1")
        try Data((line + "\n").utf8).write(to: raw)
        let diagnostic = root.appendingPathComponent("diagnostic.log")
        let metrics = try DiagnosticLogBuilder.build(fromRaw: raw, to: diagnostic)
        let body = "i2c aux status: error return=1\ntimeout waiting for mcdp\nordinary line\n"
        let brief = try DiagnosticBriefBuilder.build(
            rawURL: raw, metrics: metrics,
            coverageText: "UPDATER_OUTPUT_STATUS=capturedComplete\nREAL_UPDATER_BODY_CAPTURED=YES\n",
            updaterOutputText: body)
        XCTAssertLessThanOrEqual(Data(brief.utf8).count, DiagnosticBriefBuilder.maximumBytes)
        XCTAssertTrue(brief.contains("Updater Output 关键摘录"))
        XCTAssertTrue(brief.contains("i2c aux status: error return=1"))
        XCTAssertTrue(brief.contains("timeout waiting for mcdp"))
    }

    func testErrorChainBeyondOldWindowIsExtracted() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("brief-deep-error-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let raw = root.appendingPathComponent("restore.log")
        var lines = [jsonEvent("2026-11-21 20:14:37.000000+0800", "Checkpoint 0x1308 (update_madea) failed with result: -1")]
        for i in 0..<120 {
            lines.append(jsonEvent("2026-11-21 20:14:38.\(String(format: "%06d", i))+0800", "noise line \(i)"))
        }
        lines.append(jsonEvent("2026-11-21 20:14:45.000000+0800", "CFError domain:AMRestoreErrorDomain code:-1 description:failed to update device firmware"))
        lines.append(jsonEvent("2026-11-21 20:14:45.100000+0800", "CFError domain:RamrodErrorDomain code:7 description:update_madea: /usr/bin/update_mcdp29xx returned 1"))
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: raw)
        let metrics = try DiagnosticLogBuilder.build(fromRaw: raw, to: root.appendingPathComponent("diag.log"))
        let brief = try DiagnosticBriefBuilder.build(rawURL: raw, metrics: metrics, coverageText: "")
        XCTAssertTrue(brief.contains("AMRestoreErrorDomain"))
        XCTAssertTrue(brief.contains("RamrodErrorDomain"))
        XCTAssertTrue(brief.contains("update_mcdp29xx returned 1"))
        XCTAssertLessThanOrEqual(Data(brief.utf8).count, DiagnosticBriefBuilder.maximumBytes)
    }

    func testContextWindowDropsCFPrefsNoise() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("brief-context-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let raw = root.appendingPathComponent("restore.log")
        var lines: [String] = []
        for i in 0..<12 {
            lines.append(jsonEvent("2026-11-21 18:24:\(String(format: "%02d", i)).000000+0800",
                "found no value for key <private> in CFPrefsSearchListSource com.apple.defaults"))
        }
        lines.append(jsonEvent("2026-11-21 18:25:44.000000+0800", "Checkpoint 0x1308 (update_madea) failed with result: -1"))
        for i in 0..<12 {
            lines.append(jsonEvent("2026-11-21 18:25:\(String(format: "%02d", 45 + i)).000000+0800",
                "found no value for key <private> in CFPrefsSearchListSource com.apple.defaults"))
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: raw)
        let metrics = try DiagnosticLogBuilder.build(fromRaw: raw, to: root.appendingPathComponent("diag.log"))
        let brief = try DiagnosticBriefBuilder.build(rawURL: raw, metrics: metrics, coverageText: "")
        let context = brief.components(separatedBy: "## 4.").last ?? ""
        XCTAssertFalse(context.contains("CFPrefsSearchListSource"))
        XCTAssertTrue(context.contains("0x1308 (update_madea)"))
    }

    func testJSONWrappedTruncatedBlockCountsAsOneBlock() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("brief-block-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let raw = root.appendingPathComponent("restore.log")
        let line = jsonEvent("2026-11-21 18:25:46.000000+0800", "==== device restore output ====\nbody\n<…>")
        try Data((line + "\n").utf8).write(to: raw)
        let diag = root.appendingPathComponent("diagnostic.log")
        let metrics = try DiagnosticLogBuilder.build(fromRaw: raw, to: diag)
        XCTAssertEqual(metrics.deviceRestoreBlocks, 1)
        XCTAssertGreaterThanOrEqual(metrics.deviceRestoreBlockLines, 1)
    }

    func testOfflineSampleReplayWhenRequested() throws {
        guard let sample = ProcessInfo.processInfo.environment["MRA_BRIEF_SAMPLE_RAW"], !sample.isEmpty else {
            throw XCTSkip("MRA_BRIEF_SAMPLE_RAW not set")
        }
        let sampleURL = URL(fileURLWithPath: sample)
        let outDir = URL(
            fileURLWithPath: ProcessInfo.processInfo.environment["MRA_BRIEF_OUT_DIR"]
                ?? "/tmp/mra_brief_verify",
            isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let diagnostic = outDir.appendingPathComponent("diagnostic.log")
        let metrics = try DiagnosticLogBuilder.build(fromRaw: sampleURL, to: diagnostic)
        let coverage = (try? String(contentsOf: URL(fileURLWithPath: sample)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("evidence/EVIDENCE_COVERAGE.ini"), encoding: .utf8)) ?? ""
        let brief = try DiagnosticBriefBuilder.build(rawURL: sampleURL, metrics: metrics, coverageText: coverage)
        try Data(brief.utf8).write(to: outDir.appendingPathComponent("diagnostic_brief.md"))
        print("BRIEF_BYTES=\(Data(brief.utf8).count)")
        print("DEVICE_RESTORE_BLOCKS=\(metrics.deviceRestoreBlocks)")
        print("HAS_UPDATE_MADEA=\(brief.contains("0x1308 (update_madea)"))")
        print("HAS_AMRESTORE=\(brief.contains("AMRestoreErrorDomain"))")
        print("HAS_RAMROD=\(brief.contains("RamrodErrorDomain"))")
        print("HAS_RETURN1=\(brief.contains("update_mcdp29xx returned 1"))")
        XCTAssertLessThanOrEqual(Data(brief.utf8).count, DiagnosticBriefBuilder.maximumBytes)
        XCTAssertGreaterThanOrEqual(metrics.deviceRestoreBlocks, 1)
        XCTAssertTrue(brief.contains("0x1308 (update_madea)"))
        XCTAssertTrue(brief.contains("AMRestoreErrorDomain"))
        XCTAssertTrue(brief.contains("RamrodErrorDomain"))
        XCTAssertTrue(brief.contains("update_mcdp29xx returned 1"))
    }

    private func jsonEvent(_ timestamp: String, _ message: String) -> String {
        let object: [String: Any] = ["timestamp": timestamp, "eventMessage": message]
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(data: data, encoding: .utf8)!
    }
}
