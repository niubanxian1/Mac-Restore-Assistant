import AppKit
import SwiftUI
import Combine
import UniformTypeIdentifiers

/// R11.30（P0-2 / P0-3）：「固件与快速恢复」快捷卡的两种模式。
enum PortQuickRestoreMode: String, CaseIterable, Identifiable {
    case standard
    case deepDiagnosis

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "标准恢复"
        case .deepDiagnosis: return "深度诊断"
        }
    }
}

/// R11.30（P0-2 / P0-3）：主页快捷卡的父层动作。确认弹窗与 DeepRestoreSheet
/// 统一由共享父层（`MinimalWorkbenchView`）持有，卡本身只发请求。
struct QuickRestoreActions {
    /// R11.32A（A1-4）：严格按**本口目标 ID** 发起，父层不再兜底读全局选中目标。
    var startRestore: (String) -> Void = { _ in }
    var startRevive: (String) -> Void = { _ in }
    var startDeepDiagnosis: (String?) -> Void = { _ in }
    var openDetailedRestore: () -> Void = {}
    /// R11.32A2 补充（修补 1.2）：DFU/恢复设备未归属到本口时的一键跳转。
    var openPortBinding: () -> Void = {}
}

// MARK: - R11.32A8（Track 2）失败维修提示 + 可操作撤销横幅
//
// 纯投影层：只决定「哪一条失败终态属于当前端口 + 当前设备 ECID」与「横幅怎么
// 显示」，不启动任务、不写历史、不改终态。冻结类型
// `QuickRestoreRevocationReason` 由 Track 1 在
// `RestoreFailureHardwareDiagnostic.swift` 统一定义，本文件只消费，绝不重复声明。

/// R11.32A8（Track 2）：失败横幅归属所需的最小「当前设备」事实。
///
/// 同口换板后端口键不变；只有 ECID 能证明「还是上一台机器」。空端口键 /
/// 空 ECID 一律 fail-closed（不显示横幅），绝不拿别口或别机的结果冒充本口。
struct QuickRestoreFailureCurrentDevice: Equatable, Sendable {
    let portKey: String
    let ecid: String?

    init(portKey: String, ecid: String? = nil) {
        self.portKey = portKey
        self.ecid = ecid
    }

    var normalizedPortKey: String {
        portKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var normalizedECID: String? {
        let value = ecid?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }
}

/// R11.32A8（Track 2）：快捷卡失败横幅的只读展示模型。
struct QuickRestoreFailureBannerPresentation: Equatable, Sendable {
    let taskID: UUID
    let isRevive: Bool

    /// 冻结中文源串（渲染时统一经 `L10n.t` 包裹）。
    var titleText: String {
        isRevive ? "上次唤醒失败" : "上次恢复失败"
    }
}

/// R11.32A8（Track 2）：失败横幅归属的唯一判定（端口 + ECID 严格匹配）。
enum QuickRestoreFailureBannerPolicy {
    /// 最近一条失败终态；只认 `outcome == .failure`，取消 / 成功 / UNKNOWN
    /// 一律不进入失败横幅。
    static func recentFailureTask(
        primary: RestoreTaskSnapshot?,
        secondary: RestoreTaskSnapshot?,
        currentDevice: QuickRestoreFailureCurrentDevice?
    ) -> RestoreTaskSnapshot? {
        guard let currentDevice else { return nil }
        let key = currentDevice.normalizedPortKey
        guard !key.isEmpty else { return nil }
        guard let currentECID = currentDevice.normalizedECID else { return nil }
        let failedTasks = [primary, secondary]
            .compactMap { $0 }
            .filter { $0.outcome == .failure }
        return failedTasks.first { task in
            guard task.target.portKey == key else { return false }
            let taskECID = task.target.canonicalHex.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard !taskECID.isEmpty else { return false }
            return taskECID.caseInsensitiveCompare(currentECID) == .orderedSame
        }
    }

    /// 可渲染的失败横幅；用户本次点过「关闭」的同一条任务不再出现。
    static func bannerPresentation(
        primary: RestoreTaskSnapshot?,
        secondary: RestoreTaskSnapshot?,
        currentDevice: QuickRestoreFailureCurrentDevice?,
        dismissedTaskID: UUID?
    ) -> QuickRestoreFailureBannerPresentation? {
        guard let task = recentFailureTask(
            primary: primary,
            secondary: secondary,
            currentDevice: currentDevice) else { return nil }
        guard task.id != dismissedTaskID else { return nil }
        return QuickRestoreFailureBannerPresentation(
            taskID: task.id,
            isRevive: task.operation == .revive)
    }
}

/// R11.32A8（Track 2）：撤销提示条渲染文案的唯一入口。
///
/// 冻结正文由 Track 1 的 `QuickRestoreRevocationReason` 提供；闪断分支带动态
/// 次数，因此用 `%@` 模板交给 `L10n.t` 做四语翻译，绝不把动态数字塞进需要
/// 逐字匹配的键。
enum QuickRestoreRevocationCopy {
    static let flappingDetailTemplate =
        "近 1 分钟连接变化 %@ 次，请先检查线材或接口接触，再点「刷新目标并重试」。"

    static func titleText(for reason: QuickRestoreRevocationReason) -> String {
        L10n.t(reason.bannerTitle)
    }

    static func detailText(for reason: QuickRestoreRevocationReason) -> String {
        switch reason {
        case .flappingReconnect(let count):
            return L10n.t(flappingDetailTemplate).replacingOccurrences(
                of: "%@",
                with: String(count))
        case .targetChangedOrDisconnected:
            return L10n.t(reason.bannerDetail)
        }
    }
}

/// R11.32A6（Track 2）：快捷恢复卡主按钮与 idleHint 的唯一文案真源。
///
/// 改名范围严格限定：主按钮 `修复 (Revive)` + idleHint；确认弹窗标题
/// （`QuickRestoreConfirmationPresentation`）、成功横幅与固件恢复页一字不动。
enum PortQuickRestoreCardCopy {
    static let reviveButtonLabel = "修复 (Revive)"
    static let idleHint = "修复保资料、恢复会抹盘；点按后仍需在确认弹窗确认。"
}

/// R11.32A3（P1-1 UI）：快捷卡固件绑定的唯一规则——只认「本口目标 +
/// 该目标自己的固件草稿」。
///
/// 这里刻意不接收任何全局 `firmwareURL` / `selectedTarget` 参数：没有目标或
/// 没有草稿时返回 `nil`，绝不拿别的端口/别的机器的固件兜底。
enum PortQuickRestoreFirmwareBinding {
    static func entry(
        target: RestoreTarget?,
        draftIPSWURL: URL?,
        entries: [FirmwareLibraryEntry],
        targetIsT2: Bool = false
    ) -> FirmwareLibraryEntry? {
        guard target != nil else { return nil }
        guard let draftIPSWURL else { return nil }
        guard let entry = entries.first(where: { $0.url == draftIPSWURL })
        else { return nil }
        // R11.32A7（Track 2）：T2（Intel + 桥接芯片）目标的本地草稿绝不回落到
        // Apple Silicon 的 `UniversalMac_*` 固件；返回 nil，让快捷卡固定显示
        // 只读 `bridgeOS（在线/缓存）` 胶囊。非 T2 目标行为完全不变。
        if targetIsT2, T2LocalFirmwarePolicy.isUniversalMacEntry(entry) {
            return nil
        }
        return entry
    }
}

/// R11.32A3（P1-1 UI）：主页快捷卡确认弹窗的唯一文案来源。
///
/// 消费 Track 1 按本次冻结目标 + 固件草稿生成的
/// `RestoreStartConfirmationContent`；nil ⇒ 弹窗必须撤销，绝不回退到全局
/// `restore.selectedTarget` 或全局 `restore.firmwareURL`。
enum QuickRestoreConfirmationPresentation {
    static let invalidText = "目标已变化，请重新选择后再确认。"
    static let revokedText = "目标已变化，确认已撤销。"

    static func title(
        for content: RestoreStartConfirmationContent?,
        fallbackOperation: RestoreOperation
    ) -> String {
        if let content { return L10n.t(content.title) }
        return fallbackOperation == .revive
            ? L10n.t("开始 Revive（唤醒，保资料）？")
            : L10n.t("开始 Restore（抹盘恢复）？")
    }

    static func confirmButtonTitle(
        for content: RestoreStartConfirmationContent?,
        fallbackOperation: RestoreOperation
    ) -> String {
        if let content { return L10n.t(content.confirmButtonTitle) }
        return fallbackOperation == .revive
            ? L10n.t("确认开始 Revive")
            : L10n.t("确认开始 Restore")
    }

