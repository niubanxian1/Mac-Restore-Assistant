import Foundation

/// Helper 授权失败的可操作诊断。
///
/// 背景（macOS 26 上「点击后无密码框、界面也无任何反应」）：
/// 现有实现用 `osascript … with administrator privileges` 触发系统授权，但
/// 1. 它在**主线程同步阻塞**执行，授权对话框不出现时 App 连"失败"都渲染不出来；
/// 2. 没有超时，等待可以无限长；
/// 3. 没有分类：取消、TCC 拒绝 AppleEvents、需要到「系统设置 → 登录项与扩展」
///    批准、App 不在 /Applications、未公证、脚本缺失，全部被压成一句
///    "管理命令失败（exit 1）"甚至空字符串。
///
/// 本类型把每一条失败路径变成**明确原因 + 可操作引导 + 可跳转的系统设置**，
/// 任何一种情况都不允许出现静默无反应。
enum HelperAuthorizationFailureKind: String, Equatable {
    case cancelled
    case automationDenied
    case requiresApproval
    case notInApplications
    case translocated
    case signatureInvalid
    case scriptMissing
    case timedOut
    case busy
    case actionNotAllowed
    case executorMissing
    case failed
}

struct HelperAuthorizationFailure: Equatable {
    var kind: HelperAuthorizationFailureKind
    /// 一行原因（界面必须明文展示）。
    var headline: String
    /// 可操作引导（界面必须明文展示）。
    var guidance: String
    /// 可直接跳转的系统设置面板。
    var settingsURL: URL?
    /// 原始输出尾部，便于自助排查；可以为空。
    var detail: String

    var displayText: String {
        var text = headline
        if !guidance.isEmpty { text += "\n" + guidance }
        if !detail.isEmpty { text += "\n" + detail }
        return text
    }
}

enum HelperAuthorizationDiagnosis {
    /// 登录项与扩展（macOS 13+ 的系统设置面板标识）。
    static let loginItemsSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
    /// 隐私与安全性 → 自动化。
    static let automationSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
    /// 隐私与安全性。
    static let privacySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security")

    /// macOS 的 App Translocation 路径：从 DMG/隔离位置直接运行时出现。
    static func isTranslocated(appPath: String) -> Bool {
        appPath.contains("/AppTranslocation/")
    }

    /// 只读挂载判定：用真实 `statfs` 的 `MNT_RDONLY` 标志，而不是一刀切拦 `/Volumes/`
    /// （可写外置卷、网络卷同样允许运行 App）（P1-4）。
    static func isReadOnlyMountedVolume(appPath: String) -> Bool {
        let path = appPath.hasSuffix("/") ? String(appPath.dropLast()) : appPath
        var info = statfs()
        if statfs(path, &info) == 0 {
            return (info.f_flags & UInt32(MNT_RDONLY)) != 0
        }
        // 无法读取挂载信息时，按路径前缀保守判断（仅 DMG 常见位置）。
        return path.hasPrefix("/Volumes/")
    }

    /// 仅用于展示/诊断：不再作为授权门槛（用户可从桌面、下载或任意正常目录运行）。
    static func isInApplications(appPath: String) -> Bool {
        let path = appPath.hasSuffix("/") ? String(appPath.dropLast()) : appPath
        return path.hasPrefix("/Applications/") || path == "/Applications"
            || path.hasPrefix("/System/Applications/")
    }

    /// 权限模型前置检查：在弹出任何系统对话框之前就能判定的失败。
    /// 位置策略（用户明确要求放宽）：
    /// 只拦 `App Translocation` 随机隔离路径与只读挂载卷 `/Volumes/`；
    /// 桌面、下载、任意自定义文件夹一律放行。若系统底层仍返回权限错误，
    /// 由 `classify(result:)` 的 11 类失败给出明文原因与引导。
    static func preflight(
        appPath: String,
        helperScriptExists: Bool
    ) -> HelperAuthorizationFailure? {
        if isTranslocated(appPath: appPath) {
            return HelperAuthorizationFailure(
                kind: .translocated,
                headline: "App 正从只读的临时位置运行（App Translocation），系统不会弹出授权对话框。",
                guidance: "请把 App 拖到「应用程序」文件夹后再打开，然后重试安装 Helper。",
                settingsURL: nil,
                detail: appPath)
        }
        if isReadOnlyMountedVolume(appPath: appPath) {
            return HelperAuthorizationFailure(
                kind: .notInApplications,
                headline: "App 正从只读挂载卷（如 DMG 镜像）运行，无法在该卷内安装特权 Helper。",
                guidance: "请把 App 拖到「应用程序」或任意可写文件夹后重新打开，再执行安装。",
                settingsURL: nil,
                detail: appPath)
        }
        if !helperScriptExists {
            return HelperAuthorizationFailure(
                kind: .scriptMissing,
                headline: "App 内缺少 Helper 管理脚本，安装命令无法执行。",
                guidance: "App 可能被裁剪或复制不完整；请使用完整的候选包重新安装。",
                settingsURL: nil,
                detail: "")
        }
        return nil
    }

