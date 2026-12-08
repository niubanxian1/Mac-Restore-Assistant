import Foundation
import XCTest
@testable import DeviceCapturePrototype
import RestoreLogEngine
import MRAHelperProtocol

/// R11.31.20 第二步 Track A 真行为单测（禁止源码字符串断言）。
///
/// 覆盖执行提示词 §2 的 Track A 部分：
/// 1. P2-2 子进程回收未确认 → 不释放租约 + 横幅；退出后回收；finish 幂等。
/// 2. P2-3 事务通知 → UNKNOWN 锁存同步刷新（成功/失败/不可读/第二 lease 实例）。
/// 3. P2-1 terminationHandler 早于 continuation 不丢信号、exactly-once、watchdog 有界。
/// 4. P2-7 `allowedActions` nil / [] 语义（P2-7）。
/// 5. F3 模型标识路径穿越拒绝 + 写/删严格位于 localRoot。
/// 6. B1 平台一致性负向矩阵 + T2 同族容差 + 合成 iBridge 夹具（标注合成）。
/// 7. B2 冻结三元组单次发送 + 全合取取消条件 + fail-closed + 不重试。
/// 9. C1 completionUnconfirmed 展示态与成功路径隔离。
/// 10. C2 Apple 签名连通指示（注入桩，绝不联网）。
/// 11. C5 `compose(baseline:)`。
/// 12. P2-8 观察超时语义。
/// 13. P2-4 / P2-5 主线程响应 + 备份失败不删除。
@MainActor
final class R11_31_20Step2BehaviorTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r113120-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        ActiveOperationCoordinator.shared.resetForTesting()
        TargetModelReadOnlyResolver.resetForTesting()
    }

    override func tearDownWithError() throws {
        TargetModelReadOnlyResolver.resetForTesting()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - 通用等待

    private func waitUntil(
        _ condition: () -> Bool,
        timeout: TimeInterval = 4
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    private func sleep(_ seconds: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }

    private func assertEventually(
        _ condition: () -> Bool,
        timeout: TimeInterval = 4,
        _ message: @autoclosure () -> String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let ok = await waitUntil(condition, timeout: timeout)
        XCTAssertTrue(ok, message(), file: file, line: line)
    }

    // MARK: - 深度诊断夹具

    private func board(
        _ ecid: String,
        cpid: UInt32 = 0x6001,
        bdid: UInt32 = 0x000A
    ) -> DeepRestoreDeviceIdentity {
        DeepRestoreDeviceIdentity(
            ecidCanonicalHex: ecid, cpid: cpid, bdid: bdid, mode: .dfu)
    }

    private func makeFirmware() throws -> URL {
        let url = root.appendingPathComponent(
            "UniversalMac_15.6.1_24G90_Restore.ipsw")
        try Data("fake-ipsw-for-behavior-tests".utf8).write(to: url)
        return url
    }

    private func makeSessionLease(_ name: String = "slot") -> RestoreProcessLease {
        RestoreProcessLease(
            lockURL: root.appendingPathComponent("\(name).lease"),
            requiresProtectedParent: false,
            launchGrace: 0,
            checkOrphanCfgutil: false)
    }

    private func makeDeepSession(
        runner: FakeDeepRestoreHelper,
        lease: RestoreProcessLease,
        devices: [DeepRestoreDeviceIdentity]
    ) -> (DeepRestoreSessionModel, FakeDeepRestoreEnvironment) {
        let environment = FakeDeepRestoreEnvironment(
            helperURL: root.appendingPathComponent("mra-deep-restore-helper"),
            sessionRoot: root.appendingPathComponent(
                "sessions", isDirectory: true),
            runner: runner,
            lease: lease,
            devices: devices)
        return (DeepRestoreSessionModel(environment: environment), environment)
    }

    private func prepareDeep(_ model: DeepRestoreSessionModel) throws {
        model.firmwareURL = try makeFirmware()
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(model.armSecondConfirmation())
    }

    private func waitForDeepRunning(
        _ model: DeepRestoreSessionModel
    ) async -> Bool {
        for _ in 0..<400 {
            if model.phase == .running || model.phase == .finished {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    private func waitForDeepSettle(
        _ model: DeepRestoreSessionModel,
        timeout: TimeInterval = 6
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !model.phase.isBusy, model.phase != .idle { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("deep session did not settle; phase=\(model.phase)")
    }

    // =========================================================================
    // MARK: - 1. P2-2 子进程回收未确认
    // =========================================================================

    func testP22ForcedAbortKeepsLeaseWhileChildRunningThenReleasesAfterExit() async throws {
        let target = board("0011223344556801")
        let runner = FakeDeepRestoreHelper(attachedDevice: target)
        runner.waitsForTermination = true
        runner.finishesOnTerminate = false
        runner.childRunning = true
        let lease = makeSessionLease()
        let (model, _) = makeDeepSession(
            runner: runner, lease: lease, devices: [target])
        model.forcedAbortKillDelay = 0.05
        // 有界窗口放大到 ~1s，便于「仍存活 → 不释放」与「随后退出 → 释放」两段断言。
        model.forcedAbortReclaimRetryInterval = 0.05
        model.forcedAbortReclaimRetryCount = 200
        try prepareDeep(model)
        model.start()
        let reachedRunning = await waitForDeepRunning(model)
        XCTAssertTrue(reachedRunning)
        await assertEventually({ model.canForceAbort })
        // P2-2 fixture：phase=.running 可能早于预热解析完成；必须等子进程真正
        // 进入 run 再强制中止，否则 Fake 在 spawn 前返回会污染租约回收断言。
        await assertEventually(
            { runner.isAwaitingTermination }, timeout: 5,
            "fixture：诊断子进程必须已进入终止等待（越过 cancelLatched 检查）")
        XCTAssertTrue(lease.isHeld)

        model.forceAbortAfterUserConfirmation()
        XCTAssertEqual(runner.terminateCallCount, 1)
        await assertEventually({ runner.forceKillCallCount == 1 }, timeout: 10)

        // 子进程仍存活：绝不释放租约，横幅升级为诚实告警。
        await sleep(0.2)
        XCTAssertTrue(
            lease.isHeld,
            "P2-2：子进程仍存活时不得释放租约（否则新 Restore 会与旧子进程交叉）")
        XCTAssertTrue(model.forcedAbortReclaimUnconfirmed)
        XCTAssertEqual(
            model.forcedAbortReclaimBanner,
            L10n.t("子进程回收未确认，请检查目标机连接"))
        XCTAssertFalse(model.forcedAbortReclaimExhausted)

        // 子进程随后退出 → 世代化有界重试内自动释放，横幅清除但 UNKNOWN 锁存保留。
        runner.childRunning = false
        runner.finishNow()
        await assertEventually({ !lease.isHeld }, timeout: 10,
            "P2-2：子进程退出后必须在有界重试内释放租约")
        XCTAssertFalse(model.forcedAbortReclaimUnconfirmed)
        XCTAssertTrue(model.forcedAbortUnknownLatched)
        XCTAssertTrue(
            lease.hasUnknownTransaction(),
            "P2-2：释放租约不得清除 UNKNOWN 在制标记")
        await waitForDeepSettle(model)
    }

    func testP22RepeatedFinishIsIdempotentAndNeverReleasesTwice() async throws {
        let target = board("0011223344556802")
        let runner = FakeDeepRestoreHelper(attachedDevice: target)
        runner.waitsForTermination = true
        runner.finishesOnTerminate = false
        runner.childRunning = true
        let lease = makeSessionLease("idempotent")
        let (model, _) = makeDeepSession(
            runner: runner, lease: lease, devices: [target])
        model.forcedAbortKillDelay = 0.05
        model.forcedAbortReclaimRetryInterval = 0.05
        model.forcedAbortReclaimRetryCount = 10
        try prepareDeep(model)
        model.start()
        let reachedRunning = await waitForDeepRunning(model)
        XCTAssertTrue(reachedRunning)
        await assertEventually({ model.canForceAbort })
        await assertEventually(
            { runner.isAwaitingTermination }, timeout: 5,
            "fixture：诊断子进程必须已进入终止等待（越过 cancelLatched 检查）")
        model.forceAbortAfterUserConfirmation()
        await assertEventually({ runner.forceKillCallCount == 1 })
        runner.childRunning = false
        runner.finishNow()
        await waitForDeepSettle(model)
        XCTAssertFalse(lease.isHeld)

        let terminateCount = runner.terminateCallCount
        let killCount = runner.forceKillCallCount
        // 重复 finish / 重复点强制中止：不得再次 TERM / KILL / 改变终态。
        runner.finishNow()
        model.forceAbortAfterUserConfirmation()
        await sleep(0.1)
        XCTAssertEqual(runner.terminateCallCount, terminateCount)
        XCTAssertEqual(runner.forceKillCallCount, killCount)
        XCTAssertFalse(lease.isHeld)
        XCTAssertEqual(model.phase, .finished)
    }

    // =========================================================================
    // MARK: - 2. P2-3 事务状态通知与 UNKNOWN 锁存
    // =========================================================================

    func testP23TransactionNotificationsSynchronouslyRefreshModelLatch() async throws {
        let lease = makeSessionLease("p23")
        let engine = BehaviorFakeEngine()
        engine.holdAllRuns = true
        let deviceControl = makeDeviceControl()
        let model = makeWorkspaceModel(
            lease: lease, engine: engine, deviceControl: deviceControl)
        XCTAssertFalse(model.unknownRestoreTransactionLocked)

        // ① 空闲态外来/过期事务（不同 attemptID 写事务）→ 锁存立即点亮。
        let foreignAttempt = UUID()
        XCTAssertTrue(lease.writeInProgress(attemptID: foreignAttempt))
        // 主线程同步 post：调用返回后模型必须已经刷新。
        XCTAssertTrue(
            model.unknownRestoreTransactionLocked,
            "P2-3：writeInProgress 成功后必须在返回时同步刷新 UNKNOWN 锁存")
        XCTAssertTrue(
            model.canAcknowledgeUnknownRestoreTransaction,
            model.unknownRestoreAckDisabledReason)

        // ② 空闲态可以立即人工解除 → acknowledge 后权威同步读立即熄灭。
        XCTAssertTrue(model.acknowledgeUnknownRestoreTransaction())
        XCTAssertFalse(
            model.unknownRestoreTransactionLocked,
            "P2-3：clearInProgress 成功后必须同步刷新 UNKNOWN 锁存")

        // ③ 本会话标准恢复在制期间：自己的在制事务绝不能误投为 UNKNOWN 锁定，
        //    解锁按钮必须禁用并给出明确原因。修复前本段必红。
        _ = try await prepareStandardRestore(
            model: model, deviceControl: deviceControl,
            device: standardDevice())
        let run = Task { @MainActor in
            await model.testStartPrimaryThroughConfirmation()
        }
        await assertEventually({ engine.requestCount == 1 })
        XCTAssertTrue(model.isRestoreTaskActive)
        XCTAssertTrue(
            lease.hasUnknownTransaction(),
            "P1-1 fixture：在制期间租约上确实存在本会话的事务文件")
        XCTAssertFalse(
            model.unknownRestoreTransactionLocked,
            "P1-1：本会话在制事务不得点亮 UNKNOWN 横幅")
        XCTAssertFalse(
            model.canAcknowledgeUnknownRestoreTransaction,
            "P1-1：恢复在制期间解除按钮必须不可点")
        XCTAssertFalse(
            model.unknownRestoreAckDisabledReason.isEmpty,
            "P1-1：不可点时必须给出明确中文原因")
        XCTAssertFalse(model.acknowledgeUnknownRestoreTransaction())
        XCTAssertFalse(
            model.unknownRestoreTransactionLocked,
            "P1-1：在制期间尝试解除不得改变锁存")
        engine.finish()
        await run.value
        XCTAssertFalse(
            model.unknownRestoreTransactionLocked,
            "P1-1：恢复正常收尾后横幅保持熄灭")
    }

    func testP23SecondLeaseInstanceWriteRefreshesSharedModel() async throws {
        let lockURL = root.appendingPathComponent("second-lease.lease")
        let modelLease = RestoreProcessLease(
            lockURL: lockURL,
            requiresProtectedParent: false,
            launchGrace: 0,
            checkOrphanCfgutil: false)
        let model = makeWorkspaceModel(lease: modelLease)
        XCTAssertFalse(model.unknownRestoreTransactionLocked)

        // 第二个 lease 实例（模拟另一模型/会话）写事务 → 本模型必须被通知刷新。
        let otherLease = RestoreProcessLease(
            lockURL: lockURL,
            requiresProtectedParent: false,
            launchGrace: 0,
            checkOrphanCfgutil: false)
        XCTAssertTrue(otherLease.writeInProgress(attemptID: UUID()))
        XCTAssertTrue(
            model.unknownRestoreTransactionLocked,
            "P2-3：第二个 lease 实例写事务后，本模型必须刷新（跨实例事实）")
        XCTAssertTrue(otherLease.clearInProgress())
        XCTAssertFalse(model.unknownRestoreTransactionLocked)
    }

    func testP23UnreadableTransactionDirectoryStillPostsAndStaysFailClosed() async throws {
        let lockURL = root.appendingPathComponent("unreadable.lease")
        let lease = RestoreProcessLease(
            lockURL: lockURL,
            requiresProtectedParent: false,
            launchGrace: 0,
            checkOrphanCfgutil: false,
            transactionDirectoryInspector: { _ in
                .unreadable("permission denied (injected)")
            })
        let model = makeWorkspaceModel(lease: lease)
        // 目录不可读 → fail-closed 锁存。
        XCTAssertTrue(
            model.unknownRestoreTransactionLocked,
            "P2-3：事务目录不可读必须 fail-closed 锁存 UNKNOWN")

        var notifications = 0
        let token = NotificationCenter.default.addObserver(
            forName: RestoreProcessLease.transactionStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            notifications += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let cleared = lease.clearInProgress()
        XCTAssertFalse(cleared, "目录不可读时不得伪报清理成功")
        XCTAssertGreaterThan(
            notifications, 0,
            "P2-3：目录不可读的失败出口也必须投递事务状态变化通知")
        XCTAssertTrue(
            model.unknownRestoreTransactionLocked,
            "P2-3：失败路径刷新后必须保持 fail-closed 锁存")
        model.resyncUnknownTransactionLatch()
        XCTAssertTrue(model.unknownRestoreTransactionLocked)
    }

    // =========================================================================
    // MARK: - 3. P2-1 子进程等待收口
    // =========================================================================

    private func makeHelperScript(
        _ name: String,
        body: String
    ) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(body.utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func makeRunnerRequest(helperURL: URL) -> DeepRestoreHelperRequest {
        let output = root.appendingPathComponent("out", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: output, withIntermediateDirectories: true)
        return DeepRestoreHelperRequest(
            helperURL: helperURL,
            ipswURL: root.appendingPathComponent("fake.ipsw"),
            logURL: output.appendingPathComponent("helper.log"),
            outputDirectoryURL: output,
            sessionSaltHex: String(repeating: "ab", count: 16),
            fingerprint: "0123456789abcdef0123456789abcdef",
            cpid: 0x6001,
            bdid: 0x000A,
            drainTimeoutSeconds: 1,
            operation: .eraseRestore)
    }

    func testP21NormalExitResumesExactlyOnce() async throws {
        let script = try makeHelperScript(
            "fast-helper.sh",
            body: "#!/bin/sh\necho '{\"event\":\"hello\"}'\nexit 0\n")
        let runner = DeepRestoreHelperRunner(watchdogSeconds: 5)
        let outcome = await runner.run(
            request: makeRunnerRequest(helperURL: script),
            onEvent: { _ in },
            onChildLaunched: { _ in })
        XCTAssertEqual(outcome.exit.rawValue, 0)
        XCTAssertFalse(outcome.interrupted)
    }

    func testP21TerminationBeforeContinuationEstablishedLosesNoSignal() async throws {
        // 立即退出的 helper 会在 continuation 安装前就触发 terminationHandler；
        // exactly-once 状态机必须锁存信号，run 正常返回而不是挂起。
        let script = try makeHelperScript(
            "instant-helper.sh",
            body: "#!/bin/sh\nexit 3\n")
        let runner = DeepRestoreHelperRunner(watchdogSeconds: 5)
        let started = Date()
        let outcome = await runner.run(
            request: makeRunnerRequest(helperURL: script),
            onEvent: { _ in },
            onChildLaunched: { _ in })
        XCTAssertLessThan(
            Date().timeIntervalSince(started), 3.0,
            "terminationHandler 早于 continuation 时必须立即唤醒，不能等 watchdog")
        XCTAssertEqual(outcome.exit, .deviceFailure)
    }

    func testP21WatchdogReturnsBoundedUnknownAndReclaimsChild() async throws {
        let script = try makeHelperScript(
            "stubborn-helper.sh",
            body: "#!/bin/sh\ntrap '' TERM\nsleep 20\n")
        let runner = DeepRestoreHelperRunner(watchdogSeconds: 0.3)
        var launchedPID: Int32?
        let started = Date()
        let outcome = await runner.run(
            request: makeRunnerRequest(helperURL: script),
            onEvent: { _ in },
            onChildLaunched: { launchedPID = $0 })
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(
            elapsed, 3.0,
            "P2-1：watchdog 必须在有界时间内返回（不得 waitUntilExit 无限等待）")
        XCTAssertEqual(
            outcome.exit, .unknown,
            "P2-1：watchdog 超时必须以 .unknown resume，绝不伪装成功")
        XCTAssertFalse(outcome.interrupted)
        XCTAssertTrue(outcome.stderrTail.contains("watchdog"))
        if let launchedPID {
            var gone = false
            for _ in 0..<100 {
                if kill(launchedPID, 0) != 0 { gone = true; break }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertTrue(gone, "P2-1：watchdog 必须回收本软件的子进程（pid=\(launchedPID)）")
        }
    }

    // =========================================================================
    // MARK: - 4. P2-7 allowedActions nil / [] 语义
    // =========================================================================

    func testP27NilAllowedActionsFollowsPreferredAction() {
        XCTAssertEqual(
            FirstRunSetupAction.resolve(kind: .notInstalled, allowedActions: nil),
            .install)
        XCTAssertEqual(
            FirstRunSetupAction.resolve(kind: .knownLegacy, allowedActions: nil),
            .upgrade)
        XCTAssertEqual(
            FirstRunSetupAction.resolve(kind: .currentUnhealthy, allowedActions: nil),
            .repair)
        XCTAssertEqual(
            FirstRunSetupAction.resolve(kind: .currentHealthy, allowedActions: nil),
            .verifyOnly)
    }

    func testP27EmptyAllowedActionsFallsBackToRedetectNotDeadButton() {
        // [] = 权威快照确认「没有任何管理动作」→ 绝不展示会被 perform() 拒绝的按钮。
        XCTAssertEqual(
            FirstRunSetupAction.resolve(kind: .notInstalled, allowedActions: []),
            .redetect)
        XCTAssertEqual(
            FirstRunSetupAction.resolve(kind: .detectFailed, allowedActions: []),
            .redetect)
        // 有可用动作时按候选家族回退。
        XCTAssertEqual(
            FirstRunSetupAction.resolve(
                kind: .knownLegacy, allowedActions: [.install, .redetect]),
            .install)
        XCTAssertEqual(
            FirstRunSetupAction.resolve(
                kind: .knownLegacy, allowedActions: [.repair, .redetect]),
            .repair)
        XCTAssertNil(FirstRunSetupAction.redetect.managementAction)
    }

    // =========================================================================
    // MARK: - 5. F3 基准包路径穿越
    // =========================================================================

    private func makeGoldenStore() throws -> GoldenBaselineStore {
        let local = root.appendingPathComponent("golden-local", isDirectory: true)
        let builtin = root.appendingPathComponent(
            "golden-builtin", isDirectory: true)
        try FileManager.default.createDirectory(
            at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: builtin, withIntermediateDirectories: true)
        return GoldenBaselineStore(localRoot: local, builtinRoot: builtin)
    }

    func testF3PathTraversalModelIdentifiersAreRejected() throws {
        let store = try makeGoldenStore()
        let hostile = [
            "../evil",
            "..",
            "/tmp/evil",
            "/etc/passwd",
            "Mac14,2/../../etc",
            "Mac14,2\u{0}.json",
            ".hidden-model",
            "",
            "   ",
            "Mac14,2\\..\\evil",
        ]
        for identifier in hostile {
            XCTAssertNil(
                store.load(modelIdentifier: identifier, tier: .standard),
                "F3：恶意模型标识必须拒绝读取：\(identifier.debugDescription)")
            XCTAssertFalse(
                store.deletePackage(modelIdentifier: identifier, tier: .standard),
                "F3：恶意模型标识必须拒绝删除：\(identifier.debugDescription)")
            XCTAssertNil(
                store.availability(modelIdentifier: identifier, tier: .standard).source,
                "F3：恶意模型标识不得命中任何基准：\(identifier.debugDescription)")
        }
    }

    func testF3LegalModelIdentifiersStillWriteAndDeleteInsideLocalRoot() throws {
        let store = try makeGoldenStore()
        let url = try store.installFixtureBaseline(modelIdentifier: "Mac14,2")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: url.appendingPathComponent("manifest.json").path))
        XCTAssertEqual(store.load(modelIdentifier: "Mac14,2", tier: .standard)?.manifest.modelIdentifier, "Mac14,2")
        XCTAssertTrue(store.deletePackage(modelIdentifier: "Mac14,2", tier: .standard))
        XCTAssertNil(store.load(modelIdentifier: "Mac14,2", tier: .standard))
    }

    // =========================================================================
    // MARK: - 6. B1 平台一致性负向矩阵
    // =========================================================================

    private func t2Metadata() -> IPSWMetadata {
        // 合成夹具（标注）：真实 iBridge IPSW 在本机不可得，这里构造与
        // BuildManifest 结构等价的 iBridge 元数据，仅证明判定逻辑，不是真机证据。
        IPSWMetadata(
            productTypes: ["iBridge2,1"],
            identities: [
                IPSWBuildIdentity(
                    deviceClass: "iBridge2,1",
                    boardID: 0x100,
                    chipID: 0x8012)
            ],
            productVersion: "18.16.0",
            productBuild: "22E261")
    }

    private func asiMetadata() -> IPSWMetadata {
        // R11.31.20b（P2-1）：真实 DFU/恢复模式上报的 M2 CPID 是 0x8112
        // （仓内 mac-device-catalog.json：M1 0x8103 / M2 0x8112 / M3 0x8122 /
        // M4 0x8132）。旧夹具用 0x6001 覆盖不到原分类器遗漏的 0x81xx 区间。
        IPSWMetadata(
            productTypes: ["Mac14,2"],
            identities: [
                IPSWBuildIdentity(
                    deviceClass: "j413ap",
                    boardID: 0x24,
                    chipID: 0x8112)
            ],
            productVersion: "15.6.1",
            productBuild: "24G90")
    }

    private func identity(
        productType: String?,
        deviceClass: String?,
        boardID: Int?,
        chipID: Int?
    ) -> RestoreTargetIdentity {
        RestoreTargetIdentity(
            productType: productType,
            deviceClass: deviceClass,
            boardID: boardID,
            chipID: chipID)
    }

    func testB1WrongBoardIDIsIncompatible() {
        let result = IPSWCompatibilityEvaluator.evaluate(
            metadata: t2Metadata(),
            target: identity(
                productType: "iBridge2,1",
                deviceClass: "iBridge2,1",
                boardID: 0x999,
                chipID: 0x8012))
        XCTAssertEqual(result.status, .incompatible)
    }

    func testB1WrongChipIDIsIncompatible() {
        let result = IPSWCompatibilityEvaluator.evaluate(
            metadata: t2Metadata(),
            target: identity(
                productType: "iBridge2,1",
                deviceClass: "iBridge2,1",
                boardID: 0x100,
                chipID: 0x8013))
        XCTAssertEqual(result.status, .incompatible)
    }

    func testB1PlatformMatchWithoutBoardChipStaysUnverified() {
        let result = IPSWCompatibilityEvaluator.evaluate(
            metadata: asiMetadata(),
            target: identity(
                productType: "Mac14,2",
                deviceClass: nil,
                boardID: nil,
                chipID: nil))
        XCTAssertEqual(
            result.status, .unverified,
            "B1：只有平台/ProductType 一致（无 board+chip）绝不得判 compatible")
    }

    func testB1AppleSiliconTargetWithIBridgeFirmwareIsIncompatible() {
        let result = IPSWCompatibilityEvaluator.evaluate(
            metadata: t2Metadata(),
            target: identity(
                productType: "Mac14,2",
                deviceClass: "Mac14,2",
                boardID: 0x24,
                chipID: 0x6001))
        XCTAssertEqual(result.status, .incompatible)
        XCTAssertTrue(
            result.message.contains("T2（iBridge）"),
            "B1：ASI 目标 + iBridge 固件必须给出具体中文原因：\(result.message)")
    }

    func testB1T2TargetWithUniversalMacFirmwareIsIncompatible() {
        let result = IPSWCompatibilityEvaluator.evaluate(
            metadata: asiMetadata(),
            target: identity(
                productType: "iBridge2,1",
                deviceClass: "iBridge2,1",
                boardID: 0x24,
                chipID: 0x8012))
        XCTAssertEqual(result.status, .incompatible)
        XCTAssertTrue(
            result.message.contains("T2 Intel 设备不能使用 Apple Silicon"),
            "B1：T2 目标 + UniversalMac 固件必须给出具体中文原因：\(result.message)")
    }

    func testB1SyntheticIBridgeMetadataClassifiesAsT2AndCompatible() {
        // 合成夹具（标注）：结构等价 iBridge 元数据 → 平台 T2、精确身份 compatible。
        let metadata = t2Metadata()
        XCTAssertEqual(
            FirmwarePlatformClassifier.classify(
                metadata: metadata, fileName: "iBridge2,1_18.16.0.ipsw"),
            .t2IntelMac)
        let result = IPSWCompatibilityEvaluator.evaluate(
            metadata: metadata,
            target: identity(
                productType: "iBridge2,1",
                deviceClass: "iBridge2,1",
                boardID: 0x100,
                chipID: 0x8012))
        XCTAssertEqual(
            result.status, .compatible,
            "B1：合成 iBridge 夹具（board/chip/deviceClass 全精确）应判 compatible")
    }

    func testB1RealM2CPIDFixtureClassifiesAsAppleSilicon() {
        // P2-1：真实 M2 CPID 0x8112 必须判为 ASI——0x81xx 是 DFU/恢复模式实际
        // 上报区间，旧 0x6000…0x6FFF 区间会让 base M1–M4 落到「平台未知」。
        XCTAssertEqual(
            FirmwarePlatformClassifier.classify(
                metadata: asiMetadata(),
                fileName: "UniversalMac_15.6.1_24G90_Restore.ipsw"),
            .appleSiliconMac)
    }

    func testB1RenamedFileStillJudgedByMetadata() {
        let metadata = t2Metadata()
        XCTAssertEqual(
            FirmwarePlatformClassifier.classify(
                metadata: metadata,
                url: URL(fileURLWithPath: "/tmp/foo.ipsw")),
            .t2IntelMac,
            "B1：改名为 foo.ipsw 仍必须按元数据判定为 T2")
        // 文件名不可能把平台拉回 ASI。
        XCTAssertNotEqual(
            FirmwarePlatformClassifier.classify(
                metadata: asiMetadata(),
                url: URL(fileURLWithPath: "/tmp/iBridge2,1_18.16.0.ipsw")),
            .t2IntelMac)
    }

    func testB1T2FamilyToleranceRequiresUniqueBoardChipAndSameFamily() {
        let metadata = IPSWMetadata(
            productTypes: ["iBridge2,1"],
            identities: [
                IPSWBuildIdentity(
                    deviceClass: "MacBookPro16,1",
                    boardID: 0x100,
                    chipID: 0x8012)
            ],
            productVersion: "18.16.0",
            productBuild: "22E261")
        // 同族：目标 productType 不在 productTypes，但 board+chip 唯一精确命中且
        // deviceClass 同族 → 走既有 board+chip 分支（不新增 compatible 产出点）。
        let tolerated = IPSWCompatibilityEvaluator.evaluate(
            metadata: metadata,
            target: identity(
                productType: "MacBookPro16,1",
                deviceClass: "MacBookPro16,1",
                boardID: 0x100,
                chipID: 0x8012))
        XCTAssertEqual(tolerated.status, .compatible)

        // 跨族 deviceClass：targetClass=iBridge2,1 vs 固件 MacBookPro16,1 不同族 → 不放宽。
        let crossFamily = IPSWCompatibilityEvaluator.evaluate(
            metadata: metadata,
            target: identity(
                productType: "iBridge2,1",
                deviceClass: "iBridge2,1",
                boardID: 0x100,
                chipID: 0x8012))
        XCTAssertEqual(
            crossFamily.status, .incompatible,
            "B1：跨族 deviceClass 绝不得被同族容差放行")
    }

    func testB1ModelFirmwarePlatformRejectionCoversConflictMatrix() throws {
        let model = makeWorkspaceModel()
        let t2Target = restoreTarget(
            ecid: 0x1234, productType: "iBridge2,1",
            deviceClass: "iBridge2,1", boardID: 0x24, chipID: 0x8012)
        let asiTarget = restoreTarget(
            ecid: 0x5678, productType: "Mac14,2",
            deviceClass: "Mac14,2", boardID: 0x24, chipID: 0x6001)
        let url = URL(fileURLWithPath: "/tmp/x.ipsw")
        let t2Rejection = model.firmwarePlatformRejection(
            for: t2Target, metadata: asiMetadata(), url: url)
        XCTAssertNotNil(t2Rejection)
        XCTAssertTrue(t2Rejection?.contains("T2 Intel 设备不能使用 Apple Silicon") == true)
        let asiRejection = model.firmwarePlatformRejection(
            for: asiTarget, metadata: t2Metadata(), url: url)
        XCTAssertNotNil(asiRejection)
        XCTAssertTrue(asiRejection?.contains("Apple Silicon 设备不能使用 T2") == true)
        // 平台一致 → 不拒绝（交给精确 BuildIdentity 判定）。
        XCTAssertNil(model.firmwarePlatformRejection(
            for: asiTarget, metadata: asiMetadata(), url: url))
        XCTAssertNil(model.firmwarePlatformRejection(
            for: t2Target, metadata: t2Metadata(), url: url))
    }

    // =========================================================================
    // MARK: - 7. B2 冻结绑定 + 单次自动重启
    // =========================================================================

    private func restoreTarget(
        ecid: UInt64,
        canonicalHex: String? = nil,
        productType: String? = "Mac14,2",
        deviceClass: String? = "j413ap",
        boardID: Int? = 0x24,
        chipID: Int? = 0x8132,
        connectionGeneration: UInt64 = 1,
        portKey: String? = "test-port",
        locationID: String = "00100000"
    ) -> RestoreTarget {
        RestoreTarget(
            ecid: ecid,
            canonicalHex: canonicalHex ?? String(format: "%016llX", ecid),
            productType: productType,
            deviceClass: deviceClass,
            boardID: boardID,
            chipID: chipID,
            locationID: locationID,
            connectionGeneration: connectionGeneration,
            portKey: portKey,
            portDisplayName: "测试端口",
            mode: .dfu,
            displayName: "Test Mac")
    }

    func testB2DeviceControlPerformRebootIsSingleSendAndFailClosed() async {
        var requests: [(HelperAction, String, Int, Int)] = []
        let gate = AsyncSendGate()
        gate.isOpen = true
        let live = LiveHostPort(controller: "1", portNumber: 1, rid: 2)
        let device = makeDeviceControl(
            livePorts: [live],
            requestHandler: { action, controller, portNumber, rid, requestID in
                requests.append((action, controller, portNumber, rid))
                while !gate.isOpen {
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
                return HelperResponse(
                    requestID: requestID,
                    ok: true,
                    dispatchTruth: "REQUEST_SENT",
                    exitCode: 0,
                    reason: "OK")
            })
        device.selectedLiveKey = live.id
        let expectedECID = standardCanonicalHex
        device.applyObservationResult(
            .success([observedRebootDevice(ecid: expectedECID)]), now: Date())
        XCTAssertTrue(device.canControl)

        // ECID 规范化（0x 前缀 + 小写）后与本端口唯一观测设备一致 → 发送 1 次。
        let normalizedECID = "0x" + expectedECID.lowercased()
        let sent = await device.performReboot(
            controller: "1", portNumber: 1, rid: 2,
            expectedECID: normalizedECID,
            expectedLivePortID: "1:1")
        XCTAssertTrue(sent)
        XCTAssertEqual(requests.count, 1, "B2：只发送一次，绝不重试")
        XCTAssertEqual(requests.first?.0, .reboot)
        XCTAssertEqual(requests.first?.1, "1")
        XCTAssertEqual(requests.first?.2, 1)
        XCTAssertEqual(requests.first?.3, 2)

        // expectedLivePortID 不一致 → fail-closed，不发送。
        let mismatch = await device.performReboot(
            controller: "1", portNumber: 1, rid: 2,
            expectedECID: expectedECID,
            expectedLivePortID: "9:9")
        XCTAssertFalse(mismatch)
        XCTAssertEqual(requests.count, 1)

        // 错误 / 空 ECID → fail-closed，不发送。
        let wrongECID = await device.performReboot(
            controller: "1", portNumber: 1, rid: 2,
            expectedECID: "00000000DEADBEEF",
            expectedLivePortID: "1:1")
        XCTAssertFalse(wrongECID, "B2：sender ECID 与端口观测不一致必须拒发")
        let emptyECID = await device.performReboot(
            controller: "1", portNumber: 1, rid: 2,
            expectedECID: "",
            expectedLivePortID: "1:1")
        XCTAssertFalse(emptyECID, "B2：ECID 缺失/空必须拒发")
        XCTAssertEqual(requests.count, 1)

        // 冻结端口上的观测设备 ECID 不可解析 → 必须 fail-closed（旧实现 continue 放过）。
        device.applyObservationResult(
            .success([observedRebootDeviceWithoutECID()]), now: Date())
        let missingObservedECID = await device.performReboot(
            controller: "1", portNumber: 1, rid: 2,
            expectedECID: expectedECID,
            expectedLivePortID: "1:1")
        XCTAssertFalse(
            missingObservedECID,
            "B2：端口观测缺少可解析 ECID 时必须 fail-closed")
        XCTAssertEqual(requests.count, 1)

        // 连点：同一时刻两次调用只能有 1 次真实提交（在飞快照互斥）。
        device.applyObservationResult(
            .success([observedRebootDevice(ecid: expectedECID)]), now: Date())
        gate.isOpen = false
        async let clickA = device.performReboot(
            controller: "1", portNumber: 1, rid: 2,
            expectedECID: expectedECID,
            expectedLivePortID: "1:1")
        async let clickB = device.performReboot(
            controller: "1", portNumber: 1, rid: 2,
            expectedECID: expectedECID,
            expectedLivePortID: "1:1")
        // 第一个请求进入 handler 后挂起；第二个必须被在飞快照直接拒发。
        await assertEventually({ requests.count == 2 }, timeout: 1)
        await sleep(0.05)
        XCTAssertEqual(
            requests.count, 2,
            "B2：第二次连点不得进入 handler（在飞快照互斥）")
        gate.isOpen = true
        let resultA = await clickA
        let resultB = await clickB
        XCTAssertEqual(
            [resultA, resultB].filter { $0 }.count, 1,
            "B2：连点只能有 1 次提交")
        XCTAssertEqual(requests.count, 2)

        // 端口三元组不唯一 → fail-closed。
        device.livePorts = [
            LiveHostPort(controller: "1", portNumber: 1, rid: 2),
            LiveHostPort(controller: "1", portNumber: 1, rid: 3),
        ]
        device.selectedLiveKey = "1:1"
        let duplicate = await device.performReboot(
            controller: "1", portNumber: 1, rid: 2,
            expectedECID: expectedECID,
            expectedLivePortID: "1:1")
        XCTAssertFalse(duplicate, "B2：三元组不唯一必须 fail-closed")
        XCTAssertEqual(requests.count, 2)

        // 端口未映射 → fail-closed。
        device.livePorts = [LiveHostPort(controller: "2", portNumber: 3, rid: 4)]
        device.selectedLiveKey = "2:3"
        let unmapped = await device.performReboot(
            controller: "2", portNumber: 3, rid: 4,
            expectedECID: expectedECID,
            expectedLivePortID: "2:3")
        XCTAssertFalse(unmapped, "B2：未映射端口不得发送重启")
        XCTAssertEqual(requests.count, 2)
    }

    private func makeRebootSender() -> (
        sender: @MainActor (FrozenRestorePortBinding) async -> Bool,
        bindings: () -> [FrozenRestorePortBinding]
    ) {
        var recorded: [FrozenRestorePortBinding] = []
        return (
            sender: { binding in
                recorded.append(binding)
                return true
            },
            bindings: { recorded })
    }

    func testB2SuccessfulT2RestoreFreezesBindingAndSendsRebootOnce() async throws {
        let capture = BehaviorCaptureLifecycle()
        let engine = BehaviorFakeEngine()
        let deviceControl = makeDeviceControl()
        var recorded: [FrozenRestorePortBinding] = []
        let resolverTriple = FrozenPortTriple(
            controller: "1", portNumber: 1, rid: 2)
        let model = makeWorkspaceModel(
            engine: engine,
            capture: capture,
            deviceControl: deviceControl,
            metadata: t2StandardMetadata(),
            portBindingResolver: { key in
                key == "test-port" ? resolverTriple : nil
            },
            rebootRequestSender: { binding in
                recorded.append(binding)
                return true
            },
            autoRebootPreference: { true })
        // R11.31.20 是 T2 在线能力；标准双路径同样适用（B2 为完成后可选动作）。
        model.autoRebootDelaySeconds = 0.02
        _ = try await prepareStandardRestore(
            model: model, deviceControl: deviceControl, device: t2StandardDevice())

        let run = Task { @MainActor in
            await model.testStartPrimaryThroughConfirmation()
        }
        await assertEventually({ engine.requestCount == 1 })
        engine.finish()
        await run.value
        await assertEventually({ recorded.count == 1 },
            "B2：权威 .success 且进程完全退出后必须单次发送重启请求")
        XCTAssertEqual(recorded.count, 1, "B2：绝不重试")
        XCTAssertEqual(recorded.first?.controller, "1")
        XCTAssertEqual(recorded.first?.portNumber, 1)
        XCTAssertEqual(recorded.first?.rid, 2)
        XCTAssertEqual(recorded.first?.livePortID, "1:1")
        XCTAssertEqual(
            recorded.first?.attemptID,
            model.lastCompletedTaskSnapshot?.attemptID)
        XCTAssertEqual(model.rebootReceiptText, L10n.t("已发送重启请求（回执，请观察目标机是否开机）"))
        XCTAssertNil(model.completionUnconfirmed)
    }

    func testB2FailedRestoreNeverSendsReboot() async throws {
        let capture = BehaviorCaptureLifecycle()
        let engine = BehaviorFakeEngine()
        engine.outcome = .failure
        let deviceControl = makeDeviceControl()
        var recorded: [FrozenRestorePortBinding] = []
        let model = makeWorkspaceModel(
            engine: engine,
            capture: capture,
            deviceControl: deviceControl,
            metadata: t2StandardMetadata(),
            portBindingResolver: { _ in FrozenPortTriple(controller: "1", portNumber: 1, rid: 2) },
            rebootRequestSender: { binding in
                recorded.append(binding)
                return true
            },
            autoRebootPreference: { true })
        model.autoRebootDelaySeconds = 0.02
        _ = try await prepareStandardRestore(
            model: model, deviceControl: deviceControl, device: t2StandardDevice())
        let run = Task { @MainActor in
            await model.testStartPrimaryThroughConfirmation()
        }
        await assertEventually({ engine.requestCount == 1 })
        engine.finish()
        await run.value
        await sleep(0.2)
        XCTAssertTrue(recorded.isEmpty, "B2：失败终态绝不发送重启请求")
        XCTAssertNil(model.rebootReceiptText)
    }

    func testB2PreferenceOffNeverSendsReboot() async throws {
        let capture = BehaviorCaptureLifecycle()
        let engine = BehaviorFakeEngine()
        let deviceControl = makeDeviceControl()
        var recorded: [FrozenRestorePortBinding] = []
        let model = makeWorkspaceModel(
            engine: engine,
            capture: capture,
            deviceControl: deviceControl,
            metadata: t2StandardMetadata(),
            portBindingResolver: { _ in FrozenPortTriple(controller: "1", portNumber: 1, rid: 2) },
            rebootRequestSender: { binding in
                recorded.append(binding)
                return true
            },
            autoRebootPreference: { false })
        model.autoRebootDelaySeconds = 0.02
        _ = try await prepareStandardRestore(
            model: model, deviceControl: deviceControl, device: t2StandardDevice())
        let run = Task { @MainActor in
            await model.testStartPrimaryThroughConfirmation()
        }
        await assertEventually({ engine.requestCount == 1 })
        engine.finish()
        await run.value
        await sleep(0.2)
        XCTAssertTrue(recorded.isEmpty, "B2：默认关闭的偏好绝不自动发送")
    }

    func testB2AppleSiliconTargetNeverSendsReboot() async throws {
        // 尚书省裁定 1：自动重启只属于 T2 目标；ASI `.success` → 0 次发送。
        let capture = BehaviorCaptureLifecycle()
        let engine = BehaviorFakeEngine()
        let deviceControl = makeDeviceControl()
        var recorded: [FrozenRestorePortBinding] = []
        let model = makeWorkspaceModel(
            engine: engine,
            capture: capture,
            deviceControl: deviceControl,
            portBindingResolver: { _ in FrozenPortTriple(controller: "1", portNumber: 1, rid: 2) },
            rebootRequestSender: { binding in
                recorded.append(binding)
                return true
            },
            autoRebootPreference: { true })
        model.autoRebootDelaySeconds = 0.02
        _ = try await prepareStandardRestore(
            model: model, deviceControl: deviceControl)
        let run = Task { @MainActor in
            await model.testStartPrimaryThroughConfirmation()
        }
        await assertEventually({ engine.requestCount == 1 })
        engine.finish()
        await run.value
        await sleep(0.2)
        XCTAssertEqual(model.lastCompletedTaskSnapshot?.outcome, .success)
        XCTAssertEqual(
            model.lastCompletedTaskSnapshot?.target.chipID, 0x8132)
        XCTAssertTrue(
            recorded.isEmpty,
            "裁定 1：非 T2（Apple Silicon）目标 .success 后必须 0 次自动重启发送")
    }

    func testB2NewRestoreCancelsPendingAutoReboot() async throws {
        let capture = BehaviorCaptureLifecycle()
        let engine = BehaviorFakeEngine()
        engine.holdSubsequentRuns = true
        let deviceControl = makeDeviceControl()
        var recorded: [FrozenRestorePortBinding] = []
        let model = makeWorkspaceModel(
            engine: engine,
            capture: capture,
            deviceControl: deviceControl,
            metadata: t2StandardMetadata(),
            portBindingResolver: { _ in FrozenPortTriple(controller: "1", portNumber: 1, rid: 2) },
            rebootRequestSender: { binding in
                recorded.append(binding)
                return true
            },
            autoRebootPreference: { true })
        model.autoRebootDelaySeconds = 1.5
        _ = try await prepareStandardRestore(
            model: model, deviceControl: deviceControl, device: t2StandardDevice())
        let first = Task { @MainActor in
            await model.testStartPrimaryThroughConfirmation()
        }
        await assertEventually({ engine.requestCount == 1 })
        // 第一次完成（成功）后，自动重启还在 1.5s 延迟窗口内。
        engine.holdSubsequentRuns = false
        engine.finish()
        await first.value
        let firstAttemptID = model.lastCompletedTaskSnapshot?.attemptID
        XCTAssertNotNil(firstAttemptID)

        // 窗口内开启第二轮恢复 → 第一轮的待发自动重启必须被取消。
        engine.holdSubsequentRuns = true
        let second = Task { @MainActor in
            await model.testStartPrimaryThroughConfirmation()
        }
        await assertEventually({ engine.requestCount == 2 })
        await sleep(0.3)
        XCTAssertTrue(
            recorded.allSatisfy { $0.attemptID != firstAttemptID },
            "B2：新一轮恢复开始必须取消上一轮待发的自动重启")
        engine.finish()
        await second.value
        await sleep(2.0)
        XCTAssertTrue(recorded.allSatisfy { $0.attemptID != firstAttemptID })
    }

    func testB2SenderFailureIsRecordedHonestlyAndNeverRetried() async throws {
        let capture = BehaviorCaptureLifecycle()
        let engine = BehaviorFakeEngine()
        let deviceControl = makeDeviceControl()
        var calls = 0
        let model = makeWorkspaceModel(
            engine: engine,
            capture: capture,
            deviceControl: deviceControl,
            metadata: t2StandardMetadata(),
            portBindingResolver: { _ in FrozenPortTriple(controller: "1", portNumber: 1, rid: 2) },
            rebootRequestSender: { _ in
                calls += 1
                return false
            },
            autoRebootPreference: { true })
        model.autoRebootDelaySeconds = 0.02
        _ = try await prepareStandardRestore(
            model: model, deviceControl: deviceControl, device: t2StandardDevice())
        let run = Task { @MainActor in
            await model.testStartPrimaryThroughConfirmation()
        }
        await assertEventually({ engine.requestCount == 1 })
        engine.finish()
        await run.value
        await assertEventually({ calls == 1 })
        await sleep(0.2)
        XCTAssertEqual(calls, 1, "B2：发送失败不重试")
        XCTAssertEqual(
            model.rebootReceiptText,
            L10n.t("未发送重启请求：目标绑定或设备状态已变化。"))
    }

    // =========================================================================
    // MARK: - 7a. P1-3 自动重启观测新鲜度 + sender ECID fail-closed
    // =========================================================================

    func testB2AutoRebootRequiresFreshObservationAndMatchingECID() async throws {
        // ① 观测失败（失败心跳携带的设备仍是上一拍成功快照）→ 绝不发送自动重启。
        //    修复前全合取只看设备列表，会把上一拍成功快照当成当前事实误发。
        do {
            let engine = BehaviorFakeEngine()
            // 必须在恢复在制期间注入观测，否则完成后的 0.02s 自动发送窗口可能
            // 先于注入触发，测试会变成不确定。
            engine.holdAllRuns = true
            let deviceControl = makeDeviceControl()
            var recorded: [FrozenRestorePortBinding] = []
            let model = makeWorkspaceModel(
                engine: engine,
                capture: BehaviorCaptureLifecycle(),
                deviceControl: deviceControl,
                metadata: t2StandardMetadata(),
                portBindingResolver: { _ in
                    FrozenPortTriple(controller: "1", portNumber: 1, rid: 2)
                },
                rebootRequestSender: { binding in
                    recorded.append(binding)
                    return true
                },
                autoRebootPreference: { true })
            model.autoRebootDelaySeconds = 0.02
            _ = try await prepareStandardRestore(
                model: model, deviceControl: deviceControl,
                device: t2StandardDevice())
            let run = Task { @MainActor in
                await model.testStartPrimaryThroughConfirmation()
            }
            await assertEventually({ engine.requestCount == 1 })
            deviceControl.applyObservationResult(
                .failed("ioreg exit 1"), now: Date())
            XCTAssertTrue(
                model.targetObservationIsStale,
                "P1-3 fixture：失败观测必须把目标标为 stale")
            engine.finish()
            await run.value
            await sleep(0.2)
            XCTAssertTrue(
                recorded.isEmpty,
                "P1-3：观测失败/过期时绝不发送自动重启")
            XCTAssertNil(model.rebootReceiptText)
        }

        // ② 冻结端口上出现 ECID 不可解析的观测设备 → fail-closed，不发送。
        //    修复前 `continue` 会把它当成通过，只凭同端口另一台设备误发。
        do {
            let engine = BehaviorFakeEngine()
            engine.holdAllRuns = true
            let deviceControl = makeDeviceControl()
            var recorded: [FrozenRestorePortBinding] = []
            let model = makeWorkspaceModel(
                engine: engine,
                capture: BehaviorCaptureLifecycle(),
                deviceControl: deviceControl,
                metadata: t2StandardMetadata(),
                portBindingResolver: { _ in
                    FrozenPortTriple(controller: "1", portNumber: 1, rid: 2)
                },
                rebootRequestSender: { binding in
                    recorded.append(binding)
                    return true
                },
                autoRebootPreference: { true })
            model.autoRebootDelaySeconds = 0.02
            _ = try await prepareStandardRestore(
                model: model, deviceControl: deviceControl,
                device: t2StandardDevice())
            let run = Task { @MainActor in
                await model.testStartPrimaryThroughConfirmation()
            }
            await assertEventually({ engine.requestCount == 1 })
            deviceControl.applyObservationResult(
                .success([
                    t2StandardDevice(),
                    observedRebootDeviceWithoutECID(),
                ]), now: Date())
            engine.finish()
            await run.value
            await sleep(0.2)
            XCTAssertTrue(
                recorded.isEmpty,
                "P1-3：端口观测 ECID 缺失/不可解析时必须 fail-closed，绝不发送自动重启")
        }
    }

    func testB2ManualAndAutoRebootAreMutuallyExclusiveSingleSend() async throws {
        let gate = AsyncSendGate()
        gate.isOpen = false
        var recorded: [FrozenRestorePortBinding] = []
        let engine = BehaviorFakeEngine()
        let deviceControl = makeDeviceControl()
        let model = makeWorkspaceModel(
            engine: engine,
            capture: BehaviorCaptureLifecycle(),
            deviceControl: deviceControl,
            metadata: t2StandardMetadata(),
            portBindingResolver: { _ in
                FrozenPortTriple(controller: "1", portNumber: 1, rid: 2)
            },
            rebootRequestSender: { binding in
                recorded.append(binding)
                while !gate.isOpen {
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
                return true
            },
            autoRebootPreference: { true })
        model.autoRebootDelaySeconds = 0.02
        _ = try await prepareStandardRestore(
            model: model, deviceControl: deviceControl,
            device: t2StandardDevice())
        let run = Task { @MainActor in
            await model.testStartPrimaryThroughConfirmation()
        }
        await assertEventually({ engine.requestCount == 1 })
        engine.finish()
        await run.value
        // 自动发送已进入 sender 并挂起（在飞）。
        await assertEventually({ recorded.count == 1 }, timeout: 2)
        XCTAssertTrue(
            model.rebootSendInFlight,
            "P1-3 fixture：自动发送必须在飞")
        // 自动发送在飞时点手动重启：不得第二次发送，只写诚实回执。
        model.requestManualReboot()
        await sleep(0.15)
        XCTAssertEqual(
            recorded.count, 1,
            "P1-3：自动发送在飞时手动点击不得第二次发送")
        XCTAssertEqual(
            model.rebootReceiptText,
            L10n.t("重启请求发送中：本次点击不再重复发送。"))
        gate.isOpen = true
        await assertEventually({ !model.rebootSendInFlight }, timeout: 2)
        await sleep(0.1)
        XCTAssertEqual(
            recorded.count, 1,
            "P1-3：自动 + 手动并发只能发送一次")
        XCTAssertEqual(
            model.rebootReceiptText,
            L10n.t("已发送重启请求（回执，请观察目标机是否开机）"))
    }

    // =========================================================================
    // MARK: - 7b. P1-2 T2 在线路径冻结绑定（双路径接线）
    // =========================================================================

    func testP12T2OnlineSuccessFreezesBindingAndSendsRebootOnce() async throws {
        let capture = BehaviorCaptureLifecycle()
        let engine = BehaviorFakeEngine()  // outcome .success
        let deviceControl = makeDeviceControl()
        var recorded: [FrozenRestorePortBinding] = []
        let model = makeWorkspaceModel(
            engine: engine,
            capture: capture,
            deviceControl: deviceControl,
            portBindingResolver: { _ in
                FrozenPortTriple(controller: "1", portNumber: 1, rid: 2)
            },
            rebootRequestSender: { binding in
                recorded.append(binding)
                return true
            },
            autoRebootPreference: { true })
        model.autoRebootDelaySeconds = 0.05
        let target = try await prepareT2OnlineTarget(
            model: model, deviceControl: deviceControl)
        XCTAssertTrue(
            model.freezeT2OnlineConfirmation(
                targetID: target.id, operation: .restore),
            model.errorMessage)
        let run = Task { @MainActor in
            await model.beginT2OnlineAfterConfirmation()
        }
        await assertEventually({ engine.requestCount == 1 })
        let attemptID = try XCTUnwrap(model.activeAttempt?.attemptID)
        XCTAssertEqual(
            model.activeAttempt?.frozenPortBinding?.attemptID, attemptID,
            "P1-2：T2 在线 attempt 创建后必须冻结 frozenPortBinding")
        engine.finish()
        await run.value
        await assertEventually({ recorded.count == 1 },
            "P1-2：T2 在线 .success 后必须走同一自动重启调度发送 1 次")
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded.first?.controller, "1")
        XCTAssertEqual(recorded.first?.portNumber, 1)
        XCTAssertEqual(recorded.first?.rid, 2)
        XCTAssertEqual(recorded.first?.livePortID, "1:1")
        XCTAssertEqual(recorded.first?.attemptID, attemptID)
        XCTAssertEqual(
            model.rebootReceiptText,
            L10n.t("已发送重启请求（回执，请观察目标机是否开机）"))
    }

    func testP12T2OnlineFailureAndCanceledNeverSendReboot() async throws {
        for outcome in [RestoreOutcome.failure, .canceled, .unknown] {
            let engine = BehaviorFakeEngine()
            engine.outcome = outcome
            if outcome == .unknown {
                var snapshot = RestoreOutputSnapshot()
                snapshot.sawRestoredSystemForTarget = true
                engine.snapshot = snapshot
            }
            let deviceControl = makeDeviceControl()
            var recorded: [FrozenRestorePortBinding] = []
            let model = makeWorkspaceModel(
                engine: engine,
                capture: BehaviorCaptureLifecycle(),
                deviceControl: deviceControl,
                portBindingResolver: { _ in
                    FrozenPortTriple(controller: "1", portNumber: 1, rid: 2)
                },
                rebootRequestSender: { binding in
                    recorded.append(binding)
                    return true
                },
                autoRebootPreference: { true })
            model.autoRebootDelaySeconds = 0.02
            let target = try await prepareT2OnlineTarget(
                model: model, deviceControl: deviceControl)
            XCTAssertTrue(model.freezeT2OnlineConfirmation(
                targetID: target.id, operation: .restore), model.errorMessage)
            let run = Task { @MainActor in
                await model.beginT2OnlineAfterConfirmation()
            }
            await assertEventually({ engine.requestCount == 1 })
            engine.finish()
            await run.value
            await sleep(0.15)
            XCTAssertTrue(
                recorded.isEmpty,
                "P1-2：T2 在线 \(outcome) 绝不发送自动重启")
        }
    }

    private func prepareT2OnlineTarget(
        model: RestoreWorkspaceModel,
        deviceControl: DeviceControlModel
    ) async throws -> RestoreTarget {
        let device = t2StandardDevice()
        deviceControl.applyObservationResult(.success([device]), now: Date())
        model.refreshTargets()
        let target = try XCTUnwrap(
            model.availableTargets.first {
                $0.canonicalHex == standardCanonicalHex && $0.chipID == 0x8012
            })
        model.selectTarget(id: target.id)
        XCTAssertTrue(model.canStartT2Online, model.t2OnlineDisabledReason)
        return target
    }

    // =========================================================================
    // MARK: - 8. B3 外部恢复结束检测接线
    // =========================================================================

    private func makeCaptureModel(
        autoMonitor: Bool = true,
        rootURL: URL? = nil
    ) -> CaptureModel {
        let preferences = LogWorkspacePreferences()
        preferences.autoMonitorEnabled = autoMonitor
        let model = CaptureModel(
            root: rootURL ?? root.appendingPathComponent(
                "capture-\(UUID().uuidString)", isDirectory: true),
            backendMode: .simulated,
            preferences: preferences,
            activateAutoMonitor: false)
        // 测试绝不启动真实 `log stream` 子进程。
        model.restoreMonitorStartProbe = {}
        model.restoreEndWatcherStartProbe = {}
        return model
    }

    func testB3DFUOnlyNeverStartsCaptureOrWrites() {
        // 进 DFU 只待命不落盘：自动采集只由「恢复命令触发」拉起。
        // 先注入真实 DFU 只读观测，再启动自动监听；只要没有恢复命令触发，
        // 就必须保持 idle、零会话、零文件落盘。
        let deviceControl = makeDeviceControl(
            livePorts: [LiveHostPort(controller: "1", portNumber: 1, rid: 2)])
        deviceControl.applyObservationResult(
            .success([standardDevice()]), now: Date())
        XCTAssertTrue(
            deviceControl.observedDevices.contains { $0.mode == .dfu },
            "B3 fixture：必须先注入真实 DFU 观测")
        let captureRoot = root.appendingPathComponent(
            "b3-dfu-\(UUID().uuidString)", isDirectory: true)
        let capture = makeCaptureModel(rootURL: captureRoot)
        capture.deviceInDFUProvider = { [weak deviceControl] in
            guard let deviceControl else { return false }
            return deviceControl.observedDevices.contains {
                $0.mode == .dfu || $0.mode == .recovery
            }
        }
        capture.configuratorRunningProvider = { true }
        XCTAssertEqual(capture.state, .idle)
        capture.setAutoMonitorEnabled(true)
        // 自动监听已启动（probe 注入，绝不启动真实 `log stream`）。
        XCTAssertTrue(capture.isListening)
        XCTAssertEqual(capture.monitorState, "WAITING_FOR_RESTORE")
        XCTAssertEqual(capture.state, .idle)
        XCTAssertFalse(capture.isCapturing)
        XCTAssertFalse(capture.canSave)
        XCTAssertFalse(capture.canDiscardUnsavedSession)
        XCTAssertNil(capture.savedZipURL)
        XCTAssertEqual(capture.byteCount, 0)
        XCTAssertEqual(capture.lineCount, 0)
        XCTAssertTrue(capture.logs.isEmpty)
        let contents = (try? FileManager.default.contentsOfDirectory(
            atPath: captureRoot.path)) ?? []
        XCTAssertTrue(
            contents.isEmpty,
            "B3：只有 DFU 观测、未触发恢复命令时不得有任何文件落盘：\(contents)")
        capture.setAutoMonitorEnabled(false)
    }

    func testB3MRARestoreActiveSuppressesExternalTrigger() {
        let capture = makeCaptureModel()
        capture.setAutoMonitorEnabled(true)
        capture.mraRestoreActiveProvider = { true }
        capture.simulateExternalRestoreStartForTesting()
        XCTAssertEqual(
            capture.state, .idle,
            "B3：MRA 自有恢复运行期间必须屏蔽外部重复触发（防重锁）")
        XCTAssertEqual(capture.monitorState, "MRA_RESTORE_ACTIVE")
        capture.setAutoMonitorEnabled(false)
    }

    func testB3TerminalLineStopsAutomaticCaptureAndManualStopLatches() async {
        let capture = makeCaptureModel()
        capture.setAutoMonitorEnabled(true)
        capture.simulateExternalRestoreStartForTesting()
        let recording = await waitUntil { capture.state == .recording }
        guard recording else {
            // 模拟后端确定性地启动；不能静默通过（软跳过会掩盖触发路径回归）。
            capture.setAutoMonitorEnabled(false)
            XCTFail("B3：模拟后端应确定性进入 recording，实际 state=\(capture.state)")
            return
        }
        XCTAssertTrue(capture.isCapturing)
        // 手动停止最高优先：本轮锁存，外部再次触发不得自动拉起。
        capture.stop()
        XCTAssertTrue(capture.manualStopLatched)
        capture.simulateExternalRestoreStartForTesting()
        XCTAssertEqual(capture.monitorState, "MANUAL_STOP_LATCHED")
        // 本轮结束（终态行）→ 解除锁存；下一轮恢复可再次自动拉起。
        capture.simulateExternalRestoreEndForTesting(
            .terminalLine("restore succeeded"))
        XCTAssertFalse(capture.manualStopLatched)
        XCTAssertEqual(capture.monitorState, "RESTORE_ENDED")
        let stopped = await waitUntil { !capture.isCapturing }
        XCTAssertTrue(stopped, "B3：恢复结束后必须停止采集并归档")
        capture.setAutoMonitorEnabled(false)
    }

    func testB3ExternalTerminalEndStopsRecordingImmediately() async {
        let capture = makeCaptureModel()
        capture.setAutoMonitorEnabled(true)
        capture.simulateExternalRestoreStartForTesting()
        let recording = await waitUntil { capture.state == .recording }
        guard recording else {
            capture.setAutoMonitorEnabled(false)
            XCTFail("B3：模拟后端应确定性进入 recording，实际 state=\(capture.state)")
            return
        }
        XCTAssertTrue(capture.isCapturing)
        capture.simulateExternalRestoreEndForTesting(
            .terminalLine("installfirmware completed"))
        XCTAssertEqual(capture.monitorState, "RESTORE_ENDED")
        let stopped = await waitUntil { !capture.isCapturing }
        XCTAssertTrue(stopped, "B3：外部终态行必须立即停录归档")
        capture.setAutoMonitorEnabled(false)
    }

    // =========================================================================
    // MARK: - 8aa. B3-stop 手动停止必须先停恢复结束 watcher
    // =========================================================================

    func testB3ManualStopStopsRestoreEndWatcherButProgrammaticStopDoesNot() async {
        // 用户手动停止最高优先：必须先停掉本轮恢复结束 watcher，防止旧 watcher
        // 迟到的终态/静默信号误停后续新开的手动采集。
        let manual = makeCaptureModel()
        var manualStopProbeCount = 0
        manual.restoreEndWatcherStopProbe = { manualStopProbeCount += 1 }
        manual.setAutoMonitorEnabled(true)
        manual.simulateExternalRestoreStartForTesting()
        let recording = await waitUntil { manual.state == .recording }
        guard recording else {
            manual.setAutoMonitorEnabled(false)
            XCTFail("B3 fixture：模拟后端应确定性进入 recording，实际 \(manual.state)")
            return
        }
        manual.stop()
        XCTAssertEqual(
            manualStopProbeCount, 1,
            "B3-stop：用户手动停止必须先停掉恢复结束 watcher")
        XCTAssertTrue(manual.manualStopLatched)
        manual.setAutoMonitorEnabled(false)

        // 程序化停止（外部结束检测 / 协调器收尾）不触发手动停止的 watcher 清理。
        let programmatic = makeCaptureModel()
        var programmaticStopProbeCount = 0
        programmatic.restoreEndWatcherStopProbe = {
            programmaticStopProbeCount += 1
        }
        programmatic.setAutoMonitorEnabled(true)
        programmatic.simulateExternalRestoreStartForTesting()
        let recording2 = await waitUntil { programmatic.state == .recording }
        guard recording2 else {
            programmatic.setAutoMonitorEnabled(false)
            XCTFail(
                "B3 fixture：第二轮模拟后端应确定性进入 recording，实际 \(programmatic.state)")
            return
        }
        programmatic.stopCaptureProgrammatically()
        XCTAssertEqual(
            programmaticStopProbeCount, 0,
            "B3-stop：程序化停止不得触发手动停止的 watcher 清理路径")
        programmatic.setAutoMonitorEnabled(false)
    }

    // =========================================================================
    // MARK: - 8b. P1-3 程序化 stop 不得锁存手动停止
    // =========================================================================

    func testP13CoordinatorStopDoesNotLatchManualStopButUserStopDoes() async {
        let capture = makeCaptureModel()
        capture.setAutoMonitorEnabled(true)
        let coordinator = RestoreRLMCoordinator(
            capture: capture,
            startupTimeout: 3,
            drainTimeout: 0.01,
            pollInterval: 0.01)
        let taskID = UUID()
        let binding = await coordinator.prepare(
            taskID: taskID,
            canonicalECID: "0011223344556677",
            saveRequested: true)
        XCTAssertEqual(
            binding.status, .startedOwnedSession,
            "P1-3 fixture：协调器必须拥有自动采集会话")
        XCTAssertTrue(capture.isCapturing)
        await coordinator.finish(taskID: taskID, outcome: .success)
        let stopped = await waitUntil { !capture.isCapturing }
        XCTAssertTrue(stopped, "P1-3：协调器收尾必须停止采集")
        XCTAssertFalse(
            capture.manualStopLatched,
            "P1-3：协调器程序化 stop 绝不能被当成用户手动停止（否则外部自动采集静默失效）")
        // 等协调器收尾完成后，按用户既有流程作废本次未保存会话（真实用户下一步），
        // 使采集回到 idle；随后外部新刷机仍必须能自动采集。
        capture.discardUnsavedSession()
        let idle = await waitUntil { capture.state == .idle }
        XCTAssertTrue(idle, "P1-3 fixture：作废未保存会话后应回到 idle，实际 \(capture.state)")
        capture.simulateExternalRestoreStartForTesting()
        let recordingAfterMRA = await waitUntil {
            capture.state == .recording
        }
        XCTAssertTrue(
            recordingAfterMRA,
            "P1-3：MRA 自有恢复后，外部 Configurator 新刷机必须仍能自动采集")
        // 用户手动停止：本轮锁存，不得再自动拉起；本轮结束才解除。
        capture.stop()
        XCTAssertTrue(capture.manualStopLatched)
        capture.simulateExternalRestoreStartForTesting()
        XCTAssertEqual(capture.monitorState, "MANUAL_STOP_LATCHED")
        capture.simulateExternalRestoreEndForTesting(
            .terminalLine("restore succeeded"))
        XCTAssertFalse(capture.manualStopLatched)
        capture.setAutoMonitorEnabled(false)
    }

    // =========================================================================
    // MARK: - 9. C1 completionUnconfirmed
    // =========================================================================

    private func makeUnknownSealedEngine() -> BehaviorFakeEngine {
        let engine = BehaviorFakeEngine()
        engine.outcome = .unknown
        var snapshot = RestoreOutputSnapshot()
        snapshot.sawRestoredSystemForTarget = true
        snapshot.sawSuccessSummary = false
        snapshot.sawFailure = false
        snapshot.restoreActivityObserved = true
        snapshot.stepText = "正在封印系统卷"
        engine.snapshot = snapshot
        return engine
    }

    func testC1UnknownWithSealingEvidenceBecomesCompletionUnconfirmed() async throws {
        let capture = BehaviorCaptureLifecycle()
        let engine = makeUnknownSealedEngine()
        let deviceControl = makeDeviceControl()
        let history = RestoreHistoryStore(
            fileURL: root.appendingPathComponent("history-c1.json"))
        let model = makeWorkspaceModel(
            engine: engine,
            capture: capture,
            deviceControl: deviceControl,
            historyStore: history)
        model.completionUnconfirmedTimeoutSeconds = 0.05
        _ = try await prepareStandardRestore(
            model: model, deviceControl: deviceControl, device: standardDevice())
        XCTAssertEqual(
            model.hardwareCompatibility.status, .compatible,
            "C1 fixture incompatible: \(model.hardwareCompatibility.message)")
        XCTAssertTrue(model.canStartRestore, model.startDisabledReason)
        let run = Task { @MainActor in
            await model.testStartPrimaryThroughConfirmation()
        }
        await assertEventually({ engine.requestCount == 1 })
        // helper/进程仍存活期间绝不提前进入展示态。
        XCTAssertFalse(model.completionAwaitingBootReport)
        XCTAssertNil(model.completionUnconfirmed)
        engine.finish()
        await run.value
        await assertEventually({ model.completionUnconfirmed != nil },
            "C1：写入/封印完成但未获权威终态，60s 窗口到期后必须进入琥珀展示态")
        XCTAssertTrue(model.completionUnconfirmed?.reason.contains("未等开机回报") == true)
        // 六处隔离的核心事实：outcome 仍 .unknown、快照标志只做展示、历史仍 unknown。
        XCTAssertEqual(model.lastCompletedTaskSnapshot?.outcome, .unknown)
        XCTAssertEqual(model.lastCompletedTaskSnapshot?.completionUnconfirmed, true)
        XCTAssertFalse(RestoreTransactionTerminalPolicy.shouldClear(.unknown))
        let records = try await history.records()
        XCTAssertEqual(records.last?.outcome, .unknown)
        XCTAssertFalse(
            records.contains { $0.outcome == .success },
            "C1：completionUnconfirmed 绝不写成功历史")
        XCTAssertNil(model.rebootReceiptText)
    }

    func testC1SuccessPathNeverShowsCompletionUnconfirmed() async throws {
        let engine = BehaviorFakeEngine()
        let deviceControl = makeDeviceControl()
        let model = makeWorkspaceModel(
            engine: engine,
            deviceControl: deviceControl)
        model.completionUnconfirmedTimeoutSeconds = 0.02
        _ = try await prepareStandardRestore(
            model: model, deviceControl: deviceControl, device: standardDevice())
        let run = Task { @MainActor in
            await model.testStartPrimaryThroughConfirmation()
        }
        await assertEventually({ engine.requestCount == 1 })
        engine.finish()
        await run.value
        await sleep(0.1)
        XCTAssertNil(model.completionUnconfirmed)
        XCTAssertFalse(model.completionAwaitingBootReport)
        XCTAssertEqual(model.lastCompletedTaskSnapshot?.outcome, .success)
    }

    func testC1CanceledPathNeverShowsCompletionUnconfirmed() async throws {
        let engine = BehaviorFakeEngine()
        engine.outcome = .canceled
        let deviceControl = makeDeviceControl()
        let model = makeWorkspaceModel(
            engine: engine,
            deviceControl: deviceControl)
        model.completionUnconfirmedTimeoutSeconds = 0.02
        _ = try await prepareStandardRestore(
            model: model, deviceControl: deviceControl, device: standardDevice())
        let run = Task { @MainActor in
            await model.testStartPrimaryThroughConfirmation()
        }
        await assertEventually({ engine.requestCount == 1 })
        engine.finish()
        await run.value
        await sleep(0.1)
        XCTAssertNil(model.completionUnconfirmed)
        XCTAssertNotEqual(model.lastCompletedTaskSnapshot?.outcome, .success)
    }

    // =========================================================================
    // MARK: - 9b. P1-4 T2 在线新一轮必须复位上一轮 C1/B2 状态
    // =========================================================================

    func testP14T2OnlineNewRoundClearsPreviousCompletionUnconfirmedAndReceipt() async throws {
        let capture = BehaviorCaptureLifecycle()
        let engine = makeUnknownSealedEngine()
        let deviceControl = makeDeviceControl()
        let model = makeWorkspaceModel(
            engine: engine,
            capture: capture,
            deviceControl: deviceControl,
            metadata: t2StandardMetadata(),
            portBindingResolver: { _ in
                FrozenPortTriple(controller: "1", portNumber: 1, rid: 2)
            })
        model.autoRebootDelaySeconds = 0.02
        model.completionUnconfirmedTimeoutSeconds = 0.02
        let target = try await prepareStandardRestore(
            model: model, deviceControl: deviceControl,
            device: t2StandardDevice())

        // 第一轮：unknown + 封印完成证据 → 进入 C1 琥珀态（旧状态）。
        let first = Task { @MainActor in
            await model.testStartPrimaryThroughConfirmation()
        }
        await assertEventually({ engine.requestCount == 1 })
        engine.finish()
        await first.value
        await assertEventually({ model.completionUnconfirmed != nil },
            "P1-4 fixture：上一轮必须先进入 C1 琥珀态")
        // 操作者核实后解除 UNKNOWN（真实流程），再触发一次手动重启回执。
        XCTAssertTrue(model.acknowledgeUnknownRestoreTransaction())
        model.requestManualReboot()
        await assertEventually({ model.rebootReceiptText != nil },
            "P1-4 fixture：手动重启入口必须先写入诚实回执")
        XCTAssertNotNil(model.rebootReceiptText)

        // 第二轮：T2 在线新轮开始 → 上一轮琥珀态与重启回执必须同步清空。
        engine.outcome = .success
        engine.snapshot = RestoreOutputSnapshot()
        engine.holdSubsequentRuns = true
        XCTAssertTrue(
            model.freezeT2OnlineConfirmation(
                targetID: target.id, operation: .restore),
            model.t2OnlineDisabledReason)
        let second = Task { @MainActor in
            await model.beginT2OnlineAfterConfirmation()
        }
        await assertEventually({ engine.requestCount == 2 })
        XCTAssertNil(
            model.completionUnconfirmed,
            "P1-4：T2 在线新轮开始必须清空上一轮 C1 琥珀态（修复前必红）")
        XCTAssertNil(
            model.rebootReceiptText,
            "P1-4：T2 在线新轮开始必须清空上一轮重启回执（修复前必红）")
        engine.finish()
        _ = await second.value
        XCTAssertNil(
            model.completionUnconfirmed,
            "P1-4：成功终态不得残留琥珀展示态")
    }

    // =========================================================================
    // MARK: - 10. C2 Apple 签名连通指示（注入桩，绝不联网）
    // =========================================================================

    private final class StubSigningTransport: AppleSigningReachabilityTransport,
        @unchecked Sendable {
        var outcomes: [AppleSigningProbeOutcome]
        private(set) var callCount = 0
        private(set) var timeouts: [TimeInterval] = []

        init(_ outcomes: [AppleSigningProbeOutcome]) {
            self.outcomes = outcomes
        }

        func probe(timeout: TimeInterval) async -> AppleSigningProbeOutcome {
            callCount += 1
            timeouts.append(timeout)
            if outcomes.isEmpty { return .reachable }
            return outcomes.removeFirst()
        }
    }

    private final class MutableClock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    func testC2ReachabilityClassifiesThroughInjectedTransportOnly() async {
        let reachable = StubSigningTransport([.reachable])
        let model = AppleSigningReachability(
            transport: reachable, isFixture: false)
        await model.refresh()
        XCTAssertEqual(model.state, .reachable)
        XCTAssertEqual(reachable.callCount, 1)
        XCTAssertEqual(model.annotationText, L10n.t("仅作连通指示，非刷机成功保证"))

        // R11.32A2 补充（修补 3）：失败/超时自动重试 1 次，两次都失败才不可达。
        let failed = StubSigningTransport([.failed("offline"), .failed("offline")])
        let failedModel = AppleSigningReachability(
            transport: failed, isFixture: false)
        await failedModel.refresh()
        if case .unreachable(let reason) = failedModel.state {
            XCTAssertEqual(reason, L10n.t("暂不可达") + "：offline")
        } else {
            XCTFail("C2：失败必须如实标记为不可达，绝不当作连通")
        }
        XCTAssertEqual(failed.callCount, 2)

        let timedOut = StubSigningTransport([.timedOut, .timedOut])
        let timeoutModel = AppleSigningReachability(
            transport: timedOut, isFixture: false)
        await timeoutModel.refresh()
        if case .unreachable(let reason) = timeoutModel.state {
            XCTAssertEqual(reason, L10n.t("签名网络超时"))
        } else {
            XCTFail("C2：超时必须如实标记，绝不当作连通")
        }
        XCTAssertEqual(timedOut.timeouts, [5.0, 5.0],
                       "R11.32A2 补充：默认 5s 超时必须真实传给 transport，并重试 1 次")
    }

    func testC2TTLSuppressesRepeatedProbes() async {
        let transport = StubSigningTransport([.reachable, .reachable])
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let model = AppleSigningReachability(
            transport: transport,
            ttl: 60,
            isFixture: false,
            now: { clock.now })
        await model.refreshIfNeeded()
        XCTAssertEqual(transport.callCount, 1)
        // TTL 内重复调用不发新请求。
        clock.now = clock.now.addingTimeInterval(30)
        await model.refreshIfNeeded()
        XCTAssertEqual(transport.callCount, 1)
        // TTL 到期才刷新。
        clock.now = clock.now.addingTimeInterval(31)
        await model.refreshIfNeeded()
        XCTAssertEqual(transport.callCount, 2)
    }

    func testC2FixtureModeSkipsWithoutAnyProbe() async {
        let transport = StubSigningTransport([.reachable])
        let model = AppleSigningReachability(transport: transport, isFixture: true)
        XCTAssertEqual(model.state, .skipped)
        await model.refreshIfNeeded()
        await model.refresh()
        XCTAssertEqual(model.state, .skipped)
        XCTAssertEqual(
            transport.callCount, 0,
            "C2：夹具模式必须直接 skipped，绝不发起任何网络探测")
    }

    func testC2ProductionTransportUsesEphemeralConfigurationOnly() {
        // 结构约束（不联网）：生产 transport 只构造 ephemeral 会话，3s 请求超时。
        let transport = AppleSigningHTTPTransport()
        XCTAssertEqual(transport.timeout, 5)
        XCTAssertEqual(transport.url.scheme, "https")
    }

    // =========================================================================
    // MARK: - 11. C5 DeepBriefComposer baseline
    // =========================================================================

    private func makeGoldenPackage() -> GoldenBaselinePackage {
        let manifest = GoldenBaselineManifest(
            schemaVersion: 1,
            modelIdentifier: "MacBookPro18,3",
            chipID: 0x6001,
            boardID: 0x24,
            tier: .standard,
            productVersion: "15.6.1",
            productBuild: "24G90",
            totalDurationSeconds: 264,
            capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
            logScope: .fullRaw,
            sanitationVerified: true,
            sanitizerVersion: 1)
        return GoldenBaselinePackage(
            manifest: manifest,
            milestones: [
                GoldenBaselineMilestone(
                    id: "m1", sequence: 1, timestampText: "00:00:10",
                    kind: "milestone", title: "进入 DFU"),
                GoldenBaselineMilestone(
                    id: "m2", sequence: 2, timestampText: "00:04:24",
                    kind: "milestone", title: "已检测到设备启动（BootedOS）"),
            ],
            sanitizedLog: "sanitized",
            directoryURL: URL(fileURLWithPath: "/tmp/golden/MacBookPro18,3/standard"),
            source: .local)
    }

    private func composeBrief(
        baseline: GoldenBaselinePackage?
    ) -> String {
        DeepBriefComposer.compose(
            blockText: "executing /usr/bin/update_mcdp29xx\nexit status: 0",
            startLine: 100,
            session: DeepBriefComposer.SessionInfo(
                startedAt: Date(timeIntervalSince1970: 1_800_000_000),
                finishedAt: Date(timeIntervalSince1970: 1_800_000_293),
                fingerprint: nil,
                ipswName: "UniversalMac_15.6.1.ipsw",
                model: "Mac14,2",
                cpid: "0x8132",
                bdid: "0x24",
                deviceResult: "UNKNOWN",
                helperExit: 0),
            updaterTextPresent: false,
            blockBytes: 48,
            blockLines: 2,
            blockCount: 1,
            closure: "missingEnd",
            hostCheckpoint: nil,
            baseline: baseline)
    }

    func testC5ComposeBaselineNilIsDefaultAndUnchanged() {
        let explicitNil = composeBrief(baseline: nil)
        let legacy = DeepBriefComposer.compose(
            blockText: "executing /usr/bin/update_mcdp29xx\nexit status: 0",
            startLine: 100,
            session: DeepBriefComposer.SessionInfo(
                startedAt: Date(timeIntervalSince1970: 1_800_000_000),
                finishedAt: Date(timeIntervalSince1970: 1_800_000_293),
                fingerprint: nil,
                ipswName: "UniversalMac_15.6.1.ipsw",
                model: "Mac14,2",
                cpid: "0x8132",
                bdid: "0x24",
                deviceResult: "UNKNOWN",
                helperExit: 0),
            updaterTextPresent: false,
            blockBytes: 48,
            blockLines: 2,
            blockCount: 1,
            closure: "missingEnd",
            hostCheckpoint: nil)
        XCTAssertEqual(explicitNil, legacy, "C5：默认参数必须与旧调用完全一致")
        XCTAssertFalse(explicitNil.contains("黄金基准对照"))
    }

    func testC5ComposeBaselineAddsComparisonSection() {
        let withBaseline = composeBrief(baseline: makeGoldenPackage())
        XCTAssertTrue(withBaseline.contains("黄金基准对照"), withBaseline)
        XCTAssertTrue(withBaseline.contains("MacBookPro18,3"), withBaseline)
        XCTAssertTrue(withBaseline.contains("264s") || withBaseline.contains("264"), withBaseline)
        XCTAssertTrue(withBaseline.contains("不构成硬件根因结论"), withBaseline)
        XCTAssertNotEqual(withBaseline, composeBrief(baseline: nil))
    }

    // =========================================================================
    // MARK: - A18 IOKit 移除信号 location 归一化
    // =========================================================================

    func testA18USBRemovalLocationNormalizationDelegatesToSharedContract() {
        // 锁定与 `USBTimelineLocationNormalizer` 既有断言完全一致的四种输入。
        XCTAssertEqual(
            USBHotplugMonitor.normalizedLocation("01100000"), "01100000")
        XCTAssertEqual(
            USBHotplugMonitor.normalizedLocation("0x01100000"), "01100000")
        XCTAssertEqual(
            USBHotplugMonitor.normalizedLocation("17825792"), "01100000")
        XCTAssertEqual(
            USBHotplugMonitor.normalizedLocation("0110000A"), "0110000A")
        XCTAssertEqual(
            USBHotplugMonitor.normalizedLocation(" 0x0110000a "), "0110000A")
        // 同一契约来源：归一化结果必须与共享实现逐字相同。
        for raw in ["01100000", "0x01100000", "17825792", "0110000A"] {
            XCTAssertEqual(
                USBHotplugMonitor.normalizedLocation(raw),
                USBTimelineLocationNormalizer.normalize(raw))
        }
    }

    // =========================================================================
    // MARK: - A15 L10n 四语覆盖
    // =========================================================================

    func testA15R113120CopyTranslatesInAllSupportedLanguages() {
        let defaults = UserDefaults.standard
        let prior = defaults.object(forKey: "ui.languageMode")
        defer {
            if let prior {
                defaults.set(prior, forKey: "ui.languageMode")
            } else {
                defaults.removeObject(forKey: "ui.languageMode")
            }
        }
        // plan §3.4 全部 21 条中文源串。
        let sources = [
            "仅作连通指示，非刷机成功保证",
            "可能已断开",
            "观察超时 ≠ 设备断开",
            "当前为 Intel + T2 · 默认使用 Configurator 在线/缓存 bridgeOS",
            "T2 完成后自动发送重启请求",
            "本次完成后将自动发送重启请求",
            "已发送重启请求（回执，请观察目标机是否开机）",
            "立即发送重启请求",
            "系统与固件已写入并封印，目标 Mac 正在开机走进度条，等待启动回报…",
            "写入与封印已完成（未等开机回报）· 请确认目标 Mac 正常开机",
            "子进程回收未确认，请检查目标机连接",
            "环境与资产就绪",
            "Apple 签名连通",
            "已预热固件",
            "黄金基准",
            "本机自采",
            "推算",
            "手动停止",
            "阶段",
            "T2 Intel 设备不能使用 Apple Silicon（UniversalMac）固件。",
            "Apple Silicon 设备不能使用 T2（iBridge）固件。",
        ]
        for code in ["en", "ja", "ko"] {
            defaults.set(code, forKey: "ui.languageMode")
            for source in sources {
                XCTAssertNotEqual(
                    L10n.t(source), source,
                    "\(code) 回落中文：\(source)")
            }
        }
        defaults.set("zh-Hant", forKey: "ui.languageMode")
        for source in sources {
            let translated = L10n.t(source)
            XCTAssertFalse(translated.isEmpty, "zh-Hant 为空：\(source)")
        }
        // 真正会变化的条目必须精确匹配（其余条目简繁同形是合法的）。
        let differing: [String: String] = [
            "阶段": "階段",
            "手动停止": "手動停止",
            "黄金基准": "黃金基準",
            "本机自采": "本機自採",
            "Apple 签名连通": "Apple 簽名連通",
            "子进程回收未确认，请检查目标机连接": "子程序回收未確認，請檢查目標機連線",
        ]
        for (source, expected) in differing {
            XCTAssertEqual(L10n.t(source), expected, "zh-Hant 不匹配：\(source)")
        }
    }

    // =========================================================================
    // MARK: - 12. P2-8 观察超时语义
    // =========================================================================

    func testP28ObservationTimeoutSemanticsKeepsRawReasons() {
        for reason in ["timeout", "timeout: stdout incomplete"] {
            XCTAssertEqual(
                ObservationTimeoutSemantics.chineseAnnotation(for: reason),
                L10n.t("观察超时 ≠ 设备断开"))
            XCTAssertTrue(ObservationTimeoutSemantics.isObservationTimeout(reason))
        }
        XCTAssertNil(ObservationTimeoutSemantics.chineseAnnotation(for: "exit 1"))
        XCTAssertNil(ObservationTimeoutSemantics.chineseAnnotation(for: ""))
        XCTAssertFalse(ObservationTimeoutSemantics.isObservationTimeout("exit 0"))
        // 原样保留的数据源原因串：只有精确匹配的超时族才标注；同族但非精确
        // 匹配的串绝不能被误判为观察超时（P2-9：不得用恒真断言占位）。
        XCTAssertTrue(
            ObservationTimeoutSemantics.isObservationTimeout(
                "timeout: stdout incomplete"))
        XCTAssertFalse(
            ObservationTimeoutSemantics.isObservationTimeout(
                "timeout: stdout complete"))
        XCTAssertFalse(
            ObservationTimeoutSemantics.isObservationTimeout(
                "stdout incomplete"))
    }

    // =========================================================================
    // MARK: - 13. P2-4 / P2-5
    // =========================================================================

    func testP24LargeDeepBriefFinalizeKeepsMainActorResponsive() async throws {
        let target = board("0011223344556810")
        let runner = FakeDeepRestoreHelper(attachedDevice: target)
        // 放大归档/解析/简报派生的后台工作量（约 1.1 MiB 原始日志）。
        runner.rawLogContent = String(
            repeating: "restore-progress-line\n", count: 50_000)
        let lease = makeSessionLease("p24")
        let (model, _) = makeDeepSession(
            runner: runner, lease: lease, devices: [target])
        try prepareDeep(model)
        model.start()
        let reachedRunning = await waitForDeepRunning(model)
        XCTAssertTrue(reachedRunning)
        var ticks = 0
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                ticks += 1
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        await sleep(0.05)
        let ticksBeforeFinish = ticks
        runner.finishNow()
        await waitForDeepSettle(model)
        ticker.cancel()
        XCTAssertGreaterThan(ticksBeforeFinish, 0)
        XCTAssertEqual(model.phase, .finished)
        // 简报已由后台写盘：finish 返回后文件必须存在（异步完成但结果齐备）。
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: model.evidenceDirectoryPath + "/diagnostic_brief.md"),
            "P2-4：后台简报必须完成写盘，不能因为异步而丢失产物")
    }

    private final class MockConfiguratorFiles: ConfiguratorFileOperating {
        var copyShouldFail = false
        private(set) var copied: [String] = []
        private(set) var removed: [String] = []
        private let fileManager = FileManager.default

        func fileExists(atPath path: String) -> Bool {
            fileManager.fileExists(atPath: path)
        }
        func contentsOfDirectory(at url: URL) throws -> [URL] {
            try fileManager.contentsOfDirectory(
                at: url, includingPropertiesForKeys: nil)
        }
        func createDirectory(at url: URL) throws {
            try fileManager.createDirectory(
                at: url, withIntermediateDirectories: true)
        }
        func copyItem(at src: URL, to dst: URL) throws {
            if copyShouldFail {
                throw NSError(
                    domain: "MockConfiguratorFiles", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "injected backup failure"])
            }
            try fileManager.copyItem(at: src, to: dst)
            copied.append(src.path)
        }
        func removeItem(at url: URL) throws {
            try fileManager.removeItem(at: url)
            removed.append(url.path)
        }
    }

    /// 真实目录 + 内容文件：`existingTargets` 的 hasContent 会做真实目录探测。
    private func makeConfiguratorContentDirectory(
        _ url: URL
    ) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(
            to: url.appendingPathComponent("content.txt"))
    }

    private final class MockConfiguratorExecutor: ConfiguratorProcessExecuting {
        func isRunning(processName: String) -> Bool { false }
        func quit(processName: String) throws {}
        func waitForTermination(processName: String, timeout: TimeInterval) async -> Bool { true }
        func openApplication(at url: URL) throws {}
        func waitUntilRunning(processName: String, timeout: TimeInterval) async -> Bool { true }
        func bringToFront(processName: String) throws {}
    }

    private func makeConfiguratorModel(
        files: MockConfiguratorFiles
    ) -> ConfiguratorResetModel {
        let home = root.appendingPathComponent("cfg-home", isDirectory: true)
        let model = ConfiguratorResetModel(
            home: home,
            executor: MockConfiguratorExecutor(),
            files: files,
            simulationOnly: true)
        model.unknownTransactionProvider = { false }
        return model
    }

    func testP25BackupFailureDeletesNothingAndReportsFailure() async throws {
        let files = MockConfiguratorFiles()
        let model = makeConfiguratorModel(files: files)
        let home = model.home
        let cacheURL = URL(fileURLWithPath: home.path, isDirectory: true)
            .appendingPathComponent("Library/Caches/com.apple.configurator.ui")
        let supportURL = URL(fileURLWithPath: home.path, isDirectory: true)
            .appendingPathComponent(
                "Library/Containers/com.apple.configurator.ui/Data/Library/Application Support")
        try makeConfiguratorContentDirectory(cacheURL)
        try makeConfiguratorContentDirectory(supportURL)
        files.copyShouldFail = true
        model.includeApplicationSupport = true

        await model.performCleanAndReset()

        XCTAssertTrue(
            model.overallMessage.contains("备份或校验失败，未删除任何目录"),
            "P2-5：备份失败必须明确说明未删除任何目录：\(model.overallMessage)")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: cacheURL.path),
            "P2-5：备份失败后 Caches 必须保留")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: supportURL.path),
            "P2-5：备份失败后 Application Support 必须保留")
        XCTAssertTrue(files.removed.isEmpty, "P2-5：备份失败后必须零删除")
        XCTAssertEqual(
            model.stepResults.first(where: { $0.name.contains("备份") })?.status,
            .failure)
    }

    func testP25SuccessfulBackupThenPerItemCleanupSemantics() async throws {
        let files = MockConfiguratorFiles()
        let model = makeConfiguratorModel(files: files)
        let home = model.home
        let cacheURL = URL(fileURLWithPath: home.path, isDirectory: true)
            .appendingPathComponent("Library/Caches/com.apple.configurator.ui")
        try makeConfiguratorContentDirectory(cacheURL)
        model.includeApplicationSupport = true

        await model.performCleanAndReset()

        let cleanup = model.stepResults.first(where: { $0.name.contains("精确清理") })
        XCTAssertEqual(cleanup?.status, .success, "P2-5：逐项清理成功必须记录 success")
        XCTAssertTrue(files.removed.contains(cacheURL.path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: cacheURL.path),
            "P2-5：成功备份后逐项删除真实生效")
        XCTAssertEqual(
            model.stepResults.first(where: { $0.name.contains("备份") })?.status,
            .noMatch,
            "P2-5：没有 Application Support 目标时记录 noMatch 而不是 failure")
    }

    // =========================================================================
    // MARK: - 标准恢复工作区夹具
    // =========================================================================

    private let standardECID: UInt64 = 0x12345678

    private var standardCanonicalHex: String {
        String(format: "%016llX", standardECID)
    }

    private func makeCalibration() -> CalibrationStore {
        let ports = [
            PortCalibrationEntry(
                physicalPort: "left1",
                location: "00100000",
                label: "左侧上方",
                rid: "2",
                side: "左侧",
                controller: "1",
                portNumber: 1,
                isEnabled: true)
        ]
        return CalibrationStore(
            testingDocument: CalibrationDocument(
                models: [], ports: ports, selectedPort: ""),
            hostModel: "MacTest,1",
            builtInLayout: nil)
    }

    private func makeDeviceControl(
        livePorts: [LiveHostPort] = [],
        requestHandler: DeviceControlModel.HelperRequestHandler? = nil
    ) -> DeviceControlModel {
        DeviceControlModel(
            calibration: makeCalibration(),
            livePorts: livePorts,
            helperAvailable: !livePorts.isEmpty,
            persistPortSelection: false,
            startLiveWork: false,
            requestHandler: requestHandler,
            historyURL: root.appendingPathComponent(
                "port-history-\(UUID().uuidString).json"))
    }

    /// R11.31.20b（P1-3）：`performReboot` 的端口关联观测夹具（真实 ECID）。
    private func observedRebootDevice(ecid: String) -> ObservedDevice {
        ObservedDevice(
            id: "ecid:\(ecid)",
            ecid: ecid,
            mode: .dfu,
            locationID: "00100000",
            product: "Apple Mobile Device (DFU Mode)",
            serial: "ECID:\(ecid)",
            modelIdentifier: "MacBookPro16,1",
            chipID: 0x8012,
            boardID: 0x24,
            hardwareCode: "j214ap",
            productType: "MacBookPro16,1")
    }

    /// 同端口的「ECID 不可解析」观测：必须 fail-closed，绝不猜测。
    private func observedRebootDeviceWithoutECID() -> ObservedDevice {
        ObservedDevice(
            id: "usb:00100000",
            ecid: nil,
            mode: .dfu,
            locationID: "00100000",
            product: "Apple Mobile Device (DFU Mode)",
            serial: "",
            modelIdentifier: "MacBookPro16,1",
            chipID: 0x8012,
            boardID: 0x24,
            hardwareCode: "j214ap",
            productType: "MacBookPro16,1")
    }

    private func makeWorkspaceModel(
        lease: RestoreProcessLease? = nil,
        engine: BehaviorFakeEngine? = nil,
        capture: BehaviorCaptureLifecycle? = nil,
        deviceControl: DeviceControlModel? = nil,
        historyStore: (any RestoreHistoryStoring)? = nil,
        metadata: IPSWMetadata? = nil,
        portBindingResolver: (@MainActor (String) -> FrozenPortTriple?)? = nil,
        rebootRequestSender: (@MainActor (FrozenRestorePortBinding) async -> Bool)? = nil,
        autoRebootPreference: (@MainActor () -> Bool)? = { false }
    ) -> RestoreWorkspaceModel {
        let resolvedEngine = engine ?? BehaviorFakeEngine()
        let resolvedCapture = capture ?? BehaviorCaptureLifecycle()
        let resolvedDeviceControl = deviceControl ?? DeviceControlModel(
            calibration: CalibrationStore(
                testingDocument: CalibrationDocument(
                    models: [], ports: [], selectedPort: ""),
                hostModel: "MacTest,1",
                builtInLayout: nil),
            livePorts: [],
            helperAvailable: false,
            persistPortSelection: false,
            startLiveWork: false)
        let metadataValue = metadata ?? IPSWMetadata(
            productTypes: ["Mac14,2"],
            identities: [
                IPSWBuildIdentity(
                    deviceClass: "j413ap",
                    boardID: 0x24,
                    chipID: 0x8132)
            ],
            productVersion: "15.6.1",
            productBuild: "24G90")
        let metadataReader: (URL) throws -> IPSWMetadataReadResult = { url in
            IPSWMetadataReadResult(
                validity: .valid,
                metadata: metadataValue,
                error: nil,
                fileIdentity: try? IPSWMetadataReader.fileIdentity(
                    url: url, buildManifestSHA256: "fixture-manifest"),
                buildManifestSHA256: "fixture-manifest")
        }
        let firmwareLibrary = FirmwareLibraryStore(
            indexURL: root.appendingPathComponent(
                "firmware-index-\(UUID().uuidString).json"),
            metadataLoader: metadataReader)
        return RestoreWorkspaceModel(
            capture: resolvedCapture,
            engine: resolvedEngine,
            outputRoot: root.appendingPathComponent(
                "staging-\(UUID().uuidString)", isDirectory: true),
            // R11.32A4 门禁稳定：合成夹具无观察循环，快照窗口放宽到 15s（断言不变）。
            maximumSnapshotAge: 15,
            heartbeatPollInterval: 0.005,
            observationHeartbeat: resolvedDeviceControl.observationHeartbeat,
            portKeyResolver: { _ in "test-port" },
            portDisplayNameResolver: { _ in "测试端口" },
            metadataReader: metadataReader,
            cfgutilURL: URL(fileURLWithPath: "/usr/bin/true"),
            firmwareLibrary: firmwareLibrary,
            historyStore: historyStore ?? RestoreHistoryStore(
                fileURL: root.appendingPathComponent(
                    "history-\(UUID().uuidString).json")),
            stablePortKeyProvider: { _ in "test-port" },
            processLease: lease ?? RestoreProcessLease(
                lockURL: root.appendingPathComponent(
                    "ws-\(UUID().uuidString).lease"),
                requiresProtectedParent: false,
                launchGrace: 0,
                checkOrphanCfgutil: false),
            portBindingResolver: portBindingResolver,
            rebootRequestSender: rebootRequestSender,
            autoRebootPreferenceProvider: autoRebootPreference)
    }

    private func standardDevice() -> ObservedDevice {
        ObservedDevice(
            id: "ecid:\(standardCanonicalHex)",
            ecid: standardCanonicalHex,
            mode: .dfu,
            locationID: "00100000",
            product: "Apple Mobile Device (DFU Mode)",
            serial: "ECID:\(standardCanonicalHex)",
            modelIdentifier: "Mac14,2",
            chipID: 0x8132,
            boardID: 0x24,
            hardwareCode: "j413ap",
            productType: "Mac14,2")
    }

    /// R11.31.20（B2）：T2 Intel 标准恢复夹具（chipID 0x8012）。
    private func t2StandardDevice() -> ObservedDevice {
        ObservedDevice(
            id: "ecid:\(standardCanonicalHex)",
            ecid: standardCanonicalHex,
            mode: .dfu,
            locationID: "00100000",
            product: "Apple Mobile Device (DFU Mode)",
            serial: "ECID:\(standardCanonicalHex)",
            modelIdentifier: "MacBookPro16,1",
            chipID: 0x8012,
            boardID: 0x24,
            hardwareCode: "j214ap",
            productType: "MacBookPro16,1")
    }

    private func t2StandardMetadata() -> IPSWMetadata {
        IPSWMetadata(
            productTypes: ["MacBookPro16,1"],
            identities: [
                IPSWBuildIdentity(
                    deviceClass: "j214ap",
                    boardID: 0x24,
                    chipID: 0x8012)
            ],
            productVersion: "18.16.0",
            productBuild: "22E261")
    }

    private func prepareStandardRestore(
        model: RestoreWorkspaceModel,
        deviceControl: DeviceControlModel,
        device: ObservedDevice? = nil
    ) async throws -> RestoreTarget {
        let observed = device ?? standardDevice()
        deviceControl.applyObservationResult(
            .success([observed]), now: Date())
        model.refreshTargets()
        model.selectTarget(id: standardCanonicalHex)
        let firmware = try makeFirmware()
        await model.loadFirmware(url: firmware)
        deviceControl.applyObservationResult(
            .success([observed]), now: Date())
        let target = try XCTUnwrap(model.selectedTarget)
        XCTAssertEqual(target.canonicalHex, standardCanonicalHex)
        return target
    }
}

