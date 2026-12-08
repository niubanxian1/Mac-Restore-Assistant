import Foundation
import Combine
import Darwin
import MRAHelperCore

struct HelperDestinations: Equatable {
    var helper: URL
    var backend: URL
    var plist: URL
    var socket: URL
    var logDirectory: URL
    var packageDirectory: URL

    static var system: HelperDestinations {
        let logs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/MRA Device Control", isDirectory: true)
        // Distribution packages carry the management scripts inside the App.
        // Fall back to the folder next to the App for older/test packages.
        let bundled = Bundle.main.resourceURL?
            .appendingPathComponent("helper-management", isDirectory: true)
        let packageDirectory: URL
        if let bundled, FileManager.default.fileExists(atPath: bundled.path) {
            packageDirectory = bundled
        } else {
            packageDirectory = Bundle.main.bundleURL.deletingLastPathComponent()
        }
        return HelperDestinations(
            helper: URL(fileURLWithPath: "/Library/PrivilegedHelperTools/com.mra.devicecontrol.helper"),
            backend: URL(fileURLWithPath: "/Library/PrivilegedHelperTools/com.mra.direct_rid_dfu"),
            plist: URL(fileURLWithPath: "/Library/LaunchDaemons/com.mra.devicecontrol.helper.plist"),
            socket: URL(fileURLWithPath: "/var/run/com.mra.devicecontrol.helper.sock"),
            logDirectory: logs,
            packageDirectory: packageDirectory)
    }
}

struct CommandSpec: Equatable {
    var executable: URL
    var arguments: [String]
    var environment: [String: String]
    var requiresAdmin: Bool
}

struct CommandResult: Equatable {
    var exitCode: Int32
    var stdout: String
    var stderr: String
}

protocol HelperCommandExecutor {
    func run(_ spec: CommandSpec) throws -> CommandResult
    /// 只终止本组件自己启动的子进程（评审 F1：超时后不能继续无限等待）。
    func cancelCurrent()
}

extension HelperCommandExecutor {
    func cancelCurrent() {}
}

/// R7.3：管理命令失败时的“真实报错摘要”（退出码 + stderr 末几行）。
enum HelperManagementDiagnostics {
    static func summary(_ result: CommandResult) -> String {
        let stderrLines = result.stderr
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let tail = stderrLines.suffix(4).joined(separator: " | ")
        let stdoutTail = result.stdout
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(2)
            .joined(separator: " | ")
        var parts = ["exit=(\(result.exitCode))"]
        if !tail.isEmpty { parts.append("stderr: \(tail)") }
        if !stdoutTail.isEmpty { parts.append("stdout: \(stdoutTail)") }
        return parts.joined(separator: " · ")
    }
}

extension Notification.Name {
    /// 卸载 Helper 成功后广播，供首次引导复位（P1-4）。
    static let mraHelperUninstalled = Notification.Name("MRAHelperUninstalled")
}

enum HelperCommandExecutorError: Error, LocalizedError {
    case missingMock
    case missingManagementScript
    var errorDescription: String? {
        switch self {
        case .missingMock: return "测试缺少命令替身，已拒绝回退真实系统命令。"
        case .missingManagementScript: return "管理脚本不存在；App 可能已被移动或删除。请退出后从完整 App 重新打开，再执行操作。"
        }
    }
}

/// Production executor. Tests must not use this type.
///
/// Management scripts touch /Library and launchd. Running them directly from
/// the GUI let the script's own `sudo` fail silently (no TTY). For admin work
/// we hand the exact command to `osascript do shell script … with administrator
/// privileges`, which presents the standard macOS authorization dialog to the
/// user. Non-admin commands still run directly.
final class ProcessHelperCommandExecutor: HelperCommandExecutor {
    private let lock = NSLock()
    private var current: Process?

    private func track(_ process: Process) {
        lock.lock(); current = process; lock.unlock()
        // P1-6：只登记管理脚本/osascript；只发 TERM，绝不升级 SIGKILL，
        // 避免 root 安装/卸载中途被杀成半安装状态。
        OwnedChildProcessRegistry.register(process, allowsSIGKILL: false)
    }

    private func untrack(_ process: Process) {
        lock.lock(); if current === process { current = nil }; lock.unlock()
        OwnedChildProcessRegistry.unregister(process)
    }

    func cancelCurrent() {
        lock.lock(); let process = current; lock.unlock()
        guard let process, process.isRunning else { return }
        // 只结束我们自己 spawn 的子进程（osascript/管理脚本），绝不 pkill。
        process.terminate()
    }

