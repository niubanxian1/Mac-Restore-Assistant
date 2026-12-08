import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.31.20b Track A 真行为单测（P0-1 / P1-2 / P1-6）。
///
/// 纪律：
/// - P0-1 / P1-2 使用**真实 `Process`**（临时可执行 shell 脚本）验证子进程
///   生命周期与 watchdog 预算，不用 Fake 冒充进程事实；
/// - P1-6 用合成 `IPSWMetadata` 夹具，不依赖真实 IPSW、不联网、不枚举真机；
/// - 禁止源码字符串断言 / 恒真断言 / 空壳测试。
@MainActor
final class R11_31_20bTrackABehaviorTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "r113120b-tracka-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        ActiveOperationCoordinator.shared.resetForTesting()
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - 通用等待

    private func assertEventually(
        _ condition: () -> Bool,
        timeout: TimeInterval = 4,
        _ message: @autoclosure () -> String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), message(), file: file, line: line)
    }

    // MARK: - 真实子进程夹具（P0-1 / P1-2）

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

    private func makeRunnerRequest(
        helperURL: URL,
        terminalTimeoutSeconds: Int = 900,
        drainTimeoutSeconds: Int = 60
    ) -> DeepRestoreHelperRequest {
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
            cpid: 0x8112,
            bdid: 0x000A,
            terminalTimeoutSeconds: terminalTimeoutSeconds,
            drainTimeoutSeconds: drainTimeoutSeconds,
            operation: .eraseRestore)
    }

    // =========================================================================
    // MARK: - P0-1 深度诊断 watchdog 预算
    // =========================================================================

    func testP01WatchdogBudgetIsDerivedFromRequestTimeouts() {
        let request = makeRunnerRequest(
            helperURL: root.appendingPathComponent("absent-helper.sh"))
        let runner = DeepRestoreHelperRunner()

        // 默认不得再是固定 30s：那会在 900s 深度诊断正常运行时就误杀。
        XCTAssertNil(
            runner.watchdogSeconds,
            "P0-1：watchdogSeconds 默认必须为 nil（由请求预算推导），不得固定 30s")

        let budget = runner.effectiveWatchdogSeconds(for: request)
        XCTAssertEqual(budget, 1020, accuracy: 0.001,
            "P0-1：terminal 900s + drain 60s + 60s 余量 = 1020s")
        XCTAssertGreaterThan(budget, 30, "P0-1：预算必须显著大于旧 30s")
        XCTAssertGreaterThanOrEqual(budget, 960,
            "P0-1：生产 900s 终态预算绝不能被 watchdog 提前截断")

        XCTAssertEqual(
            DeepRestoreHelperRunner.effectiveWatchdogSeconds(
                explicit: 30, request: request),
            30,
            "P0-1：显式传入的值仍必须可以覆盖推导预算")
    }

    func testP01DefaultWatchdogDoesNotKillFastHelperWithinRequestBudget() async throws {
        // 0.2s 就正常退出的 helper：默认预算（2+1+60=63s）下绝不能被误杀。
        let script = try makeHelperScript(
            "fast-helper.sh", body: "#!/bin/sh\nsleep 0.2\nexit 0\n")
        let request = makeRunnerRequest(
            helperURL: script, terminalTimeoutSeconds: 2, drainTimeoutSeconds: 1)
        let runner = DeepRestoreHelperRunner()
        XCTAssertNil(runner.watchdogSeconds)

        let started = Date()
        let outcome = await runner.run(
            request: request,
            onEvent: { _ in },
            onChildLaunched: { _ in })
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(outcome.exit, .deviceSuccess,
            "P0-1：正常退出必须如实映射为成功退出码")
        XCTAssertNotEqual(outcome.exit, .unknown,
            "P0-1：正常完成不得被误判为 watchdog 超时")
        XCTAssertFalse(
            outcome.stderrTail.lowercased().contains("watchdog timeout"),
            "P0-1：正常完成不得出现 watchdog 文案")
        XCTAssertLessThan(elapsed, 10,
            "P0-1：正常完成必须在请求预算内返回，而不是拖到旧 30s")
    }

    func testP01ExplicitTinyWatchdogStillTimesOutWithBoundedUnknown() async throws {
        // 显式小 watchdog 必须仍然生效：忽略 TERM 的 helper 会被 SIGKILL 回收，
        // 结果以 .unknown 收尾并如实报告预算，绝不伪装成功。
        let script = try makeHelperScript(
            "stubborn-helper.sh", body: "#!/bin/sh\ntrap '' TERM\nsleep 5\n")
        let request = makeRunnerRequest(helperURL: script)
        let runner = DeepRestoreHelperRunner(watchdogSeconds: 0.05)

        let started = Date()
        let outcome = await runner.run(
            request: request,
            onEvent: { _ in },
            onChildLaunched: { _ in })
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(outcome.exit, .unknown,
            "P0-1：watchdog 到期必须以 .unknown 结束，绝不能伪装成功")
        XCTAssertFalse(outcome.interrupted,
            "P0-1：watchdog 超时不是用户停止")
        XCTAssertTrue(outcome.stderrTail.contains("watchdog timeout"),
            "P0-1：超时原因必须如实写入 stderrTail")
        XCTAssertTrue(outcome.stderrTail.contains("0.05"),
            "P0-1：超时文案必须报告实际生效的预算（0.05s），而不是旧固定值")
        XCTAssertLessThan(elapsed, 5,
            "P0-1：watchdog 超时必须在有界时间内返回")
    }
}

