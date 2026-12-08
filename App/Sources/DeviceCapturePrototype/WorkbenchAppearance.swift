import Combine
import Foundation
import SwiftUI

enum WorkbenchVisualStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case liquid
    case precision
    case spatial

    var id: String { rawValue }

    var title: String {
        switch self {
        case .liquid: return "Liquid Glass"
        case .precision: return "Precision Graphite"
        case .spatial: return "Spatial Pro"
        }
    }

    var subtitle: String {
        switch self {
        case .liquid: return "轻盈材质与克制层次，接近 Apple 原生表达"
        case .precision: return "石墨工程表面、清晰字段与低强度状态光"
        case .spatial: return "更明显的空间层次，仍保持专业数据可读性"
        }
    }

    var symbol: String {
        switch self {
        case .liquid: return "circle.grid.cross"
        case .precision: return "square.grid.3x3.square"
        case .spatial: return "square.3.layers.3d"
        }
    }
}

enum WorkbenchAppearanceMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// R11.24：端口与设备页面的三级字号缩放偏好。
///
/// 纯展示层：只影响「端口与设备」页（身份、HPM/PD、固件/预热、历史卡片与
/// 设备树外壳）的字号、间距和行高，不参与端口解析、设备控制、Restore、
/// Helper 授权或任何证据判定。级别固定为三级，不做自由缩放。
enum PortDeviceZoom: String, CaseIterable, Identifiable, Codable, Sendable {
    case standard
    case large
    case extraLarge

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "标准"
        case .large: return "大"
        case .extraLarge: return "特大"
        }
    }

    var detail: String {
        switch self {
        case .standard: return "100% · 维修默认字号"
        case .large: return "115% · 稍远距离或长时间阅读"
        case .extraLarge: return "130% · 演示或更大字号"
        }
    }

    var symbol: String {
        switch self {
        case .standard: return "textformat.size.smaller"
        case .large: return "textformat.size"
        case .extraLarge: return "textformat.size.larger"
        }
    }

    var scale: CGFloat {
        switch self {
        case .standard: return 1.0
        case .large: return 1.15
        case .extraLarge: return 1.30
        }
    }

    var percentText: String {
        "\(Int((scale * 100).rounded()))%"
    }

    static let minimumScale: CGFloat = 1.0
    static let maximumScale: CGFloat = 1.30

    /// 纯映射：把持久化或外部输入的缩放钳制在三级范围内。
    /// `NaN` 回落到标准；`±∞` 由 `min/max` 钳制到两端。
    static func clampedScale(_ raw: CGFloat) -> CGFloat {
        guard !raw.isNaN else { return minimumScale }
        return min(max(raw, minimumScale), maximumScale)
    }

    /// 纯映射：按最接近的级别恢复；用于旧数据或异常输入的可恢复降级。
    static func nearest(toScale raw: CGFloat) -> PortDeviceZoom {
        let clamped = clampedScale(raw)
        return allCases.min {
            abs($0.scale - clamped) < abs($1.scale - clamped)
        } ?? .standard
    }

    /// 放大一级；已到「特大」时保持不变。
    var zoomedIn: PortDeviceZoom {
        switch self {
        case .standard: return .large
        case .large, .extraLarge: return .extraLarge
        }
    }

    /// 缩小一级；已到「标准」时保持不变。
    var zoomedOut: PortDeviceZoom {
        switch self {
        case .standard, .large: return .standard
        case .extraLarge: return .large
        }
    }

    static func zoom(fromStoredValue raw: String?) -> PortDeviceZoom {
        guard let raw, let zoom = PortDeviceZoom(rawValue: raw) else {
            return .standard
        }
        return zoom
    }
}

/// 纯尺寸映射：把「标准」字号/间距换算为当前缩放，并统一对齐到 0.5pt。
/// 不改变 SwiftUI 布局算法，只提供稳定、可测试的数值。
enum PortDeviceZoomMetrics {
    /// 缩放后的点值。对 1.15 / 1.30 这类比例统一对齐到 0.5pt，避免
    /// 亚像素字号导致文字发虚；非有限或负数输入返回 0。
    static func scaled(_ base: CGFloat, scale: CGFloat) -> CGFloat {
        guard base.isFinite, base > 0 else { return 0 }
        let value = base * PortDeviceZoom.clampedScale(scale)
        return (value * 2).rounded() / 2
    }

