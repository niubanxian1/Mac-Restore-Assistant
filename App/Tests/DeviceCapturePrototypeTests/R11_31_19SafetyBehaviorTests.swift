import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.31.19 第一步：真行为单测（禁止源码字符串断言）。
///
/// 覆盖执行提示词 §2.9 的四类：
/// 1. P0-1 / P1-8：restore_submitting 前 stop 合法、后 stop 拒绝且 0 TERM；
///    owner 记录在 restore_started 之后失败绝不发 TERM。
/// 2. A3：强制中止 TERM×1 → 注入时钟 → KILL×1 → finish 取消 → 幂等；
///    租约按世代释放、UNKNOWN 标记保留。
/// 3. P1-2：1–4 MiB 双管道 × 50 次，字节精确、EOF 完成、0 崩溃。
/// 4. P1-7：fake cfgutil（trap '' TERM + 大输出）硬超时回收、零残留线程。
@MainActor
final class R11_31_19SafetyBehaviorTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r113119-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        ActiveOperationCoordinator.shared.resetForTesting()
        TargetModelReadOnlyResolver.resetForTesting()
    }

    override func tearDownWithError() throws {
        TargetModelReadOnlyResolver.resetForTesting()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - 夹具

    private func board(_ ecid: String) -> DeepRestoreDeviceIdentity {
        DeepRestoreDeviceIdentity(
            ecidCanonicalHex: ecid, cpid: 0x6001, bdid: 0x000A, mode: .dfu)
    }

    private func makeFirmware() throws -> URL {
        let url = root.appendingPathComponent("UniversalMac_15.6.1_24G90_Restore.ipsw")
        try Data("fake-ipsw".utf8).write(to: url)
        return url
    }

    private func makeLease() -> RestoreProcessLease {
        RestoreProcessLease(
            lockURL: root.appendingPathComponent("slot.lease"),
            requiresProtectedParent: false,
            launchGrace: 0,
            checkOrphanCfgutil: false)
    }

    private func makeSession(
        runner: FakeDeepRestoreHelper,
        lease: RestoreProcessLease,
        devices: [DeepRestoreDeviceIdentity]
    ) -> (DeepRestoreSessionModel, FakeDeepRestoreEnvironment) {
        let environment = FakeDeepRestoreEnvironment(
            helperURL: root.appendingPathComponent("mra-deep-restore-helper"),
            sessionRoot: root.appendingPathComponent("sessions", isDirectory: true),
            runner: runner,
            lease: lease,
            devices: devices)
        let model = DeepRestoreSessionModel(environment: environment)
        return (model, environment)
    }

    private func prepare(_ model: DeepRestoreSessionModel) throws {
        model.firmwareURL = try makeFirmware()
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(model.armSecondConfirmation())
    }

    private func waitForRunning(_ model: DeepRestoreSessionModel) async -> Bool {
        for _ in 0..<300 {
            if model.phase == .running || model.phase == .finished { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    private func waitForSettle(_ model: DeepRestoreSessionModel) async {
        for _ in 0..<300 {
            if !model.phase.isBusy, model.phase != .idle { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("session did not settle; phase=\(model.phase)")
    }

    private func waitUntil(
        _ condition: () -> Bool,
        timeout: TimeInterval = 2
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    // MARK: - P0-1 / P1-8

    func testOrdinaryStopBeforeRestoreSubmittingCancelsLegally() async throws {
        let target = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: target)
        runner.holdBeforeRestoreEvents = true
        runner.waitsForTermination = true
        let lease = makeLease()
        let (model, _) = makeSession(runner: runner, lease: lease, devices: [target])
        try prepare(model)
        model.start()
        let reachedRunning = await waitForRunning(model)
        XCTAssertTrue(reachedRunning, "session did not reach running")
        let reachedRestoreCall = await waitUntil { runner.restoreInvocationCount > 0 }
        XCTAssertTrue(reachedRestoreCall)
        XCTAssertTrue(model.canStop, "restore_submitting 之前必须允许安全取消")
        XCTAssertFalse(model.stopIsExitOnly)

        model.stop()
        XCTAssertEqual(runner.terminateCallCount, 1,
                       "submitting 之前的普通 stop 必须且只能发 1 次 TERM")
        await waitForSettle(model)
        XCTAssertEqual(model.phase, .finished)
    }

    func testOrdinaryStopAfterRestoreSubmittingIsRefusedWithZeroSignal() async throws {
        let target = board("0011223344556678")
        let runner = FakeDeepRestoreHelper(attachedDevice: target)
        runner.waitsForTermination = true
        runner.emitsRestoreStarted = false
        let lease = makeLease()
        let (model, _) = makeSession(runner: runner, lease: lease, devices: [target])
        try prepare(model)
        model.start()
        let reachedRunning = await waitForRunning(model)
        XCTAssertTrue(reachedRunning, "session did not reach running")
        let locked = await waitUntil { model.stopIsExitOnly }
        XCTAssertTrue(locked, "restore_submitting 必须锁存")

        XCTAssertFalse(model.canStop, "restore_submitting 之后必须撤下普通停止按钮")
        model.stop()
        XCTAssertEqual(runner.terminateCallCount, 0,
                       "restore_submitting 之后普通 stop 绝不允许发送 TERM")
        XCTAssertEqual(model.phase, .running,
                       "stop 被拒绝后必须继续监控终态")
        runner.finishNow()
        await waitForSettle(model)
    }

    func testOwnerRecordFailureAfterRestoreSubmittingNeverSendsTerm() async throws {
        let target = board("0011223344556679")
        let runner = FakeDeepRestoreHelper(attachedDevice: target)
        runner.waitsForTermination = true
        runner.emitsRestoreStarted = false
        runner.onChildLaunchedAfterEvents = true
        let lease = makeLease()
        let (model, environment) = makeSession(
            runner: runner, lease: lease, devices: [target])
        environment.ownerRecordBox.setSucceeds(false)
        try prepare(model)
        model.start()
        let reachedRunning = await waitForRunning(model)
        XCTAssertTrue(reachedRunning, "session did not reach running")
        let locked = await waitUntil { model.stopIsExitOnly }
        XCTAssertTrue(locked, "restore_submitting 必须锁存")
        // 让 MainActor 上的 owner 失败处置任务真正执行。
        _ = await waitUntil { environment.ownerRecordBox.calls.count > 0 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(runner.terminateCallCount, 0,
                       "restore_started 之后 owner 记录失败绝不发 TERM")
        runner.finishNow()
        await waitForSettle(model)
    }

    // MARK: - A3 / P2-8

    func testForceAbortBindsAttemptAndReleasesLeaseButKeepsUnknown() async throws {
        let target = board("0011223344556680")
        let runner = FakeDeepRestoreHelper(attachedDevice: target)
        runner.waitsForTermination = true
        runner.finishesOnTerminate = false
        let lease = makeLease()
        let (model, _) = makeSession(runner: runner, lease: lease, devices: [target])
        model.forcedAbortKillDelay = 0.05
        try prepare(model)
        model.start()
        let reachedRunning = await waitForRunning(model)
        XCTAssertTrue(reachedRunning, "session did not reach running")
        let forceAbortReady = await waitUntil { model.canForceAbort }
        XCTAssertTrue(forceAbortReady)
        // P2-2 fixture：phase=.running 可能早于预热解析完成；必须等子进程真正
        // 进入终止等待（越过 cancelLatched 检查），否则 spawn 前中止会让
        // Fake 提前返回而污染回收断言。
        let runnerStarted = await waitUntil { runner.isAwaitingTermination }
        XCTAssertTrue(runnerStarted, "A3：诊断子进程必须已进入终止等待")
        XCTAssertTrue(lease.isHeld)

        model.forceAbortAfterUserConfirmation()
        XCTAssertEqual(runner.terminateCallCount, 1)
        let killed = await waitUntil { runner.forceKillCallCount == 1 }
        XCTAssertTrue(killed, "1.5s 宽限后必须补发 1 次 SIGKILL")
        let released = await waitUntil { !lease.isHeld }
        XCTAssertTrue(released, "SIGKILL 后必须立即释放本会话租约")
        XCTAssertTrue(model.forcedAbortUnknownLatched)
        XCTAssertTrue(lease.hasUnknownTransaction(),
                      "UNKNOWN 在制标记必须保留到人工核实")

        // 二次点击幂等：不得再 TERM / 再 KILL。
        model.forceAbortAfterUserConfirmation()
        XCTAssertEqual(runner.terminateCallCount, 1)
        XCTAssertEqual(runner.forceKillCallCount, 1)

        runner.finishNow()
        await waitForSettle(model)
        XCTAssertTrue(lease.hasUnknownTransaction(),
                      "finish 的 defer 不得清除 UNKNOWN 标记")
    }

    func testFinishCancelsPendingForcedAbortKill() async throws {
        let target = board("0011223344556681")
        let runner = FakeDeepRestoreHelper(attachedDevice: target)
        runner.waitsForTermination = true
        runner.finishesOnTerminate = false
        let lease = makeLease()
        let (model, _) = makeSession(runner: runner, lease: lease, devices: [target])
        model.forcedAbortKillDelay = 0.4
        try prepare(model)
        model.start()
        let reachedRunning = await waitForRunning(model)
        XCTAssertTrue(reachedRunning, "session did not reach running")
        let forceAbortReady = await waitUntil { model.canForceAbort }
        XCTAssertTrue(forceAbortReady)
        let runnerStarted = await waitUntil { runner.isAwaitingTermination }
        XCTAssertTrue(runnerStarted, "A3：诊断子进程必须已进入终止等待")
        model.forceAbortAfterUserConfirmation()
        runner.finishNow()
        await waitForSettle(model)
        let killsAtFinish = runner.forceKillCallCount
        try? await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(runner.forceKillCallCount, killsAtFinish,
                       "finish 必须显式取消延迟 SIGKILL 定时器，绝不跨会话误杀")
    }

    // MARK: - Configurator 重置门禁

    func testConfiguratorResetBlockedByUnknownTransaction() async throws {
        let executor = MockConfiguratorExecutor(running: false)
        let model = ConfiguratorResetModel(
            home: root,
            executor: executor,
            files: FoundationConfiguratorFileOperating(),
            simulationOnly: true)
        model.unknownTransactionProvider = { true }
        await model.performCleanAndReset()
        XCTAssertEqual(executor.quitCount, 0,
                       "UNKNOWN 未解除时绝不允许退出/清理 Configurator")
        XCTAssertTrue(model.overallMessage.contains("UNKNOWN"))
    }

    // MARK: - P1-2：大输出 + 双管道压测

    func testLargeOutputWithStderrDrainIsExactAndComplete() {
        let megabyte = 1024 * 1024
        for iteration in 0..<50 {
            let stdoutBytes = iteration % 12 == 0 ? 4 * megabyte : megabyte
            let command = """
            dd if=/dev/zero bs=1048576 count=\(stdoutBytes / megabyte) 2>/dev/null | tr '\\0' 'A'
            dd if=/dev/zero bs=262144 count=4 2>/dev/null | tr '\\0' 'B' 1>&2
            """
            let run = ObservedDeviceReader.runProcessWithHardTimeout(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", command],
                timeout: 20,
                stderrDrain: true)
            XCTAssertFalse(run.timedOut, "iteration \(iteration) timed out")
            XCTAssertEqual(run.exitCode, 0)
            XCTAssertEqual(run.stdout.count, stdoutBytes,
                           "iteration \(iteration): stdout 字节被截断")
            XCTAssertTrue(run.stdout.allSatisfy { $0 == 0x41 },
                          "iteration \(iteration): stdout 内容损坏")
            XCTAssertTrue(run.stdoutReaderCompleted,
                          "iteration \(iteration): 必须观察到真实 EOF")
        }
    }

    func testTimedOutChildIsSIGKILLedAndReclaimedWithinBound() {
        let started = Date()
        let run = ObservedDeviceReader.runProcessWithHardTimeout(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; sleep 30"],
            timeout: 0.15)
        XCTAssertTrue(run.timedOut)
        XCTAssertTrue(run.sigkillSent)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4.0)
        XCTAssertNotNil(run.exitCode)
    }

    func testThreadCountDoesNotGrowWithRepeatedTimeouts() throws {
        let before = activeThreadCount()
        XCTAssertGreaterThan(before, 0, "线程计数必须可读，否则断言无意义")
        for _ in 0..<20 {
            let run = ObservedDeviceReader.runProcessWithHardTimeout(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["30"],
                timeout: 0.15)
            XCTAssertTrue(run.timedOut)
        }
        let after = activeThreadCount()
        XCTAssertGreaterThan(after, 0)
        XCTAssertLessThanOrEqual(after, before + 1,
                                 "线程数不得随超时次数增长：before=\(before) after=\(after)")
    }

    private func activeThreadCount() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS,
              let list else { return -1 }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list),
                      vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        return Int(count)
    }

    // MARK: - P1-7：fake cfgutil 硬超时回收

    func testFakeCfgutilIgnoringTERMIsKilledAndLeavesNoProcess() throws {
        let pidFile = root.appendingPathComponent("cfgutil.pid")
        let script = root.appendingPathComponent("cfgutil-fake.sh")
        let body = """
        #!/bin/sh
        echo $$ > "\(pidFile.path)"
        trap '' TERM
        dd if=/dev/zero bs=1024 count=2048 2>/dev/null | tr '\\0' 'x'
        sleep 30
        """
        try Data(body.utf8).write(to: script)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: script.path)

        TargetModelReadOnlyResolver.cfgutilPathOverride = script.path
        TargetModelReadOnlyResolver.processTimeoutOverride = 1.0
        let started = Date()
        let hints = TargetModelReadOnlyResolver.readCfgutil(
            probeECID: "0x0011223344556677")
        XCTAssertTrue(hints.isEmpty)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5.0,
                          "硬超时必须及时返回，不能等 sleep 30")

        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(Int32(pidText))
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline && kill(pid, 0) == 0 {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertNotEqual(kill(pid, 0), 0,
                          "超时后 fake cfgutil 不得残留（pid=\(pid)）")
    }

    func testIdleQueryIsSkippedWhileConfiguratorIsRunning() {
        let device = ObservedDevice(
            id: "usb:2", ecid: "0011223344556700", mode: .connected,
            locationID: "01100000", product: "Debug USB", serial: "2")
        TargetModelReadOnlyResolver.configuratorRunningProviderForTesting = { true }
        XCTAssertFalse(TargetModelReadOnlyResolver.shouldStartQuery(for: [device]),
                       "Configurator 运行时必须跳过空闲 cfgutil 枚举")
        TargetModelReadOnlyResolver.configuratorRunningProviderForTesting = { false }
        XCTAssertTrue(TargetModelReadOnlyResolver.shouldStartQuery(for: [device]))
    }

    func testResolverShutdownStopsIdleQueries() {
        TargetModelReadOnlyResolver.resetForTesting()
        let device = ObservedDevice(
            id: "usb:1", ecid: "0011223344556699", mode: .connected,
            locationID: "01100000", product: "Debug USB", serial: "1")
        TargetModelReadOnlyResolver.shutdown()
        XCTAssertFalse(TargetModelReadOnlyResolver.shouldStartQuery(for: [device]),
                       "退出清理后不得再发起空闲 cfgutil 枚举")
    }
}