    static func message(
        for content: RestoreStartConfirmationContent?
    ) -> String {
        guard let content else { return L10n.t(invalidText) }
        var message = L10n.t(content.message)
        var identities: [String] = []
        if !content.canonicalECID.isEmpty {
            identities.append("ECID " + content.canonicalECID)
        }
        if !content.chipIDText.isEmpty {
            identities.append("CPID " + content.chipIDText)
        }
        if !content.boardIDText.isEmpty {
            identities.append("BDID " + content.boardIDText)
        }
        if !identities.isEmpty {
            message += "\n" + L10n.t("冻结身份：")
                + identities.joined(separator: " · ")
        }
        if !content.firmwareFileName.isEmpty,
           !message.contains(content.firmwareFileName) {
            message += "\n" + L10n.t("固件：") + content.firmwareFileName
        }
        if !content.confirmationWarning.isEmpty,
           !message.contains(content.confirmationWarning) {
            message += "\n\n" + L10n.t(content.confirmationWarning)
        }
        if let notice = content.autoRebootNotice,
           !notice.isEmpty,
           !message.contains(notice) {
            message += "\n\n" + L10n.t(notice)
        }
        return message
    }
}

/// R11.31.7（P1-3）：主页快捷卡的活跃任务选择。
///
/// 严格按「当前选中端口」匹配，并保留主任务优先；旧实现的
/// `candidates.first` 跨端口兜底会让选中端口没有任务时显示其它端口的进度，
/// 属于 P1 级串台，必须移除。纯函数、零副作用，便于直接断言。
enum PortQuickRestoreTaskSelection {
    static func activeTask(
        selectedPortKey: String,
        primary: RestoreTaskSnapshot?,
        secondary: RestoreTaskSnapshot?
    ) -> RestoreTaskSnapshot? {
        let key = selectedPortKey.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        for candidate in [primary, secondary] {
            guard let candidate,
                  candidate.outcome == nil,
                  candidate.target.portKey == key else { continue }
            return candidate
        }
        return nil
    }
}

/// R11.31.20（C4）：「固件与快速恢复」与「固件与恢复」两处分段入口放大后的
/// 控件尺寸契约。两处必须保持一致（`.regular`），测试直接断言该常量与
/// 三处 picker 的接线，而不是靠截图或字符串巧合。
enum RestoreModePickerMetrics {
    static let controlSize: ControlSize = .regular
}

/// R11.31.20（B1-UI / C4）：T2（Intel + 桥接芯片）目标的本地固件池策略。
///
/// T2 机型的桥接系统固件是 iBridge，Apple Silicon 的 `UniversalMac_*` 固件
/// 与它不兼容。旧实现把「机型匹配为空」当成「展示全部固件」的兜底条件，
/// 于是 T2 目标会看到一屏 `UniversalMac` 固件——这是误导，不是能力。
/// 这里做纯展示过滤（权威判定仍在模型层）：
/// - T2 目标：过滤掉所有 `UniversalMac_*`，空池由界面明确提示走
///   Configurator 在线/缓存 bridgeOS；
/// - 非 T2 目标：原样返回，不改变既有行为。
enum T2LocalFirmwarePolicy {
    static let universalMacPrefix = "UniversalMac_"
    static let bridgeOSHint =
        "当前为 Intel + T2 · 默认使用 Configurator 在线/缓存 bridgeOS"

    static func isUniversalMacFile(_ fileName: String) -> Bool {
        fileName.hasPrefix(universalMacPrefix)
    }

    static func isUniversalMacEntry(_ entry: FirmwareLibraryEntry) -> Bool {
        isUniversalMacFile(entry.url.lastPathComponent)
    }

    static func filteredEntries(
        _ entries: [FirmwareLibraryEntry],
        targetIsT2: Bool
    ) -> [FirmwareLibraryEntry] {
        guard targetIsT2 else { return entries }
        return entries.filter { !isUniversalMacEntry($0) }
    }
}

/// R11.32A7（Track 2）：T2（Intel + 桥接芯片）目标固件菜单的**纯展示投影**。
///
/// 唯一真源：仅当「T2 目标 + 可见本地池为空」时，固件菜单必须禁用、隐藏下拉
/// 箭头与不适用于在线 bridgeOS 的预热徽章，固定显示只读
/// `bridgeOS（在线/缓存）` 胶囊；T2 且有本地 iBridge 固件时可用并显示箭头；
/// 非 T2 目标与现网行为（可用 / 显示箭头 / 显示预热徽章）完全一致。
struct T2FirmwareMenuPresentation: Equatable, Sendable {
    let isDisabled: Bool
    let isChevronVisible: Bool
    let isPrewarmVisible: Bool

    static func make(
        isT2Target: Bool,
        visibleFirmwareEntryCount: Int
    ) -> T2FirmwareMenuPresentation {
        let isOnlineBridgeOSOnly = isT2Target && visibleFirmwareEntryCount == 0
        return T2FirmwareMenuPresentation(
            isDisabled: isOnlineBridgeOSOnly,
            isChevronVisible: !isOnlineBridgeOSOnly,
            isPrewarmVisible: !isOnlineBridgeOSOnly)
    }
}

/// R11.32A（A1-4）：两机并行时「本口」快捷卡的计划。严格按**当前选中物理端口**
/// 绑定目标与任务，绝不使用跨端口兜底的 `restore.selectedTarget`。
struct PortQuickRestoreCardPlan: Equatable {
    enum Mode: Equatable {
        case idle
        case running
    }

    let portKey: String
    let mode: Mode
    let target: RestoreTarget?
    let activeTask: RestoreTaskSnapshot?
    /// 本口是否可以发起（主任务空闲，或主任务在别的口且允许并行第二台）。
    let canStartOnThisPort: Bool
    /// 空闲态说明文案；nil 表示无需解释。
    let idleHint: String?
    /// R11.32A2 补充（修补 1.2）：DFU/恢复设备存在但未归属到本口时，
    /// 提供一键前往端口绑定/固件与恢复的跳转。
    let showsPortBindingShortcut: Bool
}

enum PortQuickRestoreCardPlanner {
    /// 纯函数：不做任何设备/模型副作用，便于直接断言防串台。
    static func make(
        selectedPortKey: String,
        observedECID: String?,
        targets: [RestoreTarget],
        primary: RestoreTaskSnapshot?,
        secondary: RestoreTaskSnapshot?,
        canStartSecondary: Bool,
        observedMode: ObservedDeviceMode? = nil
    ) -> PortQuickRestoreCardPlan {
        let key = selectedPortKey.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            return PortQuickRestoreCardPlan(
                portKey: key,
                mode: .idle,
                target: nil,
                activeTask: nil,
                canStartOnThisPort: false,
                idleHint: "未选择物理端口",
                showsPortBindingShortcut: false)
        }
        let activeTask = PortQuickRestoreTaskSelection.activeTask(
            selectedPortKey: key,
            primary: primary,
            secondary: secondary)
        let portTargets = targets.filter { $0.portKey == key }
        let scoped: [RestoreTarget]
        if let observedECID, !observedECID.isEmpty {
            let ecidMatched = portTargets.filter {
                $0.canonicalHex.caseInsensitiveCompare(observedECID) == .orderedSame
            }
            scoped = ecidMatched.isEmpty ? portTargets : ecidMatched
        } else {
            scoped = portTargets
        }
        // 同口多目标（歧义）绝不挑第一个：宁可不给发起入口。
        let target = scoped.count == 1 ? scoped.first : nil
        let hasPrimaryElsewhere = primary.map {
            $0.outcome == nil && ($0.target.portKey ?? "") != key
        } ?? false
        let canStartOnThisPort = activeTask == nil
            && target != nil
            && (!hasPrimaryElsewhere || canStartSecondary)
        let idleHint: String?
        var showsPortBindingShortcut = false
        if target == nil {
            if scoped.count > 1 {
                idleHint = "本口存在多个目标设备，无法安全绑定；请先确认唯一目标。"
            } else if observedMode == .dfu || observedMode == .recovery {
                // R11.32A2 补充（修补 1.2）：已进 DFU/恢复但未归属到本口。
                idleHint = "已检测到 DFU/恢复模式设备但尚未归属到本口，请在上方完成端口绑定或前往『固件与恢复』页直接选择该设备"
                showsPortBindingShortcut = true
            } else if observedMode == .connected {
                // Debug USB / 普通已连接：绝不再让用户误以为已进 DFU。
                idleHint = "目标机当前为普通已连接态（未进入 DFU / 恢复模式）；可先点左侧『进入 DFU』或手动按键进入后刷机"
            } else {
                idleHint = "等待本口目标机进入 DFU / 恢复模式。"
            }
        } else if hasPrimaryElsewhere && !canStartSecondary {
            idleHint = "另一端口正在恢复且已不可并行，本口暂不可发起。"
        } else {
            idleHint = nil
        }
        return PortQuickRestoreCardPlan(
            portKey: key,
            mode: activeTask == nil ? .idle : .running,
            target: target,
            activeTask: activeTask,
            canStartOnThisPort: canStartOnThisPort,
            idleHint: idleHint,
            showsPortBindingShortcut: showsPortBindingShortcut)
    }
}

/// R11.32A（A1-4）：左侧物理端口列表的每口微状态（直出各自任务，不串台）。
enum PortRailMicroStatus {
    static func label(
        portKey: String,
        target: RestoreTarget?,
        observedMode: ObservedDeviceMode?,
        primary: RestoreTaskSnapshot?,
        secondary: RestoreTaskSnapshot?
    ) -> String? {
        if let progress = taskProgressLabel(
            portKey: portKey,
            primary: primary,
            secondary: secondary) {
            return progress
        }
        switch observedMode {
        case .dfu: return "DFU · 就绪"
        case .recovery: return "恢复模式 · 就绪"
        case .connected: return "已连接"
        case .unknown: return "模式未知"
        case nil:
            _ = target
            return nil
        }
    }

    /// R11.32A3（P1-5）：左栏 pill 与英雄卡徽章 / 身份「模式」共用同一观察三态。
    /// 尚未观察 → 「尚未观察」；失败 → 「观察受阻 · 待确认」或
    /// 「上次观测 HH:mm:ss · DFU」，绝不显示「DFU · 就绪」。
    static func label(
        portKey: String,
        target: RestoreTarget?,
        observation: DeviceObservationPresentation,
        primary: RestoreTaskSnapshot?,
        secondary: RestoreTaskSnapshot?
    ) -> String? {
        _ = target
        if let progress = taskProgressLabel(
            portKey: portKey,
            primary: primary,
            secondary: secondary) {
            return progress
        }
        return observation.railPillText
    }

    private static func taskProgressLabel(
        portKey: String,
        primary: RestoreTaskSnapshot?,
        secondary: RestoreTaskSnapshot?
    ) -> String? {
        guard let task = PortQuickRestoreTaskSelection.activeTask(
            selectedPortKey: portKey,
            primary: primary,
            secondary: secondary) else {
            return nil
        }
        if let fraction = task.overallFraction {
            let percent = Int((min(1, max(0, fraction)) * 100).rounded())
            return "恢复中 \(percent)%"
        }
        return "恢复中"
    }
}

