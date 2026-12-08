import Foundation
import XCTest
@testable import RestoreLogEngine

/// R11.31.20b（P1-5）：`RestoreEndWatcher` 默认 `log stream` 谓词必须覆盖终态行。
///
/// 本文件**不是**源码字符串断言：
/// 1. 用 `NSPredicate(format: RestoreEndWatcher.Config().predicate)` 对由真实
///    `log stream --style compact` 样本行解析出的 `(process, eventMessage)` 事件
///    求值，验证谓词能否收进来；
/// 2. 把同样的带时间戳样本行喂给 `RestoreEndWatcher.consume(line:)`，验证结束
///    事实（`hasEnded` / `onEnd`）。
///
/// 旧默认谓词只有 `eventMessage CONTAINS[c] "ACURestoreFirmwareCommand"`，
/// 因此 `ACURestoreFirmwareOperation` / `installFirmware` 的终态行会被
/// `log stream` 直接过滤掉，watcher 永远等不到终态（只能靠 90s 静默兜底）。
final class RestoreEndWatcherPredicateTests: XCTestCase {

    // MARK: - 样本与求值

    /// unified log 事件对象：字段名与 `log stream` 谓词里的键一致。
    private final class LogStreamEvent: NSObject {
        @objc let process: String
        @objc let eventMessage: String

        init(process: String, eventMessage: String) {
            self.process = process
            self.eventMessage = eventMessage
        }
    }

    private struct SampleLine {
        let raw: String
        let process: String
        let eventMessage: String
    }

    /// 解析真实 compact 样本行：`<timestamp> <process>[<pid>]: <message>`。
    private func sample(_ raw: String) throws -> SampleLine {
        let pattern =
            #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{6}[+-]\d{4} ([^\[\]:]+)\[\d+\]: (.*)$"#
        let regex = try NSRegularExpression(pattern: pattern)
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        let match = try XCTUnwrap(
            regex.firstMatch(in: raw, range: range),
            "样本行不是合法的 log stream compact 记录：\(raw)")
        let processRange = try XCTUnwrap(Range(match.range(at: 1), in: raw))
        let messageRange = try XCTUnwrap(Range(match.range(at: 2), in: raw))
        return SampleLine(
            raw: raw,
            process: String(raw[processRange])
                .trimmingCharacters(in: .whitespaces),
            eventMessage: String(raw[messageRange]))
    }

    /// 用默认配置的谓词对真实样本行求值（与 `log stream` 同字段语义）。
    private func defaultPredicateMatches(_ raw: String) throws -> Bool {
        let sample = try sample(raw)
        let predicate = NSPredicate(
            format: RestoreEndWatcher.Config().predicate)
        return predicate.evaluate(
            with: LogStreamEvent(
                process: sample.process,
                eventMessage: sample.eventMessage))
    }

    // 真实样本（来自 Apple Configurator 深度恢复时的 unified log）：
    private let acuOperationSucceededLine =
        "2026-12-05 10:00:00.000000+0800 configurator[123]: ACURestoreFirmwareOperation restore succeeded"
    private let acuOperationFailedLine =
        "2026-12-05 10:00:00.000000+0800 configurator[123]: ACURestoreFirmwareOperation restore failed (0x1)"
    private let acuCommandSucceededLine =
        "2026-12-05 10:00:00.000000+0800 configurator[123]: ACURestoreFirmwareCommand restore succeeded"
    private let installFirmwareCompletedLine =
        "2026-12-05 10:00:00.000000+0800 configurator[123]: installFirmware completed"
    private let installFirmwareCommandLine =
        "2026-12-05 10:00:00.000000+0800 configurator[123]: ACURestoreFirmwareOperation installFirmware command issued"
    private let dfuLine =
        "2026-12-05 10:00:00.000000+0800 kernel[0]: USB device entered DFU mode"
    private let unrelatedLine =
        "2026-12-05 10:00:00.000000+0800 configurator[123]: Restore workspace refreshed"

    // MARK: - 1. 默认谓词必须收进三类终态家族

