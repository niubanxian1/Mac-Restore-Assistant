import AppKit
import SwiftUI

// MARK: - R11 五态展示
//
// 五种工作流状态：idle / DFU / executing / success / failure。
// 展示约束（由 `R11StatePresenter` 的纯数据保证，视图只负责渲染）：
// - 每个状态恰好一个实心主操作；其余为次要操作；
// - 禁用操作在按钮下方内联显示原因（不仅依赖 `.help`）；
// - 以 sheet 呈现时提供显式「×」关闭；
// - T2 目标始终展示 bridgeOS 联网恢复横幅；
// - 端口级 DFU 入口在任何状态下都保留（展示与操作分离）；
// - 不设置键盘默认动作（避免回车误触设备命令）；
// - 关闭/切换面板不终止、不清除底层 Restore 任务。

enum R11WorkflowState: String, Codable, Equatable, CaseIterable, Sendable {
    case idle
    case dfu
    case executing
    case success
    case failure

    var title: String {
        switch self {
        case .idle: return "等待设备"
        case .dfu: return "DFU 就绪"
        case .executing: return "执行中"
        case .success: return "已完成"
        case .failure: return "失败"
        }
    }

    var accessibilityIdentifier: String { "r11-state-\(rawValue)" }
}

enum R11StateActionKind: String, Codable, Equatable, Sendable {
    case scanPorts
    case enterDFU
    case startRestore
    case viewProgress
    case cancelRestore
    case retry
    case exportLog
    case close
}

struct R11StateAction: Identifiable, Equatable, Sendable {
    let kind: R11StateActionKind
    var title: String
    var isPrimary: Bool
    var isEnabled: Bool
    /// 禁用原因必须内联展示；视图不得只放进 `.help`。
    var disabledReason: String?
    var isDestructive: Bool
    var requiresConfirmation: Bool

    var id: String { kind.rawValue }

    init(
        kind: R11StateActionKind,
        title: String,
        isPrimary: Bool = false,
        isEnabled: Bool = true,
        disabledReason: String? = nil,
        isDestructive: Bool = false,
        requiresConfirmation: Bool = false
    ) {
        self.kind = kind
        self.title = title
        self.isPrimary = isPrimary
        self.isEnabled = isEnabled
        self.disabledReason = disabledReason
        self.isDestructive = isDestructive
        self.requiresConfirmation = requiresConfirmation
    }
}

struct R11StateBanner: Equatable, Sendable {
    enum Tone: String, Equatable, Sendable {
        case info
        case warning
        case error
    }

    let tone: Tone
    let title: String
    let message: String

    static let bridgeOS = R11StateBanner(
        tone: .warning,
        title: "T2 bridgeOS 联网恢复",
        message: "该目标是 T2：走 bridgeOS 联网恢复，不使用 M 系列 IPSW 预热；DFU 入口仍按端口单独确认，禁止广播。")
}

/// 端口级 DFU 入口（只读展示）。任何状态下都保留，避免状态切换时丢失端口事实。
struct R11PortDFUEntry: Identifiable, Equatable, Sendable {
    let portKey: String
    let controllerName: String
    let portNumber: Int
    let rid: Int

    var id: String { "\(portKey):\(rid)" }

    init(portKey: String, controllerName: String, portNumber: Int, rid: Int) {
        self.portKey = portKey
        self.controllerName = controllerName
        self.portNumber = portNumber
        self.rid = rid
    }

    init(hostPort: LiveHostPort) {
        self.init(
            portKey: "\(hostPort.controller):\(hostPort.portNumber)",
            controllerName: hostPort.controller,
            portNumber: hostPort.portNumber,
            rid: hostPort.rid)
    }

    var displayName: String {
        "\(controllerName) · 端口 \(portNumber) · RID \(rid)"
    }
}

