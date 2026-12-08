import Foundation
import AppKit

/// R11.28：「重置刷机环境」——**纯用户态、完全免管理员密码**的四步刷新。
///
/// 只允许这四件事，且顺序固定：
/// 1. 正常退出 Apple Configurator；
/// 2. 温和重启用户态 `AMPDeviceDiscoveryAgent` / `AMPDevicesAgent`（只发 `TERM`）；
/// 3. 只清理 `~/Library/Caches/com.apple.AppleConfigurator*`；
/// 4. 重新打开并置顶 Apple Configurator。
///
/// 明确**不做**（结构性禁止，不是靠约定，也不靠注释里写一遍）：
/// - 不使用任何提权（root）命令；
/// - 不暂停、不停止 USB 守护进程（本模块只能发终止信号，见 `ConfiguratorResetSignal`）；
/// - 不删除 `~/Library/Application Support/Apple/...` 用户数据；
/// - 不触碰冻结 helper。
///
/// 设计要点：计划（`ConfiguratorEnvironmentResetPlan`）是纯值类型，不含进程/磁盘/时钟，
/// 因此可以用注入的执行器在 100% 离线的单测里验证**顺序、目标、允许清单**，
/// 而不需要启动任何真实系统进程。
enum ConfiguratorEnvironmentResetStep: String, CaseIterable, Equatable, Sendable {
    case quitConfigurator
    case restartDiscoveryAgents
    case clearConfiguratorCaches
    case reopenConfigurator

    /// Chinese source string, translated through `L10n.t`.
    var title: String {
        switch self {
        case .quitConfigurator: return "退出 Apple Configurator"
        case .restartDiscoveryAgents: return "温和重启苹果设备识别代理"
        case .clearConfiguratorCaches: return "清理 Configurator 缓存"
        case .reopenConfigurator: return "重新打开并置顶 Configurator"
        }
    }
}

/// The only signal this module may ever send. There is deliberately no `stop`
/// or `kill` case, so "never pause usbd" is structural rather than a convention.
enum ConfiguratorResetSignal: String, CaseIterable, Equatable, Sendable {
    case terminate = "TERM"
}

enum ConfiguratorEnvironmentResetAction: Equatable, Sendable {
    case quitApplication(bundleIdentifier: String, applicationURL: URL)
    case restartDiscoveryAgents(
        executableNames: [String],
        agentLabels: [String],
        signal: ConfiguratorResetSignal)
    case removeCachedItems(prefix: String, directory: URL)
    case openApplication(URL, activate: Bool)
}

struct ConfiguratorEnvironmentResetCommand: Equatable, Sendable {
    let step: ConfiguratorEnvironmentResetStep
    let action: ConfiguratorEnvironmentResetAction
}

struct ConfiguratorEnvironmentResetPlan: Equatable, Sendable {
    let commands: [ConfiguratorEnvironmentResetCommand]

    /// Steps in the order they appear, de-duplicated.
    var stepsInOrder: [ConfiguratorEnvironmentResetStep] {
        var seen = Set<ConfiguratorEnvironmentResetStep>()
        var ordered: [ConfiguratorEnvironmentResetStep] = []
        for command in commands where !seen.contains(command.step) {
            seen.insert(command.step)
            ordered.append(command.step)
        }
        return ordered
    }

    /// Deletion targets only; used by tests and by the safety scan.
    var removalDirectories: [URL] {
        commands.compactMap { command in
            if case let .removeCachedItems(_, directory) = command.action { return directory }
            return nil
        }
    }
}

enum ConfiguratorEnvironmentResetPlanner {
    static let configuratorBundleIdentifier = "com.apple.configurator.ui"
    static let configuratorApplicationURL =
        URL(fileURLWithPath: "/Applications/Apple Configurator.app")
    static let discoveryAgentExecutables = ["AMPDeviceDiscoveryAgent", "AMPDevicesAgent"]
    static let discoveryAgentLabels = [
        "com.apple.AMPDeviceDiscoveryAgent",
        "com.apple.AMPDevicesAgent",
    ]
    /// Owner-specified prefix. It is the legacy Configurator cache name; on this
    /// host it currently matches nothing, which is reported as `.nothingToDo`
    /// rather than as fake success.
    static let cachePrefix = "com.apple.AppleConfigurator"

    static func plan(
        homeDirectory: URL,
        configuratorURL: URL = configuratorApplicationURL
    ) -> ConfiguratorEnvironmentResetPlan {
        let caches = homeDirectory.appendingPathComponent("Library/Caches", isDirectory: true)
        return ConfiguratorEnvironmentResetPlan(commands: [
            ConfiguratorEnvironmentResetCommand(
                step: .quitConfigurator,
                action: .quitApplication(
                    bundleIdentifier: configuratorBundleIdentifier,
                    applicationURL: configuratorURL)),
            ConfiguratorEnvironmentResetCommand(
                step: .restartDiscoveryAgents,
                action: .restartDiscoveryAgents(
                    executableNames: discoveryAgentExecutables,
                    agentLabels: discoveryAgentLabels,
                    signal: .terminate)),
            ConfiguratorEnvironmentResetCommand(
                step: .clearConfiguratorCaches,
                action: .removeCachedItems(prefix: cachePrefix, directory: caches)),
            ConfiguratorEnvironmentResetCommand(
                step: .reopenConfigurator,
                action: .openApplication(configuratorURL, activate: true)),
        ])
    }
}