    /// 缩放后的字号。最小 9pt，避免次级文字在非常规输入下不可读。
    static func fontSize(_ base: CGFloat, scale: CGFloat) -> CGFloat {
        max(9, scaled(base, scale: scale))
    }
}

/// R11.24：端口与设备页的标准（100%）字号层级。关键数值全部落在 12–16pt；
/// 缩放只通过 `PortDeviceZoomMetrics` 放大，不压缩字号。
enum PortDeviceTypography {
    /// 端口名称（页面内容区）。
    static let portNameSize: CGFloat = 16
    /// 页面头部状态/角色等次级信息。
    static let pageHeaderSecondarySize: CGFloat = 11.5
    /// 卡片标题（HPM / 固件 / 历史 / 设备树）。
    static let cardTitleSize: CGFloat = 12.5
    /// 卡片角标 / 说明等元信息。
    static let cardMetaSize: CGFloat = 11
    /// 身份字段标签。
    static let identityLabelSize: CGFloat = 11
    /// 身份字段值（机型 / A 号、ECID、CPID/BDID、模式）。
    static let identityValueSize: CGFloat = 13.5
    /// HPM / PD / 链路速率等关键测量值。
    static let metricValueSize: CGFloat = 13.5
    /// 固件 / 预热 / 历史行关键值。
    static let rowValueSize: CGFloat = 12.5
    /// 详情 pane 标题。
    static let detailTitleSize: CGFloat = 16
    /// 详情 pane 正文与复制字段。
    static let detailBodySize: CGFloat = 12.5
    /// 次级正文 / 帮助文案。
    static let secondaryBodySize: CGFloat = 11
}

/// R11.24：端口页布局纯函数（设备树高度 / 身份卡列数）。目标窗口
/// 1100×720 与 920 最小宽度下都要保证概览区可滚动，身份字段不被压缩或截断。
enum PortDevicePageLayout {
    static let contentInset: CGFloat = 14
    static let identityMinCellWidth: CGFloat = 145
    static let treeMinimumHeight: CGFloat = 210
    static let treeReservedChrome: CGFloat = 280
    static let treeHeightFraction: CGFloat = 0.46

    static func treeHeight(availableHeight: CGFloat, scale: CGFloat) -> CGFloat {
        let minimum = PortDeviceZoomMetrics.scaled(
            treeMinimumHeight, scale: scale)
        guard availableHeight.isFinite, availableHeight > 0 else {
            return minimum
        }
        let reserved = PortDeviceZoomMetrics.scaled(
            treeReservedChrome, scale: scale)
        let proportional = availableHeight * treeHeightFraction
        return min(
            max(minimum, proportional),
            max(minimum, availableHeight - reserved))
    }

    /// 身份卡列数：4 列放得下就 4 列，否则 2 列换行；绝不为塞进一行而
    /// 压缩或截断 A / 机型标识符 / CPID / BDID（见身份展示规范 11.4）。
    static func identityColumnCount(
        availableWidth: CGFloat,
        scale: CGFloat
    ) -> Int {
        guard availableWidth.isFinite, availableWidth > 0 else { return 2 }
        let minimumCell = PortDeviceZoomMetrics.scaled(
            identityMinCellWidth, scale: scale)
        guard minimumCell > 0 else { return 2 }
        let fitted = Int(availableWidth / minimumCell)
        return fitted >= 4 ? 4 : 2
    }
}

/// 端口页缩放环境值：仅由 `MinimalPortDeviceWorkspace` 注入；默认 1.0，
/// 侧栏、顶栏与其他工作区不会读取，因此不会跟随缩放。
private struct PortDeviceZoomScaleEnvironmentKey: EnvironmentKey {
    static let defaultValue: CGFloat = PortDeviceZoom.standard.scale
}

extension EnvironmentValues {
    var portDeviceZoomScale: CGFloat {
        get { self[PortDeviceZoomScaleEnvironmentKey.self] }
        set {
            self[PortDeviceZoomScaleEnvironmentKey.self] =
                PortDeviceZoom.clampedScale(newValue)
        }
    }
}