struct R11StateContext: Equatable, Sendable {
    /// T2 目标：bridgeOS 横幅始终展示。
    var isT2 = false
    /// 当前端口；非 nil 时端口级 DFU 入口在所有状态保留。
    var port: R11PortDFUEntry?
    var canEnterDFU = true
    var enterDFUDisabledReason: String?
    var canStart = false
    var startDisabledReason: String?
    var isCancellable = false
    var cancelDisabledReason: String?
    var canRetry = false
    var retryDisabledReason: String?
    var logAvailable = true
    var failureSummary = ""
    var failureStage = ""
    var failureReasonCode = ""
    var successSummary = ""
    var progressText = ""
    var progressPercent: Int?
    var isSheet = false
    /// 底层是否已有任务（只用于展示说明，视图绝不清理它）。
    var hasUnderlyingTask = false

    init() {}
}

struct R11StatePresentation: Equatable, Sendable {
    let state: R11WorkflowState
    let title: String
    let message: String
    let actions: [R11StateAction]
    let banner: R11StateBanner?
    /// 端口级 DFU 入口：只要上下文存在端口，任何状态都保留。
    let dfuEntry: R11PortDFUEntry?
    let showsExplicitClose: Bool
    let closeTitle: String
    let showsProgress: Bool
    let progressPercent: Int?
    let progressText: String
    /// 展示层永远不会清理/终止底层任务。
    let preservesUnderlyingState: Bool

    var primaryAction: R11StateAction? {
        actions.first { $0.isPrimary }
    }

    var secondaryActions: [R11StateAction] {
        actions.filter { !$0.isPrimary }
    }

    /// 必须恰好一个实心主操作。
    var primaryActionCount: Int {
        actions.filter(\.isPrimary).count
    }

    var hasExactlyOnePrimaryAction: Bool {
        primaryActionCount == 1
    }

    /// 内联展示的禁用原因（供视图与测试共用）。
    var inlineDisabledReasons: [String] {
        actions.compactMap { action in
            action.isEnabled ? nil : action.disabledReason
        }
    }

    var isSheet: Bool { showsExplicitClose }

    var dfuEntryRetained: Bool { dfuEntry != nil }
}

enum R11StatePresenter {
    static func presentation(
        for state: R11WorkflowState,
        context: R11StateContext = R11StateContext()
    ) -> R11StatePresentation {
        let actions = actions(for: state, context: context)
        let banner: R11StateBanner? = context.isT2 ? .bridgeOS : nil
        let common = (
            banner: banner,
            dfuEntry: context.port,
            showsExplicitClose: context.isSheet,
            closeTitle: "×",
            showsProgress: state == .executing,
            progressPercent: state == .executing ? context.progressPercent : nil,
            progressText: state == .executing ? context.progressText : ""
        )
        switch state {
        case .idle:
            return R11StatePresentation(
                state: .idle,
                title: "等待设备",
                message: idleMessage(context),
                actions: actions,
                banner: common.banner,
                dfuEntry: common.dfuEntry,
                showsExplicitClose: common.showsExplicitClose,
                closeTitle: common.closeTitle,
                showsProgress: common.showsProgress,
                progressPercent: common.progressPercent,
                progressText: common.progressText,
                preservesUnderlyingState: true)
        case .dfu:
            return R11StatePresentation(
                state: .dfu,
                title: "DFU 就绪",
                message: "已在目标端口确认 DFU 设备。确认固件与目标后才会启动 Restore。",
                actions: actions,
                banner: common.banner,
                dfuEntry: common.dfuEntry,
                showsExplicitClose: common.showsExplicitClose,
                closeTitle: common.closeTitle,
                showsProgress: common.showsProgress,
                progressPercent: common.progressPercent,
                progressText: common.progressText,
                preservesUnderlyingState: true)
        case .executing:
            return R11StatePresentation(
                state: .executing,
                title: "Restore 执行中",
                message: "任务正在运行；关闭此面板只影响展示，不会终止或清除底层任务。",
                actions: actions,
                banner: common.banner,
                dfuEntry: common.dfuEntry,
                showsExplicitClose: common.showsExplicitClose,
                closeTitle: common.closeTitle,
                showsProgress: common.showsProgress,
                progressPercent: common.progressPercent,
                progressText: common.progressText,
                preservesUnderlyingState: true)
        case .success:
            return R11StatePresentation(
                state: .success,
                title: "Restore 成功",
                message: successMessage(context),
                actions: actions,
                banner: common.banner,
                dfuEntry: common.dfuEntry,
                showsExplicitClose: common.showsExplicitClose,
                closeTitle: common.closeTitle,
                showsProgress: common.showsProgress,
                progressPercent: common.progressPercent,
                progressText: common.progressText,
                preservesUnderlyingState: true)
        case .failure:
            return R11StatePresentation(
                state: .failure,
                title: "Restore 失败",
                message: failureMessage(context),
                actions: actions,
                banner: common.banner,
                dfuEntry: common.dfuEntry,
                showsExplicitClose: common.showsExplicitClose,
                closeTitle: common.closeTitle,
                showsProgress: common.showsProgress,
                progressPercent: common.progressPercent,
                progressText: common.progressText,
                preservesUnderlyingState: true)
        }
    }

