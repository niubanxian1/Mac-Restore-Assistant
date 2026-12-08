import XCTest
@testable import DeviceCapturePrototype

/// R11.28：「重置刷机环境」四步服务的离线验证。
///
/// 全部用注入执行器，**不启动任何真实系统进程**：唯一触碰磁盘的用例是
/// `testLiveExecutorRemovesOnlyPrefixedCacheEntriesUnderCaches`，它只在临时目录里
/// 造文件，绝不碰真实的 `~/Library`。
final class ConfiguratorEnvironmentResetterTests: XCTestCase {

    // MARK: - Recording fake

    final class RecordingExecutor: ConfiguratorEnvironmentExecuting {
        enum Call: Equatable {
            case quit(bundleIdentifier: String)
            case agents([String], signal: String)
            case remove(prefix: String, directory: URL)
            case open(URL, activate: Bool)
        }

        private(set) var calls: [Call] = []
        var quitResult = true
        var agentReport = ConfiguratorAgentRestartReport()
        var removeCount = 0
        var openResult = true

        func quitApplication(bundleIdentifier: String, applicationURL: URL) async -> Bool {
            calls.append(.quit(bundleIdentifier: bundleIdentifier))
            return quitResult
        }

        func restartDiscoveryAgents(
            executableNames: [String],
            agentLabels: [String],
            signal: ConfiguratorResetSignal
        ) async -> ConfiguratorAgentRestartReport {
            calls.append(.agents(executableNames, signal: signal.rawValue))
            return agentReport
        }

        func removeCachedItems(prefix: String, in directory: URL) async -> Int {
            calls.append(.remove(prefix: prefix, directory: directory))
            return removeCount
        }

        func openApplication(_ url: URL, activate: Bool) async -> Bool {
            calls.append(.open(url, activate: activate))
            return openResult
        }
    }

    private let home = URL(fileURLWithPath: "/Users/mra-selftest")
    private var plan: ConfiguratorEnvironmentResetPlan {
        ConfiguratorEnvironmentResetPlanner.plan(homeDirectory: home)
    }

    // MARK: - 1. Plan shape: exactly four steps, fixed order

    func testPlanHasExactlyFourStepsInRequiredOrder() {
        XCTAssertEqual(plan.commands.count, 4,
                       "the reset must be exactly the four authorized steps")
        XCTAssertEqual(
            plan.stepsInOrder,
            [.quitConfigurator, .restartDiscoveryAgents,
             .clearConfiguratorCaches, .reopenConfigurator],
            "the four steps must run in the authorized order")
        XCTAssertEqual(ConfiguratorEnvironmentResetStep.allCases.count, 4)
    }

    // MARK: - 2. Plan targets: bundle id, the two agents, the cache, the app

    func testPlanTargetsAreExact() throws {
        guard case let .quitApplication(bundle, url) = plan.commands[0].action else {
            return XCTFail("step 1 must quit Apple Configurator")
        }
        XCTAssertEqual(bundle, "com.apple.configurator.ui")
        XCTAssertEqual(url.lastPathComponent, "Apple Configurator.app")

        guard case let .restartDiscoveryAgents(names, labels, signal) = plan.commands[1].action else {
            return XCTFail("step 2 must restart the discovery agents")
        }
        XCTAssertEqual(names, ["AMPDeviceDiscoveryAgent", "AMPDevicesAgent"])
        XCTAssertEqual(labels, ["com.apple.AMPDeviceDiscoveryAgent", "com.apple.AMPDevicesAgent"])
        XCTAssertEqual(signal, .terminate)

        guard case let .removeCachedItems(prefix, directory) = plan.commands[2].action else {
            return XCTFail("step 3 must clear Configurator caches")
        }
        XCTAssertEqual(prefix, "com.apple.AppleConfigurator",
                       "only the Owner-specified legacy prefix may be cleared")
        XCTAssertEqual(directory.standardizedFileURL.path,
                       home.appendingPathComponent("Library/Caches").standardizedFileURL.path)

        guard case let .openApplication(appURL, activate) = plan.commands[3].action else {
            return XCTFail("step 4 must reopen Apple Configurator")
        }
        XCTAssertEqual(appURL.lastPathComponent, "Apple Configurator.app")
        XCTAssertTrue(activate, "the reopened Configurator must be brought to the front")
    }

    // MARK: - 3. Allowlist: no sudo / usbd / stop signal / shell

    func testPlanNeverUsesSudoUsbdStopSignalOrShell() {
        XCTAssertEqual(ConfiguratorResetSignal.allCases, [.terminate],
                       "TERM must be the only signal this module can express")
        let rendered = plan.commands.map { "\($0.action)" }.joined(separator: "|")
        for forbidden in ["sudo", "usbd", "-STOP", "SIGKILL", "-9", "/bin/sh", "sh -c"] {
            XCTAssertFalse(rendered.localizedCaseInsensitiveContains(forbidden),
                           "plan must not reference \(forbidden)")
        }
    }

    // MARK: - 4. No Application Support deletion

