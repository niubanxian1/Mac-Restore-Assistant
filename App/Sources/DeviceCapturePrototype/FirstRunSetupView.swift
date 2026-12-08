import SwiftUI
import AppKit
import Darwin

/// R7 生产依赖装配：复用既有 HelperEnvironment（单次系统授权）与内嵌深诊组件的握手校验。
@MainActor
enum FirstRunSetupProduction {
    static func makeDependencies(
        helper: HelperEnvironmentModel
    ) -> FirstRunSetupCoordinator.Dependencies {
        FirstRunSetupCoordinator.Dependencies(
            currentKind: { helper.snapshot.kind },
            currentAllowedActions: { helper.snapshot.allowedActions },
            perform: { action in
                await helper.perform(action)
            },
            authorizationFailure: { helper.authorizationFailure },
            redetect: { helper.redetect() },
            // R11.32A4（GPT #3）：首启/重测等待后台异步探测结果；
            // 只有最新有效代次返回后才解除对账门禁/更新快照/通知设备模型。
            awaitRedetect: { await helper.redetectAsync() },
            verifyDeepHelper: { await Self.verifyDeepHelper() },
            verifyHandshake: {
                let snapshot = await helper.redetectAsync()
                return snapshot.kind == .currentHealthy
                    && !snapshot.helperVersion.isEmpty
            },
            openSettings: { url in
                guard let url else { return false }
                return NSWorkspace.shared.open(url)
            },
            openApplicationsFolder: {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications"))
            },
            lastManagementFailureSummary: {
                guard let result = helper.lastManagementCommand else { return nil }
                return HelperManagementDiagnostics.summary(result)
            },
            lastManagementFullLog: {
                helper.lastLog
            },
            requestActivationObserver: { handler in
                NotificationCenter.default.addObserver(
                    forName: NSApplication.didBecomeActiveNotification,
                    object: nil,
                    queue: .main) { _ in handler() }
            },
            removeObserver: { token in
                if let token { NotificationCenter.default.removeObserver(token) }
            })
    }

    /// 深诊组件随 App 内置，无需特权安装；就绪标准是「存在 + 可执行 + probe 握手通过」。
    ///
    /// R11.32A4（GPT #3）：探测整体 `nonisolated`（后台执行），父端有**独立截止
    /// 时间**（不依赖子进程自报的 `--timeout`），并且 stdout/stderr 双管道并发
    /// 排空 + 输出上限，绝不在主线程读管道、绝不因 stderr 写满管道而死锁。
    nonisolated static func verifyDeepHelper() async -> Bool {
        let helper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Frameworks/mra-deep-restore-helper")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { return false }
        // 父端 3.0s 独立截止时间 > 子进程自身 --timeout 2（留 1s 退出与排空余量）。
        let outcome = await DeepHelperProbe.run(
            executable: helper,
            arguments: ["probe", "--timeout", "2"],
            deadline: 3.0)
        guard outcome.completed, !outcome.timedOut, let exitCode = outcome.exitCode,
              exitCode == 0 else { return false }
        return outcome.stdout.contains("\"symbolsMissing\":0")
    }
}

/// R11.32A4（GPT #3）：深度助手探测的可测试实现。
///
/// 设计约束：
/// 1. 由父端强制独立截止时间；到点即终止本次子进程（TERM → 有限宽限 → KILL），
///    子进程即使沉默也绝不无限等待；
/// 2. stdout / stderr 两条管道**并发**排空，且各自设置输出上限；超过上限继续
///    排空但丢弃字节（防止管道写满造成子进程背压卡死）；
/// 3. 以单次续体完成：正常退出 / 启动失败 / 超时三者只有第一个生效（幂等）。
enum DeepHelperProbe {
    struct Outcome: Equatable {
        /// 是否拿到了确定结论（正常退出或超时）；启动失败为 false。
        var completed: Bool
        var exitCode: Int32?
        var stdout: String
        var timedOut: Bool
        /// 任一管道超过上限（字节被丢弃但继续排空）。
        var outputTruncated: Bool
        var launchFailed: Bool
    }

    /// 单条管道保留上限（stdout/stderr 各自独立）。
    static let outputLimit = 256 * 1024

    /// 并发排空一条管道：独立后台队列读到 EOF；超过上限只计数不追加。
    private final class PipeDrain: @unchecked Sendable {
        private let handle: FileHandle
        private let limit: Int
        private let queue = DispatchQueue(label: "com.mra.deep-helper-probe.drain", qos: .utility)
        private let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var buffer = Data()
        private var truncated = false
        private var finished = false

