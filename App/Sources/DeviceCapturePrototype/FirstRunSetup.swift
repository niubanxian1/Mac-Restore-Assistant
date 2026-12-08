import Foundation
import AppKit

/// R7：首次打开「一次安装授权」的纯决策逻辑（可离线测试）。
enum FirstRunSetupAction: Equatable {
    case install      // 未安装
    case upgrade      // 已知旧版 / 后端待更新
    case repair       // 文件不完整 / 服务异常
    case verifyOnly   // 已安装且健康，只需连通性校验
    case redetect     // 状态未知或检测失败：先检测再决定

    /// 覆盖升级时只修真正变更/失效的组件；已就绪不重复安装。
    static func decide(kind: HelperEnvironmentKind) -> FirstRunSetupAction {
        switch kind {
        case .notInstalled: return .install
        case .knownLegacy, .backendNeedsUpdate: return .upgrade
        case .currentUnhealthy, .mixedKnown: return .repair
        case .currentHealthy: return .verifyOnly
        case .unknown, .detectFailed: return .repair
        }
    }

    /// 把 `decide(kind:)` 与动作门禁的 `allowedActions` 对齐。
    ///
    /// P0：首屏按钮绝不能展示一个 `perform()` 会拒绝的动作。若首选动作不在
    /// 当前快照的白名单内，按语义家族挑选一个被允许的动作；一个都不允许时
    /// 返回 `.redetect`（不执行任何管理命令），由界面提示重新检测。
    ///
    /// R11.31.20（P2-7）区分两种「空」：
    /// - `nil` = 调用方**尚未提供**动作快照 → 直接采用语义首选（兼容旧调用）；
    /// - `[]` = 权威快照**确实没有任何**可用管理动作 → 候选全部失败后 `.redetect`，
    ///   绝不让界面展示一个必然被 `perform()` 拒绝的死按钮。
    static func resolve(
        kind: HelperEnvironmentKind,
        allowedActions: [HelperManagementAction]?
    ) -> FirstRunSetupAction {
        let preferred = decide(kind: kind)
        guard let allowedActions else { return preferred }
        let allowed = Set(allowedActions)
        if preferred.managementAction == nil {
            return preferred
        }
        if let management = preferred.managementAction,
           allowed.contains(management) {
            return preferred
        }
        let candidates: [FirstRunSetupAction]
        switch kind {
        case .notInstalled:
            candidates = [.install]
        case .knownLegacy, .backendNeedsUpdate:
            candidates = [.upgrade, .repair, .install]
        case .currentUnhealthy, .mixedKnown, .unknown, .detectFailed:
            candidates = [.repair, .install, .upgrade]
        case .currentHealthy:
            return .verifyOnly
        }
        for candidate in candidates {
            if let management = candidate.managementAction,
               allowed.contains(management) {
                return candidate
            }
        }
        return .redetect
    }

    /// 四种状态的按钮语义（R7.2）：未安装 / 旧版升级 / 残留修复 / 已就绪。
    var buttonTitle: String {
        switch self {
        case .install: return L10n.t("安装并授权")
        case .upgrade: return L10n.t("升级并授权")
        case .repair: return L10n.t("修复并授权")
        case .verifyOnly, .redetect: return L10n.t("重新检测")
        }
    }

    /// 需要在按钮上方明说的检测结论（不显示长篇教程）。
    var stateHint: String? {
        switch self {
        case .upgrade: return L10n.t("检测到旧版组件，将原地升级。")
        case .repair: return L10n.t("检测到组件异常或残留，将修复后授权。")
        case .redetect: return L10n.t("Helper 状态尚未稳定，请重新检测。")
        case .install, .verifyOnly: return nil
        }
    }

    var managementAction: HelperManagementAction? {
        switch self {
        case .install: return .install
        case .upgrade: return .upgrade
        case .repair: return .repair
        case .verifyOnly, .redetect: return nil
        }
    }
}

/// 首次打开的唯一主入口：安装并授权。
///
/// 设计约束（R7）：
/// - 只做「安装 + 授权 + 连通性」，**绝不**触碰抹盘 Restore 的二次确认；
/// - 全部异步、带超时，绝不阻塞主线程；
/// - 仅当确实需要系统设置批准时，才打开设置页并在 App 重新激活后自动续跑。
@MainActor
final class FirstRunSetupCoordinator: ObservableObject {
    enum Phase: Equatable {
        case checking
        case needsInstall
        case installing(action: FirstRunSetupAction)
        case verifying
        case needsSystemApproval(reason: String, settingsURL: URL?)
        /// App 位于 macOS 临时隔离路径或不可写卷：诚实引导用户移动 App，绝不跳系统设置。
        case needsRelocation(reason: String)
        case ready
        case failed(String)
    }