/// What actually happened to the Apple device-discovery agents.
struct ConfiguratorAgentRestartReport: Equatable, Sendable {
    var terminated: [String] = []
    var kickstarted: [String] = []
    var verifiedRunning: [String] = []
    /// Agents that were not running before the reset. Not running is a no-op,
    /// never a failure.
    var notRunningBefore: [String] = []
    /// Agents we tried to bring back but could not observe running again.
    var failed: [String] = []
    var signal: String = ConfiguratorResetSignal.terminate.rawValue
    var succeeded: Bool { failed.isEmpty }
}

protocol ConfiguratorEnvironmentExecuting: AnyObject {
    func quitApplication(bundleIdentifier: String, applicationURL: URL) async -> Bool
    func restartDiscoveryAgents(
        executableNames: [String],
        agentLabels: [String],
        signal: ConfiguratorResetSignal) async -> ConfiguratorAgentRestartReport
    /// Removes directory entries in `directory` whose name starts with `prefix`.
    /// Returns how many entries were removed.
    func removeCachedItems(prefix: String, in directory: URL) async -> Int
    func openApplication(_ url: URL, activate: Bool) async -> Bool
}

enum ConfiguratorEnvironmentResetStepOutcome: Equatable, Sendable {
    case done
    case nothingToDo
    case skipped(String)
    case failed(String)
}

struct ConfiguratorEnvironmentResetResult: Equatable, Sendable {
    var outcomes: [ConfiguratorEnvironmentResetStep: ConfiguratorEnvironmentResetStepOutcome]
    var shortCircuited: Bool
    /// True only when every executed step succeeded. A failed step must never
    /// produce a success message.
    var succeeded: Bool
    /// Chinese source string for the toast; translated by the view.
    var message: String
}

struct ConfiguratorEnvironmentResetter {
    let plan: ConfiguratorEnvironmentResetPlan
    let executor: ConfiguratorEnvironmentExecuting

    init(
        plan: ConfiguratorEnvironmentResetPlan = ConfiguratorEnvironmentResetPlanner.plan(
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser),
        executor: ConfiguratorEnvironmentExecuting = LiveConfiguratorEnvironmentExecutor()
    ) {
        self.plan = plan
        self.executor = executor
    }

    /// Runs the four authorized steps in plan order.
    ///
    /// - A hard failure to quit Configurator short-circuits: no agent kill, no
    ///   cache deletion, no reopen (nothing safe left to do, and the user must
    ///   not be told the environment was refreshed).
    /// - Any other failed step is recorded but the remaining steps still run, so
    ///   the user gets a truthful partial result instead of a half-silent reset.
    /// - Success is reported only when no step failed.
    func reset() async -> ConfiguratorEnvironmentResetResult {
        // Structural guard: no plan — including an injected one — may delete
        // anything outside ~/Library/Caches or anything under Application
        // Support. This is enforced at run time, not by convention.
        for command in plan.commands {
            guard case let .removeCachedItems(_, directory) = command.action else { continue }
            switch Self.removalTargetVerdict(directory) {
            case .allowed:
                continue
            case let .refused(reason):
                return ConfiguratorEnvironmentResetResult(
                    outcomes: [command.step: .failed(reason)],
                    shortCircuited: true,
                    succeeded: false,
                    message: Self.failureMessage)
            }
        }

        var outcomes: [ConfiguratorEnvironmentResetStep: ConfiguratorEnvironmentResetStepOutcome] = [:]

        for command in plan.commands {
            switch command.action {
            case let .quitApplication(bundleIdentifier, applicationURL):
                let quit = await executor.quitApplication(
                    bundleIdentifier: bundleIdentifier,
                    applicationURL: applicationURL)
                guard quit else {
                    outcomes[.quitConfigurator] = .failed("退出 Apple Configurator 失败")
                    return Self.makeResult(outcomes: outcomes, shortCircuited: true)
                }
                outcomes[.quitConfigurator] = .done

            case let .restartDiscoveryAgents(names, labels, signal):
                let report = await executor.restartDiscoveryAgents(
                    executableNames: names,
                    agentLabels: labels,
                    signal: signal)
                if !report.succeeded {
                    let failedNames = report.failed.joined(separator: "、")
                    outcomes[.restartDiscoveryAgents] = .failed(
                        "\(failedNames) 未能确认重新运行")
                } else if report.verifiedRunning.isEmpty {
                    // Nothing was running: an honest no-op, not a claim of work.
                    outcomes[.restartDiscoveryAgents] = .nothingToDo
                } else {
                    outcomes[.restartDiscoveryAgents] = .done
                }

            case let .removeCachedItems(prefix, directory):
                let removed = await executor.removeCachedItems(
                    prefix: prefix, in: directory)
                // A non-existent legacy cache is `.nothingToDo`, never
                // "cleaned N items".
                outcomes[.clearConfiguratorCaches] = removed > 0 ? .done : .nothingToDo

            case let .openApplication(url, activate):
                let opened = await executor.openApplication(url, activate: activate)
                outcomes[.reopenConfigurator] = opened
                    ? .done
                    : .failed("重新打开 Apple Configurator 失败")
            }
        }

        return Self.makeResult(outcomes: outcomes, shortCircuited: false)
    }