/// R11.32A（A1-5）：主页实时日志面板展开偏好（UserDefaults 持久化）。
///
/// 合同：全新安装（键不存在）时**默认展开 true**；用户手动收起写 false，
/// 再次展开写 true。测试可注入独立 suite，绝不读写真实用户偏好。
struct QuickRestoreLiveLogPreference {
    static let userDefaultsKey = "mra.workbench.quickRestoreLiveLogExpanded"
    static let shared = QuickRestoreLiveLogPreference(
        defaults: .standard)

    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// `object(forKey:) == nil` 视为「从未设置」→ 默认展开。
    var isExpanded: Bool {
        get {
            guard defaults.object(forKey: Self.userDefaultsKey) != nil else {
                return true
            }
            return defaults.bool(forKey: Self.userDefaultsKey)
        }
        nonmutating set {
            defaults.set(newValue, forKey: Self.userDefaultsKey)
        }
    }
}

/// R11.32A（A1-5）：主页/恢复状态条共用的「已用时 + 同型号参考 + 参考剩余」口径。
///
/// 合同：
/// - 有可靠参考且未超时才显示「参考剩余约 mm:ss」；
/// - 无参考基准绝不伪造倒计时；
/// - 结束/失败/取消由调用方传入最终耗时后**定格**，绝不继续按墙钟增长。
struct RestoreElapsedDisplay: Equatable {
    let elapsedSeconds: TimeInterval
    let referenceSeconds: TimeInterval?
    /// 终态定格：true 时不显示「参考剩余」，也不暗示仍在计时。
    let isTerminal: Bool

    init(
        elapsedSeconds: TimeInterval,
        referenceSeconds: TimeInterval?,
        isTerminal: Bool = false
    ) {
        self.elapsedSeconds = max(0, elapsedSeconds)
        if let referenceSeconds, referenceSeconds.isFinite, referenceSeconds > 0 {
            self.referenceSeconds = referenceSeconds
        } else {
            self.referenceSeconds = nil
        }
        self.isTerminal = isTerminal
    }

    static func clockText(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds).rounded(.down))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    var elapsedText: String { "已用时 " + Self.clockText(elapsedSeconds) }

    var referenceText: String? {
        guard let referenceSeconds else { return nil }
        return "同型号参考 " + Self.clockText(referenceSeconds)
    }

    /// 只在有参考、未超时、且仍在运行时给出。
    var remainingText: String? {
        guard !isTerminal, let referenceSeconds,
              elapsedSeconds < referenceSeconds else { return nil }
        return "参考剩余约 " + Self.clockText(referenceSeconds - elapsedSeconds)
    }

    /// 例如「已用时 04:18 · 同型号参考 11:35 · 参考剩余约 07:17」。
    var line: String {
        [elapsedText, referenceText, remainingText]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    /// 终态定格：用最终耗时重建，并隐藏参考剩余。
    func finalized(elapsedSeconds: TimeInterval) -> RestoreElapsedDisplay {
        RestoreElapsedDisplay(
            elapsedSeconds: elapsedSeconds,
            referenceSeconds: referenceSeconds,
            isTerminal: true)
    }
}

// MARK: - R11.32A5（Track 3）高速通道观察值与四个展示面的唯一投影
//
// 主页英雄卡 / 快捷恢复卡 / 最近刷机记录 / 端口历史行只消费同一份只读观察值，
// 并复用同一判定与文案常量；数据来源只有两处：
// - Track 1 `USBLinkSpeedCenter` 发布的 `USBLinkSpeedDisplaySnapshot`
//   （按 attemptID + 冻结 ECID + 机型绑定，详见合同第二节第 3 条）；
// - Track 1 落在 `RestoreHistoryRecord` / `DeepRestoreSessionRecord` 的
//   向后兼容可选三态字段（`usbLinkSpeedText` / `usbTopologyText` /
//   `usedHighSpeedChannel`）。
// 本文件不读 IOKit、不写历史、不晋级机型、不创建监听器。

/// 只读观察值：字段语义与共享快照 / 历史字段一一对应，便于纯函数断言。
struct HighSpeedChannelObservation: Equatable {
    let speedText: String?
    let topologyText: String?
    let usedHighSpeedChannel: Bool?
    let isAvailableHighSpeedModel: Bool?
    let verifiedModelText: String?
    let isWarning: Bool

    init(
        speedText: String?,
        topologyText: String?,
        usedHighSpeedChannel: Bool?,
        isAvailableHighSpeedModel: Bool?,
        verifiedModelText: String?,
        isWarning: Bool
    ) {
        self.speedText = speedText
        self.topologyText = topologyText
        self.usedHighSpeedChannel = usedHighSpeedChannel
        self.isAvailableHighSpeedModel = isAvailableHighSpeedModel
        self.verifiedModelText = verifiedModelText
        self.isWarning = isWarning
    }

    static let unknown = HighSpeedChannelObservation(
        speedText: nil,
        topologyText: nil,
        usedHighSpeedChannel: nil,
        isAvailableHighSpeedModel: nil,
        verifiedModelText: nil,
        isWarning: false)

    /// 共享只读快照（实时任务 / 已验证机型可用性）→ 观察值。
    static func make(display snapshot: USBLinkSpeedDisplaySnapshot) -> Self {
        HighSpeedChannelObservation(
            speedText: snapshot.speedText,
            topologyText: snapshot.topologyText,
            usedHighSpeedChannel: snapshot.usedHighSpeedChannel,
            isAvailableHighSpeedModel: snapshot.isAvailableHighSpeedModel,
            verifiedModelText: snapshot.verifiedModelText,
            // `isWarning` 在共享契约里是 Bool；`== true` 写法同时兼容可选形态。
            isWarning: snapshot.isWarning == true)
    }

    /// 已落盘历史字段 → 观察值（端口历史行与最近记录共用同一路径）。
    init(
        historyLinkSpeedText: String?,
        historyTopologyText: String?,
        historyUsedHighSpeedChannel: Bool?
    ) {
        self.speedText = historyLinkSpeedText
        self.topologyText = historyTopologyText
        self.usedHighSpeedChannel = historyUsedHighSpeedChannel
        self.isAvailableHighSpeedModel = nil
        self.verifiedModelText = nil
        self.isWarning = false
    }

    /// 普通恢复历史（Track 1 新增可选字段）→ 观察值。
    static func make(record: RestoreHistoryRecord) -> Self {
        HighSpeedChannelObservation(
            historyLinkSpeedText: record.usbLinkSpeedText,
            historyTopologyText: record.usbTopologyText,
            historyUsedHighSpeedChannel: record.usedHighSpeedChannel)
    }

    /// 深度诊断结果（Track 1 落盘的同一冻结通道快照）→ 观察值。
    static func make(deepRecord: DeepRestoreSessionRecord) -> Self {
        HighSpeedChannelObservation(
            historyLinkSpeedText: deepRecord.usbLinkSpeedText,
            historyTopologyText: deepRecord.usbTopologyText,
            historyUsedHighSpeedChannel: deepRecord.usedHighSpeedChannel)
    }
}

/// 四个展示面共用的高速通道投影。
///
/// 口径与合同第二节第 3 条一致：
/// - 实测 `>= 5 Gb/s`：「高速通道 · 10 Gb/s」（绿色）；
/// - 实测 `480 Mb/s`：「正常刷机 · 480 Mb/s」（中性正常态，不标红不告警）；
/// - 命中实测高速机型基准时追加「本机型曾实测 10 Gb/s」并列说明，
///   绝不把历史能力误读成当前已跑高速；
/// - 未知 / 告警：不亮灯，绝不猜测。
enum HighSpeedChannelPresentation: Equatable {
    enum Tone: Equatable {
        case highSpeed
        case normal
        case neutral
        case available
    }

    case hidden
    case activeHighSpeed(text: String, detail: String?)
    case activeNormalSpeed(text: String, detail: String?)
    case unknownSpeedType(text: String)
    case verifiedModelOnly(text: String)

    var isVisible: Bool {
        if case .hidden = self { return false }
        return true
    }

    var displayText: String? {
        switch self {
        case .hidden:
            return nil
        case .activeHighSpeed(let text, _),
             .activeNormalSpeed(let text, _),
             .unknownSpeedType(let text),
             .verifiedModelOnly(let text):
            return text
        }
    }

    var detailText: String? {
        switch self {
        case .activeHighSpeed(_, let detail),
             .activeNormalSpeed(_, let detail):
            return detail
        case .hidden, .unknownSpeedType, .verifiedModelOnly:
            return nil
        }
    }

    var tone: Tone {
        switch self {
        case .hidden, .unknownSpeedType: return .neutral
        case .activeHighSpeed: return .highSpeed
        case .activeNormalSpeed: return .normal
        case .verifiedModelOnly: return .available
        }
    }

    var isHighSpeedLamp: Bool {
        if case .activeHighSpeed = self { return true }
        return false
    }

    static func make(
        _ observation: HighSpeedChannelObservation
    ) -> HighSpeedChannelPresentation {
        guard !observation.isWarning else { return .hidden }
        let speed = normalized(observation.speedText)
        if let speed {
            let topology = normalized(observation.topologyText)
            switch observation.usedHighSpeedChannel {
            case .some(true):
                return .activeHighSpeed(
                    text: "高速通道 · " + speed,
                    detail: topology)
            case .some(false):
                var detailParts: [String] = []
                if let topology { detailParts.append(topology) }
                if observation.isAvailableHighSpeedModel == true {
                    detailParts.append(
                        verifiedText(observation.verifiedModelText))
                }
                let detail = detailParts.isEmpty
                    ? nil
                    : detailParts.joined(separator: " · ")
                return .activeNormalSpeed(
                    text: "正常刷机 · " + speed,
                    detail: detail)
            case .none:
                return .unknownSpeedType(
                    text: "协商速率 " + speed + "（通道类型未确认）")
            }
        }
        guard observation.isAvailableHighSpeedModel == true else {
            return .hidden
        }
        return .verifiedModelOnly(
            text: "可用高速通道（"
                + verifiedText(observation.verifiedModelText) + "）")
    }