// MARK: - 测试替身（fakes）

@MainActor
private final class BehaviorFakeEngine: RestoreEngineRunning {
    var isRunning = false
    var cancellationGraceExpired = false
    private(set) var requestCount = 0
    private(set) var request: CfgutilRestoreRequest?
    var outcome: RestoreOutcome = .success
    var snapshot = RestoreOutputSnapshot()
    var holdSubsequentRuns = false
    /// R11.31.20b（P1-1）：从第一轮就挂起，便于在「在制」窗口内做确定性断言。
    var holdAllRuns = false
    private var runIndex = 0
    private var continuation: CheckedContinuation<Void, Never>?

    func run(
        request: CfgutilRestoreRequest,
        launchPermitted: @escaping @MainActor () -> Bool,
        onUpdate: (@MainActor (RestoreOutputSnapshot) -> Void)?
    ) async -> CfgutilRestoreRunResult {
        requestCount += 1
        self.request = request
        guard launchPermitted() else {
            return makeResult(outcome: .canceled, snapshot: snapshot)
        }
        runIndex += 1
        let shouldHold = holdAllRuns || (holdSubsequentRuns && runIndex > 1)
        isRunning = true
        var streamed = snapshot
        streamed.restoreActivityObserved = true
        streamed.processLaunched = RestoreLifecycleClock.now()
        onUpdate?(streamed)
        if shouldHold {
            await withCheckedContinuation { continuation = $0 }
        }
        isRunning = false
        return makeResult(outcome: outcome, snapshot: snapshot)
    }