// MARK: - 深度诊断会话夹具（Fake runner + 可注入平台元数据）

/// 线程安全的固件元数据注入盒：协议要求 `nonisolated`，测试用锁而不是
/// MainActor 状态（真实实现是后台文件 I/O）。
final class TrackAFirmwareMetadataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: IPSWMetadata] = [:]

    func set(_ metadata: IPSWMetadata?, for url: URL) {
        lock.lock()
        if let metadata { values[url.path] = metadata }
        else { values.removeValue(forKey: url.path) }
        lock.unlock()
    }

    func metadata(for url: URL) -> IPSWMetadata? {
        lock.lock(); defer { lock.unlock() }
        return values[url.path]
    }
}

@MainActor
final class TrackADeepRestoreEnvironment: DeepRestoreSessionEnvironment {
    var helperURL: URL
    var sessionRoot: URL
    var runner: DeepRestoreHelperExecuting
    var lease: RestoreProcessLease
    var devices: [DeepRestoreDeviceIdentity]
    var usableIPSW = true
    var busy = false
    var alivePIDs: Set<Int32> = []
    var wholeSHA: String?
    let metadataBox = TrackAFirmwareMetadataBox()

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

    func currentDevices() -> [DeepRestoreDeviceIdentity] { devices }
    func externalRestoreBusy() -> Bool { busy }
    func isUsableIPSW(_ url: URL) -> Bool { usableIPSW }
    func isHelperProcessAlive(_ pid: Int32) -> Bool { alivePIDs.contains(pid) }
    func wholeFileSHA256(for url: URL) -> String? { wholeSHA }

    nonisolated func firmwareMetadata(for url: URL) -> IPSWMetadata? {
        metadataBox.metadata(for: url)
    }

    nonisolated func recordHelperPID(leaseURL: URL, pid: Int32) -> Bool {
        _ = leaseURL
        _ = pid
        return true
    }
}

extension R11_31_20bTrackABehaviorTests {
    // MARK: - P1-2 强制中止后的子进程事实与租约/横幅

    func testP12ChildRunningTracksRealChildLifecycleAcrossWatchdogKill() async throws {
        // 真实子进程：忽略 SIGTERM，由显式小 watchdog 走 SIGTERM→SIGKILL 回收。
        let script = try makeHelperScript(
            "stubborn-b.sh", body: "#!/bin/sh\ntrap '' TERM\nsleep 5\n")
        let request = makeRunnerRequest(helperURL: script)
        let runner = DeepRestoreHelperRunner(watchdogSeconds: 0.2)
        var launchedPID: Int32 = 0
        let runTask = Task {
            await runner.run(
                request: request,
                onEvent: { _ in },
                onChildLaunched: { launchedPID = $0 })
        }

        // 退出前：进程事实必须为真（否则租约会被提前释放）。
        await assertEventually(
            { runner.isChildRunning() },
            timeout: 3,
            "P1-2：子进程存活期间 isChildRunning() 必须为真")
        XCTAssertNotEqual(launchedPID, 0)

        let outcome = await runTask.value
        XCTAssertEqual(outcome.exit, .unknown)
        XCTAssertTrue(outcome.stderrTail.contains("watchdog timeout"))
        // 退出后：SIGKILL 之后必须确认真实退出，isChildRunning() 才允许为 false。
        XCTAssertFalse(
            runner.isChildRunning(),
            "P1-2：watchdog SIGKILL 后必须确认真实退出，不得提前清空 currentProcess")
        XCTAssertNotEqual(
            kill(launchedPID, 0), 0,
            "P1-2：run 返回时子进程必须已被回收（pid=\(launchedPID)）")
    }