enum WorkbenchAppearancePreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case pure
    case balanced
    case immersive
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pure: return "纯净"
        case .balanced: return "均衡"
        case .immersive: return "沉浸"
        case .custom: return "自定义"
        }
    }

    var subtitle: String {
        switch self {
        case .pure: return "低装饰、低动效，优先长时间阅读与稳定功耗"
        case .balanced: return "克制的材质与反馈，日常维修推荐默认"
        case .immersive: return "更完整的层次与局部环境反馈"
        case .custom: return "独立参数，不再跟随预设覆盖"
        }
    }

    var symbol: String {
        switch self {
        case .pure: return "circle"
        case .balanced: return "circle.lefthalf.filled"
        case .immersive: return "sparkles.rectangle.stack"
        case .custom: return "slider.horizontal.3"
        }
    }
}

@MainActor
final class WorkbenchAppearancePreferences: ObservableObject {
    nonisolated static let storageKey = "MRA.workbench.appearance.v1"

    @Published var visualStyle: WorkbenchVisualStyle {
        didSet { persistIfReady() }
    }

    @Published var appearanceMode: WorkbenchAppearanceMode {
        didSet { persistIfReady() }
    }

    @Published private(set) var currentPreset: WorkbenchAppearancePreset

    @Published var glassStrength: Double {
        didSet { markCustomAndPersist() }
    }

    @Published var edgeGlowStrength: Double {
        didSet { markCustomAndPersist() }
    }

    @Published var floatingDepth: Double {
        didSet { markCustomAndPersist() }
    }

    @Published var motionStrength: Double {
        didSet { markCustomAndPersist() }
    }

    @Published var ambientBreathingEnabled: Bool {
        didSet { markCustomAndPersist() }
    }

    @Published var particlesEnabled: Bool {
        didSet { markCustomAndPersist() }
    }

    @Published var parallaxEnabled: Bool {
        didSet { markCustomAndPersist() }
    }

    @Published var advanced3DEnabled: Bool {
        didSet { markCustomAndPersist() }
    }

    /// R11.24：端口与设备页三级缩放。尺寸偏好独立于视觉预设，不把预设
    /// 标记为“自定义”，也不影响任何设备状态判断。
    @Published var portDeviceZoom: PortDeviceZoom {
        didSet { persistIfReady() }
    }

    /// R11.24：DFU 第一阶段实验通道总开关，默认关闭。开启后左栏才出现
    /// Arm 0 / Arm 1 / Arm 2 实验菜单；关闭时左栏与 `f6b145a9` 完全一致。
    /// 持久化进既有 appearance 存档，但只调用 `persistIfReady()`——实验开关
    /// 不是视觉参数，**不得**把当前预设标记为「自定义」，也不参与任何设备
    /// 状态、端口解析或证据判定。
    @Published var dfuExperimentEnabled: Bool {
        didSet { persistIfReady() }
    }

    /// R11.26：「进入 DFU」可选时序档位，默认「智能早停（2.3s，推荐）」。
    /// 只决定第一枪后等待第二枪的窗口；最多 2 枪、目标端口冻结与共用 15.0s
    /// 被动观察上限都不受档位影响。持久化进既有 appearance 存档，不把预设
    /// 标记为「自定义」，也不参与任何设备状态或证据判定。
    @Published var dfuTimingProfile: DFUTimingProfile {
        didSet { persistIfReady() }
    }

    /// R11.29：「当前时序」chip → 设置页「DFU 时序策略」分组的一次性滚动定位。
    /// 纯导航状态：不持久化、不参与设备状态或证据判定。每次请求递增
    /// `settingsScrollRequestID`，因此连续两次点击同一 chip 也会再次滚动。
    nonisolated static let dfuTimingSectionScrollTarget = "dfu-timing-section"

    @Published private(set) var settingsScrollRequestID: UInt64 = 0
    @Published private(set) var settingsScrollTarget: String?

    /// 登记一次「打开设置后滚动到指定分组」的请求。
    func requestSettingsScroll(to target: String) {
        settingsScrollRequestID &+= 1
        settingsScrollTarget = target
    }

    /// 「当前时序」chip 专用入口：定位到「DFU 时序策略」分组。
    func requestDFUTimingSectionScroll() {
        requestSettingsScroll(to: Self.dfuTimingSectionScrollTarget)
    }

    /// 读取并清空待处理目标；滚动只发生一次。
    func consumeSettingsScrollTarget() -> String? {
        defer { settingsScrollTarget = nil }
        return settingsScrollTarget
    }

    private let defaults: UserDefaults
    private let storageKey: String
    private let launchEnvironment: [String: String]
    private var isApplyingValues = false

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = WorkbenchAppearancePreferences.storageKey,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        launchEnvironment = environment