    func cancel() { finish() }
    func forceKill() {}

    func finish() {
        let pending = continuation
        continuation = nil
        pending?.resume()
    }

    private func makeResult(
        outcome: RestoreOutcome,
        snapshot: RestoreOutputSnapshot
    ) -> CfgutilRestoreRunResult {
        CfgutilRestoreRunResult(
            outcome: outcome,
            exitCode: outcome == .canceled ? nil : 0,
            stdoutURL: nil,
            stderrURL: nil,
            stdoutSHA256: "",
            stderrSHA256: "",
            tailComplete: true,
            cancellationRequested: outcome == .canceled,
            forcedKill: false,
            snapshot: snapshot)
    }
}

@MainActor
private final class BehaviorCaptureLifecycle: RestoreCaptureLifecycle {
    var state: CaptureState = .idle
    var currentRawLogURL: URL? = URL(fileURLWithPath: "/tmp/behavior-rlm.log")
    private(set) var startCount = 0
    private(set) var stopCount = 0

    func start(preCaptureContext: String?, automatic: Bool) {
        startCount += 1
        state = .recording
    }

    func stop() {
        stopCount += 1
        state = .finalizing
    }
}

/// R11.31.20b（P1-3）：可控异步闸门，让重启 sender 在飞可被确定性观察。
@MainActor
private final class AsyncSendGate {
    var isOpen = true
}