        init(handle: FileHandle, limit: Int) {
            self.handle = handle
            self.limit = max(1, limit)
        }

        func start() {
            queue.async { [self] in
                while true {
                    let chunk = (try? handle.read(upToCount: 65_536)) ?? nil
                    guard let chunk, !chunk.isEmpty else { break }
                    lock.lock()
                    if buffer.count < limit {
                        let room = limit - buffer.count
                        buffer.append(chunk.prefix(room))
                    }
                    if chunk.count > 0 && buffer.count >= limit {
                        truncated = true
                    }
                    lock.unlock()
                }
                lock.lock()
                finished = true
                lock.unlock()
                done.signal()
            }
        }

        /// 有限等待排空收尾（在终止回调线程调用，绝不在主线程调用）。
        func waitUntilDrained(timeout: TimeInterval) {
            _ = done.wait(timeout: .now() + max(0.01, timeout))
        }

        var text: String {
            lock.lock(); defer { lock.unlock() }
            return String(decoding: buffer, as: UTF8.self)
        }

        var wasTruncated: Bool {
            lock.lock(); defer { lock.unlock() }
            return truncated
        }
    }

    /// 运行一次探测。`deadline` 是父端独立截止时间（秒）。
    static func run(
        executable: URL,
        arguments: [String],
        deadline: TimeInterval
    ) async -> Outcome {
        await withCheckedContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func finish(_ outcome: Outcome) {
                lock.lock()
                let shouldResume = !resumed
                resumed = true
                lock.unlock()
                if shouldResume { continuation.resume(returning: outcome) }
            }

            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe
            process.standardInput = FileHandle.nullDevice
            let outDrain = PipeDrain(handle: outPipe.fileHandleForReading, limit: outputLimit)
            let errDrain = PipeDrain(handle: errPipe.fileHandleForReading, limit: outputLimit)
            outDrain.start()
            errDrain.start()

            process.terminationHandler = { proc in
                outDrain.waitUntilDrained(timeout: 1)
                errDrain.waitUntilDrained(timeout: 1)
                finish(Outcome(
                    completed: true,
                    exitCode: proc.terminationStatus,
                    stdout: outDrain.text,
                    timedOut: false,
                    outputTruncated: outDrain.wasTruncated || errDrain.wasTruncated,
                    launchFailed: false))
            }

            do {
                try process.run()
            } catch {
                outDrain.waitUntilDrained(timeout: 0.2)
                errDrain.waitUntilDrained(timeout: 0.2)
                finish(Outcome(
                    completed: false,
                    exitCode: nil,
                    stdout: "",
                    timedOut: false,
                    outputTruncated: false,
                    launchFailed: true))
                return
            }

            // 父端独立截止时间：到点终止本次子进程并单次完成。
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + max(0.05, deadline)) {
                let wasRunning = process.isRunning
                if wasRunning {
                    process.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) {
                        if process.isRunning {
                            kill(process.processIdentifier, SIGKILL)
                        }
                    }
                }
                outDrain.waitUntilDrained(timeout: 1)
                errDrain.waitUntilDrained(timeout: 1)
                finish(Outcome(
                    completed: true,
                    exitCode: wasRunning ? nil : process.terminationStatus,
                    stdout: outDrain.text,
                    timedOut: true,
                    outputTruncated: outDrain.wasTruncated || errDrain.wasTruncated,
                    launchFailed: false))
            }
        }
    }
}