        let snapshot = Self.loadSnapshot(from: defaults, key: storageKey)
        visualStyle = snapshot?.visualStyle ?? .precision
        appearanceMode = snapshot?.appearanceMode ?? .system
        currentPreset = snapshot?.preset ?? .balanced
        glassStrength = snapshot?.glassStrength ?? 0.46
        edgeGlowStrength = snapshot?.edgeGlowStrength ?? 0.16
        floatingDepth = snapshot?.floatingDepth ?? 0.30
        motionStrength = snapshot?.motionStrength ?? 0.46
        ambientBreathingEnabled = snapshot?.ambientBreathingEnabled ?? false
        particlesEnabled = snapshot?.particlesEnabled ?? false
        parallaxEnabled = snapshot?.parallaxEnabled ?? true
        advanced3DEnabled = snapshot?.advanced3DEnabled ?? false
        portDeviceZoom = snapshot?.portDeviceZoom ?? .standard
        // R11.24：实验通道默认关闭；旧存档缺少该字段时同样回落 false。
        dfuExperimentEnabled = snapshot?.dfuExperimentEnabled ?? false
        // R11.26：旧存档缺少档位字段时回落到推荐的智能早停 2.3s。
        dfuTimingProfile = snapshot?.dfuTimingProfile ?? .default
        applyLaunchOverridesWithoutSaving()
    }

    /// R11.24：放大端口页一级；页面未激活时调用是安全 no-op（由快捷键
    /// 安装条件保证不触发）。
    func zoomPortDeviceIn() {
        portDeviceZoom = portDeviceZoom.zoomedIn
    }

    /// R11.24：缩小端口页一级；已到标准时保持标准。
    func zoomPortDeviceOut() {
        portDeviceZoom = portDeviceZoom.zoomedOut
    }

    /// R11.24：重置端口页缩放为默认「标准」。
    func resetPortDeviceZoom() {
        portDeviceZoom = .standard
    }

    /// R11.24 截图夹具专用：只在当前进程内打开 DFU 实验通道，绝不写
    /// UserDefaults（`isApplyingValues` 会挡住 `persistIfReady()`），也不经过
    /// `markCustomAndPersist()`。生产环境没有任何调用点。
    func enableDFUExperimentForUIFixture() {
        guard UIFixture.isActive else { return }
        let wasApplyingValues = isApplyingValues
        isApplyingValues = true
        defer { isApplyingValues = wasApplyingValues }
        dfuExperimentEnabled = true
    }

    var motionIntensityIsReduced: Bool {
        motionStrength < 0.05
    }

    var colorScheme: ColorScheme? {
        appearanceMode.colorScheme
    }

    var backgroundMotionEnabled: Bool {
        ambientBreathingEnabled || particlesEnabled
    }

    func applyPreset(_ preset: WorkbenchAppearancePreset) {
        guard preset != .custom else { return }
        let wasApplyingValues = isApplyingValues
        isApplyingValues = true
        defer {
            isApplyingValues = wasApplyingValues
            if !wasApplyingValues {
                persistIfReady()
            }
        }

        switch preset {
        case .pure:
            glassStrength = 0.06
            edgeGlowStrength = 0
            floatingDepth = 0.08
            motionStrength = 0.16
            ambientBreathingEnabled = false
            particlesEnabled = false
            parallaxEnabled = false
            advanced3DEnabled = false
        case .balanced:
            glassStrength = 0.46
            edgeGlowStrength = 0.16
            floatingDepth = 0.30
            motionStrength = 0.46
            ambientBreathingEnabled = false
            particlesEnabled = false
            parallaxEnabled = true
            advanced3DEnabled = false
        case .immersive:
            glassStrength = 0.68
            edgeGlowStrength = 0.38
            floatingDepth = 0.58
            motionStrength = 0.64
            ambientBreathingEnabled = true
            particlesEnabled = false
            parallaxEnabled = true
            advanced3DEnabled = true
        case .custom:
            break
        }
        currentPreset = preset
    }

    func resetToDefaults() {
        isApplyingValues = true
        visualStyle = .precision
        appearanceMode = .system
        portDeviceZoom = .standard
        dfuExperimentEnabled = false
        dfuTimingProfile = .default
        applyPreset(.balanced)
        isApplyingValues = false
        persistIfReady()
    }

    private func markCustomAndPersist() {
        guard !isApplyingValues else { return }
        currentPreset = .custom
        persistIfReady()
    }

    private func persistIfReady() {
        guard !isApplyingValues else { return }
        let snapshot = Snapshot(
            schemaVersion: 1,
            visualStyle: visualStyle,
            appearanceMode: appearanceMode,
            preset: currentPreset,
            glassStrength: glassStrength,
            edgeGlowStrength: edgeGlowStrength,
            floatingDepth: floatingDepth,
            motionStrength: motionStrength,
            ambientBreathingEnabled: ambientBreathingEnabled,
            particlesEnabled: particlesEnabled,
            parallaxEnabled: parallaxEnabled,
            advanced3DEnabled: advanced3DEnabled,
            portDeviceZoom: portDeviceZoom,
            dfuExperimentEnabled: dfuExperimentEnabled,
            dfuTimingProfile: dfuTimingProfile
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: storageKey)
    }

    private func applyLaunchOverridesWithoutSaving() {
        let hasOverride =
            launchEnvironment["MRA_UI_VISUAL_STYLE"] != nil
            || launchEnvironment["MRA_UI_APPEARANCE_MODE"] != nil
            || launchEnvironment["MRA_UI_APPEARANCE_PRESET"] != nil
            || launchEnvironment["MRA_UI_PORT_DEVICE_ZOOM"] != nil
            || launchEnvironment["MRA_UI_DFU_EXPERIMENT"] != nil
            || launchEnvironment["MRA_UI_DFU_TIMING_PROFILE"] != nil
        guard hasOverride else { return }

        isApplyingValues = true
        defer { isApplyingValues = false }

        if let raw = launchEnvironment["MRA_UI_VISUAL_STYLE"],
           let value = WorkbenchVisualStyle(rawValue: raw) {
            visualStyle = value
        }
        if let raw = launchEnvironment["MRA_UI_APPEARANCE_MODE"],
           let value = WorkbenchAppearanceMode(rawValue: raw) {
            appearanceMode = value
        }
        if let raw = launchEnvironment["MRA_UI_APPEARANCE_PRESET"],
           let value = WorkbenchAppearancePreset(rawValue: raw),
           value != .custom {
            applyPreset(value)
        }
        // UI 隔离验收用：只覆盖本次启动，不写入持久化偏好。
        if let raw = launchEnvironment["MRA_UI_PORT_DEVICE_ZOOM"] {
            portDeviceZoom = PortDeviceZoom.zoom(fromStoredValue: raw)
        }
        // R11.24 实验通道隔离验收用：同样只覆盖本次启动，不写偏好。
        if let raw = launchEnvironment["MRA_UI_DFU_EXPERIMENT"],
           let value = Self.boolOverride(raw) {
            dfuExperimentEnabled = value
        }
        // R11.26 时序档位隔离验收用：只覆盖本次启动，不写偏好。
        if let raw = launchEnvironment["MRA_UI_DFU_TIMING_PROFILE"],
           let value = DFUTimingProfile(rawValue: raw) {
            dfuTimingProfile = value
        }
    }

    /// 只解析隔离验收用的布尔覆盖；无法识别时返回 nil（保持现状）。
    private static func boolOverride(_ raw: String) -> Bool? {
        switch raw.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on": return true
        case "0", "false", "no", "off": return false
        default: return nil
        }
    }

    private static func loadSnapshot(
        from defaults: UserDefaults,
        key: String
    ) -> Snapshot? {
        guard
            let data = defaults.data(forKey: key),
            let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
            snapshot.schemaVersion == 1
        else {
            return nil
        }
        return snapshot
    }
}

private struct Snapshot: Codable {
    let schemaVersion: Int
    let visualStyle: WorkbenchVisualStyle
    let appearanceMode: WorkbenchAppearanceMode
    let preset: WorkbenchAppearancePreset
    let glassStrength: Double
    let edgeGlowStrength: Double
    let floatingDepth: Double
    let motionStrength: Double
    let ambientBreathingEnabled: Bool
    let particlesEnabled: Bool
    let parallaxEnabled: Bool
    let advanced3DEnabled: Bool
    /// R11.24 新增；可选保证旧版 v1 快照（无此字段）仍能解码为默认「标准」。
    let portDeviceZoom: PortDeviceZoom?
    /// R11.24 新增；旧版快照缺少该字段时默认关闭实验通道。
    let dfuExperimentEnabled: Bool?
    /// R11.26 新增；旧版快照缺少该字段时默认「智能早停（2.3s，推荐）」。
    let dfuTimingProfile: DFUTimingProfile?
}