    func testP12ReclaimExhaustedProducesActionableRedBannerAndKeepsLease() async throws {
        let target = board("0011223344556711")
        let runner = FakeDeepRestoreHelper(attachedDevice: target)
        runner.waitsForTermination = true
        runner.finishesOnTerminate = false
        runner.childRunning = true
        let lease = makeLease("reclaim")
        let (model, environment) = makeModel(
            runner: runner, lease: lease, devices: [target])
        model.forcedAbortKillDelay = 0.05
        model.forcedAbortReclaimRetryInterval = 0.02
        model.forcedAbortReclaimRetryCount = 3
        try prepareForStart(model)

        XCTAssertNil(model.forcedAbortReclaimBanner)
        XCTAssertNil(model.forcedAbortReclaimExhaustedBanner)

        model.start()
        await assertEventually({ model.phase == .running }, timeout: 5)
        await assertEventually({ model.canForceAbort })
        // P1-2 fixture：必须等诊断子进程真正进入 run。`phase = .running` 早于
        // 预热路径解析完成；若此时强制中止，Fake 会在 spawn 前就返回 terminated，
        // 收尾把「从未启动的子进程」误判为仍存活而滞留租约（全量门禁负载下实测）。
        await assertEventually(
            { runner.isAwaitingTermination }, timeout: 5,
            "fixture：诊断子进程必须已进入终止等待（越过 cancelLatched 检查）")
        XCTAssertTrue(lease.isHeld)
        model.forceAbortAfterUserConfirmation()
        await assertEventually({ runner.forceKillCallCount == 1 }, timeout: 5)

        // 有界重试窗口耗尽而子进程仍存活：租约必须保留，红色可执行横幅必须出现。
        await assertEventually(
            { model.forcedAbortReclaimExhausted },
            timeout: 5,
            "P1-2：有界重试耗尽后必须置 forcedAbortReclaimExhausted")
        XCTAssertTrue(lease.isHeld, "P1-2：子进程仍存活时绝不释放租约")
        XCTAssertEqual(
            model.forcedAbortReclaimBanner,
            L10n.t("子进程回收未确认，请检查目标机连接"))
        XCTAssertEqual(
            model.forcedAbortReclaimExhaustedBanner,
            L10n.t("子进程仍未退出，租约保持占用，请手动检查目标机"),
            "P1-2：耗尽后必须给出可执行的红色告警文案，而不是只重复橙色提示")

        // 子进程随后退出：finish 收尾必须释放租约并清空两条横幅。
        runner.childRunning = false
        runner.finishNow()
        await waitForSettle(model)
        await assertEventually(
            { !lease.isHeld },
            timeout: 12,
            "P1-2：子进程退出后必须释放租约")
        await assertEventually(
            { model.forcedAbortReclaimBanner == nil },
            timeout: 12,
            "P1-2：回收确认后橙色横幅必须清除")
        XCTAssertNil(model.forcedAbortReclaimExhaustedBanner)
        _ = environment
    }
}

extension R11_31_20bTrackABehaviorTests {
    // MARK: - 深度诊断通用夹具

    func board(
        _ ecid: String,
        cpid: UInt32 = 0x6001,
        bdid: UInt32 = 0x000A,
        modelIdentifier: String? = nil
    ) -> DeepRestoreDeviceIdentity {
        DeepRestoreDeviceIdentity(
            ecidCanonicalHex: ecid,
            cpid: cpid,
            bdid: bdid,
            mode: .dfu,
            modelIdentifier: modelIdentifier)
    }