    private static func normalized(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 基准库文案契约为「本机型曾实测 10 Gb/s」整句；缺省时给中性兜底。
    private static func verifiedText(_ raw: String?) -> String {
        normalized(raw) ?? "本机型曾实测高速"
    }
}

/// 主页英雄卡 / 快捷恢复卡共用的小徽章（纯展示，不读取任何系统事实）。
struct PortHighSpeedChannelBadge: View {
    let presentation: HighSpeedChannelPresentation
    let visual: MRAVisualTokens
    var compact = true
    var accessibilityID = "usb-highspeed-badge"

    private var toneColor: Color {
        switch presentation.tone {
        case .highSpeed: return visual.stateSuccess
        case .normal: return visual.textSecondary
        case .neutral: return visual.textTertiary
        case .available: return visual.accentPrimary
        }
    }

    private var symbol: String {
        switch presentation.tone {
        case .highSpeed: return "bolt.horizontal.circle.fill"
        case .normal: return "cable.connector"
        case .neutral: return "questionmark.circle"
        case .available: return "bolt.horizontal.circle"
        }
    }

    var body: some View {
        if presentation.isVisible, let text = presentation.displayText {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(
                        size: compact ? 8.5 : 9.5,
                        weight: .semibold))
                Text(L10n.t(text))
                    .font(.system(
                        size: compact ? 9.5 : 10.5,
                        weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(toneColor)
            .padding(.horizontal, 7)
            .frame(minHeight: 20)
            .background(toneColor.opacity(0.12), in: Capsule())
            .help(L10n.t(presentation.detailText ?? text))
            .accessibilityIdentifier(accessibilityID)
            .accessibilityLabel(Text(L10n.t(text)))
        }
    }
}

/// R11.30（P0-2 / P0-3）：`端口与设备` 主页右上角的「固件与快速恢复」卡。
///
/// 只读 + 快捷入口层：不复制核心安全链路。所有真正会启动 Restore/Revive 的
/// 点击都交给父层确认弹窗，再由 `RestoreWorkspaceModel` 的冻结确认令牌启动。
/// 执行中留在主页：原地显示进度、取消、默认折叠的实时日志预览与详细页跳转。
/// R11.31.17：引用型首帧缓存；首次 body 访问即同步算好，避免闪空列表。
@MainActor
private final class FirmwareListCacheBox {
    private var key = ""
    private var cached: [FirmwareLibraryEntry] = []
    func entries(
        for newKey: String,
        compute: () -> [FirmwareLibraryEntry]
    ) -> [FirmwareLibraryEntry] {
        if newKey == key { return cached }
        let value = compute()
        key = newKey
        cached = value
        return value
    }
}

struct PortQuickRestoreCard: View {
    @EnvironmentObject private var device: DeviceControlModel
    @EnvironmentObject private var restore: RestoreWorkspaceModel
    @ObservedObject private var goldenBaselines = GoldenBaselineStore.shared
    /// R11.31.2（B2）：只观察发布好的纯内存路径集合，渲染期零系统调用。
    @ObservedObject private var prewarm = PrewarmBundleManager.shared
    /// R11.32A5（Track 3）：高速通道灯只观察 Track 1 发布好的只读快照中心；
    /// 本卡不创建第二套监听器、不在渲染期做 IOKit 查询。
    @ObservedObject private var usbLinkSpeed = USBLinkSpeedCenter.shared

    let actions: QuickRestoreActions
    let visual: MRAVisualTokens
    let increaseContrast: Bool
    /// R11.32A8（Track 2）：父层确认撤销提示（可操作横幅）。
    /// 默认 `nil`，既有全部调用点无需改动。
    var revocationNotice: QuickRestoreRevocationReason? = nil
    /// R11.32A8（Track 2）：「刷新目标并重试」由父层执行
    /// （`refreshTargets()` + 清空提示），卡本身不碰全局选择。
    var onRefreshTargets: () -> Void = {}
    /// R11.32A8（Track 2）：「关闭」只收起提示条，由父层清空状态。
    var onDismissRevocationNotice: () -> Void = {}

    @Environment(\.portDeviceZoomScale) private var zoomScale
    @State private var mode: PortQuickRestoreMode = .standard
    // R11.32A（A1-5）：主页实时日志默认展开（UserDefaults 未设置键时为 true）；
    // 用户手动收起/展开持久化记忆。夹具 quick-log-expanded 仍可强制展开。
    @State private var showLiveLog =
        R1131_1UIFixtures.shared.quickLogExpandedByDefault
            || QuickRestoreLiveLogPreference.shared.isExpanded
    /// R11.31.1（A2）：只收起本次成功横幅，不删历史/记录。
    @State private var dismissedSuccessTaskID: UUID?
    /// R11.32A8（Track 2）：只收起本次失败横幅，不删历史/记录、不改终态。
    @State private var dismissedFailureTaskID: UUID?
    @State private var successExportMessage: String?
    @State private var successExportFailed = false
    /// R11.32A3（P1-6 UI）：后台导出进行中；导出时只更新提示，不卡窗口。
    @State private var isExportingEvidence = false
    /// R11.31.17：预缓存排序结果，避免每次 body 重绘重跑标准化路径/排序。
    @State private var firmwareListCache = FirmwareListCacheBox()

    private func scaled(_ value: CGFloat) -> CGFloat {
        PortDeviceZoomMetrics.scaled(value, scale: zoomScale)
    }

    private func font(
        _ baseSize: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> Font {
        .system(
            size: PortDeviceZoomMetrics.fontSize(baseSize, scale: zoomScale),
            weight: weight,
            design: design)
    }

    // MARK: - 数据

    /// R11.32A（A1-4）：本卡严格绑定**当前选中物理端口**。只有该口真实存在的目标
    /// 才可发起；绝不拿 `restore.selectedTarget`（可能是另一个端口的任务目标）兜底。
    private var cardPlan: PortQuickRestoreCardPlan {
        let portKey = cardPortKey
        let observedECID: String? = device.orderedDisplayPorts
            .first { $0.id == portKey }
            .flatMap { device.observedDevice(for: $0)?.ecid }
        return PortQuickRestoreCardPlanner.make(
            selectedPortKey: portKey,
            observedECID: observedECID,
            targets: restore.availableTargets,
            primary: restore.currentTask,
            secondary: restore.secondaryTask,
            canStartSecondary: restore.canStartSecondaryRestore,
            observedMode: device.orderedDisplayPorts
                .first { $0.id == portKey }
                .flatMap { device.observedDevice(for: $0)?.mode })
    }

    private var cardPortKey: String {
        let selected = device.selectedLiveKey.trimmingCharacters(
            in: .whitespacesAndNewlines)
        return selected
    }

    private var selectedTarget: RestoreTarget? {
        cardPlan.target
    }

    /// 仅本口活跃任务（主任务优先，其次第二台）；不是本口的任务绝不展示。
    private var activeTask: RestoreTaskSnapshot? {
        cardPlan.activeTask
    }

    private var isRunning: Bool {
        activeTask != nil
    }

    private var visibleFirmwareEntries: [FirmwareLibraryEntry] {
        firmwareListCache.entries(for: firmwareCacheKey) {
            let all = restore.firmwareLibraryEntries
            guard !all.isEmpty else { return [] }
            let matched = PortDeviceOverviewLogic.matchedFirmware(
                entries: all,
                modelIdentifier: selectedTarget?.productType)
            // R11.31.20（B1-UI）：T2 目标绝不用「匹配为空 → 全部固件」兜底；
            // 先按平台过滤 UniversalMac，再决定是否回退。
            let basePool = T2LocalFirmwarePolicy.filteredEntries(
                matched.isEmpty ? all : matched,
                targetIsT2: isT2Target)
            let pool = basePool
            let indexedPaths = prewarm.indexedIPSWPaths
            let prewarmedKeys = Set(pool.compactMap { entry -> String? in
                let canonical = PrewarmRecordLookupIndex.canonicalPath(for: entry.url)
                return indexedPaths.contains(canonical) ? entry.id.uuidString : nil
            })
            return pool.sorted { lhs, rhs in
                let lhsPrewarmed = prewarmedKeys.contains(lhs.id.uuidString)
                let rhsPrewarmed = prewarmedKeys.contains(rhs.id.uuidString)
                if lhsPrewarmed != rhsPrewarmed { return lhsPrewarmed }
                let lhsVersion = lhs.metadata?.productVersion ?? ""
                let rhsVersion = rhs.metadata?.productVersion ?? ""
                if lhsVersion != rhsVersion { return lhsVersion > rhsVersion }
                return lhs.addedAt > rhs.addedAt
            }
        }
    }

    private var firmwareCacheKey: String {
        let ids = restore.firmwareLibraryEntries.map(\.id.uuidString).joined(separator: ",")
        return "\(selectedTarget?.productType ?? "-")|\(isT2Target)|\(ids)|\(prewarm.indexedIPSWPaths.count)"
    }

    private var currentFirmwareEntry: FirmwareLibraryEntry? {
        // R11.32A3（P1-1 UI）：只认本口目标自己的固件草稿。
        // 绝不回退全局 `restore.firmwareURL`（那可能是另一台机器的固件），
        // 也不拿列表第一项冒充已选固件。
        let draftURL = selectedTarget.flatMap {
            restore.firmwareDraft(for: $0)?.ipswURL
        }
        return PortQuickRestoreFirmwareBinding.entry(
            target: selectedTarget,
            draftIPSWURL: draftURL,
            entries: restore.firmwareLibraryEntries,
            targetIsT2: isT2Target)
    }

    private var isT2Target: Bool {
        selectedTarget?.chipID == 0x8012
    }

    /// R11.32A7（Track 2）：T2 固件菜单的纯展示投影（池为空时只读 bridgeOS 胶囊）。
    private var t2FirmwareMenuPresentation: T2FirmwareMenuPresentation {
        T2FirmwareMenuPresentation.make(
            isT2Target: isT2Target,
            visibleFirmwareEntryCount: visibleFirmwareEntries.count)
    }

    /// R11.31：识别到机型即查双层基准；命中显示绿色徽章。
    private var baselineAvailability: GoldenBaselineAvailability {
        goldenBaselines.availability(
            modelIdentifier: selectedTarget?.productType
                ?? device.observedDevice(for: device.selectedLivePort ?? LiveHostPort(controller: "", portNumber: 0, rid: 0))?
                    .modelIdentifier)
    }

    private var canStart: Bool {
        cardPlan.canStartOnThisPort
            && !device.actionInFlight
            && !restore.unknownRestoreTransactionLocked
            // 主任务在别的口时，允许走「第二台并行」；此时协调器本就忙，
            // 不得再用全局 isBusy 误挡第二台。
            && !(restore.currentTask == nil
                 && ActiveOperationCoordinator.shared.isBusy)
    }

    /// R11.32A5（Track 3）：本卡高速通道灯的唯一取数路径。
    ///
    /// 运行态只用「本口活跃任务 attemptID + 该任务冻结 ECID + 目标机型」向
    /// Track 1 只读快照中心要数据；空闲态只用「本口目标 / 本口观察机型」查询
    /// 已验证高速基准是否可用。绝不拿全局任务或全局快照兜底串台。
    private var highSpeedPresentation: HighSpeedChannelPresentation {
        let observedModel = device.selectedLivePort.flatMap {
            device.observedDevice(for: $0)?.modelIdentifier
        }
        if let task = activeTask {
            let snapshot = usbLinkSpeed.displaySnapshot(
                attemptID: task.attemptID,
                canonicalECID: task.target.canonicalHex,
                modelIdentifier: task.target.productType ?? observedModel)
            return HighSpeedChannelPresentation.make(
                HighSpeedChannelObservation.make(display: snapshot))
        }
        let availability = usbLinkSpeed.availabilitySnapshot(
            modelIdentifier: selectedTarget?.productType ?? observedModel)
        return HighSpeedChannelPresentation.make(
            HighSpeedChannelObservation.make(display: availability))
    }

    private var highSpeedBadge: some View {
        PortHighSpeedChannelBadge(
            presentation: highSpeedPresentation,
            visual: visual,
            compact: true,
            accessibilityID: "quick-restore-highspeed-badge")
    }

    private var goldenBaselineBadge: some View {
        GoldenBaselineBadge(
            availability: baselineAvailability,
            visual: visual,
            compact: true)
    }

    // MARK: - 视图

    var body: some View {
        VStack(alignment: .leading, spacing: scaled(7)) {
            header
            if isRunning, let task = activeTask {
                runningBody(task)
            } else {
                idleBody
            }
        }
        .padding(.horizontal, scaled(12))
        .padding(.vertical, scaled(9))
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            visual.surfaceSubtle.opacity(increaseContrast ? 1 : 0.55),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    increaseContrast ? visual.hairlineStrong : visual.hairline,
                    lineWidth: increaseContrast ? 1 : 0.6)
        }
        .accessibilityIdentifier("port-quick-restore-card")
        .task(id: selectedTarget?.id) {
            // R11.32A（A1-4）：空闲口自动准备本口固件草稿（只写草稿，绝不启动）；
            // 主任务在别的口时，第二台也能从主页直接发起并行恢复。
            guard !isRunning, let target = selectedTarget else { return }
            _ = await restore.autoPrepareDraft(for: target)
        }
    }