    func testPlanNeverDeletesApplicationSupport() {
        XCTAssertFalse(plan.removalDirectories.isEmpty, "step 3 must have one removal directory")
        for directory in plan.removalDirectories {
            XCTAssertFalse(directory.path.contains("Application Support"),
                           "Application Support must never be a removal target")
        }
    }

    // MARK: - 4b. A hostile plan cannot reach Application Support

    func testPlanTargetingApplicationSupportIsRefusedBeforeAnyExecution() async {
        let executor = RecordingExecutor()
        let hostile = ConfiguratorEnvironmentResetPlan(commands: [
            ConfiguratorEnvironmentResetCommand(
                step: .quitConfigurator,
                action: .quitApplication(
                    bundleIdentifier: "com.apple.configurator.ui",
                    applicationURL: ConfiguratorEnvironmentResetPlanner.configuratorApplicationURL)),
            ConfiguratorEnvironmentResetCommand(
                step: .clearConfiguratorCaches,
                action: .removeCachedItems(
                    prefix: "com.apple.AppleConfigurator",
                    directory: home.appendingPathComponent(
                        "Library/Application Support/Apple/Apple Configurator"))),
        ])
        let resetter = ConfiguratorEnvironmentResetter(plan: hostile, executor: executor)

        let result = await resetter.reset()

        XCTAssertTrue(executor.calls.isEmpty,
                      "an unsafe removal target must be refused before any executor call")
        XCTAssertTrue(result.shortCircuited)
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.outcomes[.clearConfiguratorCaches],
                       ConfiguratorEnvironmentResetStepOutcome.failed(
                        "拒绝执行：清理目标位于 Application Support 内"))
    }

    // MARK: - 5. Executor call sequence mirrors the plan

    func testExecutorCallSequenceFollowsPlanOrder() async {
        let executor = RecordingExecutor()
        executor.agentReport = ConfiguratorAgentRestartReport(
            terminated: ["AMPDeviceDiscoveryAgent"],
            kickstarted: ["AMPDeviceDiscoveryAgent"],
            verifiedRunning: ["AMPDeviceDiscoveryAgent"],
            notRunningBefore: ["AMPDevicesAgent"])
        executor.removeCount = 2
        let resetter = ConfiguratorEnvironmentResetter(plan: plan, executor: executor)

        let result = await resetter.reset()

        // Guard the index access so a non-implemented resetter fails as ordinary
        // assertions instead of a fatal "Index out of range" that aborts the
        // whole test binary (and hides the other cases).
        guard executor.calls.count == 4 else {
            return XCTFail("reset must issue exactly 4 executor calls, got \(executor.calls.count): \(executor.calls)")
        }
        XCTAssertEqual(executor.calls[0], .quit(bundleIdentifier: "com.apple.configurator.ui"))
        if case let .agents(names, signal) = executor.calls[1] {
            XCTAssertEqual(names, ["AMPDeviceDiscoveryAgent", "AMPDevicesAgent"])
            XCTAssertEqual(signal, "TERM")
        } else {
            XCTFail("step 2 must call restartDiscoveryAgents")
        }
        if case let .remove(prefix, directory) = executor.calls[2] {
            XCTAssertEqual(prefix, "com.apple.AppleConfigurator")
            XCTAssertEqual(directory.standardizedFileURL.path,
                           home.appendingPathComponent("Library/Caches").standardizedFileURL.path)
        } else {
            XCTFail("step 3 must call removeCachedItems")
        }
        if case let .open(url, activate) = executor.calls[3] {
            XCTAssertEqual(url.lastPathComponent, "Apple Configurator.app")
            XCTAssertTrue(activate, "the reopen call must activate Configurator")
        } else {
            XCTFail("step 4 must call openApplication")
        }

        XCTAssertEqual(result.outcomes[.quitConfigurator], ConfiguratorEnvironmentResetStepOutcome.done)
        XCTAssertEqual(result.outcomes[.restartDiscoveryAgents], ConfiguratorEnvironmentResetStepOutcome.done)
        XCTAssertEqual(result.outcomes[.clearConfiguratorCaches], ConfiguratorEnvironmentResetStepOutcome.done)
        XCTAssertEqual(result.outcomes[.reopenConfigurator], ConfiguratorEnvironmentResetStepOutcome.done)
        XCTAssertTrue(result.succeeded)
        XCTAssertFalse(result.shortCircuited)
        XCTAssertEqual(result.message, "已刷新苹果设备识别并重启 Configurator")
    }

    // MARK: - 6. Quit failure short-circuits everything else

    func testQuitFailureShortCircuitsWithoutKillingOrDeleting() async {
        let executor = RecordingExecutor()
        executor.quitResult = false
        let resetter = ConfiguratorEnvironmentResetter(plan: plan, executor: executor)

        let result = await resetter.reset()

        XCTAssertEqual(executor.calls.count, 1,
                       "a hard quit failure must stop before the agents/cache/open")
        XCTAssertEqual(executor.calls[0], .quit(bundleIdentifier: "com.apple.configurator.ui"))
        XCTAssertTrue(result.shortCircuited)
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.outcomes[.quitConfigurator], ConfiguratorEnvironmentResetStepOutcome.failed("退出 Apple Configurator 失败"))
        XCTAssertNil(result.outcomes[.restartDiscoveryAgents])
        XCTAssertNil(result.outcomes[.clearConfiguratorCaches])
        XCTAssertNil(result.outcomes[.reopenConfigurator])
        XCTAssertNotEqual(result.message, "已刷新苹果设备识别并重启 Configurator",
                          "a failed reset must never report success")
    }

    // MARK: - 7. Nothing to clear is not a success claim

    func testCacheNoMatchReportsNothingToDo() async {
        let executor = RecordingExecutor()
        executor.removeCount = 0
        let resetter = ConfiguratorEnvironmentResetter(plan: plan, executor: executor)

        let result = await resetter.reset()

        XCTAssertEqual(result.outcomes[.clearConfiguratorCaches], ConfiguratorEnvironmentResetStepOutcome.nothingToDo,
                       "no matching cache must be reported as nothingToDo, not as cleanup")
        XCTAssertTrue(result.succeeded, "no cache to clear is not a failure")
    }

    // MARK: - 8. Live executor removes only prefixed entries, under Caches only

    func testLiveExecutorRemovesOnlyPrefixedCacheEntriesUnderCaches() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("mra-env-reset-\(UUID().uuidString)")
        let caches = root.appendingPathComponent("Library/Caches")
        let support = root.appendingPathComponent("Library/Application Support/Apple/Apple Configurator")
        try fileManager.createDirectory(at: caches, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }

        let owned = caches.appendingPathComponent("com.apple.AppleConfiguratorTest1")
        let unrelated = caches.appendingPathComponent("unrelated.keep")
        let supportFixture = support.appendingPathComponent("keep.fixture")
        try Data("x".utf8).write(to: owned)
        try Data("x".utf8).write(to: unrelated)
        try Data("x".utf8).write(to: supportFixture)

        let executor = LiveConfiguratorEnvironmentExecutor()
        let removed = await executor.removeCachedItems(
            prefix: "com.apple.AppleConfigurator", in: caches)

        XCTAssertEqual(removed, 1, "only the owned cache entry may be removed")
        XCTAssertFalse(fileManager.fileExists(atPath: owned.path))
        XCTAssertTrue(fileManager.fileExists(atPath: unrelated.path),
                      "an unrelated cache entry must survive")
        XCTAssertTrue(fileManager.fileExists(atPath: supportFixture.path),
                      "Application Support content must survive untouched")
    }

    // MARK: - 9. Agents that were never running are a no-op

    func testNotRunningAgentsAreANoOp() async {
        let executor = RecordingExecutor()
        executor.agentReport = ConfiguratorAgentRestartReport(
            notRunningBefore: ["AMPDeviceDiscoveryAgent", "AMPDevicesAgent"])
        let resetter = ConfiguratorEnvironmentResetter(plan: plan, executor: executor)

        let result = await resetter.reset()

        XCTAssertTrue(executor.agentReport.succeeded)
        XCTAssertTrue(result.succeeded, "agents that were not running must not fail the reset")
        XCTAssertNotEqual(result.outcomes[.restartDiscoveryAgents], ConfiguratorEnvironmentResetStepOutcome.failed("代理未在运行"))
    }

    // MARK: - 10. An agent that cannot be verified running fails the step

    func testUnverifiedAgentRestartFailsTheStepAndTheReset() async {
        let executor = RecordingExecutor()
        executor.agentReport = ConfiguratorAgentRestartReport(
            terminated: ["AMPDeviceDiscoveryAgent"],
            kickstarted: ["AMPDeviceDiscoveryAgent"],
            failed: ["AMPDeviceDiscoveryAgent"])
        let resetter = ConfiguratorEnvironmentResetter(plan: plan, executor: executor)

        let result = await resetter.reset()

        XCTAssertEqual(result.outcomes[.restartDiscoveryAgents],
                       ConfiguratorEnvironmentResetStepOutcome.failed("AMPDeviceDiscoveryAgent 未能确认重新运行"))
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.message, "重置刷机环境失败：请重试或手动重启 Apple Configurator")
        XCTAssertEqual(executor.calls.count, 4,
                       "later steps still run so the user is not left half-reset without feedback")
    }

    // MARK: - 11. Source guard: the new kill path is scanned and stays clean

    func testSourceFileContainsNoForbiddenPrimitives() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let repoRoot = testFile
            .deletingLastPathComponent()   // DeviceCapturePrototypeTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // App
            .deletingLastPathComponent()   // repo root
        let source = repoRoot
            .appendingPathComponent("App/Sources/DeviceCapturePrototype/ConfiguratorEnvironmentResetter.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        for forbidden in ["sudo", "killall -STOP", "-STOP usbd", "SIGKILL"] {
            XCTAssertFalse(text.contains(forbidden),
                           "ConfiguratorEnvironmentResetter.swift must not contain \(forbidden)")
        }
        XCTAssertTrue(text.contains("ConfiguratorResetSignal"),
                      "the term/kill surface must stay an explicit enum")
    }
}
