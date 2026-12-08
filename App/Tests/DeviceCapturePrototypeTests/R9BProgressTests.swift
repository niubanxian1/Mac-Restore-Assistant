import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R9B：增量进度引擎 + 独立检查点计时 + JSON 参考映射。
final class R9BProgressTests: XCTestCase {
    // MARK: - Fixtures

    private final class TestMonotonicClock: @unchecked Sendable {
        private let lock = NSLock()
        private var nanoseconds: UInt64 = 0

        func now() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return nanoseconds
        }

        func advance(seconds: TimeInterval) {
            lock.lock()
            defer { lock.unlock() }
            nanoseconds &+= UInt64(max(0, seconds) * 1_000_000_000)
        }
    }

    /// 测试直接从源码目录读取 JSON（不依赖 Package.swift 资源声明）。
    private func checkpointCatalog() throws -> RestoreCheckpointCatalog {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // DeviceCapturePrototypeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // App
            .appendingPathComponent(
                "Sources/DeviceCapturePrototype/restore-checkpoint-map.json")
        return try RestoreCheckpointCatalog(data: Data(contentsOf: url))
    }

    private func makeEngine(
        clock: TestMonotonicClock
    ) throws -> RestoreProgressEngine {
        RestoreProgressEngine(
            catalog: try checkpointCatalog(),
            now: { clock.now() })
    }

    private func makeEngineAndClock() throws -> (
        engine: RestoreProgressEngine,
        clock: TestMonotonicClock
    ) {
        let clock = TestMonotonicClock()
        return (try makeEngine(clock: clock), clock)
    }

    // MARK: - 1. 全阶段百分比推进

    func testFullStageProgressionIsMonotonicAndUsesRealASRPercent() throws {
        let (engine, clock) = try makeEngineAndClock()
        var previous = -1.0

        func assertMonotonic(
            _ snapshot: RestoreProgressSnapshot,
            _ label: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            guard let fraction = snapshot.fraction else {
                XCTFail("\(label) 缺少百分比", file: file, line: line)
                return
            }
            XCTAssertGreaterThanOrEqual(
                fraction, previous, "\(label) 百分比回退", file: file, line: line)
            XCTAssertGreaterThanOrEqual(fraction, 0, file: file, line: line)
            XCTAssertLessThanOrEqual(fraction, 1, file: file, line: line)
            previous = fraction
        }

        var snapshot = engine.ingest("AMRestore: attempting to unpack it")
        XCTAssertEqual(snapshot.phase, .unpacking)
        XCTAssertEqual(snapshot.subtitle, "unpacking restore image")
        XCTAssertNil(snapshot.terminalOutcome)
        assertMonotonic(snapshot, "unpack")

        clock.advance(seconds: 10)
        snapshot = engine.refresh()
        XCTAssertGreaterThan(
            try XCTUnwrap(snapshot.fraction), 0,
            "解包过渡阶段应随时间平滑推进")
        assertMonotonic(snapshot, "unpack+10s")

        clock.advance(seconds: 10)
        snapshot = engine.ingest(
            "[00:00:20.0000-GMT]{5>7} tss_submit_job_with_retry: attempt 1")
        XCTAssertEqual(snapshot.phase, .requestingTSS)
        assertMonotonic(snapshot, "tss")

        clock.advance(seconds: 5)
        snapshot = engine.ingest(
            "[00:00:25.0000-GMT]{5>7} Finished DFU Restore Phase: Successful")
        XCTAssertEqual(snapshot.phase, .transitioning)
        assertMonotonic(snapshot, "dfu-phase")

        clock.advance(seconds: 5)
        snapshot = engine.ingest(
            "[00:00:30.0000-GMT]{5>7} Initializing and formatting target volume")
        XCTAssertEqual(snapshot.phase, .formatting)
        assertMonotonic(snapshot, "format")

        snapshot = engine.ingest("ASR RESTORE PROGRESS: 1")
        XCTAssertEqual(snapshot.phase, .writingSystemImage)
        XCTAssertEqual(snapshot.asrPercent, 1)
        XCTAssertEqual(snapshot.subtitle, "writing system image (ASR 1%)")
        assertMonotonic(snapshot, "asr-1")

        for percent in 2...54 {
            snapshot = engine.ingest("ASR RESTORE PROGRESS: \(percent)%")
            XCTAssertEqual(snapshot.asrPercent, percent)
            assertMonotonic(snapshot, "asr-\(percent)")
        }
        snapshot = engine.ingest("ASR RESTORE PROGRESS: 54")
        XCTAssertEqual(snapshot.subtitle, "writing system image (ASR 54%)")
        XCTAssertEqual(
            try XCTUnwrap(snapshot.fraction),
            RestoreProgressEngine.asrBaseFraction
                + RestoreProgressEngine.asrSpan * 0.54,
            accuracy: 0.001)

        for percent in 55...99 {
            snapshot = engine.ingest("ASR RESTORE PROGRESS: \(percent)")
            assertMonotonic(snapshot, "asr-\(percent)")
        }

        snapshot = engine.ingest("ASR RESTORE PROGRESS: 100")
        XCTAssertEqual(snapshot.phase, .finalizing)
        XCTAssertEqual(snapshot.subtitle, "finalizing restore")
        XCTAssertNil(snapshot.terminalOutcome, "ASR 100% 不等于 Restore 成功")
        XCTAssertEqual(try XCTUnwrap(snapshot.fraction), 0.99, accuracy: 0.001)
        assertMonotonic(snapshot, "asr-100")

        clock.advance(seconds: 1)
        snapshot = engine.ingest(
            "[00:02:00.0000-GMT]{5>7} Restore succeeded")
        XCTAssertEqual(snapshot.terminalOutcome, .success)
        XCTAssertEqual(snapshot.phase, .completed)
        XCTAssertEqual(try XCTUnwrap(snapshot.fraction), 1.0, accuracy: 0.0001)
        XCTAssertEqual(snapshot.subtitle, "restore completed")
    }

    // MARK: - 2. ASR 上升不产生误告警

    func testRisingASRDoesNotProduceFalseAmberWarning() throws {
        let (engine, clock) = try makeEngineAndClock()
        _ = engine.ingest(
            "[00:00:00.0000-GMT]{5>7} CHECKPOINT BEGIN: FIRMWARE:[0x1308] update_madea")
        XCTAssertEqual(engine.snapshot.activeCheckpoints.count, 1)

        for percent in 1...60 {
            clock.advance(seconds: 1)
            let snapshot = engine.ingest("ASR RESTORE PROGRESS: \(percent)")
            XCTAssertTrue(
                snapshot.warnings.isEmpty,
                "ASR 上升期间不应告警（percent=\(percent)）")
        }

        clock.advance(seconds: 1)
        let snapshot = engine.refresh()
        XCTAssertTrue(snapshot.warnings.isEmpty)
        XCTAssertEqual(snapshot.asrPercent, 60)
    }

    // MARK: - 3. 并行检查点独立计时

    func testParallelCheckpointsKeepIndependentTimersAndMatchingCompletion() throws {
        let (engine, clock) = try makeEngineAndClock()

        _ = engine.ingest(
            "[00:00:00.0000-GMT]{5>7} CHECKPOINT BEGIN: FIRMWARE:[0x1303] update_tcon")
        clock.advance(seconds: 10)
        _ = engine.ingest(
            "[00:00:10.0000-GMT]{5>7} CHECKPOINT BEGIN: FIRMWARE:[0x1308] update_madea")

        var snapshot = engine.snapshot
        XCTAssertEqual(
            snapshot.activeCheckpoints.map(\.rawID),
            ["0x1303", "0x1308"])

        // 只完成 madea：tcon 必须保留自己的计时，不能被串清。
        clock.advance(seconds: 5)
        snapshot = engine.ingest(
            "[00:00:15.0000-GMT]{5>7} CHECKPOINT END: FIRMWARE:[0x1308] update_madea")
        XCTAssertEqual(snapshot.activeCheckpoints.map(\.rawID), ["0x1303"])
        let tcon = try XCTUnwrap(snapshot.activeCheckpoints.first)
        XCTAssertEqual(tcon.elapsedSeconds, 15, accuracy: 0.01)
        XCTAssertEqual(tcon.secondsWithoutProgress, 15, accuracy: 0.01)

        // 30 s 整不告警（阈值是严格大于 30 s）。
        clock.advance(seconds: 15)
        snapshot = engine.refresh()
        XCTAssertTrue(snapshot.warnings.isEmpty)

        clock.advance(seconds: 1)
        snapshot = engine.refresh()
        XCTAssertEqual(snapshot.warnings.count, 1)
        XCTAssertEqual(snapshot.warnings.first?.checkpointName, "update_tcon")
        XCTAssertEqual(
            try XCTUnwrap(snapshot.warnings.first).secondsWithoutProgress,
            31,
            accuracy: 0.01)

        clock.advance(seconds: 1)
        snapshot = engine.ingest(
            "[00:00:32.0000-GMT]{5>7} CHECKPOINT END: FIRMWARE:[0x1303] update_tcon")
        XCTAssertTrue(snapshot.activeCheckpoints.isEmpty)
        XCTAssertTrue(snapshot.warnings.isEmpty)
    }

    // MARK: - 4. 30 s 阈值与豁免

    func testStallThresholdAndWarningExemptions() throws {
        // 叶子固件步骤：30 s 不告警，31 s 才给出软性琥珀告警。
        let (leaf, leafClock) = try makeEngineAndClock()
        _ = leaf.ingest(
            "[00:00:00.0000-GMT]{5>7} CHECKPOINT BEGIN: FIRMWARE:[0x1308] update_madea")
        leafClock.advance(seconds: 30)
        var snapshot = leaf.refresh()
        XCTAssertTrue(snapshot.warnings.isEmpty, "恰好 30 s 不应告警")

        leafClock.advance(seconds: 1)
        snapshot = leaf.refresh()
        XCTAssertEqual(snapshot.warnings.count, 1)
        let warning = try XCTUnwrap(snapshot.warnings.first)
        XCTAssertEqual(warning.severity, .softAmber)
        XCTAssertEqual(warning.checkpointName, "update_madea")
        XCTAssertEqual(warning.referenceName, "HDMI 转换固件")
        XCTAssertTrue(warning.message.contains("has not reported progress"))
        XCTAssertNil(snapshot.terminalOutcome, "软告警不得改变终态")

        // 父容器豁免：update_device_firmware / perform_restore_installing。
        let (parent, parentClock) = try makeEngineAndClock()
        _ = parent.ingest(
            "[00:00:00.0000-GMT]{5>7} CHECKPOINT BEGIN: (null):[0x0635] update_device_firmware")
        parentClock.advance(seconds: 31)
        snapshot = parent.refresh()
        XCTAssertTrue(snapshot.warnings.isEmpty)
        XCTAssertEqual(snapshot.activeCheckpoints.first?.isParentContainer, true)
        XCTAssertEqual(snapshot.activeCheckpoints.first?.isWarningEligible, false)

        let (installing, installingClock) = try makeEngineAndClock()
        _ = installing.ingest(
            "[00:00:00.0000-GMT]{5>7} CHECKPOINT BEGIN: RESTORED:[0x067B] perform_restore_installing")
        installingClock.advance(seconds: 31)
        XCTAssertTrue(installing.refresh().warnings.isEmpty)

        // 解包阶段豁免。
        let (unpacking, unpackingClock) = try makeEngineAndClock()
        _ = unpacking.ingest("attempting to unpack it")
        unpackingClock.advance(seconds: 31)
        XCTAssertTrue(unpacking.refresh().warnings.isEmpty)

        // JSON 事件形式的 Started checkpoint 也通过目录映射获得告警资格。
        let (started, startedClock) = try makeEngineAndClock()
        _ = started.ingest(
            "{\"eventMessage\":\"Started checkpoint id: 0x1308 (update_madea)\",\"timestamp\":\"2026-11-21 18:23:44.000000+0800\"}")
        startedClock.advance(seconds: 31)
        snapshot = started.refresh()
        XCTAssertEqual(snapshot.warnings.count, 1)
        XCTAssertEqual(snapshot.warnings.first?.checkpointName, "update_madea")

        // 非 firmware 的未知叶子检查点不告警，避免误报。
        let (unknown, unknownClock) = try makeEngineAndClock()
        _ = unknown.ingest(
            "[00:00:00.0000-GMT]{5>7} CHECKPOINT BEGIN: (null):[0x9999] mystery_step")
        unknownClock.advance(seconds: 31)
        snapshot = unknown.refresh()
        XCTAssertTrue(snapshot.warnings.isEmpty)
        XCTAssertEqual(snapshot.activeCheckpoints.first?.isWarningEligible, false)
    }

    // MARK: - 5. 未知检查点回退原始英文名

    func testKnownChineseReferenceMapAndUnknownEnglishFallback() throws {
        let catalog = try checkpointCatalog()
        XCTAssertEqual(catalog.schemaVersion, 1)
        XCTAssertEqual(
            catalog.referenceName(id: "0x1308", name: "update_madea"),
            "HDMI 转换固件")
        XCTAssertEqual(
            catalog.referenceName(id: "0x60E", name: "update_nand"),
            "NAND 固件")
        XCTAssertEqual(
            catalog.referenceName(id: "0x0609", name: "update_sep"),
            "SEP 固件")
        XCTAssertEqual(
            catalog.referenceName(id: "0x9999", name: "mystery_step"),
            "mystery_step")
        XCTAssertEqual(
            RestoreCheckpointCatalog.normalizedID("0x060e"), "0x60E")
        XCTAssertEqual(
            RestoreCheckpointCatalog.normalizedID("0X1308"), "0x1308")
        XCTAssertEqual(
            RestoreCheckpointCatalog.fallback.referenceName(
                id: "0x1308", name: "update_madea"),
            "HDMI 转换固件")
        XCTAssertThrowsError(
            try RestoreCheckpointCatalog(data: Data("{}".utf8)))

        let (engine, clock) = try makeEngineAndClock()
        clock.advance(seconds: 1)
        let snapshot = engine.ingest(
            "[00:00:00.0000-GMT]{5>7} CHECKPOINT BEGIN: FIRMWARE:[0x9999] mystery_step")
        let checkpoint = try XCTUnwrap(snapshot.activeCheckpoints.first)
        XCTAssertEqual(checkpoint.rawID, "0x9999")
        XCTAssertEqual(checkpoint.name, "mystery_step")
        XCTAssertEqual(checkpoint.referenceName, "mystery_step")
    }

    // MARK: - 6. 终态必须来自显式日志证据

    func testTerminalOutcomeRequiresExplicitEvidenceAndExitNeverSucceeds() throws {
        let (engine, clock) = try makeEngineAndClock()
        _ = engine.ingest("ASR RESTORE PROGRESS: 50")

        let exitSnapshot = engine.recordProcessExit(exitCode: 0)
        XCTAssertTrue(exitSnapshot.processExitObserved)
        XCTAssertEqual(exitSnapshot.processExitCode, 0)
        XCTAssertNil(exitSnapshot.terminalOutcome, "exit 0 不是 Restore 成功")
        XCTAssertNotEqual(exitSnapshot.phase, .completed)
        XCTAssertLessThanOrEqual(try XCTUnwrap(exitSnapshot.fraction), 0.99)

        clock.advance(seconds: 10)
        let dfuPhase = engine.ingest(
            "[00:00:10.0000-GMT]{5>7} Finished DFU Restore Phase: Successful")
        XCTAssertNil(dfuPhase.terminalOutcome, "DFU 阶段完成不是 Restore 终态")
        XCTAssertEqual(dfuPhase.phase, .transitioning)

        clock.advance(seconds: 10)
        let success = engine.ingest(
            "[00:00:20.0000-GMT]{5>7} Restore succeeded")
        XCTAssertEqual(success.terminalOutcome, .success)
        XCTAssertEqual(success.phase, .completed)
        XCTAssertEqual(try XCTUnwrap(success.fraction), 1.0, accuracy: 0.0001)

        let afterExit = engine.recordProcessExit(exitCode: 1)
        XCTAssertEqual(afterExit.terminalOutcome, .success, "已确认终态不被退出码改写")

        let (failureEngine, _) = try makeEngineAndClock()
        let failed = failureEngine.ingest(
            "[00:00:10.0000-GMT]{5>7} Finished RestoreOS Restore Phase: Failed")
        XCTAssertEqual(failed.terminalOutcome, .failure)
        XCTAssertEqual(failed.phase, .failed)

        let (parentFailureEngine, _) = try makeEngineAndClock()
        let parentFailure = parentFailureEngine.ingest(
            "[00:00:10.0000-GMT]{5>7} CHECKPOINT FAILURE:(FAILURE:-1) RESTORED:[0x067B] perform_restore_installing")
        XCTAssertEqual(parentFailure.terminalOutcome, .failure)
        XCTAssertEqual(parentFailure.phase, .failed)

        // 叶子检查点失败可能被重试，不立即宣布 Restore 失败。
        let (leafFailureEngine, _) = try makeEngineAndClock()
        let leafFailure = leafFailureEngine.ingest(
            "[00:00:10.0000-GMT]{5>7} CHECKPOINT FAILURE:(FAILURE:-1) FIRMWARE:[0x1308] update_madea")
        XCTAssertNil(leafFailure.terminalOutcome)
        XCTAssertNotEqual(leafFailure.phase, .failed)
    }

    // MARK: - 7. 固件副标题与自身计时

    func testFirmwareSubtitleTracksOwnCheckpointElapsed() throws {
        let (engine, clock) = try makeEngineAndClock()
        _ = engine.ingest(
            "[00:00:00.0000-GMT]{5>7} CHECKPOINT BEGIN: FIRMWARE:[0x1308] update_madea")
        XCTAssertEqual(
            engine.snapshot.subtitle,
            "updating firmware 0x1308 (update_madea) · elapsed 0s")

        clock.advance(seconds: 42)
        let snapshot = engine.ingest(
            "[00:00:42.0000-GMT]{5>7} operation 78 progress 50")
        XCTAssertEqual(snapshot.phase, .updatingFirmware)
        XCTAssertEqual(
            snapshot.subtitle,
            "updating firmware 0x1308 (update_madea) · elapsed 42s")
        let checkpoint = try XCTUnwrap(snapshot.activeCheckpoints.first)
        XCTAssertEqual(checkpoint.elapsedSeconds, 42, accuracy: 0.01)
        XCTAssertEqual(checkpoint.secondsWithoutProgress, 0, accuracy: 0.01)
        XCTAssertTrue(snapshot.warnings.isEmpty)
    }

    // MARK: - 8. 事件行/时间戳前缀解析

    func testParserAcceptsJSONEventsAndLogPrefixes() throws {
        let (engine, clock) = try makeEngineAndClock()

        let json = "{\"eventMessage\":\"Started checkpoint id: 0x1308 (update_madea)\",\"timestamp\":\"2026-11-21 18:23:44.000000+0800\"}"
        var snapshot = engine.ingest(json)
        XCTAssertEqual(snapshot.activeCheckpoints.count, 1)
        XCTAssertEqual(snapshot.activeCheckpoints.first?.rawID, "0x1308")

        clock.advance(seconds: 1)
        snapshot = engine.ingest(
            "2026-11-21 18:24:00.000000+0800 Completed checkpoint id: 0x1308 (update_madea)")
        XCTAssertTrue(snapshot.activeCheckpoints.isEmpty)

        clock.advance(seconds: 1)
        snapshot = engine.ingest(
            "[00:00:02.0000-GMT]{5>7} ASR RESTORE PROGRESS: 10%")
        XCTAssertEqual(snapshot.asrPercent, 10)
        XCTAssertEqual(snapshot.subtitle, "writing system image (ASR 10%)")
    }

    // MARK: - 9. 顶部 UI 可观察 store

    func testActiveCheckpointCapEvictsOldestAndNameIsBounded() throws {
        let (engine, _) = try makeEngineAndClock()
        var snapshot = engine.snapshot
        for index in 0..<200 {
            snapshot = engine.ingest(
                "Started checkpoint id: 0x\(String(format: "%04X", index)) (firmware_\(index))")
        }
        XCTAssertLessThanOrEqual(
            snapshot.activeCheckpoints.count,
            RestoreProgressEngine.maxActiveCheckpoints)
        XCTAssertFalse(snapshot.activeCheckpoints.contains {
            $0.name == "firmware_0"
        }, "oldest checkpoint should have been evicted")
        XCTAssertTrue(snapshot.activeCheckpoints.contains {
            $0.name == "firmware_199"
        })

        let longName = String(repeating: "x", count: 700)
        snapshot = engine.ingest(
            "Started checkpoint id: 0x7FFF (\(longName))")
        let longCheckpoint = snapshot.activeCheckpoints.first {
            $0.rawID == "0x7FFF"
        }
        XCTAssertNotNil(longCheckpoint)
        XCTAssertLessThanOrEqual(
            longCheckpoint?.name.count ?? 0,
            RestoreProgressEngine.maxCheckpointNameLength)
    }

    func testCompletionCopyNeverClaimsDeviceSuccess() {
        XCTAssertEqual(
            RestoreLiveProgressCopy.localizedSubtitle("restore completed"),
            L10n.t("日志显示完成（待终态确认）"))
        XCTAssertFalse(
            RestoreLiveProgressCopy.localizedSubtitle("restore completed")
                .contains("成功"))
    }

    @MainActor
    func testStorePublishesSnapshotForTopLevelUI() throws {
        let clock = TestMonotonicClock()
        let store = RestoreProgressStore(
            catalog: try checkpointCatalog(),
            now: { clock.now() })
        XCTAssertTrue(store.snapshot.isIndeterminate)

        let snapshot = store.ingest("ASR RESTORE PROGRESS: 42")
        XCTAssertEqual(snapshot.asrPercent, 42)
        XCTAssertEqual(store.snapshot.asrPercent, 42)
        XCTAssertEqual(
            store.snapshot.subtitle,
            "writing system image (ASR 42%)")
        XCTAssertNotNil(store.snapshot.percentText)
    }
}