    /// R11.32A5（Track 3）：窄窗下头部允许重排成两行，主操作按钮（恢复/唤醒/深度
    /// 诊断）始终留在下方可见；宽窗仍保持单行标题 + 分段 + 详情链接。
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: scaled(6)) {
                headerTitle
                Spacer(minLength: scaled(4))
                modePicker
                detailLink
            }
            VStack(alignment: .leading, spacing: scaled(5)) {
                HStack(spacing: scaled(6)) {
                    headerTitle
                    Spacer(minLength: scaled(4))
                    detailLink
                }
                HStack(spacing: scaled(6)) {
                    modePicker
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var headerTitle: some View {
        HStack(spacing: scaled(6)) {
            Image(systemName: "shippingbox")
                .font(font(11.5, weight: .semibold))
                .foregroundStyle(visual.accentPrimary)
            Text(L10n.t("固件与快速恢复"))
                .font(font(PortDeviceTypography.cardTitleSize, weight: .semibold))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(1)
        }
    }

    private var modePicker: some View {
        Picker("", selection: $mode) {
            ForEach(PortQuickRestoreMode.allCases) { value in
                Text(L10n.t(value.title)).tag(value)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        // R11.31.20（C4）：分段控件放大到常规尺寸，迷你尺寸在 1.0 视觉
        // 基线里点击热区过小；仅改控件尺寸，identifier/行为不变。
        .controlSize(RestoreModePickerMetrics.controlSize)
        .frame(width: scaled(148))
        .disabled(isRunning)
        .accessibilityIdentifier("quick-restore-mode-toggle")
    }

    private var detailLink: some View {
        Button {
            actions.openDetailedRestore()
        } label: {
            Text(L10n.t("查看详细恢复页 →"))
                .font(font(12, weight: .medium))
                .foregroundStyle(visual.accentPrimary)
                .lineLimit(1)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("quick-restore-detail-link")
    }

    @ViewBuilder
    private var idleBody: some View {
        // R11.32A8（Track 2）：确认被真正撤销时的可操作提示条（空闲区顶部）。
        // 绝不只在 3 秒 toast 里消失——用户可「刷新目标并重试」或「关闭」。
        revocationBanner
        if let presentation = successBannerPresentation,
           presentation.taskID != dismissedSuccessTaskID,
           let task = recentSuccessTask {
            successBanner(presentation, task: task)
        }
        // R11.31.20（C1-UI）：写入/封印完成但未获权威终态的琥珀态。
        // 仅展示：绝不宣称成功、不清 UNKNOWN。
        if let unconfirmed = restore.completionUnconfirmed,
           !restore.isRestoreTaskActive {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("写入与封印已完成（未等开机回报）· 请确认目标 Mac 正常开机"))
                    .font(font(10.5, weight: .semibold))
                    .foregroundStyle(visual.stateDFU)
                    .fixedSize(horizontal: false, vertical: true)
                if !unconfirmed.reason.isEmpty {
                    Text(unconfirmed.reason)
                        .font(font(9.5))
                        .foregroundStyle(visual.textSecondary)
                        .lineLimit(2)
                }
            }
            .accessibilityIdentifier("quick-restore-completion-unconfirmed")
        }
        // R11.32A8（Track 2）：最近一次「本口 + 本机」失败终态横幅与 2 行
        // 硬件卡点提示；换口 / 同口换机后自动隐藏，绝不跨口串台。
        failureBannerSection
        // R11.32A5（Track 3）：固件 / 预热 / 黄金基准 / 高速通道四个只读徽章。
        // 窄窗自动折成两行，绝不把「可用高速通道」长文案挤成截断残值。
        ViewThatFits(in: .horizontal) {
            HStack(spacing: scaled(8)) {
                firmwareMenu
                prewarmBadge
                goldenBaselineBadge
                highSpeedBadge
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: scaled(5)) {
                HStack(spacing: scaled(8)) {
                    firmwareMenu
                    prewarmBadge
                    Spacer(minLength: 0)
                }
                HStack(spacing: scaled(8)) {
                    goldenBaselineBadge
                    highSpeedBadge
                    Spacer(minLength: 0)
                }
            }
        }
        // R11.31.20（B1-UI）：T2 且本地池为空时，明确说明默认走 Configurator
        // 在线/缓存 bridgeOS；绝不把 UniversalMac 固件当作可选项回退展示。
        if isT2Target, visibleFirmwareEntries.isEmpty {
            Text(L10n.t(T2LocalFirmwarePolicy.bridgeOSHint))
                .font(font(PortDeviceTypography.cardMetaSize))
                .foregroundStyle(visual.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("quick-restore-t2-bridgeos-notice")
        }
        if mode == .standard {
            // R11.32A6（Track 2）：两个主操作按钮放大点击高度与视觉份量。
            // 920×680 / 130% 缩放下用 minHeight + 缩放字体 + 单行，禁止用
            // 拉满卡片高度的弹性写法（R11_31_1UITests 源码契约）。
            HStack(spacing: scaled(8)) {
                Button {
                    actions.startRevive(selectedTarget?.id ?? "")
                } label: {
                    Label(
                        L10n.t(PortQuickRestoreCardCopy.reviveButtonLabel),
                        systemImage: "bolt.shield")
                        .font(font(12.5, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.88)
                        .padding(.horizontal, scaled(6))
                        .frame(minHeight: scaled(34))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(!canStart)
                .accessibilityIdentifier("quick-restore-revive")
                Button {
                    actions.startRestore(selectedTarget?.id ?? "")
                } label: {
                    Label(
                        L10n.t("恢复 (Restore)"),
                        systemImage: "arrow.counterclockwise.circle")
                        .font(font(12.5, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.88)
                        .padding(.horizontal, scaled(6))
                        .frame(minHeight: scaled(34))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(!canStart)
                .accessibilityIdentifier("quick-restore-restore")
                Spacer(minLength: 0)
            }
            Text(L10n.t(cardPlan.idleHint
                 ?? PortQuickRestoreCardCopy.idleHint))
                .font(font(PortDeviceTypography.secondaryBodySize))
                .foregroundStyle(visual.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            if cardPlan.showsPortBindingShortcut {
                Button {
                    actions.openPortBinding()
                } label: {
                    Label(L10n.t("前往端口绑定 / 固件与恢复"),
                          systemImage: "arrow.up.forward.app")
                        .font(font(11.5, weight: .medium))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(visual.accentPrimary)
                .accessibilityIdentifier("quick-restore-open-port-binding")
            }
        } else {
            HStack(spacing: scaled(8)) {
                Button {
                    actions.startDeepDiagnosis(selectedTarget?.id)
                } label: {
                    Label(L10n.t("开始深度诊断…"),
                          systemImage: "waveform.path.ecg.rectangle")
                        .font(font(12, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isT2Target || restore.isRestoreTaskActive
                          || ActiveOperationCoordinator.shared.isBusy)
                .accessibilityIdentifier("quick-restore-deep-start")
                Spacer(minLength: 0)
            }
            Text(isT2Target
                 ? L10n.t("深度诊断仅限 Apple Silicon；T2 机型已置灰。")
                 : L10n.t("深度诊断以独立签名子进程开启设备端日志，仅用于故障板定位。"))
                .font(font(PortDeviceTypography.secondaryBodySize))
                .foregroundStyle(isT2Target
                    ? visual.stateDFU : visual.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var firmwareMenu: some View {
        Menu {
            if visibleFirmwareEntries.isEmpty {
                // R11.31.20（B1-UI）：T2 目标明确说明走 Configurator 在线/缓存
                // bridgeOS，而不是给出空列表或 UniversalMac 错误选项。
                Text(isT2Target
                     ? L10n.t(T2LocalFirmwarePolicy.bridgeOSHint)
                     : L10n.t("本地固件库没有匹配的 IPSW"))
            } else {
                ForEach(visibleFirmwareEntries) { entry in
                    Button {
                        Task {
                            // R11.32A3（P1-1 UI）：固件只能写进本口冻结目标
                            // 自己的草稿；没有目标就什么都不写，绝不回退全局
                            // `loadFirmware`（会把 A 口固件写到 B 口任务上）。
                            guard let target = selectedTarget else { return }
                            await restore.prepareFirmwareDraft(
                                for: target, url: entry.url)
                        }
                    } label: {
                        Text(firmwareLabel(entry))
                    }
                }
            }
        } label: {
            HStack(spacing: scaled(5)) {
                Image(systemName: "externaldrive")
                    .font(font(10.5, weight: .medium))
                Text(currentFirmwareText)
                    .font(font(PortDeviceTypography.cardMetaSize, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                // R11.32A7（Track 2）：T2 + 空池时隐藏下拉箭头，固定只读胶囊。
                if t2FirmwareMenuPresentation.isChevronVisible {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(font(8, weight: .semibold))
                }
            }
            .foregroundStyle(visual.textSecondary)
            .padding(.horizontal, scaled(8))
            .frame(minHeight: scaled(22))
            .background(visual.textPrimary.opacity(0.05), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        // R11.32A3（P1-1 UI）：无本口目标时没有可安全绑定的固件草稿，
        // 直接禁用选择，绝不落到全局固件状态。
        // R11.32A7（Track 2）：T2 + 空池时禁用菜单，只读展示在线/缓存 bridgeOS。
        .disabled(isRunning || selectedTarget == nil
                  || t2FirmwareMenuPresentation.isDisabled)
        .accessibilityIdentifier("quick-restore-firmware-menu")
    }

    private var prewarmBadge: some View {
        Group {
            // R11.32A7（Track 2）：T2 + 空池时预热徽章不适用于在线 bridgeOS，隐藏。
            if t2FirmwareMenuPresentation.isPrewarmVisible {
                if let entry = currentFirmwareEntry,
                   prewarm.indexedIPSWPaths.contains(
                       PrewarmRecordLookupIndex.canonicalPath(for: entry.url)) {
                    Text(L10n.t("已预热"))
                        .font(font(PortDeviceTypography.cardMetaSize, weight: .semibold))
                        .foregroundStyle(visual.stateSuccess)
                } else {
                    Text(L10n.t("未预热"))
                        .font(font(PortDeviceTypography.cardMetaSize))
                        .foregroundStyle(visual.textTertiary)
                }
            }
        }
    }

    private var currentFirmwareText: String {
        // R11.32A7（Track 2）：T2 且本地池为空时固定展示只读在线/缓存 bridgeOS，
        // 即使草稿里残留了不在可见池内的条目也不冒充「已选固件」。
        if t2FirmwareMenuPresentation.isDisabled {
            return L10n.t("bridgeOS（在线/缓存）")
        }
        if let entry = currentFirmwareEntry {
            return firmwareLabel(entry)
        }
        // R11.31.20（B1-UI）：T2 空池不是「没选固件」，而是明确的在线路径。
        if isT2Target {
            return L10n.t("bridgeOS（在线/缓存）")
        }
        return L10n.t("选择固件…")
    }

    private func firmwareLabel(_ entry: FirmwareLibraryEntry) -> String {
        let version = entry.metadata?.productVersion ?? ""
        let build = entry.metadata?.productBuild ?? ""
        let versionText = [version, build]
            .filter { !$0.isEmpty }
            .joined(separator: " (")
            .appending(build.isEmpty ? "" : ")")
        return versionText.isEmpty
            ? entry.url.lastPathComponent
            : versionText
    }

    // MARK: - R11.32A8（Track 2）撤销提示条 / 失败维修提示

    /// 本卡「当前设备」事实：优先本口目标；无本口目标时用同口观察设备证明。
    /// 两者都拿不到可证明的 ECID 时返回 nil（fail-closed，不显示失败横幅）。
    private var currentFailureDevice: QuickRestoreFailureCurrentDevice? {
        if let target = selectedTarget {
            return QuickRestoreFailureCurrentDevice(
                portKey: target.portKey ?? "",
                ecid: target.canonicalHex)
        }
        let observed = device.orderedDisplayPorts
            .first { $0.id == cardPortKey }
            .flatMap { device.observedDevice(for: $0) }
        return QuickRestoreFailureCurrentDevice(
            portKey: cardPortKey,
            ecid: observed?.ecid)
    }

    private var recentFailureTask: RestoreTaskSnapshot? {
        QuickRestoreFailureBannerPolicy.recentFailureTask(
            primary: restore.lastCompletedTaskSnapshot,
            secondary: restore.lastSecondaryTaskSnapshot,
            currentDevice: currentFailureDevice)
    }

    private var recentFailurePresentation:
        QuickRestoreFailureBannerPresentation? {
        guard !isRunning else { return nil }
        return QuickRestoreFailureBannerPolicy.bannerPresentation(
            primary: restore.lastCompletedTaskSnapshot,
            secondary: restore.lastSecondaryTaskSnapshot,
            currentDevice: currentFailureDevice,
            dismissedTaskID: dismissedFailureTaskID)
    }

    /// R11.32A8（Track 2）：确认撤销后的琥珀色可操作提示条。
    @ViewBuilder
    private var revocationBanner: some View {
        if let notice = revocationNotice {
            VStack(alignment: .leading, spacing: scaled(4)) {
                HStack(spacing: scaled(6)) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(font(11, weight: .semibold))
                        .foregroundStyle(visual.stateDFU)
                    Text(QuickRestoreRevocationCopy.titleText(for: notice))
                        .font(font(
                            PortDeviceTypography.cardTitleSize,
                            weight: .semibold))
                        .foregroundStyle(visual.stateDFU)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: scaled(4))
                }
                Text(QuickRestoreRevocationCopy.detailText(for: notice))
                    .font(font(PortDeviceTypography.cardMetaSize))
                    .foregroundStyle(visual.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("quick-restore-revocation-detail")
                HStack(spacing: scaled(6)) {
                    Button(L10n.t("刷新目标并重试")) {
                        onRefreshTargets()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("quick-restore-revocation-refresh")
                    Button(L10n.t("关闭")) {
                        onDismissRevocationNotice()
                    }
                    .buttonStyle(.plain)
                    .font(font(10.5, weight: .medium))
                    .foregroundStyle(visual.textTertiary)
                    .accessibilityIdentifier("quick-restore-revocation-dismiss")
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, scaled(8))
            .padding(.vertical, scaled(6))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                visual.stateDFU.opacity(increaseContrast ? 0.18 : 0.10),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        visual.stateDFU.opacity(increaseContrast ? 0.9 : 0.55),
                        lineWidth: 0.7)
            }
            .accessibilityIdentifier("quick-restore-revocation-banner")
        }
    }

    /// R11.32A8（Track 2）：本口本机最近失败终态横幅；命中 `2006` 卡点时在
    /// 失败结果条**正下方**再挂 2 行极简维修动作。
    @ViewBuilder
    private var failureBannerSection: some View {
        if let presentation = recentFailurePresentation,
           let task = recentFailureTask {
            VStack(alignment: .leading, spacing: scaled(4)) {
                failureBanner(presentation)
                if let diagnosis = restore.diagnosticSummary(for: task) {
                    failureHardwareHint(diagnosis)
                }
            }
        }
    }

    /// 紧凑红色失败结果条：标题 + 「切深度诊断」/「关闭」两个快捷入口。
    private func failureBanner(
        _ presentation: QuickRestoreFailureBannerPresentation
    ) -> some View {
        HStack(spacing: scaled(6)) {
            Image(systemName: "xmark.octagon.fill")
                .font(font(11, weight: .semibold))
                .foregroundStyle(visual.stateError)
            Text(L10n.t(presentation.titleText))
                .font(font(
                    PortDeviceTypography.cardTitleSize,
                    weight: .semibold))
                .foregroundStyle(visual.stateError)
                .accessibilityIdentifier("quick-restore-failure-title")
            Spacer(minLength: scaled(4))
            Button(L10n.t("切深度诊断")) {
                actions.startDeepDiagnosis(selectedTarget?.id)
            }
            .buttonStyle(.plain)
            .font(font(10.5, weight: .medium))
            .foregroundStyle(visual.accentPrimary)
            .accessibilityIdentifier("quick-restore-failure-deep-diagnosis")
            Button(L10n.t("关闭")) {
                // 只收起本次横幅；不删除历史、不改终态、不发设备指令。
                dismissedFailureTaskID = presentation.taskID
            }
            .buttonStyle(.plain)
            .font(font(10.5, weight: .medium))
            .foregroundStyle(visual.textTertiary)
            .accessibilityIdentifier("quick-restore-failure-close")
        }
        .padding(.horizontal, scaled(8))
        .padding(.vertical, scaled(6))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            visual.stateError.opacity(increaseContrast ? 0.16 : 0.09),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    visual.stateError.opacity(increaseContrast ? 0.9 : 0.5),
                    lineWidth: 0.7)
        }
        .accessibilityIdentifier("quick-restore-failure-banner")
    }

    /// 日常刷机 2 行硬件卡点提示：第 1 行粗体结论 + 第 2 行实修动作。
    private func failureHardwareHint(
        _ diagnosis: RestoreFailureHardwareDiagnosis
    ) -> some View {
        VStack(alignment: .leading, spacing: scaled(2)) {
            Text(L10n.t(diagnosis.quickHeadline))
                .font(font(
                    PortDeviceTypography.cardMetaSize,
                    weight: .semibold))
                .foregroundStyle(visual.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Text(L10n.t(diagnosis.quickActionHint))
                .font(font(PortDeviceTypography.cardMetaSize))
                .foregroundStyle(visual.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, scaled(8))
        .padding(.vertical, scaled(5))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            visual.stateDFU.opacity(increaseContrast ? 0.14 : 0.08),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    visual.stateDFU.opacity(increaseContrast ? 0.8 : 0.4),
                    lineWidth: 0.7)
        }
        .accessibilityIdentifier("quick-restore-failure-hardware-hint")
    }

    // MARK: - R11.31.1（A2）成功横幅

    /// 当前卡片的端口键与成功终态归属判定使用同一来源：显式选中目标优先，
    /// 否则跟随左侧物理控制端口。
    private var currentPortKey: String {
        cardPlan.portKey
    }

    /// R11.31.3（P1-5）：当前设备身份（ECID + 连接代次）。空闲时优先显式
    /// 选中目标；没有目标时用同端口观察到的设备证明「还是上一台机器」。
    private var currentSuccessDevice: QuickRestoreSuccessCurrentDevice? {
        if let target = selectedTarget {
            return QuickRestoreSuccessCurrentDevice(
                portKey: target.portKey ?? "",
                ecid: target.canonicalHex,
                connectionGeneration: target.connectionGeneration)
        }
        let port = device.selectedLivePort
        let observed = port.flatMap { device.observedDevice(for: $0) }
        return QuickRestoreSuccessCurrentDevice(
            portKey: device.selectedLiveKey,
            ecid: observed?.ecid,
            connectionGeneration: observed?.connectionGeneration)
    }

    /// 最近一次属于当前端口且属于当前设备（ECID/连接代次）的成功终态。
    /// 截图夹具的进程内合成成功终态没有真实设备身份，沿用空载语义。
    private var recentSuccessTask: RestoreTaskSnapshot? {
        if let fixture = R1131_1UIFixtures.shared.quickSuccessTask(
            selectedPortKey: currentPortKey) {
            return fixture
        }
        return QuickRestoreSuccessPolicy.recentSuccessTask(
            primary: restore.lastCompletedTaskSnapshot,
            secondary: restore.lastSecondaryTaskSnapshot,
            currentDevice: currentSuccessDevice)
    }

    private var successBannerPresentation:
        QuickRestoreSuccessBannerPresentation? {
        guard !isRunning, let task = recentSuccessTask else { return nil }
        return QuickRestoreSuccessPolicy.banner(
            for: task,
            baseline: goldenBaselines.availability(
                modelIdentifier: task.target.productType
                    ?? task.target.machineIdentifier),
            captureMessage: goldenBaselines.lastCaptureMessage)
    }

    /// A2：空闲态绿色成功横幅。真实耗时只在 > 0 时显示；基准状态来自
    /// `GoldenBaselineStore` 的真实建档结果，导出走既有 raw archive 导出。
    private func successBanner(
        _ presentation: QuickRestoreSuccessBannerPresentation,
        task: RestoreTaskSnapshot
    ) -> some View {
        VStack(alignment: .leading, spacing: scaled(5)) {
            HStack(spacing: scaled(6)) {
                Image(systemName: "checkmark.seal.fill")
                    .font(font(11.5, weight: .semibold))
                    .foregroundStyle(visual.stateSuccess)
                Text(L10n.t(presentation.titleText))
                    .font(font(
                        PortDeviceTypography.cardTitleSize,
                        weight: .semibold))
                    .foregroundStyle(visual.stateSuccess)
                    .accessibilityIdentifier("quick-restore-success-title")
                if let firmware = presentation.firmwareText {
                    Text(firmware)
                        .font(font(
                            PortDeviceTypography.cardMetaSize,
                            weight: .medium,
                            design: .monospaced))
                        .foregroundStyle(visual.textSecondary)
                        .lineLimit(1)
                }
                if let duration = presentation.durationText {
                    Text(L10n.t("耗时 ") + duration)
                        .font(font(PortDeviceTypography.cardMetaSize))
                        .foregroundStyle(visual.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: scaled(4))
                Button(L10n.t("关闭")) {
                    // 只收起本次横幅；不删除历史、不改终态、不发设备指令。
                    dismissedSuccessTaskID = presentation.taskID
                }
                .buttonStyle(.plain)
                .font(font(10.5, weight: .medium))
                .foregroundStyle(visual.textTertiary)
                .accessibilityIdentifier("quick-restore-success-close")
            }
            HStack(spacing: scaled(8)) {
                Image(systemName: presentation.baselineText == "未建档"
                      ? "circle.dashed" : "checkmark.shield")
                    .font(font(10, weight: .semibold))
                    .foregroundStyle(presentation.baselineText == "未建档"
                        ? visual.textTertiary : visual.stateSuccess)
                Text(L10n.t(presentation.baselineText))
                    .font(font(PortDeviceTypography.cardMetaSize))
                    .foregroundStyle(visual.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: scaled(4))
                Button(L10n.t("查看详细日志")) {
                    actions.openDetailedRestore()
                }
                .buttonStyle(.plain)
                .font(font(10.5, weight: .medium))
                .foregroundStyle(visual.accentPrimary)
                .accessibilityIdentifier("quick-restore-success-detail")
                Button(L10n.t("导出证据")) {
                    exportSuccessEvidence(task)
                }
                .buttonStyle(.plain)
                .font(font(10.5, weight: .medium))
                .foregroundStyle(isExportingEvidence
                    ? visual.textTertiary : visual.accentPrimary)
                .disabled(isExportingEvidence)
                .accessibilityIdentifier("quick-restore-success-export")
                // R11.31.20（B2-UI）：T2 成功后的手动重启快捷入口。
                if task.target.chipID == 0x8012 {
                    Button(L10n.t("立即发送重启请求")) {
                        restore.requestManualReboot()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(restore.lastCompletedFrozenBinding == nil)
                    .help(L10n.t("仅在本次成功后、冻结端口三元组仍一致时发送一次；失败不重试，绝不广播。"))
                    .accessibilityIdentifier("quick-restore-manual-reboot")
                }
            }
            // R11.31.20（B2-UI）：诚实回执（回执 ≠ 已开机）。
            if let receipt = restore.rebootReceiptText, !receipt.isEmpty {
                Text(receipt)
                    .font(font(9.5))
                    .foregroundStyle(visual.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("quick-restore-reboot-receipt")
            }
            // R11.32A3（P1-6 UI）：后台导出状态如实展示，绝不冻结窗口。
            if isExportingEvidence {
                HStack(spacing: scaled(5)) {
                    ProgressView().controlSize(.mini)
                    Text(L10n.t("正在后台导出原始日志…（主线程保持可响应）"))
                        .font(font(PortDeviceTypography.cardMetaSize))
                        .foregroundStyle(visual.textSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityIdentifier("quick-restore-success-exporting")
            }
            if let message = successExportMessage {
                Text(message)
                    .font(font(PortDeviceTypography.cardMetaSize))
                    .foregroundStyle(successExportFailed
                        ? visual.stateError : visual.stateSuccess)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("quick-restore-success-export-message")
            }
        }
        .padding(.horizontal, scaled(8))
        .padding(.vertical, scaled(6))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            visual.stateSuccess.opacity(increaseContrast ? 0.18 : 0.10),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(visual.stateSuccess.opacity(
                    increaseContrast ? 0.9 : 0.55), lineWidth: 0.7)
        }
        .accessibilityIdentifier("quick-restore-success-banner")
    }

    /// R11.32A3（P1-6 UI）：改用 Track 1 的异步导出切分
    /// （`exportRawArchiveAsync` 在主线程冻结 attemptID/归档/目的地，
    /// `RestoreRawArchiveExporter` 的 `ditto` 与逐文件读取/哈希在
    /// `Task.detached` 后台完成）。没有归档时只显示真实原因，绝不伪造导出成功。
    /// UI 不再调用同步导出入口，避免在主线程做磁盘/压缩工作。
    private func exportSuccessEvidence(_ task: RestoreTaskSnapshot) {
        guard task.rawArchive != nil else {
            successExportFailed = true
            successExportMessage = L10n.t(
                "该任务没有可导出的原始日志归档；未生成任何导出文件。")
            return
        }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.zip]
        if UIFixture.isActive, let isolatedRoot = UIFixture.isolatedRoot {
            panel.directoryURL = isolatedRoot
        }
        panel.nameFieldStringValue =
            "MRA-Restore-raw-\(task.attemptID.uuidString.prefix(8)).zip"
        // R11.32A3（P1-6 UI）：非阻塞 sheet，取消/关窗直接返回。
        NonBlockingPanel.present(panel) { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                isExportingEvidence = true
                successExportFailed = false
                successExportMessage = L10n.t("正在后台导出…")
                defer { isExportingEvidence = false }
                do {
                    try await restore.exportRawArchiveAsync(
                        attemptID: task.attemptID,
                        to: url)
                    if let status = restore.rawArchiveExportStatus?.message,
                       !status.isEmpty {
                        successExportMessage = status
                    } else {
                        successExportMessage = L10n.t(
                            "已导出到 \(url.path)")
                    }
                } catch {
                    successExportFailed = true
                    successExportMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: - 执行中

    /// R11.31.7（P1-3）：运行中每秒刷新耗时；空闲/无活跃任务时该分支不存在，
    /// `TimelineView` 随视图移除而停止唤醒。
    @ViewBuilder
    private func runningBody(_ task: RestoreTaskSnapshot) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            runningBodyContent(task)
        }
    }

    @ViewBuilder
    private func runningBodyContent(_ task: RestoreTaskSnapshot) -> some View {
        // 单一数据源：该 attempt 的进度快照（缺失时由模型做令牌校验后的回退）。
        let snapshot = restore.progressSnapshot(for: task.attemptID)
        let projection = RestoreLiveProgressProjection.make(
            task: task,
            snapshot: snapshot)
        let fraction = projection?.fraction
        VStack(alignment: .leading, spacing: scaled(6)) {
            // R11.32A5（Track 3）：窄窗把进度条与「阶段 + 取消」拆成两行，
            // 取消（主操作）始终完整可见、不被裁切。
            ViewThatFits(in: .horizontal) {
                HStack(spacing: scaled(8)) {
                    progressIndicator(fraction)
                    runningProgressText(projection)
                    Spacer(minLength: scaled(4))
                    cancelButton(task)
                }
                VStack(alignment: .leading, spacing: scaled(4)) {
                    progressIndicator(fraction)
                    HStack(spacing: scaled(8)) {
                        runningProgressText(projection)
                        Spacer(minLength: scaled(4))
                        cancelButton(task)
                    }
                }
            }
            // R11.31.20（C1-UI）：封印后副文案（仅展示，不改变 99% 上限行为）。
            if restore.completionAwaitingBootReport {
                Text(L10n.t("系统与固件已写入并封印，目标 Mac 正在开机走进度条，等待启动回报…"))
                    .font(font(10.5, weight: .medium))
                    .foregroundStyle(visual.stateDFU)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(
                        "quick-restore-sealed-awaiting-boot-report")
            }
            // R11.32A5（Track 3）：基准 / 高速通道灯 / 已用时。窄窗折成两行，
            // 「正常刷机 · 480 Mb/s」与「本机型曾实测 10 Gb/s」不被截断。
            ViewThatFits(in: .horizontal) {
                HStack(spacing: scaled(6)) {
                    goldenBaselineBadge
                    highSpeedBadge
                    elapsedText(task: task, projection: projection)
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: scaled(3)) {
                    HStack(spacing: scaled(6)) {
                        goldenBaselineBadge
                        highSpeedBadge
                        Spacer(minLength: 0)
                    }
                    elapsedText(task: task, projection: projection)
                }
            }
            HStack(spacing: scaled(8)) {
                Button {
                    showLiveLog.toggle()
                    QuickRestoreLiveLogPreference.shared.isExpanded = showLiveLog
                } label: {
                    Label(showLiveLog
                          ? L10n.t("收实时日志 ▴")
                          : L10n.t("展开实时日志 ▾"),
                          systemImage: "text.alignleft")
                        .font(font(10.5, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(visual.accentPrimary)
                .accessibilityIdentifier("quick-restore-log-toggle")
                Button {
                    actions.openDetailedRestore()
                } label: {
                    Text(L10n.t("详细恢复 / 导出证据 →"))
                        .font(font(10.5, weight: .medium))
                        .foregroundStyle(visual.accentPrimary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("quick-restore-detail-running")
                Spacer(minLength: 0)
            }
            if showLiveLog {
                // R11.31.2（B3）：0.8s 刷新定时器只随预览子视图创建；
                // 折叠 / 空闲时零定时器唤醒。
                QuickRestoreLiveLogPreview(
                    task: task,
                    visual: visual,
                    zoomScale: zoomScale)
            }
        }
    }

    // MARK: - 运行态子视图（R11.32A5 Track 3 窄窗重排）

    @ViewBuilder
    private func progressIndicator(_ fraction: Double?) -> some View {
        if let fraction {
            ProgressView(value: min(1, max(0, fraction)))
                .progressViewStyle(.linear)
                .frame(maxWidth: scaled(220))
        } else {
            ProgressView()
                .progressViewStyle(.linear)
                .frame(maxWidth: scaled(220))
        }
    }

    private func runningProgressText(
        _ projection: RestoreLiveProgressProjection?
    ) -> some View {
        Text(projection.map {
            RestoreLiveProgressLine.text(projection: $0)
        } ?? L10n.t("恢复写入中"))
            .font(font(PortDeviceTypography.cardMetaSize, weight: .medium))
            .foregroundStyle(visual.textSecondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }

    private func cancelButton(_ task: RestoreTaskSnapshot) -> some View {
        Button(L10n.t("取消")) {
            restore.cancelRestore(attemptID: task.attemptID)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(!restore.canCancelRestoreTask)
        .accessibilityIdentifier("quick-restore-cancel")
    }

    @ViewBuilder
    private func elapsedText(
        task: RestoreTaskSnapshot,
        projection: RestoreLiveProgressProjection?
    ) -> some View {
        // R11.32A（A1-5）：并排展示「已用时 + 同型号参考（+ 未超时参考剩余）」。
        // 每 1 秒由外层 TimelineView 重建；任务终态由模型定格耗时。
        // 有可靠参考且 > 0 时才附参考/剩余；无参考只显示真实已用时。
        let elapsed = projection?.elapsedSeconds ?? 0
        if let reference = baselineAvailability.totalDurationSeconds,
           reference > 0 {
            Text(RestoreElapsedDisplay(
                elapsedSeconds: elapsed,
                referenceSeconds: reference,
                isTerminal: task.outcome != nil).line)
                .font(font(10))
                .foregroundStyle(visual.textTertiary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .accessibilityIdentifier("quick-restore-reference-duration")
                .help(L10n.t("已用时按单调时钟每秒刷新；参考耗时来自本机同型号历史成功记录，未命中不显示倒计时。"))
        } else {
            Text(L10n.t(RestoreElapsedDisplay(
                elapsedSeconds: elapsed,
                referenceSeconds: nil,
                isTerminal: task.outcome != nil).line))
                .font(font(10))
                .foregroundStyle(visual.textTertiary)
                .monospacedDigit()
                .lineLimit(1)
                .accessibilityIdentifier("quick-restore-reference-duration")
                .help(L10n.t("本机暂无同型号成功参考；只显示真实已用时，不伪造倒计时。"))
        }
    }

}

/// R11.31.2（B3）：运行中「展开实时日志」的预览子视图。
///
/// 0.8s 刷新定时器只在这个子视图存在时创建（`isRunning && showLiveLog`），
/// 折叠或空闲状态下 SwiftUI 不会实例化它，因此没有常驻定时器唤醒。
private struct QuickRestoreLiveLogPreview: View {
    let task: RestoreTaskSnapshot
    let visual: MRAVisualTokens
    let zoomScale: CGFloat

    private let logRefresh = Timer.publish(
        every: 0.8, on: .main, in: .common).autoconnect()

    private func scaled(_ value: CGFloat) -> CGFloat {
        PortDeviceZoomMetrics.scaled(value, scale: zoomScale)
    }

    private func font(
        _ baseSize: CGFloat,
        design: Font.Design = .default
    ) -> Font {
        .system(
            size: PortDeviceZoomMetrics.fontSize(baseSize, scale: zoomScale),
            design: design)
    }

    var body: some View {
        let records = RestoreLiveChineseTimeline.shared
            .records(for: task.attemptID)
            .suffix(8)
        let fixtureLines = R1131_1UIFixtures.shared
            .quickLogExpandedPreviewLines()
        return VStack(alignment: .leading, spacing: 2) {
            if records.isEmpty, let fixtureLines {
                ForEach(Array(fixtureLines.enumerated()), id: \.offset) { _, line in
                    Text(line.timestamp + "  " + L10n.t(line.text))
                        .font(font(9.6, design: .monospaced))
                        .foregroundStyle(visual.textSecondary)
                        .lineLimit(1)
                }
            } else if records.isEmpty {
                Text(L10n.t("等待可识别的中文流水…"))
                    .font(font(10, design: .monospaced))
                    .foregroundStyle(visual.textTertiary)
            } else {
                ForEach(Array(records)) { record in
                    Text(record.timestampText + "  " + record.chineseText)
                        .font(font(9.6, design: .monospaced))
                        .foregroundStyle(record.kind == .fault
                            ? visual.stateError
                            : (record.kind == .info
                                ? visual.textTertiary
                                : visual.textSecondary))
                        .lineLimit(2)
                }
            }
        }
        .padding(scaled(6))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(visual.canvasPrimary.opacity(0.6),
                    in: RoundedRectangle(cornerRadius: 6))
        .onReceive(logRefresh) { _ in }
        .accessibilityIdentifier("quick-restore-live-log")
    }
}