    func run(_ spec: CommandSpec) throws -> CommandResult {
        guard FileManager.default.fileExists(atPath: spec.executable.path) else {
            throw HelperCommandExecutorError.missingManagementScript
        }
        if spec.requiresAdmin {
            return try runWithAdministrator(spec)
        }
        // P1-5：先并发排空再等待，管理脚本输出写满管道时也绝不永久死锁。
        var env = ProcessInfo.processInfo.environment
        for (k, v) in spec.environment { env[k] = v }
        let drained = MRAHelperCore.runProcessDrainingOutput(
            executable: spec.executable.path,
            arguments: spec.arguments,
            environment: env,
            stdoutLimit: 4 * 1024 * 1024,
            stderrLimit: 256 * 1024,
            onLaunched: { [weak self] in self?.track($0) },
            onTerminated: { [weak self] in self?.untrack($0) })
        return CommandResult(
            exitCode: drained.exitCode,
            stdout: drained.stdout,
            stderr: drained.stderr)
    }

    private func runWithAdministrator(_ spec: CommandSpec) throws -> CommandResult {
        let env = spec.environment
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\(shellQuote($0.value))" }
            .joined(separator: " ")
        let arguments = spec.arguments.map(shellQuote).joined(separator: " ")
        let command = "\(env.isEmpty ? "" : env + " ") /usr/bin/env /bin/bash \(shellQuote(spec.executable.path))\(arguments.isEmpty ? "" : " " + arguments)"
        let script = "do shell script \(appleScriptString(command)) with administrator privileges"
        let drained = MRAHelperCore.runProcessDrainingOutput(
            executable: "/usr/bin/osascript",
            arguments: ["-e", script],
            stdoutLimit: 2 * 1024 * 1024,
            stderrLimit: 256 * 1024,
            onLaunched: { [weak self] in self?.track($0) },
            onTerminated: { [weak self] in self?.untrack($0) })
        return CommandResult(
            exitCode: drained.exitCode,
            stdout: drained.stdout,
            stderr: drained.stderr)
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func appleScriptString(_ value: String) -> String {
        "\"" + value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

final class MockHelperCommandExecutor: HelperCommandExecutor {
    var runs: [CommandSpec] = []
    var handler: (CommandSpec) throws -> CommandResult = { _ in
        CommandResult(exitCode: 0, stdout: "MOCK_OK", stderr: "")
    }
    func run(_ spec: CommandSpec) throws -> CommandResult {
        runs.append(spec)
        return try handler(spec)
    }
}

struct HelperFileInfo: Equatable {
    var path: String
    var exists: Bool
    var sha256: String?
    var classification: HelperPayloadClass
    var teamIdentifier: String?
    var signatureStatus: String
}

enum HelperEnvironmentKind: String, Equatable {
    case notInstalled
    case currentHealthy
    case currentUnhealthy
    case knownLegacy
    case backendNeedsUpdate
    case unknown
    case mixedKnown
    case detectFailed
}

enum HelperManagementAction: String, Equatable {
    case install
    case repair
    case upgrade
    case uninstall
    case redetect
}

struct HelperEnvironmentSnapshot: Equatable {
    var kind: HelperEnvironmentKind
    var statusLine: String
    var statusColor: String // gray / green / orange / yellow / red
    var detailLines: [String]
    var allowedActions: [HelperManagementAction]
    var macosVersion: String
    var architecture: String
    var appMinOS: String
    var osCompatibility: String
    var helperVersion: String
    var socketState: String
    var serviceState: String
    var detectionError: String?

    /// Installation/service wording only. Authenticated callability is
    /// projected separately by `HelperRuntimePresentation`.
    var homeStatusText: String {
        switch kind {
        case .currentHealthy: return "Helper 已安装"
        case .notInstalled: return "Helper 未安装"
        case .currentUnhealthy: return "Helper 已安装，服务异常"
        case .knownLegacy: return "Helper 已安装已知旧版"
        case .backendNeedsUpdate: return "Helper · 后端待更新"
        case .unknown: return "Helper 状态未知"
        case .mixedKnown: return "Helper 文件不完整"
        case .detectFailed:
            return statusLine.hasPrefix("Helper") ? statusLine : "Helper · \(statusLine)"
        }
    }
}

enum HelperRuntimePresentation {
    static func homeText(
        snapshot: HelperEnvironmentSnapshot,
        authenticatedCallAvailable: Bool
    ) -> String {
        if authenticatedCallAvailable {
            if snapshot.kind == .currentHealthy {
                return "Helper 可用 · 签名授权通过"
            }
            return "Helper 调用可用 · 安装检测另有提示"
        }
        switch snapshot.kind {
        case .notInstalled:
            return "Helper 未安装"
        case .currentHealthy, .currentUnhealthy, .knownLegacy,
             .backendNeedsUpdate, .mixedKnown:
            return "Helper 已安装 · 调用未授权"
        case .unknown:
            return "Helper 状态未知 · 调用不可用"
        case .detectFailed:
            return "Helper 检测失败 · 调用不可用"
        }
    }

    static func homeColor(
        snapshot: HelperEnvironmentSnapshot,
        authenticatedCallAvailable: Bool
    ) -> String {
        if authenticatedCallAvailable {
            return snapshot.kind == .currentHealthy ? "green" : "orange"
        }
        switch snapshot.kind {
        case .notInstalled: return "gray"
        case .currentHealthy, .currentUnhealthy: return "red"
        case .knownLegacy, .backendNeedsUpdate, .mixedKnown: return "yellow"
        case .unknown, .detectFailed: return "orange"
        }
    }

    static func callStatusText(
        authenticatedCallAvailable: Bool,
        callReason: String
    ) -> String {
        authenticatedCallAvailable
            ? "可用（签名授权与 socket 调用已通过）"
            : "不可用（\(callReason)）"
    }
}

enum HelperManagementPresentation {
    /// Install / repair / upgrade stay primary.
    /// When Helper is installed and is the current manageable version, Uninstall
    /// is also primary so the settings page can show 「卸载 Helper…」 directly.
    /// Uninstall is never mixed with Install.
    static func primaryActions(from allowed: [HelperManagementAction]) -> [HelperManagementAction] {
        var actions = allowed.filter { $0 == .install || $0 == .repair || $0 == .upgrade }
        if allowed.contains(.uninstall) && !allowed.contains(.install) {
            actions.append(.uninstall)
        }
        return actions
    }

    /// No management action is hidden under a secondary disclosure when Uninstall
    /// is a valid primary action. Install still suppresses Uninstall entirely.
    static func secondaryActions(from allowed: [HelperManagementAction]) -> [HelperManagementAction] {
        _ = allowed
        return []
    }
}

protocol HelperEnvironmentIO {
    func fileExists(at url: URL) -> Bool
    func sha256(of url: URL) throws -> String
    func teamIdentifier(of url: URL) -> String?
    func codesignVerify(of url: URL) -> String
    func launchctlPrint(label: String) -> String
    func socketListening(at url: URL) -> Bool
    func macosVersion() -> String
    func architecture() -> String
    func appMinOS() -> String
}

struct LiveHelperEnvironmentIO: HelperEnvironmentIO {
    func fileExists(at url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    func sha256(of url: URL) throws -> String {
        let drained = MRAHelperCore.runProcessDrainingOutput(
            executable: "/usr/bin/shasum",
            arguments: ["-a", "256", url.path],
            stdoutLimit: 64 * 1024,
            stderrLimit: 64 * 1024)
        return drained.stdout.split(separator: " ").first.map(String.init) ?? ""
    }
    func teamIdentifier(of url: URL) -> String? {
        let drained = MRAHelperCore.runProcessDrainingOutput(
            executable: "/usr/bin/codesign",
            arguments: ["-dv", "--verbose=4", url.path],
            stdoutLimit: 64 * 1024,
            stderrLimit: 256 * 1024)
        for line in drained.stderr.split(separator: "\n") {
            if line.hasPrefix("TeamIdentifier=") {
                return String(line.dropFirst("TeamIdentifier=".count))
            }
        }
        return nil
    }
    func codesignVerify(of url: URL) -> String {
        let drained = MRAHelperCore.runProcessDrainingOutput(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--strict", url.path],
            stdoutLimit: 64 * 1024,
            stderrLimit: 256 * 1024)
        return drained.exitCode == 0 ? "签名有效" : "签名校验未通过"
    }
    func launchctlPrint(label: String) -> String {
        let drained = MRAHelperCore.runProcessDrainingOutput(
            executable: "/bin/launchctl",
            arguments: ["print", "system/\(label)"],
            stdoutLimit: 512 * 1024,
            stderrLimit: 256 * 1024)
        return drained.stdout + drained.stderr
    }
    func socketListening(at url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = Array(url.path.utf8)
        guard path.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            for index in path.indices { dst[index] = path[index] }
        }
        return withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        } == 0
    }
    func macosVersion() -> String { ProcessInfo.processInfo.operatingSystemVersionString }
    func architecture() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "未获取"
        #endif
    }
    func appMinOS() -> String {
        Bundle.main.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String ?? "未获取"
    }
}

final class MockHelperEnvironmentIO: HelperEnvironmentIO {
    var files: [String: (sha: String, team: String?, signature: String)] = [:]
    var launchctl = ""
    var socketIsListening = false
    var macos = "macOS 27.3"
    var arch = "arm64"
    var minOS = "27.2"
    func fileExists(at url: URL) -> Bool { files[url.path] != nil }
    func sha256(of url: URL) throws -> String {
        guard let f = files[url.path] else { throw NSError(domain: "mock", code: 1) }
        return f.sha
    }
    func teamIdentifier(of url: URL) -> String? { files[url.path]?.team }
    func codesignVerify(of url: URL) -> String { files[url.path]?.signature ?? "未验证" }
    func launchctlPrint(label: String) -> String { launchctl }
    func socketListening(at url: URL) -> Bool { socketIsListening }
    func macosVersion() -> String { macos }
    func architecture() -> String { arch }
    func appMinOS() -> String { minOS }
}

@MainActor
final class HelperEnvironmentModel: ObservableObject {
    @Published var snapshot: HelperEnvironmentSnapshot
    @Published var lastLog: String = ""
    /// 最近一次管理命令的真实结果（退出码 + stderr），用于界面明文展示（R7.3）。
    @Published var lastManagementCommand: CommandResult?
    @Published var isBusy: Bool = false
    @Published var managementMessage: String = ""
    /// 授权失败的可操作诊断；任何失败都必须非空，禁止静默无反应。
    @Published var authorizationFailure: HelperAuthorizationFailure?
    /// 等待系统授权对话框的上限（秒）。超时后不再阻塞界面。
    var authorizationTimeoutSeconds: Int = 180
    /// 供测试注入的 App 路径（默认取 bundle 路径）。
    var appPathOverride: String?
    /// 超时后仍有未对账的授权/命令在系统侧：在用户点「重新检测」之前，
    /// 不再发起新的特权动作，避免两次安装/卸载重叠（评审 Blocking 2）。
    @Published private(set) var requiresReconciliation = false

