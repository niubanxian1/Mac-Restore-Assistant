import Foundation
import XCTest
import RestoreLogEngine
@testable import DeviceCapturePrototype

/// R11.32A4 Track 2：Core 生命周期、Configurator 15s、RLM 观察器与刷机收尾异步化。
///
/// 全部用例都是**真实行为断言**：用真实 `/bin/sh` 子进程 / 可阻塞替身制造
/// 「慢操作」，验证慢操作未释放时主线程仍能处理下一次事件，以及异步窗口内
/// 旧结果零发布、错误目标零启动、终态不被迟到快照覆盖。
@MainActor
final class R11_32A4Track2CoreLifecycleTests: XCTestCase {

    private func temporaryDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R1132A4T2-\(label)-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }

    private func waitUntil(
        timeoutSeconds: Double = 5,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    // =========================================================================
    // MARK: - 1. 深度助手探测：父端截止时间 + 双管道排空 + 单次完成
    // =========================================================================

    func testDeepHelperProbeStopsSilentChildAtParentDeadline() async {
        // 子进程完全沉默（sleep 30），父端 0.6s 独立截止时间必须生效。
        let started = Date()
        let outcome = await DeepHelperProbe.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "sleep 30"],
            deadline: 0.6)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(outcome.completed, "超时也必须给出确定结论（单次完成）")
        XCTAssertTrue(outcome.timedOut, "沉默子进程必须由父端截止时间终止")
        XCTAssertLessThan(elapsed, 5.0, "父端截止时间失效：等待了 \(elapsed)s")
        XCTAssertFalse(outcome.launchFailed)
    }

    func testDeepHelperProbeKeepsMainThreadResponsiveWhileChildSleeps() async {
        var ticks = 0
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                ticks += 1
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        let outcome = await DeepHelperProbe.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "sleep 30"],
            deadline: 0.7)
        ticker.cancel()
        XCTAssertTrue(outcome.timedOut)
        XCTAssertGreaterThanOrEqual(
            ticks, 1,
            "探测期间主线程必须可应答（否则再次出现彩虹圈）")
    }

    func testDeepHelperProbeDrainsBothPipesWithBoundedOutput() async {
        // stdout 与 stderr 各写 400KB（远超 256KB 上限）：必须并发排空 + 截断，
        // 否则管道写满会让子进程背压卡死。
        let script = """
        i=0
        while [ $i -lt 400 ]; do
          printf '%01024d' 0
          printf '%01024d' 0 >&2
          i=$((i+1))
        done
        exit 0
        """
        let started = Date()
        let outcome = await DeepHelperProbe.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script],
            deadline: 10.0)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(outcome.completed)
        XCTAssertFalse(outcome.timedOut,
                       "双管道并发排空后不应超时；超时说明 stderr 背压把子进程卡死")
        XCTAssertEqual(outcome.exitCode, 0)
        XCTAssertTrue(outcome.outputTruncated, "超过上限必须标记截断")
        XCTAssertLessThanOrEqual(
            outcome.stdout.utf8.count, DeepHelperProbe.outputLimit,
            "stdout 保留字节必须受上限约束")
        XCTAssertLessThan(elapsed, 10.0)
    }

    // =========================================================================
    // MARK: - 2. Configurator：15s 同步等待 / 慢 pgrep 离开主线程 + 防重入
    // =========================================================================

    /// 模拟 `openApplication` 内部最长 15s 的信号量等待（由测试闸门控制释放）。
    private final class GatedConfiguratorExecutor: ConfiguratorProcessExecuting,
                                                  @unchecked Sendable {
        let openGate = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var openCalls = 0
        private var quitCalls = 0
        private var running = false

        var openCount: Int { lock.lock(); defer { lock.unlock() }; return openCalls }
        var quitCount: Int { lock.lock(); defer { lock.unlock() }; return quitCalls }

        func isRunning(processName: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return running
        }
        func quit(processName: String) throws {
            lock.lock(); quitCalls += 1; running = false; lock.unlock()
        }
        func waitForTermination(
            processName: String, timeout: TimeInterval
        ) async -> Bool { true }
        func openApplication(at url: URL) throws {
            lock.lock(); openCalls += 1; lock.unlock()
            // 模拟慢打开：只有测试闸门释放或 15s 级超时才返回。
            _ = openGate.wait(timeout: .now() + 15)
        }
        func waitUntilRunning(
            processName: String, timeout: TimeInterval
        ) async -> Bool { true }
        func bringToFront(processName: String) throws {}
    }

    /// 同步 `pgrep` 阻塞 2s 的替身：用来验证它被搬到了后台。
    private final class SlowProbeConfiguratorExecutor: ConfiguratorProcessExecuting,
                                                       @unchecked Sendable {
        func isRunning(processName: String) -> Bool {
            Thread.sleep(forTimeInterval: 2)
            return false
        }
        func quit(processName: String) throws {}
        func waitForTermination(
            processName: String, timeout: TimeInterval
        ) async -> Bool { true }
        func openApplication(at url: URL) throws {}
        func waitUntilRunning(
            processName: String, timeout: TimeInterval
        ) async -> Bool { true }
        func bringToFront(processName: String) throws {}
    }

    private func makeConfiguratorModel(
        executor: ConfiguratorProcessExecuting,
        root: URL
    ) -> ConfiguratorResetModel {
        let model = ConfiguratorResetModel(
            home: root,
            appURL: URL(fileURLWithPath: "/Applications/Apple Configurator.app"),
            executor: executor,
            simulationOnly: true)
        model.panelChoice = .reopenOnly
        model.unknownTransactionProvider = { false }
        return model
    }

    func testConfiguratorDelayedOpenKeepsMainThreadResponsiveAndDoesNotDuplicate() async throws {
        let root = try temporaryDirectory("configurator")
        let executor = GatedConfiguratorExecutor()
        let model = makeConfiguratorModel(executor: executor, root: root)
        model.openApplicationTimeout = 5

        var ticks = 0
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                ticks += 1
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        let action = Task { @MainActor in await model.executeSelectedPanelAction() }
        let opened = await waitUntil(timeoutSeconds: 3) {
            executor.openCount == 1
        }
        // 闸门仍保持阻塞：给主线程一个可观测窗口再撤掉 ticker，
        // 否则 openCount 置 1 可能只需一个调度周期，ticks 采样过短。
        if opened {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        ticker.cancel()
        XCTAssertTrue(opened, "慢打开必须已经在后台真正开始")
        XCTAssertTrue(model.isBusy, "慢打开进行期间模型应保持忙碌")
        XCTAssertGreaterThanOrEqual(ticks, 1, "慢打开期间主线程必须可应答")

        // 延迟窗口内重复点击：防重入，不得启动第二次打开/退出。
        await model.executeSelectedPanelAction()
        XCTAssertEqual(executor.openCount, 1, "重复点击不得启动第二次打开")
        XCTAssertEqual(executor.quitCount, 0, "重复点击不得再发一次退出")

        executor.openGate.signal()
        _ = await action.value
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(executor.openCount, 1)
    }

    func testConfiguratorSlowProcessProbeHitsBackgroundDeadline() async throws {
        let root = try temporaryDirectory("configurator-slow")
        let executor = SlowProbeConfiguratorExecutor()
        let model = makeConfiguratorModel(executor: executor, root: root)
        model.processProbeTimeout = 0.25

        let started = Date()
        await model.executeSelectedPanelAction()
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 1.5,
                          "慢 pgrep 必须在后台截止，主线程不得同步等待 2s")
        XCTAssertTrue(
            model.stepResults.contains {
                $0.name == "退出" && $0.status == .failure
            },
            "后台探测超时必须显式记为失败步骤，不得静默")
    }

    // =========================================================================
    // MARK: - 3. RLM 观察器：stop 有界、不阻塞；快照未知/过期延后兜底
    // =========================================================================

    private func makeTERMIgnoringMonitor(
        terminateWaitTimeout: TimeInterval
    ) -> RestoreStartMonitor {
        var config = RestoreStartMonitor.Config()
        config.executableURL = URL(fileURLWithPath: "/bin/sh")
        config.argumentsOverride = ["-c", "trap '' TERM; sleep 30"]
        let monitor = RestoreStartMonitor(
            config: config,
            onStart: { _ in },
            onFailure: { _ in })
        monitor.terminateWaitTimeout = terminateWaitTimeout
        return monitor
    }

    func testRestoreStartMonitorStopIsBoundedWhenChildIgnoresTERM() async throws {
        let monitor = makeTERMIgnoringMonitor(terminateWaitTimeout: 0.3)
        try monitor.start()
        XCTAssertTrue(monitor.isRunning)
        let started = Date()
        monitor.stop()
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertFalse(monitor.isRunning, "stop 后绝不能仍判定在跑")
        XCTAssertLessThan(
            elapsed, 3.0,
            "stop() 必须有限等待（TERM→宽限→KILL）；无界 waitUntilExit 会卡死调用线程")
    }

    func testRestoreStartMonitorStopOffMainKeepsMainThreadResponsive() async throws {
        let monitor = makeTERMIgnoringMonitor(terminateWaitTimeout: 0.6)
        try monitor.start()
        var ticks = 0
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                ticks += 1
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        // 用 MainActor 轮询而不是 XCTestExpectation：后者的等待实现会
        // 抢占/嵌套主线程执行器，导致 @MainActor ticker 采样不足（假失败）。
        var stopFinished = false
        DispatchQueue.global(qos: .utility).async {
            monitor.stop()
            DispatchQueue.main.async { stopFinished = true }
        }
        let completed = await waitUntil(timeoutSeconds: 6) { stopFinished }
        ticker.cancel()
        XCTAssertTrue(completed, "后台 stop 必须在 6s 内完成")
        XCTAssertGreaterThanOrEqual(
            ticks, 1,
            "TERM 后有限等待必须发生在后台，主线程期间仍可应答")
        XCTAssertFalse(monitor.isRunning)
    }

    func testRestoreEndWatcherDelaysFallbackWhenFactsStaleUnknownOrMismatched() {
        let base = Date(timeIntervalSince1970: 1_770_000_000)
        var clock = base
        var facts: RestoreEndFacts? = RestoreEndFacts(
            deviceStillInDFU: false,
            configuratorRunning: false,
            sampledAt: base.addingTimeInterval(-120),
            sessionToken: 7)
        var ended: [RestoreEndReason] = []
        let watcher = RestoreEndWatcher(
            config: RestoreEndWatcher.Config(
                silenceThresholdSeconds: 1,
                fallbackCheckIntervalSeconds: 60,
                factsMaxAgeSeconds: 10),
            now: { clock },
            deviceStillInDFU: {
                XCTFail("有事实快照时不得回退到需要跳主线程的探针")
                return true
            },
            configuratorRunning: {
                XCTFail("有事实快照时不得回退到需要跳主线程的探针")
                return true
            },
            onEnd: { ended.append($0) },
            factsProvider: { facts },
            expectedSessionToken: 7)
        clock = base.addingTimeInterval(5) // 日志静默 5s > 阈值 1s

        XCTAssertFalse(watcher.evaluateFallback(),
                       "过期快照必须延后静默终态判定，不得提前归档")
        XCTAssertTrue(ended.isEmpty)

        facts = nil
        XCTAssertFalse(watcher.evaluateFallback(),
                       "快照未知必须延后判定")

        facts = RestoreEndFacts(
            deviceStillInDFU: false,
            configuratorRunning: false,
            sampledAt: clock,
            sessionToken: 8)
        XCTAssertFalse(watcher.evaluateFallback(),
                       "会话身份不匹配的旧快照必须被拒绝")

        facts = RestoreEndFacts(
            deviceStillInDFU: false,
            configuratorRunning: false,
            sampledAt: clock,
            sessionToken: 7)
        XCTAssertTrue(watcher.evaluateFallback(),
                      "新鲜且身份匹配的事实应允许静默兜底")
        XCTAssertEqual(ended, [.silenceFallback])
        XCTAssertFalse(watcher.evaluateFallback(), "结束回调只允许一次")
        XCTAssertEqual(ended.count, 1)
    }

    // =========================================================================
    // MARK: - 4. cfgutil：按 attempt 合并高频更新，迟到快照不覆盖终态
    // =========================================================================

    func testCfgutilCoalescerPublishesLatestFrameAndSealsTerminal() async {
        var published: [String] = []
        let coalescer = CfgutilAttemptUpdateCoalescer(
            attemptID: UUID()) { snapshot in
                published.append(snapshot.stepText)
            }
        for index in 0..<50 {
            var frame = RestoreOutputSnapshot()
            frame.stepText = "frame-\(index)"
            coalescer.submit(frame)
        }
        var terminal = RestoreOutputSnapshot()
        terminal.stepText = "terminal"
        coalescer.finish(terminal)
        var late = RestoreOutputSnapshot()
        late.stepText = "late-after-terminal"
        coalescer.submit(late)

        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(published.last, "terminal", "权威终态必须最后发布")
        XCTAssertFalse(published.contains("late-after-terminal"),
                       "终态封板后迟到快照必须零发布")
        XCTAssertEqual(published.filter { $0 == "terminal" }.count, 1,
                       "终态只允许发布一次")
        XCTAssertLessThan(published.count, 50,
                          "高频帧必须被合并，而不是逐帧发布")
    }

    // =========================================================================
    // MARK: - 5. Helper 异步重测：合并在飞请求、只发布最新有效代次
    // =========================================================================

    private final class SlowCountingHelperIO: HelperEnvironmentIO, @unchecked Sendable {
        var files: [String: (sha: String, team: String?, signature: String)] = [:]
        var launchctl = ""
        var socketIsListening = false
        var macos = "macOS 27.3"
        var arch = "arm64"
        var minOS = "27.2"
        private let lock = NSLock()
        private var shaCalls = 0

        var shaCallCount: Int {
            lock.lock(); defer { lock.unlock() }
            return shaCalls
        }

        func fileExists(at url: URL) -> Bool { files[url.path] != nil }
        func sha256(of url: URL) throws -> String {
            lock.lock(); shaCalls += 1; lock.unlock()
            // 模拟真实 shasum 子进程耗时：制造并发窗口。
            Thread.sleep(forTimeInterval: 0.2)
            guard let file = files[url.path] else {
                throw NSError(domain: "slow-io", code: 1)
            }
            return file.sha
        }
        func teamIdentifier(of url: URL) -> String? { files[url.path]?.team }
        func codesignVerify(of url: URL) -> String {
            files[url.path]?.signature ?? "未验证"
        }
        func launchctlPrint(label: String) -> String { launchctl }
        func socketListening(at url: URL) -> Bool { socketIsListening }
        func macosVersion() -> String { macos }
        func architecture() -> String { arch }
        func appMinOS() -> String { minOS }
    }

    private func makeHelperDestinations(root: URL) -> HelperDestinations {
        HelperDestinations(
            helper: root.appendingPathComponent("helper"),
            backend: root.appendingPathComponent("backend"),
            plist: root.appendingPathComponent("plist"),
            socket: root.appendingPathComponent("sock"),
            logDirectory: root.appendingPathComponent("logs", isDirectory: true),
            packageDirectory: root)
    }

    func testHelperRedetectAsyncMergesInFlightAndPublishesLatestGeneration() async throws {
        let root = try temporaryDirectory("helper-redetect")
        let destinations = makeHelperDestinations(root: root)
        let io = SlowCountingHelperIO()
        io.files = [
            destinations.helper.path: (
                KnownHelperManifest.expectedCurrentHelperSHA256,
                "6NFD357KL3", "签名有效"),
            destinations.backend.path: (
                KnownHelperManifest.expectedCurrentBackendSHA256,
                "6NFD357KL3", "签名有效"),
            destinations.plist.path: (
                KnownHelperManifest.expectedCurrentPlistSHA256,
                nil, "N/A"),
        ]
        io.launchctl = "state = running\npid = 123"
        io.socketIsListening = true
        let model = HelperEnvironmentModel(
            destinations: destinations,
            io: io,
            executor: nil,
            requireExecutor: false)

        async let first = model.redetectAsync()
        async let second = model.redetectAsync()
        let firstSnapshot = await first
        let secondSnapshot = await second

        XCTAssertEqual(
            io.shaCallCount, 3,
            "并发重测必须合并为一次在飞探测（3 个受管文件各一次 sha），实际 \(io.shaCallCount)")
        XCTAssertEqual(model.snapshot.kind, .currentHealthy)
        XCTAssertEqual(firstSnapshot.kind, .currentHealthy)
        XCTAssertEqual(secondSnapshot.kind, .currentHealthy)
        XCTAssertEqual(
            model.redetectGeneration, 1,
            "合并在飞请求不应额外推进代次")
    }

    // =========================================================================
    // MARK: - 6. 历史枚举后台化 + 宿主型号内存态读取
    // =========================================================================

    func testDeepRestoreHistoryBackgroundRefreshPublishesRecords() async throws {
        let root = try temporaryDirectory("history")
        let sessionID = "sess-\(UUID().uuidString.prefix(8))"
        let sessionDirectory = root.appendingPathComponent(
            sessionID, isDirectory: true)
        try FileManager.default.createDirectory(
            at: sessionDirectory, withIntermediateDirectories: true)
        try Data("{}".utf8).write(
            to: sessionDirectory.appendingPathComponent("session.json"))
        try Data("{}".utf8).write(
            to: sessionDirectory.appendingPathComponent("session-result.json"))

        let store = DeepRestoreHistoryStore()
        store.refreshInBackground(root: root)
        let published = await waitUntil(timeoutSeconds: 5) {
            store.records.count == 1
        }
        XCTAssertTrue(published, "后台历史刷新必须发布扫描结果")
        XCTAssertEqual(store.records.first?.id, sessionID)
    }

    func testBuiltInCalibrationHostModelUsesInMemorySysctl() throws {
        let model = BuiltInCalibration.currentHostModel()
        XCTAssertFalse(model.isEmpty)
        XCTAssertNotEqual(model, "unknown",
                          "真实 Mac 上 hw.model 必须可读；失败回退才允许 unknown")

        // 与系统真实 sysctl 交叉核对，证明内存态读取语义未变。
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/sysctl")
        process.arguments = ["-n", "hw.model"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        let expected = String(
            data: pipe.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        XCTAssertEqual(model, expected)
    }
    // =========================================================================
    // MARK: - 7. B 机 IPSW 复核：后台重读 + 异步窗口内完整复核（fail-closed）
    // =========================================================================

    func testSecondaryIPSWReadOffMainKeepsMainThreadResponsive() async {
        var ticks = 0
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                ticks += 1
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        let reader: (URL) throws -> IPSWMetadataReadResult = { _ in
            // 模拟慢盘上的 BuildManifest 重读（真实实现要扫 zip 中央目录 + 读 member）。
            Thread.sleep(forTimeInterval: 0.5)
            return IPSWMetadataReadResult(
                validity: .valid,
                metadata: IPSWMetadata(
                    productTypes: ["Mac16,8"],
                    identities: [],
                    productVersion: "15.6",
                    productBuild: "24G90"),
                error: nil)
        }
        let result = await SecondaryIPSWAdmission.readOffMain(
            reader: reader,
            url: URL(fileURLWithPath: "/tmp/r11-32a4-b.ipsw"))
        ticker.cancel()
        XCTAssertNotNil(result, "后台重读必须返回结果")
        XCTAssertGreaterThanOrEqual(
            ticks, 1,
            "B 机 manifest 后台重读期间主线程必须可应答（不得彩虹圈）")
    }

    private func makeSecondaryFingerprint(
        identity: IPSWFileIdentity?,
        targetPort: String? = "port-b",
        connectionGeneration: UInt64 = 3,
        primaryStage: PendingRestoreAttemptStage = .readyToLaunch,
        rlmOwnership: RestoreRLMOwnership = .notRequested,
        rlmStatus: RestoreRLMLogStatus = .notRequested,
        operationRaw: String = RestoreOperation.restore.rawValue,
        draftManifest: String = "manifest-a",
        draftFileUnchanged: Bool = true
    ) -> SecondaryIPSWAdmissionFingerprint {
        SecondaryIPSWAdmissionFingerprint(
            primaryAttemptID: UUID(
                uuidString: "11111111-1111-1111-1111-111111111111")!,
            primaryStageRaw: primaryStage.rawValue,
            primaryTargetECID: "00AABBCCDDEEFF00",
            primaryRLMOwnershipRaw: rlmOwnership.rawValue,
            primaryRLMStatusRaw: rlmStatus.rawValue,
            primaryRLMRawLogPath: nil,
            targetID: "target-b",
            targetECID: "0011223344556677",
            targetPortKey: targetPort,
            targetConnectionGeneration: connectionGeneration,
            operationRaw: operationRaw,
            draftIPSWPath: "/tmp/b.ipsw",
            draftFileIdentity: identity,
            draftManifest: draftManifest,
            draftFileUnchanged: draftFileUnchanged)
    }

    func testSecondaryAdmissionRejectsChangedWorldAndAcceptsOnlyVerifiedIPSW() {
        let expectedIdentity = IPSWFileIdentity(
            canonicalRealpath: "/tmp/b.ipsw",
            dev: 1,
            ino: 2,
            sizeBytes: 3_000_000_000,
            mtimeNs: 100,
            ctimeNs: 200,
            buildManifestSHA256: "manifest-a")
        let before = makeSecondaryFingerprint(identity: expectedIdentity)
        let metadata = IPSWMetadata(
            productTypes: ["Mac16,8"],
            identities: [],
            productVersion: "15.6",
            productBuild: "24G90")
        let goodReread = IPSWMetadataReadResult(
            validity: .valid,
            metadata: metadata,
            error: nil,
            fileIdentity: expectedIdentity,
            buildManifestSHA256: "manifest-a")

        XCTAssertNil(
            SecondaryIPSWAdmission.rejectionReason(
                before: before, after: before, reread: goodReread),
            "快照未变 + 重读内容一致时必须放行")

        // B 拔插 / 换端口 / 连接代次变化：异步窗口内旧结果零登记。
        XCTAssertNotNil(SecondaryIPSWAdmission.rejectionReason(
            before: before,
            after: makeSecondaryFingerprint(
                identity: expectedIdentity, targetPort: "port-c"),
            reread: goodReread), "换端口必须拒绝")
        XCTAssertNotNil(SecondaryIPSWAdmission.rejectionReason(
            before: before,
            after: makeSecondaryFingerprint(
                identity: expectedIdentity, connectionGeneration: 4),
            reread: goodReread), "连接代次变化必须拒绝")

        // 换 IPSW / 磁盘文件变化：草稿身份、manifest、未变标记任一变化都拒绝。
        let changedIdentity = IPSWFileIdentity(
            canonicalRealpath: "/tmp/b.ipsw",
            dev: 1,
            ino: 2,
            sizeBytes: 3_000_000_000,
            mtimeNs: 999,
            ctimeNs: 200,
            buildManifestSHA256: "manifest-a")
        XCTAssertNotNil(SecondaryIPSWAdmission.rejectionReason(
            before: before,
            after: makeSecondaryFingerprint(identity: changedIdentity),
            reread: goodReread), "草稿文件身份（mtime）变化必须拒绝")
        XCTAssertNotNil(SecondaryIPSWAdmission.rejectionReason(
            before: before,
            after: makeSecondaryFingerprint(
                identity: expectedIdentity, draftFileUnchanged: false),
            reread: goodReread), "草稿磁盘未变标记失效必须拒绝")
        XCTAssertNotNil(SecondaryIPSWAdmission.rejectionReason(
            before: before,
            after: makeSecondaryFingerprint(
                identity: expectedIdentity, draftManifest: "manifest-b"),
            reread: goodReread), "草稿 manifest 变化必须拒绝")

        // A 阶段推进 / RLM 状态变化：异步窗口后同样拒绝（不登记 B）。
        XCTAssertNotNil(SecondaryIPSWAdmission.rejectionReason(
            before: before,
            after: makeSecondaryFingerprint(
                identity: expectedIdentity, primaryStage: .processRunning),
            reread: goodReread), "A 阶段变化必须拒绝")
        XCTAssertNotNil(SecondaryIPSWAdmission.rejectionReason(
            before: before,
            after: makeSecondaryFingerprint(
                identity: expectedIdentity, rlmOwnership: .restoreOwned),
            reread: goodReread), "A 的 RLM 独占状态变化必须拒绝")

        // 后台重读结果本身也必须复核：换 manifest / 无效 / 读失败一律拒绝。
        XCTAssertNotNil(SecondaryIPSWAdmission.rejectionReason(
            before: before,
            after: before,
            reread: IPSWMetadataReadResult(
                validity: .valid,
                metadata: metadata,
                error: nil,
                fileIdentity: expectedIdentity,
                buildManifestSHA256: "manifest-b")),
            "重读 manifest 与冻结值不一致必须拒绝")
        XCTAssertNotNil(SecondaryIPSWAdmission.rejectionReason(
            before: before,
            after: before,
            reread: IPSWMetadataReadResult(
                validity: .invalid,
                metadata: nil,
                error: "invalid",
                fileIdentity: expectedIdentity,
                buildManifestSHA256: "manifest-a")),
            "重读内容无效必须拒绝")
        XCTAssertNotNil(SecondaryIPSWAdmission.rejectionReason(
            before: before, after: before, reread: nil),
            "重读失败必须拒绝")
        XCTAssertNotNil(SecondaryIPSWAdmission.rejectionReason(
            before: makeSecondaryFingerprint(
                identity: expectedIdentity, draftManifest: ""),
            after: makeSecondaryFingerprint(
                identity: expectedIdentity, draftManifest: ""),
            reread: goodReread), "空 BuildManifest 身份必须拒绝")
    }

}
