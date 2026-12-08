import XCTest
import Foundation
@testable import DeviceCapturePrototype

// MARK: - 离线 Fake 环境
//
// 本文件所有用例都不接触真机、不启动真实子进程、不枚举 USB。真实子进程的
// MobileDevice.framework 调用由 `FakeDeepRestoreHelper` 以纯数据方式模拟，
// 但保留与真实子进程一致的 fail-closed 顺序：参数确认 → 设备身份复核 →
// 才允许计入一次 Restore 调用。

final class FakeDeepRestoreHelper: DeepRestoreHelperExecuting {
    /// Fake 侧「当前在线板卡」，用于模拟子进程自己的复核。
    var attachedDevice: DeepRestoreDeviceIdentity
    /// Fake Restore 实际调用次数：只有复核通过才 +1。
    private(set) var restoreInvocationCount = 0
    private(set) var runCount = 0
    private var cancelLatched = false
    private(set) var lastRequest: DeepRestoreHelperRequest?
    private(set) var terminateCallCount = 0
    private(set) var deliveredEvents: [DeepRestoreHelperEvent] = []
    var exitCode: DeepRestoreHelperExit = .terminated
    /// 为 true 时 `run` 一直阻塞，直到调用 `terminateChild()`。
    var waitsForTermination = false
    private var finishRequested = false
    /// 非空时在复核通过后写入原始日志（模拟文件日志落盘）。
    var rawLogContent: String?
    /// 复核通过后的脚本：可以发出任意回调/终态事件。
    var script: ((FakeDeepRestoreHelper, (DeepRestoreHelperEvent) -> Void) -> Void)?

    private var terminationWaiter: CheckedContinuation<Void, Never>?
    private var preRestoreWaiter: CheckedContinuation<Void, Never>?
    /// true 时在 restore_started 之前先发 restore_submitting（新 helper 行为）。
    var emitsRestoreSubmitting = true
    /// false 时只锁存 restore_submitting、不发 restore_started（P0-1 竞态窗口）。
    var emitsRestoreStarted = true
    /// true 时在锁存 restoreInFlight 之前挂起，供「submitting 前 stop 合法取消」用例。
    var holdBeforeRestoreEvents = false
    /// true 时把 onChildLaunched 推迟到 restore 事件之后（P1-8 时序用例）。
    var onChildLaunchedAfterEvents = false
    private(set) var forceKillCallCount = 0
    /// false 时 terminateChild 不结束等待（真实 helper 在 restore_submitting 后忽略 TERM）。
    var finishesOnTerminate = true
    /// R11.31.20b：Fake.run 是 nonisolated async，可能不在主线程执行；`runCount`
    /// 在真正进入终止等待之前就已可见。强制中止测试必须等这个标志，才保证
    /// run 已经越过 cancelLatched 检查并停在 continuation 上（否则 spawn 前
    /// 中止会让 Fake 提前返回，收尾误判子进程存活）。
    private let awaitingTerminationLock = NSLock()
    private var awaitingTerminationStorage = false
    var isAwaitingTermination: Bool {
        awaitingTerminationLock.lock()
        defer { awaitingTerminationLock.unlock() }
        return awaitingTerminationStorage
    }
    private func setAwaitingTermination(_ value: Bool) {
        awaitingTerminationLock.lock()
        awaitingTerminationStorage = value
        awaitingTerminationLock.unlock()
    }

    init(attachedDevice: DeepRestoreDeviceIdentity) {
        self.attachedDevice = attachedDevice
    }

    /// 子进程自报 PID（孤儿守卫用）；0 表示不记录。
    var reportedChildPID: Int32 = 0

    func run(
        request: DeepRestoreHelperRequest,
        onEvent: @escaping (DeepRestoreHelperEvent) -> Void,
        onChildLaunched: @escaping (Int32) -> Void
    ) async -> DeepRestoreHelperOutcome {
        if cancelLatched {
            onEvent(.refused(reason: "CANCELLED_BEFORE_SPAWN"))
            return makeOutcome(exit: .terminated)
        }
        runCount += 1
        lastRequest = request
        if !onChildLaunchedAfterEvents {
            onChildLaunched(reportedChildPID)
        }

        guard request.arguments.contains("--confirm-revive")
                || request.arguments.contains("--confirm-erase-restore") else {
            onEvent(.refused(reason: "MISSING_CONFIRMATION"))
            return makeOutcome(exit: .refused)
        }
        guard request.operation == .eraseRestore || request.operation == .revive else {
            onEvent(.refused(reason: "INVALID_OPERATION"))
            return makeOutcome(exit: .refused)
        }
        let salt = DeepRestoreIdentity.data(hex: request.sessionSaltHex) ?? Data()
        let actual = DeepRestoreIdentity.fingerprint(
            salt: salt, ecidCanonicalHex: attachedDevice.ecidCanonicalHex)
        let fingerprintMatched = actual == request.fingerprint
        let cpidMatched = attachedDevice.cpid == request.cpid
        let bdidMatched = attachedDevice.bdid == request.bdid
        onEvent(.coverage(
            deviceCount: 1,
            fingerprintMatched: fingerprintMatched,
            cpidMatched: cpidMatched,
            bdidMatched: bdidMatched))
        guard fingerprintMatched, cpidMatched, bdidMatched else {
            onEvent(.refused(reason: "TARGET_IDENTITY_MISMATCH"))
            return makeOutcome(exit: .refused)
        }

        restoreInvocationCount += 1
        if holdBeforeRestoreEvents, !finishRequested {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                preRestoreWaiter = continuation
            }
        }
        // stop() 在锁存前成功取消：不再发任何 restore 事件。
        if cancelLatched { return makeOutcome(exit: .terminated) }
        if emitsRestoreSubmitting {
            onEvent(.restoreSubmitting)
        }
        if emitsRestoreStarted {
            onEvent(.restoreStarted(asyncResult: 1))
        }
        if onChildLaunchedAfterEvents {
            onChildLaunched(reportedChildPID)
        }
        if let rawLogContent {
            try? Data(rawLogContent.utf8).write(to: request.logURL)
        }
        script?(self, onEvent)

