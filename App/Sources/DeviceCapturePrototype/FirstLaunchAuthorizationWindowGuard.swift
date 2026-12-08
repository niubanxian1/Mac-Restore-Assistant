import AppKit
import CoreGraphics
import Darwin

struct FirstLaunchAuthorizationWindowGuardPolicy {
    static func shouldDefer(hasQuarantine: Bool, alreadyHandled: Bool) -> Bool {
        hasQuarantine && !alreadyHandled
    }

    static func shouldYieldWindowToAuthorizationPrompt(
        authorizationPromptVisible: Bool
    ) -> Bool {
        authorizationPromptVisible
    }

    static func isAuthorizationPromptBundleIdentifier(_ identifier: String?) -> Bool {
        identifier == "com.apple.SecurityAgent"
            || identifier == "com.apple.LocalAuthentication.UIAgent"
    }

    static func hasVisibleAuthorizationWindow(
        ownerPIDs: Set<pid_t>,
        windows: [[String: Any]]
    ) -> Bool {
        guard !ownerPIDs.isEmpty else { return false }
        return windows.contains { window in
            let ownerPID = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
            let alpha = (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            return ownerPID.map(ownerPIDs.contains) == true && alpha > 0
        }
    }
}

@MainActor
final class MRAApplicationDelegate: NSObject, NSApplicationDelegate {
    private static weak var captureOwner: CaptureModel?
    private static weak var restoreOwner: RestoreWorkspaceModel?
    private static weak var deviceOwner: DeviceControlModel?

    /// P1-6：终止回复必须恰好一次；3s 兜底 timer 成功后取消。
    private(set) static var terminationReplyIssued = false
    private static var terminationFallback: DispatchWorkItem?
    /// R11.32A4（Track 3）：是否正在等待用户对「保存/丢弃/取消」做真实选择。
    /// 等待期间**绝不**启动 3s 自动允许退出兜底；重复退出只挂起、不重复弹窗。
    private(set) static var isAwaitingTerminationDecision = false
    /// 仅供单测断言：是否真的排过兜底 timer（等待选择期间必须为 false）。
    private(set) static var terminationFallbackScheduled = false

    // MARK: R11.32A4（Track 3）终止流程测试注入点（生产全为 nil）

    /// 假告警呈现器：断言「立即返回 .terminateCancel 后异步提示」与
    /// 「关窗/取消 → 零丢弃、零退出」而不真实弹窗。
    static var terminationAlertPresenterOverride: NonBlockingAlertPresenting?
    /// 强制终止决策（避免测试依赖全局会话状态）。
    static var terminationDecisionOverride: (() -> TerminationDecision)?
    /// 捕获模型是否仍需退出决策（代替真实 CaptureModel 实例）。
    static var captureNeedsTerminationDecisionOverride: Bool?
    /// 代替真实 `capture.shutdownForTermination(save:)` 的退出清理。
    static var terminationShutdownOverride: ((Bool) async -> Void)?
    /// 代替真实 `sender.reply(toApplicationShouldTerminate:)` 的回复 seam。
    static var terminationReplySink: ((Bool) -> Void)?

    /// 单测 defer 复位：绝不把测试注入泄漏到其它用例。
    static func resetTerminationTestOverrides() {
        terminationAlertPresenterOverride = nil
        terminationDecisionOverride = nil
        captureNeedsTerminationDecisionOverride = nil
        terminationShutdownOverride = nil
        terminationReplySink = nil
        terminationReplyIssued = false
        terminationFallback?.cancel()
        terminationFallback = nil
        isAwaitingTerminationDecision = false
        terminationFallbackScheduled = false
    }

    private static var captureNeedsTerminationDecision: Bool {
        if let override = captureNeedsTerminationDecisionOverride {
            return override
        }
        return captureOwner?.needsTerminationDecision == true
    }

    static func registerCapture(_ capture: CaptureModel) {
        captureOwner = capture
    }

    /// P1-6：注册设备观察模型，供 applicationWillTerminate 同步停止观察。
    static func registerDevice(_ device: DeviceControlModel) {
        deviceOwner = device
    }