/// 首次打开的唯一引导页：一个主按钮「安装并授权」。
struct FirstRunSetupView: View {
    @ObservedObject var coordinator: FirstRunSetupCoordinator
    var onFinished: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "checkmark.shield")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.tint)
            Text(L10n.t("首次使用：安装并授权"))
                .font(.system(size: 20, weight: .semibold))
            Text(statusLine)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
                .accessibilityIdentifier("first-run-status")

            if case .ready = coordinator.phase {
                Button(L10n.t("安装完成，开始使用")) { onFinished() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("first-run-finish")
            } else {
                if let hint = coordinator.recommendedAction.stateHint {
                    Text(hint)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("first-run-state-hint")
                }
                Button(coordinator.recommendedAction.buttonTitle) {
                    Task {
                        await coordinator.installAndAuthorize()
                        // R10: after the system "Allow" dialog, bring this
                        // window forward once; never use a floating level.
                        NSApplication.shared.activate(ignoringOtherApps: true)
                        for window in NSApplication.shared.windows
                        where window.canBecomeKey {
                            window.makeKeyAndOrderFront(nil)
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(isBusy)
                .accessibilityIdentifier("first-run-install")

                if case .needsSystemApproval(let reason, _) = coordinator.phase {
                    Text(reason)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                        .frame(maxWidth: 460)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("first-run-approval-reason")
                    if !coordinator.failureFullLog.isEmpty {
                        Text(coordinator.failureFullLog)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: 460)
                            .multilineTextAlignment(.leading)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("first-run-approval-summary")
                    }
                    if coordinator.autoOpenedSettings {
                        Text(L10n.t("已为你打开对应的系统设置页面。完成批准后切回本 App，会自动继续。"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: 460)
                            .multilineTextAlignment(.center)
                            .accessibilityIdentifier("first-run-settings-opened")
                    }
                }
                if case .needsRelocation(let reason) = coordinator.phase {
                    Text(reason)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                        .frame(maxWidth: 460)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("first-run-relocation-reason")
                    Text(L10n.t("检测到 App 正从 macOS 临时隔离路径运行。请退出后，用访达把本 App 拖入「应用程序」文件夹，再从那里打开。"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 460)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("first-run-relocation-guidance")
                    Button(L10n.t("打开“应用程序”文件夹")) {
                        coordinator.openApplicationsFolder()
                    }
                    .accessibilityIdentifier("first-run-open-applications")
                }
                if case .failed(let message) = coordinator.phase {
                    Text(message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                        .frame(maxWidth: 460)
                        .multilineTextAlignment(.center)
                    if !coordinator.failureFullLog.isEmpty {
                        Text(coordinator.failureFullLog)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: 460)
                            .multilineTextAlignment(.leading)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("first-run-failure-summary")
                        DisclosureGroup(L10n.t("展开完整输出")) {
                            ScrollView {
                                Text(coordinator.failureFullLog)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 160)
                        }
                        .font(.system(size: 11))
                        .frame(maxWidth: 460)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(28)
        .frame(minWidth: 560, minHeight: 320)
        .onAppear {
            NSApplication.shared.activate(ignoringOtherApps: true)
            NSApplication.shared.windows.first(where: { $0.canBecomeKey })?
                .makeKeyAndOrderFront(nil)
        }
        .task { await coordinator.silentCheck() }
    }

    private var isBusy: Bool {
        switch coordinator.phase {
        case .installing, .verifying, .checking: return true
        default: return false
        }
    }

    private var statusLine: String {
        switch coordinator.phase {
        case .checking: return L10n.t("正在检查组件与授权状态…")
        case .needsInstall:
            switch coordinator.recommendedAction {
            case .upgrade: return L10n.t("需要升级组件并授权后才能使用完整功能。")
            case .repair: return L10n.t("组件异常或残留，需要修复并授权后才能使用完整功能。")
            default: return L10n.t("需要安装组件并授权后才能使用完整功能。")
            }
        case .installing(let action):
            switch action {
            case .install: return L10n.t("正在安装组件，请在系统对话框中确认…")
            case .upgrade: return L10n.t("正在更新组件，请在系统对话框中确认…")
            case .repair: return L10n.t("正在修复组件，请在系统对话框中确认…")
            case .verifyOnly, .redetect: return L10n.t("正在检查组件…")
            }
        case .verifying: return L10n.t("正在验证连通性与版本…")
        case .needsSystemApproval: return L10n.t("需要在系统设置中批准一次。")
        case .needsRelocation: return L10n.t("需要先把本 App 移到「应用程序」文件夹。")
        case .ready: return L10n.t("组件已就绪，授权验证通过。")
        case .failed: return L10n.t("安装未完成。")
        }
    }
}


/// R7 根部闸门：未就绪时只显示「安装并授权」，就绪后直接进入主界面。
/// 抹盘 Restore 的二次确认位于主界面内部，不受此闸门影响。
struct FirstRunRootGate: View {
    @ObservedObject var coordinator: FirstRunSetupCoordinator

    /// 纯决策：未就绪（例如 Helper 已被卸载）⇒ 必须显示「安装并授权」。
    static func showsOnboarding(isReady: Bool, bypassesOnboarding: Bool) -> Bool {
        !isReady && !bypassesOnboarding
    }

    private var bypassesOnboarding: Bool {
        UIFixture.isActive
            || ProcessInfo.processInfo.environment["MRA_SKIP_FIRST_RUN"] == "1"
    }

    var body: some View {
        Group {
            if !Self.showsOnboarding(
                isReady: coordinator.isReady,
                bypassesOnboarding: bypassesOnboarding) {
                ContentView()
            } else {
                FirstRunSetupView(coordinator: coordinator) {
                    coordinator.finish()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .mraHelperUninstalled)) { _ in
            // P1-4：卸载成功后复位引导状态。
            coordinator.resetAfterUninstall()
        }
    }
}