    static func actions(
        for state: R11WorkflowState,
        context: R11StateContext
    ) -> [R11StateAction] {
        switch state {
        case .idle:
            return [
                R11StateAction(
                    kind: .scanPorts,
                    title: "刷新端口",
                    isPrimary: true),
                R11StateAction(
                    kind: .enterDFU,
                    title: "进入 DFU（端口级）",
                    isEnabled: context.port != nil && context.canEnterDFU,
                    disabledReason: context.port == nil
                        ? "未识别到可用 USB-C 端口；请先刷新端口。"
                        : context.enterDFUDisabledReason),
                R11StateAction(
                    kind: .startRestore,
                    title: "开始 Restore",
                    isEnabled: false,
                    disabledReason: "尚未在目标端口确认 DFU 设备；请先进入 DFU。"),
            ]
        case .dfu:
            return [
                R11StateAction(
                    kind: .startRestore,
                    title: "开始 Restore",
                    isPrimary: true,
                    isEnabled: context.canStart,
                    disabledReason: context.canStart
                        ? nil
                        : (context.startDisabledReason ?? "尚未满足启动条件。")),
                R11StateAction(
                    kind: .enterDFU,
                    title: "重新进入 DFU（端口级）",
                    isEnabled: context.port != nil && context.canEnterDFU,
                    disabledReason: context.port == nil
                        ? "未识别到可用 USB-C 端口；请先刷新端口。"
                        : context.enterDFUDisabledReason),
                R11StateAction(
                    kind: .scanPorts,
                    title: "刷新端口"),
            ]
        case .executing:
            return [
                R11StateAction(
                    kind: .viewProgress,
                    title: "查看任务",
                    isPrimary: true),
                R11StateAction(
                    kind: .cancelRestore,
                    title: "取消 Restore",
                    isEnabled: context.isCancellable,
                    disabledReason: context.isCancellable
                        ? nil
                        : (context.cancelDisabledReason ?? "当前步骤不可取消；请等待进程启动或结束。"),
                    isDestructive: true,
                    requiresConfirmation: true),
                R11StateAction(
                    kind: .close,
                    title: "关闭面板"),
            ]
        case .success:
            return [
                R11StateAction(
                    kind: .viewProgress,
                    title: "查看结果",
                    isPrimary: true),
                R11StateAction(
                    kind: .exportLog,
                    title: "导出日志",
                    isEnabled: context.logAvailable,
                    disabledReason: context.logAvailable ? nil : "本次任务没有可导出的日志。"),
                R11StateAction(
                    kind: .close,
                    title: "关闭"),
            ]
        case .failure:
            return [
                R11StateAction(
                    kind: .retry,
                    title: "重试 Restore",
                    isPrimary: true,
                    isEnabled: context.canRetry,
                    disabledReason: context.canRetry
                        ? nil
                        : (context.retryDisabledReason ?? "当前失败不可直接重试；请先修复目标或固件。")),
                R11StateAction(
                    kind: .exportLog,
                    title: "导出日志",
                    isEnabled: context.logAvailable,
                    disabledReason: context.logAvailable ? nil : "本次任务没有可导出的日志。"),
                R11StateAction(
                    kind: .enterDFU,
                    title: "重新进入 DFU（端口级）",
                    isEnabled: context.port != nil && context.canEnterDFU,
                    disabledReason: context.port == nil
                        ? "未识别到可用 USB-C 端口；请先刷新端口。"
                        : context.enterDFUDisabledReason),
                R11StateAction(
                    kind: .close,
                    title: "关闭"),
            ]
        }
    }