        if waitsForTermination, !finishRequested {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                terminationWaiter = continuation
                setAwaitingTermination(true)
            }
            setAwaitingTermination(false)
        }
        return makeOutcome(exit: exitCode)
    }

    func probe(request: DeepRestoreProbeRequest) async -> (exit: Int32, output: String) {
        (0, "{\"event\":\"hello\"}")
    }

    func terminateChild() {
        cancelLatched = true
        terminateCallCount += 1
        if finishesOnTerminate {
            finishNow()
        }
    }

    func forceKillChild() {
        forceKillCallCount += 1
    }

    /// P2-2/T9：子进程回收判定注入点（默认「已退出」，需要留存租约的用例显式置 true）。
    var childRunning = false
    func isChildRunning() -> Bool { childRunning }

    func resetCancelLatch() { cancelLatched = false }

    /// 测试用：在没有 stop()（restore 已发起后禁止停止）时结束 fake。
    /// 记录标志以覆盖"发布早于进入等待"的竞态。
    func finishNow() {
        finishRequested = true
        let waiter = terminationWaiter
        terminationWaiter = nil
        waiter?.resume()
        let preWaiter = preRestoreWaiter
        preRestoreWaiter = nil
        preWaiter?.resume()
    }

    private func makeOutcome(exit: DeepRestoreHelperExit) -> DeepRestoreHelperOutcome {
        var latched: DeepRestoreDeviceResult?
        var duplicates = 0
        var callbacks = 0
        for event in deliveredEvents {
            switch event {
            case .terminal(_, let status):
                let result: DeepRestoreDeviceResult =
                    status.lowercased() == "successful" ? .success : .failure
                if latched == nil { latched = result } else { duplicates += 1 }
            case .callback:
                callbacks += 1
            default:
                break
            }
        }
        return DeepRestoreHelperOutcome(
            exit: exit,
            terminalDeviceResult: latched,
            interrupted: exit == .terminated,
            logFilePath: lastRequest?.logURL.path,
            logBytes: 0,
            callbackCount: callbacks,
            duplicateTerminalCount: duplicates,
            malformedLineCount: deliveredEvents.filter {
                if case .unknown = $0 { return true }
                return false
            }.count,
            events: deliveredEvents,
            stderrTail: "")
    }
}

/// 线程安全的 owner 记录注入盒：协议要求 nonisolated，测试用锁而不是 MainActor 状态。
final class OwnerRecordBox: @unchecked Sendable {
    private let lock = NSLock()
    private var succeed = true
    private(set) var calls: [Int32] = []

    func setSucceeds(_ value: Bool) {
        lock.lock(); succeed = value; lock.unlock()
    }

    func record(pid: Int32) -> Bool {
        lock.lock(); defer { lock.unlock() }
        calls.append(pid)
        return succeed
    }
}

@MainActor
final class FakeDeepRestoreEnvironment: DeepRestoreSessionEnvironment {
    var helperURL: URL
    var sessionRoot: URL
    var runner: DeepRestoreHelperExecuting
    var lease: RestoreProcessLease
    var devices: [DeepRestoreDeviceIdentity]
    var busy = false
    var usableIPSW = true

    init(
        helperURL: URL,
        sessionRoot: URL,
        runner: DeepRestoreHelperExecuting,
        lease: RestoreProcessLease,
        devices: [DeepRestoreDeviceIdentity]
    ) {
        self.helperURL = helperURL
        self.sessionRoot = sessionRoot
        self.runner = runner
        self.lease = lease
        self.devices = devices
    }

    /// 孤儿守卫的存活判定：默认全部判为已死；测试可注入存活 PID。
    var alivePIDs: Set<Int32> = []
    let ownerRecordBox = OwnerRecordBox()

    nonisolated func recordHelperPID(leaseURL: URL, pid: Int32) -> Bool {
        _ = leaseURL
        return ownerRecordBox.record(pid: pid)
    }

    func currentDevices() -> [DeepRestoreDeviceIdentity] { devices }
    func externalRestoreBusy() -> Bool { busy }
    func isUsableIPSW(_ url: URL) -> Bool { usableIPSW }
    func isHelperProcessAlive(_ pid: Int32) -> Bool { alivePIDs.contains(pid) }
    var wholeSHA: String?
    func wholeFileSHA256(for url: URL) -> String? { wholeSHA }
}