    let destinations: HelperDestinations
    private let io: HelperEnvironmentIO
    private let executor: HelperCommandExecutor?
    private let requireExecutor: Bool
    private var lastDetectAt: Date?
    private var snapshotChangeHandler: ((HelperEnvironmentSnapshot) -> Void)?

    init(destinations: HelperDestinations,
         io: HelperEnvironmentIO,
         executor: HelperCommandExecutor? = nil,
         requireExecutor: Bool = false) {
        self.destinations = destinations
        self.io = io
        self.executor = executor
        self.requireExecutor = requireExecutor
        self.snapshot = Self.blankSnapshot()
    }

    static func blankSnapshot() -> HelperEnvironmentSnapshot {
        HelperEnvironmentSnapshot(
            kind: .detectFailed,
            statusLine: "未检测",
            statusColor: "gray",
            detailLines: [],
            allowedActions: [.redetect],
            macosVersion: "未获取",
            architecture: "未获取",
            appMinOS: "未获取",
            osCompatibility: "未验证",
            helperVersion: "未获取",
            socketState: "未获取",
            serviceState: "未获取",
            detectionError: nil)
    }

    /// 兼容同步入口（App/ContentView 等在其它写域内，保持签名不变）。
    ///
    /// 生产首启/重测路径请使用 `redetectAsync()`：`shasum`/`codesign`/
    /// `launchctl print` 与 Unix socket `connect()/read()` 全部离开主线程。
    func redetect() {
        requiresReconciliation = false
        let nextSnapshot = detect()
        snapshot = nextSnapshot
        lastDetectAt = Date()
        snapshotChangeHandler?(nextSnapshot)
    }

