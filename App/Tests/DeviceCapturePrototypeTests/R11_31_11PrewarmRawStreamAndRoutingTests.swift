import CryptoKit
import Foundation
import XCTest
@testable import DeviceCapturePrototype

// R11.31.11 Track B（P0/P1）：预热原始管道字节流解冻、退出后有界排空与
// `resolveRouting` 重 IO 离主线程。
//
// 覆盖（先红后绿）：
// 1. 真实 `PrewarmRestoreRunner` + fake shell helper（非 UTF-8、无尾换行、
//    混合 stdout/stderr）经 `PrewarmRestoreEngine` 跑完后，
//    `rawEvidence.status == .complete`，stdout/stderr/framework 三路字节与
//    真 `CryptoKit.SHA256` 逐字节一致；
// 2. 子进程派生后台孙进程继承 stdout/stderr 管道写端后主子进程退出，
//    runner 必须在有界时间（≤2.5s）内干净返回，绝不永久挂起；
// 3. `resolveRouting` 走预热路径仍严格执行 `verifyQuick`（篡改 bundle 必回退
//    官方），且 `verifyQuick` 在 `Task.detached` 中执行、不在主线程阻塞；
// 4. 外置预热包在 `PrewarmRestoreEngine` 持有共享读锁期间，并发删除被
//    跨进程文件锁拒绝。
//
// 全部离线：fake shell helper / 隔离临时根；不启动真实 helper，不接触设备，
// 不做任何真实 Restore，不挂载真实外置卷。

