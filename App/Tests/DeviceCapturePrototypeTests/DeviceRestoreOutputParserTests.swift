import Foundation
import XCTest
@testable import DeviceCapturePrototype
import RestoreLogEngine

final class DeviceRestoreOutputParserTests: XCTestCase {
    private let start = "==== device restore output ===="
    private let end = "==== end of device restore output ===="

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("deep-parser-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func parse(_ data: Data, annotation: DeviceRestoreCoverageAnnotation? = nil) -> DeviceRestoreOutputResult {
        DeviceRestoreOutputParser.parse(data: data, annotation: annotation)
    }

    func testPoCShapeByteAndLineAccounting() {
        // 3,088 lines; content excluding newlines is 175,113 bytes, so the
        // body content after the start-marker LF is 178,201 bytes and the
        // bytes between marker texts are 178,202.
        let baseLine = String(repeating: "x", count: 56)
        var lines = [String]()
        lines.reserveCapacity(3088)
        lines.append(String(repeating: "x", count: 56 + 2185))
        for _ in 1..<3088 { lines.append(baseLine) }
        let body = lines.joined(separator: "\n") + "\n"
        XCTAssertEqual(body.utf8.count, 178_201)
        let data = Data((start + "\n" + body + end + "\n").utf8)
        let result = parse(data)
        XCTAssertEqual(result.state, .complete)
        XCTAssertEqual(result.blockCount, 1)
        let block = try! XCTUnwrap(result.blocks.first)
        XCTAssertEqual(block.bodyByteCount, 178_201)
        XCTAssertEqual(block.bodyLineCount, 3_088)
        XCTAssertFalse(block.hasEllipsis)
        XCTAssertEqual(block.closure, .complete)
    }

    func testStatesMissingEndNestedEndWithoutStartAndAnnotation() {
        let missing = parse(Data((start + "\na\n").utf8))
        XCTAssertEqual(missing.state, .partial)
        XCTAssertEqual(missing.blocks.first?.closure, .missingEnd)
        XCTAssertEqual(missing.blocks.first?.bodyByteCount, 2) // "a\n"

        let nested = parse(Data((start + "\na\n" + start + "\nb\n" + end + "\n").utf8))
        XCTAssertEqual(nested.blockCount, 2)
        XCTAssertEqual(nested.state, .partial)
        XCTAssertEqual(nested.blocks[0].closure, .missingEnd)
        XCTAssertEqual(nested.blocks[1].closure, .complete)

        XCTAssertEqual(parse(Data((end + "\n").utf8)).state, .noMarkers)
        XCTAssertEqual(parse(Data(), annotation: .unavailable).state, .unavailable)
        XCTAssertEqual(parse(Data((end + "\n").utf8), annotation: .unavailable).state, .unavailable)

        let annotatedWithBlock = parse(Data((start + "\nbody\n" + end + "\n").utf8), annotation: .unavailable)
        XCTAssertEqual(annotatedWithBlock.state, .complete)
        XCTAssertTrue(annotatedWithBlock.annotationIgnoredWithBlocks)
    }

    func testEllipsisEmptyBodyMultipleAndCRLF() {
        let truncated = parse(Data((start + "\nbody\n<…>\n" + end + "\n").utf8))
        XCTAssertEqual(truncated.state, .partial)
        XCTAssertEqual(truncated.blocks.first?.closure, .truncated)
        XCTAssertTrue(truncated.blocks.first?.hasEllipsis == true)

        let empty = parse(Data((start + "\n" + end + "\n").utf8))
        XCTAssertEqual(empty.state, .partial)
        XCTAssertEqual(empty.blocks.first?.closure, .truncated)

        let multi = parse(Data((start + "\na\n" + end + "\n" + start + "\nb\n" + end + "\n").utf8))
        XCTAssertEqual(multi.state, .complete)
        XCTAssertTrue(multi.isMultiple)
        XCTAssertEqual(multi.blockCount, 2)

        let crlf = parse(Data((start + "\r\nline\r\n" + end + "\r\n").utf8))
        XCTAssertEqual(crlf.state, .complete)
        XCTAssertEqual(crlf.blocks.first?.bodyLineCount, 1)
        XCTAssertEqual(crlf.blocks.first?.bodyByteCount, 6) // "line" + CR LF
    }