    // MARK: - R11.32A4（GPT #3）可等待的异步探测

    /// 探测代次：只有最新一代的结果可以发布（旧结果零发布）。
    private(set) var redetectGeneration: UInt64 = 0
    private var redetectInFlight: Task<HelperEnvironmentSnapshot, Never>?
    private var redetectInFlightGeneration: UInt64 = 0
    private var lastPublishedGeneration: UInt64 = 0

    /// 可等待的异步探测：`shasum`/`codesign`/`launchctl print` 与 Unix socket
    /// `connect()`/`read()` 全部在后台执行；并发调用合并到同一个在飞探测。
    ///
    /// 语义（合同）：只有**最新有效代次**返回后才更新快照、解除
    /// `requiresReconciliation` 并通知设备模型；旧代次结果零发布。
    @discardableResult
    func redetectAsync() async -> HelperEnvironmentSnapshot {
        let generation: UInt64
        let task: Task<HelperEnvironmentSnapshot, Never>
        if let inFlight = redetectInFlight {
            // 合并：共享同一次在飞探测，不为重复点击再起子进程。
            task = inFlight
            generation = redetectInFlightGeneration
        } else {
            redetectGeneration &+= 1
            generation = redetectGeneration
            let io = self.io
            let destinations = self.destinations
            task = Task.detached(priority: .userInitiated) {
                HelperEnvironmentModel.performDetection(
                    io: io, destinations: destinations)
            }
            redetectInFlight = task
            redetectInFlightGeneration = generation
        }
        let nextSnapshot = await task.value
        redetectInFlight = nil
        // 只发布最新有效代次；旧代次（被安装/卸载后的新代次超越）零发布。
        guard generation == redetectGeneration,
              generation > lastPublishedGeneration else { return snapshot }
        lastPublishedGeneration = generation
        requiresReconciliation = false
        snapshot = nextSnapshot
        lastDetectAt = Date()
        snapshotChangeHandler?(nextSnapshot)
        return nextSnapshot
    }