    /// 把 `osascript`/管理脚本的退出结果翻译成可操作诊断。成功返回 nil。
    static func classify(result: CommandResult) -> HelperAuthorizationFailure? {
        guard result.exitCode != 0 else { return nil }
        let combined = (result.stderr + "\n" + result.stdout)
        let lowered = combined.lowercased()
        let tail = Self.tail(combined)

        // 只认明确的取消信号，避免把任意 stderr 里的数字误判为取消（评审 F5）。
        if lowered.contains("user canceled") || lowered.contains("(-128)") || lowered.contains("errAEEventNotPermitted(-128)") {
            return HelperAuthorizationFailure(
                kind: .cancelled,
                headline: "已取消管理员授权，管理命令未完成。",
                guidance: "需要安装或修复 Helper 时，请重新点击并在系统对话框中输入管理员密码。",
                settingsURL: nil,
                detail: "")
        }
        if lowered.contains("-1743")
            || lowered.contains("not authorized to send apple events")
            || lowered.contains("not allowed to send apple events")
            || lowered.contains("未获授权发送 apple") {
            return HelperAuthorizationFailure(
                kind: .automationDenied,
                headline: "系统拒绝了本 App 的自动化（Apple Events）授权，因此不会出现密码框。",
                guidance: "请到「系统设置 → 隐私与安全性 → 自动化」允许本 App 控制「系统事件」，然后重试。",
                settingsURL: automationSettingsURL,
                detail: tail)
        }
        if lowered.contains("operation not permitted")
            || lowered.contains("not permitted")
            || lowered.contains("permission denied") {
            return HelperAuthorizationFailure(
                kind: .automationDenied,
                headline: "系统安全策略拒绝了本次授权请求。",
                guidance: "请到「系统设置 → 隐私与安全性」检查自动化/App 管理授权，或在「登录项与扩展」中批准后重试。",
                settingsURL: privacySettingsURL,
                detail: tail)
        }
        if lowered.contains("must be approved")
            || lowered.contains("requires approval")
            || lowered.contains("needs to be approved") {
            return HelperAuthorizationFailure(
                kind: .requiresApproval,
                headline: "Helper 已登记，但仍需你在系统设置中批准。",
                guidance: "请到「系统设置 → 通用 → 登录项与扩展」批准本 App 的后台项，然后回到这里点「重新检测」。",
                settingsURL: loginItemsSettingsURL,
                detail: tail)
        }
        return HelperAuthorizationFailure(
            kind: .failed,
            headline: "管理命令失败，未自动重试。",
            guidance: "请查看下方输出尾部；如为权限相关，请检查「系统设置 → 隐私与安全性」与「登录项与扩展」。",
            settingsURL: privacySettingsURL,
            detail: "exit=\(result.exitCode)\n" + tail)
    }

    static func timedOut(seconds: Int) -> HelperAuthorizationFailure {
        HelperAuthorizationFailure(
            kind: .timedOut,
            headline: "等待系统授权超时，已停止等待。",
            guidance: "授权对话框可能被其它窗口遮挡或未出现。请先把 App 置于前台，并确认「系统设置 → 隐私与安全性」允许后重试。注意：本页只是停止等待，系统里已发出的授权请求可能仍在等待你的确认。",
            settingsURL: privacySettingsURL,
            detail: "timeout=\(seconds)s")
    }

    static func reconciliationRequired() -> HelperAuthorizationFailure {
        HelperAuthorizationFailure(
            kind: .timedOut,
            headline: "上一次授权请求尚未对账，已暂停发起新的管理动作。",
            guidance: "请先在系统里确认或取消上一次的授权请求，然后点「重新检测」；这样可以避免两次安装/卸载重叠。",
            settingsURL: privacySettingsURL,
            detail: "")
    }

    static func busy() -> HelperAuthorizationFailure {
        HelperAuthorizationFailure(
            kind: .busy,
            headline: "已有管理操作进行中。",
            guidance: "请等待当前操作结束；若长时间无响应，请回到本页重新检测。",
            settingsURL: nil,
            detail: "")
    }

    static func actionNotAllowed() -> HelperAuthorizationFailure {
        HelperAuthorizationFailure(
            kind: .actionNotAllowed,
            headline: "当前 Helper 状态不提供该管理动作。",
            guidance: "请先点「重新检测」让状态刷新，再选择可用动作。",
            settingsURL: nil,
            detail: "")
    }

    static func executorMissing() -> HelperAuthorizationFailure {
        HelperAuthorizationFailure(
            kind: .executorMissing,
            headline: "未配置命令执行器，无法执行管理命令。",
            guidance: "这是包装/测试构建的限制；请使用正式候选包。",
            settingsURL: nil,
            detail: "")
    }

    private static func tail(_ text: String, lines: Int = 4) -> String {
        let picked = text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(lines)
        return picked.joined(separator: "\n")
    }
}
