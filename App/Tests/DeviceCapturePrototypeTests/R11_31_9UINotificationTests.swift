import Combine
import CryptoKit
import Foundation
import RestoreLogEngine
import XCTest
@testable import DeviceCapturePrototype

/// R11.31.9A R2 — UI 通知合并离线测试。
/// 不启动真实 helper/cfgutil/设备；fake runner + 注入 coalescer。
@MainActor
final class R11_31_9UINotificationTests: XCTestCase {

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            ActiveOperationCoordinator.shared.resetForTesting()
            PrewarmEngineRunRegistry.resetForTesting()
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            PrewarmEngineRunRegistry.resetForTesting()
        }
        super.tearDown()
    }


    // MARK: - 1. processLaunched（序号 0）必达

    func testProcessLaunchedZeroSequenceIsNeverFiltered() async {
        var delivered: [RestoreOutputSnapshot] = []
        let coalescer = PrewarmUIUpdateCoalescer(
            taskID: UUID(),
            interval: 0.05,
            enabled: true,
            delivery: { delivered.append($0) })
        var launched = RestoreOutputSnapshot()
        launched.processLaunched = RestoreLifecycleClock.now()
        launched.stepText = "预热引擎已启动"
        coalescer.submit(launched, generation: 1, mode: .immediate)
        // 未收到 terminal 前，序号 0 不得被 lastTerminalSequence 过滤。
        await settle(milliseconds: 80)
        XCTAssertEqual(delivered.count, 1)
        XCTAssertNotNil(delivered.first?.processLaunched)
        coalescer.finish()
    }

    // MARK: - 2. 有效进度后跟普通噪声

    func testProgressSurvivesFollowingNoiseInSameWindow() async {
        var delivered: [RestoreOutputSnapshot] = []
        let coalescer = PrewarmUIUpdateCoalescer(
            taskID: UUID(),
            interval: 0.2,
            enabled: true,
            delivery: { delivered.append($0) })
        var progress = RestoreOutputSnapshot()
        progress.outputSequence = 1
        progress.outputTail = ["operation 78 progress 42"]
        progress.stepText = "第 4/4 步：固件写入与系统收尾"
        progress.overallFraction = 0.42
        progress.restoreActivityObserved = true
        coalescer.submit(progress, generation: 1)
        for index in 2...11 {
            var noise = RestoreOutputSnapshot()
            noise.outputSequence = UInt64(index)
            noise.outputTail = ["callback-\(index)"]
            coalescer.submit(noise, generation: 1)
        }
        coalescer.flushForTesting()
        await settle(milliseconds: 120)
        let snapshot = delivered.last
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.stepText, "第 4/4 步：固件写入与系统收尾")
        XCTAssertEqual(snapshot?.overallFraction, 0.42)
        XCTAssertEqual(snapshot?.restoreActivityObserved, true)
        XCTAssertEqual(snapshot?.outputSequence, 11)
        XCTAssertEqual(snapshot?.outputTail, ["callback-11"])
        coalescer.finish()
    }

    // MARK: - 3. 双源并发单调性

    func testMergeKeepsNewestTailAndSequence() {
        var first = RestoreOutputSnapshot()
        first.outputSequence = 1
        first.outputTail = ["stdout-1"]
        first.stepText = ""
        var second = RestoreOutputSnapshot()
        second.outputSequence = 3
        second.outputTail = ["framework-3"]
        second.stepText = "阶段"
        let merged = PrewarmUIUpdateCoalescer.merge(pending: first, incoming: second)
        XCTAssertEqual(merged.outputSequence, 3)
        XCTAssertEqual(merged.outputTail, ["framework-3"])
        XCTAssertEqual(merged.stepText, "阶段")

        // 旧序号不得回卷新 tail；但字段级有效进度仍保留。
        var stale = RestoreOutputSnapshot()
        stale.outputSequence = 2
        stale.outputTail = ["stale-2"]
        var withProgress = merged
        withProgress.overallFraction = 0.7
        let mergedAgain = PrewarmUIUpdateCoalescer.merge(
            pending: withProgress, incoming: stale)
        XCTAssertEqual(mergedAgain.outputSequence, 3)
        XCTAssertEqual(mergedAgain.outputTail, ["framework-3"])
        XCTAssertEqual(mergedAgain.overallFraction, 0.7)
    }

    func testOldSequenceCannotOverwriteNewProgressOrStep() {
        var newer = RestoreOutputSnapshot()
        newer.outputSequence = 10
        newer.outputTail = ["new"]
        newer.stepText = "新步骤"
        newer.overallFraction = 0.8
        var older = RestoreOutputSnapshot()
        older.outputSequence = 5
        older.outputTail = ["old"]
        older.stepText = "旧步骤"
        older.overallFraction = 0.2
        let merged = PrewarmUIUpdateCoalescer.merge(pending: newer, incoming: older)
        XCTAssertEqual(merged.outputSequence, 10)
        XCTAssertEqual(merged.stepText, "新步骤")
        XCTAssertEqual(merged.overallFraction, 0.8)
    }

    // MARK: - 3b. R11.31.10（A-01）：failureText 按序号合并

    func testMergeFailureTextNewerNonEmptyOverwritesOld() {
        var pending = RestoreOutputSnapshot()
        pending.outputSequence = 10
        pending.failureText = "旧失败：operation 78 failed"
        var newer = RestoreOutputSnapshot()
        newer.outputSequence = 12
        newer.failureText = "新失败：BootabilityBundle not found"
        let merged = PrewarmUIUpdateCoalescer.merge(pending: pending, incoming: newer)
        XCTAssertEqual(merged.failureText, "新失败：BootabilityBundle not found",
                       "新序号非空 failureText 必须覆盖旧值")
    }

    func testMergeFailureTextNewerEmptyDoesNotEraseOld() {
        var pending = RestoreOutputSnapshot()
        pending.outputSequence = 10
        pending.failureText = "旧失败：operation 78 failed"
        var newer = RestoreOutputSnapshot()
        newer.outputSequence = 12
        newer.failureText = ""
        let merged = PrewarmUIUpdateCoalescer.merge(pending: pending, incoming: newer)
        XCTAssertEqual(merged.failureText, "旧失败：operation 78 failed",
                       "新序号空 failureText 不得清空已捕获的失败证据")
    }

    func testMergeFailureTextOlderOnlyFillsEmptyBase() {
        // 旧序号非空 + base 为空：允许补齐。
        var base = RestoreOutputSnapshot()
        base.outputSequence = 10
        base.failureText = ""
        var older = RestoreOutputSnapshot()
        older.outputSequence = 5
        older.failureText = "旧失败：device refused"
        let filled = PrewarmUIUpdateCoalescer.merge(pending: base, incoming: older)
        XCTAssertEqual(filled.failureText, "旧失败：device refused",
                       "base 为空时旧序号可补齐 failureText")

        // 旧序号非空 + base 已有值：绝不允许旧序号覆盖新值。
        var newer = RestoreOutputSnapshot()
        newer.outputSequence = 10
        newer.failureText = "新失败"
        let kept = PrewarmUIUpdateCoalescer.merge(pending: newer, incoming: older)
        XCTAssertEqual(kept.failureText, "新失败",
                       "旧序号绝不允许覆盖新 failureText")
    }

    // MARK: - 3c. R11.31.10（A-01）：补回 disable coalescing 逐条投递

    func testDisabledCoalescingDeliversEveryNormalSnapshot() async {
        var delivered: [UInt64] = []
        let coalescer = PrewarmUIUpdateCoalescer(
            taskID: UUID(),
            interval: 0.05,
            enabled: false,
            delivery: { delivered.append($0.outputSequence) })
        for sequence in 1...3 {
            coalescer.submit(
                makeSnapshot(sequence: UInt64(sequence), tail: ["line-\(sequence)"]),
                generation: 1)
        }
        await settle(milliseconds: 120)
        XCTAssertEqual(delivered, [1, 2, 3],
                       "MRA_DISABLE_UI_COALESCING=1 / enabled=false 时必须逐条投递")
        coalescer.finish()
    }

    // MARK: - 3d. R11.31.10（9B）：RestoreOS 完成后的无侵入提示

    func testRestoreOSPhaseCompletionHintDoesNotClaimSuccessOrFullProgress() {
        let hint = "RestoreOS 阶段已完成，等待设备重连终态…"
        let tracker = PrewarmUIProgressTracker()
        _ = tracker.ingest("<Restore Device 0x1>: operation 78 progress 40")
        let finished = tracker.ingest("Finished RestoreOS Restore Phase: Successful")
        XCTAssertEqual(finished?.stepText, hint)
        let fraction = finished?.overallFraction ?? 0
        XCTAssertGreaterThanOrEqual(fraction, 0.9)
        XCTAssertLessThan(fraction, 1.0, "不得把 overallFraction 改写成 100%")

        let transition = tracker.ingest(
            "Changing state from 'Restoring' to 'Transitioning'")
        XCTAssertEqual(transition?.stepText, hint)
        XCTAssertLessThan(transition?.overallFraction ?? 1, 1.0)

        // 提示之后仍必须保留单调进度语义（不会因提示重置或回退）。
        let later = tracker.ingest("BootedOS mode device connected")
        XCTAssertGreaterThanOrEqual(
            later?.overallFraction ?? 0, fraction)
    }

    // MARK: - 4. 关键事件 / EOF 释放边界

    func testTerminalAndFinalSurviveFinishAndInstanceRelease() async {
        var delivered: [UInt64] = []
        var coalescer: PrewarmUIUpdateCoalescer? = PrewarmUIUpdateCoalescer(
            taskID: UUID(),
            interval: 0.2,
            enabled: true,
            delivery: { delivered.append($0.outputSequence) })
        var terminal = makeSnapshot(sequence: 30, tail: ["terminal"])
        terminal.sawSuccessSummary = true
        var final = makeSnapshot(sequence: 31, tail: ["final"])
        final.terminalSummarySeen = true
        coalescer?.submit(terminal, generation: 1, mode: .terminal)
        coalescer?.submit(final, generation: 1, mode: .terminal)
        coalescer?.finish()
        coalescer = nil
        await settle(milliseconds: 120)
        XCTAssertEqual(delivered, [30, 31], "terminal/final 必须按序上屏，finish/释放不得静默丢弃")
    }

    func testTerminalFlagFalseNeverBecomesTerminal() {
        XCTAssertEqual(
            PrewarmUIUpdateCoalescer.priority(
                forLine: #"{"event":"terminal","terminal":false,"status":"Restoring"}"#),
            .none)
        XCTAssertEqual(
            PrewarmUIUpdateCoalescer.priority(
                forLine: #"{"event":"terminal","terminal":true,"status":"Successful"}"#),
            .terminal)
        XCTAssertEqual(
            PrewarmUIUpdateCoalescer.priority(forLine: #"{"event":"final","terminal":false}"#),
            .terminal)
        XCTAssertEqual(
            PrewarmUIUpdateCoalescer.priority(forLine: #"{"event":"refused","reason":"X"}"#),
            .terminal)
        XCTAssertEqual(
            PrewarmUIUpdateCoalescer.priority(forLine: #"{"event":"error","reason":"X"}"#),
            .immediate)
        XCTAssertEqual(
            PrewarmUIUpdateCoalescer.priority(forLine: #"{"event":"ipsw_identity_mismatch"}"#),
            .immediate)
        XCTAssertEqual(
            PrewarmUIUpdateCoalescer.priority(forLine: #"{"event":"terminal_superseded"}"#),
            .immediate)
    }

    // MARK: - 5. 取消 / A→B generation

    func testOldGenerationAndFinishAfterCallbackAreDropped() async {
        var delivered = 0
        let coalescer = PrewarmUIUpdateCoalescer(
            taskID: UUID(),
            generation: 2,
            interval: 0.05,
            enabled: true,
            delivery: { _ in delivered += 1 })
        coalescer.submit(makeSnapshot(sequence: 1, tail: ["old"]), generation: 1)
        coalescer.flushForTesting()
        coalescer.finish()
        coalescer.submit(makeSnapshot(sequence: 2, tail: ["late"]), generation: 2, mode: .immediate)
        await settle(milliseconds: 100)
        XCTAssertEqual(delivered, 0)
    }

    // MARK: - 6/7. 高频集成 + 三路真 SHA

    func testFakeHighFrequencyRunnerPreservesThreeRawLogsAndCoalescesUI() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r11319a-r2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let helper = root.appendingPathComponent("helper")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let bundle = root.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)

        let runner = R11319AHighFrequencyRunner(lineCount: 1000)
        let engine = PrewarmRestoreEngine(
            helperURL: helper,
            bundleURL: bundle,
            outputDirectory: root,
            targetCPID: 0x8112,
            targetBDID: 0x28,
            expectedBuildManifestSHA256: "",
            runner: runner)
        let request = CfgutilRestoreRequest(
            taskID: UUID(),
            executableURL: URL(fileURLWithPath: "/usr/bin/true"),
            ipswURL: root.appendingPathComponent("fake.ipsw"),
            targetECID: 1,
            canonicalECID: "0x0000000000000001",
            targetCPID: 0x8112,
            operation: .restore,
            outputDirectory: root)
        var updates = 0
        var deliveredSnapshots: [RestoreOutputSnapshot] = []
        let result = await engine.run(
            request: request,
            launchPermitted: { true },
            onUpdate: { snapshot in
                updates += 1
                deliveredSnapshots.append(snapshot)
            })
        await settle(milliseconds: 250)

        XCTAssertEqual(result.outcome, .success)
        print("R11319A_RAW_LINES=\(runner.expectedStdoutData.split(separator: 0x0A).count)")
        print("R11319A_UI_DELIVERIES=\(updates)")
        print("R11319A_MODEL_COMMITS=\(updates)") // 每次 UI 投递对应一次 applyEngineSnapshot
        XCTAssertGreaterThanOrEqual(updates, 1, "严禁 0 交付假 PASS")
        XCTAssertLessThanOrEqual(updates, 30)
        XCTAssertTrue(
            deliveredSnapshots.contains { $0.processLaunched != nil },
            "processLaunched（序号 0）必须送达；不得被 terminal 序号过滤")

        let stdout = try Data(contentsOf: XCTUnwrap(result.stdoutURL))
        let stderr = try Data(contentsOf: XCTUnwrap(result.stderrURL))
        let framework = try Data(contentsOf: root.appendingPathComponent("framework.log"))
        XCTAssertEqual(stdout, runner.expectedStdoutData)
        XCTAssertEqual(stderr, runner.expectedStderrData)
        XCTAssertEqual(framework, runner.expectedFrameworkData)
        XCTAssertEqual(sha256Hex(stdout), sha256Hex(runner.expectedStdoutData))
        XCTAssertEqual(sha256Hex(stderr), sha256Hex(runner.expectedStderrData))
        XCTAssertEqual(sha256Hex(framework), sha256Hex(runner.expectedFrameworkData))
        engine.cancel()
    }

    // MARK: - 7. R11.31.10（A-02）：原始管道 Data 直存 + 三路真 SHA-256

    func testRawByteSeamWritesExactBytesWithoutTrailingNewline() async throws {
        let root = try makeTempRoot("r113110-raw-exact")
        let stdoutChunks = [Data("first-line\nsecond-line".utf8)]
        let stderrChunks = [Data("warn-1\n".utf8), Data("warn-2".utf8)]
        let frameworkData = Data("framework-1\nframework-2".utf8)
        let runner = R11319ARawByteRunner(
            stdoutChunks: stdoutChunks,
            stderrChunks: stderrChunks,
            frameworkData: frameworkData)
        let engine = try makeRawEngine(root: root, runner: runner)
        let request = makeRequest(root: root)

        let result = await engine.run(
            request: request,
            launchPermitted: { true },
            onUpdate: nil)

        let expectedStdout = stdoutChunks.reduce(Data()) { $0 + $1 }
        let expectedStderr = stderrChunks.reduce(Data()) { $0 + $1 }
        let stdout = try Data(contentsOf: XCTUnwrap(result.stdoutURL))
        let stderr = try Data(contentsOf: XCTUnwrap(result.stderrURL))
        let framework = try Data(contentsOf: root.appendingPathComponent("framework.log"))
        XCTAssertEqual(stdout, expectedStdout, "不得补写末尾换行或重编码")
        XCTAssertEqual(stderr, expectedStderr)
        XCTAssertEqual(framework, frameworkData)
        XCTAssertEqual(result.stdoutSHA256, sha256Hex(expectedStdout))
        XCTAssertEqual(result.stderrSHA256, sha256Hex(expectedStderr))
        XCTAssertEqual(result.rawEvidence.status, .complete)
        XCTAssertTrue(result.rawEvidence.writeComplete)

        let verification = try XCTUnwrap(engine.lastRawEvidenceVerification)
        XCTAssertEqual(verification.source, .rawPipe)
        XCTAssertTrue(verification.isComplete)
        XCTAssertEqual(verification.stdout.sha256, sha256Hex(expectedStdout))
        XCTAssertEqual(verification.stdout.byteCount, Int64(expectedStdout.count))
        XCTAssertTrue(verification.stdout.verifiedOnDisk)
        XCTAssertEqual(verification.stderr.sha256, sha256Hex(expectedStderr))
        XCTAssertTrue(verification.stderr.verifiedOnDisk)
        XCTAssertEqual(verification.framework.sha256, sha256Hex(frameworkData))
        XCTAssertTrue(verification.framework.verifiedOnDisk)

        // 再分行送 UI：无末尾换行的最后一行也必须进入展示尾部，且原始字节不变。
        let finalTail = result.snapshot.outputTail
        XCTAssertTrue(finalTail.contains("first-line"))
        XCTAssertTrue(finalTail.contains("second-line"))
    }

    func testRawByteSeamPreservesMultibyteUTF8SplitAcrossChunks() async throws {
        let root = try makeTempRoot("r113110-raw-utf8")
        let line = "中文日志-✅-结束"
        var bytes = Data(line.utf8)
        bytes.append(0x0A)
        // 在“中”的 3 字节 UTF-8 编码中间切块。
        let splitIndex = 2
        let chunks = [bytes.prefix(splitIndex), bytes.dropFirst(splitIndex)]
        let runner = R11319ARawByteRunner(
            stdoutChunks: chunks.map { Data($0) },
            stderrChunks: [],
            frameworkData: Data("fw\n".utf8))
        let engine = try makeRawEngine(root: root, runner: runner)
        let result = await engine.run(
            request: makeRequest(root: root),
            launchPermitted: { true },
            onUpdate: nil)

        let stdout = try Data(contentsOf: XCTUnwrap(result.stdoutURL))
        XCTAssertEqual(stdout, bytes, "跨块多字节 UTF-8 不得被逐块解码破坏")
        XCTAssertEqual(result.stdoutSHA256, sha256Hex(bytes))
        XCTAssertTrue(result.snapshot.outputTail.contains(line),
                      "分行解码必须跨块重组完整 UTF-8 行")
    }

    func testRawByteSeamPreservesNonUTF8RawBytes() async throws {
        let root = try makeTempRoot("r113110-raw-binary")
        let raw = Data([0x66, 0x6F, 0x6F, 0x0A, 0xFF, 0xFE, 0x0A, 0x00, 0x01])
        let runner = R11319ARawByteRunner(
            stdoutChunks: [raw],
            stderrChunks: [Data([0xC3, 0x28, 0x0A])],
            frameworkData: Data([0x00, 0xFF, 0xFE]))
        let engine = try makeRawEngine(root: root, runner: runner)
        let result = await engine.run(
            request: makeRequest(root: root),
            launchPermitted: { true },
            onUpdate: nil)

        let stdout = try Data(contentsOf: XCTUnwrap(result.stdoutURL))
        let stderr = try Data(contentsOf: XCTUnwrap(result.stderrURL))
        let framework = try Data(contentsOf: root.appendingPathComponent("framework.log"))
        XCTAssertEqual(stdout, raw, "非 UTF-8 原始字节必须逐字节保留")
        XCTAssertEqual(stderr, Data([0xC3, 0x28, 0x0A]))
        XCTAssertEqual(framework, Data([0x00, 0xFF, 0xFE]))
        XCTAssertEqual(result.stdoutSHA256, sha256Hex(raw))
        XCTAssertEqual(result.rawEvidence.status, .complete)
        XCTAssertEqual(engine.lastRawEvidenceVerification?.source, .rawPipe)
        // UI 只做展示：可含替换字符，但绝不改写原始证据。
        XCTAssertTrue(result.snapshot.outputTail.contains("foo"))
    }

    func testRawEvidenceIncompleteWhenFrameworkLogMissing() async throws {
        let root = try makeTempRoot("r113110-raw-no-framework")
        let runner = R11319ARawByteRunner(
            stdoutChunks: [Data("line\n".utf8)],
            stderrChunks: [],
            frameworkData: nil)
        let engine = try makeRawEngine(root: root, runner: runner)
        let result = await engine.run(
            request: makeRequest(root: root),
            launchPermitted: { true },
            onUpdate: nil)

        XCTAssertEqual(result.rawEvidence.status, .incompleteProtected)
        XCTAssertFalse(result.rawEvidence.writeComplete)
        XCTAssertFalse(result.rawEvidence.tailPartialReason?.isEmpty ?? true)
        let verification = try XCTUnwrap(engine.lastRawEvidenceVerification)
        XCTAssertFalse(verification.isComplete)
        XCTAssertFalse(verification.framework.verifiedOnDisk)
        XCTAssertFalse(result.tailComplete)
    }

    func testLegacyLineOnlyRunnerNeverPretendsToHaveRawBytes() async throws {
        let root = try makeTempRoot("r113110-legacy-honest")
        let runner = R11319ALegacyPrewarmRunner(
            lineCount: 3, holdMilliseconds: 0)
        let engine = try makeRawEngine(root: root, runner: runner)
        let result = await engine.run(
            request: makeRequest(root: root),
            launchPermitted: { true },
            onUpdate: nil)

        XCTAssertEqual(result.rawEvidence.status, .incompleteProtected)
        XCTAssertFalse(result.rawEvidence.writeComplete)
        XCTAssertNil(result.stdoutURL)
        XCTAssertNil(result.rawEvidence.stdoutURL)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("stdout.raw").path),
            "不得把逐行文本写成 stdout.raw 冒充原始证据")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("stderr.raw").path))
        let verification = try XCTUnwrap(engine.lastRawEvidenceVerification)
        XCTAssertEqual(verification.source, .lineTextUnavailable)
        XCTAssertFalse(verification.isComplete)
        XCTAssertTrue(
            result.rawEvidence.tailPartialReason?.contains("原始管道字节") == true)
        XCTAssertFalse(result.tailComplete)
    }

    func testLegacySilentRunnerVerifiesEmptyStreamsByteExact() async throws {
        let root = try makeTempRoot("r113110-legacy-silent")
        let runner = R11319ASilentLegacyRunner(
            frameworkData: Data("prewarm log\n".utf8))
        let engine = try makeRawEngine(root: root, runner: runner)
        let result = await engine.run(
            request: makeRequest(root: root),
            launchPermitted: { true },
            onUpdate: nil)

        // 冻结 runner 的零输出可以与落盘结果逐字节核对；这保持既有
        // `rawEvidence == .complete` 兼容语义（例如 R11_11_1 的存档测试）。
        XCTAssertEqual(result.rawEvidence.status, .complete)
        XCTAssertTrue(result.rawEvidence.writeComplete)
        XCTAssertTrue(result.tailComplete)
        let verification = try XCTUnwrap(engine.lastRawEvidenceVerification)
        XCTAssertEqual(verification.source, .emptyStream)
        XCTAssertTrue(verification.isComplete)
        XCTAssertEqual(verification.stdout.byteCount, 0)
        XCTAssertEqual(verification.stderr.byteCount, 0)
        XCTAssertEqual(verification.framework.sha256,
                       sha256Hex(Data("prewarm log\n".utf8)))
    }

    // MARK: - 8. R11.31.10（A-01）：引擎代次门禁

    func testEngineGenerationsAreMonotonicAndInvalidatePreviousRun() async throws {
        let root = try makeTempRoot("r113110-gen")
        let runner = R11319AImmediateSuccessRunner()
        let engine = try makeRawEngine(root: root, runner: runner)
        let taskID = UUID()

        let request = makeRequest(root: root, taskID: taskID)
        _ = await engine.run(request: request, launchPermitted: { true }, onUpdate: nil)
        let firstGeneration = try XCTUnwrap(engine.lastRunGeneration)
        XCTAssertTrue(PrewarmEngineRunRegistry.isActive(
            taskID: taskID, generation: firstGeneration))

        _ = await engine.run(request: request, launchPermitted: { true }, onUpdate: nil)
        let secondGeneration = try XCTUnwrap(engine.lastRunGeneration)
        XCTAssertGreaterThan(secondGeneration, firstGeneration, "每次 run 必须单调递增代次")
        XCTAssertFalse(
            PrewarmEngineRunRegistry.isActive(taskID: taskID, generation: firstGeneration),
            "同任务新 run 必须吊销旧代次")
        XCTAssertTrue(PrewarmEngineRunRegistry.isActive(
            taskID: taskID, generation: secondGeneration))

        var delivered: [String] = []
        var stale = makeSnapshot(sequence: 99, tail: ["stale"])
        stale.stepText = "旧预热回调"
        PrewarmRestoreEngine.deliverIfCurrent(
            stale, taskID: taskID, generation: firstGeneration,
            to: { delivered.append($0.stepText) })
        XCTAssertTrue(delivered.isEmpty, "旧代次回调不得再进入消费处")
        var fresh = makeSnapshot(sequence: 100, tail: ["fresh"])
        fresh.stepText = "新预热回调"
        PrewarmRestoreEngine.deliverIfCurrent(
            fresh, taskID: taskID, generation: secondGeneration,
            to: { delivered.append($0.stepText) })
        XCTAssertEqual(delivered, ["新预热回调"])
    }

    func testFallbackToOfficialRevokesPreWarmGeneration() async throws {
        let root = try makeTempRoot("r113110-gen-fallback")
        let official = R11319AFallbackOfficialEngine()
        let engine = try makeRawEngine(
            root: root,
            runner: R11319AFallbackPreferredRunner(),
            fallbackEngine: official)
        let taskID = UUID()
        let request = makeRequest(root: root, taskID: taskID)
        var prewarmDeliveries: [String] = []
        let result = await engine.run(
            request: request,
            launchPermitted: { true },
            onUpdate: { prewarmDeliveries.append($0.stepText) })

        XCTAssertEqual(official.runCount, 1, "前置失败必须回退官方通道一次")
        XCTAssertEqual(result.outcome, .success)
        let generation = try XCTUnwrap(engine.lastRunGeneration)
        XCTAssertFalse(
            PrewarmEngineRunRegistry.isActive(taskID: taskID, generation: generation),
            "回退官方后旧预热代次必须失效")

        var staleDelivered = false
        var stale = makeSnapshot(sequence: 500, tail: ["stale-after-fallback"])
        stale.stepText = "预热引擎已启动"
        PrewarmRestoreEngine.deliverIfCurrent(
            stale, taskID: taskID, generation: generation,
            to: { _ in staleDelivered = true })
        XCTAssertFalse(staleDelivered,
                       "回退后排队中的旧预热回调不得覆盖官方通道")
        XCTAssertTrue(prewarmDeliveries.contains("官方通道写入中"),
                      "官方通道回调必须正常送达")
    }

    // MARK: - 9. R11.31.10（A-01）：真实 RestoreWorkspaceModel 夹具

    func testRealModelRecordsFirmwareUseOnceAndBatchesCurrentTaskNotifications() async throws {
        let fixture = try await R11319AModelFixture.make(
            prewarmRunner: R11319ALegacyPrewarmRunner(
                lineCount: 200, holdMilliseconds: 160))
        var notifications = 0
        let subscription = fixture.model.objectWillChange.sink { _ in
            notifications += 1
        }
        defer { subscription.cancel() }

        let run = Task { @MainActor in
            await fixture.model.testStartPrimaryThroughConfirmation()
        }
        var notificationsAtTaskStart: Int?
        var lastObservedSequence: UInt64?
        var taskSequenceCommits = 0
        for _ in 0..<2000 where fixture.official.request == nil {
            if notificationsAtTaskStart == nil,
               fixture.model.currentTask != nil {
                notificationsAtTaskStart = notifications
            }
            if let task = fixture.model.currentTask,
               task.cfgutilOutputSequence != lastObservedSequence {
                lastObservedSequence = task.cfgutilOutputSequence
                taskSequenceCommits += 1
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let prewarmNotifications = notifications - (notificationsAtTaskStart ?? notifications)
        XCTAssertNotNil(fixture.official.request, "预热前置失败后必须回退官方通道")
        XCTAssertEqual(fixture.official.requestCount, 1)
        XCTAssertEqual(
            fixture.preferences.recentUsed.count, 1,
            "processLaunched 到达后 recordFirmwareUseAfterProcessLaunch 必须恰 1 次")
        print("R11319A_MODEL_CURRENT_TASK_NOTIFICATIONS=\(prewarmNotifications)")
        print("R11319A_MODEL_CURRENT_TASK_SEQUENCE_COMMITS=\(taskSequenceCommits)")
        XCTAssertGreaterThan(prewarmNotifications, 0)
        XCTAssertLessThanOrEqual(taskSequenceCommits, 4,
                                 "currentTask 进度提交数必须远小于原始回调行数")
        XCTAssertLessThan(prewarmNotifications, 200,
                          "真实 currentTask 通知数必须小于原始回调行数（100ms 合并生效）")

        fixture.official.complete()
        await run.value
        XCTAssertEqual(fixture.model.lastCompletedTaskSnapshot?.outcome, .success)
    }

    func testRealModelFallbackKeepsOfficialChannelAndRejectsStalePreWarmGeneration() async throws {
        let fixture = try await R11319AModelFixture.make(
            prewarmRunner: R11319ALegacyPrewarmRunner(
                lineCount: 20, holdMilliseconds: 120),
            holdOfficialUntilComplete: true)
        let run = Task { @MainActor in
            await fixture.model.testStartPrimaryThroughConfirmation()
        }
        for _ in 0..<2000 where fixture.official.request == nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertNotNil(fixture.official.request)
        let attemptID = try XCTUnwrap(fixture.model.currentTask?.id)
        XCTAssertEqual(fixture.model.currentTask?.backendLabel, "官方 cfgutil")
        XCTAssertEqual(fixture.model.currentTask?.cfgutilOutputSequence, 100)

        let staleGeneration = try XCTUnwrap(
            fixture.prewarmEngine.lastRunGeneration)
        XCTAssertFalse(PrewarmEngineRunRegistry.isActive(
            taskID: attemptID, generation: staleGeneration),
            "回退官方后旧预热代次必须失效")

        var staleDelivered = false
        var stale = makeSnapshot(sequence: 999, tail: ["stale-prewarm"])
        stale.stepText = "预热引擎已启动"
        stale.processLaunched = RestoreLifecycleClock.now()
        PrewarmRestoreEngine.deliverIfCurrent(
            stale, taskID: attemptID, generation: staleGeneration,
            to: { _ in staleDelivered = true })
        XCTAssertFalse(staleDelivered, "切换/回退后旧通知必须无效")
        XCTAssertEqual(fixture.model.currentTask?.backendLabel, "官方 cfgutil")
        XCTAssertEqual(fixture.model.currentTask?.cfgutilOutputSequence, 100)
        XCTAssertEqual(fixture.preferences.recentUsed.count, 1)

        fixture.official.complete()
        await run.value
        XCTAssertEqual(fixture.model.lastCompletedTaskSnapshot?.outcome, .success)
    }

    // MARK: - helpers

    private func makeSnapshot(
        sequence: UInt64,
        tail: [String]
    ) -> RestoreOutputSnapshot {
        var snapshot = RestoreOutputSnapshot()
        snapshot.outputSequence = sequence
        snapshot.outputTail = tail
        return snapshot
    }

    private func makeTempRoot(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeRawEngine(
        root: URL,
        runner: any PrewarmRestoreExecuting,
        fallbackEngine: (any RestoreEngineRunning)? = nil
    ) throws -> PrewarmRestoreEngine {
        let helper = root.appendingPathComponent("helper")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let bundle = root.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(
            at: bundle, withIntermediateDirectories: true)
        return PrewarmRestoreEngine(
            helperURL: helper,
            bundleURL: bundle,
            outputDirectory: root,
            targetCPID: 0x8112,
            targetBDID: 0x28,
            expectedBuildManifestSHA256: "",
            runner: runner,
            fallbackEngine: fallbackEngine)
    }

    private func makeRequest(
        root: URL,
        taskID: UUID = UUID()
    ) -> CfgutilRestoreRequest {
        CfgutilRestoreRequest(
            taskID: taskID,
            executableURL: URL(fileURLWithPath: "/usr/bin/true"),
            ipswURL: root.appendingPathComponent("fake.ipsw"),
            targetECID: 1,
            canonicalECID: "0x0000000000000001",
            targetCPID: 0x8112,
            operation: .restore,
            outputDirectory: root)
    }

    private func settle(milliseconds: UInt64) async {
        try? await Task.sleep(nanoseconds: milliseconds * 1_000_000)
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private final class R11319AHighFrequencyRunner: PrewarmRestoreExecuting,
    PrewarmRawByteEmitting, @unchecked Sendable {
    var onLine: (@Sendable (String) -> Void)?
    var onProcessLaunched: (@Sendable () -> Void)?
    var onStderrLine: (@Sendable (String) -> Void)?
    var onRawBytes: (@Sendable (PrewarmRawByteStream, Data) -> Void)?
    let lineCount: Int
    private(set) var expectedStdoutData = Data()
    private(set) var expectedStderrData = Data()
    private(set) var expectedFrameworkData = Data()

    init(lineCount: Int) { self.lineCount = lineCount }

    func run(request: PrewarmRestoreRequest) async -> PrewarmRestoreOutcome {
        onProcessLaunched?()
        for index in 0..<lineCount {
            let line = #"{"bytes":0,"event":"callback","logType":-1,"operation":"-","seq":\#(index),"status":"Restoring","terminal":false}"#
            let chunk = Data((line + "\n").utf8)
            expectedStdoutData.append(chunk)
            onRawBytes?(.stdout, chunk)
            if index % 100 == 0 { await Task.yield() }
        }
        let malformed = #"{"event":"terminal""#
        let malformedChunk = Data((malformed + "\n").utf8)
        expectedStdoutData.append(malformedChunk)
        onRawBytes?(.stdout, malformedChunk)
        let terminal = #"{"event":"terminal","status":"Successful","terminal":true}"#
        let terminalChunk = Data((terminal + "\n").utf8)
        expectedStdoutData.append(terminalChunk)
        onRawBytes?(.stdout, terminalChunk)
        let final = #"{"event":"final","terminal":true,"deviceResult":"success"}"#
        let finalChunk = Data((final + "\n").utf8)
        expectedStdoutData.append(finalChunk)
        onRawBytes?(.stdout, finalChunk)

        let stderrChunk = Data("fake stderr line\n".utf8)
        expectedStderrData.append(stderrChunk)
        onRawBytes?(.stderr, stderrChunk)

        expectedFrameworkData = Data("framework line 1\nframework line 2\n".utf8)
        try? expectedFrameworkData.write(to: request.logURL)

        try? await Task.sleep(nanoseconds: 250_000_000)
        return PrewarmRestoreOutcome(
            status: .succeeded,
            fallbackSuggested: false,
            terminalStatus: "Successful",
            exitCode: 0,
            interrupted: false,
            malformedLineCount: 0,
            asyncRestoreStarted: false,
            bundleUnchanged: true,
            diagnostics: ["FAKE_TERMINAL"])
    }

    func terminateChild() {}
}

// MARK: - R11.31.10 测试替身（绝不启动真实 helper / 真实设备）

/// A-02：可注入原始管道字节的 fake 执行器。chunk 原样回调，不做任何重编码。
private final class R11319ARawByteRunner: PrewarmRestoreExecuting,
    PrewarmRawByteEmitting, @unchecked Sendable {
    var onLine: (@Sendable (String) -> Void)?
    var onProcessLaunched: (@Sendable () -> Void)?
    var onStderrLine: (@Sendable (String) -> Void)?
    var onRawBytes: (@Sendable (PrewarmRawByteStream, Data) -> Void)?

    private let stdoutChunks: [Data]
    private let stderrChunks: [Data]
    private let frameworkData: Data?

    init(stdoutChunks: [Data], stderrChunks: [Data], frameworkData: Data?) {
        self.stdoutChunks = stdoutChunks
        self.stderrChunks = stderrChunks
        self.frameworkData = frameworkData
    }

    func run(request: PrewarmRestoreRequest) async -> PrewarmRestoreOutcome {
        onProcessLaunched?()
        for chunk in stdoutChunks { onRawBytes?(.stdout, chunk) }
        for chunk in stderrChunks { onRawBytes?(.stderr, chunk) }
        if let frameworkData {
            try? frameworkData.write(to: request.logURL)
        }
        return PrewarmRestoreOutcome(
            status: .succeeded,
            fallbackSuggested: false,
            terminalStatus: "Successful",
            exitCode: 0,
            interrupted: false,
            malformedLineCount: 0,
            asyncRestoreStarted: false,
            bundleUnchanged: true,
            diagnostics: ["FAKE_TERMINAL"])
    }

    func terminateChild() {}
}

/// A-01：无输出、立即成功的 fake（只用于代次登记/吊销断言）。
private final class R11319AImmediateSuccessRunner: PrewarmRestoreExecuting,
    @unchecked Sendable {
    var onLine: (@Sendable (String) -> Void)?
    var onProcessLaunched: (@Sendable () -> Void)?
    var onStderrLine: (@Sendable (String) -> Void)?

    func run(request: PrewarmRestoreRequest) async -> PrewarmRestoreOutcome {
        PrewarmRestoreOutcome(
            status: .succeeded,
            fallbackSuggested: false,
            terminalStatus: "Successful",
            exitCode: 0,
            interrupted: false,
            malformedLineCount: 0,
            asyncRestoreStarted: false,
            bundleUnchanged: true,
            diagnostics: ["FAKE_TERMINAL"])
    }

    func terminateChild() {}
}

/// A-01：设备动作前拒绝 → 允许回退官方通道一次。
private final class R11319AFallbackPreferredRunner: PrewarmRestoreExecuting,
    @unchecked Sendable {
    var onLine: (@Sendable (String) -> Void)?
    var onProcessLaunched: (@Sendable () -> Void)?
    var onStderrLine: (@Sendable (String) -> Void)?

    func run(request: PrewarmRestoreRequest) async -> PrewarmRestoreOutcome {
        PrewarmRestoreOutcome(
            status: .refused,
            fallbackSuggested: true,
            terminalStatus: nil,
            exitCode: 2,
            interrupted: false,
            malformedLineCount: 0,
            asyncRestoreStarted: false,
            bundleUnchanged: nil,
            diagnostics: ["HELPER_REFUSED:PREWARM_BUNDLE_NOT_FOUND"])
    }

    func terminateChild() {}
}

/// A-01：官方通道 fake；回退后可正常投递官方快照。
@MainActor
private final class R11319AFallbackOfficialEngine: RestoreEngineRunning {
    private(set) var runCount = 0
    var isRunning = false
    var cancellationGraceExpired = false

    func run(
        request: CfgutilRestoreRequest,
        launchPermitted: @escaping @MainActor () -> Bool,
        onUpdate: (@MainActor (RestoreOutputSnapshot) -> Void)?
    ) async -> CfgutilRestoreRunResult {
        runCount += 1
        guard launchPermitted() else { return result(outcome: .canceled) }
        isRunning = true
        var snapshot = RestoreOutputSnapshot()
        snapshot.stepText = "官方通道写入中"
        snapshot.outputSequence = 200
        snapshot.restoreActivityObserved = true
        onUpdate?(snapshot)
        isRunning = false
        var terminal = RestoreOutputSnapshot()
        terminal.stepText = "官方完成"
        terminal.sawSuccessSummary = true
        terminal.sawRestoredSystemForTarget = true
        return CfgutilRestoreRunResult(
            outcome: .success,
            exitCode: 0,
            stdoutURL: nil,
            stderrURL: nil,
            stdoutSHA256: "",
            stderrSHA256: "",
            tailComplete: true,
            cancellationRequested: false,
            forcedKill: false,
            snapshot: terminal)
    }

    func cancel() {}
    func forceKill() {}

    private func result(outcome: RestoreOutcome) -> CfgutilRestoreRunResult {
        CfgutilRestoreRunResult(
            outcome: outcome,
            exitCode: nil,
            stdoutURL: nil,
            stderrURL: nil,
            stdoutSHA256: "",
            stderrSHA256: "",
            tailComplete: false,
            cancellationRequested: outcome == .canceled,
            forcedKill: false,
            snapshot: RestoreOutputSnapshot())
    }
}

/// A-01：冻结 runner 同款“逐行文本”fake；真实模型夹具使用。
private final class R11319ALegacyPrewarmRunner: PrewarmRestoreExecuting,
    @unchecked Sendable {
    var onLine: (@Sendable (String) -> Void)?
    var onProcessLaunched: (@Sendable () -> Void)?
    var onStderrLine: (@Sendable (String) -> Void)?

    private let lineCount: Int
    private let holdMilliseconds: UInt64

    init(lineCount: Int, holdMilliseconds: UInt64) {
        self.lineCount = lineCount
        self.holdMilliseconds = holdMilliseconds
    }

    func run(request: PrewarmRestoreRequest) async -> PrewarmRestoreOutcome {
        onProcessLaunched?()
        for index in 0..<lineCount {
            onLine?("prewarm noise line \(index)")
        }
        if holdMilliseconds > 0 {
            try? await Task.sleep(nanoseconds: holdMilliseconds * 1_000_000)
        }
        // 晚到的重复 processLaunched：模型侧必须只记 1 次固件使用。
        onProcessLaunched?()
        try? Data("legacy framework log\n".utf8).write(to: request.logURL)
        return PrewarmRestoreOutcome(
            status: .refused,
            fallbackSuggested: true,
            terminalStatus: nil,
            exitCode: 2,
            interrupted: false,
            malformedLineCount: 0,
            asyncRestoreStarted: false,
            bundleUnchanged: nil,
            diagnostics: ["HELPER_REFUSED:PREWARM_BUNDLE_NOT_FOUND"])
    }

    func terminateChild() {}
}

@MainActor
private final class R11319AOfficialEngine: RestoreEngineRunning {
    private(set) var requestCount = 0
    private(set) var request: CfgutilRestoreRequest?
    private var continuation: CheckedContinuation<Void, Never>?
    var isRunning = false
    var cancellationGraceExpired = false
    private let holdUntilComplete: Bool

    init(holdUntilComplete: Bool) {
        self.holdUntilComplete = holdUntilComplete
    }

    func run(
        request: CfgutilRestoreRequest,
        launchPermitted: @escaping @MainActor () -> Bool,
        onUpdate: (@MainActor (RestoreOutputSnapshot) -> Void)?
    ) async -> CfgutilRestoreRunResult {
        requestCount += 1
        self.request = request
        guard launchPermitted() else {
            return result(outcome: .canceled)
        }
        isRunning = true
        var snapshot = RestoreOutputSnapshot()
        snapshot.restoreActivityObserved = true
        snapshot.stepText = "RestoreOS"
        snapshot.outputSequence = 100
        onUpdate?(snapshot)
        if holdUntilComplete {
            await withCheckedContinuation { self.continuation = $0 }
        }
        isRunning = false
        var terminal = RestoreOutputSnapshot()
        terminal.stepText = "官方完成"
        terminal.sawSuccessSummary = true
        terminal.sawRestoredSystemForTarget = true
        return CfgutilRestoreRunResult(
            outcome: .success,
            exitCode: 0,
            stdoutURL: nil,
            stderrURL: nil,
            stdoutSHA256: "",
            stderrSHA256: "",
            tailComplete: true,
            cancellationRequested: false,
            forcedKill: false,
            snapshot: terminal)
    }

    func cancel() { complete() }
    func forceKill() { complete() }

    func complete() {
        continuation?.resume()
        continuation = nil
    }

    private func result(outcome: RestoreOutcome) -> CfgutilRestoreRunResult {
        CfgutilRestoreRunResult(
            outcome: outcome,
            exitCode: nil,
            stdoutURL: nil,
            stderrURL: nil,
            stdoutSHA256: "",
            stderrSHA256: "",
            tailComplete: false,
            cancellationRequested: outcome == .canceled,
            forcedKill: false,
            snapshot: RestoreOutputSnapshot())
    }
}

/// 冻结 runner 的零输出场景：不提供原始字节 seam，也不产生任何行。
private final class R11319ASilentLegacyRunner: PrewarmRestoreExecuting,
    @unchecked Sendable {
    var onLine: (@Sendable (String) -> Void)?
    var onProcessLaunched: (@Sendable () -> Void)?
    var onStderrLine: (@Sendable (String) -> Void)?
    private let frameworkData: Data

    init(frameworkData: Data) { self.frameworkData = frameworkData }

    func run(request: PrewarmRestoreRequest) async -> PrewarmRestoreOutcome {
        onProcessLaunched?()
        try? frameworkData.write(to: request.logURL)
        return PrewarmRestoreOutcome(
            status: .succeeded,
            fallbackSuggested: false,
            terminalStatus: "Successful",
            exitCode: 0,
            interrupted: false,
            malformedLineCount: 0,
            asyncRestoreStarted: false,
            bundleUnchanged: true,
            diagnostics: ["FAKE_TERMINAL"])
    }

    func terminateChild() {}
}

@MainActor
private final class R11319ACapture: RestoreCaptureLifecycle {
    var state: CaptureState
    var currentRawLogURL: URL? = URL(fileURLWithPath: "/tmp/r113110-rlm.log")

    init(state: CaptureState = .idle) { self.state = state }

    func start(preCaptureContext: String?, automatic: Bool) { state = .recording }
    func stop() { state = .finalizing }
}

/// 真实 `RestoreWorkspaceModel` 夹具：仅替换捕捉层/引擎/租约与固件偏好存储，
/// 其余装配与生产一致。
@MainActor
private final class R11319AModelFixture {
    let model: RestoreWorkspaceModel
    let official: R11319AOfficialEngine
    let preferences: FirmwarePreferencesStore
    let prewarmEngine: PrewarmRestoreEngine
    let deviceControl: DeviceControlModel
    let targetID: String

    private init(
        model: RestoreWorkspaceModel,
        official: R11319AOfficialEngine,
        preferences: FirmwarePreferencesStore,
        prewarmEngine: PrewarmRestoreEngine,
        deviceControl: DeviceControlModel,
        targetID: String
    ) {
        self.model = model
        self.official = official
        self.preferences = preferences
        self.prewarmEngine = prewarmEngine
        self.deviceControl = deviceControl
        self.targetID = targetID
    }

    static func make(
        prewarmRunner: any PrewarmRestoreExecuting,
        holdOfficialUntilComplete: Bool = false
    ) async throws -> R11319AModelFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "r113110-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        let outputRoot = root.appendingPathComponent(
            "output", isDirectory: true)
        try FileManager.default.createDirectory(
            at: outputRoot, withIntermediateDirectories: true)

        let capture = R11319ACapture()
        let official = R11319AOfficialEngine(
            holdUntilComplete: holdOfficialUntilComplete)
        let deviceControl = Self.makeDeviceControl()
        let metadataReader: (URL) throws -> IPSWMetadataReadResult = { url in
            IPSWMetadataReadResult(
                validity: .valid,
                metadata: IPSWMetadata(
                    productTypes: ["Mac14,2"],
                    identities: [
                        IPSWBuildIdentity(
                            deviceClass: "j413ap",
                            boardID: 0x24,
                            chipID: 0x8132)
                    ],
                    productVersion: "14.0",
                    productBuild: "23A344"),
                error: nil,
                fileIdentity: try? IPSWMetadataReader.fileIdentity(
                    url: url, buildManifestSHA256: "fixture-manifest"),
                buildManifestSHA256: "fixture-manifest")
        }
        let library = FirmwareLibraryStore(
            indexURL: root.appendingPathComponent("firmware-library.json"),
            metadataLoader: metadataReader)
        let preferencesURL = root
            .appendingPathComponent("FirmwarePreferences", isDirectory: true)
            .appendingPathComponent("preferences-v1.json")
        try FileManager.default.createDirectory(
            at: preferencesURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        let preferences = FirmwarePreferencesStore(fileURL: preferencesURL)
        let helper = root.appendingPathComponent("helper")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let bundle = root.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(
            at: bundle, withIntermediateDirectories: true)
        let prewarmEngine = PrewarmRestoreEngine(
            helperURL: helper,
            bundleURL: bundle,
            outputDirectory: nil,
            targetCPID: 0x8132,
            targetBDID: 0x24,
            expectedBuildManifestSHA256: "",
            runner: prewarmRunner)

        let model = RestoreWorkspaceModel(
            capture: capture,
            engine: official,
            outputRoot: outputRoot,
            maximumSnapshotAge: 3,
            heartbeatPollInterval: 0.005,
            observationHeartbeat: deviceControl.observationHeartbeat,
            portKeyResolver: { _ in "test-port" },
            portDisplayNameResolver: { _ in "测试端口" },
            metadataReader: metadataReader,
            cfgutilURL: URL(fileURLWithPath: "/usr/bin/true"),
            firmwareLibrary: library,
            firmwareIndexCache: IPSWIndexCache(
                directory: root.appendingPathComponent(
                    "FirmwareScanCache", isDirectory: true)),
            firmwarePreferences: preferences,
            historyStore: RestoreHistoryStore(
                fileURL: root.appendingPathComponent("history.json")),
            stablePortKeyProvider: { _ in "MacTest,1|builtin|test-port" },
            processLease: RestoreProcessLease(
                lockURL: root.appendingPathComponent("slot.lock"),
                checkOrphanCfgutil: false),
            secondaryEngineFactory: { official },
            prewarmEngineOverride: prewarmEngine)

        let canonicalHex = String(format: "%016llX", UInt64(0x12345670))
        let device = ObservedDevice(
            id: "ecid:\(canonicalHex)",
            ecid: canonicalHex,
            mode: .dfu,
            locationID: "01100000",
            product: "Apple Mobile Device (DFU Mode)",
            serial: "ECID:\(canonicalHex)",
            modelIdentifier: "Mac14,2",
            chipID: 0x8132,
            boardID: 0x24,
            hardwareCode: "j413ap",
            productType: "Mac14,2")
        deviceControl.applyObservationResult(.success([device]), now: Date())
        model.refreshTargets()
        let target = try XCTUnwrap(model.availableTargets.first)
        model.selectTarget(id: target.id)
        let ipsw = root.appendingPathComponent("fixture.ipsw")
        try Data("fixture".utf8).write(to: ipsw)
        await model.loadFirmware(url: ipsw)
        deviceControl.applyObservationResult(.success([device]), now: Date())
        guard model.freezeRestoreConfirmation(
            targetID: target.id, operation: .restore) else {
            throw NSError(
                domain: "R11319AModelFixture", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "无法冻结 Restore 确认"])
        }
        return R11319AModelFixture(
            model: model,
            official: official,
            preferences: preferences,
            prewarmEngine: prewarmEngine,
            deviceControl: deviceControl,
            targetID: target.id)
    }

    private static func makeDeviceControl() -> DeviceControlModel {
        let store = CalibrationStore(
            testingDocument: CalibrationDocument(
                models: [],
                ports: [],
                selectedPort: ""),
            hostModel: "MacTest,1",
            builtInLayout: nil)
        return DeviceControlModel(
            calibration: store,
            livePorts: [],
            helperAvailable: false,
            persistPortSelection: false,
            startLiveWork: false)
    }
}