    enum RemovalTargetVerdict: Equatable, Sendable {
        case allowed
        case refused(String)
    }

    /// A deletion target is only acceptable when it is a `Library/Caches`
    /// directory and is not inside `Application Support`. Enforced here (and
    /// again in the live executor), so an injected or future plan cannot reach
    /// user data even if someone forgets the convention.
    static func removalTargetVerdict(_ directory: URL) -> RemovalTargetVerdict {
        let path = directory.standardizedFileURL.path
        if path.contains("Application Support") {
            return .refused("拒绝执行：清理目标位于 Application Support 内")
        }
        guard path.hasSuffix("/Library/Caches") || path.contains("/Library/Caches/") else {
            return .refused("拒绝执行：清理目标不在 Library/Caches 内")
        }
        return .allowed
    }

    static let successMessage = "已刷新苹果设备识别并重启 Configurator"
    static let failureMessage = "重置刷机环境失败：请重试或手动重启 Apple Configurator"

    private static func makeResult(
        outcomes: [ConfiguratorEnvironmentResetStep: ConfiguratorEnvironmentResetStepOutcome],
        shortCircuited: Bool
    ) -> ConfiguratorEnvironmentResetResult {
        let anyFailure = outcomes.values.contains { outcome in
            if case .failed = outcome { return true }
            return false
        }
        let succeeded = !anyFailure && !shortCircuited && !outcomes.isEmpty
        return ConfiguratorEnvironmentResetResult(
            outcomes: outcomes,
            shortCircuited: shortCircuited,
            succeeded: succeeded,
            message: succeeded ? successMessage : failureMessage)
    }
}

/// Real executor. Everything here is user-space: `NSRunningApplication`,
/// `pkill -TERM -x`, `pgrep -x`, `launchctl kickstart` in the GUI domain and
/// `FileManager`. No privilege escalation, no shell, no USB-daemon control.
final class LiveConfiguratorEnvironmentExecutor: ConfiguratorEnvironmentExecuting {
    func quitApplication(bundleIdentifier: String, applicationURL: URL) async -> Bool {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        guard !running.isEmpty else { return true }  // not running = nothing to do
        for app in running {
            app.terminate()
        }
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty {
                return true
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty
    }

    func restartDiscoveryAgents(
        executableNames: [String],
        agentLabels: [String],
        signal: ConfiguratorResetSignal
    ) async -> ConfiguratorAgentRestartReport {
        var report = ConfiguratorAgentRestartReport()
        report.signal = signal.rawValue
        for (index, name) in executableNames.enumerated() {
            // Not running is a no-op, never a failure.
            guard Self.isRunning(executableName: name) else {
                report.notRunningBefore.append(name)
                continue
            }
            // Gentle TERM only. `ConfiguratorResetSignal` has no stop/kill case.
            Self.runTool("/usr/bin/pkill", ["-" + signal.rawValue, "-x", name])
            report.terminated.append(name)
            _ = Self.waitUntilGone(executableName: name, timeout: 3)

            // The installed jobs have no KeepAlive guarantee, so a TERM is not
            // enough: kickstart the GUI job and then VERIFY it is running.
            guard index < agentLabels.count else {
                report.failed.append(name)
                continue
            }
            Self.runTool(
                "/bin/launchctl",
                ["kickstart", "-k", "gui/\(getuid())/\(agentLabels[index])"])
            report.kickstarted.append(name)
            if Self.waitUntilRunning(executableName: name, timeout: 8) {
                report.verifiedRunning.append(name)
            } else {
                report.failed.append(name)
            }
        }
        return report
    }

    func removeCachedItems(prefix: String, in directory: URL) async -> Int {
        let fileManager = FileManager.default
        // Second, independent guard at the only place that actually deletes.
        guard case .allowed = ConfiguratorEnvironmentResetter.removalTargetVerdict(directory) else {
            return 0
        }
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var removed = 0
        for entry in entries where entry.lastPathComponent.hasPrefix(prefix) {
            if (try? fileManager.removeItem(at: entry)) != nil { removed += 1 }
        }
        return removed
    }

    func openApplication(_ url: URL, activate: Bool) async -> Bool {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activate
        return await withCheckedContinuation { continuation in
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
                continuation.resume(returning: error == nil)
            }
        }
    }

    private static func isRunning(executableName: String) -> Bool {
        runTool("/usr/bin/pgrep", ["-x", executableName]) == 0
    }

    private static func waitUntilGone(executableName: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !isRunning(executableName: executableName) { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return !isRunning(executableName: executableName)
    }

    private static func waitUntilRunning(executableName: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isRunning(executableName: executableName) { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return isRunning(executableName: executableName)
    }

    @discardableResult
    private static func runTool(_ path: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return -1
        }
    }
}