    func testNoFinalNewlineAndEmpty() {
        let noFinal = parse(Data((start + "\nline").utf8))
        XCTAssertEqual(noFinal.state, .partial)
        XCTAssertEqual(noFinal.blocks.first?.closure, .missingEnd)
        XCTAssertEqual(noFinal.blocks.first?.bodyLineCount, 1)
        XCTAssertEqual(noFinal.blocks.first?.bodyByteCount, 4)
    }

    func testBriefKeepsFourRetriesCJKAndErrorChainWithinCap() throws {
        let root = try makeRoot()
        let raw = root.appendingPathComponent("restore.log")
        var events = [
            jsonEvent("2026-11-22 10:41:58.000000+0800", "Started checkpoint id: 0x1308 (update_madea)"),
            jsonEvent("2026-11-22 10:41:58.100000+0800", "Checkpoint 0x1308 (update_madea) failed with result: -1"),
            jsonEvent("2026-11-22 10:41:58.200000+0800", "CFError domain:AMRestoreErrorDomain code:-1 description:failed to update device firmware"),
            jsonEvent("2026-11-22 10:41:58.300000+0800", "CFError domain:RamrodErrorDomain code:7 description:update_madea: /usr/bin/update_mcdp29xx returned 1 ECID=0011223344556677")
        ]
        var bodyLines: [String] = []
        for i in 1...4 {
            bodyLines.append("retry attempt #\(i): update_madea")
            bodyLines.append("error: Could not find device")
            bodyLines.append("exit status: 1")
            bodyLines.append("中文上下文：第\(i)轮重试，芯片校验失败")
        }
        bodyLines.append("ECID=0011223344556677")
        bodyLines.append(String(repeating: "中文正文填充 ", count: 4_500)) // >150 KiB
        let rawText = events.joined(separator: "\n") + "\n" +
            start + "\n" + bodyLines.joined(separator: "\n") + "\n" + end + "\n"
        try Data(rawText.utf8).write(to: raw)
        let rawBefore = try Data(contentsOf: raw)
        let metrics = try DiagnosticLogBuilder.build(
            fromRaw: raw,
            to: root.appendingPathComponent("diagnostic.log"))
        let deep = try DeviceRestoreOutputParser.parse(url: raw)
        let brief = try DiagnosticBriefBuilder.build(
            rawURL: raw, metrics: metrics, coverageText: "", deepCoverage: deep)
        XCTAssertLessThanOrEqual(Data(brief.utf8).count, DiagnosticBriefBuilder.maximumBytes)
        for i in 1...4 {
            XCTAssertTrue(brief.contains("retry attempt #\(i)"), "missing retry \(i)")
        }
        XCTAssertTrue(brief.lowercased().contains("could not find device"))
        XCTAssertTrue(brief.contains("exit status: 1"))
        XCTAssertTrue(brief.contains("AMRestoreErrorDomain"))
        XCTAssertTrue(brief.contains("RamrodErrorDomain"))
        XCTAssertTrue(brief.contains("update_mcdp29xx"))
        XCTAssertFalse(brief.contains("0011223344556677"))
        XCTAssertTrue(brief.contains("[REDACTED]"))
        XCTAssertTrue(brief.contains("AMRestoreErrorDomain"))
        XCTAssertEqual(try Data(contentsOf: raw), rawBefore)
        XCTAssertFalse(brief.contains("## 5. 设备端 Restore Output 摘录（如有）"))
    }