    /// 注入点：生产用 HelperEnvironment，测试用假实现。
    struct Dependencies {
        var currentKind: () -> HelperEnvironmentKind
        /// 当前快照允许的管理动作。用于保证首屏按钮动作一定可执行；
        /// `nil` 表示调用方未提供（测试兼容），此时退回 `decide(kind:)`；
        /// `[]` 表示权威快照确认没有任何可用动作 ⇒ 候选回退后 `.redetect`。
        var currentAllowedActions: () -> [HelperManagementAction]? = { nil }
        var perform: (HelperManagementAction) async -> Void
        var authorizationFailure: () -> HelperAuthorizationFailure?
        var redetect: () -> Void
        /// R11.32A4（GPT #3）：等待异步探测结果返回。
        /// 默认空实现保持既有同步测试/调用方语义；生产装配为
        /// `await helper.redetectAsync()`，只有最新有效代次返回后才继续。
        var awaitRedetect: () async -> Void = {}
        var verifyDeepHelper: () async -> Bool
        var verifyHandshake: () async -> Bool
        /// 返回是否真的打开了系统设置（只有 true 才能对用户说"已为你打开"）。
        var openSettings: (URL?) -> Bool
        /// 打开 /Applications（App Translocation 的诚实引导）。
        var openApplicationsFolder: () -> Void
        /// 最近一次管理命令的真实失败摘要（exit + stderr）。
        var lastManagementFailureSummary: () -> String?
        /// 完整命令输出（"展开完整输出"用）。
        var lastManagementFullLog: () -> String
        var requestActivationObserver: (@escaping () -> Void) -> NSObjectProtocol?
        var removeObserver: (NSObjectProtocol?) -> Void
    }

    @Published private(set) var phase: Phase = .checking
    /// 当前应展示的主操作（决定按钮文案与提示）。
    @Published private(set) var recommendedAction: FirstRunSetupAction = .install
    /// 是否真的自动打开了系统设置（决定界面是否可以说"已为你打开…"）。
    @Published private(set) var autoOpenedSettings = false
    /// 管理命令失败的完整输出（可展开）。
    @Published private(set) var failureFullLog: String = ""
    /// 失败摘要（exit + stderr 末几行），与完整输出分开显示。
    @Published private(set) var failureSummary: String = ""
    @Published private(set) var isReady = false
    @Published private(set) var didInstallAnything = false

    private let dependencies: Dependencies
    private var activationToken: NSObjectProtocol?
    private var isRunning = false
    /// P1-4：切回 App 只自动续跑一次，避免反复弹管理员密码框。
    private var autoResumeAttempted = false

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    deinit {
        if let activationToken {
            NotificationCenter.default.removeObserver(activationToken)
        }
    }

    /// 启动时静默检查：全部可用 ⇒ 直接进入主界面（不显示安装引导）。
    func silentCheck() async {
        phase = .checking
        dependencies.redetect()
        await dependencies.awaitRedetect()
        let kind = dependencies.currentKind()
        recommendedAction = FirstRunSetupAction.resolve(
            kind: kind,
            allowedActions: dependencies.currentAllowedActions())
        switch recommendedAction {
        case .verifyOnly:
            let handshake = await dependencies.verifyHandshake()
            let deep = await dependencies.verifyDeepHelper()
            if handshake && deep {
                phase = .ready
                isReady = true
                return
            }
            phase = .needsInstall
        default:
            phase = .needsInstall
        }
    }