    /// 纯后台探测实现：不读写任何 `@MainActor` 状态。
    nonisolated static func performDetection(
        io: any HelperEnvironmentIO,
        destinations: HelperDestinations
    ) -> HelperEnvironmentSnapshot {
        HelperEnvironmentDetector(
            io: io, destinations: destinations).detect()
    }

    /// Keep the command model's Helper availability in sync with management
    /// actions and redetection. Without this, installation updates the status
    /// lamp but the device controls remain disabled until the App restarts.
    func bindDeviceConnection(_ device: DeviceControlModel) {
        snapshotChangeHandler = { [weak device] _ in
            guard let device else { return }
            Task { @MainActor in
                await device.refreshHelper()
            }
        }
    }


    enum AuthorizationRunError: Error { case timedOut }

    private func fail(_ failure: HelperAuthorizationFailure) {
        authorizationFailure = failure
        // 分段翻译后再拼接：整段多行文本无法命中 L10n 的精确键查找。
        let parts = [
            L10n.t(failure.headline),
            L10n.t(failure.guidance),
            failure.detail
        ].filter { !$0.isEmpty }
        managementMessage = parts.joined(separator: "\n")
    }

    /// 管理动作入口。**不在主线程阻塞**：命令在后台执行，等待有上限，
    /// 任何失败都会落到 `authorizationFailure` 并由界面明文展示。
    func perform(_ action: HelperManagementAction, quarantineConfirmed: Bool = false) async {
        authorizationFailure = nil
        managementMessage = ""
        guard !isBusy else {
            fail(HelperAuthorizationDiagnosis.busy())
            return
        }
        guard !requiresReconciliation else {
            fail(HelperAuthorizationDiagnosis.reconciliationRequired())
            return
        }
        if action == .redetect {
            redetect()
            return
        }
        guard snapshot.allowedActions.contains(action) else {
            fail(HelperAuthorizationDiagnosis.actionNotAllowed())
            return
        }
        guard let executor else {
            fail(HelperAuthorizationDiagnosis.executorMissing())
            return
        }
        let scriptName: String
        switch action {
        case .install, .repair, .upgrade: scriptName = "install-mra-device-control.sh"
        case .uninstall: scriptName = "uninstall-mra-device-control.sh"
        case .redetect: return
        }
        let script = destinations.packageDirectory.appendingPathComponent(scriptName)
        let appPath = appPathOverride ?? Bundle.main.bundleURL.path
        // 前置检查：只拦随机隔离路径与只读挂载卷；任何正常目录都放行。
        if let preflight = HelperAuthorizationDiagnosis.preflight(
            appPath: appPath,
            helperScriptExists: FileManager.default.fileExists(atPath: script.path)) {
            fail(preflight)
            return
        }
        var env: [String: String] = [
            "HELPER_DST": destinations.helper.path,
            "BACKEND_DST": destinations.backend.path,
            "PLIST_DST": destinations.plist.path,
            "SOCKET": destinations.socket.path,
            // P0-2：RECORD_DIR 由 root 脚本使用固定 root-owned 目录
            // （/var/db/com.mra.devicecontrol/install-record），App 不再传用户可写路径。
            "MRA_APP_DIR": appPath,
        ]
        if quarantineConfirmed {
            env["MRA_QUARANTINE_CONFIRM"] = "yes"
        } else {
            env["MRA_REQUIRE_QUARANTINE_CONFIRM"] = "1"
        }
        // R7.4：用户在 GUI 上已点击「安装并授权」并即将通过系统管理员框确认；
        // 脚本只有在候选载荷 SHA-256 pin 全通过后才会走到此处。
        env["MRA_GUI_APPROVED_QUARANTINE"] = "1"
        let spec = CommandSpec(executable: script, arguments: [], environment: env, requiresAdmin: true)
        isBusy = true
        defer { isBusy = false }
        // 立即给出进行中文案：点击后即使系统对话框迟迟不出现，界面也不是空白（评审 F2）。
        managementMessage = L10n.t("正在请求系统授权，请在弹出的系统对话框中确认。")

        let result: CommandResult
        do {
            result = try await runWithTimeout(executor: executor, spec: spec)
        } catch AuthorizationRunError.timedOut {
            fail(HelperAuthorizationDiagnosis.timedOut(seconds: authorizationTimeoutSeconds))
            lastLog = ""
            // 不在这里 redetect/复位：系统侧可能仍在等待确认或仍在执行，
            // 保持特权重入被阻断，直到用户显式「重新检测」。
            requiresReconciliation = true
            return
        } catch {
            fail(HelperAuthorizationFailure(
                kind: .failed,
                headline: "无法启动管理命令。",
                guidance: "请确认 App 完整、未被子进程限制拦截，然后重试；仍失败请重新安装候选包。",
                settingsURL: nil,
                detail: error.localizedDescription))
            return
        }

        lastManagementCommand = result
        lastLog = result.stdout + result.stderr
        try? FileManager.default.createDirectory(
            at: destinations.logDirectory, withIntermediateDirectories: true)
        let logFile = destinations.logDirectory.appendingPathComponent("helper-management.log")
        try? lastLog.data(using: .utf8)?.write(to: logFile, options: .atomic)

        if action == .uninstall, HelperAuthorizationDiagnosis.classify(result: result) == nil {
            NotificationCenter.default.post(name: .mraHelperUninstalled, object: nil)
        }
        if let failure = HelperAuthorizationDiagnosis.classify(result: result) {
            var annotated = failure
            if annotated.detail.isEmpty {
                annotated.detail = HelperManagementDiagnostics.summary(result)
            }
            fail(annotated)
        } else {
            managementMessage = L10n.t("管理命令已完成。")
        }
        // R11.32A4：安装/卸载/升级完成后启动**新代次**异步探测，只有最新有效
        // 代次返回后才更新快照/通知设备模型（旧代次结果零发布）。
        await redetectAsync()
    }