    private static func idleMessage(_ context: R11StateContext) -> String {
        guard let port = context.port else {
            return "未识别到 USB-C 端口。连接设备后会按端口提供 DFU 入口。"
        }
        return "已识别端口：\(port.displayName)。请在该端口确认设备后进入 DFU。"
    }

    private static func successMessage(_ context: R11StateContext) -> String {
        let summary = context.successSummary
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return summary.isEmpty
            ? "Restore 已由权威终态确认成功。"
            : summary
    }

    private static func failureMessage(_ context: R11StateContext) -> String {
        var parts: [String] = []
        let stage = context.failureStage
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !stage.isEmpty { parts.append("阶段：\(stage)") }
        let code = context.failureReasonCode
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !code.isEmpty { parts.append("原因码：\(code)") }
        let summary = context.failureSummary
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !summary.isEmpty {
            parts.append(summary)
        } else {
            parts.append("未记录失败摘要；请查看原始日志或重新执行。")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 视图

/// 唯一实心主操作的样式；避免同一屏出现两个实心按钮。
private struct R11PrimaryActionButtonStyle: ButtonStyle {
    let palette: WorkbenchPalette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(R11StateContrast.readableText(on: palette.accent))
            .padding(.horizontal, 14)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(palette.accent.opacity(configuration.isPressed ? 0.78 : 1)))
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.92 : 1)
    }
}

enum R11StateContrast {
    static func readableText(on color: Color) -> Color {
        guard let ns = NSColor(color).usingColorSpace(.sRGB) else {
            return .white
        }
        let luminance = 0.2126 * ns.redComponent
            + 0.7152 * ns.greenComponent
            + 0.0722 * ns.blueComponent
        return luminance > 0.62 ? Color.black.opacity(0.88) : .white
    }
}