@MainActor
final class R11_31_11PrewarmRawStreamAndRoutingTests: XCTestCase {
    private var root: URL!
    private var savedDefaults: [String: Any] = [:]
    private var absentDefaultKeys: Set<String> = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "mra-r113111-track-b-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        PrewarmEngineRunRegistry.resetForTesting()
        ActiveOperationCoordinator.shared.resetForTesting()
    }

    override func tearDownWithError() throws {
        restoreSavedDefaults()
        PrewarmEngineRunRegistry.resetForTesting()
        ActiveOperationCoordinator.shared.resetForTesting()
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    // MARK: - 1. 真实 runner + fake shell helper：三路原始字节逐字节一致

    func testRealRunnerRawByteSeamKeepsExactBytesThroughEngine() async throws {
        let bundle = try makeBareBundle()
        let output = try makeSandbox("raw-stream-output")
        let helper = try makeRawByteHelper(
            outputDirectory: output,
            stdout: Self.rawStdoutFixture,
            stderr: Self.rawStderrFixture,
            frameworkLog: Self.rawFrameworkFixture)
        let runner = PrewarmRestoreRunner()
        XCTAssertTrue(
            conformsToRawByteSeam(runner),
            "PrewarmRestoreRunner 必须遵守 PrewarmRawByteEmitting（原始管道字节 seam）")
        let engine = PrewarmRestoreEngine(
            helperURL: helper,
            bundleURL: bundle,
            outputDirectory: output,
            targetCPID: 0x8112,
            targetBDID: 0x0028,
            expectedBuildManifestSHA256: "",
            runner: runner)

        let result = await engine.run(
            request: makeEngineRequest(outputDirectory: output),
            launchPermitted: { true },
            onUpdate: nil)

        XCTAssertEqual(
            result.rawEvidence.status, .complete,
            "三路原始证据必须完整："
                + "\(String(describing: result.rawEvidence.tailPartialReason))")
        XCTAssertTrue(result.rawEvidence.writeComplete)
        XCTAssertTrue(result.tailComplete)

        let stdoutURL = try XCTUnwrap(result.stdoutURL)
        let stderrURL = try XCTUnwrap(result.stderrURL)
        let frameworkURL = output.appendingPathComponent("framework.log")
        let stdout = try Data(contentsOf: stdoutURL)
        let stderr = try Data(contentsOf: stderrURL)
        let framework = try Data(contentsOf: frameworkURL)

        // 非 UTF-8 / 无尾换行 / 零字节全部逐字节保留，不裁剪、不补换行、不重编码。
        XCTAssertEqual(stdout, Self.rawStdoutFixture)
        XCTAssertEqual(stderr, Self.rawStderrFixture)
        XCTAssertEqual(framework, Self.rawFrameworkFixture)
        XCTAssertEqual(sha256Hex(stdout), sha256Hex(Self.rawStdoutFixture))
        XCTAssertEqual(sha256Hex(stderr), sha256Hex(Self.rawStderrFixture))
        XCTAssertEqual(sha256Hex(framework), sha256Hex(Self.rawFrameworkFixture))
        XCTAssertEqual(result.stdoutSHA256, sha256Hex(Self.rawStdoutFixture))
        XCTAssertEqual(result.stderrSHA256, sha256Hex(Self.rawStderrFixture))
        XCTAssertEqual(
            result.rawEvidence.stdoutBytes, Int64(Self.rawStdoutFixture.count))
        XCTAssertEqual(
            result.rawEvidence.stderrBytes, Int64(Self.rawStderrFixture.count))

        let verification = try XCTUnwrap(engine.lastRawEvidenceVerification)
        XCTAssertEqual(verification.source, .rawPipe)
        XCTAssertTrue(verification.isComplete)
        XCTAssertTrue(verification.stdout.verifiedOnDisk)
        XCTAssertTrue(verification.stderr.verifiedOnDisk)
        XCTAssertTrue(verification.framework.verifiedOnDisk)
        XCTAssertEqual(
            verification.stdout.sha256, sha256Hex(Self.rawStdoutFixture))
        XCTAssertEqual(
            verification.stderr.sha256, sha256Hex(Self.rawStderrFixture))
        XCTAssertEqual(
            verification.framework.sha256, sha256Hex(Self.rawFrameworkFixture))
        XCTAssertEqual(
            verification.stdout.byteCount, Int64(Self.rawStdoutFixture.count))
        XCTAssertEqual(
            verification.stderr.byteCount, Int64(Self.rawStderrFixture.count))
    }

    // MARK: - 2. 孙进程继承管道：runner 有界返回，绝不永久挂起

    func testRunnerBoundedReturnWhenGrandchildInheritsPipeWriters() async throws {
        let bundle = try makeBareBundle()
        let output = try makeSandbox("bounded-drain-output")
        // 主 shell 把 stdout/stderr 写端交给后台孙进程（sleep 4s）后自己立即退出。
        // 旧实现的 `readToEnd()` 会一直阻塞到孙进程退出。
        let helper = try makeFakeShellHelper(
            body: """
            ( /bin/sleep 4 ) &
            printf '%s\\n' '{"event":"restore_started","asyncResult":1}'
            exit 0
            """)
        let runner = PrewarmRestoreRunner()
        let clock = ContinuousClock()
        let started = clock.now
        let outcome = await runner.run(
            request: makeRunnerRequest(
                helper: helper,
                bundle: bundle,
                output: output,
                terminalTimeout: 10,
                drainTimeout: 1))
        let elapsed = started.duration(to: clock.now)

        XCTAssertLessThan(
            elapsed, .milliseconds(2500),
            "子进程已退出但孙进程继承管道写端时，runner 必须在有界时间内返回")
        XCTAssertNotEqual(outcome.status, .succeeded,
                          "只有 terminal Successful 才是成功")
        XCTAssertFalse(outcome.interrupted)
    }

    // MARK: - 3. resolveRouting：verifyQuick 离主线程 + 篡改必回退官方

    func testTamperedVerifiedBundleFallsBackToOfficialEvenWithDetachedVerify()
        async throws {
        configureRoutingDefaults()
        let fixture = try makeVerifiedRoutingFixture(label: "tampered")
        let coreURL = fixture.bundleURL.appendingPathComponent("Payload/Core.dmg")
        var tampered = try Data(contentsOf: coreURL)
        XCTAssertFalse(tampered.isEmpty)
        tampered[tampered.startIndex] = 0x7F
        try tampered.write(to: coreURL)

        let decision = await route(fixture: fixture)
        XCTAssertFalse(
            decision.usesPrewarm,
            "篡改后的预热包绝不能走预热通道：\(decision.cause)")
        guard case .quickVerifyFailed = decision.cause else {
            return XCTFail("期望 .quickVerifyFailed，实际 \(decision.cause)")
        }
        XCTAssertNil(decision.bundleURL)
        XCTAssertNotNil(decision.preStartFallbackReason)
    }

    func testVerifyQuickRunsOffMainActorWhileRouting() async throws {
        configureRoutingDefaults()
        let fixture = try makeVerifiedRoutingFixture(
            label: "off-main",
            buildManifestBytes: 64 * 1024 * 1024)

        // 预热门禁：先走一次路由，确认预热路径成立（并建立刷新签名基线）。
        let first = await route(fixture: fixture)
        XCTAssertTrue(
            first.usesPrewarm,
            "合法预热包必须命中预热通道：\(first.cause)")
        XCTAssertEqual(first.cause, .prewarmReady)

        // 直接同步调用 verifyQuick 的耗时，作为“若在主线程执行会卡住多久”的基线。
        let directClock = ContinuousClock()
        let directStarted = directClock.now
        let quick = PrewarmIntegrityChecker.verifyQuick(
            bundleURL: fixture.bundleURL, record: fixture.record)
        let directDuration = directStarted.duration(to: directClock.now)
        XCTAssertTrue(quick.isValid, quick.summary)
        let directMilliseconds =
            Double(directDuration.components.seconds) * 1000
            + Double(directDuration.components.attoseconds) / 1e15
        XCTAssertGreaterThan(
            directMilliseconds, 10,
            "夹具必须足够大，才能观测主线程是否被 verifyQuick 阻塞")

        let recorder = MainActorGapRecorder()
        let heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                recorder.beat()
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        defer { heartbeat.cancel() }
        var primed = false
        for _ in 0..<500 {
            if recorder.snapshot.beats >= 2 {
                primed = true
                break
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(primed, "主线程心跳必须先在测试内跑起来")

        let second = await route(fixture: fixture)
        // 等心跳恢复并记录“路由结束后”的第一个间隔；否则阻塞永远不会被观测。
        try? await Task.sleep(for: .milliseconds(40))
        heartbeat.cancel()
        _ = await heartbeat.value

        XCTAssertTrue(
            second.usesPrewarm,
            "合法预热包第二次路由仍必须命中：\(second.cause)")
        let snapshot = recorder.snapshot
        let threshold = max(15.0, directMilliseconds * 0.5)
        XCTAssertLessThan(
            snapshot.maximumGapMilliseconds, threshold,
            "verifyQuick 必须离开主线程（直接调用 \(directMilliseconds)ms，"
                + "路由期间主线程最大停顿 "
                + "\(snapshot.maximumGapMilliseconds)ms）")
    }

    func testVerifiedRoutingVerifyQuickIsDetachedFromMainActorSourceContract()
        throws {
        let source = try routingSourceText()
        let verifyOccurrences =
            source.components(separatedBy: "PrewarmIntegrityChecker.verifyQuick(")
                .count - 1
        XCTAssertEqual(
            verifyOccurrences, 1,
            "路由文件的 verifyQuick 调用点必须唯一且可审计")
        let call = try XCTUnwrap(
            source.range(of: "PrewarmIntegrityChecker.verifyQuick("),
            "找不到 verifyQuick 调用")
        let prefixStart = source.index(
            call.lowerBound, offsetBy: -600, limitedBy: source.startIndex)
            ?? source.startIndex
        let prefix = String(source[prefixStart..<call.lowerBound])
        XCTAssertTrue(
            prefix.contains("Task.detached(priority: .userInitiated)"),
            "verifyQuick 必须在 Task.detached(priority: .userInitiated) 中执行")
        XCTAssertTrue(prefix.contains("await"),
                      "verifyQuick 的 detached 结果必须被 await")

        let declaration = try XCTUnwrap(
            source.range(of: "private static func verifiedRoutingDecision("),
            "找不到 verifiedRoutingDecision 定义")
        let declarationPrefix = String(
            source[declaration.lowerBound...].prefix(600))
        XCTAssertTrue(
            declarationPrefix.contains("async -> PrewarmRoutingDecision"),
            "verifiedRoutingDecision 必须是 async，绝不能在 MainActor 同步执行 verifyQuick")

        let start = try XCTUnwrap(
            source.range(of: "static func resolveRouting("))
        let end = try XCTUnwrap(
            source.range(
                of: "static func hasBootabilityBundle",
                range: start.upperBound..<source.endIndex))
        let region = String(source[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(
            region.contains("PrewarmRoutingRefreshGate"),
            "resolveRouting 的快照刷新必须经过轻量签名门禁，不再无条件主线程扫盘")
        XCTAssertTrue(region.contains("manager.refreshAsync()"),
                      "冷启动/签名变化时仍需刷新入口（受门禁约束）")
        XCTAssertTrue(
            region.contains("Task.detached(priority: .userInitiated)"),
            "外置卷探测/刷新同样不得阻塞主线程")
        for required in [
            "verificationState(forIPSWAt:",
            "ExternalPrewarmStore.prepare(",
            "verifyLegacyRecordIfNeeded",
            "diagnostics: diagnostics",
        ] {
            XCTAssertTrue(region.contains(required),
                          "resolveRouting 区域缺少冻结契约入口：\(required)")
        }
    }

    // MARK: - 4. 外置包共享读锁期间，并发删除被跨进程锁拒绝

    func testExternalBundleSharedReadLockRejectsConcurrentDeletion()
        async throws {
        let internalRoot = try makeSandbox("lock-internal")
        let externalRoot = try makeSandbox("lock-external")
        let harness = RoutingExternalHarness(root: externalRoot)
        let bundleKey = "pm-" + String(repeating: "c", count: 64)
        let externalBundle = externalRoot.appendingPathComponent(
            bundleKey, isDirectory: true)
        let ipswURL = root.appendingPathComponent(
            "UniversalMac_27.1_26B131_Restore.ipsw")
        try Data(repeating: 0x44, count: 1024).write(to: ipswURL)
        let manifest = try writeRoutingBundle(
            at: externalBundle, bundleKey: bundleKey)
        var record = makeRoutingRecord(
            manifest: manifest, ipswPath: ipswURL.path)
        record.diskBytes = 0
        record.storageLocationKind = .externalVolume
        record.managedRoot = harness.descriptor
        try writeRoutingIndex(root: internalRoot, records: [record])

        var environment = PrewarmBundleEnvironment(rootURL: internalRoot)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        environment.volumeIsOnline = { _ in true }
        environment.externalRootStateProvider = { harness.state() }
        let manager = PrewarmBundleManager(environment: environment)

        let output = try makeSandbox("lock-output")
        let blockingRunner = BlockingPrewarmRunner()
        defer { blockingRunner.release() }
        let engine = PrewarmRestoreEngine(
            helperURL: try makeFakeShellHelper(body: "exit 0"),
            bundleURL: externalBundle,
            outputDirectory: output,
            targetCPID: 0x8112,
            targetBDID: 0x0028,
            expectedBuildManifestSHA256: record.buildManifestSHA256,
            runner: blockingRunner)
        let runTask = Task { () -> CfgutilRestoreRunResult in
            await engine.run(
                request: makeEngineRequest(outputDirectory: output),
                launchPermitted: { true },
                onUpdate: nil)
        }
        var hasStarted = false
        for _ in 0..<300 {
            if blockingRunner.hasStarted {
                hasStarted = true
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(hasStarted, "预热引擎必须已启动并持有共享读锁")

        // 引擎持有外部预热根的共享锁：同卷排他锁必须 fail-closed（flock 语义
        // 跨进程生效，另一个进程同样拿不到排他锁）。
        XCTAssertThrowsError(
            try PrewarmFileLock.acquire(
                at: PrewarmLockFiles.storeLockURL(rootURL: externalRoot),
                mode: .exclusive)
        ) { error in
            guard let lockError = error as? PrewarmLockError else {
                return XCTFail("期望 PrewarmLockError，实际 \(error)")
            }
            XCTAssertTrue(
                lockError.isBusy,
                "共享读锁期间排他锁必须报 busy，实际 \(lockError)")
        }

        let outcome = manager.removeWithOutcome(bundleKey: bundleKey)
        guard case .rejected(let reason) = outcome else {
            return XCTFail("共享读锁期间并发删除必须被拒绝，实际 \(outcome)")
        }
        XCTAssertTrue(
            reason.contains("正在使用中") || reason.contains("另一任务"),
            "拒绝原因必须说明读占用/锁占用，实际 \(reason)")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: externalBundle.path),
            "被锁拒绝时绝不能删除外置预热包")

        blockingRunner.release()
        _ = await runTask.value
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: externalBundle.path),
            "runner 结束后外置预热包仍必须存在（删除已被拒绝）")

        // 只持跨进程共享文件锁（模拟另一进程的读占用，不经过本进程 reader
        // 注册表）：删除必须由 flock 排他锁失败拒绝。
        let sharedLock = try PrewarmFileLock.acquire(
            at: PrewarmLockFiles.storeLockURL(rootURL: externalRoot),
            mode: .shared)
        defer { sharedLock.release() }
        let lockedOutcome = manager.removeWithOutcome(bundleKey: bundleKey)
        guard case .rejected(let lockReason) = lockedOutcome else {
            return XCTFail(
                "跨进程共享读锁期间删除必须被拒绝，实际 \(lockedOutcome)")
        }
        XCTAssertTrue(
            lockReason.contains("外置预热盘正被另一任务使用")
                || lockReason.contains("另一任务"),
            "flock 排他失败必须给出跨进程锁占用原因，实际 \(lockReason)")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: externalBundle.path),
            "跨进程锁拒绝时绝不能删除外置预热包")
    }

    // MARK: - 夹具：原始字节脚本

    /// 16 KB 非 UTF-8 前缀（含换行）+ 合法终态 JSONL + 无尾换行二进制尾巴。
    private static let rawStdoutFixture: Data = {
        var data = Data(repeating: 0x78, count: 16 * 1024)
        data.append(0x0A)
        let events = [
            #"{"event":"restore_started","asyncResult":1}"#,
            #"{"event":"terminal","status":"Successful","terminal":true}"#,
            #"{"event":"final","deviceResult":"success","terminal":true,"reason":"TERMINAL_OBSERVED"}"#,
        ]
        data.append(Data((events.joined(separator: "\n") + "\n").utf8))
        // 无尾换行的尾部：0x74 0x61 0x69 0x6C 0x80 0x81 0xFF
        data.append(contentsOf: [0x74, 0x61, 0x69, 0x6C, 0x80, 0x81, 0xFF])
        return data
    }()

    /// 非 UTF-8、含零字节、末尾无换行。
    private static let rawStderrFixture = Data(
        [0xE4, 0xB8, 0xAD, 0xFF, 0x00, 0x0A, 0x80])

    /// framework.log 原始二进制（含零字节、无尾换行）。
    private static let rawFrameworkFixture = Data(
        [0x46, 0x57, 0x00, 0xFF, 0xFE, 0x0A, 0x80, 0x81])

    private func makeRawByteHelper(
        outputDirectory: URL,
        stdout: Data,
        stderr: Data,
        frameworkLog: Data
    ) throws -> URL {
        let logPath = outputDirectory
            .appendingPathComponent("prewarm-helper.log").path
        var script = "#!/bin/sh\n"
        script += "printf '%b' '\(octalEscaped(stdout))'\n"
        script += "printf '%b' '\(octalEscaped(stderr))' 1>&2\n"
        script += "printf '%b' '\(octalEscaped(frameworkLog))' > "
        script += shellQuote(logPath) + "\n"
        // 写完立即退出：残余字节必须由 runner 退出后的有界排空零丢失地交付。
        script += "exit 0\n"
        let helper = root.appendingPathComponent(
            "raw-byte-helper-\(UUID().uuidString).sh")
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: helper.path)
        return helper
    }

    private func octalEscaped(_ data: Data) -> String {
        data.map { String(format: "\\%03o", $0) }.joined()
    }

    private func makeFakeShellHelper(body: String) throws -> URL {
        let script = "#!/bin/sh\n" + body + "\n"
        let helper = root.appendingPathComponent(
            "fake-helper-\(UUID().uuidString).sh")
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: helper.path)
        return helper
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - 夹具：runner / engine 请求

    private func makeBareBundle() throws -> URL {
        let bundle = root.appendingPathComponent(
            "bare-bundle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: bundle, withIntermediateDirectories: true)
        try Data("{}".utf8).write(
            to: bundle.appendingPathComponent("BuildManifest.plist"))
        return bundle
    }

    private func makeSandbox(_ label: String) throws -> URL {
        let url = root.appendingPathComponent(
            "\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeEngineRequest(outputDirectory: URL?) -> CfgutilRestoreRequest {
        CfgutilRestoreRequest(
            taskID: UUID(),
            executableURL: URL(fileURLWithPath: "/usr/bin/true"),
            targetECID: 1,
            canonicalECID: "0x0000000000000001",
            targetCPID: 0x8112,
            operation: .restore,
            outputDirectory: outputDirectory)
    }

    private func makeRunnerRequest(
        helper: URL,
        bundle: URL,
        output: URL,
        terminalTimeout: TimeInterval = 5,
        drainTimeout: TimeInterval = 2
    ) -> PrewarmRestoreRequest {
        PrewarmRestoreRequest(
            helperURL: helper,
            bundleURL: bundle,
            logURL: output.appendingPathComponent("prewarm-helper.log"),
            outputDirectoryURL: output,
            sessionSaltHex: String(repeating: "0", count: 32),
            expectedFingerprint: String(repeating: "a", count: 64),
            cpid: 0x8112,
            bdid: 0x0028,
            terminalTimeout: terminalTimeout,
            drainTimeout: drainTimeout,
            confirmErase: true)
    }

    // MARK: - 夹具：路由（verified 预热包）

    private struct RoutingFixture {
        let manager: PrewarmBundleManager
        let record: PrewarmBundleRecord
        let ipswURL: URL
        let bundleURL: URL
    }

    private func makeVerifiedRoutingFixture(
        label: String,
        buildManifestBytes: Int = 8 * 1024,
        verified: Bool = true
    ) throws -> RoutingFixture {
        let sandbox = try makeSandbox("routing-\(label)")
        let bundleKey = "pm-" + String(repeating: "b", count: 64)
        let bundleURL = sandbox.appendingPathComponent(
            bundleKey, isDirectory: true)
        let buildManifest = Data(repeating: 0x41, count: buildManifestBytes)
        try writeRoutingBundle(
            at: bundleURL,
            bundleKey: bundleKey,
            buildManifest: buildManifest)
        let ipswURL = sandbox.appendingPathComponent(
            "UniversalMac_27.1_26B131_Restore.ipsw")
        try Data(repeating: 0x42, count: 1024).write(to: ipswURL)
        let manifest = try PrewarmIntegrityChecker.readManifest(from: bundleURL)
        var record = makeRoutingRecord(manifest: manifest, ipswPath: ipswURL.path)
        record.directoryRestoreVerified = verified
        try writeRoutingIndex(root: sandbox, records: [record])
        let manager = makeRoutingManager(rootURL: sandbox)
        return RoutingFixture(
            manager: manager,
            record: record,
            ipswURL: ipswURL,
            bundleURL: bundleURL)
    }

    private func route(fixture: RoutingFixture) async -> PrewarmRoutingDecision {
        await PrewarmEngineRouting.resolveRouting(
            ipswURL: fixture.ipswURL,
            cpid: 0x8112,
            operation: .restore,
            isDeep: false,
            expectedBuildManifestSHA256: fixture.record.buildManifestSHA256,
            productVersion: "27.1",
            manager: fixture.manager)
    }

    private func makeRoutingManager(rootURL: URL) -> PrewarmBundleManager {
        var environment = PrewarmBundleEnvironment(rootURL: rootURL)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        environment.volumeIsOnline = { _ in true }
        return PrewarmBundleManager(environment: environment)
    }

    @discardableResult
    private func writeRoutingBundle(
        at bundleURL: URL,
        bundleKey: String,
        buildManifest: Data = Data(repeating: 0x41, count: 8 * 1024)
    ) throws -> PrewarmManifest {
        let fm = FileManager.default
        try fm.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        try buildManifest.write(
            to: bundleURL.appendingPathComponent("BuildManifest.plist"))
        let core = bundleURL.appendingPathComponent("Payload/Core.dmg")
        try fm.createDirectory(
            at: core.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 8192).write(to: core)
        let brain = bundleURL.appendingPathComponent(
            "BootabilityBundle/Restore/Bootability/BootabilityBrain.framework",
            isDirectory: true)
        try fm.createDirectory(at: brain, withIntermediateDirectories: true)
        let restorePlist: [String: Any] = ["RestoreBehavior": "Erase"]
        try PropertyListSerialization.data(
            fromPropertyList: restorePlist, format: .xml, options: 0)
            .write(to: bundleURL.appendingPathComponent(
                "BootabilityBundle/Restore/Restore.plist"))
        let scan = try PrewarmIntegrityChecker.scanBundle(at: bundleURL)
        let manifest = PrewarmManifest(
            schemaVersion: PrewarmIntegrityChecker.manifestSchemaVersion,
            bundleKey: bundleKey,
            sourceIPSWPath: bundleURL.path,
            sourceIPSPSize: 1024,
            sourceIPSWSHA256: String(repeating: "a", count: 64),
            sourceIPSWSampleDigest: "sample-digest",
            unpackDuration: 0,
            diskBytes: 0,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            buildManifestSHA256: scan.buildManifestSHA256,
            coreImageBaseline: scan.coreImageBaseline,
            entries: scan.entries)
        try PrewarmIntegrityChecker.writeManifest(manifest, to: bundleURL)
        return manifest
    }

    private func makeRoutingRecord(
        manifest: PrewarmManifest,
        ipswPath: String
    ) -> PrewarmBundleRecord {
        PrewarmBundleRecord(
            bundleKey: manifest.bundleKey,
            ipswPath: ipswPath,
            ipswSize: manifest.sourceIPSPSize,
            ipswSHA256: manifest.sourceIPSWSHA256,
            createdAt: manifest.createdAt,
            unpackDuration: manifest.unpackDuration,
            diskBytes: 0,
            buildManifestSHA256: manifest.buildManifestSHA256)
    }

    private func writeRoutingIndex(
        root: URL,
        records: [PrewarmBundleRecord]
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(records)
        let recordsObject = try JSONSerialization.jsonObject(with: encoded)
        let file: [String: Any] = [
            "schemaVersion": 1,
            "records": recordsObject,
        ]
        let data = try JSONSerialization.data(
            withJSONObject: file, options: [.sortedKeys])
        try data.write(
            to: root.appendingPathComponent("index.json"), options: .atomic)
    }

    // MARK: - UserDefaults 隔离

    private func configureRoutingDefaults() {
        setDefault(PrewarmEnginePreferences.enabledKey, true)
        setDefault("ui.forceOfficialCfgutilOnly", false)
        setDefault("ui.autoPrewarmOnRestore", false)
        setDefault(ExternalPrewarmPreferences.enabledKey, false)
        setDefault(ExternalPrewarmPreferences.rootPathKey, nil)
    }

    private func setDefault(_ key: String, _ value: Any?) {
        if savedDefaults[key] == nil,
           !absentDefaultKeys.contains(key) {
            if let existing = UserDefaults.standard.object(forKey: key) {
                savedDefaults[key] = existing
            } else {
                absentDefaultKeys.insert(key)
            }
        }
        if let value {
            UserDefaults.standard.set(value, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func restoreSavedDefaults() {
        for (key, value) in savedDefaults {
            UserDefaults.standard.set(value, forKey: key)
        }
        for key in absentDefaultKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
        savedDefaults = [:]
        absentDefaultKeys = []
    }

    // MARK: - 源码 / 摘要工具

    private func routingSourceText() throws -> String {
        let appRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // DeviceCapturePrototypeTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // App
        let sourceURL = appRoot.appendingPathComponent(
            "Sources/DeviceCapturePrototype/PrewarmEngineRouting.swift")
        return try String(contentsOf: sourceURL, encoding: .utf8)
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// 经 `Any` 做运行时协议一致性检查：这样 RED 阶段（runner 尚未实现 seam）
    /// 仍能编译，GREEN 阶段也不会触发“is 恒为真”的编译告警。
    private func conformsToRawByteSeam(_ object: Any) -> Bool {
        object is PrewarmRawByteEmitting
    }
}

// MARK: - 测试替身 / 观测器

/// 记录 MainActor 相邻两次心跳之间的最大间隔（毫秒）。
private final class MainActorGapRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var lastNanoseconds: UInt64?
    private var maximumGapMilliseconds: Double = 0
    private var beatCount = 0

    func beat() {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        if let last = lastNanoseconds, now > last {
            maximumGapMilliseconds = max(
                maximumGapMilliseconds,
                Double(now - last) / 1_000_000)
        }
        lastNanoseconds = now
        beatCount += 1
        lock.unlock()
    }

    var snapshot: (maximumGapMilliseconds: Double, beats: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (maximumGapMilliseconds, beatCount)
    }
}

/// 阻塞型 fake 执行器：进入 run 后一直等到测试显式 release，用于证明
/// `PrewarmRestoreEngine` 在 run 期间持有共享读锁。
private final class BlockingPrewarmRunner: PrewarmRestoreExecuting,
    @unchecked Sendable {
    var onLine: (@Sendable (String) -> Void)?
    var onProcessLaunched: (@Sendable () -> Void)?
    var onStderrLine: (@Sendable (String) -> Void)?

    private let lock = NSLock()
    private var started = false
    private let releaseSemaphore = DispatchSemaphore(value: 0)

    var hasStarted: Bool { hasStartedSync() }

    private func hasStartedSync() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return started
    }

    private func markStarted() {
        lock.lock()
        started = true
        lock.unlock()
    }

    func release() {
        releaseSemaphore.signal()
    }

    func run(request: PrewarmRestoreRequest) async -> PrewarmRestoreOutcome {
        onProcessLaunched?()
        markStarted()
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                self.releaseSemaphore.wait()
                continuation.resume()
            }
        }
        return PrewarmRestoreOutcome(
            status: .protocolError,
            fallbackSuggested: false,
            terminalStatus: nil,
            exitCode: 0,
            interrupted: false,
            malformedLineCount: 0,
            asyncRestoreStarted: false,
            bundleUnchanged: nil,
            diagnostics: ["FAKE_BOUNDED_LOCK_RUN"])
    }

    func terminateChild() {}
}

/// 外置受管根的固定注入状态（不挂载真实外置卷）。
private final class RoutingExternalHarness: @unchecked Sendable {
    let root: URL
    let volumeUUID = "R113111-TRACK-B-VOLUME-UUID"

    init(root: URL) {
        self.root = root
    }

    var descriptor: PrewarmManagedRootDescriptor {
        PrewarmManagedRootDescriptor(
            volumeUUID: volumeUUID,
            relativePath: root.lastPathComponent,
            displayName: "R11.31.11 外置预热盘")
    }

    var rootObject: ExternalPrewarmRoot {
        ExternalPrewarmRoot(
            url: root,
            filesystem: .apfs,
            mountPoint: root.deletingLastPathComponent().path,
            marker: ExternalPrewarmMarker(
                createdAt: Date(timeIntervalSince1970: 1),
                filesystem: .apfs),
            markerPath: ExternalPrewarmStore.markerURL(root).path)
    }

    func state() -> ExternalPrewarmManagedRootState {
        .active(root: rootObject, descriptor: descriptor)
    }
}