    /// 完成/超时先到者胜出的单次续体。
    ///
    /// 评审 F1：`withThrowingTaskGroup` 会在返回前**等待所有子任务**，阻塞的
    /// `waitUntilExit()` 于是让"超时"失效。这里改为续体竞速：定时器到点立即
    /// 恢复续体并终止本组件自己的子进程，后台线程即使仍在阻塞也不再阻塞调用方。
    private final class RaceBox {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    private func runWithTimeout(
        executor: HelperCommandExecutor,
        spec: CommandSpec
    ) async throws -> CommandResult {
        let seconds = max(1, authorizationTimeoutSeconds)
        let box = RaceBox()
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try executor.run(spec)
                    if box.claim() { continuation.resume(returning: result) }
                } catch {
                    if box.claim() { continuation.resume(throwing: error) }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(seconds)) {
                guard box.claim() else { return }
                executor.cancelCurrent()
                continuation.resume(throwing: AuthorizationRunError.timedOut)
            }
        }
    }
}

/// R11.32A4（GPT #3）：Helper 探测实现的非隔离载体。
///
/// 所有阻塞探测（shasum / codesign / launchctl print / Unix socket connect+read）
/// 都经由它执行；`redetectAsync()` 把整个探测放进后台任务，主线程只接收快照。
struct HelperEnvironmentDetector {
    let io: any HelperEnvironmentIO
    let destinations: HelperDestinations