struct R11StatePanel: View {
    let presentation: R11StatePresentation
    let palette: WorkbenchPalette
    var onAction: (R11StateActionKind) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            stateHeader
            if let banner = presentation.banner {
                bannerView(banner)
            }
            if let entry = presentation.dfuEntry {
                portEntryView(entry)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.t(presentation.title))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.primaryText)
                Text(L10n.t(presentation.message))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if presentation.showsProgress {
                progressView
            }
            actionsView
            if presentation.state == .executing {
                Text(L10n.t("关闭此面板不会终止或清除底层 Restore 任务。"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(palette.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.separator, lineWidth: 0.8)
        }
        .accessibilityIdentifier("r11-state-panel-\(presentation.state.rawValue)")
    }

    private var stateHeader: some View {
        HStack(spacing: 8) {
            Text(L10n.t(presentation.state.title))
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(stateTone.opacity(0.18)))
                .foregroundStyle(stateTone)
            Spacer(minLength: 0)
            Image(systemName: "circle.fill")
                .font(.system(size: 7))
                .foregroundStyle(stateTone)
                .accessibilityHidden(true)
        }
    }

    private var stateTone: Color {
        switch presentation.state {
        case .idle: return palette.tertiaryText
        case .dfu: return palette.warning
        case .executing: return palette.accent
        case .success: return palette.success
        case .failure: return palette.danger
        }
    }

    private func bannerView(_ banner: R11StateBanner) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(banner.tone == .error ? palette.danger : palette.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t(banner.title))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.primaryText)
                Text(L10n.t(banner.message))
                    .font(.system(size: 10))
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.warning.opacity(0.10)))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.warning.opacity(0.18), lineWidth: 0.8)
        }
        .accessibilityIdentifier("r11-t2-bridgeos-banner")
    }

    private func portEntryView(_ entry: R11PortDFUEntry) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "cable.connector")
                .font(.system(size: 10))
                .foregroundStyle(palette.secondaryText)
            Text(L10n.t("端口级 DFU 入口"))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(palette.secondaryText)
            Text(entry.displayName)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(palette.tertiaryText)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(palette.panelMuted))
        .accessibilityIdentifier("r11-port-dfu-entry")
    }

    private var progressView: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if let percent = presentation.progressPercent {
                    ProgressView(value: Double(min(99, max(0, percent))) / 100)
                        .progressViewStyle(.linear)
                        .tint(palette.accent)
                        .frame(maxWidth: 260)
                    Text("\(min(99, max(0, percent)))%")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(palette.secondaryText)
                        .monospacedDigit()
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(palette.accent)
                        .frame(maxWidth: 260)
                }
            }
            if !presentation.progressText.isEmpty {
                Text(L10n.t(presentation.progressText))
                    .font(.system(size: 10))
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(2)
            }
        }
        .accessibilityIdentifier("r11-state-progress")
    }

    private var actionsView: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let primary = presentation.primaryAction {
                actionButton(primary)
            }
            ForEach(presentation.secondaryActions) { action in
                actionButton(action)
            }
        }
    }

    @ViewBuilder
    private func actionButton(_ action: R11StateAction) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if action.isPrimary {
                Button {
                    onAction(action.kind)
                } label: {
                    Text(L10n.t(action.title))
                }
                .buttonStyle(R11PrimaryActionButtonStyle(palette: palette))
                .disabled(!action.isEnabled)
                .accessibilityIdentifier("r11-action-\(action.kind.rawValue)")
                .accessibilityHint(
                    action.isEnabled ? "" : L10n.t(action.disabledReason ?? ""))
            } else {
                Button {
                    onAction(action.kind)
                } label: {
                    Text(L10n.t(action.title))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!action.isEnabled)
                .accessibilityIdentifier("r11-action-\(action.kind.rawValue)")
                .accessibilityHint(
                    action.isEnabled ? "" : L10n.t(action.disabledReason ?? ""))
            }
            if !action.isEnabled, let reason = action.disabledReason, !reason.isEmpty {
                Text(L10n.t(reason))
                    .font(.system(size: 9.5))
                    .foregroundStyle(palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(
                        "r11-disabled-reason-\(action.kind.rawValue)")
            }
        }
    }
}

/// sheet 形态：显式「×」关闭，绝不作为键盘默认动作。
struct R11StateSheet: View {
    let presentation: R11StatePresentation
    let palette: WorkbenchPalette
    var onAction: (R11StateActionKind) -> Void = { _ in }
    var onClose: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(L10n.t(presentation.title))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.primaryText)
                Spacer(minLength: 0)
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.secondaryText)
                        .frame(width: 22, height: 22)
                        .background(
                            Circle().fill(palette.panelMuted))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.t("关闭"))
                .accessibilityIdentifier("r11-sheet-close")
            }
            R11StatePanel(
                presentation: presentation,
                palette: palette,
                onAction: onAction)
        }
        .padding(12)
        .frame(minWidth: 360, maxWidth: 520)
        .background(palette.panelRaised)
        .accessibilityIdentifier("r11-state-sheet")
    }
}

/// 单一入口：普通面板 / sheet 自动选择，Lead 只需传 presentation。
struct R11StateViews: View {
    let presentation: R11StatePresentation
    let palette: WorkbenchPalette
    var onAction: (R11StateActionKind) -> Void = { _ in }
    var onClose: () -> Void = {}

    var body: some View {
        if presentation.showsExplicitClose {
            R11StateSheet(
                presentation: presentation,
                palette: palette,
                onAction: onAction,
                onClose: onClose)
        } else {
            R11StatePanel(
                presentation: presentation,
                palette: palette,
                onAction: onAction)
        }
    }
}
