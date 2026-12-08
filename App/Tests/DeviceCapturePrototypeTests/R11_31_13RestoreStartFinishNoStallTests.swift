import Foundation
import XCTest
@testable import DeviceCapturePrototype

@MainActor
final class R11_31_13RestoreStartFinishNoStallTests: XCTestCase {
    func testDFUStartupProbesAreInfoWithHelperPrefix() {
        let lines = [
            "2026-12-03 20:00:00.000 mra-deep-restore-helper[7031:de58]: failed to get board config from dfu mode device",
            "2026-12-03 20:00:00.000 mra-deep-restore-helper[7031:de58]: failed to get serial number from dfu mode device",
            "2026-12-03 20:00:00.000 mra-deep-restore-helper[7031:de58]: failed to create recovery os variant , no recovery variant in options nor restore variant.",
            "2026-12-03 20:00:00.000 mra-deep-restore-helper[7031:de58]: failed to get board config from dfu mode device restore failed tss",
        ]
        for (index, line) in lines.enumerated() {
            let result = RestoreLiveChineseTranslator.translate(
                line: line, source: .prewarmFramework,
                timestampText: "2026-12-03 20:00:00.000")
            XCTAssertNotNil(result)
            if index < 3 {
                XCTAssertEqual(result?.kind, .info, line)
                XCTAssertFalse(result?.text.hasPrefix("故障：") == true, line)
                XCTAssertFalse(result?.text.contains("failed") == true,
                               "常规探测不得附原始英文行：\(line)")
            } else {
                XCTAssertEqual(result?.kind, .fault, line)
            }
        }
    }

    func testNativeRendererIncrementalAppendDoesNotFullRebuild() {
        let attemptID = UUID()
        func record(_ seq: UInt64) -> RestoreLiveLogRecord {
            RestoreLiveLogRecord(
                id: UUID(), attemptID: attemptID, source: .prewarmStdout,
                sequence: seq, timestampText: "20:00:0\(seq)",
                kind: .progress, chineseText: "进度\(seq)", rawOriginalLine: nil)
        }
        let renderer = RestoreLiveLogTextRenderer()
        var first = RestoreLiveLogSnapshot.chinese(records: [record(1)])
        XCTAssertTrue(renderer.render(first))
        XCTAssertEqual(renderer.fullRebuildCount, 1)
        first.records.append(record(2))
        XCTAssertTrue(renderer.render(first))
        XCTAssertEqual(renderer.appendPassCount, 1)
        XCTAssertEqual(renderer.fullRebuildCount, 1)
        XCTAssertTrue(renderer.textStorage.string.contains("进度2"))
    }

    func testIncrementalAppendKeepsSingleFullRebuildForTwoThousandRecords() {
        let attemptID = UUID()
        var snapshot = RestoreLiveLogSnapshot.chinese(records: [])
        let renderer = RestoreLiveLogTextRenderer()
        let started = Date()
        for seq in 1...2_000 {
            snapshot.records.append(RestoreLiveLogRecord(
                id: UUID(), attemptID: attemptID, source: .prewarmStdout,
                sequence: UInt64(seq), timestampText: "20:00:00",
                kind: .progress, chineseText: "进度\(seq)", rawOriginalLine: nil))
            XCTAssertTrue(renderer.render(snapshot))
        }
        XCTAssertEqual(renderer.fullRebuildCount, 1,
                       "增量追加不得触发整文档重建")
        XCTAssertEqual(renderer.appendPassCount, 1_999,
                       "第 1 次是整文档构建，其余 1,999 次必须是增量追加")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3.0,
                          "2,000 条增量渲染不得出现主线程卡顿")
    }
}
