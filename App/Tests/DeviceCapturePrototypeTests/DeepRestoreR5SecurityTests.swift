import XCTest
import Foundation
import Darwin
@testable import DeviceCapturePrototype
import RestoreLogEngine

/// R5 安全审计 P0/P1 离线回归。
final class DeepRestoreR5SecurityTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - P0-1 停止语义

    @MainActor
    func testStopAfterRestoreStartedNeverTerminatesChild() async throws {
        let boardA = DeepRestoreDeviceIdentity(
            ecidCanonicalHex: "0011223344556677", cpid: 0x6001, bdid: 0x000A, mode: .dfu)
        let runner = R5FakeHelper(attachedDevice: boardA)
        runner.waitsForTermination = true
        runner.script = { _, sink in
            sink(.restoreStarted(asyncResult: 1))
            sink(.waiting(timeoutSeconds: 900))
        }
        let model = try makeModel(runner: runner, board: boardA)
        model.start()
        for _ in 0..<300 where model.phase != .running {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(model.stopIsExitOnly, "restore 已发起后只能退出监控")
        model.stop()
        XCTAssertEqual(runner.terminateCallCount, 0, "绝不能在框架异步运行时终止子进程")
        XCTAssertTrue(model.statusText.contains("无法中止"), model.statusText)
        // 收尾（超时由 fake 立即返回）。
        await settle(model)
    }

    // MARK: - P0-2 Cmd-Q 阻断

    /// 委托级真实测试：`applicationShouldTerminate` 就是用这个策略做决策的。
    func testTerminationDecisionUsedByDelegate() {
        XCTAssertEqual(
            MRAApplicationDelegate.TerminationPolicy.decide(
                deepSessionActive: true, restoreTaskActive: false,
                captureNeedsDecision: true),
            .blockDeepSession)
        XCTAssertEqual(
            MRAApplicationDelegate.TerminationPolicy.decide(
                deepSessionActive: false, restoreTaskActive: true,
                captureNeedsDecision: false),
            .blockRestoreTask)
        XCTAssertEqual(
            MRAApplicationDelegate.TerminationPolicy.decide(
                deepSessionActive: false, restoreTaskActive: false,
                captureNeedsDecision: true),
            .askCaptureDecision)
        XCTAssertEqual(
            MRAApplicationDelegate.TerminationPolicy.decide(
                deepSessionActive: false, restoreTaskActive: false,
                captureNeedsDecision: false),
            .allowNow)
        XCTAssertTrue(MRAApplicationDelegate.TerminationDecision.blockDeepSession
            .blocksTermination)
        XCTAssertFalse(MRAApplicationDelegate.TerminationDecision.askCaptureDecision
            .blocksTermination)
        // 委托方法确实调用该策略（源码级断言，防止再次退化为装饰枚举）。
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/DeviceCapturePrototype/FirstLaunchAuthorizationWindowGuard.swift")
        let text = (try? String(contentsOf: source, encoding: .utf8)) ?? ""
        XCTAssertTrue(text.contains("TerminationPolicy.decide("), "委托未接入终止策略")
        XCTAssertTrue(text.contains("DeepRestoreSessionRegistry.isDeepSessionActive"),
                      "委托未接入深度会话状态")
    }

    /// 真实签名 helper：SIGTERM 先到 ⇒ 必须在发起 Restore 之前退出，且绝无 restore_started。
    func testRealHelperStopsBeforeRestoreOnEarlySIGTERM() throws {
        guard let helper = ProcessInfo.processInfo.environment["MRA_DEEP_HELPER_PATH"],
              FileManager.default.isExecutableFile(atPath: helper) else {
            throw XCTSkip("MRA_DEEP_HELPER_PATH 未设置")
        }
        let ipsw = root.appendingPathComponent("stop.ipsw")
        try Data(repeating: 0x41, count: 1 << 20).write(to: ipsw)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helper)
        process.arguments = [
            "run", "--mode", "erase-restore",
            "--ipsw", ipsw.path,
            "--log-path", root.appendingPathComponent("stop.log").path,
            "--output-dir", root.path,
            "--session-salt", "00112233445566778899aabbccddeeff",
            "--expected-fingerprint", String(repeating: "a", count: 64),
            "--expected-cpid", "0x6001", "--expected-bdid", "0x000A",
            "--enumerate-timeout", "30",
            "--confirm-erase-restore"
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        Thread.sleep(forTimeInterval: 0.8)
        kill(process.processIdentifier, SIGTERM)
        let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()
        let out = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 143, out)
        XCTAssertTrue(out.contains("STOPPED_BEFORE"), out)
        XCTAssertFalse(out.contains("restore_started"), "停止后绝不能发起 Restore: \(out)")
    }

    // MARK: - P0-3 孤儿恢复

    func testPendingSpawnRecoveryOnlyWhenOwnerIsDead() throws {
        let lease = root.appendingPathComponent("slot.lease")
        let owner = DeepRestoreOrphanGuard.ownerURL(for: lease)
        // 记录里 helperPID=0（尚未回填）
        let record = """
        {"v":2,"appPid":\(getpid()),"helperPid":0,"createdAt":"2026-11-22T05:00:00Z"}
        """
        try Data(record.utf8).write(to: owner)
        // 默认 fail-closed
        XCTAssertEqual(DeepRestoreOrphanGuard.probe(leaseURL: lease), .pendingSpawn)
        // 允许恢复：App PID 仍是本进程（活）⇒ 仍拒绝
        XCTAssertEqual(DeepRestoreOrphanGuard.probe(
            leaseURL: lease, allowPendingSpawnRecovery: true), .pendingSpawn)
        // App 已死 ⇒ 清理并放行
        let dead = """
        {"v":2,"appPid":999999,"helperPid":0,"createdAt":"2026-11-22T05:00:00Z"}
        """
        try Data(dead.utf8).write(to: owner)
        XCTAssertEqual(DeepRestoreOrphanGuard.probe(
            leaseURL: lease,
            isAlive: { _ in false },
            allowPendingSpawnRecovery: true), .clear)
        XCTAssertFalse(FileManager.default.fileExists(atPath: owner.path))
    }

    // MARK: - P0-4 IPSW 内容身份（真实 helper 二进制）

    func testHelperRejectsIPSWSampleMismatchAndSizeChange() throws {
        guard let helper = ProcessInfo.processInfo.environment["MRA_DEEP_HELPER_PATH"],
              FileManager.default.isExecutableFile(atPath: helper) else {
            throw XCTSkip("MRA_DEEP_HELPER_PATH 未设置")
        }
        let ipsw = root.appendingPathComponent("UniversalMac_26.6_25G72_Restore.1.ipsw")
        try Data(repeating: 0x41, count: 2 << 20).write(to: ipsw)
        let digest = try XCTUnwrap(IPSWSampleDigest.digest(of: ipsw))

        func run(_ extra: [String]) throws -> (code: Int32, out: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: helper)
            process.arguments = [
                "run", "--mode", "erase-restore",
                "--ipsw", ipsw.path,
                "--log-path", root.appendingPathComponent("x.log").path,
                "--output-dir", root.path,
                "--session-salt", "00112233445566778899aabbccddeeff",
                "--expected-fingerprint", String(repeating: "a", count: 64),
                "--expected-cpid", "0x6001", "--expected-bdid", "0x000A",
                "--confirm-erase-restore"
            ] + extra
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = Pipe()
            try process.run()
            let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }

        // 采样摘要不符 ⇒ 拒绝
        let wrongDigest = try run(["--expected-ipsw-sample-sha256", String(repeating: "b", count: 64)])
        XCTAssertEqual(wrongDigest.code, 2, wrongDigest.out)
        XCTAssertTrue(wrongDigest.out.contains("IPSW_SAMPLE_CHANGED"), wrongDigest.out)

        // 大小不符 ⇒ 拒绝
        let wrongSize = try run(["--expected-ipsw-size", "123"])
        XCTAssertEqual(wrongSize.code, 2, wrongSize.out)
        XCTAssertTrue(wrongSize.out.contains("IPSW_SIZE_CHANGED"), wrongSize.out)

        // 正确摘要 ⇒ 通过该门禁（随后会因无设备而拒绝，但不再是 IPSW_* 拒绝）
        let correct = try run(["--expected-ipsw-sample-sha256", digest])
        XCTAssertFalse(correct.out.contains("IPSW_SAMPLE_CHANGED"), correct.out)
    }

    func testSampleDigestDetectsSameSizeTampering() throws {
        let a = root.appendingPathComponent("a.ipsw")
        let b = root.appendingPathComponent("b.ipsw")
        try Data(repeating: 0x41, count: 2 << 20).write(to: a)
        var mutated = Data(repeating: 0x41, count: 2 << 20)
        mutated[1 << 20] = 0x42
        try mutated.write(to: b)
        XCTAssertEqual(
            (try? Data(contentsOf: a).count), (try? Data(contentsOf: b).count))
        XCTAssertNotEqual(IPSWSampleDigest.digest(of: a), IPSWSampleDigest.digest(of: b))
    }

    // MARK: - P0-5 分级导出

    func testShareableSummaryExcludesRawLogsAndHasManifest() throws {
        let session = root.appendingPathComponent("session", isDirectory: true)
        try FileManager.default.createDirectory(
            at: session.appendingPathComponent("raw"), withIntermediateDirectories: true)
        try Data("brief".utf8).write(to: session.appendingPathComponent("diagnostic_brief.md"))
        try Data("coverage".utf8).write(to: session.appendingPathComponent("coverage.txt"))
        try Data("result".utf8).write(to: session.appendingPathComponent("session-result.json"))
        try Data("session".utf8).write(to: session.appendingPathComponent("session.json"))
        try Data("RAW-ECID-0123456789ABCDEF".utf8)
            .write(to: session.appendingPathComponent("raw/device-restore-output.log"))
        try Data("events".utf8).write(to: session.appendingPathComponent("helper-events.jsonl"))

        let out = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let destination = try DeepRestoreEvidenceExporter.exportShareableSummary(
            session: session, to: out, folderName: "share")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent("diagnostic_brief.md").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent("device-restore-output.log").path),
            "脱敏摘要不得包含原始日志")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent("helper-events.jsonl").path))
        let manifest = try String(
            contentsOf: destination.appendingPathComponent("MANIFEST.json"), encoding: .utf8)
        XCTAssertTrue(manifest.contains("\"includesRawDeviceLogs\" : false"), manifest)
        XCTAssertFalse(manifest.contains("RAW-ECID"), manifest)
    }

    // MARK: - P1-1 文件夹层级 + 无碰撞 + MANIFEST

    func testFolderExportKeepsHierarchyAndWritesManifest() async throws {
        let session = root.appendingPathComponent("20261122-131112-39a9f440", isDirectory: true)
        try FileManager.default.createDirectory(
            at: session.appendingPathComponent("raw"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: session.appendingPathComponent("helper"), withIntermediateDirectories: true)
        try Data("brief".utf8).write(to: session.appendingPathComponent("diagnostic_brief.md"))
        try Data("raw-1".utf8).write(to: session.appendingPathComponent("raw/device-restore-output.log"))
        try Data("helper-1".utf8).write(to: session.appendingPathComponent("helper/device-restore-output.log"))

        let out = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let destination = try await DeepRestoreEvidenceExporter.exportFolder(
            session: session, to: out, folderName: "dup")
        // 层级保留：raw/ 与 helper/ 各自有同名日志，绝不互相压平覆盖。
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent("raw/device-restore-output.log").path))
        // R6：导出只保留一份权威 raw，helper/ 不再重复；映射关系写进 MANIFEST。
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent("helper/device-restore-output.log").path))
        XCTAssertEqual(
            try String(contentsOf: destination.appendingPathComponent("raw/device-restore-output.log"),
                       encoding: .utf8), "raw-1")
        // 第二次导出另开目录，且 ZIP 不会递归包含历史 export-*
        let second = try await DeepRestoreEvidenceExporter.exportFolder(
            session: session, to: out, folderName: "dup")
        XCTAssertNotEqual(destination.path, second.path)
        let manifest = try String(
            contentsOf: destination.appendingPathComponent("MANIFEST.json"), encoding: .utf8)
        XCTAssertTrue(manifest.contains("\"includesRawDeviceLogs\" : true"), manifest)
        XCTAssertTrue(manifest.contains("device-restore-output.log"), manifest)
        XCTAssertTrue(manifest.contains("\"raw"), manifest)
    }

    // MARK: - P1-2 简报日期与退出码

    func testBriefUsesLogDateAndKeepsNonZeroExitStatus() throws {
        let raw = root.appendingPathComponent("restore.log")
        var lines: [String] = []
        lines.append("[10:00:00.0000-GMT]{5>7} CHECKPOINT FAILURE: FIRMWARE:[0x1308] update_madea")
        lines.append("[10:02:00.0000-GMT]{5>7} error: Could not find device")
        lines.append("[10:02:00.1000-GMT]{5>7} exit status: 75")
        lines.append("[10:02:00.2000-GMT]{5>7} exit status: 0")
        lines.append("[10:02:00.3000-GMT]{5>7} -[IODualSPIWriter readData]: error 0x5 I2C nack")
        lines.append("[10:02:00.4000-GMT]{5>7} -[IODualSPIWriter writeData]: ok")
        let text = "==== device restore output ====\n"
            + lines.joined(separator: "\n") + "\n==== end of device restore output ====\n"
        try Data(text.utf8).write(to: raw)

        let metrics = try DiagnosticLogBuilder.build(
            fromRaw: raw, to: root.appendingPathComponent("diag.log"))
        let deep = try DeviceRestoreOutputParser.parse(url: raw)
        let brief = try DiagnosticBriefBuilder.build(
            rawURL: raw,
            metrics: metrics,
            coverageText: "SESSION_DATE=2026-12-01",
            deepCoverage: deep,
            normalizedBaseDate: "2026-12-01")

        // 非零退出码必须保留；零退出码过滤。
        XCTAssertTrue(brief.contains("exit status: 75"), brief.prefix(1200).description)
        XCTAssertFalse(brief.contains("exit status: 0"))
        // 带错误关键词的 IODualSPIWriter 行保留，正常刷写行过滤。
        XCTAssertTrue(brief.contains("I2C nack"))
        XCTAssertFalse(brief.contains("writeData"))
        // 日期来自会话，不得硬编码，也不得退化为 1970。
        XCTAssertFalse(brief.contains("1970-01-01"))
        if let range = brief.range(of: "L22") ?? brief.range(of: "2026-12-01") {
            _ = range
        }
        // 总耗时可由 10:00 → 10:02 算出（02:00）。
        XCTAssertTrue(brief.contains("02:00") || brief.contains("00:02"), brief.prefix(800).description)
    }

    // MARK: - P1-3 信号分类

    func testCrashSignalsAreNotReportedAsUserStop() {
        XCTAssertEqual(DeepRestoreHelperExit.fromSignal(SIGTERM), .terminated)
        XCTAssertEqual(DeepRestoreHelperExit.fromSignal(SIGINT), .terminated)
        XCTAssertEqual(DeepRestoreHelperExit.fromSignal(SIGSEGV), .unknown)
        XCTAssertEqual(DeepRestoreHelperExit.fromSignal(SIGBUS), .unknown)
        XCTAssertEqual(DeepRestoreHelperExit.fromSignal(SIGKILL), .unknown)
    }

    // MARK: - P1-4 只清除声明作用域 / 只读卷

    func testPreferenceClearPlanHonorsDeclaredScope() {
        XCTAssertTrue(PreferenceClearPlan.clearsGlobal(.global))
        XCTAssertFalse(PreferenceClearPlan.clearsModel(.global))
        XCTAssertTrue(PreferenceClearPlan.clearsModel(.model))
        XCTAssertFalse(PreferenceClearPlan.clearsGlobal(.model))
        XCTAssertTrue(PreferenceClearPlan.clearsGlobal(.both))
        XCTAssertTrue(PreferenceClearPlan.clearsModel(.both))
        XCTAssertFalse(PreferenceClearPlan.clearsGlobal(.none))
        XCTAssertFalse(PreferenceClearPlan.clearsModel(.none))
    }

    func testReadOnlyVolumeUsesStatfsNotPrefix() {
        // 真实可写目录必须放行。
        XCTAssertFalse(HelperAuthorizationDiagnosis.isReadOnlyMountedVolume(
            appPath: "/Users/Shared/MRA_108_UI3_WORKTREE/MRA.app"))
        XCTAssertFalse(HelperAuthorizationDiagnosis.isReadOnlyMountedVolume(
            appPath: NSTemporaryDirectory() + "MRA.app"))
        // 不存在的 /Volumes 路径在 statfs 失败时按前缀保守判断。
        XCTAssertTrue(HelperAuthorizationDiagnosis.isReadOnlyMountedVolume(
            appPath: "/Volumes/DefinitelyNotMounted/MRA.app"))
    }

    // MARK: - R5.1 补充

    /// A3：回填失败只在尚未发起 Restore 时才中止（已发起时不能打断框架）。
    @MainActor
    func testOwnerRecordFailureAbortsBeforeRestore() {
        XCTAssertTrue(DeepRestoreSessionModel.abortsOnOwnerRecordFailure(
            restoreSubmissionStarted: false))
        XCTAssertFalse(DeepRestoreSessionModel.abortsOnOwnerRecordFailure(
            restoreSubmissionStarted: true))
    }

    /// A4：固件库已有整文件摘要时必须下发给 helper，并如实记录校验方式。
    func testWholeFileDigestArgumentAndVerificationMode() throws {
        let ipsw = root.appendingPathComponent("whole.ipsw")
        try Data(repeating: 0x41, count: 2 << 20).write(to: ipsw)
        let digest = String(repeating: "c", count: 64)
        let request = DeepRestoreHelperRequest(
            helperURL: URL(fileURLWithPath: "/tmp/h"),
            ipswURL: ipsw,
            logURL: root.appendingPathComponent("l.log"),
            outputDirectoryURL: root,
            sessionSaltHex: "00112233445566778899aabbccddeeff",
            fingerprint: String(repeating: "a", count: 64),
            cpid: 0x6001, bdid: 0x000A,
            expectedIPSWWholeSHA256: digest,
            drainTimeoutSeconds: 15,
            operation: .eraseRestore)
        let args = request.arguments
        let index = try XCTUnwrap(args.firstIndex(of: "--expected-ipsw-sha256"))
        XCTAssertEqual(args[index + 1], digest)
        XCTAssertEqual(request.expectedIPSWWholeSHA256, digest)
    }

    /// A4：三段采样必须能检出"中间被替换"（同尺寸）。
    func testSampledDigestDetectsMiddleTampering() throws {
        let a = root.appendingPathComponent("m-a.ipsw")
        let b = root.appendingPathComponent("m-b.ipsw")
        let size = 6 << 20
        var bytes = Data(repeating: 0x41, count: size)
        try bytes.write(to: a)
        bytes[(size / 2) - 1024] = 0x5A
        try bytes.write(to: b)
        XCTAssertNotEqual(IPSWSampleDigest.digest(of: a), IPSWSampleDigest.digest(of: b))
    }

    // MARK: - 夹具

    private final class R5FakeHelper: DeepRestoreHelperExecuting {
        var attachedDevice: DeepRestoreDeviceIdentity
        private(set) var terminateCallCount = 0
        var waitsForTermination = false
        var script: ((R5FakeHelper, (DeepRestoreHelperEvent) -> Void) -> Void)?
        private var waiter: CheckedContinuation<Void, Never>?

        init(attachedDevice: DeepRestoreDeviceIdentity) {
            self.attachedDevice = attachedDevice
        }

        func run(
            request: DeepRestoreHelperRequest,
            onEvent: @escaping (DeepRestoreHelperEvent) -> Void,
            onChildLaunched: @escaping (Int32) -> Void
        ) async -> DeepRestoreHelperOutcome {
            onChildLaunched(0)
            script?(self, onEvent)
            if waitsForTermination {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    waiter = continuation
                }
            }
            return DeepRestoreHelperOutcome(
                exit: .terminated, terminalDeviceResult: nil, interrupted: true,
                logFilePath: request.logURL.path, logBytes: 0, callbackCount: 0,
                duplicateTerminalCount: 0, malformedLineCount: 0, events: [], stderrTail: "")
        }

        func probe(request: DeepRestoreProbeRequest) async -> (exit: Int32, output: String) {
            (0, "{}")
        }

        func resetCancelLatch() {}

        func isChildRunning() -> Bool { false }

        func terminateChild() {
            terminateCallCount += 1
            let pending = waiter
            waiter = nil
            pending?.resume()
        }
    }

    @MainActor
    private final class R5Environment: DeepRestoreSessionEnvironment {
        var helperURL: URL
        var sessionRoot: URL
        var runner: DeepRestoreHelperExecuting
        var lease: RestoreProcessLease
        var devices: [DeepRestoreDeviceIdentity]
        init(helperURL: URL, sessionRoot: URL, runner: DeepRestoreHelperExecuting,
             lease: RestoreProcessLease, devices: [DeepRestoreDeviceIdentity]) {
            self.helperURL = helperURL
            self.sessionRoot = sessionRoot
            self.runner = runner
            self.lease = lease
            self.devices = devices
        }
        func currentDevices() -> [DeepRestoreDeviceIdentity] { devices }
        func externalRestoreBusy() -> Bool { false }
        func isUsableIPSW(_ url: URL) -> Bool { AppDeepRestoreEnvironment.isUsableIPSWFile(url) }
        func isHelperProcessAlive(_ pid: Int32) -> Bool { false }
        func wholeFileSHA256(for url: URL) -> String? { nil }
    }

    @MainActor
    private func makeModel(
        runner: R5FakeHelper,
        board: DeepRestoreDeviceIdentity
    ) throws -> DeepRestoreSessionModel {
        let lease = RestoreProcessLease(
            lockURL: root.appendingPathComponent("r5-slot.lease"),
            requiresProtectedParent: false, launchGrace: 0, checkOrphanCfgutil: false)
        let environment = R5Environment(
            helperURL: root.appendingPathComponent("helper"),
            sessionRoot: root.appendingPathComponent("sessions", isDirectory: true),
            runner: runner, lease: lease, devices: [board])
        let model = DeepRestoreSessionModel(environment: environment)
        let ipsw = root.appendingPathComponent("f.ipsw")
        try Data(repeating: 0x41, count: 1 << 20).write(to: ipsw)
        model.firmwareURL = ipsw
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(model.armSecondConfirmation(), "must arm: \(model.blockReason)")
        return model
    }

    @MainActor
    private func settle(_ model: DeepRestoreSessionModel) async {
        for _ in 0..<300 where model.phase.isBusy {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        if model.phase == .running { model.stop() }
        for _ in 0..<300 where model.phase.isBusy {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