    static func registerRestore(_ restore: RestoreWorkspaceModel) {
        restoreOwner = restore
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        FirstLaunchAuthorizationWindowGuard.configureForLaunch()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        FirstLaunchAuthorizationWindowGuard.beginDeferralIfNeeded()
        // R11.29：静默截图 harness 专用开关。生产启动保持原有置前行为；只有
        // 截图脚本设置该变量时，才不抢前台焦点。
        guard ProcessInfo.processInfo.environment[
            "MRA_UI_SILENT_CAPTURE"] != "1" else { return }
        // R7.3：点完系统设置「仍要打开」后，App 窗口必须置前而不是藏在最底下。
        NSApplication.shared.activate(ignoringOtherApps: true)
        for window in NSApplication.shared.windows where window.canBecomeKey {
            window.makeKeyAndOrderFront(nil)
        }
        // 首次启动守卫若未真正退让（无可见授权窗），SwiftUI Window 可能晚一
        // 拍才创建；这里补一次异步置前，绝不压底/反激活。
        DispatchQueue.main.async {
            guard ProcessInfo.processInfo.environment[
                "MRA_UI_SILENT_CAPTURE"] != "1",
                !FirstLaunchAuthorizationWindowGuard
                    .isActivelyYieldingToAuthorizationPrompt else { return }
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            NSApplication.shared.activate(ignoringOtherApps: true)
            for window in NSApplication.shared.windows where window.canBecomeKey {
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // 用户从系统设置切回时也把主窗口提到最前（但绝不抢已经在前台的其它窗口）。
        for window in NSApplication.shared.windows where window.isVisible && window.canBecomeKey {
            window.orderFront(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// 终止决策：**真实委托方法**与服务端共用同一实现，测试直接断言它，
    /// 因此不再是被测试空转的"装饰枚举"（R5.1 收尾）。
    enum TerminationDecision: Equatable {
        case allowNow
        case blockDeepSession
        case blockRestoreTask
        case blockActiveOperation
        case askCaptureDecision

        var blocksTermination: Bool {
            switch self {
            case .allowNow, .askCaptureDecision: return false
            case .blockDeepSession, .blockRestoreTask, .blockActiveOperation:
                return true
            }
        }
    }

    enum TerminationPolicy {
        static func decide(
            deepSessionActive: Bool,
            restoreTaskActive: Bool,
            captureNeedsDecision: Bool,
            coordinatorBusy: Bool = false
        ) -> TerminationDecision {
            if deepSessionActive { return .blockDeepSession }
            if coordinatorBusy { return .blockActiveOperation }
            if restoreTaskActive { return .blockRestoreTask }
            if captureNeedsDecision { return .askCaptureDecision }
            return .allowNow
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 决策完全由 TerminationPolicy 给出；这里只负责按决策呈现提示（R5.1）。
        let decision = Self.terminationDecisionOverride?()
            ?? TerminationPolicy.decide(
                deepSessionActive: DeepRestoreSessionRegistry.isDeepSessionActive,
                restoreTaskActive: Self.restoreOwner?.isRestoreTaskActive == true,
                captureNeedsDecision: Self.captureNeedsTerminationDecision,
                coordinatorBusy: ActiveOperationCoordinator.shared.isBusy)
        switch decision {
        case .blockDeepSession:
            // 深度诊断会话运行中：无条件阻断退出，避免断管把子进程打成 SIGPIPE（P0-2）。
            // R11.32A4（Track 3）：立即返回 .terminateCancel，随后异步非阻塞提示。
            Self.presentBlockingTerminationNotice(
                messageText: L10n.t("深度诊断 Restore 会话正在运行"),
                informativeText: L10n.t("会话进行中退出会中断诊断管道。请等待会话结束，或在弹窗中停止诊断进程后再退出。"))
            return .terminateCancel
        case .blockActiveOperation:
            Self.presentBlockingTerminationNotice(
                messageText: L10n.t("当前有恢复或诊断会话正在运行"),
                informativeText: L10n.t("会话进行中退出会中断操作。请等待会话结束，或先在页内请求停止后再退出。"))
            return .terminateCancel
        case .blockRestoreTask:
            Self.presentBlockingTerminationNotice(
                messageText: "Restore 任务仍在准备、运行或收尾",
                informativeText: "请在“固件与恢复”页面等待任务结束，或明确请求取消后再退出。应用不会静默终止 Restore 的生命周期。")
            return .terminateCancel
        case .allowNow:
            guard Self.captureOwner != nil
                    || Self.terminationShutdownOverride != nil else {
                return .terminateNow
            }
            // P1-6：异步 capture 关闭绝不能阻塞 MainActor；用 terminateLater +
            // 恰好一次 reply 的 3s 兜底。同步清理留给 applicationWillTerminate。
            Self.deferTermination(sender, save: false)
            return .terminateLater
        case .askCaptureDecision:
            break
        }
        guard Self.captureNeedsTerminationDecision else {
            return .terminateNow
        }
        // R11.32A4（Track 3）：返回 .terminateLater 等真实用户选择；关窗/无窗口/
        // 取消都不得默认丢日志或默认退出，等待期间绝不启动自动退出兜底。
        return Self.awaitCaptureTerminationChoice(sender)
    }

    /// 阻断类提示：立即返回后异步非阻塞展示，绝不 `runModal()`。
    private static func presentBlockingTerminationNotice(
        messageText: String,
        informativeText: String
    ) {
        let alert = NSAlert()
        alert.messageText = messageText
        alert.informativeText = informativeText
        alert.addButton(withTitle: L10n.t("返回"))
        let presenter = terminationAlertPresenterOverride
            ?? NonBlockingAlert.presenter
        presenter.present(alert) { _ in }
    }

    /// 等待用户对「保存原始日志 / 丢弃 / 取消」做真实选择。
    private static func awaitCaptureTerminationChoice(
        _ sender: NSApplication
    ) -> NSApplication.TerminateReply {
        guard !isAwaitingTerminationDecision else {
            // 等待期间的重复退出请求只挂起，不重复弹窗、不重复回复。
            return .terminateLater
        }
        isAwaitingTerminationDecision = true
        let alert = NSAlert()
        alert.messageText = "日志采集尚未安全结束"
        alert.informativeText = "请选择退出前如何处理当前原始日志。证据包不会自动生成。"
        alert.addButton(withTitle: "保存原始日志并退出")
        alert.addButton(withTitle: "丢弃本次日志并退出")
        alert.addButton(withTitle: "取消")
        let presenter = terminationAlertPresenterOverride
            ?? NonBlockingAlert.presenter
        presenter.present(alert) { response in
            MainActor.assumeIsolated {
                handleCaptureTerminationChoice(response, sender: sender)
            }
        }
        // 关键：等待用户选择期间不排 3s 自动允许退出兜底。
        return .terminateLater
    }

    private static func handleCaptureTerminationChoice(
        _ response: NSApplication.ModalResponse,
        sender: NSApplication
    ) {
        guard isAwaitingTerminationDecision else { return }
        isAwaitingTerminationDecision = false
        switch response {
        case .alertFirstButtonReturn:
            deferTermination(sender, save: true)
        case .alertSecondButtonReturn:
            deferTermination(sender, save: false)
        default:
            // 关窗 / 无窗口 / 取消：不丢弃日志、不退出；每轮退出只回复一次。
            replyTermination(false, sender: sender)
        }
    }

    /// 在后台 Async 清理完成后回复退出；3s 兜底保证 App 不会卡在退出中。
    ///
    /// R11.32A4（Track 3）：本函数只在**用户已明确选择**后调用（保存/丢弃），
    /// 等待用户选择期间绝不排任何兜底 timer。reply 恰好一次；成功后取消兜底。
    private static func deferTermination(
        _ sender: NSApplication,
        save: Bool
    ) {
        terminationFallback?.cancel()
        let fallback = DispatchWorkItem {
            replyTermination(true, sender: sender)
        }
        terminationFallback = fallback
        terminationFallbackScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: fallback)
        Task { @MainActor in
            if let shutdown = terminationShutdownOverride {
                await shutdown(save)
            } else if let capture = captureOwner {
                await capture.shutdownForTermination(save: save)
            }
            replyTermination(true, sender: sender)
        }
    }

    private static func replyTermination(
        _ allow: Bool,
        sender: NSApplication
    ) {
        guard !terminationReplyIssued else { return }
        terminationReplyIssued = true
        terminationFallback?.cancel()
        terminationFallback = nil
        terminationFallbackScheduled = false
        isAwaitingTerminationDecision = false
        if let sink = terminationReplySink {
            sink(allow)
        } else {
            sender.reply(toApplicationShouldTerminate: allow)
        }
        if !allow {
            // 取消退出后应用继续运行：允许下一轮 Cmd-Q 重新决策，
            // 但每一轮仍严格只回复一次。
            terminationReplyIssued = false
        }
    }

    /// P1-6：仅做同步清理，绝不 await MainActor Task、绝不 sleep-loop。
    /// 异步 capture 关闭已在 applicationShouldTerminate 完成。
    func applicationWillTerminate(_ notification: Notification) {
        Self.deviceOwner?.stopObservation()
        TargetModelReadOnlyResolver.shutdown()
        OwnedChildProcessRegistry.terminateAllSync(timeout: 1.0)
    }
}

/// On the first launch of a quarantined build, Gatekeeper can launch the App
/// while SecurityAgent is asking for the administrator password. Keep this
/// App's regular window behind that authorization session, then restore it once
/// SecurityAgent exits. The App remains a normal responsive Dock application;
/// changing activation policy or hiding the process makes LaunchServices treat
/// the first launch as failed/not responding.
@MainActor
enum FirstLaunchAuthorizationWindowGuard {
    private static let handledKeyPrefix = "mra.firstLaunchAuthorizationWindowGuard.handled."
    private static let pollInterval: TimeInterval = 0.15
    private static let authorizationAbsencePolls = 4
    private static let noAuthorizationPromptTimeout: TimeInterval = 2.0
    private static let hardTimeout: TimeInterval = 180

    private static var configuredForLaunch = false
    private static var deferring = false
    private static var sawAuthorizationPrompt = false
    private static var authorizationAbsentCount = 0
    private static var launchTime = Date.distantPast
    private(set) static var isActivelyYieldingToAuthorizationPrompt = false

    static func configureForLaunch(
        bundle: Bundle = .main,
        defaults: UserDefaults = .standard
    ) {
        guard !configuredForLaunch else { return }
        configuredForLaunch = true
        launchTime = Date()

        let hasQuarantine = bundleHasQuarantine(bundle.bundleURL)
        let alreadyHandled = defaults.bool(forKey: handledKey(for: bundle))
        var shouldDefer = FirstLaunchAuthorizationWindowGuardPolicy.shouldDefer(
            hasQuarantine: hasQuarantine,
            alreadyHandled: alreadyHandled)
#if DEBUG
        if ProcessInfo.processInfo.environment["MRA_FORCE_FIRST_LAUNCH_GUARD"] == "1" {
            shouldDefer = true
        }
#endif
        deferring = shouldDefer
    }

    static func beginDeferralIfNeeded(
        defaults: UserDefaults = .standard
    ) {
        guard deferring else { return }
        // R11.31.16：启动瞬间绝不盲目 orderBack/deactivate；先被动观察。
        DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval) {
            pollAuthorizationPrompt(defaults: defaults)
        }
    }

    private static func pollAuthorizationPrompt(defaults: UserDefaults) {
        guard deferring else { return }
        let promptVisible = authorizationPromptIsVisible()
        if FirstLaunchAuthorizationWindowGuardPolicy
            .shouldYieldWindowToAuthorizationPrompt(
                authorizationPromptVisible: promptVisible) {
            // 只有确实看到可见授权窗才退让。
            sendWindowsBehindAuthorizationPrompt()
            sawAuthorizationPrompt = true
            isActivelyYieldingToAuthorizationPrompt = true
            authorizationAbsentCount = 0
        } else if sawAuthorizationPrompt {
            authorizationAbsentCount += 1
            if authorizationAbsentCount >= authorizationAbsencePolls {
                restoreApplication(defaults: defaults)
                return
            }
        }

        let elapsed = Date().timeIntervalSince(launchTime)
        if !sawAuthorizationPrompt && elapsed >= noAuthorizationPromptTimeout {
            restoreApplication(defaults: defaults)
            return
        }
        if elapsed >= hardTimeout {
            restoreApplication(defaults: defaults)
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval) {
            pollAuthorizationPrompt(defaults: defaults)
        }
    }

    private static func sendWindowsBehindAuthorizationPrompt() {
        // Keep the process and windows alive so LaunchServices completes a
        // normal App check-in. Only move the window behind the system prompt.
        for window in NSApplication.shared.windows where window.canBecomeMain {
            window.orderBack(nil)
        }
        NSApplication.shared.deactivate()
    }

    private static func authorizationPromptIsVisible() -> Bool {
        let ownerPIDs = Set(
            NSRunningApplication.runningApplications(
                withBundleIdentifier: "com.apple.SecurityAgent").map(\.processIdentifier)
            + NSRunningApplication.runningApplications(
                withBundleIdentifier: "com.apple.LocalAuthentication.UIAgent").map(\.processIdentifier))
        let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID) as? [[String: Any]] ?? []
        return FirstLaunchAuthorizationWindowGuardPolicy.hasVisibleAuthorizationWindow(
            ownerPIDs: ownerPIDs,
            windows: windows)
    }

    private static func restoreApplication(defaults: UserDefaults) {
        guard deferring else { return }
        deferring = false
        isActivelyYieldingToAuthorizationPrompt = false
        defaults.set(true, forKey: handledKey(for: Bundle.main))
        for window in NSApplication.shared.windows where window.canBecomeMain {
            window.orderFrontRegardless()
            window.makeKey()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            NSRunningApplication.current.activate(options: [
                .activateAllWindows,
                .activateIgnoringOtherApps,
            ])
            NSApplication.shared.activate(ignoringOtherApps: true)
            for window in NSApplication.shared.windows where window.canBecomeMain {
                window.orderFrontRegardless()
                window.makeKey()
            }
            activateThroughLaunchServices()
        }
    }

    private static func activateThroughLaunchServices() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        NSWorkspace.shared.openApplication(
            at: Bundle.main.bundleURL,
            configuration: configuration) { application, _ in
                application?.activate(options: [.activateAllWindows])
            }
    }

    private static func handledKey(for bundle: Bundle) -> String {
        let version = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "unknown"
        return handledKeyPrefix + version
    }

    private static func bundleHasQuarantine(_ url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return getxattr(path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0
        }
    }
}