    /// 「安装并授权」：串联安装 → 联网校验 → 深诊组件 → 握手。
    func installAndAuthorize() async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }

        dependencies.redetect()
        await dependencies.awaitRedetect()
        let action = FirstRunSetupAction.resolve(
            kind: dependencies.currentKind(),
            allowedActions: dependencies.currentAllowedActions())
        if action == .redetect {
            // 没有可执行管理动作：绝不调用 perform()（否则会返回
            // actionNotAllowed 的死按钮），而是明确要求重新检测。
            recommendedAction = action
            autoOpenedSettings = false
            phase = .failed(L10n.t("Helper 状态尚未稳定，请点击按钮重新检测。"))
            return
        }
        recommendedAction = action
        if let management = action.managementAction {
            phase = .installing(action: action)
            await dependencies.perform(management)
            didInstallAnything = true
            if let failure = dependencies.authorizationFailure() {
                let summary = dependencies.lastManagementFailureSummary() ?? ""
                failureSummary = summary
                failureFullLog = dependencies.lastManagementFullLog()
                switch failure.kind {
                case .translocated, .notInApplications, .signatureInvalid:
                    // 移动 App 才能解决，绝不归因于"系统设置批准"（R7.3）。
                    autoOpenedSettings = false
                    phase = .needsRelocation(reason: failure.headline)
                    return
                case .requiresApproval, .automationDenied:
                    // 只有真正需要"系统设置批准"的分类才允许跳设置（R7.4）。
                    phase = .needsSystemApproval(
                        reason: failure.headline,
                        settingsURL: failure.settingsURL)
                    if let url = failure.settingsURL {
                        let opened = dependencies.openSettings(url)
                        autoOpenedSettings = opened
                        if opened { observeActivation() }
                    } else {
                        autoOpenedSettings = false
                    }
                default:
                    // 脚本非零退出（如 INSTALL_ABORT: quarantine present …）属于
                    // 真实命令失败，必须展示 exit + stderr，绝不打开系统设置。
                    autoOpenedSettings = false
                    let headline = failure.detail.isEmpty
                        ? failure.headline
                        : failure.headline + "：" + failure.detail
                    phase = .failed(headline)
                }
                return
            }
        }

        phase = .verifying
        dependencies.redetect()
        await dependencies.awaitRedetect()
        guard dependencies.currentKind() == .currentHealthy else {
            // 安装完成但服务尚未就绪：给出可重试的明确状态，不臆测成功。
            // P1-4：安装完成但服务仍不健康 ≠ 需要系统设置批准；这是失败态。
            autoOpenedSettings = false
            phase = .failed(L10n.t("组件已安装，但系统服务尚未就绪，请重试或稍后在设置中修复。"))
            return
        }
        let deep = await dependencies.verifyDeepHelper()
        guard deep else {
            phase = .failed(L10n.t("深度诊断组件校验失败，请重新打开 App 后再试。"))
            return
        }
        let handshake = await dependencies.verifyHandshake()
        guard handshake else {
            phase = .failed(L10n.t("Helper 连通性验证未通过，请重试。"))
            return
        }
        autoOpenedSettings = false
        phase = .ready
        isReady = true
    }

    /// 系统设置批准后切回 App：自动复查并接着跑完剩余步骤。
    func applicationDidBecomeActive() async {
        guard case .needsSystemApproval = phase else { return }
        guard !autoResumeAttempted else { return }
        autoResumeAttempted = true
        dependencies.redetect()
        await dependencies.awaitRedetect()
        let kind = dependencies.currentKind()
        if kind == .currentHealthy {
            phase = .verifying
            let deep = await dependencies.verifyDeepHelper()
            let handshake = await dependencies.verifyHandshake()
            if deep && handshake {
                phase = .ready
                isReady = true
            } else {
                autoOpenedSettings = false
                phase = .needsSystemApproval(
                    reason: L10n.t("组件已就绪，但校验仍未通过。"),
                    settingsURL: nil)
            }
        } else {
            // 仍需批准：保持状态，不下结论、不假装成功。
            await installAndAuthorize()
        }
    }

    /// App Translocation / 非 /Applications：诚实引导 + 一键打开"应用程序"文件夹。
    func openApplicationsFolder() {
        dependencies.openApplicationsFolder()
    }

    /// 卸载 Helper 成功后必须复位引导状态（否则下次打开会以为已就绪）。
    func resetAfterUninstall() {
        isReady = false
        autoResumeAttempted = false
        autoOpenedSettings = false
        failureFullLog = ""
        recommendedAction = .install
        phase = .needsInstall
    }

    /// 用户点击「安装完成，开始使用」后消失引导。
    func finish() {
        stopObservingActivation()
        isReady = true
    }

    private func observeActivation() {
        guard activationToken == nil else { return }
        activationToken = dependencies.requestActivationObserver { [weak self] in
            guard let self else { return }
            Task { @MainActor in await self.applicationDidBecomeActive() }
        }
    }

    private func stopObservingActivation() {
        dependencies.removeObserver(activationToken)
        activationToken = nil
    }
}