    func testDefaultPredicateMatchesACURestoreFirmwareOperationTerminalLine() throws {
        XCTAssertTrue(
            try defaultPredicateMatches(acuOperationSucceededLine),
            "P1-5：ACURestoreFirmwareOperation 终态行会被旧谓词过滤掉")
        XCTAssertTrue(
            try defaultPredicateMatches(acuOperationFailedLine),
            "P1-5：ACURestoreFirmwareOperation 失败终态行同样必须被收进来")
    }

    func testDefaultPredicateMatchesACURestoreFirmwareCommandTerminalLine() throws {
        XCTAssertTrue(
            try defaultPredicateMatches(acuCommandSucceededLine),
            "P1-5：既有 ACURestoreFirmwareCommand 覆盖不得回退")
    }

    func testDefaultPredicateMatchesInstallFirmwareTerminalLine() throws {
        XCTAssertTrue(
            try defaultPredicateMatches(installFirmwareCompletedLine),
            "P1-5：installFirmware 终态行会被旧谓词过滤掉")
        XCTAssertTrue(
            try defaultPredicateMatches(installFirmwareCommandLine),
            "P1-5：installFirmware 同一家族都应收进单流")
    }

    // MARK: - 2. 默认谓词不得放大到无关行（DFU/USB 不是结束证据）

    func testDefaultPredicateRejectsUnrelatedAndForeignProcessLines() throws {
        XCTAssertFalse(
            try defaultPredicateMatches(dfuLine),
            "P1-5：DFU/USB 行不是 Restore 终态，绝不能进结束流")
        XCTAssertFalse(
            try defaultPredicateMatches(unrelatedLine),
            "P1-5：无终态关键字的 configurator 行不得进结束流")
        XCTAssertFalse(
            try defaultPredicateMatches(
                "2026-12-05 10:00:00.000000+0800 device_service[9]: ACURestoreFirmwareOperation restore succeeded"),
            "P1-5：非 configurator 进程的恢复行不属于本 watcher")
    }

    // MARK: - 3. watcher 真行为：样本行 → 结束事实

    private final class ReasonBox: @unchecked Sendable {
        private let lock = NSLock()
        private var reasons: [RestoreEndReason] = []
        func append(_ reason: RestoreEndReason) {
            lock.lock(); reasons.append(reason); lock.unlock()
        }
        var snapshot: [RestoreEndReason] {
            lock.lock(); defer { lock.unlock() }
            return reasons
        }
    }

    private func makeWatcher(box: ReasonBox) -> RestoreEndWatcher {
        RestoreEndWatcher(
            config: RestoreEndWatcher.Config(
                fallbackCheckIntervalSeconds: 3600),
            deviceStillInDFU: { true },
            configuratorRunning: { true },
            onEnd: { box.append($0) })
    }

    func testWatcherEndsOnTimestampedTerminalSamples() {
        for (line, signal) in [
            (acuOperationSucceededLine, "restore succeeded"),
            (acuOperationFailedLine, "restore failed"),
            (acuCommandSucceededLine, "restore succeeded"),
            (installFirmwareCompletedLine, "installfirmware completed"),
        ] {
            let box = ReasonBox()
            let watcher = makeWatcher(box: box)
            watcher.consume(line: line)
            XCTAssertTrue(
                watcher.hasEnded,
                "P1-5：带时间戳终态样本必须立即结束：\(line)")
            XCTAssertEqual(box.snapshot, [.terminalLine(signal)])
        }
    }

    func testWatcherDoesNotEndOnPredicateMatchingNonTerminalSample() throws {
        // 该行会被新谓词收进单流（含 ACURestoreFirmwareOperation），但还没有
        // 终态标记 → 绝不能结束（避免把「恢复开始」误判为「恢复结束」）。
        let nonTerminal =
            "2026-12-05 10:00:00.000000+0800 configurator[123]: ACURestoreFirmwareOperation restore step 3 of 12"
        XCTAssertTrue(
            try defaultPredicateMatches(nonTerminal),
            "前置：该非终态行确实会被单流谓词收进来")
        let box = ReasonBox()
        let watcher = makeWatcher(box: box)
        watcher.consume(line: nonTerminal)
        XCTAssertFalse(watcher.hasEnded)
        XCTAssertTrue(box.snapshot.isEmpty)
    }
}