    func detect() -> HelperEnvironmentSnapshot {
        let macosRaw = io.macosVersion()
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        let buildToken = macosRaw.range(of: "[0-9]{2}[A-Za-z][0-9]{4,}[A-Za-z]?", options: .regularExpression).map { String(macosRaw[$0]) } ?? ""
        let macos = "\(osVersion.majorVersion).\(osVersion.minorVersion)" + (buildToken.isEmpty ? "" : " (Build \(buildToken))")
        let arch = io.architecture()
        let minOS = io.appMinOS()
        let compatible: String
        if minOS == "未获取" {
            compatible = "未验证"
        } else {
            compatible = L10n.helperCompatibility(minOS: minOS)
        }

        let helperInfo = inspect(url: destinations.helper, isHelper: true)
        let backendInfo = inspect(url: destinations.backend, isHelper: false)
        let plistInfo = inspectPlist()
        let serviceText = io.launchctlPrint(label: "com.mra.devicecontrol.helper")
        let serviceOK = serviceText.contains("state = running") && serviceText.contains("pid =")
        let socketOK = io.socketListening(at: destinations.socket)

        var details: [String] = []
        details.append("macOS：\(macos)")
        details.append("架构：\(arch)")
        details.append("App minOS：\(minOS)")
        details.append("系统兼容：\(compatible)")
        details.append("Helper 文件：\(describe(helperInfo))")
        details.append("backend 文件：\(describe(backendInfo))")
        details.append("plist：\(describe(plistInfo))")
        details.append("服务：\(serviceOK ? "已登记/可读取" : (serviceText.contains("未获取") ? "未获取" : "未运行或未登记"))")
        details.append("socket：\(socketOK ? "存在" : "未监听/不存在")")
        if helperInfo.teamIdentifier != nil {
            details.append("TeamIdentifier：\(helperInfo.teamIdentifier!)")
        } else if helperInfo.exists {
            details.append("TeamIdentifier：未获取")
        }

        let kind: HelperEnvironmentKind
        let actions: [HelperManagementAction]
        let line: String
        let color: String
        var error: String? = nil

        let present = [helperInfo, backendInfo, plistInfo].filter(\.exists)
        let unknownPresent = present.contains { file in
            if file.path == destinations.plist.path {
                return file.classification == .unknown
            }
            return file.classification == .unknown
        }

        if present.isEmpty {
            kind = .notInstalled
            actions = [.install, .redetect]
            line = "未安装 Helper"
            color = "gray"
        } else if unknownPresent {
            kind = .unknown
            // P0-3：脚本层已能安全清理/替换任意受管路径上的旧文件，
            // GUI 必须提供对应的修复与卸载动作，不能只允许"检测"。
            actions = [.repair, .uninstall, .redetect]
            line = "发现未知/旧版 Helper 文件"
            color = "red"
            details.append("可一键修复（原地替换）或卸载清理受管文件。")
        } else {
            let helperClass = helperInfo.exists ? helperInfo.classification : .missing
            let backendKnownLegacy = backendInfo.exists && KnownHelperManifest.knownLegacyBackendSHA256.contains(backendInfo.sha256 ?? "")
            let plistCurrent = plistInfo.exists && plistInfo.sha256 == KnownHelperManifest.expectedCurrentPlistSHA256
            let allKnownCurrent = KnownHelperManifest.isCurrentTriplet(
                helper: helperInfo.sha256,
                backend: backendInfo.sha256,
                plist: plistInfo.sha256)
            let knownLegacyTriplet = KnownHelperManifest.isKnownLegacyTriplet(
                helper: helperInfo.sha256,
                backend: backendInfo.sha256,
                plist: plistInfo.sha256)
            let helperLegacy = helperClass == .knownLegacy

            if helperClass == .current && backendKnownLegacy && plistCurrent && knownLegacyTriplet {
                // The Helper itself is current and the plist is current, but
                // the installed backend is a known older payload. Do not
                // collapse this into "检测未完成" or "all latest".
                kind = .backendNeedsUpdate
                actions = [.upgrade, .uninstall, .redetect]
                line = "已安装 · 后端待更新"
                color = "orange"
                details.append("Helper 本体与 plist 为当前版本；backend 为已知旧版，需要升级。")
            } else if helperLegacy {
                // A helper hash that is explicitly recognized as an old managed
                // payload is always an upgrade case. Companion backend/plist may
                // already be current or mixed; the installer validates every new
                // payload pin and stops/waits the service before replacing.
                // Requiring an exact historical triplet here created a dead end:
                // helper 3ad5d7 + current backend/plist fell through to
                // `.detectFailed` (actions [.redetect]) while the first screen
                // offered `.repair`, which the action gate then rejected.
                kind = .knownLegacy
                actions = [.upgrade, .uninstall, .redetect]
                line = "已安装已知旧版 Helper"
                color = "yellow"
            } else if allKnownCurrent {
                if serviceOK && socketOK {
                    kind = .currentHealthy
                    actions = [.redetect, .uninstall]
                    line = "已安装 · 已连接"
                    color = "green"
                } else {
                    kind = .currentUnhealthy
                    actions = [.repair, .uninstall, .redetect]
                    line = "当前载荷已安装，但服务或 socket 异常"
                    color = "orange"
                }
            } else if present.count < 3, present.allSatisfy({ $0.classification == .current || ($0.path == destinations.plist.path && $0.sha256 == KnownHelperManifest.expectedCurrentPlistSHA256) || ($0.path == destinations.backend.path && $0.sha256 == KnownHelperManifest.expectedCurrentBackendSHA256) || $0.classification == .knownLegacy }) {
                kind = .mixedKnown
                // P0-3：残装必须可修复，也可一键卸载。
                actions = [.repair, .uninstall, .redetect]
                line = "部分文件缺失（已知范围）"
                color = "orange"
            } else {
                kind = .detectFailed
                // P0：受管路径上确有文件但无法完整归类时，安装脚本仍能用
                // 候选载荷 SHA-256 pin 全量校验后原地替换；GUI 必须提供修复动作，
                // 否则首屏 `decide(.detectFailed) == .repair` 会被动作门禁拒绝，
                // 形成"按钮可用但点击报『当前 Helper 状态不提供该管理动作』"的死锁。
                actions = [.repair, .uninstall, .redetect]
                line = "检测未完成"
                color = "gray"
                error = "无法完整归类当前安装"
                details.append("可一键修复（原地替换受管文件）或卸载清理；不会跳过候选载荷哈希校验。")
            }
        }

        return HelperEnvironmentSnapshot(
            kind: kind,
            statusLine: line,
            statusColor: color,
            detailLines: details,
            allowedActions: actions,
            macosVersion: macos,
            architecture: arch,
            appMinOS: minOS,
            osCompatibility: compatible,
            helperVersion: helperInfo.exists ? (helperInfo.classification == .current ? "与内嵌当前载荷匹配" : helperInfo.classification.rawValue) : "未安装",
            socketState: socketOK ? "存在" : "未监听/不存在",
            serviceState: serviceOK ? "已登记/可读取" : "未运行或未登记",
            detectionError: error)
    }