@MainActor
final class DeepRestoreSessionTests: XCTestCase {
    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            ActiveOperationCoordinator.shared.resetForTesting()
        }
    }

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("deep-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - 夹具

    private func board(
        _ ecid: String,
        cpid: UInt32 = 0x6001,
        bdid: UInt32 = 0x000A
    ) -> DeepRestoreDeviceIdentity {
        DeepRestoreDeviceIdentity(
            ecidCanonicalHex: ecid, cpid: cpid, bdid: bdid, mode: .dfu)
    }

    private func makeFirmware() throws -> URL {
        let url = root.appendingPathComponent("UniversalMac_15.6.1_24G90_Restore.ipsw")
        try Data("fake-ipsw".utf8).write(to: url)
        return url
    }

    private func makeLease(_ name: String = "slot") -> RestoreProcessLease {
        RestoreProcessLease(
            lockURL: root.appendingPathComponent("\(name).lease"),
            requiresProtectedParent: false,
            launchGrace: 0,
            checkOrphanCfgutil: false)
    }

    private func makeModel(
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

    func testReviveStartBuildsReviveArgvOnly() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        let (model, _) = makeModel(runner: runner, lease: makeLease(), devices: [boardA])
        model.operation = .revive
        model.firmwareURL = try makeFirmware()
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(model.armSecondConfirmation())
        model.start()
        _ = await waitForRunning(model)
        await waitForSettle(model)
        let argv = try XCTUnwrap(runner.lastRequest?.arguments)
        XCTAssertTrue(argv.contains("--mode"))
        XCTAssertTrue(argv.contains("revive"))
        XCTAssertTrue(argv.contains("--confirm-revive"))
        XCTAssertFalse(argv.contains("--confirm-erase-restore"))
        XCTAssertFalse(argv.contains("erase-restore"))
    }

    func testCancelLatchResetsForSecondStartOnSameModel() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        let (model, _) = makeModel(runner: runner, lease: makeLease(), devices: [boardA])
        model.firmwareURL = try makeFirmware()
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(model.armSecondConfirmation())
        model.start()
        model.stop()
        await waitForSettle(model)
        XCTAssertEqual(runner.runCount, 0)
        model.refreshPreflight()
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(model.armSecondConfirmation())
        model.start()
        _ = await waitForRunning(model)
        await waitForSettle(model)
        XCTAssertEqual(runner.runCount, 1)
    }

    func testOperationCannotChangeWhileDeepDiagnosisIsBusy() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        runner.waitsForTermination = true
        runner.script = { fake, onEvent in
            onEvent(.terminal(sequence: 1, status: "Successful"))
        }
        let (model, _) = makeModel(runner: runner, lease: makeLease(), devices: [boardA])
        model.operation = .eraseRestore
        model.firmwareURL = try makeFirmware()
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(model.armSecondConfirmation())
        model.start()
        for _ in 0..<200 where runner.runCount == 0 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(runner.runCount, 1)
        model.operation = .revive
        XCTAssertEqual(model.operation, .eraseRestore)
        XCTAssertEqual(runner.lastRequest?.operation, .eraseRestore)
        runner.finishNow()
        await waitForSettle(model)
    }

    func testRefusedStartClearsFrozenOperationAndAllowsSwitch() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        let (model, _) = makeModel(runner: runner, lease: makeLease(), devices: [boardA])
        model.firmwareURL = try makeFirmware()
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(model.freezeConfirmationToken())
        let key = "ui.forceOfficialCfgutilOnly"
        let previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        XCTAssertTrue(model.consumeFrozenConfirmationAndStart())
        XCTAssertEqual(model.phase, .refused)
        XCTAssertNil(model.frozenExecutionOperation)
        model.operation = .revive
        XCTAssertEqual(model.operation, .revive)
        model.operation = .eraseRestore
        XCTAssertEqual(model.operation, .eraseRestore)
    }

    func testFrozenTokenInvalidAfterDeviceDisappearsAndConsumeDoesNotSpawn() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        let (model, env) = makeModel(runner: runner, lease: makeLease(), devices: [boardA])
        model.firmwareURL = try makeFirmware()
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(model.freezeConfirmationToken())
        XCTAssertNotNil(model.frozenConfirmationToken)
        env.devices = []
        model.refreshPreflight()
        XCTAssertNil(model.frozenConfirmationToken)
        XCTAssertFalse(model.eraseConfirmed)
        XCTAssertFalse(model.consumeFrozenConfirmationAndStart())
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(runner.runCount, 0)
    }

    func testStopBeforePreSpawnLeavesZeroSpawnAndCleanSession() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        let (model, _) = makeModel(runner: runner, lease: makeLease(), devices: [boardA])
        model.firmwareURL = try makeFirmware()
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(model.armSecondConfirmation())
        model.start()
        model.stop()
        await waitForSettle(model)
        XCTAssertEqual(runner.runCount, 0)
        XCTAssertEqual(model.phase, .refused)
        XCTAssertFalse(DeepRestoreSessionRegistry.isDeepSessionActive)
    }

    func testIncompleteIdentityBlocksDeepDiagnosis() {
        let incomplete = DeepRestoreDeviceIdentity(
            ecidCanonicalHex: "0011223344556677", cpid: 0, bdid: 0, mode: .dfu)
        let complete = board("0088776655443322")
        let runner = FakeDeepRestoreHelper(attachedDevice: complete)
        let (model, _) = makeModel(runner: runner, lease: makeLease(), devices: [incomplete])
        model.firmwareURL = try! makeFirmware()
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertFalse(model.canStart)
        XCTAssertTrue(model.blockReason.contains("身份不完整"))
        let (dual, _) = makeModel(runner: runner, lease: makeLease("dual"), devices: [incomplete, complete])
        dual.firmwareURL = try! makeFirmware()
        dual.eraseConfirmed = true
        dual.refreshPreflight()
        XCTAssertFalse(dual.canStart)
    }

    /// 走完两道确认：抹盘勾选 + 破坏性对话框武装（绑定当前目标）。
    private func prepare(_ model: DeepRestoreSessionModel, firmware: URL) {
        model.firmwareURL = firmware
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(model.canStart, "fixture must be startable: \(model.blockReason)")
        XCTAssertTrue(model.armSecondConfirmation(), "second gate must arm")
    }

    private func waitForSettle(_ model: DeepRestoreSessionModel) async {
        for _ in 0..<300 {
            if !model.phase.isBusy, model.phase != .idle { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("session did not settle; phase=\(model.phase)")
    }

    private func waitForRunning(_ model: DeepRestoreSessionModel) async -> Bool {
        for _ in 0..<300 {
            if model.phase == .running || model.phase == .finished { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    private func sessionDirectories() throws -> [URL] {
        let sessions = root.appendingPathComponent("sessions")
        guard FileManager.default.fileExists(atPath: sessions.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: sessions, includingPropertiesForKeys: nil)
    }

    // MARK: - 用例

    /// 确认 A 板后换成 CPID/BDID 相同的 B 板 ⇒ 拒绝，Fake Restore 次数为 0。
    func testSwappedBoardWithSameCPIDAndBDIDIsRefusedWithZeroRestoreCalls() async throws {
        let boardA = board("0011223344556677")
        let boardB = board("0088776655443322")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        let (model, environment) = makeModel(
            runner: runner, lease: makeLease(), devices: [boardA])
        prepare(model, firmware: try makeFirmware())

        environment.devices = [boardB]
        runner.attachedDevice = boardB
        model.start()
        await waitForSettle(model)

        XCTAssertEqual(runner.runCount, 0, "换板后不应启动子进程")
        XCTAssertEqual(runner.restoreInvocationCount, 0)
        XCTAssertEqual(model.phase, .refused)
        XCTAssertEqual(model.deviceResult, .unknown)
        XCTAssertTrue(try sessionDirectories().isEmpty)
    }

    /// 子进程侧复核：请求携带 A 板指纹而在线的是 B 板 ⇒ 拒绝且不调用 Restore。
    func testHelperSideIdentityMismatchNeverInvokesRestore() async throws {
        let boardA = board("0011223344556677")
        let boardB = board("0088776655443322")
        let salt = DeepRestoreIdentity.makeSessionSalt()
        let fingerprintA = try XCTUnwrap(
            DeepRestoreIdentity.fingerprint(
                salt: salt, ecidCanonicalHex: boardA.ecidCanonicalHex))
        let runner = FakeDeepRestoreHelper(attachedDevice: boardB)
        let request = DeepRestoreHelperRequest(
            helperURL: root.appendingPathComponent("helper"),
            ipswURL: try makeFirmware(),
            logURL: root.appendingPathComponent("raw.log"),
            outputDirectoryURL: root,
            sessionSaltHex: DeepRestoreIdentity.hexString(salt),
            fingerprint: fingerprintA,
            cpid: boardA.cpid,
            bdid: boardA.bdid,
            drainTimeoutSeconds: 5,
            operation: .eraseRestore)
        let outcome = await runner.run(request: request, onEvent: { _ in }, onChildLaunched: { _ in })
        XCTAssertEqual(outcome.exit, .refused)
        XCTAssertEqual(runner.restoreInvocationCount, 0)
    }

    func testOperationDrivesExclusiveConfirmationFlags() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        let revive = DeepRestoreHelperRequest(
            helperURL: root.appendingPathComponent("helper"),
            ipswURL: try makeFirmware(),
            logURL: root.appendingPathComponent("raw.log"),
            outputDirectoryURL: root,
            sessionSaltHex: String(repeating: "ab", count: 16),
            fingerprint: String(repeating: "0", count: 64),
            cpid: boardA.cpid, bdid: boardA.bdid,
            drainTimeoutSeconds: 5, operation: .revive)
        XCTAssertTrue(revive.arguments.contains("--mode"))
        XCTAssertTrue(revive.arguments.contains("revive"))
        XCTAssertTrue(revive.arguments.contains("--confirm-revive"))
        XCTAssertFalse(revive.arguments.contains("--confirm-erase-restore"))
        XCTAssertFalse(revive.arguments.contains("erase-restore"))
        let erase = DeepRestoreHelperRequest(
            helperURL: revive.helperURL, ipswURL: revive.ipswURL,
            logURL: revive.logURL, outputDirectoryURL: revive.outputDirectoryURL,
            sessionSaltHex: revive.sessionSaltHex, fingerprint: revive.fingerprint,
            cpid: revive.cpid, bdid: revive.bdid,
            drainTimeoutSeconds: 5, operation: .eraseRestore)
        XCTAssertTrue(erase.arguments.contains("--confirm-erase-restore"))
        XCTAssertFalse(erase.arguments.contains("--confirm-revive"))
        _ = await runner.run(request: revive, onEvent: { _ in }, onChildLaunched: { _ in })
    }

    /// 两个启动请求竞争同一刷机任务 ⇒ 最多一个进入 Fake Restore。
    func testConcurrentStartsAtMostOneReachesRestore() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        runner.waitsForTermination = true
        let (model, _) = makeModel(runner: runner, lease: makeLease(), devices: [boardA])
        prepare(model, firmware: try makeFirmware())

        model.start()
        model.start()
        let reachedRunning = await waitForRunning(model)
        XCTAssertTrue(reachedRunning)
        model.start()
        try? await Task.sleep(nanoseconds: 60_000_000)

        XCTAssertEqual(runner.runCount, 1, "同一时刻只允许一个子进程")
        XCTAssertEqual(runner.restoreInvocationCount, 1)
        runner.finishNow()
        await waitForSettle(model)
    }

    /// 第二个协调器（模拟双开 App）在同一互斥路径上不能启动子进程。
    func testSecondCoordinatorOnSameLeaseIsRefused() async throws {
        let boardA = board("0011223344556677")
        let runnerA = FakeDeepRestoreHelper(attachedDevice: boardA)
        runnerA.waitsForTermination = true
        let runnerB = FakeDeepRestoreHelper(attachedDevice: boardA)
        let lease = makeLease()
        let (modelA, _) = makeModel(runner: runnerA, lease: lease, devices: [boardA])
        let (modelB, _) = makeModel(runner: runnerB, lease: lease, devices: [boardA])
        let firmware = try makeFirmware()
        prepare(modelA, firmware: firmware)
        prepare(modelB, firmware: firmware)

        modelA.start()
        let reachedRunningA = await waitForRunning(modelA)
        XCTAssertTrue(reachedRunningA)
        modelB.start()
        await waitForSettle(modelB)

        XCTAssertEqual(runnerA.runCount, 1)
        XCTAssertEqual(runnerB.runCount, 0)
        XCTAssertEqual(modelB.phase, .refused)
        runnerA.finishNow()
        await waitForSettle(modelA)
    }

    /// 已收到 Successful 后进程以 143 退出 ⇒ 保留设备成功结果与证据。
    func testSuccessfulThenExit143KeepsDeviceSuccess() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        runner.waitsForTermination = true
        runner.rawLogContent = "line-a\nline-b\n"
        runner.script = { _, sink in
            sink(.callback(sequence: 1, status: "Running", operation: "Restore",
                           logType: 4, bytes: 0))
            sink(.terminal(sequence: 2, status: "Successful"))
        }
        let (model, environment) = makeModel(
            runner: runner, lease: makeLease(), devices: [boardA])
        prepare(model, firmware: try makeFirmware())
        model.start()
        let reachedRunning = await waitForRunning(model)
        XCTAssertTrue(reachedRunning)
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(model.deviceResult, .success)
        XCTAssertFalse(model.stopButtonTitle.isEmpty)

        runner.finishNow()
        await waitForSettle(model)

        XCTAssertEqual(runner.terminateCallCount, 0,
                       "restore 已发起后绝不能再终止子进程")
        XCTAssertEqual(model.deviceResult, .success, "退出码不得改写已成立的设备成功")
        XCTAssertEqual(model.phase, .finished)
        let evidence = try XCTUnwrap(model.evidence)
        XCTAssertTrue(FileManager.default.fileExists(atPath: evidence.coverage.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: evidence.result.path))
        XCTAssertFalse(environment.lease.isHeld, "收尾必须释放互斥")
    }

    /// 无设备终态 + 143 ⇒ 「已中断，设备结果未知」，已有证据保留。
    func testNoTerminalThenExit143RecordsUnknownAndKeepsEvidence() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        runner.waitsForTermination = true
        runner.rawLogContent = "partial-body\n"
        let (model, environment) = makeModel(
            runner: runner, lease: makeLease(), devices: [boardA])
        prepare(model, firmware: try makeFirmware())
        model.start()
        let reachedRunning = await waitForRunning(model)
        XCTAssertTrue(reachedRunning)
        try? await Task.sleep(nanoseconds: 60_000_000)
        runner.finishNow()
        await waitForSettle(model)

        XCTAssertEqual(model.deviceResult, .unknown)
        XCTAssertEqual(model.phase, .finished)
        XCTAssertTrue(model.statusText.contains("设备结果未知"))
        let evidence = try XCTUnwrap(model.evidence)
        XCTAssertTrue(FileManager.default.fileExists(atPath: evidence.session.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: evidence.rawLog.path))
        XCTAssertFalse(environment.lease.isHeld)
    }

    /// final.deviceResult=success 但没有有效 terminal ⇒ 不得判成功（P0）。
    func testFinalSuccessWithoutTerminalStaysUnknown() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        runner.exitCode = .deviceSuccess
        runner.rawLogContent = "body\n"
        runner.script = { _, sink in
            sink(.final(deviceResult: .success, interrupted: false, logBytes: 5,
                        fingerprint: nil, reason: "TERMINAL_OBSERVED",
                        lastStatus: "Successful"))
        }
        let (model, _) = makeModel(
            runner: runner, lease: makeLease(), devices: [boardA])
        prepare(model, firmware: try makeFirmware())
        model.start()
        let reachedRunning = await waitForRunning(model)
        XCTAssertTrue(reachedRunning, "\(model.phase) | \(model.statusText) | \(model.blockReason)")
        await waitForSettle(model)
        XCTAssertEqual(model.deviceResult, .unknown)
        XCTAssertFalse(model.terminalLatched)
    }

    /// 重复终态只锁存首个；一次 Restore 只产生一份证据包。
    func testDuplicateTerminalIsCountedAndDoesNotRepackage() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        runner.waitsForTermination = true
        runner.rawLogContent = "body\n"
        runner.script = { _, sink in
            sink(.terminal(sequence: 1, status: "Successful"))
            sink(.terminal(sequence: 2, status: "Failed"))
            sink(.logFile(path: "/tmp/raw.log", bytes: 12))
        }
        let (model, _) = makeModel(runner: runner, lease: makeLease(), devices: [boardA])
        prepare(model, firmware: try makeFirmware())
        model.start()
        let reachedRunning = await waitForRunning(model)
        XCTAssertTrue(reachedRunning)
        try? await Task.sleep(nanoseconds: 80_000_000)
        runner.finishNow()
        await waitForSettle(model)

        XCTAssertEqual(model.deviceResult, .success)
        XCTAssertEqual(model.phase, .finished)
        XCTAssertGreaterThanOrEqual(model.duplicateTerminalCount, 1)
        XCTAssertEqual(try sessionDirectories().count, 1, "一次 Restore 只产生一份证据包")
    }

    /// 子进程崩溃 / JSONL 半行 ⇒ 仍能找回原始日志并完成收尾。
    func testHelperCrashAndMalformedLineStillKeepRawEvidence() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        runner.exitCode = .frameworkError
        runner.rawLogContent = "raw-before-crash\n"
        runner.script = { _, sink in
            sink(.unknown(kind: "malformed"))
        }
        let (model, environment) = makeModel(
            runner: runner, lease: makeLease(), devices: [boardA])
        prepare(model, firmware: try makeFirmware())
        model.start()
        await waitForSettle(model)

        let evidence = try XCTUnwrap(model.evidence)
        XCTAssertEqual(model.phase, .finished)
        XCTAssertEqual(model.deviceResult, .unknown)
        XCTAssertTrue(FileManager.default.fileExists(atPath: evidence.rawLog.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: evidence.result.path))
        XCTAssertFalse(environment.lease.isHeld)
    }

    /// 导出失败可重试，且绝不覆盖原始会话目录。
    func testExportRetryNeverOverwritesOriginalSession() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        runner.rawLogContent = "raw-original\n"
        let (model, _) = makeModel(runner: runner, lease: makeLease(), devices: [boardA])
        prepare(model, firmware: try makeFirmware())
        model.start()
        await waitForSettle(model)

        let evidence = try XCTUnwrap(model.evidence)
        let rawBefore = try Data(contentsOf: evidence.rawLog)

        try Data("blocker".utf8).write(
            to: evidence.sessionDirectory.appendingPathComponent("export-1"))
        XCTAssertNil(model.exportAgain(), "目标不可用时应失败而不是覆盖")

        try FileManager.default.removeItem(
            at: evidence.sessionDirectory.appendingPathComponent("export-1"))
        let exported = try XCTUnwrap(model.exportAgain())
        XCTAssertTrue(FileManager.default.fileExists(atPath: exported.path))
        XCTAssertEqual(try Data(contentsOf: evidence.rawLog), rawBefore)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: exported.appendingPathComponent("device-restore-output.log").path))
    }

    /// ECID 明文不得进入子进程参数或任何会话证据文件。
    func testRawECIDNeverLeavesTheProcess() async throws {
        let ecidHex = "0011223344556677"
        let boardA = board(ecidHex)
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        runner.rawLogContent = "body\n"
        let (model, _) = makeModel(runner: runner, lease: makeLease(), devices: [boardA])
        prepare(model, firmware: try makeFirmware())
        model.start()
        await waitForSettle(model)

        let request = try XCTUnwrap(runner.lastRequest)
        let arguments = request.arguments.joined(separator: " ").lowercased()
        XCTAssertFalse(arguments.contains(ecidHex))
        let decimal = String(UInt64(ecidHex, radix: 16) ?? 0)
        XCTAssertFalse(arguments.contains(decimal))

        let evidence = try XCTUnwrap(model.evidence)
        for file in [evidence.session, evidence.result, evidence.coverage] {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            XCTAssertFalse(text.lowercased().contains(ecidHex),
                           "\(file.lastPathComponent) 泄露 ECID")
        }
        let resultText = try String(contentsOf: evidence.result, encoding: .utf8)
        XCTAssertTrue(resultText.contains("fingerprint"))
    }

    /// 四状态覆盖字段与被动模式推断（深度包侧）。
    func testCoverageFileRecordsFourStatesAndPassiveInference() async throws {
        let boardA = board("0011223344556677")

        // 完整块。
        let complete = FakeDeepRestoreHelper(attachedDevice: boardA)
        complete.rawLogContent = """
        ==== device restore output ====
        body
        ==== end of device restore output ====

        """
        let (modelA, _) = makeModel(runner: complete, lease: makeLease("a"), devices: [boardA])
        prepare(modelA, firmware: try makeFirmware())
        modelA.start()
        await waitForSettle(modelA)
        let coverageA = try String(
            contentsOf: try XCTUnwrap(modelA.evidence).coverage, encoding: .utf8)
        XCTAssertTrue(coverageA.contains("DEVICE_RESTORE_OUTPUT_STATE=complete"))
        XCTAssertTrue(coverageA.contains("DEVICE_RESTORE_OUTPUT_COMPLETE=YES"))
        XCTAssertTrue(coverageA.contains("DEVICE_RESTORE_OUTPUT_BYTES=5"))
        XCTAssertTrue(coverageA.contains("DEVICE_RESTORE_OUTPUT_LINES=1"))

        // 无正文标记。
        let empty = FakeDeepRestoreHelper(attachedDevice: boardA)
        empty.rawLogContent = "ordinary line\n"
        let (modelB, _) = makeModel(runner: empty, lease: makeLease("b"), devices: [boardA])
        prepare(modelB, firmware: try makeFirmware())
        modelB.start()
        await waitForSettle(modelB)
        let coverageB = try String(
            contentsOf: try XCTUnwrap(modelB.evidence).coverage, encoding: .utf8)
        XCTAssertTrue(coverageB.contains("DEVICE_RESTORE_OUTPUT_STATE=noMarkers"))
        XCTAssertTrue(coverageB.contains("DEVICE_RESTORE_OUTPUT_COMPLETE=NO"))
    }

    // MARK: - 第二道确认 / 孤儿守卫（评审 F9 / F2）

    /// 只勾选抹盘但没有第二道确认 ⇒ 不启动子进程。
    func testSecondConfirmationGateIsMandatory() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        let (model, _) = makeModel(runner: runner, lease: makeLease(), devices: [boardA])
        model.firmwareURL = try makeFirmware()
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(model.canStart)
        XCTAssertFalse(model.secondConfirmationArmed)

        model.start()
        await waitForSettle(model)

        XCTAssertEqual(runner.runCount, 0, "第二道确认缺失时不得启动")
        XCTAssertFalse(model.phase.isBusy, "不得进入运行态")
        XCTAssertTrue(model.statusText.contains("确认"), "应提示需要再次确认")
    }

    /// 第一道确认后换板（CPID/BDID 相同），第二道确认失效且不启动。
    func testBoardSwapBetweenConfirmationsInvalidatesSecondGate() async throws {
        let boardA = board("0011223344556677")
        let boardB = board("0088776655443322")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        let (model, environment) = makeModel(
            runner: runner, lease: makeLease(), devices: [boardA])
        model.firmwareURL = try makeFirmware()
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(model.canStart)

        environment.devices = [boardB]
        model.refreshPreflight()
        XCTAssertFalse(model.secondConfirmationArmed, "换板必须让第二道确认失效")
        model.start()
        await waitForSettle(model)
        XCTAssertEqual(runner.runCount, 0)
    }

    /// App 崩溃后仍存活的深度子进程 ⇒ 新会话必须拒绝开始（F2 孤儿洞）。
    func testLiveOrphanHelperBlocksNewSession() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        let lease = makeLease()
        let (model, environment) = makeModel(runner: runner, lease: lease, devices: [boardA])
        prepare(model, firmware: try makeFirmware())

        let orphanPID: Int32 = 987_654
        XCTAssertTrue(DeepRestoreOrphanGuard.write(leaseURL: lease.lockURL, helperPID: orphanPID))
        environment.alivePIDs = [orphanPID]

        model.start()
        await waitForSettle(model)

        XCTAssertEqual(runner.runCount, 0, "孤儿助手仍存活时必须拒绝")
        XCTAssertEqual(model.phase, .refused)
        DeepRestoreOrphanGuard.clear(leaseURL: lease.lockURL)
    }

    /// 已死的孤儿记录不阻塞新会话（PID 已不存在）。
    func testDeadOrphanRecordDoesNotBlock() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        let lease = makeLease()
        let (model, _) = makeModel(runner: runner, lease: lease, devices: [boardA])
        prepare(model, firmware: try makeFirmware())
        XCTAssertTrue(DeepRestoreOrphanGuard.write(leaseURL: lease.lockURL, helperPID: 987_653))

        model.start()
        await waitForSettle(model)
        XCTAssertEqual(runner.runCount, 1)
    }

    // MARK: - R3 真机根因回归（会话 20261122-124736-f57aea10）

    /// 真机 3358 B 日志末尾是「尝试解包 IPSW」，15 s 就被判中断。
    /// 等待设备终态的总预算必须与终态后的刷盘窗口分开，且默认 900 s。
    func testRequestSeparatesTerminalTimeoutFromDrainWindow() {
        let request = DeepRestoreHelperRequest(
            helperURL: URL(fileURLWithPath: "/tmp/helper"),
            ipswURL: URL(fileURLWithPath: "/tmp/x.ipsw"),
            logURL: URL(fileURLWithPath: "/tmp/x.log"),
            outputDirectoryURL: URL(fileURLWithPath: "/tmp"),
            sessionSaltHex: "00112233445566778899aabbccddeeff",
            fingerprint: String(repeating: "a", count: 64),
            cpid: 0x6001,
            bdid: 0x000A,
            drainTimeoutSeconds: 15,
            operation: .eraseRestore)
        XCTAssertEqual(request.terminalTimeoutSeconds, 900)
        let args = request.arguments
        let terminalIndex = try? XCTUnwrap(args.firstIndex(of: "--terminal-timeout"))
        let drainIndex = try? XCTUnwrap(args.firstIndex(of: "--drain-timeout"))
        XCTAssertNotNil(terminalIndex)
        XCTAssertNotNil(drainIndex)
        if let terminalIndex, let drainIndex {
            XCTAssertEqual(args[terminalIndex + 1], "900")
            XCTAssertEqual(args[drainIndex + 1], "15")
        }
    }

    /// 无终态退出时必须显示退出码 + 原因 + 日志字节 + 设备可能仍在恢复的提示。
    func testNoTerminalExitShowsExitCodeAndHint() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        runner.exitCode = .noTerminal
        runner.rawLogContent = "line\n"
        runner.script = { _, sink in
            sink(.callback(sequence: 1, status: "Restoring", operation: "Restore",
                           logType: -1, bytes: 0))
            sink(.callback(sequence: 2, status: "Restoring", operation: "Restore",
                           logType: -1, bytes: 0))
            sink(.final(deviceResult: .unknown, interrupted: true, logBytes: 3358,
                        fingerprint: nil, reason: "TERMINAL_TIMEOUT", lastStatus: "Restoring"))
        }
        let (model, _) = makeModel(runner: runner, lease: makeLease(), devices: [boardA])
        prepare(model, firmware: try makeFirmware())
        model.start()
        // 该 Fake 无终态会立刻返回，不必要求先观察到 running 状态。
        await waitForSettle(model)

        XCTAssertEqual(model.deviceResult, .unknown)
        XCTAssertTrue(model.statusText.contains("退出码"), model.statusText)
        XCTAssertTrue(model.statusText.contains("4"), model.statusText)
        XCTAssertTrue(model.statusText.contains("等待设备终态超时"), model.statusText)
        XCTAssertTrue(model.statusText.contains("仍"), "必须提示设备可能仍在恢复: \(model.statusText)")
        XCTAssertEqual(model.lastFinalReason, "TERMINAL_TIMEOUT")
        XCTAssertEqual(model.lastFinalStatus, "Restoring")
    }

    /// 实机会话 20261122-131112 的 session-result.json 里 fingerprint 曾为 UNKNOWN：
    /// 轮询期间设备短暂消失会让指纹表清空，结果必须用启动时锁定的会话指纹。
    func testSessionResultCarriesLockedFingerprintNotUnknown() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        runner.rawLogContent = "body\n"
        runner.waitsForTermination = true
        let (model, environment) = makeModel(
            runner: runner, lease: makeLease(), devices: [boardA])
        prepare(model, firmware: try makeFirmware())
        model.start()
        let reachedRunning = await waitForRunning(model)
        XCTAssertTrue(reachedRunning)
        // 会话进行中设备短暂消失：指纹表会变空，但结果必须仍可追溯。
        environment.devices = []
        model.refreshPreflight()
        runner.finishNow()
        await waitForSettle(model)

        let evidence = try XCTUnwrap(model.evidence)
        let resultText = try String(contentsOf: evidence.result, encoding: .utf8)
        XCTAssertFalse(resultText.contains("\"fingerprint\" : \"UNKNOWN\""),
                       resultText)
        let coverage = try String(contentsOf: evidence.coverage, encoding: .utf8)
        XCTAssertTrue(coverage.contains("SESSION_FINGERPRINT="), coverage)
        XCTAssertFalse(coverage.contains("SESSION_FINGERPRINT=\n"), coverage)
    }

    /// waiting 事件必须让界面显示「等待设备终态（最长 N 秒）」，而不是空白。
    func testWaitingEventSurfacesTerminalBudget() async throws {
        let boardA = board("0011223344556677")
        let runner = FakeDeepRestoreHelper(attachedDevice: boardA)
        runner.waitsForTermination = true
        runner.script = { _, sink in
            sink(.waiting(timeoutSeconds: 900))
        }
        let (model, _) = makeModel(runner: runner, lease: makeLease(), devices: [boardA])
        prepare(model, firmware: try makeFirmware())
        model.start()
        let reachedRunning = await waitForRunning(model)
        XCTAssertTrue(reachedRunning)
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(model.statusText.contains("900"), model.statusText)
        runner.finishNow()
        await waitForSettle(model)
    }
}