    func makeFirmware(_ name: String = "UniversalMac_15.6.1_24G90_Restore.ipsw") throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data("fake-ipsw-for-track-a-tests".utf8).write(to: url)
        return url
    }

    /// R11.31.20c（FE-1）：真实可解析的合成 IPSW（`ditto` 打包 BuildManifest.plist），
    /// 让同步预载路径也能从 `IPSWMetadataReader.read` 取得 `result.metadata`，
    /// 从而确定性地复现「异步预载被取消 → 平台缓存为空」竞态窗口。
    func makeIPSWZip(
        products: [String],
        board: Int,
        chip: Int,
        deviceClass: String? = nil
    ) throws -> URL {
        let payloadRoot = root.appendingPathComponent(
            "ipsw-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: payloadRoot, withIntermediateDirectories: true)
        var identity: [String: Any] = [
            "ApBoardID": board,
            "ApChipID": chip,
        ]
        if let deviceClass {
            identity["Info"] = ["DeviceClass": deviceClass]
        }
        let manifest: [String: Any] = [
            "SupportedProductTypes": products,
            "ProductVersion": "13.5",
            "ProductBuildVersion": "22G74",
            "BuildIdentities": [identity],
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: manifest, format: .xml, options: 0)
        try data.write(
            to: payloadRoot.appendingPathComponent("BuildManifest.plist"))
        let zip = root.appendingPathComponent(
            "fake-\(UUID().uuidString).ipsw")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = [
            "-c", "-k", "--norsrc", payloadRoot.path, zip.path,
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(
            process.terminationStatus, 0,
            "R11.31.20c fixture：ditto 生成合成 IPSW 失败")
        return zip
    }

    /// R11.31.20c fixture：`IPSWMetadataReader` 用 `realpath`（`/private/var/...`），
    /// Foundation `resolvingSymlinksInPath` 不展开 `/var`；测试固件 URL 必须与
    /// 真实 canonical 路径一致（等价于用户 `/Volumes` / `/Users` 路径）。
    func canonicalTempURL(_ url: URL) -> URL {
        guard url.path.hasPrefix("/var/") else { return url }
        return URL(fileURLWithPath: "/private" + url.path)
    }

    func makeLease(_ name: String = "slot") -> RestoreProcessLease {
        RestoreProcessLease(
            lockURL: root.appendingPathComponent("\(name).lease"),
            requiresProtectedParent: false,
            launchGrace: 0,
            checkOrphanCfgutil: false)
    }

    func makeModel(
        runner: FakeDeepRestoreHelper,
        lease: RestoreProcessLease,
        devices: [DeepRestoreDeviceIdentity]
    ) -> (DeepRestoreSessionModel, TrackADeepRestoreEnvironment) {
        let environment = TrackADeepRestoreEnvironment(
            helperURL: root.appendingPathComponent("mra-deep-restore-helper"),
            sessionRoot: root.appendingPathComponent(
                "sessions", isDirectory: true),
            runner: runner,
            lease: lease,
            devices: devices)
        return (DeepRestoreSessionModel(environment: environment), environment)
    }

    func prepareForStart(_ model: DeepRestoreSessionModel) throws {
        model.firmwareURL = try makeFirmware()
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(
            model.armSecondConfirmation(),
            "前置：必须可武装第二次确认；blockReason=\(model.blockReason)")
    }

    func waitForSettle(
        _ model: DeepRestoreSessionModel,
        timeout: TimeInterval = 8
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !model.phase.isBusy, model.phase != .idle { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("深度会话未收尾；phase=\(model.phase)")
    }
}

extension R11_31_20bTrackABehaviorTests {
    // MARK: - P1-6 平台固件硬过滤（合成元数据，不依赖真实 IPSW）

    /// 合成 T2 iBridge 固件元数据（标注：合成夹具，不是真实 IPSW）。
    var t2IBridgeMetadata: IPSWMetadata {
        IPSWMetadata(
            productTypes: ["iBridge2,15"],
            identities: [
                IPSWBuildIdentity(
                    deviceClass: "iBridge2,15",
                    boardID: 0x000A,
                    chipID: 0x8012)
            ],
            productVersion: "13.5",
            productBuild: "22G74")
    }

    /// 合成 UniversalMac Apple Silicon 固件元数据（标注：合成夹具）。
    ///
    /// - `0x6001` 覆盖 `FirmwarePlatformClassifier.appleSiliconChipRange`；
    /// - `0x8112` 与目标 DFU 上报的 M2 CPID 精确配对，走 BuildIdentity 配对分支。
    var universalMacAppleSiliconMetadata: IPSWMetadata {
        IPSWMetadata(
            productTypes: ["Mac14,2"],
            identities: [
                IPSWBuildIdentity(
                    deviceClass: "j413ap",
                    boardID: 0x000A,
                    chipID: 0x6001),
                IPSWBuildIdentity(
                    deviceClass: nil,
                    boardID: 0x000A,
                    chipID: 0x8112),
            ],
            productVersion: "15.6.1",
            productBuild: "24G90")
    }

    func testP16T2IBridgeFirmwareBlocksAppleSiliconTarget() async throws {
        // cpid 0x8112 = M2（真实 CPID；classifier 已支持 0x81xx）。
        let target = board(
            "0011223344556821", cpid: 0x8112, bdid: 0x000A)
        let runner = FakeDeepRestoreHelper(attachedDevice: target)
        let lease = makeLease("platform-block")
        let (model, environment) = makeModel(
            runner: runner, lease: lease, devices: [target])
        let firmware = try makeFirmware()
        environment.metadataBox.set(t2IBridgeMetadata, for: firmware)

        model.firmwareURL = firmware
        model.eraseConfirmed = true
        model.refreshPreflight()

        // 等后台预载完成（缓存命中后才硬过滤；未命中不得阻断）。
        await assertEventually(
            { model.blockReason.contains("平台不兼容") },
            timeout: 8,
            "P1-6：T2 iBridge 固件 + Apple Silicon 目标必须被平台硬过滤阻断")
        model.refreshPreflight()
        XCTAssertFalse(model.canStart)
        XCTAssertTrue(model.blockReason.contains("平台不兼容"))
        XCTAssertTrue(
            model.blockReason.contains("Apple Silicon")
                || model.blockReason.contains("iBridge"),
            "P1-6：阻断原因必须说明平台冲突；实际：\(model.blockReason)")
        XCTAssertEqual(
            model.confirmationBinding, "",
            "P1-6：平台不兼容时确认绑定必须失效")
        XCTAssertFalse(model.armSecondConfirmation())

        // 即使被调用也绝不能启动子进程。
        model.start()
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(runner.runCount, 0, "P1-6：被平台硬过滤阻断时不得 spawn 子进程")
        XCTAssertEqual(runner.restoreInvocationCount, 0)
        XCTAssertFalse(lease.isHeld)
    }

    func testP16AppleSiliconUniversalMacFirmwareStartsNormally() async throws {
        // 目标带只读机型标识：productType 命中固件支持列表，deviceClass 必须按
        // 「未读取」处理（机型标识不能冒充硬件代号，否则会误阻断）。
        let target = board(
            "0011223344556822", cpid: 0x8112, bdid: 0x000A,
            modelIdentifier: "Mac14,2")
        let runner = FakeDeepRestoreHelper(attachedDevice: target)
        runner.script = { fake, onEvent in
            onEvent(.terminal(sequence: 1, status: "Successful"))
        }
        let lease = makeLease("platform-ok")
        let (model, environment) = makeModel(
            runner: runner, lease: lease, devices: [target])
        let firmware = try makeFirmware()
        environment.metadataBox.set(universalMacAppleSiliconMetadata, for: firmware)

        model.firmwareURL = firmware
        model.eraseConfirmed = true
        model.refreshPreflight()

        // 先等后台预载真正完成（内容身份来自同一预载任务），再做就绪态断言，
        // 证明判定确实来自缓存元数据而不是「缓存未命中不阻断」的默认放行。
        let canonical = firmware.resolvingSymlinksInPath().path
        await assertEventually(
            { model.firmwareIdentity?.canonicalRealpath == canonical },
            timeout: 8,
            "P1-6：后台预载必须完成")
        model.refreshPreflight()
        // compatible/unverified 不阻断：平台硬过滤只对 .incompatible 生效。
        await assertEventually(
            { model.canStart },
            timeout: 8,
            "P1-6：Apple Silicon 固件 + Apple Silicon 目标不得被误阻断")
        XCTAssertFalse(model.blockReason.contains("平台不兼容"))
        XCTAssertTrue(
            model.armSecondConfirmation(),
            "P1-6：兼容固件必须可正常武装；blockReason=\(model.blockReason)")

        model.start()
        await assertEventually(
            { runner.runCount == 1 },
            timeout: 8,
            "P1-6：兼容固件必须可正常启动一次诊断")
        await waitForSettle(model)
    }

    func testP16SwitchingFromBlockedFirmwareRecoversStartableState() async throws {
        let target = board(
            "0011223344556823", cpid: 0x8112, bdid: 0x000A)
        let runner = FakeDeepRestoreHelper(attachedDevice: target)
        let lease = makeLease("platform-switch")
        let (model, environment) = makeModel(
            runner: runner, lease: lease, devices: [target])
        let blockedFirmware = try makeFirmware("iBridge2,15_13.5_22G74_Restore.ipsw")
        environment.metadataBox.set(t2IBridgeMetadata, for: blockedFirmware)
        model.firmwareURL = blockedFirmware
        model.eraseConfirmed = true
        model.refreshPreflight()
        await assertEventually(
            { model.blockReason.contains("平台不兼容") }, timeout: 8)

        // 切换到兼容固件：旧平台判定必须被清除，不能残留阻断。
        let compatibleFirmware = try makeFirmware(
            "UniversalMac_15.6.1_24G90_Restore.ipsw")
        environment.metadataBox.set(
            universalMacAppleSiliconMetadata, for: compatibleFirmware)
        model.firmwareURL = compatibleFirmware
        model.eraseConfirmed = true
        model.refreshPreflight()
        // 等新固件的后台预载完成：缓存按新路径重建，旧阻断必须失效。
        let canonical = compatibleFirmware.resolvingSymlinksInPath().path
        await assertEventually(
            { model.firmwareIdentity?.canonicalRealpath == canonical },
            timeout: 8,
            "P1-6：切换 IPSW 后新固件预载必须完成")
        model.refreshPreflight()
        await assertEventually(
            { model.canStart },
            timeout: 8,
            "P1-6：切换 IPSW 后旧平台阻断必须失效")
        XCTAssertFalse(model.blockReason.contains("平台不兼容"))
        XCTAssertTrue(model.armSecondConfirmation())
    }

    /// R11.31.20c（FE-1）RED→GREEN 回归：确认冻结会取消异步元数据预载。
    /// 若在异步缓存建立前立即武装/启动，平台硬过滤仍必须 fail-closed：
    /// 不兼容固件（ASI `0x8112` 目标 + iBridge 固件）不得取得租约、不得 spawn。
    func testP16CancelledPreloadStillBlocksIncompatibleFirmware() async throws {
        let target = board("0011223344556831", cpid: 0x8112, bdid: 0x000A)
        let runner = FakeDeepRestoreHelper(attachedDevice: target)
        let lease = makeLease("platform-cancel-race")
        let (model, _) = makeModel(
            runner: runner, lease: lease, devices: [target])
        let firmware = canonicalTempURL(try makeIPSWZip(
            products: ["iBridge2,15"],
            board: 0x000A,
            chip: 0x8012,
            deviceClass: "iBridge2,15"))
        model.firmwareURL = firmware
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(
            model.canStart,
            "fixture：武装前准备态应可启动；blockReason=\(model.blockReason)")

        // 关键时序：刷新/武装/启动之间不得 await —— 异步预载 Task 无法先执行，
        // `freezeConfirmationToken()` / `armSecondConfirmation()` 会取消它。
        // 修复前平台缓存永远为空（RED）；修复后同步预载当场写入缓存并拒绝武装（GREEN）。
        let armed = model.armSecondConfirmation()
        model.start()
        try? await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertFalse(armed, "FE-1：不兼容固件必须在武装阶段被拒绝")
        XCTAssertTrue(
            model.blockReason.contains("平台不兼容"),
            "FE-1：阻断原因必须说明平台不兼容；实际：\(model.blockReason)")
        XCTAssertEqual(
            runner.runCount, 0,
            "FE-1：被平台硬过滤阻断时不得 spawn 诊断子进程")
        XCTAssertFalse(lease.isHeld, "FE-1：被阻断时不得取得租约")
    }
}
