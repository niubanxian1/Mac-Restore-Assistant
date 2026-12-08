import Foundation
import XCTest
@testable import RestoreLogEngine

/// R11.31.20（B3）RLM 独立尾部结束 watcher 真行为单测（离线、不联网、不启子进程）。
final class R11_31_20RestoreTailWatcherTests: XCTestCase {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var reasons: [RestoreEndReason] = []
        func append(_ reason: RestoreEndReason) {
            lock.lock(); reasons.append(reason); lock.unlock()
        }
        var snapshot: [RestoreEndReason] {
            lock.lock(); defer { lock.unlock() }
            return reasons
        }
        var count: Int { snapshot.count }
    }

    private func makeWatcher(
        box: Box,
        now: @escaping () -> Date = Date.init,
        deviceInDFU: Bool = false,
        configuratorRunning: Bool = false,
        silenceThreshold: TimeInterval = 90
    ) -> RestoreEndWatcher {
        RestoreEndWatcher(
            config: RestoreEndWatcher.Config(
                silenceThresholdSeconds: silenceThreshold,
                fallbackCheckIntervalSeconds: 3600),
            now: now,
            deviceStillInDFU: { deviceInDFU },
            configuratorRunning: { configuratorRunning },
            onEnd: { box.append($0) })
    }

    // MARK: - 1. 终态行立即结束

    func testTerminalRestoreSucceededLineEndsImmediately() {
        let box = Box()
        let watcher = makeWatcher(box: box)
        watcher.consume(line: "2026-12-05 10:00:00.123456+0800 Apple Configurator: ACURestoreFirmwareCommand Restore succeeded")
        XCTAssertEqual(box.count, 1)
        XCTAssertEqual(box.snapshot.first, .terminalLine("restore succeeded"))
        XCTAssertTrue(watcher.hasEnded)
    }

    func testTerminalRestoreFailedLineEndsImmediately() {
        let box = Box()
        let watcher = makeWatcher(box: box)
        watcher.consume(line: "2026-12-05 10:00:00.123456+0800 Apple Configurator: ACURestoreFirmwareCommand Restore failed with error 0x29")
        XCTAssertEqual(box.snapshot.first, .terminalLine("restore failed"))
    }

    func testInstallFirmwareCompletionLineEndsImmediately() {
        let box = Box()
        let watcher = makeWatcher(box: box)
        watcher.consume(line: "2026-12-05 10:00:00.123456+0800 DeviceService: installFirmware completed for target")
        XCTAssertEqual(box.snapshot.first, .terminalLine("installfirmware completed"))
    }

    func testTerminalEndIsExactlyOnceEvenWithDuplicates() {
        let box = Box()
        let watcher = makeWatcher(box: box)
        let line = "2026-12-05 10:00:00.1+0800 X: ACURestoreFirmwareCommand Restore succeeded"
        watcher.consume(line: line)
        watcher.consume(line: line)
        watcher.consume(line: "2026-12-05 10:00:01.1+0800 X: ACURestoreFirmwareCommand Restore failed")
        XCTAssertEqual(box.count, 1, "B3：结束信号必须 exactly-once")
    }

    // MARK: - 2. 非终态行不结束（DFU/USB 不是结束证据）

    func testDFUPresenceLinesNeverCountAsEnd() {
        let box = Box()
        let watcher = makeWatcher(box: box)
        watcher.consume(line: "2026-12-05 10:00:00.1+0800 X: USB device entered DFU mode")
        watcher.consume(line: "2026-12-05 10:00:01.1+0800 X: DeviceService device disconnected")
        watcher.consume(line: "2026-12-05 10:00:02.1+0800 X: ACURestoreFirmwareCommand restore step 3 of 12")
        XCTAssertTrue(box.snapshot.isEmpty)
        XCTAssertFalse(watcher.hasEnded)
    }

    func testNonEventHeaderLinesAreIgnored() {
        let box = Box()
        let watcher = makeWatcher(box: box)
        watcher.consume(line: "Filtering the log data using ACURestoreFirmwareCommand Restore succeeded")
        XCTAssertTrue(box.snapshot.isEmpty, "非事件头行（无时间戳）不得触发结束")
    }

    // MARK: - 3. 静默 90s + 设备/进程事实兜底

    func testSilenceFallbackWhenDeviceLeftDFU() {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let box = Box()
        let watcher = RestoreEndWatcher(
            config: RestoreEndWatcher.Config(
                silenceThresholdSeconds: 90,
                fallbackCheckIntervalSeconds: 3600),
            now: { clock.now },
            deviceStillInDFU: { false },
            configuratorRunning: { true },
            onEnd: { box.append($0) })
        // 静默不足 90s：不结束。
        clock.now = clock.now.addingTimeInterval(89)
        XCTAssertFalse(watcher.evaluateFallback())
        XCTAssertTrue(box.snapshot.isEmpty)
        // 静默 ≥90s 且设备已离开 DFU/Recovery → 兜底归档。
        clock.now = clock.now.addingTimeInterval(2)
        XCTAssertTrue(watcher.evaluateFallback())
        XCTAssertEqual(box.snapshot, [.silenceFallback])
    }

    func testSilenceFallbackWhenConfiguratorExited() {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let box = Box()
        let watcher = RestoreEndWatcher(
            config: RestoreEndWatcher.Config(
                silenceThresholdSeconds: 90,
                fallbackCheckIntervalSeconds: 3600),
            now: { clock.now },
            deviceStillInDFU: { true },
            configuratorRunning: { false },
            onEnd: { box.append($0) })
        clock.now = clock.now.addingTimeInterval(91)
        XCTAssertTrue(watcher.evaluateFallback())
        XCTAssertEqual(box.snapshot, [.silenceFallback])
    }

    func testSilenceAloneNeverEndsWhileDeviceStillInDFUAndConfiguratorRuns() {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let box = Box()
        let watcher = RestoreEndWatcher(
            config: RestoreEndWatcher.Config(
                silenceThresholdSeconds: 90,
                fallbackCheckIntervalSeconds: 3600),
            now: { clock.now },
            deviceStillInDFU: { true },
            configuratorRunning: { true },
            onEnd: { box.append($0) })
        clock.now = clock.now.addingTimeInterval(600)
        XCTAssertFalse(watcher.evaluateFallback())
        XCTAssertTrue(box.snapshot.isEmpty, "设备仍在 DFU 且 Configurator 仍在运行：静默不得当作结束")
    }

    func testConsumedLineResetsSilenceClock() {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let box = Box()
        let watcher = RestoreEndWatcher(
            config: RestoreEndWatcher.Config(
                silenceThresholdSeconds: 90,
                fallbackCheckIntervalSeconds: 3600),
            now: { clock.now },
            deviceStillInDFU: { false },
            configuratorRunning: { true },
            onEnd: { box.append($0) })
        clock.now = clock.now.addingTimeInterval(80)
        watcher.consume(line: "2026-12-05 10:00:00.1+0800 X: ACURestoreFirmwareCommand restore step 5")
        clock.now = clock.now.addingTimeInterval(30)
        XCTAssertFalse(
            watcher.evaluateFallback(),
            "有新活动行时静默计时必须重置，不得提前兜底")
        clock.now = clock.now.addingTimeInterval(70)
        XCTAssertTrue(watcher.evaluateFallback())
    }

    // MARK: - 4. 纯语义

    func testSemanticsThresholdIsNinetySeconds() {
        XCTAssertEqual(RestoreEndSemantics.silenceThresholdSeconds, 90)
    }

    func testMonitorPredicateContractIsUnchanged() {
        // B3：RestoreStartMonitor 保持「触发即停」与 ACU 谓词；结束检测是独立类型。
        let cfg = RestoreStartMonitor.Config()
        XCTAssertTrue(cfg.predicate.contains("ACURestoreFirmwareCommand"))
        XCTAssertFalse(cfg.predicate.lowercased().contains("dfu"))
    }
}

private final class MutableClock: @unchecked Sendable {
    var now: Date
    init(_ now: Date) { self.now = now }
}