    func testPassivePathHasNoDeepSectionAndStatesPrint() throws {
        let root = try makeRoot()
        let raw = root.appendingPathComponent("restore.log")
        let line = jsonEvent("2026-11-22 10:41:58.000000+0800", "Checkpoint 0x1308 (update_madea) failed with result: -1")
        try Data((line + "\n").utf8).write(to: raw)
        let metrics = try DiagnosticLogBuilder.build(
            fromRaw: raw, to: root.appendingPathComponent("diag.log"))
        let passive = try DiagnosticBriefBuilder.build(rawURL: raw, metrics: metrics, coverageText: "")
        XCTAssertFalse(passive.contains("Device Restore Output 核心报错摘录"))
        XCTAssertTrue(passive.contains("## 5. 设备端 Restore Output"))

        let deep = try DeviceRestoreOutputParser.parse(url: raw)
        let deepBrief = try DiagnosticBriefBuilder.build(
            rawURL: raw, metrics: metrics, coverageText: "", deepCoverage: deep)
        XCTAssertTrue(deepBrief.contains("coverage_state: `noMarkers`"))
        XCTAssertTrue(deepBrief.contains("Device Restore Output 核心报错摘录"))
        XCTAssertFalse(passive.contains("coverage_state:"))
    }

    func testRLMDivergenceForLongBlockIsExpectedNotEquality() throws {
        let root = try makeRoot()
        let raw = root.appendingPathComponent("restore.log")
        var lines = [String]()
        lines.append(start)
        for i in 0..<3_088 { lines.append("line-\(i)") }
        lines.append(end)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: raw)
        let app = try DeviceRestoreOutputParser.parse(url: raw)
        XCTAssertEqual(app.blocks.first?.bodyLineCount, 3_088)
        let metrics = try DiagnosticLogBuilder.build(
            fromRaw: raw, to: root.appendingPathComponent("diag.log"))
        XCTAssertGreaterThanOrEqual(metrics.deviceRestoreBlocks, 1)
        XCTAssertLessThanOrEqual(metrics.deviceRestoreBlockLines, 257)
        XCTAssertGreaterThanOrEqual(metrics.blockTruncatedCount, 1)
    }

    func testEveryTopLevelStateIsPrintedAndUnavailableUsesAnnotation() throws {
        let root = try makeRoot()
        let body = "body\n"
        let completeRaw = root.appendingPathComponent("complete.log")
        try Data((start + "\n" + body + end + "\n").utf8).write(to: completeRaw)
        let complete = try DeviceRestoreOutputParser.parse(url: completeRaw)
        let completeMetrics = try DiagnosticLogBuilder.build(
            fromRaw: completeRaw, to: root.appendingPathComponent("complete-diag.log"))
        let completeBrief = try DiagnosticBriefBuilder.build(
            rawURL: completeRaw, metrics: completeMetrics,
            coverageText: "", deepCoverage: complete)
        XCTAssertTrue(completeBrief.contains("coverage_state: `complete`"))

        let partialRaw = root.appendingPathComponent("partial.log")
        try Data((start + "\nbody\n").utf8).write(to: partialRaw)
        let partial = try DeviceRestoreOutputParser.parse(url: partialRaw)
        let partialMetrics = try DiagnosticLogBuilder.build(
            fromRaw: partialRaw, to: root.appendingPathComponent("partial-diag.log"))
        let partialBrief = try DiagnosticBriefBuilder.build(
            rawURL: partialRaw, metrics: partialMetrics,
            coverageText: "", deepCoverage: partial)
        XCTAssertTrue(partialBrief.contains("coverage_state: `partial`"))

        let noneRaw = root.appendingPathComponent("none.log")
        try Data("ordinary line\n".utf8).write(to: noneRaw)
        let none = try DeviceRestoreOutputParser.parse(url: noneRaw)
        let noneMetrics = try DiagnosticLogBuilder.build(
            fromRaw: noneRaw, to: root.appendingPathComponent("none-diag.log"))
        let noneBrief = try DiagnosticBriefBuilder.build(
            rawURL: noneRaw, metrics: noneMetrics, coverageText: "", deepCoverage: none)
        XCTAssertTrue(noneBrief.contains("coverage_state: `noMarkers`"))

        let unavailable = try DeviceRestoreOutputParser.parse(url: noneRaw, annotation: .unavailable)
        let unavailableBrief = try DiagnosticBriefBuilder.build(
            rawURL: noneRaw, metrics: noneMetrics, coverageText: "", deepCoverage: unavailable)
        XCTAssertTrue(unavailableBrief.contains("coverage_state: `unavailable`"))
        XCTAssertTrue(unavailableBrief.contains("可信采集注解"))
    }

    func testNearCapDeepBriefKeepsErrorChainAndWholeScalars() throws {
        let root = try makeRoot()
        let raw = root.appendingPathComponent("nearcap.log")
        let events = [
            jsonEvent("2026-11-22 10:41:58.000000+0800", "Started checkpoint id: 0x1308 (update_madea)"),
            jsonEvent("2026-11-22 10:41:58.100000+0800", "Checkpoint 0x1308 (update_madea) failed with result: -1"),
            jsonEvent("2026-11-22 10:41:58.200000+0800", "CFError domain:AMRestoreErrorDomain code:-1 description:failed to update device firmware"),
            jsonEvent("2026-11-22 10:41:58.300000+0800", "CFError domain:RamrodErrorDomain code:7 description:update_madea: /usr/bin/update_mcdp29xx returned 1")
        ]
        let body = String(repeating: "中文正文 \n", count: 8_000)
        try Data((events.joined(separator: "\n") + "\n" + start + "\n" + body + end + "\n").utf8).write(to: raw)
        let metrics = try DiagnosticLogBuilder.build(
            fromRaw: raw, to: root.appendingPathComponent("nearcap-diag.log"))
        let deep = try DeviceRestoreOutputParser.parse(url: raw)
        let brief = try DiagnosticBriefBuilder.build(
            rawURL: raw, metrics: metrics, coverageText: "UPDATER_OUTPUT_STATUS=capturedComplete",
            updaterOutputText: String(repeating: "updater noise\n", count: 4_000),
            deepCoverage: deep)
        let data = Data(brief.utf8)
        XCTAssertLessThanOrEqual(data.count, DiagnosticBriefBuilder.maximumBytes)
        XCTAssertTrue(brief.contains("AMRestoreErrorDomain"), "error chain must survive budget")
        XCTAssertTrue(brief.contains("Device Restore Output 核心报错摘录"))
        XCTAssertFalse(brief.unicodeScalars.contains { $0 == "\u{FFFD}" })
    }

    /// 向后兼容覆盖统计：四种状态都必须只靠既有字段名表达，旧版被动包缺失
    /// `DEVICE_RESTORE_OUTPUT_*` 且 `DEEP_DIAGNOSTIC_MODE: NO`。
    func testBackwardCompatibleCoverageFieldsForAllFourStates() throws {
        let root = try makeRoot()

        func brief(_ name: String, _ data: Data,
                   annotation: DeviceRestoreCoverageAnnotation? = nil) throws -> String {
            let raw = root.appendingPathComponent("\(name).log")
            try data.write(to: raw)
            let metrics = try DiagnosticLogBuilder.build(
                fromRaw: raw, to: root.appendingPathComponent("\(name)-diag.log"))
            let deep = try DeviceRestoreOutputParser.parse(url: raw, annotation: annotation)
            return try DiagnosticBriefBuilder.build(
                rawURL: raw, metrics: metrics, coverageText: "", deepCoverage: deep)
        }

        // complete：正文 = 起始标记行终止符 + "body\n" = 6 字节 / 1 行。
        let complete = try brief("complete", Data((start + "\nbody\n" + end + "\n").utf8))
        XCTAssertTrue(complete.contains("- DEVICE_RESTORE_OUTPUT_STATE: `complete`"))
        XCTAssertTrue(complete.contains("- DEVICE_RESTORE_OUTPUT_BLOCKS: 1"))
        XCTAssertTrue(complete.contains("- DEVICE_RESTORE_OUTPUT_BYTES: 5"))
        XCTAssertTrue(complete.contains("- DEVICE_RESTORE_OUTPUT_LINES: 1"))
        XCTAssertTrue(complete.contains("- DEVICE_RESTORE_OUTPUT_COMPLETE: YES"))
        XCTAssertTrue(complete.contains("- DEEP_DIAGNOSTIC_MODE: YES"))

        // 多块：按出现顺序独立配对；每块正文分别为 3 字节与 4 字节，合计 7 字节 / 2 行（不含标记行）。
        let multiData = Data((start + "\na\n" + end + "\n"
            + start + "\nbb\n" + end + "\n").utf8)
        let multi = try brief("multi", multiData)
        XCTAssertTrue(multi.contains("- DEVICE_RESTORE_OUTPUT_BLOCKS: 2"))
        XCTAssertTrue(multi.contains("- DEVICE_RESTORE_OUTPUT_BYTES: 5"))
        XCTAssertTrue(multi.contains("- DEVICE_RESTORE_OUTPUT_LINES: 2"))
        XCTAssertTrue(multi.contains("- DEVICE_RESTORE_OUTPUT_COMPLETE: YES"))
        XCTAssertTrue(multi.contains("摘录来源: 块 #1"))
        XCTAssertTrue(multi.contains("摘录来源: 块 #2"))

        // partial：缺结束标记。
        let partial = try brief("partial", Data((start + "\nbody\n").utf8))
        XCTAssertTrue(partial.contains("- DEVICE_RESTORE_OUTPUT_STATE: `partial`"))
        XCTAssertTrue(partial.contains("- DEVICE_RESTORE_OUTPUT_COMPLETE: NO"))

        // noMarkers。
        let none = try brief("none", Data("ordinary line\n".utf8))
        XCTAssertTrue(none.contains("- DEVICE_RESTORE_OUTPUT_STATE: `noMarkers`"))
        XCTAssertTrue(none.contains("- DEVICE_RESTORE_OUTPUT_BYTES: 0"))
        XCTAssertTrue(none.contains("- DEVICE_RESTORE_OUTPUT_LINES: 0"))
        XCTAssertTrue(none.contains("- DEVICE_RESTORE_OUTPUT_COMPLETE: NO"))

        // unavailable：只由可信注解给出，绝不嗅探原始字符串。
        let unavailable = try brief(
            "unavailable", Data("ordinary line\n".utf8), annotation: .unavailable)
        XCTAssertTrue(unavailable.contains("- DEVICE_RESTORE_OUTPUT_STATE: `unavailable`"))
        XCTAssertTrue(unavailable.contains("- DEVICE_RESTORE_OUTPUT_COMPLETE: NO"))

        // 被动包：深度字段整体缺席，可据此推断被动模式。
        let passiveRaw = root.appendingPathComponent("passive.log")
        try Data((start + "\nbody\n" + end + "\n").utf8).write(to: passiveRaw)
        let passiveMetrics = try DiagnosticLogBuilder.build(
            fromRaw: passiveRaw, to: root.appendingPathComponent("passive-diag.log"))
        let passive = try DiagnosticBriefBuilder.build(
            rawURL: passiveRaw, metrics: passiveMetrics, coverageText: "")
        XCTAssertTrue(passive.contains("- DEEP_DIAGNOSTIC_MODE: NO"))
        XCTAssertFalse(passive.contains("DEVICE_RESTORE_OUTPUT_STATE"))
        XCTAssertFalse(passive.contains("DEVICE_RESTORE_OUTPUT_BYTES"))
    }

    /// 忠实还原 MobileDevice **文件日志**（纯文本，而非 unified-log JSON）的失败形态。
    ///
    /// 形态仅取自 POC_REPORT.md §5d 的引文形状，不含任何真实 ECID/序列号。
    func testMobileDeviceFileLogShapeSurvivesDeepBriefBudget() throws {
        let root = try makeRoot()
        let raw = root.appendingPathComponent("restore.log")

        func stamp(_ seconds: Int) -> String {
            String(format: "[00:%02d:%02d.0000-GMT]", seconds / 60, seconds % 60)
        }
        var lines: [String] = []
        lines.append("\(stamp(0)) Listener changed, generation now 1")
        lines.append("\(stamp(1)) CHECKPOINT FAILURE: FIRMWARE:[0x1308] update_madea")
        lines.append("\(stamp(2)) update_madea: /usr/bin/update_mcdp29xx returned 1")
        lines.append("\(stamp(3)) [...0x0635] update_device_firmware")
        lines.append("\(stamp(4)) failed to update device firmware")
        lines.append("\(stamp(5)) ramrod firmware update failed")
        lines.append("\(stamp(6)) [...0x067B] perform_restore_installing")
        lines.append("\(stamp(7)) CFError domain:AMRestoreErrorDomain code:-1 description:failed to update device firmware")
        lines.append("\(stamp(8)) CFError domain:AMRestoreErrorDomain code:-1 description:ramrod firmware update failed")
        lines.append("\(stamp(9)) CFError domain:RamrodErrorDomain code:7 description:update_madea: /usr/bin/update_mcdp29xx returned 1")
        lines.append("\(stamp(10)) Restore failed (result = -1)")
        lines.append("\(stamp(11)) Finished RestoreOS Restore Phase: Failed")

        // 设备端正文块：4 轮 updater 重试 + 大量高频刷屏行 + 中日文上下文。
        var body: [String] = []
        for round in 1...4 {
            body.append("entering update_madea (round \(round))")
            body.append("executing /usr/bin/update_mcdp29xx")
            body.append("error: Could not find device")
            body.append("waiting for child to exit")
            body.append("child exited")
            body.append("exit status: 1")
            body.append("中文上下文：第 \(round) 轮重试，芯片无响应")
            body.append("日本語コンテキスト：\(round) 回目の再試行")
        }
        for index in 0..<2_400 {
            body.append("ASR RESTORE PROGRESS: \(index)")
            body.append("ramrod_display_set_granular_progress_forced: \(index)")
            body.append("restore-step-uptime = \(index) restore-step-user-progress = \(index % 100)")
        }
        let bodyText = body.joined(separator: "\n") + "\n"
        XCTAssertGreaterThan(bodyText.utf8.count, 150 * 1024, "正文必须超过 150 KiB")

        let full = (lines + [start, bodyText + end]).joined(separator: "\n") + "\n"
        try Data(full.utf8).write(to: raw)

        let metrics = try DiagnosticLogBuilder.build(
            fromRaw: raw, to: root.appendingPathComponent("diag.log"))
        let deep = try DeviceRestoreOutputParser.parse(url: raw)
        XCTAssertEqual(deep.state, .complete)
        XCTAssertEqual(deep.blocks.first?.bodyLineCount, body.count)

        let brief = try DiagnosticBriefBuilder.build(
            rawURL: raw, metrics: metrics, coverageText: "", deepCoverage: deep)
        let bytes = Data(brief.utf8).count
        XCTAssertLessThanOrEqual(bytes, DiagnosticBriefBuilder.maximumBytes)

        // 四轮重试必须按顺序全部保留，不能被去重成一轮。
        var searchStart = brief.startIndex
        for round in 1...4 {
            let needle = "entering update_madea (round \(round))"
            guard let found = brief.range(of: needle, range: searchStart..<brief.endIndex) else {
                XCTFail("round \(round) missing or out of order")
                return
            }
            searchStart = found.upperBound
        }
        XCTAssertTrue(brief.contains("Could not find device"))
        XCTAssertTrue(brief.contains("exit status: 1"))
        XCTAssertTrue(brief.contains("CHECKPOINT FAILURE"))
        XCTAssertTrue(brief.contains("RamrodErrorDomain"))
        XCTAssertTrue(brief.contains("Restore failed (result = -1)"))
        // 高频刷屏行必须被过滤。
        XCTAssertFalse(brief.contains("ASR RESTORE PROGRESS:"))
        XCTAssertFalse(brief.contains("ramrod_display_set_granular_progress_forced:"))
        // 派生文本不含替换字符，说明没有截断多字节字符。
        XCTAssertFalse(brief.unicodeScalars.contains { $0 == "\u{FFFD}" })
    }

    private func jsonEvent(_ timestamp: String, _ message: String) -> String {
        let object: [String: Any] = ["timestamp": timestamp, "eventMessage": message]
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(data: data, encoding: .utf8)!
    }
}