    private func classifyBackend(_ info: HelperFileInfo) -> HelperPayloadClass {
        guard let sha = info.sha256 else { return .missing }
        if sha == KnownHelperManifest.expectedCurrentBackendSHA256 { return .current }
        if KnownHelperManifest.knownLegacyBackendSHA256.contains(sha) { return .knownLegacy }
        return info.classification
    }

    private func inspect(url: URL, isHelper: Bool) -> HelperFileInfo {
        guard io.fileExists(at: url) else {
            return HelperFileInfo(path: url.path, exists: false, sha256: nil, classification: .missing, teamIdentifier: nil, signatureStatus: "未获取")
        }
        let sha = try? io.sha256(of: url)
        let classification: HelperPayloadClass
        if isHelper {
            classification = KnownHelperManifest.classifyHelper(sha256: sha)
        } else if sha == KnownHelperManifest.expectedCurrentBackendSHA256 {
            classification = .current
        } else if let sha, KnownHelperManifest.knownLegacyBackendSHA256.contains(sha) {
            classification = .knownLegacy
        } else if sha == nil {
            classification = .missing
        } else {
            classification = .unknown
        }
        return HelperFileInfo(path: url.path, exists: true, sha256: sha, classification: classification,
                              teamIdentifier: io.teamIdentifier(of: url),
                              signatureStatus: io.codesignVerify(of: url))
    }

    private func inspectPlist() -> HelperFileInfo {
        let url = destinations.plist
        guard io.fileExists(at: url) else {
            return HelperFileInfo(path: url.path, exists: false, sha256: nil, classification: .missing, teamIdentifier: nil, signatureStatus: "N/A")
        }
        let sha = try? io.sha256(of: url)
        let classification: HelperPayloadClass
        if sha == KnownHelperManifest.expectedCurrentPlistSHA256 {
            classification = .current
        } else if sha == nil {
            classification = .missing
        } else {
            // Plist may match a known pairing; only the exact T1306Z plist is "current".
            // Any other hash is treated as unknown so we never delete or overwrite it.
            classification = .unknown
        }
        return HelperFileInfo(path: url.path, exists: true, sha256: sha, classification: classification,
                              teamIdentifier: nil, signatureStatus: "N/A")
    }

    private func describe(_ info: HelperFileInfo) -> String {
        if !info.exists { return "不存在" }
        let hash = info.sha256.map { String($0.prefix(12)) + "…" } ?? "未获取"
        return "\(info.classification.rawValue) · \(hash) · \(info.signatureStatus)"
    }
}

/// 兼容层：模型同步入口仍复用同一份探测实现（语义完全一致）。
extension HelperEnvironmentModel {
    /// 同步探测原语（兼容既有同步调用方；生产异步路径走 `redetectAsync()`）。
    func detect() -> HelperEnvironmentSnapshot {
        HelperEnvironmentDetector(io: io, destinations: destinations).detect()
    }
}
