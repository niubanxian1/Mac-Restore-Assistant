import Combine
import AppKit
import SwiftUI

// MARK: - R11.32A（A1-6）顶栏存储卷胶囊
//
// 合同：顶栏胶囊必须标明「内置/外置 + 卷名 + 可用空间」（如
// 「内置 · Macintosh HD · 663.0 GB 可用」），用 `URLResourceValues`
// （volumeIsInternalKey / volumeIsRemovableKey / volumeNameKey）如实读取；
// 未知时标「未知卷」绝不猜测；过长卷名截断 + tooltip 显示完整卷名与挂载路径。
struct WorkbenchStoragePill: Equatable, Sendable {
    enum VolumeLocation: String, Equatable, Sendable {
        case builtIn
        case external
        case unknown

        var label: String {
            switch self {
            case .builtIn: return "内置"
            case .external: return "外置"
            case .unknown: return "未知卷"
            }
        }

        var symbol: String {
            switch self {
            case .builtIn: return "internaldrive"
            case .external: return "externaldrive"
            case .unknown: return "questionmark.circle"
            }
        }
    }

    static let maximumNameCharacters = 14

    let location: VolumeLocation
    let volumeName: String?
    let availableBytes: Int64?
    let mountPath: String?

    static func make(
        location: VolumeLocation,
        volumeName: String?,
        availableBytes: Int64?,
        mountPath: String? = nil
    ) -> WorkbenchStoragePill {
        let trimmed = volumeName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return WorkbenchStoragePill(
            location: location,
            volumeName: (trimmed?.isEmpty == false) ? trimmed : nil,
            availableBytes: availableBytes,
            mountPath: mountPath)
    }

    /// 如实读取当前活跃存储卷（不探测、不猜测）。
    static func read(from url: URL) -> WorkbenchStoragePill {
        let keys: Set<URLResourceKey> = [
            .volumeIsInternalKey,
            .volumeIsRemovableKey,
            .volumeNameKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ]
        let values = try? url.resourceValues(forKeys: keys)
        let location: VolumeLocation
        if values?.volumeIsInternal == true {
            location = .builtIn
        } else if values?.volumeIsRemovable == true
                    || values?.volumeIsInternal == false {
            location = .external
        } else {
            location = .unknown
        }
        return make(
            location: location,
            volumeName: values?.volumeName,
            availableBytes: values?.volumeAvailableCapacityForImportantUsage,
            mountPath: mountPath(for: url))
    }

    /// 真实挂载点（statfs 的 `f_mntonname`）；读取失败时返回 nil，
    /// tooltip 明确写「挂载路径未知」，绝不猜一个路径。
    private static func mountPath(for url: URL) -> String? {
        var info = statfs()
        let status = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return statfs(path, &info)
        }
        guard status == 0 else { return nil }
        let mount = withUnsafeBytes(of: &info.f_mntonname) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return mount.isEmpty ? nil : mount
    }

    var fullName: String { volumeName ?? "未知卷名" }

    var displayName: String {
        guard let volumeName else { return "未知卷名" }
        guard volumeName.count > Self.maximumNameCharacters else {
            return volumeName
        }
        return String(volumeName.prefix(Self.maximumNameCharacters - 1)) + "…"
    }

    var availableText: String? {
        guard let availableBytes else { return "可用空间未知" }
        let gigabytes = Double(availableBytes) / 1_000_000_000
        return String(format: "%.1f GB 可用", gigabytes)
    }

    /// 例如「内置 · Macintosh HD · 663.0 GB 可用」。
    var label: String {
        [location.label, displayName, availableText]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    /// 窄窗口紧凑文案：仍保留内置/外置与卷名，只压缩可用空间。
    var compactLabel: String {
        let space: String?
        if let availableBytes {
            let gigabytes = Double(availableBytes) / 1_000_000_000
            space = gigabytes < 10
                ? String(format: "%.1fG", gigabytes)
                : String(format: "%.0fG", gigabytes)
        } else {
            space = "空间未知"
        }
        return [location.label, displayName, space]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    /// 完整卷名 + 挂载路径（无障碍/悬停用，绝不截断）。
    var helpText: String {
        let mount = mountPath ?? "挂载路径未知"
        return "\(location.label) · \(fullName) · 挂载于 \(mount)"
    }

    var accessibilityText: String {
        [location.label, fullName, availableText ?? "可用空间未知"]
            .compactMap { $0 }
            .joined(separator: " · ")
    }
}

/// R11.32A4（Track 3 / GPT #11）：主页顶栏存储卷的后台刷新器。
///
/// 刷新键 = **实际查询目录路径 + 挂载代次**：
/// - 修复「仅监听条目数量」：同数量换盘（目录路径相同、条目数不变）时，
///   挂载通知推进挂载代次即可触发真实重读，绝不沿用旧盘容量；
/// - 一次只允许一个在飞读取；期间最多保留**最新一次**待查请求；
/// - 离页/卸载调用 `invalidate()` 撤销发布资格，迟到结果直接丢弃；
/// - 容量与查询目录在同一个 `Snapshot` 成对回写；读取失败发布「未知」，
///   绝不用旧值冒充新盘容量。
@MainActor
final class WorkbenchFreeSpaceRefresher: ObservableObject {
    struct Key: Equatable, Sendable {
        let directoryPath: String
        let mountGeneration: UInt64
    }

    struct Snapshot: Equatable, Sendable {
        let key: Key
        let directory: URL
        let pill: WorkbenchStoragePill
    }

    @Published private(set) var snapshot: Snapshot?
    /// 仅供行为单测断言：真实读取完成次数、原子发布次数。
    private(set) var completedReadCount = 0
    private(set) var publishedCount = 0

    private let readPill: @Sendable (URL) -> WorkbenchStoragePill
    private var mountGeneration: UInt64 = 0
    private var isActive = false
    private var inFlightKey: Key?
    private var pendingRequest: (key: Key, directory: URL)?

    init(
        readPill: @escaping @Sendable (URL) -> WorkbenchStoragePill = {
            WorkbenchStoragePill.read(from: $0)
        }
    ) {
        self.readPill = readPill
    }

    func activate() {
        isActive = true
    }

    /// 离页/卸载：撤销发布资格；在飞结果与待查请求全部作废。
    func invalidate() {
        isActive = false
        inFlightKey = nil
        pendingRequest = nil
    }

    /// 挂载/卸载通知：推进挂载代次后刷新（同数量换盘也必须重读）。
    func noteMountChange(directory: URL) {
        mountGeneration &+= 1
        refresh(directory: directory)
    }

    func refresh(directory: URL) {
        guard isActive else { return }
        let key = Key(
            directoryPath: directory.standardizedFileURL.path,
            mountGeneration: mountGeneration)
        if let inFlightKey {
            if inFlightKey != key, pendingRequest?.key != key {
                pendingRequest = (key, directory)
            }
            return
        }
        if let snapshot, snapshot.key == key { return }
        start(directory: directory, key: key)
    }

    private func start(directory: URL, key: Key) {
        inFlightKey = key
        let readPill = self.readPill
        Task.detached(priority: .userInitiated) { [weak self] in
            let pill = readPill(directory)
            await self?.finish(
                key: key, directory: directory, pill: pill)
        }
    }

    private func finish(key: Key, directory: URL, pill: WorkbenchStoragePill) {
        guard inFlightKey == key else { return }
        inFlightKey = nil
        completedReadCount &+= 1
        let next = pendingRequest
        pendingRequest = nil
        if let next, next.key != key {
            // 本次结果已被更新请求取代：绝不发布旧卷容量。
            if isActive {
                start(directory: next.directory, key: next.key)
            }
            return
        }
        guard isActive else { return }
        snapshot = Snapshot(key: key, directory: directory, pill: pill)
        publishedCount &+= 1
    }
}

/// R11.32A（A1-4）：主界面顶部「活跃任务切换条」的单项。
struct ActiveTaskSwitchItem: Identifiable, Equatable {
    let id: String
    let portID: String
    let portLabel: String
    let percentText: String?
    let isSelected: Bool
}

/// R11.32A4（Track 3）：接口重命名确认的非阻塞实现（可注入 presenter 单测）。
///
/// 关窗/取消/无窗口（presenter 回调 `.abort`）一律返回 nil，**零改名**；
/// 只有「保存」才回传用户输入的新名称。
@MainActor
enum WorkbenchPortRenameConfirmation {
    static func present(
        currentName: String,
        presenter: NonBlockingAlertPresenting? = nil,
        completion: @escaping @MainActor (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = L10n.t("重命名接口")
        alert.addButton(withTitle: L10n.t("保存"))
        alert.addButton(withTitle: L10n.t("取消"))
        let field = NSTextField(string: currentName)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        let presenter = presenter ?? NonBlockingAlert.presenter
        presenter.present(alert) { response in
            guard response == .alertFirstButtonReturn else {
                completion(nil)
                return
            }
            completion(field.stringValue)
        }
    }
}

/// R11.32A7（Track 2）：主页快捷恢复的唯一路由判定（纯投影、零副作用）。
///
/// T2（Intel + 桥接芯片，CPID `0x8012`）目标在没有**合法本地 BridgeOS/iBridge
/// 草稿**时必须走 Configurator 联网路径（`freezeT2OnlineConfirmation` → 主页
/// 独立二次确认 → `beginT2OnlineAfterConfirmation`）；Apple Silicon 目标与已显式
/// 绑定合法本地 BridgeOS IPSW 的 T2 目标保持既有本地 IPSW 冻结确认路径，绝不
/// 误劫持。视图只消费本投影，不自行猜测平台或草稿合法性。
enum QuickRestoreRoutePolicy {
    enum Route: Equatable {
        /// T2 联网 bridgeOS（官方 cfgutil 在线/缓存）。
        case t2Online
        /// 既有本地 IPSW 冻结确认（`freezeRestoreConfirmation`）。
        case localIPSW
    }

    static func route(
        target: RestoreTarget?,
        hasValidLocalBridgeOSDraft: Bool
    ) -> Route {
        guard let target, target.chipID == 0x8012 else { return .localIPSW }
        return hasValidLocalBridgeOSDraft ? .localIPSW : .t2Online
    }

    /// 「合法本地 BridgeOS/iBridge 草稿」的唯一定义：
    /// - 目标必须是 T2；
    /// - 草稿必须属于同一 ECID、未被打上失效标记、已有冻结文件身份；
    /// - 固件不是 Apple Silicon 的 `UniversalMac_*`，且未判定为无效 / 不兼容；
    /// - 文件名必须是 iBridge（由统一平台分类器判为 T2 Intel）。
    static func hasValidLocalBridgeOSDraft(
        target: RestoreTarget?,
        draft: RestoreFirmwareDraft?
    ) -> Bool {
        guard let target,
              target.chipID == 0x8012,
              let draft,
              draft.deviceECID.caseInsensitiveCompare(target.canonicalHex)
                == .orderedSame,
              draft.invalidation == nil,
              draft.fileIdentity != nil,
              draft.validity != .invalid,
              draft.compatibility.status != .incompatible else {
            return false
        }
        let fileName = draft.ipswURL.lastPathComponent
        guard !T2LocalFirmwarePolicy.isUniversalMacFile(fileName) else {
            return false
        }
        return FirmwarePlatformClassifier.platformFromFileName(fileName)
            == .t2IntelMac
    }

    /// 「主选本地 BridgeOS IPSW」的合法性（合同 §三.3「或主选本地 BridgeOS IPSW」）。
    ///
    /// 只有「该 T2 目标正是主任务选中目标」时 `freezeRestoreConfirmation` 才会
    /// 读取全局主选固件；要求主选固件已冻结文件身份、且文件名是 iBridge（绝不放
    /// 行 Apple Silicon 的 `UniversalMac_*`），避免拿别的机器的固件误走本地路径。
    static func hasValidMainSelectedBridgeOSIPSW(
        target: RestoreTarget?,
        isMainSelectedTarget: Bool,
        firmwareURL: URL?,
        fileIdentity: IPSWFileIdentity?
    ) -> Bool {
        guard let target,
              target.chipID == 0x8012,
              isMainSelectedTarget,
              let firmwareURL,
              fileIdentity != nil else {
            return false
        }
        let fileName = firmwareURL.lastPathComponent
        guard !T2LocalFirmwarePolicy.isUniversalMacFile(fileName) else {
            return false
        }
        return FirmwarePlatformClassifier.platformFromFileName(fileName)
            == .t2IntelMac
    }
}

struct MinimalWorkbenchView: View {
    @EnvironmentObject private var language: LanguageStore
    @EnvironmentObject private var calibration: CalibrationStore
    @EnvironmentObject private var device: DeviceControlModel
    @EnvironmentObject private var capture: CaptureModel
    @EnvironmentObject private var restore: RestoreWorkspaceModel
    @EnvironmentObject private var previewSettings: LogPreviewSettings
    @EnvironmentObject private var helperEnvironment: HelperEnvironmentModel
    @EnvironmentObject private var appearance: WorkbenchAppearancePreferences

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    /// R11.32A2（Fix 6 / A1-6）：主工作台正文/侧栏字号必须响应设置档位。
    @Environment(\.workbenchFontScale) private var workbenchFontScale

    @ObservedObject var panorama: PanoramaViewModel
    @ObservedObject var observation: PortDeviceWorkspaceModel
    @ObservedObject var configuratorReset: ConfiguratorResetModel
    @Binding var workspaceTab: PrimaryWorkspaceTab
    @Binding var showSettings: Bool
    @Binding var settingsTab: SettingsTab

    @State private var showConfiguratorStorage = false
    /// R11.32A（A1-6）：顶栏存储卷胶囊（内置/外置 + 卷名 + 可用空间）。
    /// `freeSpaceBytes` 保留为同一卷的容量事实（低空间告警与既有测试契约）。
    @State private var storagePill: WorkbenchStoragePill?
    @State private var freeSpaceBytes: Int64?
    /// R11.32A4（Track 3 / GPT #11）：容量读取全部在后台；主线程只收发布快照。
    @StateObject private var freeSpaceRefresher = WorkbenchFreeSpaceRefresher()
    @State private var usbHotplugMonitor = USBHotplugMonitor()
    @StateObject private var navigation = WorkbenchNavigationState()
    @State private var autoNavigationPaused = false
    @State private var autoNavigation = DFUAutoNavigationCoordinator()
    /// R11.32A6（Track 2）：非 Apple 外设 / DP 软确认的视图层一次性防连点门。
    @StateObject private var commandGate = PortCommandSoftConfirmGate()
    @State private var contextCue: DFUAutomaticCue?
    @State private var restoreNavigationPortID: String?
    @State private var toastText: String?
    @State private var toastToken = UUID()
    // R11.28: one-click, password-free Apple device-discovery refresh.
    @State private var environmentResetInFlight = false
    @State private var showPortOverview = false
    /// R11.30（P0-3）：主页快捷卡的共享确认层（确认弹窗 / DeepRestoreSheet）
    /// 与未知刷机锁定横幅都提升到本父层，视图树里始终存在。
    @State private var quickRestoreOperation: RestoreOperation = .restore
    @State private var quickRestoreTargetID: String?
    @State private var showQuickRestoreConfirmation = false
    /// R11.32A8（Track 2）：确认被真正撤销时的可操作提示原因（父层唯一真源）。
    /// `nil` = 无提示；写入后由快捷卡渲染横幅，绝不只靠 3 秒 toast 消失。
    @State private var quickRestoreRevocationNotice: QuickRestoreRevocationReason?
    /// R11.32A7（Track 2）：T2 联网恢复的主页独立二次确认弹窗（与本地 IPSW
    /// 确认层分离，两条路径的冻结令牌绝不互相劫持）。
    @State private var showQuickT2OnlineConfirmation = false
    @State private var quickT2Operation: RestoreOperation = .revive
    @State private var showQuickDeepRestore = false
    @State private var showSharedUnknownAckConfirmation = false
    @State private var sharedLifecycleStarted = false
    /// R11.31.20（C2-UI/D1）：Apple 签名连通指示（夹具模式自动跳过，绝不联网）。
    /// 只在 `.task` 里异步探测；body 不做网络/磁盘阻塞。
    @StateObject private var appleSigningReachability =
        AppleSigningReachability()
    @State private var didRequestSigningReachability = false

    /// 当前活跃存储卷：优先取本机固件库所在卷，其次系统主目录卷。
    /// R11.32A4（Track 3 / GPT #11）：真实读卷在后台；刷新键为「目录路径 +
    /// 挂载代次」，主线程只更新成对发布的容量/路径快照。
    private var freeSpaceQueryDirectory: URL {
        restore.firmwareLibraryEntries.first?.url
            .deletingLastPathComponent()
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    private func refreshFreeSpace() {
        freeSpaceRefresher.refresh(directory: freeSpaceQueryDirectory)
    }

    private func workbenchFont(
        _ base: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> Font {
        .system(
            size: workbenchFontScale.fontSize(base),
            weight: weight,
            design: design)
    }

    private var palette: WorkbenchPalette {
        appearance.visualStyle.palette(for: colorScheme)
    }

    /// UI-1：`.precision` 使用锁定的 V2 提议 Token；其余外观样式映射其 palette。
    private var visual: MRAVisualTokens {
        MRAVisualTokens.resolve(
            style: appearance.visualStyle,
            scheme: colorScheme,
            palette: palette)
    }

    private var reduceMotion: Bool {
        systemReduceMotion
            || appearance.motionStrength < 0.05
            || ProcessInfo.processInfo.environment[
                "MRA_UI_FORCE_REDUCE_MOTION"]
                == "1"
    }

    private var reduceTransparency: Bool {
        systemReduceTransparency
            || ProcessInfo.processInfo.environment[
                "MRA_UI_FORCE_REDUCE_TRANSPARENCY"]
                == "1"
    }

    private var increaseContrast: Bool {
        contrast == .increased
            || ProcessInfo.processInfo.environment[
                "MRA_UI_FORCE_INCREASE_CONTRAST"]
                == "1"
    }

    private var tokens: WorkbenchMotionTokens {
        .make(
            motionStrength: appearance.motionStrength,
            floatingDepth: appearance.floatingDepth,
            reduceMotion: reduceMotion
        )
    }

    private var sceneIsActive: Bool {
        controlActiveState == .key
    }

    var body: some View {
        ZStack {
            backdrop

            VStack(spacing: 0) {
                topBar

                Rectangle()
                    .fill(
                        increaseContrast
                            ? visual.hairlineStrong
                            : visual.hairline
                    )
                    .frame(height: visual.dividerThickness)

                GeometryReader { proxy in
                    let compact = proxy.size.width < 1_020
                    HStack(spacing: 0) {
                        MinimalControlSidebar(
                            panorama: panorama,
                            compact: compact,
                            palette: palette,
                            visual: visual,
                            tokens: tokens,
                            reduceTransparency: reduceTransparency,
                            increaseContrast: increaseContrast,
                            reduceMotion: reduceMotion,
                            parallaxEnabled: appearance.parallaxEnabled,
                            advanced3DEnabled: appearance.advanced3DEnabled,
                            glassStrength: appearance.glassStrength,
                            edgeGlowStrength: appearance.edgeGlowStrength,
                            performDFU: armAndPerformDFU,
                            performReboot: {
                                guardedDeviceCommand(armAutoNavigation: false) {
                                    device.performReboot()
                                }
                            },
                            performRecovery: {
                                guardedDeviceCommand(armAutoNavigation: false) {
                                    device.performRecoveryMode()
                                }
                            },
                            controlTargetSuffix: controlTargetSuffix,
                            activeRestoreNote: activeRestoreNote,
                            onSelectPort: { port in
                                device.selectPort(port)
                                // 点击左侧端口 = 跟随左侧：清掉显式查看绑定，
                                // 否则旧 viewedPortKey 会在后续切换时压住新选中端口。
                                navigation.clearTaskView()
                                observation.followLeftControl()
                                navigation.viewPort(nil)
                            },
                            // R11.32A6（Track 2）：Hub 下游只读子行——只更新查看选中，
                            // 绝不调用会写校准的 device.selectPort。
                            onViewHubDownstream: { port, item in
                                navigation.viewPort(port.id)
                                if let targetID = item.restoreTargetID {
                                    restore.selectTarget(id: targetID)
                                }
                                autoNavigationPaused = true
                                contextCue = nil
                            },
                            openHelperSettings: {
                                settingsTab = .helper
                                showSettings = true
                            },
                            openCalibrationSettings: {
                                settingsTab = .port
                                showSettings = true
                            },
                            // R11.31.20（D1）：就绪卡跳转与签名连通指示。
                            appleSigningState: WorkbenchAppleSigningState(
                                appleSigningReachability.state),
                            // R11.32A3（P1-5）：tooltip 直接使用连通指示的唯一
                            // helpText，不再由展示层另写一份。
                            appleSigningHelpText:
                                appleSigningReachability.helpText,
                            refreshAppleSigning: {
                                // R11.32A2 补充（修补 3）：点按就绪卡立即重测。
                                Task { await appleSigningReachability.refresh() }
                            },
                            openFirmwareSettings: {
                                settingsTab = .firmware
                                showSettings = true
                            },
                            openGoldenBaselineSettings: {
                                settingsTab = .storage
                                showSettings = true
                            },
                            openTimingSettings: {
                                // 「DFU 时序策略」位于「外观与动效」页；先登记一次性
                                // 滚动定位请求，再切页并打开设置，让 chip 真正落到该分组。
                                settingsTab = .appearance
                                appearance.requestDFUTimingSectionScroll()
                                showSettings = true
                            },
                            timingMenuDisabled:
                                restore.isRestoreTaskActive
                                || device.actionInFlight,
                            restoreWriteProgressText: { sidebarRestoreWriteProgress },
                            restoreSuccessFeedback: sidebarRestoreSuccessFeedback,
                            // R11.32A（A1-4）：左栏每口直出各自微状态，绝不串台。
                            portRunStatus: { port in
                                // R11.32A3（P1-5）：与英雄卡徽章 / 身份「模式」
                                // 共用同一观察三态投影，失败时绝不显示「DFU · 就绪」。
                                PortRailMicroStatus.label(
                                    portKey: port.id,
                                    target: restore.availableTargets.first {
                                        $0.portKey == port.id
                                    },
                                    observation: device
                                        .observationPresentation(for: port),
                                    primary: restore.currentTask,
                                    secondary: restore.secondaryTask)
                            },
                            onPrepareCalibration: { target in
                                calibration.stageUnassignedDFUTarget(target)
                                settingsTab = .port
                                showSettings = true
                            },
                            onOpenRestore: {
                                workspaceTab = .restore
                            }
                        )
                        .frame(width: compact
                            ? visual.sidebarWidthCompact
                            : visual.sidebarWidthRegular)

                        Rectangle()
                            .fill(
                                increaseContrast
                                    ? visual.hairlineStrong
                                    : visual.hairline
                            )
                            .frame(width: visual.dividerThickness)

                        workspaces(
                            compact: compact,
                            palette: palette,
                            visual: visual,
                            tokens: tokens,
                            reduceTransparency: reduceTransparency,
                            increaseContrast: increaseContrast,
                            reduceMotion: reduceMotion
                        )
                    }
                }
            }

            if let toastText {
                VStack {
                    Spacer()
                    WorkbenchToast(
                        text: toastText,
                        palette: palette,
                        visual: visual,
                        reduceTransparency: reduceTransparency,
                        increaseContrast: increaseContrast
                    )
                }
                .padding(.bottom, 18)
                .allowsHitTesting(false)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .preferredColorScheme(appearance.colorScheme)
        .onReceive(freeSpaceRefresher.$snapshot) { snapshot in
            // 容量与查询目录成对回写；失败/未知时 pill 自身为「未知」。
            storagePill = snapshot?.pill
            freeSpaceBytes = snapshot?.pill.availableBytes
        }
        .task {
            freeSpaceRefresher.activate()
            refreshFreeSpace()
        }
        .onChange(of: restore.firmwareLibraryEntries.count) { _, _ in
            refreshFreeSpace()
        }
        .onChange(of: freeSpaceQueryDirectory.path) { _, _ in
            refreshFreeSpace()
        }
        .sheet(isPresented: $showConfiguratorStorage) {
            ConfiguratorStorageReadOnlyView(model: configuratorReset)
                .environmentObject(language)
                .environment(\.locale, language.locale)
                .frame(minWidth: 780, minHeight: 600)
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: .mraDFUConfirmationProjected
            ).compactMap { $0.object as? DFUConfirmationProjection }
        ) { event in
            handleDFUConfirmation(event)
        }
        .onAppear {
            usbHotplugMonitor.start {
                device.refreshObservedDevices()
                device.refreshPorts()
            }
        }
        // R11.26：把持久化的「DFU 时序策略」应用到设备模型。只改变下一次
        // 「进入 DFU」的等待窗口，不发送任何指令，也不改变目标端口冻结。
        .onAppear {
            device.applyDFUTimingProfile(appearance.dfuTimingProfile)
        }
        .onChange(of: appearance.dfuTimingProfile) { _, profile in
            device.applyDFUTimingProfile(profile)
        }
        .onDisappear {
            // R11.32A4（Track 3 / GPT #11）：离页撤销发布资格，迟到结果直接丢弃。
            freeSpaceRefresher.invalidate()
            usbHotplugMonitor.stop()
        }
        .onReceive(device.$observedDevices) { devices in
            // R10: keep the temporary DFU cue in sync with unplug/exit-DFU.
            if !devices.contains(where: { $0.mode == .dfu }) {
                contextCue = nil
            }
        }
        .onAppear {
            // R11.1: screenshot-only fixture navigation; never active in production.
            guard UIFixture.isActive else { return }
            switch ProcessInfo.processInfo.environment["MRA_UI_FIXTURE_SCREEN"] {
            case "logs":
                // R11.32A6 取证：直接落到「日志与诊断」页（Track 3 三分栏）。
                workspaceTab = .logs
            case "cache": showConfiguratorStorage = true
            case "deep":
                workspaceTab = .restore
                restore.restoreMode = .deepDiagnosis
            case "dfu-exp-menu", "dfu-exp-arm2", "dfu-exp-details":
                // R11.24：只在本进程内打开实验通道（不写 UserDefaults）；
                // 菜单 / Arm 2 确认框 / 详情弹层由左栏按同一环境变量自动呈现。
                appearance.enableDFUExperimentForUIFixture()
            case "appearance":
                // R11.24 取证：打开「设置 → 外观与动效」，用于拍摄默认关闭的实验开关。
                settingsTab = .appearance
                showSettings = true
            case "appearance-dfu-timing":
                // R11.26 取证：打开同一设置页并定位到「DFU 时序策略」选择器。
                // R11.29：这里走与「当前时序」chip 完全相同的生产用滚动请求，
                // 截图证据因此覆盖真实的 request → consume → scrollTo 链路。
                settingsTab = .appearance
                appearance.requestDFUTimingSectionScroll()
                showSettings = true
            case "golden-baseline", "golden-baseline-diff":
                // R11.31 取证：在隔离的 AppSupport 下安装夹具基准（走真实脱敏门禁），
                // 需要时注入同型号差异摘要；不接真机、不写用户目录。
                workspaceTab = .device
                let observedModels = device.orderedDisplayPorts
                    .compactMap {
                        device.observedDevice(for: $0)?.modelIdentifier
                    }
                let fixtureModels = Array(Set(
                    observedModels + ["Mac14,2", "Mac16,8"]))
                    .sorted().prefix(3)
                // 截图夹具：优先真实观察机型；观察尚未注入时固定用 model-candidate
                // 的 Mac16,8，保证徽章与差异卡的机型一致。
                let fixtureModel = observedModels.first ?? "Mac16,8"
                for model in fixtureModels {
                    try? GoldenBaselineStore.shared.installFixtureBaseline(
                        modelIdentifier: model)
                }
                if ProcessInfo.processInfo.environment[
                    "MRA_UI_FIXTURE_SCREEN"] == "golden-baseline-diff" {
                    GoldenBaselineStore.shared.installFixtureDiff(
                        BaselineDiffSummary(
                            modelIdentifier: fixtureModel,
                            tier: .standard,
                            lastPassedMilestone: "已收到 Apple TSS 签名响应",
                            interruptionMilestone: "正在写入系统镜像（ASR 42%）",
                            expectedNextStep: "正在封印系统卷",
                            actualDurationSeconds: 188,
                            expectedDurationSeconds: 264,
                            failureText: "ASR restore failed: input/output error"))
                }
            case "firmware-panel-clean":
                // R11.31.2 取证：无 DFU 设备的固件管理面板，仅展示在线固件并给出
                // 重扫完成反馈；数据为进程内夹具，不写持久化索引。
                workspaceTab = .restore
                restore.installFirmwarePanelUIFixture()
                // 启动加载/发现是异步的；在取证窗口内持续按当前真实可见条目数
                // 重算完成反馈，保证截图数字与列表一致（仅进程内，不写索引）。
                Task { @MainActor in
                    for _ in 0..<12 {
                        try? await Task.sleep(nanoseconds: 600_000_000)
                        restore.installFirmwarePanelUIFixture()
                    }
                }
            case "storage-baselines":
                // R11.31 取证：设置 → 日志存储与清理 → 各型号正常刷机基准包。
                try? GoldenBaselineStore.shared.installFixtureBaseline(
                    modelIdentifier: "Mac14,2")
                settingsTab = .storage
                showSettings = true
            case "restore-success":
                // R11.30 取证：任务成功后自动回准备 + 绿色结果横幅。
                workspaceTab = .restore
            case "quick-success":
                // R11.31.1 取证：主页快捷卡成功横幅 + 左栏绿色成功接管行。
                // 只在进程内合成成功终态（不写历史/UserDefaults），并注入
                // 一段刷机前的陈旧橙色 DFU 观察警告，验证 A3 压制效果。
                // 建议配 MRA_UI_FIXTURE=model-candidate（有 Mac16,8 设备）。
                workspaceTab = .device
                R1131_1UIFixtures.shared.installQuickSuccess()
                device.feedback = ControlFeedback(
                    title: "观察到 DFU · 结果未确认",
                    detail: "刷机前残留的 DFU 观察警告；恢复成功后应被绿色结果行压掉。",
                    tone: .warning)
                // 夹具 prepare 可能在子视图 onAppear 之后才选择端口/刷新反馈，
                // 延时再确认一次同一段陈旧警告（只在本进程内）。
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard UIFixture.isActive,
                          ProcessInfo.processInfo.environment[
                            "MRA_UI_FIXTURE_SCREEN"] == "quick-success"
                    else { return }
                    device.feedback = ControlFeedback(
                        title: "观察到 DFU · 结果未确认",
                        detail: "刷机前残留的 DFU 观察警告；恢复成功后应被绿色结果行压掉。",
                        tone: .warning)
                }
            case "cleanup-occupancy":
                // R11.30 取证：Configurator 相关进程占用时清理页的安全出口。
                showConfiguratorStorage = true
            case "unassigned-dfu":
                // R11.25 取证：端口页未归属 DFU 绑定区。只在本进程内注入一台
                // USB location 与夹具校准不匹配的 DFU 设备；不写校准文件、
                // 不发送任何设备指令。缩放由 MRA_UI_PORT_DEVICE_ZOOM 控制。
                workspaceTab = .device
                device.applyObservationResult(
                    .success([ObservedDevice(
                        id: "ecid:0000000000000001",
                        ecid: "0000000000000001",
                        mode: .dfu,
                        locationID: "03100000",
                        product: "Apple Mobile Device (DFU Mode)",
                        serial: "ECID:0000000000000001")]),
                    now: Date())
                // 夹具模型不跑实时轮询；补一次只读端口刷新，避免截图时
                // hostPortReadState 超过 8s 被标记过期而改写未归属原因。
                device.refreshPorts()
            default: break
            }
        }
        .animation(
            reduceMotion ? .easeOut(duration: 0.12) : tokens.workspaceAnimation,
            value: workspaceTab
        )
        .animation(
            reduceMotion ? .easeOut(duration: 0.10) : .easeOut(duration: 0.16),
            value: toastText
        )
        .animation(
            reduceMotion ? .easeOut(duration: 0.10) : .easeOut(duration: 0.16),
            value: contextCue
        )
        // R11.30（P0-2/P0-3）：恢复历史、固件实时追踪与目标刷新提升到共享父层，
        // 停留在「端口与设备」主页时也不会缺失这些视图生命周期接线。
        .task {
            guard !sharedLifecycleStarted else { return }
            sharedLifecycleStarted = true
            await restore.loadRestoreHistory()
            await restore.loadFirmwareLibrary()
            restore.startFirmwareRealtimeTracking()
            restore.refreshTargets()
        }
        .task {
            // R11.31.20（C2-UI）：签名连通指示只在需要时探测一次（60s TTL）。
            guard !didRequestSigningReachability else { return }
            didRequestSigningReachability = true
            await appleSigningReachability.refreshIfNeeded()
        }
        // R11.31.20（P2-3）：appear / 回到前台时兜底重读 UNKNOWN 事务锁存，
        // 覆盖第二 lease 实例或其他进程写事务的跨进程事实。
        .onAppear { restore.resyncUnknownTransactionLatch() }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            restore.resyncUnknownTransactionLatch()
        }
        .onChange(of: restore.isRestoreTaskActive) { _, _ in
            restore.syncFirmwareRealtimeTrackingForTaskState()
            if !restore.isRestoreTaskActive {
                restore.resumeDeferredFirmwareDiscoveryIfNeeded()
            }
        }
        // R11.30（P0-2）：未知刷机锁定横幅在共享父层展示（恢复页自带同一横幅，
        // 因此这里只在非恢复页补充，绝不同屏双弹）。
        .safeAreaInset(edge: .top, spacing: 0) {
            if restore.unknownRestoreTransactionLocked,
               workspaceTab != .restore {
                sharedUnknownRestoreBanner
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(
            for: NSWorkspace.didUnmountNotification)) { _ in
            // R11.32A2（Fix 6 / A1-6）：拔盘后自动刷新顶栏存储胶囊。
            // R11.32A4（Track 3 / GPT #11）：推进挂载代次，修复同数量换盘。
            freeSpaceRefresher.noteMountChange(
                directory: freeSpaceQueryDirectory)
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(
            for: NSWorkspace.didMountNotification)) { _ in
            freeSpaceRefresher.noteMountChange(
                directory: freeSpaceQueryDirectory)
        }
        .confirmationDialog(
            L10n.t("已人工核实设备状态？"),
            isPresented: $showSharedUnknownAckConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.t("已人工核实设备状态，解除锁定"), role: .destructive) {
                _ = restore.acknowledgeUnknownRestoreTransaction()
            }
            Button(L10n.t("取消"), role: .cancel) {}
        } message: {
            Text(L10n.t("解除后会重新允许 Restore/Revive/T2。请先确认设备已脱离 DFU/恢复模式、没有其他刷机进程或助手仍在运行。"))
        }
        // R11.30（P0-4）：主页快捷卡的标准恢复/唤醒二次确认。
        .confirmationDialog(
            quickRestoreConfirmationTitle,
            isPresented: $showQuickRestoreConfirmation,
            titleVisibility: .visible
        ) {
            Button(quickRestoreConfirmationButton) {
                runQuickRestoreAfterConfirmation()
            }
            Button(L10n.t("取消"), role: .cancel) {
                // 先清呈现态，避免 onChange 把「用户取消」误报成「目标变化」。
                showQuickRestoreConfirmation = false
                restore.invalidateRestoreConfirmation()
                quickRestoreTargetID = nil
            }
        } message: {
            Text(quickRestoreConfirmationMessage)
        }
        // R11.32A3（P1-1 UI）：冻结目标消失 / 确认内容失效时立即撤销确认弹窗，
        // 绝不让弹窗停留在旧目标或全局兜底目标上。
        .onChange(of: quickRestoreFrozenContent == nil) { _, isInvalid in
            guard isInvalid, showQuickRestoreConfirmation else { return }
            showQuickRestoreConfirmation = false
            quickRestoreTargetID = nil
            restore.invalidateRestoreConfirmation()
            // R11.32A8（Track 2）：真正撤销时写入可操作原因提示（不再只靠 toast）。
            noteQuickRestoreRevocation()
            showToast(L10n.t(QuickRestoreConfirmationPresentation.revokedText))
        }
        // R11.32A7（Track 2）：主页独立的 T2 联网二次确认弹窗。
        // 文案与自动重启预告严格对齐 `FirmwareRestoreWorkspaceView` 同一确认层；
        // 确认后只调用 `beginT2OnlineAfterConfirmation()`，取消即解冻令牌。
        .confirmationDialog(
            quickT2OnlineConfirmationTitle,
            isPresented: $showQuickT2OnlineConfirmation,
            titleVisibility: .visible
        ) {
            if quickT2Operation == .revive {
                Text(L10n.t("修复固件 (Revive) 由官方 cfgutil 在线获取签名固件（保留资料），无需本地 IPSW。"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if restore.autoRebootPreferenceEnabled {
                Text(L10n.t("本次完成后将自动发送重启请求"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(quickT2Operation == .revive
                ? L10n.t("联网唤醒 Revive（保留数据）")
                : L10n.t("联网恢复 Restore（抹除整机）"),
                   role: quickT2Operation == .revive ? nil : .destructive) {
                runQuickT2OnlineAfterConfirmation()
            }
            Button(L10n.t("取消"), role: .cancel) {
                cancelQuickT2OnlineConfirmation()
            }
        } message: {
            Text(quickT2Operation == .revive
                ? L10n.t("联网唤醒会尝试保留用户数据，但仍可能因服务器或 BridgeOS 状态失败；本机不执行真机操作。")
                : L10n.t("联网恢复会抹除目标 Mac 内部 SSD 全部数据并销毁加密密钥，完成后需要联网重装 macOS。此操作不可撤销。"))
        }
        // R11.32A7（Track 2）：冻结目标失效（消失 / ECID / 连接代次变化）时
        // 立即撤销弹窗并解冻，绝不让旧目标继续可确认。
        .onChange(of: quickT2OnlineConfirmationIsValid) { _, isValid in
            guard !isValid, showQuickT2OnlineConfirmation else { return }
            showQuickT2OnlineConfirmation = false
            restore.clearT2OnlineConfirmation()
            showToast(L10n.t(QuickRestoreConfirmationPresentation.revokedText))
        }
        .sheet(isPresented: $showQuickDeepRestore) {
            DeepRestoreSheet(
                model: restore.ensureDeepSessionModel(device: device),
                device: device,
                restore: restore,
                onOpenPortCalibration: {
                    showQuickDeepRestore = false
                    settingsTab = .port
                    showSettings = true
                })
        }
    }

    // MARK: - R11.30 共享确认层

    /// R11.32A3（P1-1 UI）：确认弹窗唯一数据源 = Track 1 按**本次冻结目标 +
    /// 对应固件草稿**生成的内容；绝不读取全局 `selectedTarget` / `firmwareURL`。
    private var quickRestoreFrozenContent: RestoreStartConfirmationContent? {
        guard let id = quickRestoreTargetID else { return nil }
        return restore.frozenStartConfirmationContent(targetID: id)
    }

    private var quickRestoreConfirmationTitle: String {
        QuickRestoreConfirmationPresentation.title(
            for: quickRestoreFrozenContent,
            fallbackOperation: quickRestoreOperation)
    }

    private var quickRestoreConfirmationButton: String {
        QuickRestoreConfirmationPresentation.confirmButtonTitle(
            for: quickRestoreFrozenContent,
            fallbackOperation: quickRestoreOperation)
    }

    private var quickRestoreConfirmationMessage: String {
        let content = quickRestoreFrozenContent
        var message = QuickRestoreConfirmationPresentation.message(for: content)
        // R11.31.20（B2-UI）→ R11.32A3：自动重启预告仍由偏好开关直接派生。
        // 核心已在冻结内容里给出 autoRebootNotice；这里只做「偏好开启但内容
        // 未提供」时的诚实兜底，绝不硬编码常显。
        if restore.autoRebootPreferenceEnabled,
           content?.autoRebootNotice == nil {
            message += "\n\n" + L10n.t("本次完成后将自动发送重启请求")
        }
        return message
    }

    /// R11.32A8（Track 2）：近 1 分钟连接变化次数（与主页实时状态卡 /
    /// 排查指引同一口径），只用于撤销原因分类与英雄卡闪断徽章。
    private var recentConnectionCount: Int {
        device.connectionEvents.filter {
            Date().timeIntervalSince($0.timestamp) <= 60
        }.count
    }

    /// R11.32A8（Track 2）：确认**真正**被撤销时分类原因并写入父层提示。
    /// `>= 2 次/分` 判为高频闪断重连，否则判为目标变化/断开。
    private func noteQuickRestoreRevocation() {
        let changes = recentConnectionCount
        quickRestoreRevocationNotice = changes >= 2
            ? .flappingReconnect(recentChangesPerMinute: changes)
            : .targetChangedOrDisconnected
    }

    /// 主页快捷卡请求标准恢复 / 唤醒：先冻结确认令牌，再弹出共享确认层。
    /// R11.32A（A1-4）：按**本口目标 ID** 发起恢复/唤醒。
    ///
    /// - 主任务空闲：走主任务路径（先选中目标再冻结确认）；
    /// - 主任务已在另一个端口：允许在空闲 DFU 口直接发起第二台并行恢复
    ///   （`RestoreWorkspaceModel` 的双任务核心 + 既有冻结确认令牌）；
    /// - 同口已有任务 / 第二任务已占用：拒绝并给出原因，绝不跨口串任务。
    private func requestQuickRestore(
        _ operation: RestoreOperation,
        targetID: String?
    ) {
        guard !device.actionInFlight else {
            showToast(L10n.t("设备指令执行中，暂不能开始新的恢复。"))
            return
        }
        guard !restore.unknownRestoreTransactionLocked else {
            showToast(L10n.t("上次刷机状态未知，已禁止新刷机；请先人工核实设备状态。"))
            return
        }
        guard let targetID,
              let target = restore.availableTargets.first(where: {
                  $0.id == targetID
              }) else {
            showToast(L10n.t("未选择可恢复目标；请先连接目标机并在左侧选中端口。"))
            return
        }
        // R11.32A7（Track 2）：T2 目标在无合法本地 BridgeOS/iBridge 草稿（且无
        // 合法主选本地 BridgeOS IPSW）时必须先走 Configurator 联网确认；已显式
        // 绑定合法本地 BridgeOS IPSW 仍走下方既有本地冻结确认路径，绝不误劫持。
        let hasValidLocalBridgeOS =
            QuickRestoreRoutePolicy.hasValidLocalBridgeOSDraft(
                target: target,
                draft: restore.firmwareDraft(for: target))
            || QuickRestoreRoutePolicy.hasValidMainSelectedBridgeOSIPSW(
                target: target,
                isMainSelectedTarget: restore.selectedTarget?.id == target.id,
                firmwareURL: restore.firmwareURL,
                fileIdentity: restore.firmwareFileIdentity)
        switch QuickRestoreRoutePolicy.route(
            target: target,
            hasValidLocalBridgeOSDraft: hasValidLocalBridgeOS) {
        case .t2Online:
            requestQuickT2OnlineRestore(operation, target: target)
            return
        case .localIPSW:
            break
        }
        let primaryActive = restore.isRestoreTaskActive
        if primaryActive {
            guard restore.canStartSecondaryRestore else {
                showToast(L10n.t("当前有任务在运行，暂不能开始新的恢复。"))
                return
            }
            // 第二台必须落在与主任务不同的物理端口；同口绝不重复发起。
            if restore.currentTask?.target.portKey == target.portKey {
                showToast(L10n.t("该端口已在恢复中，不能重复发起。"))
                return
            }
        } else {
            if restore.selectedTarget?.id != target.id {
                restore.selectTarget(id: target.id)
            }
            guard restore.selectedTarget?.id == target.id else {
                showToast(restore.errorMessage.isEmpty
                    ? L10n.t("无法选中该目标；请刷新观察后重试。")
                    : restore.errorMessage)
                return
            }
        }
        guard restore.freezeRestoreConfirmation(
            targetID: target.id, operation: operation) else {
            showToast(restore.errorMessage.isEmpty
                ? L10n.t("确认已失效，请重新选择后再试。")
                : restore.errorMessage)
            return
        }
        quickRestoreOperation = operation
        quickRestoreTargetID = target.id
        showQuickRestoreConfirmation = true
        // R11.32A8（Track 2）：成功拉起下一次确认弹窗即清空撤销提示条。
        quickRestoreRevocationNotice = nil
    }

    /// R11.32A7（Track 2）：T2 联网恢复的唯一入口。
    ///
    /// 主任务运行中（或协调器已忙）直接 toast 拒绝并行——T2 联网恢复不支持
    /// 第二台并行；否则选中目标并冻结 T2 联网确认令牌，成功后由主页独立的
    /// 二次确认弹窗驱动 `beginT2OnlineAfterConfirmation()`。失败原因全部来自
    /// 模型（`errorMessage` / `t2OnlineDisabledReason`），绝不硬编码成功。
    private func requestQuickT2OnlineRestore(
        _ operation: RestoreOperation,
        target: RestoreTarget
    ) {
        if restore.isRestoreTaskActive
            || ActiveOperationCoordinator.shared.isBusy {
            let reason = restore.t2OnlineDisabledReason
            showToast(reason.isEmpty
                ? L10n.t("当前有任务在运行，T2 联网恢复暂不支持并行")
                : reason)
            return
        }
        if restore.selectedTarget?.id != target.id {
            restore.selectTarget(id: target.id)
        }
        guard restore.selectedTarget?.id == target.id else {
            showToast(restore.errorMessage.isEmpty
                ? L10n.t("无法选中该目标；请刷新观察后重试。")
                : restore.errorMessage)
            return
        }
        guard restore.freezeT2OnlineConfirmation(
            targetID: target.id, operation: operation) else {
            showToast(restore.errorMessage.isEmpty
                ? L10n.t("T2 联网恢复暂不可用；请稍后重试。")
                : restore.errorMessage)
            return
        }
        quickT2Operation = operation
        showQuickT2OnlineConfirmation = true
        // R11.32A8（Track 2）：成功拉起 T2 联网确认同样清空撤销提示条。
        quickRestoreRevocationNotice = nil
    }

    /// R11.32A7（Track 2）：T2 联网确认令牌是否仍指向可启动的同一目标。
    ///
    /// 与 `beginT2OnlineAfterConfirmation()` 的启动前复核同口径：目标仍在、
    /// ECID 与连接代次未变化、仍是 T2。任一失效即撤销弹窗并解冻。
    private var quickT2OnlineConfirmationIsValid: Bool {
        guard let confirmation = restore.t2OnlineConfirmation else {
            return false
        }
        guard let target = restore.availableTargets.first(where: {
            $0.id == confirmation.targetID
        }) else { return false }
        return target.canonicalHex == confirmation.canonicalECID
            && target.connectionGeneration == confirmation.connectionGeneration
            && target.chipID == 0x8012
    }

    private var quickT2OnlineConfirmationTitle: String {
        quickT2Operation == .revive
            ? L10n.t("确认联网唤醒 Revive？")
            : L10n.t("确认联网恢复 Restore？")
    }

    private func runQuickT2OnlineAfterConfirmation() {
        showQuickT2OnlineConfirmation = false
        Task { @MainActor in
            let started = await restore.beginT2OnlineAfterConfirmation()
            if !started, !restore.errorMessage.isEmpty {
                showToast(restore.errorMessage)
            }
        }
    }

    private func cancelQuickT2OnlineConfirmation() {
        showQuickT2OnlineConfirmation = false
        restore.clearT2OnlineConfirmation()
    }

    private func runQuickRestoreAfterConfirmation() {
        guard let id = quickRestoreTargetID,
              let content = quickRestoreFrozenContent else {
            showQuickRestoreConfirmation = false
            quickRestoreTargetID = nil
            restore.invalidateRestoreConfirmation()
            // R11.32A8（Track 2）：兜底路径同样写入可操作原因提示。
            noteQuickRestoreRevocation()
            showToast(L10n.t(QuickRestoreConfirmationPresentation.revokedText))
            return
        }
        // 操作类型以冻结内容为准，绝不回落到界面暂存值。
        let operation = content.operation
        showQuickRestoreConfirmation = false
        quickRestoreTargetID = nil
        // R11.32A8（Track 2）：成功开始刷机即清空撤销提示条。
        quickRestoreRevocationNotice = nil
        Task { @MainActor in
            let started: Bool
            switch operation {
            case .revive:
                started = await restore.beginReviveAfterConfirmation(targetID: id)
            case .restore:
                started = await restore.beginRestoreOnlyAfterConfirmation(targetID: id)
            }
            if !started, !restore.errorMessage.isEmpty {
                showToast(restore.errorMessage)
            }
        }
    }

    /// R11.32A（A1-4）：深度诊断仍保持单通道，绝不在双机并行时误开第二路。
    private func requestQuickDeepDiagnosis(targetID: String?) {
        guard !restore.isRestoreTaskActive,
              !ActiveOperationCoordinator.shared.isBusy else {
            showToast(L10n.t("当前有任务在运行，暂不能开始深度诊断。"))
            return
        }
        guard !device.actionInFlight else {
            showToast(L10n.t("设备指令执行中，暂不能开始深度诊断。"))
            return
        }
        if let targetID,
           let target = restore.availableTargets.first(where: {
               $0.id == targetID
           }) {
            if restore.selectedTarget?.id != target.id {
                restore.selectTarget(id: target.id)
            }
            if target.chipID == 0x8012 {
                showToast(L10n.t("深度诊断仅限 Apple Silicon；T2 机型不可用。"))
                return
            }
        } else if restore.selectedTarget?.chipID == 0x8012 {
            showToast(L10n.t("深度诊断仅限 Apple Silicon；T2 机型不可用。"))
            return
        }
        showQuickDeepRestore = true
    }

    private var sharedUnknownRestoreBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("上次刷机状态未知，已禁止新刷机"))
                    .font(.system(size: workbenchFontScale.fontSize(11), weight: .semibold))
                Text(L10n.t("保留事务日志；仅可观察/导出证据。请人工核实设备状态后再解除。"))
                    .font(.system(size: workbenchFontScale.fontSize(9.5)))
                    .foregroundStyle(.secondary)
                // R11.31.20b（P1-1）：本会话恢复在制时按钮禁用并直接展示原因。
                if !restore.unknownRestoreAckDisabledReason.isEmpty {
                    Text(restore.unknownRestoreAckDisabledReason)
                        .font(.system(size: workbenchFontScale.fontSize(9)))
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                        .accessibilityIdentifier(
                            "r11-unknown-ack-disabled-reason")
                }
            }
            Spacer()
            Button(L10n.t("已人工核实设备状态，解除锁定")) {
                showSharedUnknownAckConfirmation = true
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!restore.canAcknowledgeUnknownRestoreTransaction)
            .accessibilityIdentifier("r11-unknown-ack-button")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.13))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.orange.opacity(0.35)).frame(height: 1)
        }
        .accessibilityIdentifier("r11-unknown-transaction-banner")
    }

    @ViewBuilder
    private var backdrop: some View {
        if appearance.visualStyle == .precision {
            // V2 基线：单一画布底色，无材质叠层、无呼吸/粒子层。
            visual.canvasPrimary.ignoresSafeArea()
        } else {
            WorkbenchBackdrop(
                palette: palette,
                style: appearance.visualStyle,
                preferences: appearance,
                reduceMotion: reduceMotion,
                reduceTransparency: reduceTransparency,
                active: sceneIsActive
            )
        }
    }

    private var topBar: some View {
        GeometryReader { proxy in
            topBarContent(width: proxy.size.width)
        }
        .frame(height: 46)
        .background(visual.canvasPrimary)
    }

    private func topBarContent(width: CGFloat) -> some View {
        // 920pt 是最窄窗口：标题收窄、头部按钮图标化、药丸使用紧凑文案；
        // 三主模块与两个头部按钮必须完整可见（见 920×680 GUI 取证）。
        // R11.24 polish：可用空间胶囊也收进头部动作区，窄窗口只保留紧凑容量
        // 文案，避免挤压三段工作区切换与端口药丸。
        let narrow = width < 1_140
        let compactPills = width < 1_000
        let pickerMaxWidth: CGFloat = width < 1_000
            ? 292
            : (narrow ? 320 : 390)
        return HStack(spacing: narrow ? 8 : 14) {
            appIdentity(compact: narrow)
                .frame(
                    minWidth: narrow ? 188 : 210,
                    idealWidth: narrow ? 188 : 255,
                    maxWidth: 300,
                    alignment: .leading
                )

            Spacer(minLength: 4)

            workspacePicker
                .frame(maxWidth: pickerMaxWidth)

            Spacer(minLength: 4)

            if !device.hiddenDFUTargets.isEmpty {
                hiddenDFUMenu
            }
            observationDegradedBadge

            // R11.29: on a 3-port host these pills duplicate the left rail
            // verbatim, so they are only rendered when there is a port the rail
            // cannot show at a glance (>3). The view, its identifiers, the
            // ≥4-port overview popover and `viewPortFromStatusPill` all stay.
            if device.orderedDisplayPorts.count > 3 {
                portStatusPills(compact: compactPills)
            }

            headerActions(compact: narrow, freeSpaceCompact: width < 1_260)
        }
        .padding(.horizontal, narrow ? 12 : 14)
        .frame(width: width, height: 46)
    }

    private func appIdentity(compact: Bool) -> some View {
        HStack(spacing: 9) {
            Image(systemName: "waveform.path.ecg.rectangle")
                .font(workbenchFont(16, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(visual.accentPrimary)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 7) {
                    Text(language.appDisplayName)
                        .font(MRAFont.title(13))
                        .foregroundStyle(visual.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                    if UIFixture.isActive {
                        Text(L10n.t("模拟环境"))
                            .font(.system(size: workbenchFontScale.fontSize(8.5), weight: .bold))
                            .foregroundStyle(visual.stateDFU)
                            .padding(.horizontal, 6)
                            .frame(height: 17)
                            .background(
                                visual.stateDFU.opacity(0.12),
                                in: Capsule()
                            )
                    }
                }
            }
        }
    }

    private func headerActions(
        compact: Bool,
        freeSpaceCompact: Bool
    ) -> some View {
        HStack(spacing: compact ? 6 : 7) {
            // R11.24 polish：同一枚可用空间胶囊（识别符不变）从全局右下角浮层
            // 移入顶栏，紧邻 Configurator 存储按钮；点击仍打开只读存储盘点。
            if let freeSpaceBytes {
                Button {
                    showConfiguratorStorage = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: storagePill?.location.symbol
                              ?? "internaldrive")
                        Text(freeSpaceText(
                            bytes: freeSpaceBytes,
                            compact: freeSpaceCompact))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .font(workbenchFont(10, weight: .semibold))
                    .foregroundStyle(
                        DiskSpaceThreshold.isLow(availableBytes: freeSpaceBytes)
                            ? Color.orange : visual.textSecondary)
                    .padding(.horizontal, freeSpaceCompact ? 7 : 9)
                    .padding(.vertical, freeSpaceCompact ? 4 : 5)
                    .background(.regularMaterial, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help((storagePill?.helpText ?? L10n.t("未知卷"))
                      + "\n" + L10n.t(
                    "只读盘点 Configurator 存储；不提供未授权清理"))
                .accessibilityLabel(Text(
                    storagePill?.accessibilityText
                        ?? freeSpaceText(bytes: freeSpaceBytes, compact: false)))
                .accessibilityIdentifier("workbench-free-space")
            }

            Button {
                showConfiguratorStorage = true
            } label: {
                Group {
                    if compact {
                        Image(systemName: "externaldrive")
                    } else {
                        Label(L10n.t("Configurator 存储"), systemImage: "externaldrive")
                    }
                }
                .font(workbenchFont(11, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(L10n.t(
                "只读盘点 Configurator 存储；不提供未授权清理"))
            .accessibilityLabel(Text(L10n.t("Configurator 存储")))

            Button {
                showSettings = true
            } label: {
                Group {
                    if compact {
                        Image(systemName: "gearshape")
                    } else {
                        Label(L10n.t("设置"), systemImage: "gearshape")
                    }
                }
                .font(workbenchFont(11, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(L10n.t("设置"))
            .accessibilityLabel(L10n.t("设置"))

            // R11.28: compact, password-free「重置刷机环境」. Sits to the right of
            // 设置 so it never competes with the primary「进入 DFU」button, and
            // collapses to an icon when the header is narrow (width < 1,140).
            Button {
                runEnvironmentReset()
            } label: {
                Group {
                    if compact {
                        // Compact headers show progress too, so a slow reset is
                        // never silent in narrow windows.
                        Image(systemName: environmentResetInFlight
                              ? "hourglass" : "arrow.clockwise")
                    } else if environmentResetInFlight {
                        Label(L10n.t("重置中…"), systemImage: "arrow.clockwise")
                    } else {
                        Label(L10n.t("重置刷机环境"), systemImage: "arrow.clockwise")
                    }
                }
                .font(workbenchFont(11, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(environmentResetInFlight || device.actionInFlight
                      || restore.currentTask != nil
                      || restore.secondaryTask != nil
                      || ActiveOperationCoordinator.shared.isBusy
                      // R11.31.20（P2-3）：改用模型层 @Published 的锁存状态，
                      // 不再在 View 的 `.disabled` 里逐帧同步读租约；通知
                      // 订阅与 appear/激活兜底重读由模型负责。
                      || restore.unknownRestoreTransactionLocked)
            .help(L10n.t(
                "免管理员密码：正常退出并重新打开 Apple Configurator，温和重启苹果设备识别代理，只清理 Configurator 缓存。"))
            .accessibilityLabel(L10n.t("重置刷机环境"))
            .accessibilityIdentifier("workbench-reset-configurator-environment")
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    /// R11.32A（A1-6）：顶栏胶囊文案 = 内置/外置 + 卷名 + 可用空间。
    ///
    /// 宽窗口保留完整「663.0 GB 可用」；中窄窗口压成「663G」，但**绝不**
    /// 退回只有裸容量的旧文案——位置与卷名始终在其前面。
    private func freeSpaceText(bytes: Int64, compact: Bool) -> String {
        let pill = storagePill
            ?? WorkbenchStoragePill.make(
                location: .unknown,
                volumeName: nil,
                availableBytes: bytes)
        let gigabytes = Double(bytes) / 1_000_000_000
        if compact {
            let capacity = gigabytes < 10
                ? String(format: "%.1fG", gigabytes)
                : String(format: "%.0fG", gigabytes)
            return "\(pill.location.label) · \(pill.displayName) · \(capacity)"
        }
        let capacity = String(format: "%.1f GB 可用", gigabytes)
        return "\(pill.location.label) · \(pill.displayName) · \(capacity)"
    }

    // MARK: - S3 / S4 / S5 顶部状态药丸

    /// A1：失败观测期间在端口页显示唯一降级徽标，避免与「未连接」同屏分裂。
    /// R11.32A3（P1-5）：统一为三态口径「观察受阻 · 待确认」，旧值只能以
    /// 「上次观测 + 时间」出现在 tooltip 中。
    @ViewBuilder
    private var observationDegradedBadge: some View {
        if device.observationIsDegraded {
            HStack(spacing: 4) {
                Image(systemName: "questionmark.circle")
                Text(L10n.t(DeviceObservationPresentation.failedText))
                    .lineLimit(1)
            }
            .font(.system(size: workbenchFontScale.fontSize(9.5), weight: .semibold))
            .foregroundStyle(visual.textSecondary)
            .padding(.horizontal, 7)
            .frame(minHeight: 22)
            .background(Color.secondary.opacity(0.10),
                        in: Capsule())
            .help(device.observationDegradedText)
            .accessibilityIdentifier("workbench-observation-degraded")
        }
    }

    private var hiddenDFUMenu: some View {
        Menu {
            ForEach(device.hiddenDFUTargets) { target in
                Button {
                    device.enableHiddenPort(target)
                } label: {
                    Text(L10n.t("启用") + " " + L10n.localizedPortName(target.portLabel))
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "eye.slash.fill")
                Text(L10n.t("隐藏端口有 DFU"))
                    .lineLimit(1)
            }
            .font(.system(size: workbenchFontScale.fontSize(9.5), weight: .semibold))
            .foregroundStyle(visual.stateDFU)
            .padding(.horizontal, 7)
            .frame(minHeight: 22)
            .background(visual.stateDFU.opacity(0.12), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel(L10n.t("隐藏端口有 DFU"))
        .accessibilityIdentifier("workbench-hidden-dfu-menu")
    }

    @ViewBuilder
    private func portStatusPills(compact: Bool) -> some View {
        let summary = EnabledPortStatusSummary(
            total: device.orderedDisplayPorts.count,
            dfu: dfuPortCount)
        if summary.isCompact {
            Button {
                showPortOverview.toggle()
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(portSummaryTone)
                        .frame(width: 5, height: 5)
                    Text("\(summary.total) " + L10n.t("口") + " · "
                         + "\(summary.dfu) DFU")
                        .font(MRAFont.mono(MRAFont.monoSmallSize))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: workbenchFontScale.fontSize(8), weight: .semibold))
                }
                .foregroundStyle(visual.textSecondary)
                .padding(.horizontal, 8)
                .frame(minHeight: 22)
                .background(visual.surfaceSubtle, in: Capsule())
                .overlay(Capsule().strokeBorder(visual.hairline, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showPortOverview, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.t("全部启用端口"))
                        .font(.system(size: workbenchFontScale.fontSize(11), weight: .semibold))
                    ForEach(device.orderedDisplayPorts) { port in
                        portStatusPill(port, compact: false)
                    }
                }
                .padding(10)
            }
            .accessibilityIdentifier("workbench-port-overview-summary")
            .accessibilityLabel(L10n.t("全部启用端口") + " \(device.orderedDisplayPorts.count)")
        } else {
            let pills = HStack(spacing: compact ? 4 : 6) {
                ForEach(device.orderedDisplayPorts) { port in
                    portStatusPill(port, compact: compact)
                }
            }
            pills.fixedSize(horizontal: true, vertical: false)
        }
    }

    private var dfuPortCount: Int {
        device.orderedDisplayPorts.filter {
            device.observedDevice(for: $0)?.mode == .dfu
        }.count
    }

    private var portSummaryTone: Color {
        device.orderedDisplayPorts.contains(where: {
            device.observedDevice(for: $0)?.mode == .dfu
        }) ? visual.stateDFU : visual.textSecondary
    }

    private func portStatusPill(_ port: LiveHostPort, compact: Bool) -> some View {
        let info = portPillInfo(port)
        let selected = viewedPillPortKey == port.id
        let text = compact
            ? "\(info.slot)·\(info.stateText)"
            : "\(info.slot) · \(info.stateText)"
        // 紧凑态下限：11pt Mono、5px 状态点、22pt 高、6pt 内边距、54pt 最小宽。
        return Button {
            viewPortFromStatusPill(port)
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(info.tone)
                    .frame(width: 5, height: 5)
                Text(text)
                    .font(MRAFont.mono(MRAFont.monoSmallSize))
                    .foregroundStyle(
                        selected ? visual.textPrimary : visual.textSecondary
                    )
                    .lineLimit(1)
            }
            .padding(.horizontal, compact ? 6 : 8)
            .frame(minWidth: 54, minHeight: 22)
            .background(
                selected
                    ? info.tone.opacity(0.14)
                    : visual.surfaceSubtle,
                in: Capsule()
            )
            .overlay {
                Capsule()
                    .strokeBorder(
                        selected
                            ? info.tone.opacity(0.42)
                            : visual.hairline,
                        lineWidth: 1
                    )
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("workbench-port-pill-\(port.id)")
        .accessibilityLabel("\(info.slot) \(info.name)：\(info.stateText)")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .help(L10n.t(
            "仅切换右侧查看目标；不改变左侧物理控制目标与 Restore 锁定目标"))
    }

    private var viewedPillPortKey: String {
        navigation.viewedPortKey ?? device.selectedLiveKey
    }

    private func portPillInfo(_ port: LiveHostPort) -> MRAPillInfo {
        let name = L10n.localizedPortName(device.label(for: port))
        let slot = device.uniquelyMappedBuiltInSlot(for: port)?.slot
            ?? fallbackSlotLabel(port)
        if let task = restoreTask(on: port) {
            let stageFraction = RestoreStageProgressPresentation(task: task)
                .stageFraction
            return MRAPillInfo(
                slot: slot,
                name: name,
                stateText: RestoreProgressDisplayText.portLine(
                    overall: task.overallFraction, stage: stageFraction)
                    ?? L10n.t("执行中"),
                tone: visual.telemetryCyan
            )
        }
        // R11.32A3（P1-5）：顶部端口 pill 与左栏 / 英雄卡共用三态投影。
        let observation = device.observationPresentation(for: port)
        switch observation.phase {
        case .notStarted:
            return MRAPillInfo(
                slot: slot, name: name,
                stateText: L10n.t(DeviceObservationPresentation.notStartedText),
                tone: visual.stateNeutral)
        case .failed:
            return MRAPillInfo(
                slot: slot, name: name,
                stateText: L10n.t("待确认"), tone: visual.stateDFU)
        case .live(let mode):
            switch mode {
            case .dfu, .portDFU:
                return MRAPillInfo(
                    slot: slot, name: name,
                    stateText: "DFU", tone: visual.stateDFU)
            case .recovery:
                return MRAPillInfo(
                    slot: slot, name: name,
                    stateText: L10n.t("恢复模式"), tone: visual.accentPrimary)
            case .connected, .connectedDebugUSB:
                return MRAPillInfo(
                    slot: slot, name: name,
                    stateText: L10n.t("正常"), tone: visual.stateSuccess)
            case .unknown:
                return MRAPillInfo(
                    slot: slot, name: name,
                    stateText: L10n.t("未知"), tone: visual.stateNeutral)
            case .disconnected:
                return MRAPillInfo(
                    slot: slot, name: name,
                    stateText: L10n.t("空闲"), tone: visual.stateNeutral)
            }
        }
    }

    /// 未校准兜底：只使用真实 `PortNumber`，不硬编码 S3/S4/S5，也不假定端口数量。
    private func fallbackSlotLabel(_ port: LiveHostPort) -> String {
        "P\(port.portNumber)"
    }

    /// 仅匹配既有 Restore 任务；不读取/不修改任何 Restore 状态。
    private func restoreTask(on port: LiveHostPort) -> RestoreTaskSnapshot? {
        let candidates = [restore.currentTask, restore.secondaryTask]
            .compactMap { $0 }
        return candidates.first { task in
            task.outcome == nil
                && (task.target.portKey == port.id
                    || task.target.portDisplayName == device.label(for: port))
        }
    }

    /// 三域隔离：只移动右侧“查看目标”。
    /// 不调用 `device.selectPort`、不触碰 `restore`、不改变物理控制目标或
    /// 正在运行的 Restore 冻结目标。
    private func viewPortFromStatusPill(_ port: LiveHostPort) {
        observation.setFixedObservationPort(port.id)
        navigation.viewPort(port.id)
        autoNavigationPaused = true
        contextCue = nil
    }

    private var workspacePicker: some View {
        Picker(
            "",
            selection: Binding(
                get: { workspaceTab },
                set: { newValue in
                    if newValue != workspaceTab {
                        autoNavigationPaused = true
                        contextCue = nil
                    }
                    workspaceTab = newValue
                }
            )
        ) {
            ForEach(PrimaryWorkspaceTab.allCases) { tab in
                Text(L10n.t(tab.title)).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .id(language.resolvedCode)
        .frame(minWidth: 292, idealWidth: 352, maxWidth: 390)
        .accessibilityIdentifier("workbench-workspace-picker")
    }

    @ViewBuilder
    private func workspaces(
        compact: Bool,
        palette: WorkbenchPalette,
        visual: MRAVisualTokens,
        tokens: WorkbenchMotionTokens,
        reduceTransparency: Bool,
        increaseContrast: Bool,
        reduceMotion: Bool
    ) -> some View {
        let stage = MinimalWorkspaceStage(
            panorama: panorama,
            observation: observation,
            usbHotplugMonitor: usbHotplugMonitor,
            activeTab: $workspaceTab,
            compact: compact,
            portDeviceZoom: appearance.portDeviceZoom,
            palette: palette,
            visual: visual,
            tokens: tokens,
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast,
            reduceMotion: reduceMotion,
            autoNavigationPaused: $autoNavigationPaused,
            contextCue: $contextCue,
            restoreNavigationPortID: $restoreNavigationPortID,
            navigation: navigation,
            navigateToRestore: { portID in
                navigateToRestore(portID: portID)
            },
            onOpenPortCalibration: {
                settingsTab = .port
                showSettings = true
            },
            quickRestoreActions: QuickRestoreActions(
                startRestore: { targetID in
                    requestQuickRestore(.restore, targetID: targetID)
                },
                startRevive: { targetID in
                    requestQuickRestore(.revive, targetID: targetID)
                },
                startDeepDiagnosis: { targetID in
                    requestQuickDeepDiagnosis(targetID: targetID)
                },
                openDetailedRestore: {
                    // 保留「固件与恢复」页本身：只切页，不拆改。
                    workspaceTab = .restore
                },
                openPortBinding: {
                    settingsTab = .port
                    showSettings = true
                }),
            // R11.32A8（Track 2）：确认撤销提示条 + 可操作解除入口。
            quickRestoreRevocationNotice: quickRestoreRevocationNotice,
            onRefreshQuickRestoreTargets: {
                // 「刷新目标并重试」：刷新观察目标并清空提示，无需强退。
                restore.refreshTargets()
                quickRestoreRevocationNotice = nil
            },
            onDismissQuickRestoreRevocationNotice: {
                quickRestoreRevocationNotice = nil
            })
        .environmentObject(device)
        .environmentObject(restore)
        .environmentObject(capture)

        let overview = RestoreTaskOverviewView(
            restore: restore,
            navigation: navigation,
            palette: palette,
            increaseContrast: increaseContrast,
            onOpenTask: { _ in
                autoNavigationPaused = true
                contextCue = nil
                workspaceTab = .restore
            }
        )

        VStack(spacing: 0) {
            // R11.32A（A1-4）：存在活跃任务时，主界面顶部给一条轻量「活跃任务
            // 切换条」：点哪口切哪口；单任务时也显示但保持一行高度。
            if !activeTaskSwitchItems.isEmpty {
                activeTaskSwitchBar
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .padding(.bottom, 4)
                    .background(visual.canvasPrimary)
            }
            // UI-3.1：无活动任务时不再占用顶部空间；仅运行/启动中有总览。
            if restore.isRestoreTaskActive && restore.taskRegistry.activeCount > 1 {
                overview
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .padding(.bottom, 6)

                Rectangle()
                    .fill(
                        increaseContrast
                            ? visual.hairlineStrong
                            : visual.hairline
                    )
                    .frame(height: visual.dividerThickness)
            }

            if reduceMotion {
                stage
            } else {
                stage.transition(
                    .asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.997)),
                        removal: .opacity
                    )
                )
            }
        }
    }

    // MARK: - R11.32A（A1-4）活跃任务切换条

    private var activeTaskSwitchItems: [ActiveTaskSwitchItem] {
        let tasks = [restore.currentTask, restore.secondaryTask]
            .compactMap { $0 }
            .filter { $0.outcome == nil }
        guard !tasks.isEmpty else { return [] }
        return tasks.compactMap { task -> ActiveTaskSwitchItem? in
            guard let key = task.target.portKey, !key.isEmpty,
                  let live = device.orderedDisplayPorts.first(where: {
                      $0.id == key
                  }) else { return nil }
            let projection = RestoreLiveProgressProjection.make(
                task: task,
                snapshot: restore.progressSnapshot(for: task.attemptID))
            return ActiveTaskSwitchItem(
                id: task.attemptID.uuidString,
                portID: key,
                portLabel: L10n.localizedPortName(device.label(for: live)),
                percentText: projection?.percentText,
                isSelected: device.selectedLiveKey == key)
        }
    }

    private var activeTaskSwitchBar: some View {
        HStack(spacing: 6) {
            Text(L10n.t("活跃任务"))
                .font(.system(size: workbenchFontScale.fontSize(9.5), weight: .semibold))
                .foregroundStyle(visual.textTertiary)
                .lineLimit(1)
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(activeTaskSwitchItems) { item in
                        Button {
                            guard let live = device.orderedDisplayPorts
                                .first(where: { $0.id == item.portID }) else {
                                return
                            }
                            device.selectPort(live)
                            navigation.clearTaskView()
                            observation.followLeftControl()
                            navigation.viewPort(nil)
                            autoNavigationPaused = false
                            contextCue = nil
                            workspaceTab = .device
                        } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(item.isSelected
                                        ? visual.accentPrimary
                                        : visual.textTertiary)
                                    .frame(width: 5, height: 5)
                                Text(item.portLabel)
                                    .font(.system(size: workbenchFontScale.fontSize(9.5), weight: .medium))
                                    .foregroundStyle(item.isSelected
                                        ? visual.textPrimary
                                        : visual.textSecondary)
                                    .lineLimit(1)
                                if let percent = item.percentText {
                                    Text(percent)
                                        .font(.system(size: 9.5,
                                                      weight: .semibold,
                                                      design: .monospaced))
                                        .foregroundStyle(visual.accentPrimary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.horizontal, 7)
                            .frame(height: 22)
                            .background(
                                item.isSelected
                                    ? visual.accentPrimary.opacity(0.14)
                                    : visual.textPrimary.opacity(0.045),
                                in: Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier(
                            "active-task-switch-\(item.portID)")
                        .help(L10n.t("切到该端口的活跃任务；只看本口进度与取消目标。"))
                    }
                }
            }
            .scrollIndicators(.hidden)
            Spacer(minLength: 0)
        }
        .frame(height: 24)
        .accessibilityIdentifier("active-task-switch-bar")
    }

    /// R11.32A6（Track 2）：进入 DFU 前的软确认包装。
    /// `autoNavigation.arm(portID:)` 只在护栏放行（或用户点「仍要发送」且目标未变）
    /// 且即将调用 `performDFU()` 前执行；取消 / 关窗 / 目标变化一律不 arm。
    private func armAndPerformDFU() {
        guardedDeviceCommand(armAutoNavigation: true) {
            device.performDFU()
        }
    }

    /// 点击即冻结 `(id, controller, portNumber, rid)`，同步评估外设/DP 护栏；
    /// 放行才执行；命中非 Apple 外设或 DP 显示器时走非阻塞确认。
    private func guardedDeviceCommand(
        armAutoNavigation: Bool,
        perform: @escaping () -> Void
    ) {
        guard let port = device.selectedLivePort else {
            // 空口没有可冻结目标：沿用既有直发路径（护栏只针对具体端口命令）。
            if armAutoNavigation, !device.selectedLiveKey.isEmpty {
                autoNavigation.arm(portID: device.selectedLiveKey)
            }
            perform()
            return
        }
        let frozen = PortCommandSafetyTarget(
            livePortID: port.id,
            controller: port.controller,
            portNumber: port.portNumber,
            rid: port.rid,
            calibratedLocationHex: nil)
        Task { @MainActor in
            let outcome = await commandGate.run(
                frozen: frozen,
                evaluate: { target in
                    await PortCommandSafetyGuard.evaluate(target: target)
                },
                confirm: { deviceName, kind in
                    await presentNonAppleSoftConfirmation(
                        deviceName: deviceName,
                        kind: kind)
                },
                currentTarget: {
                    guard let current = device.selectedLivePort,
                          device.canControl else { return nil }
                    return PortCommandSafetyTarget(
                        livePortID: current.id,
                        controller: current.controller,
                        portNumber: current.portNumber,
                        rid: current.rid,
                        calibratedLocationHex: nil)
                },
                armAutoNavigation: armAutoNavigation
                    ? { portID in autoNavigation.arm(portID: portID) }
                    : nil,
                perform: perform)
            switch outcome {
            case .sentImmediately, .confirmedAndSent, .duplicateIgnored:
                break
            case .canceled:
                autoNavigation.cancel()
            case .targetChanged:
                autoNavigation.cancel()
                showToast("目标已变化，本次不发送；请重新选择端口后再试。")
            }
        }
    }

    /// 非阻塞软确认桥（`withCheckedContinuation` + `NonBlockingAlert`，绝不阻塞主线程）。
    /// 第一默认键必须是「取消」，次键「仍要发送」；只有次键返回 true。
    private func presentNonAppleSoftConfirmation(
        deviceName: String,
        kind: NonAppleHazardKind
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.t("本口检测到外接设备 / 视频输出，仍要发送命令？")
            let kindText = L10n.t(
                kind == .displayPortSink
                    ? "本口检测到 DP 视频输出（显示器）"
                    : "本口检测到非 Apple USB 外设")
            alert.informativeText =
                kindText + "（" + deviceName + "）。"
                + L10n.t("继续发送 DFU / 重启命令可能影响该外设或显示器；默认取消。")
            alert.addButton(withTitle: L10n.t("取消"))
            alert.addButton(withTitle: L10n.t("仍要发送"))
            NonBlockingAlert.present(alert) { response in
                continuation.resume(
                    returning: response == .alertSecondButtonReturn)
            }
        }
    }

    private func handleDFUConfirmation(
        _ event: DFUConfirmationProjection
    ) {
        let navigationContext = WorkbenchNavigationContext(
            isDeviceWorkspace: workspaceTab == .device,
            restoreTaskActive: restore.isRestoreTaskActive,
            settingsPresented: showSettings,
            configuratorPresented: showConfiguratorStorage,
            followsControlPort: observation.followsLeftControl,
            restorePreparationActive:
                restore.hasUserRestorePreparationContext)
        let decision = autoNavigation.evaluate(
            event,
            currentControlPortID: device.selectedLiveKey,
            autoNavigationPaused: autoNavigationPaused,
            importantContextActive: navigationContext.isImportant
        )

        switch decision {
        case .none:
            return
        case .cue(let portID, _):
            let portName = device.orderedDisplayPorts
                .first(where: { $0.id == portID })
                .map { L10n.localizedPortName(device.label(for: $0)) }
                ?? "当前操作接口"
            contextCue = DFUAutomaticCue(
                portID: portID,
                message: confirmationMessage(
                    portName: portName,
                    scope: event.scope)
            )
        case .navigate(let portID, _):
            // R11.30（P0-2）：取消 DFU 确认后的自动跳页。保留判定与类型，
            // 但只在主页展示一条轻量状态提示，不改变用户当前工作区。
            let portName = device.orderedDisplayPorts
                .first(where: { $0.id == portID })
                .map { L10n.localizedPortName(device.label(for: $0)) }
                ?? "当前操作接口"
            contextCue = DFUAutomaticCue(
                portID: portID,
                message: confirmationMessage(
                    portName: portName,
                    scope: event.scope) + " · 已留在当前页")
        }
    }

    private var controlTargetSuffix: String {
        guard let port = device.selectedLivePort else { return "" }
        return " · " + L10n.localizedPortName(device.label(for: port))
    }

    /// R11.30（P1-2）：选中端口上的活跃恢复任务（outcome == nil）。纯展示读取。
    private var selectedPortActiveRestoreTask: RestoreTaskSnapshot? {
        let key = device.selectedLiveKey
        guard !key.isEmpty else { return nil }
        return [restore.currentTask, restore.secondaryTask]
            .compactMap { $0 }
            .first { $0.outcome == nil && $0.target.portKey == key }
    }

    /// R11.30（P1-2）：左栏接管文案；无活跃任务时返回 nil，继续透出真实设备反馈。
    /// R11.31.7（P1-3）：进度按 task 的 attemptID 作用域读取，缺失时由模型做
    /// 令牌校验后的回退；接管行内部统一走 `RestoreLiveProgressProjection`。
    private var sidebarRestoreWriteProgress: String? {
        let task = selectedPortActiveRestoreTask
        return RestoreSidebarWriteProgress.make(
            selectedPortKey: device.selectedLiveKey,
            task: task,
            progress: restore.progressSnapshot(for: task?.attemptID))
    }

    /// R11.31.3（P1-5）：左栏成功行归属的当前设备事实。
    ///
    /// 同口换板不改变 `selectedLiveKey`，必须用观察到的 ECID 与连接代次
    /// 证明还是同一台机器；无法证明时返回 nil，旧成功行立即隐藏，旧记录
    /// 只保留在历史列表里。
    private var currentRestoreSuccessDevice: QuickRestoreSuccessCurrentDevice? {
        let portKey = device.selectedLiveKey
        guard !portKey.isEmpty else { return nil }
        // 截图夹具：任务与设备都是进程内合成数据，按合成终态自证同一性。
        if let fixtureTask = R1131_1UIFixtures.shared.quickSuccessTask(
            selectedPortKey: portKey),
           let fixturePortKey = fixtureTask.target.portKey,
           !fixturePortKey.isEmpty {
            return QuickRestoreSuccessCurrentDevice(
                portKey: fixturePortKey,
                ecid: fixtureTask.target.canonicalHex,
                connectionGeneration:
                    fixtureTask.target.connectionGeneration)
        }
        if let live = device.selectedLivePort,
           let observed = device.observedDevice(for: live) {
            return QuickRestoreSuccessCurrentDevice(
                portKey: portKey,
                ecid: observed.ecid,
                connectionGeneration: observed.connectionGeneration)
        }
        if let target = restore.selectedTarget,
           target.portKey == portKey {
            return QuickRestoreSuccessCurrentDevice(
                portKey: portKey,
                ecid: target.canonicalHex,
                connectionGeneration: target.connectionGeneration)
        }
        return nil
    }

    /// R11.31.1（A3）：刷机/唤醒成功后接管左栏 `executionFeedback`，压掉
    /// 刷机前残留的橙色 DFU 观察警告。判定全部走纯决策函数；不修改
    /// `DeviceControlModel` 与 `clearStaleDFUConfirmationIfNeeded`。
    private var sidebarRestoreSuccessFeedback: RestoreSidebarSuccessFeedback? {
        QuickRestoreSuccessPolicy.sidebarFeedback(
            primary: R1131_1UIFixtures.shared.quickSuccessTask(
                selectedPortKey: device.selectedLiveKey)
                ?? restore.lastCompletedTaskSnapshot,
            secondary: restore.lastSecondaryTaskSnapshot,
            currentDevice: currentRestoreSuccessDevice,
            isRestoreActive: restore.isRestoreTaskActive)
    }

    /// 纯展示风险说明：不新增任何发送门禁（具名确认方案 B 未接入）。
    private var activeRestoreNote: String? {
        guard let task = restore.currentTask else { return nil }
        let port = task.target.portDisplayName
        return "「\(port)」有 Restore 在执行；物理控制可能中断写入，操作前请核对端口与设备。"
    }

    private func navigateToRestore(
        portID: String,
        confirmation: String? = nil
    ) {
        restoreNavigationPortID = portID
        workspaceTab = .restore
        contextCue = nil
        showToast(
            confirmation.map { "\($0)，已定位到固件与恢复" }
                ?? "已定位到固件与恢复"
        )
    }

    private func confirmationMessage(
        portName: String,
        scope: DFUConfirmationScope
    ) -> String {
        switch scope {
        case .sameDevice:
            return "\(portName) 已确认进入 DFU · 同一设备"
        case .portTransition:
            return "\(portName) 已确认出现 DFU · 物理端口归属已确认"
        case .none:
            return "\(portName) 已确认出现 DFU"
        }
    }

    /// R11.28: run the four password-free, user-space steps off the main actor.
    /// A failed step never produces the success toast.
    private func runEnvironmentReset() {
        guard !environmentResetInFlight else { return }
        environmentResetInFlight = true
        let resetter = ConfiguratorEnvironmentResetter()
        Task { @MainActor in
            let result = await resetter.reset()
            environmentResetInFlight = false
            showToast(result.succeeded
                      ? L10n.t("已刷新苹果设备识别并重启 Configurator")
                      : L10n.t("重置刷机环境失败：请重试或手动重启 Apple Configurator"))
        }
    }

    private func showToast(_ text: String) {
        let token = UUID()
        toastToken = token
        toastText = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.8) {
            guard toastToken == token else { return }
            toastText = nil
        }
    }
}

private struct DFUAutomaticCue: Equatable {
    let portID: String
    let message: String
}

private struct MinimalControlSidebar: View {
    @EnvironmentObject private var language: LanguageStore
    @EnvironmentObject private var device: DeviceControlModel
    @EnvironmentObject private var helperEnvironment: HelperEnvironmentModel
    /// R11.24：只读实验通道开关，决定左栏是否渲染 DFU 实验菜单。
    @EnvironmentObject private var appearance: WorkbenchAppearancePreferences
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    /// R11.32A2（Fix 6 / A1-6）：侧栏字号响应主工作台字号档位。
    @Environment(\.workbenchFontScale) private var workbenchFontScale
    /// R11.31.20（D1）：就绪卡只读这两个既有共享状态的内存快照。
    @ObservedObject private var prewarm = PrewarmBundleManager.shared
    @ObservedObject private var goldenBaselines = GoldenBaselineStore.shared
    /// R11.32A5（Track 3）：左栏每口高速通道微状态只消费 Track 1 只读快照；
    /// 左栏不新建监听器、不在 body 做 IOKit 查询。
    @ObservedObject private var usbLinkSpeed = USBLinkSpeedCenter.shared
    /// 每口活跃任务归属（主任务优先，其次第二台）来自既有恢复模型。
    @EnvironmentObject private var restore: RestoreWorkspaceModel

    @ObservedObject var panorama: PanoramaViewModel

    let compact: Bool
    let palette: WorkbenchPalette
    let visual: MRAVisualTokens
    let tokens: WorkbenchMotionTokens
    let reduceTransparency: Bool
    let increaseContrast: Bool
    let reduceMotion: Bool
    let parallaxEnabled: Bool
    let advanced3DEnabled: Bool
    let glassStrength: Double
    let edgeGlowStrength: Double
    let performDFU: () -> Void
    let performReboot: () -> Void
    let performRecovery: () -> Void
    let controlTargetSuffix: String
    let activeRestoreNote: String?
    let onSelectPort: (LiveHostPort) -> Void
    /// R11.32A6（Track 2）：Hub 下游只读子行点击（只更新查看选中）。
    let onViewHubDownstream: (LiveHostPort, WorkbenchHubDownstreamItem) -> Void
    let openHelperSettings: () -> Void
    let openCalibrationSettings: () -> Void
    /// R11.31.20（D1）：就绪卡的 Apple 签名连通指示（B-2 接 `AppleSigningReachability`）。
    let appleSigningState: WorkbenchAppleSigningState
    /// R11.32A3（P1-5）：就绪卡 tooltip 的唯一来源 `AppleSigningReachability.helpText`。
    let appleSigningHelpText: String
    /// R11.32A2 补充（修补 3）：点按签名状态项立即重测（内部防重入）。
    let refreshAppleSigning: @MainActor () -> Void
    /// R11.31.20（D1）：就绪卡三项跳转：固件偏好 / 黄金基准（存储页）。
    let openFirmwareSettings: () -> Void
    let openGoldenBaselineSettings: () -> Void
    /// R11.29: 打开设置并定位「DFU 时序策略」。
    let openTimingSettings: () -> Void
    /// R11.30（P0-5）：刷机/命令执行中禁用「当前时序」下拉菜单。
    let timingMenuDisabled: Bool
    /// R11.30（P1-2）：选中端口存在活跃恢复任务时的接管文案；nil 表示不接管。
    /// R11.31.7（P1-3）：改为闭包按 1 秒时间轴重新计算耗时与 attempt 进度，
    /// 只有可见接管行存在时才创建 1 秒时间轴，空闲/离页零定时器。
    let restoreWriteProgressText: () -> String?
    /// R11.31.1（A3）：无活跃恢复且当前端口存在成功终态时的绿色单行接管。
    let restoreSuccessFeedback: RestoreSidebarSuccessFeedback?
    /// R11.32A（A1-4）：每口微状态（恢复中 16% / DFU · 就绪），只能来自本口任务。
    let portRunStatus: (LiveHostPort) -> String?
    let onPrepareCalibration: (UnassignedDFUTarget) -> Void
    let onOpenRestore: () -> Void

    @State private var feedbackDetailsPresented = false
    /// R11.24 截图夹具：`MRA_UI_FIXTURE_SCREEN` = dfu-exp-* 时的一次性呈现状态。
    @State private var dfuExperimentFixtureApplied = false
    @State private var dfuExperimentFixtureMenuPresented = false
    @State private var dfuExperimentArm2Presented = false
    @State private var dfuExperimentArm2PortName = ""
    @State private var actionLogCopied = false
    @AppStorage("mra.workbench.telemetryExpanded") private var telemetryExpanded = false

    var body: some View {
        VStack(spacing: 0) {
            portListSection
            railDivider
            if telemetryExpanded {
                telemetrySection
            } else {
                telemetrySummary
            }
            railDivider
            controlSection
            Spacer(minLength: 8)
            railDivider
            // R11.31.20（D1）：左下「环境与资产就绪」卡（纯展示 + 跳转）。
            WorkbenchReadinessCard(
                snapshot: readinessSnapshot,
                visual: visual,
                increaseContrast: increaseContrast,
                openSigningSettings: {
                    refreshAppleSigning()
                    openFirmwareSettings()
                },
                openFirmwareRestore: onOpenRestore,
                openGoldenBaselines: openGoldenBaselineSettings)
                // R11.32A3（P1-5）：tooltip 使用 `AppleSigningReachability.helpText`，
                // 明确「不锁死刷机按钮；点击可立即重新探测」。
                .help(appleSigningHelpText)
            // R11.32A3（P1-5）：可见的重测入口（tooltip 不能替代可点的动作）。
            HStack(spacing: 4) {
                Spacer(minLength: 0)
                Button(L10n.t("重测 Apple 签名连通")) {
                    refreshAppleSigning()
                }
                .buttonStyle(.plain)
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(visual.accentPrimary)
                .help(appleSigningHelpText)
                .accessibilityIdentifier("workbench-readiness-signing-retest")
            }
            .padding(.horizontal, visual.railHorizontalPadding)
            .padding(.bottom, 3)
            railDivider
            statusLampSection
        }
        .task {
            // 基准计数只在这里异步刷新；左栏 body 不做任何磁盘读取。
            if goldenBaselines.packages.isEmpty {
                await goldenBaselines.refreshPackages()
            }
        }
        .background(.regularMaterial)
        .overlay(alignment: .trailing) {
            Rectangle().fill(visual.hairline).frame(width: 1)
        }
        .alert(
            Text(L10n.t("执行 Arm 2 实验？")),
            isPresented: $dfuExperimentArm2Presented
        ) {
            Button(L10n.t("继续"), role: .destructive) {
                device.performDFUExperiment(
                    arm: .arm2PathARebootThenDFU,
                    explicitlyAuthorized: true)
            }
            Button(L10n.t("取消"), role: .cancel) {
                dfuExperimentArm2PortName = ""
            }
        } message: {
            Text(dfuExperimentArm2Message)
        }
        .onAppear { triggerDFUExperimentFixtureScreenIfNeeded() }
        .onChange(of: appearance.dfuExperimentEnabled) { _, enabled in
            guard enabled else { return }
            triggerDFUExperimentFixtureScreenIfNeeded()
        }
    }

    private var portListSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeading(
                "物理端口",
                detail: L10n.ports(device.orderedDisplayPorts.count)
            )

            unassignedDFUBanner

            if device.orderedDisplayPorts.isEmpty {
                Text(L10n.t("未识别到主机 AppleHPM 端口"))
                    .font(MRAFont.body(MRAFont.labelSize))
                    .foregroundStyle(visual.textSecondary)
                    .padding(.vertical, 8)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(device.orderedDisplayPorts) { port in
                            VStack(spacing: 2) {
                                minimalPortRow(port)
                                // R11.32A6（Track 2）：外接 Hub 下游 ≥1 台时的
                                // 缩进只读子行；点击只更新查看选中。
                                ForEach(hubDownstreamItems(for: port)) { item in
                                    hubChildRow(port: port, item: item)
                                }
                            }
                        }
                    }
                }
                .frame(height: portListContentHeight)
                .scrollIndicators(.automatic)
            }
        }
        .padding(.horizontal, visual.railHorizontalPadding)
        .padding(.top, 12)
        .padding(.bottom, 9)
    }

    /// R11.30（P2-1）：按各端口真实行高动态累加，而不是硬编码 `count * 46`。
    /// 连机行是 3 行 58pt、空载行是 2 行 44pt，行间距 2pt；上限 190pt 以内
    /// 完整展示，超出后才由 ScrollView 滚动，彻底消除 S5 第二行底部裁切。
    private var portListContentHeight: CGFloat {
        let ports = device.orderedDisplayPorts
        return WorkbenchPortListMetrics.contentHeight(
            rowHeights: ports.map { port in
                WorkbenchPortListMetrics.rowHeight(
                    connected: device.observedDevice(for: port) != nil)
            },
            hubChildRowCounts: ports.map { hubDownstreamItems(for: $0).count })
    }

    /// R11.32A6（Track 2）：本口 Hub 下游只读行（消费既有观察 + 恢复任务，
    /// 同 Hub 多台按 canonicalECID 去重）。
    private func hubDownstreamItems(
        for port: LiveHostPort
    ) -> [WorkbenchHubDownstreamItem] {
        WorkbenchHubDownstreamProjection.items(
            portKey: port.id,
            observed: device.observedDevice(for: port),
            primary: restore.currentTask,
            secondary: restore.secondaryTask)
    }

    /// R11.32A6（Track 2）：缩进只读 Hub 子行。点击只走 `onViewHubDownstream`
    /// （查看选中 / `restore.selectTarget`），绝不调用 `device.selectPort`。
    private func hubChildRow(
        port: LiveHostPort,
        item: WorkbenchHubDownstreamItem
    ) -> some View {
        Button {
            onViewHubDownstream(port, item)
        } label: {
            HStack(spacing: 5) {
                Text(L10n.t(WorkbenchHubProjection.childRowText(item)))
                    .font(.system(
                        size: workbenchFontScale.fontSize(9.8),
                        weight: .medium))
                    .foregroundStyle(visual.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                Spacer(minLength: 2)
                if item.isActiveRestore {
                    Text(L10n.t(item.isActiveRestore ? "可查看" : ""))
                        .font(.system(
                            size: workbenchFontScale.fontSize(8.8),
                            weight: .semibold))
                        .foregroundStyle(visual.accentPrimary)
                        .lineLimit(1)
                }
            }
            .padding(.leading,
                     WorkbenchPortListMetrics.hubChildIndent + 9)
            .padding(.trailing, 6)
            .frame(height: WorkbenchPortListMetrics.hubChildRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.t("只读查看该 Hub 下游设备；不切换物理控制口、不写校准。"))
        .accessibilityIdentifier("workbench-hub-child-\(item.id)")
    }

    @ViewBuilder
    private var unassignedDFUBanner: some View {
        if let failure = device.unassignedDFUObservationFailure {
            let lastKnown = device.lastKnownObservedDevices.filter {
                $0.mode == .dfu || $0.mode == .recovery
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(lastKnown.isEmpty
                    ? L10n.t("设备观察失败")
                    : device.observationDegradedText)
                    .font(.system(
                        size: workbenchFontScale.fontSize(10.5),
                        weight: .semibold))
                    .foregroundStyle(visual.stateDFU)
                Text(lastKnown.isEmpty
                    ? L10n.t(failure)
                    : "上次观测：" + lastKnown.map(\.mode.title).joined(separator: " / ")
                        + " · 当前观测失败，状态待确认；不认定拔出，也不认定可直接刷机。")
                    .font(.system(size: workbenchFontScale.fontSize(10)))
                    .foregroundStyle(visual.textSecondary)
                    .lineLimit(2)
                if !lastKnown.isEmpty {
                    // R11.32A（A1-2）：展示层保留门禁——观察失败时保留仅作历史，
                    // 绝不续期新鲜心跳/ECID/端口/连接代际门禁。
                    let retention = RetainedCardDisplayGate.decide(
                        heartbeatFresh: false,
                        ecidMatches: true,
                        portKeyMatches: true,
                        generationMatches: true,
                        arbitration: .insufficientEvidence,
                        hadConflictingEvidence: false)
                    Text(L10n.t(
                        "展示保留：仅作历史（\(retention.badgeText ?? "已过期")）；不续期心跳、ECID、端口与连接代际门禁。"))
                        .font(.system(size: workbenchFontScale.fontSize(9.5)))
                        .foregroundStyle(visual.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("r11-retained-presentation-gate")
                }
                // R11.31.20（P2-8）：观察超时 ≠ 设备断开；两条既有原因串
                // 保持原样，这里只追加中文标注。
                if let annotation = ObservationTimeoutSemantics
                    .chineseAnnotation(for: failure) {
                    Text(annotation)
                        .font(.system(size: workbenchFontScale.fontSize(9.5), weight: .medium))
                        .foregroundStyle(visual.stateDFU)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(
                            "workbench-observation-timeout-annotation")
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(visual.stateDFU.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 7))
        } else if !device.unassignedDFUTargets.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("检测到未归属 DFU / Recovery 设备"))
                    .font(.system(
                        size: workbenchFontScale.fontSize(10.5),
                        weight: .semibold))
                    .foregroundStyle(visual.stateDFU)
                // R11.32A（A1-2）：USB 已枚举但端口未归属的清晰可见出口。
                Text(L10n.t("检测到设备，端口待归属"))
                    .font(.system(size: workbenchFontScale.fontSize(9.5), weight: .medium))
                    .foregroundStyle(visual.stateDFU)
                    .accessibilityIdentifier(
                        "r11-unassigned-device-port-pending")
                Text("\(device.unassignedDFUTargets.count) " + L10n.t("台未自动绑定"))
                    .font(.system(size: workbenchFontScale.fontSize(9.5)))
                    .foregroundStyle(visual.textTertiary)
                ForEach(device.unassignedDFUTargets) { target in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Text(target.device.mode.title)
                                .font(.system(size: workbenchFontScale.fontSize(9.5), weight: .semibold))
                                .foregroundStyle(visual.stateDFU)
                            Text("location \(target.device.locationID)")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(visual.textSecondary)
                        }
                        Text([target.device.product, target.device.ecid.map { "ECID \($0)" }]
                            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.system(size: workbenchFontScale.fontSize(9)))
                            .foregroundStyle(visual.textTertiary)
                            .lineLimit(2)
                        Text(L10n.t(target.reason.localizationKey))
                            .font(.system(size: workbenchFontScale.fontSize(9)))
                            .foregroundStyle(visual.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 5) {
                            Button(L10n.t("打开端口校准")) {
                                onPrepareCalibration(target)
                            }
                            .buttonStyle(.borderless)
                            Button(L10n.t("复制 location")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(
                                    target.device.locationID, forType: .string)
                            }
                            .buttonStyle(.borderless)
                            Button(L10n.t("前往固件与恢复")) {
                                onOpenRestore()
                            }
                            .buttonStyle(.borderless)
                        }
                        .font(.system(size: workbenchFontScale.fontSize(9.5), weight: .medium))
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(visual.surfaceSubtle,
                                in: RoundedRectangle(cornerRadius: 5))
                }
            }
            .padding(8)
            .background(visual.stateDFU.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 7))
            .accessibilityIdentifier("workbench-unassigned-dfu-banner")
        }
    }

    private var telemetrySummary: some View {
        Button {
            telemetryExpanded = true
        } label: {
            HStack(spacing: 6) {
                Text(L10n.t("端口遥测"))
                    .font(MRAFont.label(MRAFont.labelSize))
                    .foregroundStyle(visual.textSecondary)
                Text(device.selectedLivePort.map {
                    L10n.localizedPortName(device.label(for: $0))
                } ?? L10n.t("未选择"))
                    .font(.system(size: workbenchFontScale.fontSize(9.5)))
                    .foregroundStyle(visual.textTertiary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !device.unassignedDFUTargets.isEmpty {
                    Text("\(device.unassignedDFUTargets.count) DFU")
                        .font(.system(size: workbenchFontScale.fontSize(9), weight: .semibold))
                        .foregroundStyle(visual.stateDFU)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: workbenchFontScale.fontSize(8), weight: .semibold))
                    .foregroundStyle(visual.textTertiary)
            }
            .padding(.horizontal, visual.railHorizontalPadding)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("workbench-telemetry-summary")
    }

    /// 只读遥测：仅展示现有数据源真实提供的字段；缺值明确显示 `未获取`，
    /// 不为尚未接入的字段创建空白区域。
    private var telemetrySection: some View {
        let port = device.selectedLivePort
        let observed = port.flatMap { device.observedDevice(for: $0) }
        return VStack(alignment: .leading, spacing: 7) {
            Button {
                telemetryExpanded = false
            } label: {
                HStack(spacing: 4) {
                    sectionHeading("端口遥测", detail: L10n.t("只读"))
                    Image(systemName: "chevron.up")
                        .font(.system(size: workbenchFontScale.fontSize(8), weight: .semibold))
                        .foregroundStyle(visual.textTertiary)
                }
            }
            .buttonStyle(.plain)
            VStack(spacing: 0) {
                telemetryRow(
                    "PortNumber",
                    port.map { "\($0.portNumber)" }
                )
                telemetryRow("RID", port.map { "\($0.rid)" })
                telemetryRow(
                    "ECID",
                    observed?.ecid,
                    emphasized: true
                )
                telemetryRow(
                    L10n.t("端口校准"),
                    port.map { detailCalibrationText(for: $0) }
                )
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(visual.hairline, lineWidth: 0.8)
            }
        }
        .padding(.horizontal, visual.railHorizontalPadding)
        .padding(.vertical, 9)
    }

    private var controlSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeading("快捷控制", detail: currentPortName)

            MRASidebarActionButton(
                title: L10n.t("进入 DFU") + controlTargetSuffix,
                symbol: "bolt.shield",
                role: .primary,
                enabled: device.canControl,
                busy: device.actionInFlight
                    && device.activeAction == "进入 DFU",
                visual: visual,
                tokens: tokens,
                reduceTransparency: reduceTransparency,
                increaseContrast: increaseContrast,
                action: performDFU
            )
            .accessibilityIdentifier("workbench-enter-dfu")

            // R11.30（P0-5）：改成原生原地下拉菜单——一行紧凑展示当前档位，
            // 展开即真实的 4 档文案，底部保留「查看时序详细说明…」入口。
            // 刷机进行中或命令执行中自动禁用，避免改档影响进行中的序列。
            Menu {
                ForEach(DFUTimingProfile.menuOrder) { profile in
                    Button {
                        appearance.dfuTimingProfile = profile
                    } label: {
                        HStack(spacing: 6) {
                            Text(L10n.t(profile.title))
                            if appearance.dfuTimingProfile == profile {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .accessibilityIdentifier(
                        "dfu-timing-menu-option-\(profile.rawValue)")
                }
                Divider()
                Button {
                    openTimingSettings()
                } label: {
                    Label(L10n.t("查看时序详细说明…"),
                          systemImage: "info.circle")
                }
                .accessibilityIdentifier("dfu-timing-menu-details")
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: workbenchFontScale.fontSize(9.5), weight: .medium))
                    Text(L10n.t("当前时序：")
                         + L10n.t(appearance.dfuTimingProfile.shortTitle))
                        .font(.system(size: workbenchFontScale.fontSize(9.5), weight: .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.system(size: workbenchFontScale.fontSize(8), weight: .semibold))
                }
                // R11.29：浅色模式在浅蓝底上用深蓝文字；深色模式用高对比
                // 浅色文字。`accentText`（白字）只用于实色主按钮。
                .foregroundStyle(visual.accentChipText)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(visual.accentPrimary.opacity(0.10), in: Capsule())
                .contentShape(Capsule())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .disabled(timingMenuDisabled)
            .help(L10n.t("打开设置并定位到「DFU 时序策略」"))
            .accessibilityLabel(Text(L10n.t("当前时序：")
                + L10n.t(appearance.dfuTimingProfile.title)))
            .accessibilityIdentifier("workbench-dfu-timing-chip")

            // R11.30（P1-3）：实验通道已从正式界面下线。仅在截图夹具进程内
            // 仍允许呈现（历史 R11.24 取证/单测依赖该渲染路径），生产不渲染。
            if appearance.dfuExperimentEnabled, UIFixture.isActive {
                dfuExperimentMenuControl
                    .accessibilityIdentifier("workbench-dfu-experiment-menu")
            }

            HStack(spacing: 8) {
                MRASidebarActionButton(
                    title: L10n.t("重启设备"),
                    symbol: "restart",
                    role: .secondary,
                    enabled: device.canControl,
                    busy: device.actionInFlight
                        && device.activeAction == "重启",
                    visual: visual,
                    tokens: tokens,
                    reduceTransparency: reduceTransparency,
                    increaseContrast: increaseContrast,
                    action: performReboot
                )
                .accessibilityLabel(Text(L10n.t("重启设备") + controlTargetSuffix))
                .help(L10n.t("重启设备") + controlTargetSuffix)
                .accessibilityIdentifier("workbench-reboot")

                MRASidebarActionButton(
                    title: L10n.t("恢复模式"),
                    symbol: "arrow.counterclockwise",
                    role: .secondary,
                    enabled: device.canControl
                        && !device.bootOptionsTestActive,
                    busy: device.actionInFlight
                        && device.activeAction == "恢复模式",
                    visual: visual,
                    tokens: tokens,
                    reduceTransparency: reduceTransparency,
                    increaseContrast: increaseContrast,
                    action: performRecovery
                )
                .accessibilityLabel(Text(L10n.t("进入恢复模式") + controlTargetSuffix))
                .help(L10n.t("进入恢复模式") + controlTargetSuffix)
                .accessibilityIdentifier("workbench-enter-recovery")
            }

            executionFeedback

            // R11.32A6（Track 2）：当前选中口完整通道状态紧凑单行（随选中口切换）。
            selectedPortChannelStatusLine

            if let activeRestoreNote {
                Text(activeRestoreNote)
                    .font(.system(size: workbenchFontScale.fontSize(10.5)))
                    .foregroundStyle(visual.stateDFU)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(
                        "workbench-active-restore-risk-note")
            }
        }
        .padding(.horizontal, visual.railHorizontalPadding)
        .padding(.top, 10)
    }

    // MARK: - R11.24 DFU 第一阶段实验通道

    /// 生产路径始终使用标准 `Menu`。截图夹具 `dfu-exp-menu` 下 SwiftUI 的
    /// `Menu` 无法以编程方式展开，且本机 GUI 取证会话里 `popover` 会因窗口
    /// 未处于交互前台而被系统立即收起，截不到菜单项；因此夹具路径改为在
    /// 窗口内锚定一块「同一组菜单项」的浮层（外观与菜单一致），生产路径
    /// 仍是标准 `Menu`，零改变。
    @ViewBuilder
    private var dfuExperimentMenuControl: some View {
        if isDFUExperimentFixtureMenuScreen {
            Button {
                dfuExperimentFixtureMenuPresented.toggle()
            } label: {
                dfuExperimentMenuLabel
            }
            .buttonStyle(.plain)
            .overlay(alignment: .topTrailing) {
                if dfuExperimentFixtureMenuPresented {
                    dfuExperimentFixtureMenuPanel
                        .offset(x: 8, y: 34)
                }
            }
            .zIndex(1)
            .onAppear { dfuExperimentFixtureMenuPresented = true }
        } else {
            Menu {
                ForEach(DFUExperimentArm.allCases) { arm in
                    Button {
                        startDFUExperiment(arm)
                    } label: {
                        Text(L10n.t(arm.menuTitle))
                    }
                }
            } label: {
                dfuExperimentMenuLabel
            }
            .menuStyle(.borderlessButton)
            .frame(maxWidth: .infinity)
        }
    }

    /// 仅夹具使用：与生产 `Menu` 完全相同的三条实验臂，窗口内渲染，
    /// 不依赖 popover 的前台窗口条件，截图文案与菜单项一字不差。
    private var dfuExperimentFixtureMenuPanel: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(DFUExperimentArm.allCases) { arm in
                Button {
                    dfuExperimentFixtureMenuPresented = false
                    startDFUExperiment(arm)
                } label: {
                    Text(L10n.t(arm.menuTitle))
                        .font(.system(size: workbenchFontScale.fontSize(11)))
                        .foregroundStyle(visual.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(6)
        .frame(width: 252, alignment: .leading)
        .background(
            .regularMaterial,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(visual.hairlineStrong, lineWidth: 0.8)
        }
        .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
    }

    private var dfuExperimentMenuLabel: some View {
        HStack(spacing: 5) {
            Image(systemName: "flask")
                .font(.system(size: workbenchFontScale.fontSize(10.5), weight: .semibold))
            Text(L10n.t("DFU 实验通道"))
                .font(.system(size: workbenchFontScale.fontSize(10.5), weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: 2)
            Image(systemName: "chevron.down")
                .font(.system(size: workbenchFontScale.fontSize(8), weight: .semibold))
        }
        .foregroundStyle(visual.textSecondary)
        .padding(.horizontal, 9)
        .frame(maxWidth: .infinity)
        .frame(height: 26)
        .background(
            visual.surfaceSubtle,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    visual.hairline,
                    lineWidth: increaseContrast ? 1.2 : 0.8)
        }
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func startDFUExperiment(_ arm: DFUExperimentArm) {
        switch arm {
        case .arm0Baseline:
            device.performDFUExperiment(
                arm: .arm0Baseline,
                explicitlyAuthorized: false)
        case .arm1Timing2300ms:
            device.performDFUExperiment(
                arm: .arm1Timing2300ms,
                explicitlyAuthorized: false)
        case .arm2PathARebootThenDFU:
            dfuExperimentArm2PortName = currentDFUExperimentPortName
            dfuExperimentArm2Presented = true
        }
    }

    private var currentDFUExperimentPortName: String {
        device.selectedLivePort.map {
            L10n.localizedPortName(device.label(for: $0))
        } ?? L10n.t("未选择物理端口")
    }

    private var dfuExperimentArm2Message: String {
        let portName = dfuExperimentArm2PortName.isEmpty
            ? L10n.t("未选择物理端口")
            : dfuExperimentArm2PortName
        return L10n.t("将先对当前选定端口执行 1 次真实重启（0x105）")
            + "：" + portName
            + "\n"
            + L10n.t("确认后：重启该端口 1 次 → 等待同口重连 → 最多发送 2 次 0x106 → 被动观察至多 15.0 秒。不会切换端口，也不会补第 3 枪。")
    }

    private var isDFUExperimentFixtureMenuScreen: Bool {
        UIFixture.isActive
            && ProcessInfo.processInfo.environment["MRA_UI_FIXTURE_SCREEN"]
                == "dfu-exp-menu"
    }

    /// 截图夹具钩子：只在 `UIFixture.isActive` 且屏幕名为 `dfu-exp-*` 时执行，
    /// 生产路径零影响。所有状态改动都只在本进程内，不写 UserDefaults。
    private func triggerDFUExperimentFixtureScreenIfNeeded() {
        guard UIFixture.isActive, !dfuExperimentFixtureApplied else { return }
        let screen =
            ProcessInfo.processInfo.environment["MRA_UI_FIXTURE_SCREEN"] ?? ""
        // dfu-exp-menu 由菜单控件自身在窗口内展开浮层，这里只处理另外两屏。
        switch screen {
        case "dfu-exp-arm2", "dfu-exp-details":
            break
        default:
            return
        }
        dfuExperimentFixtureApplied = true
        // 等左栏完成布局、且本应用成为前台应用后再弹层：否则 macOS 会立刻
        // 收起 popover，截图就抓不到「详情」弹层。
        Task { @MainActor in
            NSApplication.shared.activate()
            for _ in 0..<20 where !NSApplication.shared.isActive {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
            switch screen {
            case "dfu-exp-arm2":
                dfuExperimentArm2PortName = currentDFUExperimentPortName
                dfuExperimentArm2Presented = true
            case "dfu-exp-details":
                device.lastActionLog = Self.fixtureExperimentTimeline
                feedbackDetailsPresented = true
                // macOS 会在应用不在前台时立刻收起 popover；夹具下短暂重试，
                // 等窗口真正成为前台后弹层即可稳定出现在截图里。
                for _ in 0..<10 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard !feedbackDetailsPresented else { continue }
                    NSApplication.shared.activate()
                    feedbackDetailsPresented = true
                }
            default:
                break
            }
        }
    }

    private static let fixtureExperimentTimeline = """
    [fixture] 2026-11-28 20:00:00.000 arm=arm1Timing2300ms target_port=S3/1/0
    [fixture] 2026-11-28 20:00:00.000 t0_click_ms=0.0 click_to_first_shot_ms=0.0 inter_shot_ms=2300.0
    [fixture] 2026-11-28 20:00:02.300 DFU_CONFIRMED attribution=portTransition outcome=CONFIRMED
    [fixture] 2026-11-28 20:00:03.100 OBSERVATION_ENDED reason=confirmedThisCycle
    [fixture] 2026-11-28 20:00:03.100 actual_target_ports=S3/1/0 click_to_confirm_ms=2300.0 click_to_end_ms=3100.0 send_stop=earlyStopConfirmed
    """

    /// R11.31.20（D1）：三项就绪数据全部来自既有内存快照，无网络/磁盘副作用。
    private var readinessSnapshot: WorkbenchReadinessSnapshot {
        WorkbenchReadinessSnapshot(
            signingState: appleSigningState,
            prewarmedFirmwareCount: prewarm.entries.count,
            goldenBaselineCount: goldenBaselines.packages.count)
    }

    private var statusLampSection: some View {
        HStack(spacing: 7) {
            MRASidebarLamp(
                title: "Helper",
                state: helperStateText,
                tone: helperStateTone,
                detail: helperDetail,
                visual: visual,
                action: openHelperSettings
            )

            MRASidebarLamp(
                title: L10n.t("主机校准"),
                state: L10n.t(device.hostCalibrationLampState.text),
                tone: calibrationStateTone,
                detail: device.hostCalibrationLampHelp,
                visual: visual,
                action: openCalibrationSettings
            )
        }
        .padding(.horizontal, visual.railHorizontalPadding)
        .padding(.vertical, 9)
        .accessibilityIdentifier("workbench-status-lamps")
    }

    private var railDivider: some View {
        Rectangle()
            .fill(
                increaseContrast
                    ? visual.hairlineStrong
                    : visual.hairline
            )
            .frame(height: visual.dividerThickness)
    }

    private var currentPortName: String {
        device.selectedLivePort.map {
            L10n.localizedPortName(device.label(for: $0))
        }
            ?? L10n.t("未选择")
    }

    private var helperStateText: String {
        if device.helperAvailable {
            return L10n.t("已授权")
        }
        switch helperEnvironment.snapshot.kind {
        case .notInstalled:
            return L10n.t("未安装")
        case .currentHealthy, .currentUnhealthy, .knownLegacy,
             .backendNeedsUpdate, .mixedKnown:
            return L10n.t("未授权")
        case .unknown:
            return L10n.t("未知")
        case .detectFailed:
            return L10n.t("检测失败")
        }
    }

    private var helperDetail: String {
        L10n.t(device.helperStatusText)
    }

    private var helperStateTone: WorkbenchStatusTone {
        switch HelperRuntimePresentation.homeColor(
            snapshot: helperEnvironment.snapshot,
            authenticatedCallAvailable: device.helperAvailable
        ) {
        case "green": return .positive
        case "orange", "yellow": return .caution
        case "red": return .negative
        default: return .neutral
        }
    }

    private var calibrationStateTone: WorkbenchStatusTone {
        switch device.hostCalibrationLampState.color {
        case "green": return .positive
        case "orange": return .caution
        default: return .neutral
        }
    }

    /// R11.32A6（Track 2）：快捷控制区当前选中口通道状态单行投影。
    private var selectedPortChannelStatusText: String {
        guard let port = device.selectedLivePort else {
            return PortRailChannelLineProjection.line(for: .init(
                hasSelectedPort: false,
                hasDevice: false,
                speedText: nil,
                usedHighSpeedChannel: nil,
                topologyText: nil,
                verifiedModelText: nil,
                isAvailableHighSpeedModel: false,
                isWarning: false))
        }
        let activeTask = PortQuickRestoreTaskSelection.activeTask(
            selectedPortKey: port.id,
            primary: restore.currentTask,
            secondary: restore.secondaryTask)
        let observed = device.observedDevice(for: port)
        let modelIdentifier = observed?.modelIdentifier
            ?? activeTask?.target.productType
        let display = usbLinkSpeed.displaySnapshot(
            attemptID: activeTask?.attemptID,
            canonicalECID: activeTask?.target.canonicalHex,
            modelIdentifier: modelIdentifier)
        return PortRailChannelLineProjection.line(for: .init(
            hasSelectedPort: true,
            hasDevice: observed != nil,
            speedText: display.speedText,
            usedHighSpeedChannel: display.usedHighSpeedChannel,
            topologyText: display.topologyText,
            verifiedModelText: display.verifiedModelText,
            isAvailableHighSpeedModel: display.isAvailableHighSpeedModel == true,
            isWarning: display.isWarning == true))
    }

    private var selectedPortChannelStatusLine: some View {
        Text(L10n.t(selectedPortChannelStatusText))
            .font(MRAFont.label(10))
            .foregroundStyle(visual.textTertiary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 3)
            .frame(minHeight: 18)
            .help(L10n.t(selectedPortChannelStatusText))
            .accessibilityIdentifier("workbench-rail-channel-status")
    }

    private func sectionHeading(_ title: String, detail: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(L10n.t(title))
                .font(MRAFont.label(MRAFont.labelSize))
                .tracking(0.35)
                .foregroundStyle(visual.textSecondary)
            Spacer(minLength: 4)
            if let detail {
                Text(detail)
                    .font(MRAFont.label(10))
                    .foregroundStyle(visual.textTertiary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// R11.32A5（Track 3）：本口高速通道微状态的唯一取数路径。
    ///
    /// - 运行态：按「本口活跃任务 attemptID + 该任务冻结 ECID + 目标机型」向
    ///   Track 1 只读快照中心要实时快照；
    /// - 空闲态：只查询「本口观察机型」的已验证高速基准，用于低调指示点；
    /// - 全程不兜底全局任务或别的端口快照，避免跨口串台。
    private func railHighSpeedState(
        for port: LiveHostPort
    ) -> PortRailHighSpeedState {
        let activeTask = PortQuickRestoreTaskSelection.activeTask(
            selectedPortKey: port.id,
            primary: restore.currentTask,
            secondary: restore.secondaryTask)
        let observed = device.observedDevice(for: port)
        let modelIdentifier = observed?.modelIdentifier
            ?? activeTask?.target.productType
        let display = usbLinkSpeed.displaySnapshot(
            attemptID: activeTask?.attemptID,
            canonicalECID: activeTask?.target.canonicalHex,
            modelIdentifier: modelIdentifier)
        let availability = usbLinkSpeed.availabilitySnapshot(
            modelIdentifier: modelIdentifier)
        let input = PortRailHighSpeedInput(
            portKey: port.id,
            hasActiveRestore: activeTask != nil,
            activeAttemptID: activeTask?.attemptID,
            activeCanonicalECID: activeTask?.target.canonicalHex,
            snapshotAttemptID: display.attemptID,
            snapshotCanonicalECID: display.canonicalECID,
            snapshotSpeedText: display.speedText,
            snapshotUsedHighSpeedChannel: display.usedHighSpeedChannel,
            snapshotIsWarning: display.isWarning == true,
            isVerifiedHighSpeedModel:
                availability.isAvailableHighSpeedModel == true,
            isDeviceConnected: observed != nil)
        return PortRailHighSpeedResolver.state(for: input)
    }

    private func minimalPortRow(_ port: LiveHostPort) -> some View {
        let selected = device.selectedLiveKey == port.id
        let projection = panorama.mainPortProjection(for: port)
        let presentation = MRAPortPresentation(
            device: device,
            port: port,
            projection: projection,
            runStatusText: portRunStatus(port)
        )
        return MinimalPortRowView(
            presentation: presentation,
            selected: selected,
            enabled: device.canChangePortSelection,
            highlighted: device.brieflyHighlightedPortKeys.contains(port.id),
            pendingReview: device.portArbitrationPendingReview.contains(port.id),
            visual: visual,
            tokens: tokens,
            increaseContrast: increaseContrast,
            reduceMotion: reduceMotion,
            parallaxEnabled: parallaxEnabled,
            advanced3DEnabled: advanced3DEnabled,
            edgeGlowStrength: edgeGlowStrength,
            highSpeed: railHighSpeedState(for: port),
            action: { onSelectPort(port) }
        )
        .accessibilityIdentifier("workbench-port-\(port.id)")
        .contextMenu {
            Button(L10n.t("重命名接口…")) {
                renamePort(port)
            }
            Button(L10n.t("还原默认命名")) {
                device.resetPortName(port)
            }
            Divider()
            Button(L10n.t("设为启动默认接口")) {
                device.setStartupDefaultPort(port)
            }
        }
    }

    private func renamePort(_ port: LiveHostPort) {
        // R11.32A4（Track 3）：非阻塞 sheet；关窗/取消零改名。
        WorkbenchPortRenameConfirmation.present(
            currentName: device.label(for: port)
        ) { newName in
            guard let newName else { return }
            device.renamePort(port, to: newName)
        }
    }

    private func telemetryRow(
        _ label: String,
        _ rawValue: String?,
        emphasized: Bool = false
    ) -> some View {
        let trimmed = rawValue?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let missing = trimmed.isEmpty
        let value = missing ? L10n.t("未获取") : trimmed
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(MRAFont.label(10.5))
                .foregroundStyle(visual.textTertiary)
                .frame(width: 66, alignment: .leading)
                .lineLimit(1)
            Text(value)
                .font(MRAFont.mono(MRAFont.monoSmallSize))
                .foregroundStyle(
                    missing
                        ? visual.textTertiary
                        : (emphasized
                            ? visual.textPrimary
                            : visual.textSecondary)
                )
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 21)
        .accessibilityElement(children: .combine)
    }

    private func detailCalibrationText(for port: LiveHostPort) -> String {
        if let entry = device.selectedCalibration {
            return "\(entry.physicalPort) · \(entry.controller ?? port.controller)"
        }
        if let built = device.uniquelyMappedBuiltInSlot(for: port) {
            return "\(built.slot) · \(L10n.localizedPortName(built.displayLabel))"
        }
        return device.builtInSlotSummary
    }

    @ViewBuilder
    private var executionFeedback: some View {
        if restoreWriteProgressText() != nil {
            // R11.31.7（P1-3）：接管行按 1 秒时间轴刷新耗时；任务结束/切端口后
            // 分支立即撤除，1 秒时间轴随视图销毁停止唤醒。
            RestoreSidebarWriteProgressTicker(text: restoreWriteProgressText) { text in
                restoreWriteProgressRow(text)
            }
        } else if let restoreSuccessFeedback {
            // R11.31.1（A3）：成功终态优先于刷机前残留的橙色 DFU 警告；
            // 只接管展示，不改设备反馈本身，切到别的端口立即恢复原样。
            restoreSuccessFeedbackRow(restoreSuccessFeedback)
        } else {
            deviceExecutionFeedback
        }
    }

    /// R11.31.1（A3）：绿色单行「✓ 上次恢复成功 · 详情」。详情入口打开
    /// 「固件与恢复」页，不写入/删除任何历史记录。
    private func restoreSuccessFeedbackRow(
        _ feedback: RestoreSidebarSuccessFeedback
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: workbenchFontScale.fontSize(10.5), weight: .semibold))
                .foregroundStyle(visual.stateSuccess)
            Text(L10n.t(feedback.titleText))
                .font(MRAFont.label(MRAFont.labelSize))
                .foregroundStyle(visual.stateSuccess)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 2)
            Button(L10n.t("详情")) { onOpenRestore() }
                .buttonStyle(.link)
                .font(.system(size: workbenchFontScale.fontSize(10.5), weight: .medium))
        }
        .padding(.horizontal, 3)
        .frame(minHeight: 23)
        .accessibilityIdentifier("workbench-restore-success-feedback")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(feedback.lineText))
    }

    /// R11.30（P1-2）：恢复写入中接管行——青色指示点压掉「DFU 已断开」误报，
    /// 不改 `DeviceControlModel.clearStaleDFUConfirmationIfNeeded` 的任何行为。
    private func restoreWriteProgressRow(_ text: String) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(visual.telemetryCyan)
                .frame(width: 6, height: 6)
            Text(L10n.t(text))
                .font(MRAFont.label(MRAFont.labelSize))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 2)
            // R11.32A（A1-6）：中性次要灰色、非交互静态标签「仅监视」，
            // 不再用蓝色链接色与「接管」动作词误导点击。
            Text(L10n.t("仅监视"))
                .font(.system(size: workbenchFontScale.fontSize(9.5), weight: .medium))
                .foregroundStyle(visual.textTertiary)
                .allowsHitTesting(false)
                .accessibilityIdentifier("workbench-observe-only-label")
        }
        .padding(.horizontal, 3)
        .frame(minHeight: 23)
        .accessibilityIdentifier("workbench-restore-write-progress")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(L10n.t(text)))
    }

    private var deviceExecutionFeedback: some View {
        HStack(spacing: 6) {
            Image(systemName: feedbackSymbol)
                .font(.system(size: workbenchFontScale.fontSize(10), weight: .semibold))
                .foregroundStyle(feedbackTone)
            Text(L10n.t(device.feedback.title))
                .font(MRAFont.label(MRAFont.labelSize))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(1)
            Text(L10n.t(device.feedback.detail))
                .font(MRAFont.label(11))
                .foregroundStyle(visual.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 2)
            if !device.lastActionLog.isEmpty
                || !device.feedback.detail.isEmpty {
                Button(L10n.t("详情")) {
                    feedbackDetailsPresented.toggle()
                }
                .buttonStyle(.link)
                .font(.system(size: workbenchFontScale.fontSize(10.5), weight: .medium))
                .popover(
                    isPresented: $feedbackDetailsPresented,
                    arrowEdge: .bottom
                ) {
                    VStack(spacing: 0) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 9) {
                                Text(L10n.t(device.feedback.title))
                                    .font(.system(size: workbenchFontScale.fontSize(11.5), weight: .semibold))
                                if !device.feedback.detail.isEmpty {
                                    Text(L10n.t(device.feedback.detail))
                                        .font(.system(size: workbenchFontScale.fontSize(10.5)))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                                if !device.lastActionLog.isEmpty {
                                    Divider()
                                    Text(device.lastActionLog)
                                        .font(.system(size: 10, design: .monospaced))
                                        .textSelection(.enabled)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                        }
                        Divider()
                        HStack(spacing: 8) {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(
                                    device.lastActionLog, forType: .string)
                                actionLogCopied = true
                                DispatchQueue.main.asyncAfter(
                                    deadline: .now() + 1.6
                                ) {
                                    actionLogCopied = false
                                }
                            } label: {
                                Label(
                                    L10n.t(actionLogCopied
                                        ? "已复制"
                                        : "复制日志"),
                                    systemImage: actionLogCopied
                                        ? "checkmark"
                                        : "doc.on.doc")
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: workbenchFontScale.fontSize(10.5), weight: .medium))
                            .disabled(device.lastActionLog.isEmpty)
                            .accessibilityIdentifier(
                                "workbench-copy-action-log")
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                    .frame(minWidth: 430, minHeight: 160, maxHeight: 330)
                }
            }
        }
        .padding(.horizontal, 3)
        .frame(minHeight: 23)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(device.feedback.title)，\(device.feedback.detail)"
        )
    }

    private var feedbackTone: Color {
        switch device.feedback.tone {
        case .neutral: return visual.textTertiary
        case .working: return visual.accentPrimary
        case .success: return visual.stateSuccess
        case .warning, .failure: return visual.stateDFU
        }
    }

    private var feedbackSymbol: String {
        switch device.feedback.tone {
        case .neutral: return "circle"
        case .working: return "hourglass"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .failure: return "xmark.octagon.fill"
        }
    }
}

/// UI-1 纯展示：物理端口在左栏的四种真实状态。
private enum MRAPortState {
    case dfu
    case recovery
    case normal
    case unknownMode
    case noDevice
    /// R11.32A3（P1-5）：尚未完成观察 / 观察受阻是两种独立展示态，
    /// 绝不与「未连接（noDevice）」混为一谈。
    case notStarted
    case degraded

    init(observation: DeviceObservationPresentation) {
        switch observation.phase {
        case .notStarted:
            self = .notStarted
        case .failed:
            self = .degraded
        case .live(let mode):
            switch mode {
            case .dfu, .portDFU: self = .dfu
            case .recovery: self = .recovery
            case .connected, .connectedDebugUSB: self = .normal
            case .unknown: self = .unknownMode
            case .disconnected: self = .noDevice
            }
        }
    }

    func tone(in visual: MRAVisualTokens) -> Color {
        switch self {
        case .dfu: return visual.stateDFU
        case .recovery: return visual.accentPrimary
        case .normal: return visual.stateSuccess
        case .degraded: return visual.stateDFU
        case .unknownMode, .noDevice, .notStarted:
            return visual.stateNeutral
        }
    }
}

// MARK: - R11.32A5（Track 3）左栏接口行高速通道微状态
//
// 左栏行严格保持 44pt / 58pt 两档固定行高：只用「紧凑指示点 / 微标签 +
// 完整可访问标签」表达本口状态，绝不把快照跨口串用。数据只来自 Track 1
// `USBLinkSpeedCenter` 按「attemptID + 冻结 ECID + 机型」绑定的只读快照；
// 本文件不读 IOKit、不写历史、不晋级机型。

/// 左栏某口的高速通道微状态（四态，与合同第四节第 1 条一致）。
enum PortRailHighSpeedState: Equatable {
    /// 未验证机型 / 空闲 / 通道类型未确认：零噪音。
    case none
    /// 本口正在高速刷机：绿色微标签「高速 · 10G」。
    case highSpeedRestore(speedCode: String)
    /// 本口正在普通速率刷机：中性微标签「正常 · 480M」。
    case normalSpeedRestore(speedCode: String)
    /// 接上的机型命中本机实测高速基准：低调指示点。
    case verifiedModelAvailable

    var microLabel: String? {
        switch self {
        case .none, .verifiedModelAvailable: return nil
        case .highSpeedRestore(let code): return "高速 · " + code
        case .normalSpeedRestore(let code): return "正常 · " + code
        }
    }

    var isHighSpeed: Bool {
        if case .highSpeedRestore = self { return true }
        return false
    }

    var showsVerifiedModelDot: Bool {
        if case .verifiedModelAvailable = self { return true }
        return false
    }

    /// 完整可访问标签：行整体 accessibilityLabel 会拼接这段文案。
    var accessibilityText: String? {
        switch self {
        case .none: return nil
        case .highSpeedRestore(let code):
            return "本口高速通道 · \(code) 协商速率"
        case .normalSpeedRestore(let code):
            return "本口正常刷机 · \(code) 协商速率"
        case .verifiedModelAvailable:
            return "本机型曾实测高速通道"
        }
    }
}

/// 左栏纯输入：一条只读快照 + 本口活跃任务的冻结绑定。
struct PortRailHighSpeedInput: Equatable {
    let portKey: String
    let hasActiveRestore: Bool
    let activeAttemptID: UUID?
    let activeCanonicalECID: String?
    let snapshotAttemptID: UUID?
    let snapshotCanonicalECID: String?
    let snapshotSpeedText: String?
    let snapshotUsedHighSpeedChannel: Bool?
    let snapshotIsWarning: Bool
    let isVerifiedHighSpeedModel: Bool
    let isDeviceConnected: Bool
}

/// 左栏微状态唯一判定：纯函数、零副作用，便于直接断言「不跨口串台」。
enum PortRailHighSpeedResolver {
    static func state(
        for input: PortRailHighSpeedInput?
    ) -> PortRailHighSpeedState {
        guard let input,
              !input.portKey.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty else {
            return .none
        }
        if input.hasActiveRestore {
            // 串台护栏：快照必须同时绑定「本口活跃任务 attemptID」与
            // 「本任务冻结 ECID」，任一不一致都不亮灯、不显示速率。
            guard let activeAttempt = input.activeAttemptID,
                  input.snapshotAttemptID == activeAttempt,
                  !input.snapshotIsWarning,
                  let activeECID = normalizedECID(input.activeCanonicalECID),
                  let snapshotECID = normalizedECID(input.snapshotCanonicalECID),
                  activeECID == snapshotECID,
                  let speedCode = speedCode(input.snapshotSpeedText) else {
                return .none
            }
            switch input.snapshotUsedHighSpeedChannel {
            case .some(true):
                return .highSpeedRestore(speedCode: speedCode)
            case .some(false):
                return .normalSpeedRestore(speedCode: speedCode)
            case .none:
                // 通道类型未确认：零噪音，绝不猜高速。
                return .none
            }
        }
        guard input.isDeviceConnected, input.isVerifiedHighSpeedModel else {
            return .none
        }
        return .verifiedModelAvailable
    }

    /// 「10 Gb/s」→「10G」；「480 Mb/s」→「480M」；纯 bps 数值按已知档位映射。
    static func speedCode(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.allSatisfy({ $0.isNumber }) {
            switch text {
            case "480000000": return "480M"
            case "5000000000": return "5G"
            case "10000000000": return "10G"
            case "20000000000": return "20G"
            case "1500000": return "1.5M"
            case "12000000": return "12M"
            default: return nil
            }
        }
        text = text.replacingOccurrences(of: " ", with: "")
        for suffix in ["b/s", "bps", "B/s"] where text.hasSuffix(suffix) {
            text = String(text.dropLast(suffix.count))
            break
        }
        guard !text.isEmpty else { return nil }
        return text.uppercased()
    }

    /// ECID 归一化：去空白、统一大写、去 `0x` 前缀与 `<CPID>-<ECID>` 连字符；
    /// 空串返回 nil。绝不把「同一台机器的不同书写形式」误判成串口。
    static func normalizedECID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        value = value.uppercased()
        if value.hasPrefix("0X") { value.removeFirst(2) }
        value = value.replacingOccurrences(of: "-", with: "")
        return value.isEmpty ? nil : value
    }
}

/// UI-1 纯展示：只读取既有设备观察结果的端口行文案。
@MainActor
private struct MRAPortPresentation {
    let portKey: String
    let title: String
    let detail: String
    let detail2: String?
    /// R11.32A（A1-4）：本口微状态（如「恢复中 16%」「DFU · 就绪」）。
    let runStatusText: String?
    let state: MRAPortState

    init(
        device: DeviceControlModel,
        port: LiveHostPort,
        projection: MainPortUSBProjection?,
        runStatusText: String? = nil
    ) {
        self.portKey = port.id
        self.runStatusText = runStatusText
        let name = L10n.localizedPortName(device.label(for: port))
        if let slot = device.uniquelyMappedBuiltInSlot(for: port)?.slot {
            title = "\(slot) · \(name)"
        } else {
            title = name
        }
        let observation = device.observationPresentation(for: port)
        let observed = device.observedDevice(for: port)
        state = MRAPortState(observation: observation)
        detail = L10n.t(device.compactRowStatus(
            for: port,
            sharedUSB: projection))
        if let observed {
            let modelLine = PortCardFormatter.modelAndANumber(
                model: observed.modelIdentifier,
                aNumber: RepairCodeCatalog.aNumber(
                    cpid: observed.chipID, bdid: observed.boardID))
            let identity = PortCardFormatter.identityLine(
                ecid: observed.ecid, chipID: observed.chipID,
                boardID: observed.boardID)
            detail2 = [identity, modelLine]
                .filter { !$0.isEmpty }.joined(separator: " · ")
        } else {
            detail2 = nil
        }
    }
}

/// UI-1 纯展示：顶部药丸的槽位、真实状态与颜色。
private struct MRAPillInfo {
    let slot: String
    let name: String
    let stateText: String
    let tone: Color
}

// MARK: - R11.32A5（Track 3）主页「最近刷机 / 诊断记录」完整来源
//
// 旧实现只取 `currentTask ?? lastCompletedTaskSnapshot`，主/次/深诊三者
// 无法同时选择。这里把来源选择抽成纯数据：主任务、次任务、深度诊断各一条，
// 合并去重后再由视图渲染；通道文案复用唯一投影。

/// 最近记录来源（主任务 / 次任务 / 深度诊断）。
enum Track3RecentRecordSource: String, CaseIterable, Equatable, Identifiable {
    case primaryTask
    case secondaryTask
    case deepDiagnosis

    var id: String { rawValue }

    var title: String {
        switch self {
        case .primaryTask: return "主任务"
        case .secondaryTask: return "次任务"
        case .deepDiagnosis: return "深度诊断"
        }
    }

    var accessibilityIdentifier: String {
        "workbench-recent-source-" + rawValue
    }
}

/// 单条最近记录的纯展示描述；视图负责从模型对象映射，测试可直接构造。
struct Track3RecentRecordDescriptor: Equatable, Identifiable {
    let source: Track3RecentRecordSource
    let identity: String
    let summaryText: String
    let outcome: RestoreOutcome?
    let timestampText: String?
    /// R11.32A5（Track 3）：已记录 / 实时的通道投影；`.hidden` 表示未记录。
    let channel: HighSpeedChannelPresentation
    let hasPhaseFold: Bool
    let attemptID: UUID?

    var id: String { source.rawValue + "|" + identity }
}

/// 合并后的展示项：来源选择与顺序由 `Track3RecentRecordComposer` 决定。
struct Track3RecentRecordEntry: Equatable, Identifiable, Hashable {
    let descriptor: Track3RecentRecordDescriptor
    /// R11.32A8（Track 2）：该条失败记录命中的硬件卡点短结论（1 行）。
    /// 默认 `nil`，既有构造与去重/相等语义完全不变。
    var hardwareHintText: String? = nil

    var id: String { descriptor.id }
    var source: Track3RecentRecordSource { descriptor.source }
    var summaryText: String { descriptor.summaryText }
    var outcome: RestoreOutcome? { descriptor.outcome }
    var timestampText: String? { descriptor.timestampText }
    var channel: HighSpeedChannelPresentation { descriptor.channel }
    var channelText: String? { descriptor.channel.displayText }
    var channelDetailText: String? { descriptor.channel.detailText }
    var hasPhaseFold: Bool { descriptor.hasPhaseFold }
    var attemptID: UUID? { descriptor.attemptID }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.descriptor == rhs.descriptor
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(descriptor.id)
    }
}

enum Track3RecentRecordComposer {
    static let maximumEntryCount = 3

    /// 合并三个来源（主任务 → 次任务 → 深诊），按 identity 去重，最多 3 条。
    static func entries(
        primary: Track3RecentRecordDescriptor?,
        secondary: Track3RecentRecordDescriptor?,
        deepDiagnosis: Track3RecentRecordDescriptor?,
        limit: Int = maximumEntryCount
    ) -> [Track3RecentRecordEntry] {
        var result: [Track3RecentRecordEntry] = []
        for candidate in [primary, secondary, deepDiagnosis] {
            guard let candidate else { continue }
            let duplicated = result.contains {
                $0.descriptor.identity == candidate.identity
                    && $0.source == candidate.source
            }
            guard !duplicated else { continue }
            result.append(Track3RecentRecordEntry(descriptor: candidate))
        }
        guard limit > 0 else { return [] }
        return Array(result.prefix(limit))
    }

    /// 来源选择：偏好项仍存在则沿用，否则回落到第一条（绝不空选）。
    static func resolvedSource(
        preferred: Track3RecentRecordSource?,
        entries: [Track3RecentRecordEntry]
    ) -> Track3RecentRecordSource? {
        if let preferred,
           entries.contains(where: { $0.source == preferred }) {
            return preferred
        }
        return entries.first?.source
    }

    /// 有序可用来源（用于来源切换 chip；只列真实存在的来源）。
    static func availableSources(
        entries: [Track3RecentRecordEntry]
    ) -> [Track3RecentRecordSource] {
        Track3RecentRecordSource.allCases.filter { source in
            entries.contains { $0.source == source }
        }
    }
}

private struct MinimalPortRowView: View {
    let presentation: MRAPortPresentation
    let selected: Bool
    let enabled: Bool
    let highlighted: Bool
    /// R11.32A（A1-2）：USB/HPM 采样重叠或逆序时保留设备并标「待核对」，
    /// 绝不凭 HPM 返回时间把已枚举设备清掉。
    let pendingReview: Bool
    let visual: MRAVisualTokens
    let tokens: WorkbenchMotionTokens
    let increaseContrast: Bool
    let reduceMotion: Bool
    let parallaxEnabled: Bool
    let advanced3DEnabled: Bool
    let edgeGlowStrength: Double
    /// R11.32A5（Track 3）：本口高速通道微状态（严格只属于本口，不跨口）。
    let highSpeed: PortRailHighSpeedState
    let action: () -> Void

    @State private var hovered = false
    @State private var hoverLocation: CGPoint?
    @State private var rowSize: CGSize = .zero

    private var stateColor: Color {
        presentation.state.tone(in: visual)
    }

    private var pointerEffectsEnabled: Bool {
        !reduceMotion && (parallaxEnabled || advanced3DEnabled)
    }

    private var normalizedHoverPoint: UnitPoint? {
        guard
            pointerEffectsEnabled,
            let hoverLocation,
            rowSize.width > 0,
            rowSize.height > 0
        else {
            return nil
        }
        return UnitPoint(
            x: min(1, max(0, hoverLocation.x / rowSize.width)),
            y: min(1, max(0, hoverLocation.y / rowSize.height)))
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(selected ? visual.accentPrimary : .clear)
                    .frame(width: 2.5, height: 26)

                ZStack {
                    Circle()
                        .fill(stateColor.opacity(0.16))
                        .frame(width: 12, height: 12)
                    Circle()
                        .fill(stateColor)
                        .frame(width: 6, height: 6)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(presentation.title)
                        .font(MRAFont.title(12.5))
                        .foregroundStyle(
                            enabled
                                ? visual.textPrimary
                                : visual.textTertiary
                        )
                        .lineLimit(1)
                        .minimumScaleFactor(0.86)

                    Text(presentation.detail)
                        .font(MRAFont.label(10.5))
                        .foregroundStyle(
                            enabled
                                ? visual.textSecondary
                                : visual.textTertiary
                        )
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    if let third = presentation.detail2 {
                        Text(third)
                            .font(MRAFont.mono(9.5))
                            .foregroundStyle(visual.textTertiary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }

                Spacer(minLength: 2)

                // R11.32A5（Track 3）：本口高速通道微状态——绿色「高速 · 10G」/
                // 中性「正常 · 480M」/ 已验证机型低调指示点；未验证或空闲零噪音。
                // 行高固定 44/58pt：这里只放 18pt 高胶囊或 4pt 圆点，不撑高。
                if let micro = PortRailMicroBadgeProjection.text(for: highSpeed) {
                    Text(L10n.t(micro))
                        .font(MRAFont.label(9.2))
                        .foregroundStyle(highSpeed.isHighSpeed
                            ? visual.stateSuccess
                            : visual.textTertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .padding(.horizontal, 5)
                        .frame(height: 18)
                        .background(
                            (highSpeed.isHighSpeed
                                ? visual.stateSuccess
                                : visual.textTertiary).opacity(0.12),
                            in: Capsule())
                        .accessibilityIdentifier(
                            "port-rail-highspeed-\(presentation.portKey)")
                        .accessibilityLabel(Text(L10n.t(
                            highSpeed.accessibilityText ?? micro)))
                } else if highSpeed.showsVerifiedModelDot {
                    Circle()
                        .fill(visual.stateSuccess.opacity(0.6))
                        .frame(width: 4, height: 4)
                        .padding(.horizontal, 2)
                        .help(L10n.t("本机型曾实测高速通道"))
                        .accessibilityIdentifier(
                            "port-rail-highspeed-dot-\(presentation.portKey)")
                        .accessibilityLabel(Text(L10n.t(
                            highSpeed.accessibilityText ?? "本机型曾实测高速通道")))
                }

                if let runStatus = presentation.runStatusText {
                    Text(runStatus)
                        .font(MRAFont.label(9.2))
                        .foregroundStyle(visual.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .padding(.horizontal, 5)
                        .frame(height: 18)
                        .background(
                            visual.textPrimary.opacity(0.06),
                            in: Capsule())
                        .accessibilityIdentifier(
                            "port-rail-run-status-\(presentation.portKey)")
                }

                if pendingReview {
                    Text(L10n.t("待核对"))
                        .font(MRAFont.label(9.2))
                        .foregroundStyle(visual.stateDFU)
                        .lineLimit(1)
                        .padding(.horizontal, 5)
                        .frame(height: 18)
                        .background(
                            visual.stateDFU.opacity(0.12),
                            in: Capsule())
                        .help(L10n.t(
                            "HPM 与 USB 采样重叠或逆序返回，设备保留但状态待核对；通道灯已降级为未知。"))
                        .accessibilityIdentifier(
                            "port-rail-pending-review-\(presentation.portKey)")
                }

                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(visual.accentPrimary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 7)
            .frame(height: presentation.detail2 == nil ? 44 : 58)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        selected
                            ? visual.surfaceSubtle
                            : (
                                hovered
                                    ? visual.textPrimary.opacity(0.035)
                                    : .clear
                            )
                    )
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        selected
                            ? visual.hairlineStrong
                            : (
                                highlighted
                                    ? visual.hairline
                                    : .clear
                            ),
                        lineWidth: increaseContrast ? 1 : 1
                    )
            }
            .overlay {
                if parallaxEnabled,
                   let point = normalizedHoverPoint {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(
                            RadialGradient(
                                colors: [
                                    visual.accentPrimary.opacity(
                                        increaseContrast ? 0.075 : 0.05),
                                    .clear
                                ],
                                center: point,
                                startRadius: 0,
                                endRadius: max(rowSize.width, rowSize.height) * 0.46
                            )
                        )
                        .allowsHitTesting(false)
                }
            }
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear {
                            rowSize = proxy.size
                        }
                        .onChange(of: proxy.size) { _, size in
                            rowSize = size
                        }
                }
            }
            .rotation3DEffect(
                .degrees(advanced3DEnabled ? hoverTiltX : 0),
                axis: (x: 1, y: 0, z: 0),
                perspective: 0.08
            )
            .rotation3DEffect(
                .degrees(advanced3DEnabled ? hoverTiltY : 0),
                axis: (x: 0, y: 1, z: 0),
                perspective: 0.08
            )
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(WorkbenchPressButtonStyle(tokens: tokens, enabled: enabled))
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.58)
        .onContinuousHover { phase in
            withAnimation(.easeOut(duration: tokens.hover)) {
                switch phase {
                case .active(let location):
                    hovered = true
                    hoverLocation = pointerEffectsEnabled ? location : nil
                case .ended:
                    hovered = false
                    hoverLocation = nil
                }
            }
        }
        .accessibilityLabel(rowAccessibilityLabel)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    /// R11.32A5（Track 3）：行完整可访问标签 = 原有标题/详情 + 本口高速通道状态。
    private var rowAccessibilityLabel: String {
        var text = "\(presentation.title)，\(presentation.detail)"
        if let highSpeedAccessibility = highSpeed.accessibilityText {
            text += "，" + highSpeedAccessibility
        }
        return text
    }

    private var hoverTiltX: Double {
        guard let point = normalizedHoverPoint else { return 0 }
        return (0.5 - Double(point.y)) * 1.6
    }

    private var hoverTiltY: Double {
        guard let point = normalizedHoverPoint else { return 0 }
        return (Double(point.x) - 0.5) * 1.4
    }
}

/// UI-1 左栏核心控制按钮。
///
/// 保留 `WorkbenchCoreButton` 的全部交互契约（每动作独立 busy、hover、键盘
/// 焦点环、disabled 三态、minimumScaleFactor、减少透明度/增强对比），但主按钮
/// 使用 V2 的实色 `accentPrimary`。不修改 `WorkbenchDesignSystem.swift`。
private struct MRASidebarActionButton: View {
    enum Role {
        case primary
        case secondary
    }

    let title: String
    let symbol: String
    let role: Role
    let enabled: Bool
    let busy: Bool
    let visual: MRAVisualTokens
    let tokens: WorkbenchMotionTokens
    let reduceTransparency: Bool
    let increaseContrast: Bool
    let action: () -> Void

    @State private var hovered = false
    @FocusState private var focused: Bool

    private var height: CGFloat { role == .primary ? 38 : 42 }

    private var foreground: Color {
        guard enabled else { return visual.textTertiary }
        // R11.29: the primary「进入 DFU」is a solid accent button now, so its
        // label must be legible on the accent fill in both themes.
        return role == .primary ? .white : visual.textPrimary
    }

    private var background: Color {
        guard enabled else {
            return visual.surfaceSubtle.opacity(
                reduceTransparency ? 1 : 0.55)
        }
        switch role {
        case .primary:
            // R11.29: solid primary fill so it clearly outranks 重启设备/恢复模式.
            return hovered
                ? visual.accentPrimary.opacity(0.92)
                : visual.accentPrimary
        case .secondary:
            return hovered
                ? visual.textPrimary.opacity(0.07)
                : visual.surfaceSubtle
        }
    }

    private var border: Color {
        guard enabled else { return visual.hairline }
        if focused {
            return role == .primary
                ? visual.accentText.opacity(0.9)
                : visual.hairlineStrong
        }
        switch role {
        case .primary:
            return visual.accentPrimary.opacity(0.45)
        case .secondary:
            return hovered ? visual.hairlineStrong : visual.hairline
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if busy {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 15)
                } else {
                    Image(systemName: symbol)
                        .font(.system(
                            size: role == .primary ? 12 : 11.5,
                            weight: .semibold))
                        .frame(width: 15)
                }
                Text(title)
                    .font(.system(
                        size: role == .primary ? 12 : 11.5,
                        weight: .semibold))
                    .lineLimit(role == .primary ? 1 : 2)
                    .minimumScaleFactor(0.88)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(
                background,
                in: RoundedRectangle(
                    cornerRadius: role == .primary ? 10 : 8,
                    style: .continuous)
            )
            .overlay {
                RoundedRectangle(
                    cornerRadius: role == .primary ? 10 : 8,
                    style: .continuous
                )
                .strokeBorder(
                    border,
                    lineWidth: increaseContrast
                        ? 1.2
                        : (focused ? 2 : 1)
                )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchPressButtonStyle(tokens: tokens, enabled: enabled))
        .focused($focused)
        .disabled(!enabled)
        .onHover { hovering in
            var transaction = Transaction()
            transaction.animation = .easeOut(duration: tokens.hover)
            withTransaction(transaction) {
                hovered = hovering
            }
        }
        .accessibilityLabel(title)
    }
}

/// UI-1 左栏底部低调状态灯。保留可点进入设置、help 与无障碍语义。
private struct MRASidebarLamp: View {
    let title: String
    let state: String
    let tone: WorkbenchStatusTone
    let detail: String
    let visual: MRAVisualTokens
    let action: () -> Void

    @State private var hovered = false

    private var color: Color {
        switch tone {
        case .positive: return visual.stateSuccess
        case .caution: return visual.stateDFU
        case .negative: return visual.stateError
        case .neutral: return visual.stateNeutral
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(color)
                    .frame(width: 5, height: 5)
                Text(L10n.t("\(title)：\(state)"))
                    .font(MRAFont.label(10.5))
                    .foregroundStyle(visual.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .padding(.horizontal, 7)
            .frame(maxWidth: .infinity)
            .frame(height: 24)
            .background(
                hovered ? color.opacity(0.06) : Color.clear,
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                hovered = hovering
            }
        }
        .help(detail)
        .accessibilityLabel(L10n.t("\(title)状态：\(state)"))
        .accessibilityHint(L10n.t(detail))
    }
}

private struct MinimalWorkspaceStage: View {
    @EnvironmentObject private var language: LanguageStore
    @EnvironmentObject private var device: DeviceControlModel
    @EnvironmentObject private var restore: RestoreWorkspaceModel
    @EnvironmentObject private var capture: CaptureModel
    @EnvironmentObject private var previewSettings: LogPreviewSettings

    @ObservedObject var panorama: PanoramaViewModel
    @ObservedObject var observation: PortDeviceWorkspaceModel
    /// R11.31.20（C2-UI）：父层唯一 USB 热插拔监事的结构化移除事实（只读）。
    @ObservedObject var usbHotplugMonitor: USBHotplugMonitor

    @Binding var activeTab: PrimaryWorkspaceTab
    let compact: Bool
    /// R11.24：仅端口与设备页使用的字号缩放级别。
    let portDeviceZoom: PortDeviceZoom
    let palette: WorkbenchPalette
    let visual: MRAVisualTokens
    let tokens: WorkbenchMotionTokens
    let reduceTransparency: Bool
    let increaseContrast: Bool
    let reduceMotion: Bool
    @Binding var autoNavigationPaused: Bool
    @Binding var contextCue: DFUAutomaticCue?
    @Binding var restoreNavigationPortID: String?
    @ObservedObject var navigation: WorkbenchNavigationState
    let navigateToRestore: (String) -> Void
    let onOpenPortCalibration: () -> Void
    /// R11.30（P0-2/P0-3）：主页「固件与快速恢复」快捷卡动作（父层持有确认层）。
    let quickRestoreActions: QuickRestoreActions
    /// R11.32A8（Track 2）：确认撤销的可操作提示（父层唯一状态）与两个动作。
    let quickRestoreRevocationNotice: QuickRestoreRevocationReason?
    let onRefreshQuickRestoreTargets: () -> Void
    let onDismissQuickRestoreRevocationNotice: () -> Void

    @State private var showTreeForSimpleDensity = false

    /// P2-B：把"查看中的物理端口"映射到 Restore 目标（只读），用于第二台设备的草稿准备区。
    private var viewedRestoreTarget: RestoreTarget? {
        if let taskID = navigation.viewedTaskID,
           taskID == restore.currentTask?.id {
            return nil // 查看任务 A：主工作区恢复 A 的实时详情
        }
        let liveID = navigation.viewedPortKey
            ?? device.selectedLiveKey
        guard !liveID.isEmpty,
              let port = device.orderedDisplayPorts.first(where: { $0.id == liveID }),
              let observed = device.observedDevice(for: port),
              let portKey = device.observedPortKey(for: observed) else {
            return nil
        }
        // 端口归属必须唯一且连接代际一致；歧义时宁可不显示 B 的准备区，
        // 也不猜测设备身份（P2-B 要求 4）。
        let observedECID = observed.ecid ?? ""
        let inventory = restore.navigationTargetInventory
        let candidates = inventory.filter {
            $0.portKey == portKey
                && $0.canonicalHex.caseInsensitiveCompare(observedECID) == .orderedSame
        }
        if candidates.count == 1, let only = candidates.first {
            // 正常心跳可能刷新 connectionGeneration；查看目标仍可显示，
            // 由草稿状态机决定是否需要重新核验。ECID 必须与当前观察一致。
            return only
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            workspaceHeader

            Rectangle()
                .fill(
                    increaseContrast
                        ? visual.hairlineStrong
                        : visual.hairline
                )
                .frame(height: visual.dividerThickness)

            if activeTab == .device {
                deviceTelemetryBar
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(visual.surfaceSubtle.opacity(0.55))
                Rectangle().fill(visual.hairline).frame(height: 1)
            }

            if let contextCue {
                DFUContextCueView(
                    message: contextCue.message,
                    palette: palette,
                    visual: visual,
                    reduceTransparency: reduceTransparency,
                    increaseContrast: increaseContrast,
                    open: { navigateToRestore(contextCue.portID) },
                    dismiss: { self.contextCue = nil }
                )
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }

            workspaceContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(visual.canvasPrimary)
        // R11.30（P0-2）：恢复任务启动不再自动切到「固件与恢复」页；
        // 主页原地展示进度与接管状态，用户可自行点「查看详细恢复页」。
    }

    private var deviceTelemetryBar: some View {
        let live = device.selectedLivePort
        let link = live?.link
        let speed = link?.dataRateDescription
            ?? link?.linkRateDescription
            ?? link?.superspeedSignaling
            ?? link?.activeTransportDetails.first?.dataRateDescription
            ?? link?.activeTransportDetails.first?.linkRateDescription
            ?? L10n.t("未获取")
        // R11.32A（A1-3）：PD 从物理口快照独立计算，**不再**经过
        // `mainPortProjection` 的「无 USB 设备/Hub 就提前返回」分支。
        let pd: String
        if let live {
            switch panorama.physicalPowerDeliveryAttribution(for: live) {
            case .unique(let facts):
                let voltage = facts.voltageMillivolts.map {
                    String(format: "%.1fV", Double($0) / 1_000)
                } ?? "?"
                let current = facts.maxCurrentMilliamps.map {
                    String(format: "%.1fA", Double($0) / 1_000)
                } ?? "?"
                pd = "\(voltage) · \(current)"
            case .conflicting:
                pd = L10n.t("归属冲突")
            case .notDetected:
                pd = L10n.t("未检测到")
            case .unknown:
                pd = L10n.t("数据状态未知")
            case .systemLevelExternalPower:
                pd = L10n.t("系统级外接电源")
            }
        } else {
            pd = L10n.t("未获取")
        }
        let hpm: String
        if let count = link?.overcurrentCount {
            hpm = count > 0
                ? L10n.t("异常 · 过流") + " \(count)"
                : L10n.t("正常")
        } else {
            hpm = L10n.t("未获取")
        }
        let recent = device.connectionEvents.filter {
            Date().timeIntervalSince($0.timestamp) <= 60
        }.count
        let recentTone = recent >= 3 ? visual.stateDFU : visual.textTertiary
        return HStack(spacing: 12) {
            Text("USB-C").font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(visual.textTertiary)
            Text(speed).font(MRAFont.mono(9.5))
                .foregroundStyle(visual.textSecondary).lineLimit(1)
            Text("PD").font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(visual.textTertiary)
            Text(pd).font(MRAFont.mono(9.5))
                .foregroundStyle(visual.textSecondary).lineLimit(1)
            Text("HPM").font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(visual.textTertiary)
            Text(hpm).font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(link?.overcurrentCount ?? 0 > 0
                    ? visual.stateError : visual.textSecondary)
                .lineLimit(1)
            if panorama.hasSystemLevelExternalPowerHint() {
                // R11.32A（A1-3）：系统级外接电源只放全局提示，绝不挂到某张端口卡。
                Text(L10n.t("系统级外接电源"))
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(visual.stateSuccess)
                    .lineLimit(1)
                    .help(L10n.t("该电源不归属任何一个 USB-C 端口，故不显示在端口 PD 归属上。"))
                    .accessibilityIdentifier("device-system-external-power")
            }
            Spacer(minLength: 4)
            Text(L10n.t("近 1 分钟变化") + " \(recent)")
                .font(MRAFont.mono(9.5))
                .foregroundStyle(recentTone)
                .help(L10n.t("近 1 分钟重连/掉线次数；≥3 次提示反复重启/掉盘可能"))
        }
        .accessibilityIdentifier("device-telemetry-bar")
    }

    private var workspaceHeader: some View {
        HStack(spacing: 9) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t(workspaceTitle))
                    .font(MRAFont.title(15.5))
                    .foregroundStyle(visual.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.86)
                Text(L10n.t(workspaceSubtitle))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(visual.textTertiary)
                    .lineLimit(1)
            }
            .layoutPriority(1)

            Spacer(minLength: 8)

            // R11.32A6（Track 2）：日志与诊断页采集中红点（顶栏右侧状态区）。
            if activeTab == .logs,
               CaptureRecordingBadgeProjection.isVisible(
                   isCapturing: capture.isCapturing) {
                Text(L10n.t(CaptureRecordingBadgeProjection.text))
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(visual.stateError)
                    .padding(.horizontal, 7)
                    .frame(height: 20)
                    .background(
                        visual.stateError.opacity(0.12),
                        in: Capsule())
                    .accessibilityIdentifier(
                        "workbench-capture-recording-badge")
            }

            observationTargetMenu

            if autoNavigationPaused || navigation.viewedPortKey != nil {
                Button {
                    observation.followLeftControl()
                    navigation.viewPort(nil)
                    restore.resumeAutomaticNavigationAfterUserAction()
                    autoNavigationPaused = false
                    contextCue = nil
                } label: {
                    Label(L10n.t("恢复跟随"),
                          systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: 9, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(visual.textTertiary)
                .padding(.horizontal, 7)
                .frame(height: 24)
                .fixedSize(horizontal: true, vertical: false)
                .background(visual.textPrimary.opacity(0.04), in: Capsule())
                .accessibilityLabel(L10n.t("恢复跟随"))
                .help(L10n.t("恢复跟随"))
            }

            if !compact {
                restoreStatusBadge
            } else if restore.isRestoreTaskActive {
                compactRestoreStatusBadge
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private var workspaceContent: some View {
        Group {
            switch activeTab {
            case .device:
                MinimalPortDeviceWorkspace(
                    panorama: panorama,
                    observation: observation,
                    showTreeForSimpleDensity: $showTreeForSimpleDensity,
                    palette: palette,
                    visual: visual,
                    increaseContrast: increaseContrast,
                    viewedPortKey: navigation.viewedPortKey,
                    controlPortID: device.selectedLiveKey,
                    onOpenRestore: {
                        let portID = navigation.viewedPortKey
                            ?? device.selectedLiveKey
                        if portID.isEmpty {
                            activeTab = .restore
                        } else {
                            navigateToRestore(portID)
                        }
                    },
                    onOpenPortCalibration: onOpenPortCalibration,
                    onReturnToControl: {
                        navigation.viewPort(nil)
                        observation.followLeftControl()
                    },
                    onUserTreeSelection: {
                        autoNavigationPaused = true
                        contextCue = nil
                    },
                    quickRestoreActions: quickRestoreActions,
                    // R11.32A8（Track 2）：撤销提示条 + 「刷新目标并重试」/「关闭」。
                    quickRestoreRevocationNotice: quickRestoreRevocationNotice,
                    onRefreshQuickRestoreTargets: onRefreshQuickRestoreTargets,
                    onDismissQuickRestoreRevocationNotice:
                        onDismissQuickRestoreRevocationNotice
                )
                // R11.24：缩放环境值只包住端口与设备页内容；侧栏、顶栏与
                // 其他工作区不读取该值，因此不会跟随缩放。
                .environment(\.portDeviceZoomScale, portDeviceZoom.scale)
            case .restore:
                FirmwareRestoreWorkspaceView(
                    usbHotplugMonitor: usbHotplugMonitor,
                    navigationPortID: $restoreNavigationPortID,
                    viewedTarget: viewedRestoreTarget,
                    viewedPortKey: navigation.viewedPortKey,
                    viewedTaskID: navigation.viewedTaskID,
                    onClearViewedTask: { navigation.clearTaskView() },
                    onOpenPortCalibration: onOpenPortCalibration,
                    palette: palette,
                    increaseContrast: increaseContrast)
                    .background(visual.canvasPrimary)
            case .logs:
                LogCaptureWorkspaceView()
                    .background(visual.canvasPrimary)
            }
        }
    }

    private var workspaceTitle: String {
        switch activeTab {
        case .device: return "端口与设备"
        case .restore: return "固件与恢复"
        case .logs: return "日志与诊断"
        }
    }

    private var workspaceSubtitle: String {
        switch activeTab {
        case .device:
            return "完整设备身份、USB-C、PD、HPM、USB4、Thunderbolt 与设备树"
        case .restore:
            return "锁定目标、固件身份、任务状态与真实执行输出"
        case .logs:
            return "独立 RLM 会话与原始记录；不与 cfgutil 实时输出混用"
        }
    }

    private var observationTargetMenu: some View {
        Menu {
            Button {
                observation.followLeftControl()
                navigation.viewPort(nil)
            } label: {
                if observation.followsLeftControl {
                    Label(L10n.t("跟随当前操作接口"), systemImage: "checkmark")
                } else {
                    Text(L10n.t("跟随当前操作接口"))
                }
            }
            Divider()
            ForEach(device.orderedDisplayPorts) { port in
                Button {
                    observation.setFixedObservationPort(port.id)
                    navigation.viewPort(port.id)
                    autoNavigationPaused = true
                } label: {
                    if !observation.followsLeftControl,
                       observation.fixedPortID == port.id {
                        Label(
                            L10n.t(
                                "固定查看：\(L10n.localizedPortName(device.label(for: port)))"),
                            systemImage: "checkmark")
                    } else {
                        Text(L10n.t("固定查看：\(L10n.localizedPortName(device.label(for: port)))"))
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "eye")
                    .font(.system(size: 8.5, weight: .semibold))
                Text(observation.followsLeftControl
                    ? L10n.t("当前查看 · 跟随左侧")
                    : L10n.t("当前查看 · \(viewedPortName)"))
                    .lineLimit(1)
                    .minimumScaleFactor(0.84)
            }
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(visual.textSecondary)
            .padding(.horizontal, 7)
            .frame(height: 24)
            .background(
                visual.textPrimary.opacity(0.04),
                in: Capsule()
            )
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: compact ? 184 : 240)
        .help(L10n.t(
            "查看目标与控制目标、Restore 锁定目标相互独立"))
    }

    private var viewedPortName: String {
        guard let id = observation.fixedPortID,
              let port = device.orderedDisplayPorts.first(where: { $0.id == id }) else {
            return "已固定端口不可用"
        }
        return L10n.localizedPortName(device.label(for: port))
    }

    private var restoreStatusBadge: some View {
        let title: String
        let tone: Color
        if restore.isRestoreTaskActive {
            title = restore.currentTask?.outcome?.displayTitle ?? "Restore 运行"
            tone = visual.accentPrimary
        } else if let displayed = restore.displayedTask {
            title = displayed.outcome?.displayTitle ?? displayed.phase.displayTitle
            tone = color(for: displayed.outcome)
        } else {
            title = "无 Restore 任务"
            tone = visual.textTertiary
        }
        return HStack(spacing: 4) {
            Circle()
                .fill(tone)
                .frame(width: 5, height: 5)
            Text(L10n.t(title))
                .font(.system(size: 8.8, weight: .semibold))
                .foregroundStyle(visual.textTertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .frame(height: 24)
        .background(
            visual.textPrimary.opacity(0.035),
            in: Capsule()
        )
    }

    private var compactRestoreStatusBadge: some View {
        let title = restore.currentTask?.outcome?.displayTitle
            ?? "恢复中"
        return HStack(spacing: 4) {
            Circle()
                .fill(visual.accentPrimary)
                .frame(width: 5, height: 5)
            Text(L10n.t(title))
                .font(.system(size: 8.8, weight: .semibold))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 7)
        .frame(height: 24)
        .background(
            visual.accentPrimary.opacity(0.09),
            in: Capsule()
        )
        .fixedSize(horizontal: true, vertical: false)
        .help(L10n.t(
            "Restore 任务保持独立运行；切换查看工作区不会改变锁定目标。"))
    }

    private func color(for outcome: RestoreOutcome?) -> Color {
        switch outcome {
        case .success: return visual.stateSuccess
        case .failure: return visual.stateError
        case .canceled: return visual.textTertiary
        case .unknown: return visual.stateDFU
        case nil: return visual.accentPrimary
        }
    }
}

// MARK: - R11.32A8（Track 2）英雄卡高频闪断告警徽章
//
// 纯展示投影：只把「近 1 分钟连接变化次数」翻译成「是否可见 + 文案」，不参与
// 任何设备判定、不阻断按钮、不创建定时器。视图只在英雄卡状态区渲染。

/// R11.32A8（Track 2）：英雄卡高频闪断告警的纯投影。
///
/// 阈值冻结为「近 1 分钟连接变化 `>= 2` 次」；恢复稳定（`< 2`）自动收敛为
/// 不可见。`text` 是冻结中文源串（含次数，供断言 / tooltip 使用），渲染文案
/// 由 `localizedText` 经 `%@` 模板交给 `L10n.t` 翻译，绝不把动态数字塞进
/// 需要逐字匹配的键。
struct PortFlapWarningPresentation: Equatable, Sendable {
    /// 可见阈值：近 1 分钟连接变化 `>= 2` 次。
    static let minimumVisibleChangesPerMinute = 2
    /// 冻结中文模板（`%@` 为真实次数）；四语词条由 Wave 2 按此键补齐。
    static let textTemplate = "连接不稳定 · 近 1 分钟变化 %@ 次"

    let isVisible: Bool
    let text: String?
    /// 文案中的真实次数（不可见时仍保留调用方传入值，便于断言与排障）。
    let recentChangesPerMinute: Int

    static func make(recentChangesPerMinute: Int) -> PortFlapWarningPresentation {
        guard recentChangesPerMinute >= minimumVisibleChangesPerMinute else {
            return PortFlapWarningPresentation(
                isVisible: false,
                text: nil,
                recentChangesPerMinute: recentChangesPerMinute)
        }
        return PortFlapWarningPresentation(
            isVisible: true,
            text: textTemplate.replacingOccurrences(
                of: "%@",
                with: String(recentChangesPerMinute)),
            recentChangesPerMinute: recentChangesPerMinute)
    }

    /// 实际渲染文案：仅可见时非 nil。
    var localizedText: String? {
        guard isVisible else { return nil }
        return L10n.t(Self.textTemplate).replacingOccurrences(
            of: "%@",
            with: String(recentChangesPerMinute))
    }
}

private struct MinimalPortDeviceWorkspace: View {
    @EnvironmentObject private var device: DeviceControlModel
    @EnvironmentObject private var language: LanguageStore
    @EnvironmentObject private var restore: RestoreWorkspaceModel
    @ObservedObject private var goldenBaselines = GoldenBaselineStore.shared
    /// R11.32A5（Track 3）：英雄卡高速通道灯只消费 Track 1 只读快照中心；
    /// 本页不创建第二套监听器、不在渲染期做 IOKit 查询。
    @ObservedObject private var usbLinkSpeed = USBLinkSpeedCenter.shared
    /// R11.32A5（Track 3）：「最近刷机 / 诊断记录」的深度诊断来源。
    @ObservedObject private var deepRestoreHistory = DeepRestoreHistoryStore.shared
    /// R11.24：端口页专用缩放环境值。默认 1.0；只有本页内容读取它。
    @Environment(\.portDeviceZoomScale) private var zoomScale

    @ObservedObject var panorama: PanoramaViewModel
    @ObservedObject var observation: PortDeviceWorkspaceModel
    @Binding var showTreeForSimpleDensity: Bool
    @AppStorage("mra.workbench.portDetailExpanded") private var portDetailExpanded = false
    @State private var usbTreeExpanded = PortOverviewLayout.usbTreeExpandedByDefault
    @State private var didRequestFirmwareLibrary = false
    /// R11.31.20（D2）：主设备卡氛围光晕需要独立深/浅调色。
    @Environment(\.colorScheme) private var colorScheme
    /// R11.31.20（D2/C3）：右下角「最近刷机 / 诊断记录」的阶段折叠流入口。
    /// 只在用户点按时读取内存里的阶段记录，不创建定时器。
    @State private var showPhaseFold = false
    /// R11.31.20（D2）：冗余排查指引默认收起（标题行仍常驻）。
    /// R11.32A5（Track 3）：仅当截图夹具显式要求展示节拍器时默认展开；
    /// 生产路径下该判定恒为 false（先判夹具激活，再读节拍器夹具变量）。
    @State private var troubleshootingExpanded =
        DFUHoldMetronomeFixtureMode.isPreviewRequested(
            environment: ProcessInfo.processInfo.environment,
            isFixtureActive:
                DFUHoldMetronomeFixtureMode.isFixtureEnvironmentActive(
                    environment: ProcessInfo.processInfo.environment))
    /// R11.32A6（Track 2）：英雄卡 Hub 下游切换胶囊的只读选态。
    @State private var selectedHubItemID: String?
    /// R11.32A5（Track 3）：最近记录来源选择（主任务 / 次任务 / 深度诊断）。
    @State private var recentSourceOverride: Track3RecentRecordSource?
    /// R11.32A5（Track 3）：已落盘历史的一次性只读快照（后台读取、绝不写盘）。
    @State private var recentHistoryRecords: [RestoreHistoryRecord] = []
    @State private var didLoadRecentHistory = false
    /// R11.32A（A2-1）：端口发现总览展开状态；未知机型开箱默认展开，
    /// 让「检测到设备但端口未归属」的用户立即看到可读物理口与校准入口。
    @State private var hostPortDiscoveryExpanded = true
    let palette: WorkbenchPalette
    let visual: MRAVisualTokens
    let increaseContrast: Bool
    let viewedPortKey: String?
    let controlPortID: String
    let onOpenRestore: () -> Void
    /// R11.25：未归属 DFU 绑定卡的「打开端口校准」入口，与左栏预填入口
    /// 共用同一设置页；这里只打开编辑器，不预填、不写校准。
    let onOpenPortCalibration: () -> Void
    let onReturnToControl: () -> Void
    let onUserTreeSelection: () -> Void
    /// R11.30（P0-2/P0-3）：固件与快速恢复快捷卡动作。
    let quickRestoreActions: QuickRestoreActions
    /// R11.32A8（Track 2）：确认撤销的可操作提示与两个动作（父层持有）。
    let quickRestoreRevocationNotice: QuickRestoreRevocationReason?
    let onRefreshQuickRestoreTargets: () -> Void
    let onDismissQuickRestoreRevocationNotice: () -> Void

    /// 缩放后的布局点值；只用于字号、间距、内边距与最小行高。
    private func scaled(_ value: CGFloat) -> CGFloat {
        PortDeviceZoomMetrics.scaled(value, scale: zoomScale)
    }

    /// 缩放后的字号；默认字体族，避免各卡片字体来源不一致。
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

    /// 身份卡与概览卡片使用同一端口选择：显式查看优先，否则跟随左侧控制口。
    private var overviewPort: LiveHostPort? {
        let key = viewedPortKey ?? device.selectedLiveKey
        guard !key.isEmpty else { return nil }
        return device.livePorts.first { $0.id == key }
    }

    private var selectedObserved: ObservedDevice? {
        guard let port = overviewPort else { return nil }
        return device.observedDevice(for: port)
    }

    /// R11.32A6（Track 2）：本页当前查看口是否经由外接 Hub（只读观察事实）。
    private var isViaExternalHub: Bool {
        WorkbenchHubProjection.isExternalHub(
            hubName: selectedObserved?.hubName)
    }

    /// R11.32A3（P1-5）：英雄卡徽章 / 身份「模式」/ 左栏 pill 的唯一观察投影。
    /// 失败时展示层只拿历史值，绝不复用 `selectedObserved` 冒充当前设备。
    private var selectedObservationPresentation: DeviceObservationPresentation {
        guard let port = overviewPort else {
            return DeviceObservationPresentation.make(
                availability: device.observationAvailability,
                observed: nil,
                retained: nil)
        }
        return device.observationPresentation(for: port)
    }

    private var portDisplayName: String {
        guard let port = overviewPort else { return L10n.t("未识别到端口") }
        return L10n.localizedPortName(device.label(for: port))
    }

    private var portRoleText: String {
        guard overviewPort != nil else { return L10n.t("未识别") }
        if let viewedPortKey, viewedPortKey != controlPortID {
            return L10n.t("只读查看")
        }
        return L10n.t("物理控制")
    }

    /// R11.32A5（Track 3）：英雄卡高速通道灯的唯一投影。
    ///
    /// 运行态只用「本页端口 + 本口活跃任务 attemptID + 冻结 ECID + 机型」；
    /// 空闲态只用本口观察机型的已验证高速基准。绝不复用别的端口/全局任务快照。
    private var heroHighSpeedPresentation: HighSpeedChannelPresentation {
        guard let port = overviewPort else { return .hidden }
        let activeTask = PortQuickRestoreTaskSelection.activeTask(
            selectedPortKey: port.id,
            primary: restore.currentTask,
            secondary: restore.secondaryTask)
        let observed = device.observedDevice(for: port)
        let modelIdentifier = observed?.modelIdentifier
            ?? activeTask?.target.productType
        if let task = activeTask {
            let snapshot = usbLinkSpeed.displaySnapshot(
                attemptID: task.attemptID,
                canonicalECID: task.target.canonicalHex,
                modelIdentifier: modelIdentifier)
            return HighSpeedChannelPresentation.make(
                HighSpeedChannelObservation.make(display: snapshot))
        }
        let availability = usbLinkSpeed.availabilitySnapshot(
            modelIdentifier: modelIdentifier)
        return HighSpeedChannelPresentation.make(
            HighSpeedChannelObservation.make(display: availability))
    }

    private var heroHighSpeedBadge: some View {
        PortHighSpeedChannelBadge(
            presentation: heroHighSpeedPresentation,
            visual: visual,
            compact: true,
            accessibilityID: "port-hero-highspeed-badge")
    }

    // MARK: - R11.32A8（Track 2）英雄卡高频闪断告警徽章

    /// 本页英雄卡的闪断告警投影：数据源与「实时状态卡 / 排查指引」同一
    /// `recentConnectionCount`（近 1 分钟连接变化），不另读时钟或监听器。
    private var flapWarningPresentation: PortFlapWarningPresentation {
        PortFlapWarningPresentation.make(
            recentChangesPerMinute: recentConnectionCount)
    }

    /// 紧凑琥珀色胶囊：紧邻通道 / 状态胶囊，纯展示、不阻断任何按钮。
    @ViewBuilder
    private var portFlapWarningBadge: some View {
        let presentation = flapWarningPresentation
        if presentation.isVisible,
           let text = presentation.localizedText {
            HStack(spacing: scaled(4)) {
                Image(systemName: "waveform.path.ecg")
                    .font(font(8.8, weight: .semibold))
                    .accessibilityHidden(true)
                Text(text)
                    .font(font(
                        PortDeviceTypography.pageHeaderSecondarySize,
                        weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(visual.stateDFU)
            .padding(.horizontal, scaled(7))
            .frame(minHeight: scaled(22))
            .background(visual.stateDFU.opacity(0.14), in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(
                        visual.stateDFU.opacity(increaseContrast ? 0.9 : 0.45),
                        lineWidth: 0.7)
            }
            .help(text)
            .accessibilityLabel(Text(text))
            .accessibilityIdentifier("port-hero-flap-warning-badge")
        }
    }

    /// R11.32A7（Track 2）：英雄卡纯 CC / 主动线提示的唯一投影。
    ///
    /// 取数源严格限定为「本页查看口 `overviewPort?.link` + 本口观察设备
    /// `selectedObserved != nil`」（`hasObservedUSBDevice`）；快捷控制区若引用
    /// 提示必须另用 `device.selectedLivePort?.link`，两条路径绝不混用。
    private var heroCableTransportHint: PortCableTransportHint {
        PortCableTransportHint.evaluate(
            link: overviewPort?.link,
            hasObservedUSBDevice: selectedObserved != nil)
    }

    /// R11.32A7（Track 2）：英雄卡状态区的低调中性单行提示（方案 A）。
    ///
    /// 纯展示：紧贴通道灯条「槽位能力」下方，无黄底/无黄框，不抢戏、不撑高卡片；
    /// 悬停 tooltip 始终完整显示全文。
    private func heroCableTransportHintRow(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: scaled(4)) {
            Image(systemName: "info.circle")
                .font(font(8.8, weight: .medium))
                .foregroundStyle(visual.textTertiary)
                .accessibilityHidden(true)
            Text(text)
                .font(font(8.8, weight: .regular))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.top, -scaled(4))
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(text)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(text))
        .accessibilityIdentifier("port-hero-cable-transport-hint")
    }

    /// R11.29：右侧「端口与设备」状态英雄卡。
    ///
    /// 把端口名、连接状态徽章、物理/只读角色与四项身份字段收拢成一张紧凑卡片，
    /// 层级清晰且不再占两整块高度，为下方双列信息卡与底部状态区让出空间。
    private func portStatusHeroCard(availableWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: scaled(8)) {
            portPageHeader(availableWidth: availableWidth)
            // R11.32A（A1-3）：四路通道迷你灯（CC 连接检测 / USB2 / USB3 / 雷雳），
            // 严格三态；槽位能力另存不降级；PD 归属独立计算。
            // R11.32A7（Track 2）：`cableBadgeText` 非空时在槽位能力旁显示
            // 紧凑中性胶囊（「主动线」）；断线时 Track 1 保证为 nil，不残留。
            if let port = overviewPort {
                PortChannelLampStrip(
                    snapshot: panorama.physicalChannelSnapshot(for: port),
                    visual: visual,
                    increaseContrast: increaseContrast,
                    cableBadgeText: heroCableTransportHint.cableBadgeText)
                    .accessibilityIdentifier("port-device-channel-strip")
            }
            // R11.32A7（Track 2）：纯 CC 未拉起 USB2 的温和琥珀提示；不阻断按钮。
            if let hintText = heroCableTransportHint.hintText {
                heroCableTransportHintRow(L10n.t(hintText))
            }
            portIdentityCard(availableWidth: availableWidth)
        }
        .padding(.horizontal, scaled(12))
        .padding(.vertical, scaled(9))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            // R11.31.20（D2）：静态状态氛围光晕（深/浅各自调色），纯渐变
            // 叠加；不使用几何代理读取或动画时间轴容器，不入任何高频刷新路径。
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(visual.surfaceSubtle.opacity(
                        increaseContrast ? 1 : 0.55))
                heroAmbientGlow
                    .clipShape(RoundedRectangle(
                        cornerRadius: 11, style: .continuous))
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    increaseContrast ? visual.hairlineStrong : visual.hairline,
                    lineWidth: increaseContrast ? 1 : 0.6)
        }
        .padding(.horizontal, scaled(PortDevicePageLayout.contentInset))
        .padding(.top, scaled(8))
        .padding(.bottom, scaled(8))
        .accessibilityIdentifier("port-device-hero-card")
    }

    /// R11.32A（A2-1 Wave 2 接线）：端口发现总览。
    ///
    /// 平铺 `device.hostPortDiscovery` 的独立展示数据源：运行期可读口、校准行、
    /// 内置布局槽位（含 Mac mini M4 前置无 RID 原生口）都可见。只读展示，
    /// 不参与任何控制解析；未知机型开箱即可看到状态/校准/来源，不弹窗拦路。
    private var hostPortDiscoveryCard: some View {
        let discovery = device.hostPortDiscovery
        let controls = discovery.controlEligibleCount
        return VStack(alignment: .leading, spacing: scaled(6)) {
            Button {
                hostPortDiscoveryExpanded.toggle()
            } label: {
                HStack(spacing: scaled(6)) {
                    Image(systemName: "rectangle.3.group")
                        .font(font(11.5, weight: .semibold))
                        .foregroundStyle(visual.accentPrimary)
                    Text(L10n.t("物理端口发现"))
                        .font(font(12, weight: .semibold))
                        .foregroundStyle(visual.textSecondary)
                    Text("\(discovery.entries.count)")
                        .font(font(10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(visual.textTertiary)
                    Text(discovery.hostModel.isEmpty
                        ? L10n.t("宿主机型未识别")
                        : discovery.hostModel)
                        .font(font(10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(visual.textTertiary)
                        .lineLimit(1)
                    Spacer(minLength: scaled(4))
                    Text("\(controls)/\(discovery.entries.count) " + L10n.t("可控"))
                        .font(font(9.5, weight: .medium))
                        .foregroundStyle(controls == discovery.entries.count
                            ? visual.textTertiary
                            : visual.stateDFU)
                    Image(systemName: hostPortDiscoveryExpanded
                        ? "chevron.up" : "chevron.down")
                        .font(font(9, weight: .semibold))
                        .foregroundStyle(visual.textTertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("port-discovery-toggle")

            if hostPortDiscoveryExpanded {
                VStack(spacing: scaled(4)) {
                    ForEach(discovery.entries) { entry in
                        hostPortDiscoveryRow(entry)
                    }
                }
                .accessibilityIdentifier("port-discovery-entries")
                if let note = discovery.note {
                    Text(L10n.t(note))
                        .font(font(9.5))
                        .foregroundStyle(visual.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("port-discovery-note")
                }
            }
        }
        .padding(.horizontal, scaled(12))
        .padding(.vertical, scaled(8))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            visual.surfaceSubtle.opacity(increaseContrast ? 1 : 0.45),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    increaseContrast ? visual.hairlineStrong : visual.hairline,
                    lineWidth: increaseContrast ? 1 : 0.6)
        }
        .padding(.horizontal, scaled(PortDevicePageLayout.contentInset))
        .accessibilityIdentifier("port-discovery-card")
    }

    private func hostPortDiscoveryRow(
        _ entry: HostPhysicalPortDiscoveryEntry
    ) -> some View {
        HStack(alignment: .top, spacing: scaled(6)) {
            Circle()
                .fill(entry.isLive
                    ? (entry.linkConnected == true
                        ? visual.stateSuccess
                        : visual.textTertiary)
                    : visual.textTertiary.opacity(0.5))
                .frame(width: scaled(6), height: scaled(6))
                .padding(.top, scaled(4))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: scaled(1.5)) {
                HStack(spacing: scaled(6)) {
                    Text(entry.label)
                        .font(font(10.5, weight: .semibold))
                        .foregroundStyle(visual.textPrimary)
                        .lineLimit(1)
                    Text(L10n.t(entry.statusText))
                        .font(font(9.5, weight: .medium))
                        .foregroundStyle(entry.linkConnected == true
                            ? visual.stateSuccess : visual.textTertiary)
                        .lineLimit(1)
                    Text(L10n.t(entry.originText))
                        .font(font(9.5, weight: .medium))
                        .foregroundStyle(entry.controlEligible
                            ? visual.textSecondary : visual.stateDFU)
                        .lineLimit(1)
                }
                Text(L10n.t(entry.sourceSummaryText))
                    .font(font(9.2))
                    .foregroundStyle(visual.textTertiary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if let distinction = entry.controllerDistinction {
                    Text(L10n.t(distinction))
                        .font(font(9.2))
                        .foregroundStyle(visual.textTertiary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !entry.controlEligible, let reason = entry.controlBlockReason {
                    Text(L10n.t("不可控制：") + L10n.t(reason))
                        .font(font(9.2, weight: .medium))
                        .foregroundStyle(visual.stateDFU)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: scaled(2))
            if entry.isLive {
                Button {
                    onOpenPortCalibration()
                } label: {
                    Text(L10n.t("校准"))
                        .font(font(9.5, weight: .semibold))
                        .foregroundStyle(visual.accentPrimary)
                }
                .buttonStyle(.plain)
                .help(L10n.t("打开端口校准（只打开编辑器，不预填、不写校准）"))
                .accessibilityIdentifier("port-discovery-calibrate-\(entry.id)")
            }
        }
        .accessibilityIdentifier("port-discovery-row-\(entry.id)")
    }

    /// R11.29：英雄卡首行——端口名、连接状态徽章、物理/只读角色与缩放角标。
    ///
    /// R11.32A5（Track 3）：紧邻黄金基准徽章展示高速通道灯；窄窗（920×680 /
    /// 130% 缩放）允许重排成「标题行 + 徽章行 + 高速灯行」，绝不裁切徽章、
    /// 也绝不挤掉缩放角标。
    private func portPageHeader(availableWidth: CGFloat) -> some View {
        let usesCompactLayout = availableWidth < scaled(720)
        return Group {
            if usesCompactLayout {
                VStack(alignment: .leading, spacing: scaled(5)) {
                    HStack(alignment: .firstTextBaseline, spacing: scaled(8)) {
                        portHeaderTitle
                        Spacer(minLength: scaled(4))
                        portZoomBadge
                    }
                    HStack(alignment: .firstTextBaseline, spacing: scaled(6)) {
                        portStatusBadge
                        portFlapWarningBadge
                        portRoleCapsule
                        goldenBaselineBadge
                        Spacer(minLength: scaled(4))
                    }
                    if heroHighSpeedPresentation.isVisible {
                        heroHighSpeedBadge
                    }
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: scaled(8)) {
                    portHeaderTitle
                    portStatusBadge
                    portFlapWarningBadge
                    portRoleCapsule
                    goldenBaselineBadge
                    heroHighSpeedBadge
                    Spacer(minLength: scaled(4))
                    portZoomBadge
                }
            }
        }
        .accessibilityIdentifier("port-device-page-header")
    }

    private var portHeaderTitle: some View {
        HStack(alignment: .firstTextBaseline, spacing: scaled(8)) {
            Image(systemName: "cable.connector")
                .font(font(12.5, weight: .semibold))
                .foregroundStyle(visual.accentPrimary)
            VStack(alignment: .leading, spacing: scaled(1)) {
                Text(L10n.t(WorkbenchHubProjection.heroTitle(
                    base: portDisplayName,
                    selected: selectedHubDownstreamItem)))
                    .font(font(
                        PortDeviceTypography.portNameSize,
                        weight: .semibold))
                    .foregroundStyle(visual.textPrimary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                if let hubLine = WorkbenchHubProjection.hubNameLine(
                    selectedHubDownstreamItem) {
                    Text(L10n.t(hubLine))
                        .font(font(
                            PortDeviceTypography.pageHeaderSecondarySize,
                            weight: .medium))
                        .foregroundStyle(visual.textTertiary)
                        .lineLimit(1)
                        .accessibilityIdentifier("port-hero-hub-name")
                }
            }
            if WorkbenchHubProjection.showsSwitcher(hubDownstreamItems) {
                hubDownstreamSwitcher
            }
        }
    }

    /// R11.32A6（Track 2）：本口 Hub 下游只读行（1 台起）。
    private var hubDownstreamItems: [WorkbenchHubDownstreamItem] {
        guard let port = overviewPort else { return [] }
        return WorkbenchHubDownstreamProjection.items(
            portKey: port.id,
            observed: selectedObserved,
            primary: restore.currentTask,
            secondary: restore.secondaryTask)
    }

    /// 当前英雄卡标题对应的 Hub 下游设备（用户选中的一台，否则第一台）。
    private var selectedHubDownstreamItem: WorkbenchHubDownstreamItem? {
        let items = hubDownstreamItems
        if let selectedHubItemID,
           let matched = items.first(where: { $0.id == selectedHubItemID }) {
            return matched
        }
        return items.first
    }

    /// 同 Hub ≥2 台时的轻量横向切换胶囊；拔剩 1 台自动消失（纯投影驱动）。
    private var hubDownstreamSwitcher: some View {
        HStack(spacing: scaled(4)) {
            ForEach(hubDownstreamItems) { item in
                Button {
                    selectedHubItemID = item.id
                    if let targetID = item.restoreTargetID {
                        restore.selectTarget(id: targetID)
                    }
                } label: {
                    Text(L10n.t(item.hubPortNumber.map {
                        "Hub 口 \($0)"
                    } ?? item.deviceLabel))
                        .font(font(9.2, weight: .semibold))
                        .foregroundStyle(
                            item.id == selectedHubDownstreamItem?.id
                                ? visual.accentPrimary
                                : visual.textSecondary)
                        .lineLimit(1)
                        .padding(.horizontal, scaled(6))
                        .frame(height: scaled(20))
                        .background(
                            (item.id == selectedHubDownstreamItem?.id
                                ? visual.accentPrimary
                                : visual.textPrimary).opacity(0.10),
                            in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("port-hero-hub-switch-\(item.id)")
            }
        }
        .accessibilityIdentifier("port-hero-hub-switcher")
    }

    private var portRoleCapsule: some View {
        Text(portRoleText)
            .font(font(
                PortDeviceTypography.pageHeaderSecondarySize,
                weight: .medium))
            .foregroundStyle(visual.textSecondary)
            .lineLimit(1)
            .padding(.horizontal, scaled(7))
            .frame(minHeight: scaled(21))
            .background(visual.textPrimary.opacity(0.05), in: Capsule())
    }

    private var goldenBaselineBadge: some View {
        GoldenBaselineBadge(
            availability: goldenBaselines.availability(
                modelIdentifier: selectedObserved?.modelIdentifier),
            visual: visual,
            compact: true)
    }

    @ViewBuilder
    private var portZoomBadge: some View {
        if zoomScale > PortDeviceZoom.standard.scale + 0.001 {
            Text(PortDeviceZoom.nearest(toScale: zoomScale).percentText)
                .font(font(11, weight: .semibold, design: .monospaced))
                .foregroundStyle(visual.textTertiary)
                .lineLimit(1)
                .accessibilityIdentifier("port-device-zoom-badge")
        }
    }

    /// R11.29：身份区——按可用宽度在 4 列 / 2 列之间切换，绝不截断 A 号、
    /// 机型标识符、CPID、BDID。
    private func portIdentityCard(availableWidth: CGFloat) -> some View {
        let observed = selectedObserved
        // R11.32A3（P1-5）：模式字段与英雄卡徽章共用同一观察三态投影；
        // 失败时这里显示「上次观测 HH:mm:ss · DFU」，不再是「未连接」。
        // R11.32A6（Track 2）：RestoreOS 描述符缺失时只在本口活跃恢复任务与当前
        // 视图设备严格同 ECID 的前提下回退冻结身份，不同 ECID 空闲机绝不串台。
        let summary = PortHeroIdentityPresentation.make(
            observed: observed,
            activeTask: PortQuickRestoreTaskSelection.activeTask(
                selectedPortKey: overviewPort?.id ?? "",
                primary: restore.currentTask,
                secondary: restore.secondaryTask),
            modeText: selectedObservationPresentation.modeFieldText)
        let columnCount = PortDevicePageLayout.identityColumnCount(
            availableWidth: availableWidth
                - scaled(PortDevicePageLayout.contentInset) * 2
                - scaled(24),
            scale: zoomScale)
        return VStack(alignment: .leading, spacing: scaled(6)) {
            if let frozen = summary.frozenBadgeText {
                HStack(spacing: scaled(5)) {
                    Image(systemName: "snowflake")
                        .font(font(9.5, weight: .semibold))
                    Text(L10n.t(frozen))
                        .font(font(PortDeviceTypography.cardMetaSize,
                                   weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(visual.accentPrimary)
                .padding(.horizontal, scaled(7))
                .frame(minHeight: scaled(20))
                .background(visual.accentPrimary.opacity(0.10),
                            in: Capsule())
                .help(L10n.t(
                    "RestoreOS 描述符缺失机型 / A 号或 CPID / BDID，沿用本口活跃刷机任务冻结的机型 / A 号与 CPID / BDID。"))
                .accessibilityIdentifier("port-device-frozen-identity-badge")
            }
            LazyVGrid(
                columns: Array(
                    repeating: GridItem(
                        .flexible(),
                        spacing: scaled(10),
                        alignment: .leading),
                    count: columnCount),
                alignment: .leading,
                spacing: scaled(8)
            ) {
                identityCell(L10n.t("机型 / A 号"), summary.modelAndANumber)
                identityCell(L10n.t("ECID"), summary.ecid)
                identityCell(L10n.t("CPID / BDID"), summary.cpidBDID)
                identityCell(L10n.t("模式"), summary.mode)
            }
        }
        .accessibilityIdentifier("port-device-identity-card")
    }

    /// R11.29：连接状态徽章（未连接 / 已连接 / DFU 模式 / Port DFU / 恢复模式）。
    private var portStatusBadge: some View {
        let observation = selectedObservationPresentation
        let tone: Color
        // R11.32A3（P1-5）：三态唯一真源——
        // 尚未观察 / 观察受阻 · 待确认 / 实时模式，绝不把旧 DFU 当当前 DFU。
        if observation.isDegraded {
            tone = visual.stateDFU
        } else if let display = observation.currentMode {
            switch display {
            case .dfu, .portDFU:
                tone = visual.stateDFU
            case .recovery:
                tone = visual.accentPrimary
            case .connected, .connectedDebugUSB:
                tone = visual.stateSuccess
            case .unknown:
                tone = visual.textSecondary
            case .disconnected:
                tone = visual.textTertiary
            }
        } else {
            tone = visual.textSecondary
        }
        return HStack(spacing: scaled(4)) {
            Circle()
                .fill(tone)
                .frame(width: scaled(7), height: scaled(7))
            Text(observation.badgeText)
                .font(font(
                    PortDeviceTypography.pageHeaderSecondarySize,
                    weight: .semibold))
                .foregroundStyle(tone)
                .lineLimit(1)
        }
        .padding(.horizontal, scaled(8))
        .frame(minHeight: scaled(22))
        .background(tone.opacity(0.12), in: Capsule())
        .help(observation.helpText)
        .accessibilityIdentifier("port-device-status-badge")
    }

    private func identityCell(_ title: String, _ value: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
        } label: {
            VStack(alignment: .leading, spacing: scaled(2)) {
                Text(L10n.t(title))
                    .font(font(
                        PortDeviceTypography.identityLabelSize,
                        weight: .medium))
                    .foregroundStyle(visual.textTertiary)
                    .lineLimit(1)
                Text(value)
                    .font(font(
                        PortDeviceTypography.identityValueSize,
                        weight: .semibold,
                        design: .monospaced))
                    .foregroundStyle(visual.textPrimary)
                    // 两行换行优于截断：身份规范 11.4 要求不截断关键字段。
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.t("点按复制"))
    }

    var body: some View {
        GeometryReader { geometry in
            let hasTree =
                observation.density != .simple
                || showTreeForSimpleDensity
            let treeHeight = PortDevicePageLayout.treeHeight(
                availableHeight: geometry.size.height,
                scale: zoomScale)
            // R11.31.1（A1）：不再用设备树/英雄卡高度反推底部状态区高度。
            // 宽窗左右两列完全独立、按内容自然高度渲染，实时日志展开只
            // 影响右列自身，左列 HPM / 实时状态不再被压扁重叠。
            let columnCount = infoColumnCount(
                availableWidth: geometry.size.width)

            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 0) {
                        VStack(spacing: 0) {
                            portStatusHeroCard(
                                availableWidth: geometry.size.width)
                            hostPortDiscoveryCard
                            unassignedDFUBindingSection
                            if isViewingNonControlPort {
                                viewingPortBanner
                            }
                            // R11.31.1（A1）：宽窗左右两列完全独立，按内容自然
                            // 高度渲染；右列展开实时日志只撑高右列自身。
                            if columnCount >= 2 {
                                HStack(alignment: .top, spacing: scaled(10)) {
                                    VStack(alignment: .leading,
                                           spacing: scaled(8)) {
                                        hpmPDCard
                                        liveStatusCard
                                        recentConnectionsCard
                                    }
                                    .frame(maxWidth: .infinity,
                                           alignment: .topLeading)
                                    VStack(alignment: .leading,
                                           spacing: scaled(8)) {
                                        firmwarePrewarmCard
                                        troubleshootingGuideCard
                                        recentHistoryCard
                                        recentTaskRecordCard
                                    }
                                    .frame(maxWidth: .infinity,
                                           alignment: .topLeading)
                                }
                                .padding(.horizontal, scaled(
                                    PortDevicePageLayout.contentInset))
                                .padding(.bottom, scaled(8))
                            } else {
                                // 窄窗：保持自然纵向堆叠顺序。
                                VStack(spacing: scaled(8)) {
                                    hpmPDCard
                                    firmwarePrewarmCard
                                    liveStatusCard
                                    troubleshootingGuideCard
                                    recentConnectionsCard
                                    recentHistoryCard
                                    recentTaskRecordCard
                                }
                                .padding(.horizontal, scaled(
                                    PortDevicePageLayout.contentInset))
                                .padding(.bottom, scaled(8))
                            }
                        }
                        if let diff = goldenBaselines.lastDiffSummary {
                            GoldenBaselineDiffCard(
                                summary: diff,
                                visual: visual,
                                increaseContrast: increaseContrast)
                                .padding(.horizontal, scaled(
                                    PortDevicePageLayout.contentInset))
                                .padding(.bottom, scaled(8))
                        }

                        densityPickerRow

                        Rectangle()
                            .fill(
                                increaseContrast
                                    ? visual.hairlineStrong
                                    : visual.hairline
                            )
                            .frame(height: increaseContrast ? 1 : 0.7)

                        portDetailToggle

                        if portDetailExpanded {
                            detailRegion
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, scaled(4))
                }
                .defaultScrollAnchor(.top)
                .accessibilityIdentifier("port-device-overview-scroll")
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Rectangle()
                    .fill(
                        increaseContrast
                            ? visual.hairlineStrong
                            : visual.hairline
                    )
                    .frame(height: increaseContrast ? 1 : 0.7)

                if hasTree {
                    PortUSBTreeDisclosure(
                        isExpanded: $usbTreeExpanded,
                        detailText: usbTreeDetailText,
                        isBusy: panorama.busy,
                        canExport: panorama.updated != nil,
                        onRefresh: { panorama.refresh() },
                        onExport: { panorama.export() },
                        visual: visual,
                        increaseContrast: increaseContrast
                    ) {
                        PanoramaView(
                            model: panorama,
                            isEmbedded: true,
                            emptyPrimaryText: treeEmptyStateText,
                            onUserSelection: onUserTreeSelection)
                            .frame(height: treeHeight)
                            .background(visual.canvasPrimary)
                            .accessibilityIdentifier("port-device-tree")
                    }
                } else {
                    Button {
                        showTreeForSimpleDensity = true
                        usbTreeExpanded = true
                    } label: {
                        Label(
                            L10n.t("展开接口与设备树"),
                            systemImage: "chevron.down")
                            .font(font(
                                PortDeviceTypography.cardMetaSize,
                                weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(visual.accentPrimary)
                    .padding(scaled(12))
                }
            }
            .task(id: selectedObserved?.modelIdentifier ?? "no-model") {
                await requestFirmwareLibraryIfNeeded()
            }
        }
    }

    // MARK: - R11.31.1（A1）端口概览卡双列解耦 / 单列自然堆叠

    /// 可用宽度足够时双列并排（1360 / 1600 窗口），窄窗回落单列，
    /// 避免压缩身份值或让卡片互相挤压。
    private func infoColumnCount(availableWidth: CGFloat) -> Int {
        let usable = availableWidth
            - scaled(PortDevicePageLayout.contentInset) * 2
        return usable >= scaled(760) ? 2 : 1
    }

    private var recentConnectionCount: Int {
        device.connectionEvents.filter {
            Date().timeIntervalSince($0.timestamp) <= 60
        }.count
    }

    private var liveStatusCard: some View {
        let live = overviewPort
        let snapshot = PortLiveStatusSnapshot.make(
            observedMode: selectedObserved?.mode,
            link: live?.link,
            attribution: live.flatMap {
                panorama.mainPortProjection(for: $0)?.powerAttribution
            },
            linkSpeedBps: selectedObserved?.linkSpeedBps,
            recentChanges: recentConnectionCount,
            portName: portDisplayName,
            observationWindowSeconds: device.dfuObservationWindowSeconds)
        return PortLiveStatusCard(
            snapshot: snapshot,
            visual: visual,
            increaseContrast: increaseContrast,
            // R11.32A6（Track 2）：经由外接 Hub 时隐藏重复的「供电角色: 未获取」。
            viaExternalHub: isViaExternalHub)
    }

    /// R11.31.20（D2）：「排查指引」是低频参考资料，默认收起成一行；
    /// 展开后才渲染原卡片。内容/判定不变，只改默认展开状态。
    private var troubleshootingGuideCard: some View {
        DisclosureGroup(isExpanded: $troubleshootingExpanded) {
            PortTroubleshootingGuideCard(
                lines: PortTroubleshootingGuide.lines(
                    observedMode: selectedObserved?.mode,
                    recentChanges: recentConnectionCount),
                visual: visual,
                increaseContrast: increaseContrast)
                .padding(.top, 4)
        } label: {
            HStack(spacing: scaled(5)) {
                Image(systemName: "stethoscope")
                    .font(font(10.5, weight: .semibold))
                    .foregroundStyle(visual.textTertiary)
                Text(L10n.t("排查指引（低优先级，点按展开）"))
                    .font(font(PortDeviceTypography.cardMetaSize,
                               weight: .medium))
                    .foregroundStyle(visual.textSecondary)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("port-troubleshooting-disclosure")
    }

    private var recentConnectionsCard: some View {
        PortRecentConnectionsCard(
            events: Array(device.connectionEvents.suffix(4)),
            visual: visual,
            increaseContrast: increaseContrast)
    }

    private var hpmPDCard: some View {
        let live = overviewPort
        let snapshot = PortHPMStatusSnapshot.make(
            overcurrentCount: live?.link?.overcurrentCount,
            // 现有观察模型没有解析 PD 电源角色；保持「未获取」，绝不由
            // 供电合约存在与否猜测 Source/Sink。
            powerRole: nil,
            attribution: live.flatMap {
                panorama.mainPortProjection(for: $0)?.powerAttribution
            },
            linkSpeedBps: selectedObserved?.linkSpeedBps,
            link: live?.link,
            // R11.32A（A1-3）：PD 归属来自独立物理口快照；优先级高于旧投影字段。
            physicalPD: live.map {
                panorama.physicalPowerDeliveryAttribution(for: $0)
            })
        return PortHPMStatusCard(
            snapshot: snapshot,
            visual: visual,
            increaseContrast: increaseContrast,
            // R11.32A6（Track 2）：Hub 简略模式把 HPM / USB-PD 收拢为单行摘要。
            hubSummary: isViaExternalHub
                ? WorkbenchHubProjection.simplifiedPDSummary
                : nil)
    }

    private var matchedFirmwareEntries: [FirmwareLibraryEntry] {
        PortDeviceOverviewLogic.matchedFirmware(
            entries: restore.firmwareLibraryEntries,
            modelIdentifier: selectedObserved?.modelIdentifier)
    }

    /// R11.30（P0-2/P0-3）：该位置由「固件与快速恢复」快捷卡接管：
    /// 标准恢复 / 深度诊断切换 + 固件下拉 + 原地进度/取消/日志预览。
    /// 保留成员名以维持既有「未归属 DFU 卡插在身份卡与概览卡之间」的源码契约。
    private var firmwarePrewarmCard: some View {
        PortQuickRestoreCard(
            actions: quickRestoreActions,
            visual: visual,
            increaseContrast: increaseContrast,
            // R11.32A8（Track 2）：确认撤销提示条与失败横幅动作；
            // 新参数均有默认值，既有调用点（含测试夹具）无需改动。
            revocationNotice: quickRestoreRevocationNotice,
            onRefreshTargets: onRefreshQuickRestoreTargets,
            onDismissRevocationNotice: onDismissQuickRestoreRevocationNotice)
    }

    /// R11.25：未归属 DFU 端口绑定卡。只有存在未归属目标（或刚完成绑定、
    /// 仍在展示结果）时才占位；默认页面与无未归属设备时完全不多出卡片。
    private var unassignedDFUBindingSection: some View {
        UnassignedDFUBindingCard(
            onOpenPortCalibration: onOpenPortCalibration,
            visual: visual,
            increaseContrast: increaseContrast)
    }

    private var recentHistoryCard: some View {
        PortRecentHistoryCard(
            ecid: selectedObserved?.ecid,
            visual: visual,
            increaseContrast: increaseContrast)
    }

    // MARK: - R11.31.20（D2）顶部主设备卡静态氛围光晕

    /// 状态氛围光晕的语义色：DFU 橙 / 恢复蓝 / 已连接绿 / 未知中性。
    /// 仅展示层，绝不参与任何设备状态或证据判定。
    private var heroAmbientTone: Color {
        // R11.32A2 补充（修补 1）：氛围光晕同样只认 mode；Debug USB 的
        // 普通已连接态保持绿色，不再错误点亮 DFU 橙光。
        switch ObservedModeDisplay.resolve(selectedObserved) {
        case .dfu, .portDFU: return visual.stateDFU
        case .recovery: return visual.accentPrimary
        case .connected, .connectedDebugUSB: return visual.stateSuccess
        case .unknown: return visual.stateNeutral
        case .disconnected: return visual.accentPrimary
        }
    }

    /// R11.31.20（D2）：纯静态渐变叠加；深/浅两套强度独立调色。
    /// 不使用几何代理读取或动画时间轴容器，也不进入任何高频刷新路径。
    private var heroAmbientGlow: some View {
        let intensity: Double = colorScheme == .light
            ? (increaseContrast ? 0.22 : 0.14)
            : (increaseContrast ? 0.36 : 0.24)
        return RadialGradient(
            colors: [
                heroAmbientTone.opacity(intensity),
                heroAmbientTone.opacity(intensity * 0.32),
                .clear,
            ],
            center: .topTrailing,
            startRadius: 0,
            endRadius: scaled(280))
            .allowsHitTesting(false)
    }

    // MARK: - R11.31.20（D2/C3/C5）+ R11.32A5（Track 3）最近刷机 / 诊断记录

    /// R11.32A5（Track 3）：右下角「最近刷机 / 诊断记录」卡。
    ///
    /// 来源补齐为主任务 / 次任务 / 深度诊断三路：任务类数据来自内存快照
    /// （`restore.currentTask` / `secondaryTask` / `last*Snapshot`），深诊来自
    /// Track 1 已发布的只读历史索引；通道文案优先用 Track 1 实时只读快照，
    /// 任务结束后回落到一次性后台读取的只读历史快照（绝不写盘、不联网）。
    /// 阶段折叠流只在用户点按展开时从内存中文流水派生（1 行/阶段）。
    private var recentTaskRecordCard: some View {
        let entries = recentRecordEntries
        let selectedSource = Track3RecentRecordComposer.resolvedSource(
            preferred: recentSourceOverride,
            entries: entries)
        let entry = entries.first { $0.source == selectedSource }
        return VStack(alignment: .leading, spacing: scaled(6)) {
            recentRecordHeader(entry: entry)
            if !entries.isEmpty {
                recentRecordSourceChips(
                    entries: entries,
                    selected: selectedSource)
            }
            if let entry {
                recentRecordEntryContent(entry)
            } else {
                Text(L10n.t("本机还没有刷机 / 诊断记录；完成一次恢复或深度诊断后这里会显示最近任务、通道与阶段折叠流。"))
                    .font(font(PortDeviceTypography.secondaryBodySize))
                    .foregroundStyle(visual.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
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
        .task { await loadRecentHistorySnapshotIfNeeded() }
        .accessibilityIdentifier("workbench-recent-task-card")
    }

    private func recentRecordHeader(
        entry: Track3RecentRecordEntry?
    ) -> some View {
        HStack(spacing: scaled(6)) {
            Image(systemName: "clock.arrow.circlepath")
                .font(font(11.5, weight: .semibold))
                .foregroundStyle(visual.textSecondary)
            Text(L10n.t("最近刷机 / 诊断记录"))
                .font(font(PortDeviceTypography.cardTitleSize,
                           weight: .semibold))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(1)
            Spacer(minLength: scaled(4))
            if let entry, let outcome = entry.outcome {
                Text(L10n.t(PortHistoryFormat.outcomeTitle(outcome)))
                    .font(font(10.5, weight: .semibold))
                    .foregroundStyle(outcomeTone(outcome))
                    .accessibilityIdentifier(
                        "workbench-recent-task-outcome")
            }
            if let timestamp = entry?.timestampText {
                Text(timestamp)
                    .font(font(9.5, design: .monospaced))
                    .foregroundStyle(visual.textTertiary)
                    .lineLimit(1)
            }
        }
    }

    /// R11.32A5（Track 3）：来源切换 chip（主任务 / 次任务 / 深度诊断）。
    /// 只列真实存在的来源；单一来源时不显示切换行，保持安静。
    @ViewBuilder
    private func recentRecordSourceChips(
        entries: [Track3RecentRecordEntry],
        selected: Track3RecentRecordSource?
    ) -> some View {
        let sources = Track3RecentRecordComposer.availableSources(
            entries: entries)
        if sources.count > 1 {
            HStack(spacing: scaled(5)) {
                ForEach(sources) { source in
                    Button {
                        recentSourceOverride = source
                    } label: {
                        Text(L10n.t(source.title))
                            .font(font(
                                9.5,
                                weight: selected == source
                                    ? .semibold : .regular))
                            .foregroundStyle(selected == source
                                ? visual.accentPrimary
                                : visual.textTertiary)
                            .padding(.horizontal, scaled(6))
                            .frame(minHeight: scaled(18))
                            .background(
                                selected == source
                                    ? visual.accentPrimary.opacity(0.12)
                                    : visual.textPrimary.opacity(0.04),
                                in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(
                        source.accessibilityIdentifier)
                }
                Spacer(minLength: 0)
            }
            .accessibilityIdentifier("workbench-recent-source-picker")
        }
    }

    @ViewBuilder
    private func recentRecordEntryContent(
        _ entry: Track3RecentRecordEntry
    ) -> some View {
        Text(entry.summaryText)
            .font(font(PortDeviceTypography.cardMetaSize))
            .foregroundStyle(visual.textSecondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("workbench-recent-task-line")
        // R11.32A8（Track 2）：命中硬件卡点时紧随摘要附 1 行紧凑短结论，
        // 方便换线 / 拔屏回来直接对照；未命中时该行不存在。
        if let hint = entry.hardwareHintText, !hint.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: scaled(4)) {
                Image(systemName: "stethoscope")
                    .font(font(8.5, weight: .semibold))
                    .foregroundStyle(visual.stateDFU)
                    .accessibilityHidden(true)
                Text(L10n.t(hint))
                    .font(font(
                        PortDeviceTypography.cardMetaSize,
                        weight: .medium))
                    .foregroundStyle(visual.stateDFU)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .help(L10n.t(hint))
            .accessibilityLabel(Text(L10n.t(hint)))
            .accessibilityIdentifier("workbench-recent-hardware-hint")
        }
        if let channelText = entry.channelText {
            HStack(spacing: scaled(5)) {
                Image(systemName: "cable.connector")
                    .font(font(9, weight: .semibold))
                    .foregroundStyle(highSpeedChannelTone(entry.channel))
                Text(L10n.t(channelText))
                    .font(font(
                        PortDeviceTypography.cardMetaSize,
                        weight: .medium))
                    .foregroundStyle(highSpeedChannelTone(entry.channel))
                    .lineLimit(1)
                if let detail = entry.channelDetailText {
                    Text(L10n.t(detail))
                        .font(font(PortDeviceTypography.cardMetaSize))
                        .foregroundStyle(visual.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .accessibilityIdentifier("workbench-recent-channel")
        }
        if entry.hasPhaseFold, let attemptID = entry.attemptID {
            phaseFoldSection(attemptID: attemptID)
        }
    }

    private func highSpeedChannelTone(
        _ presentation: HighSpeedChannelPresentation
    ) -> Color {
        switch presentation.tone {
        case .highSpeed: return visual.stateSuccess
        case .normal: return visual.textSecondary
        case .neutral: return visual.textTertiary
        case .available: return visual.accentPrimary
        }
    }

    private var recentRecordEntries: [Track3RecentRecordEntry] {
        let primaryTask = restore.currentTask
            ?? restore.lastCompletedTaskSnapshot
        let secondaryCandidate = restore.secondaryTask
            ?? restore.lastSecondaryTaskSnapshot
        let secondaryTask: RestoreTaskSnapshot? = {
            guard let secondaryCandidate else { return nil }
            if let primaryTask,
               primaryTask.attemptID == secondaryCandidate.attemptID {
                return nil
            }
            return secondaryCandidate
        }()
        let deepRecord = deepRestoreHistory.records.first
        let entries = Track3RecentRecordComposer.entries(
            primary: primaryTask.map {
                recentDescriptor(for: $0, source: .primaryTask)
            },
            secondary: secondaryTask.map {
                recentDescriptor(for: $0, source: .secondaryTask)
            },
            deepDiagnosis: deepRecord.map {
                recentDescriptor(forDeep: $0)
            })
        // R11.32A8（Track 2）：为命中 2006 / 0xe00002ed 硬件卡点的**终态非成功**
        // 任务记录附 1 行紧凑短结论；执行中 / 深诊历史都不伪造。
        var hints: [UUID: String] = [:]
        for task in [primaryTask, secondaryTask].compactMap({ $0 }) {
            guard let outcome = task.outcome, outcome != .success,
                  let diagnosis = restore.diagnosticSummary(for: task)
            else { continue }
            hints[task.attemptID] = diagnosis.quickHeadline
        }
        guard !hints.isEmpty else { return entries }
        return entries.map { entry in
            guard let attemptID = entry.attemptID,
                  let hint = hints[attemptID]
            else { return entry }
            var entry = entry
            entry.hardwareHintText = hint
            return entry
        }
    }

    private static let recentRecordTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    private func recentDescriptor(
        for task: RestoreTaskSnapshot,
        source: Track3RecentRecordSource
    ) -> Track3RecentRecordDescriptor {
        let timestamp = task.finishedAt
            ?? task.lifecycle.userConfirmed.wallTime
        return Track3RecentRecordDescriptor(
            source: source,
            identity: task.attemptID.uuidString,
            summaryText: taskRecordSummary(task),
            outcome: task.outcome,
            timestampText: Self.recentRecordTimestampFormatter
                .string(from: timestamp),
            channel: recentChannelPresentation(for: task),
            hasPhaseFold: true,
            attemptID: task.attemptID)
    }

    private func recentDescriptor(
        forDeep record: DeepRestoreSessionRecord
    ) -> Track3RecentRecordDescriptor {
        let channel = HighSpeedChannelPresentation.make(
            HighSpeedChannelObservation.make(deepRecord: record))
        return Track3RecentRecordDescriptor(
            source: .deepDiagnosis,
            identity: record.id,
            summaryText: record.resultSummary,
            outcome: nil,
            timestampText: (record.finishedAt ?? record.startedAt).map {
                Self.recentRecordTimestampFormatter.string(from: $0)
            },
            channel: channel,
            hasPhaseFold: false,
            attemptID: nil)
    }

    /// 最近记录的通道文案：优先 Track 1 实时只读快照；任务结束后回落到
    /// 一次性后台读取的只读历史快照（同 attemptID）。两处都不猜。
    private func recentChannelPresentation(
        for task: RestoreTaskSnapshot
    ) -> HighSpeedChannelPresentation {
        let live = usbLinkSpeed.displaySnapshot(
            attemptID: task.attemptID,
            canonicalECID: task.target.canonicalHex,
            modelIdentifier: task.target.productType)
        let livePresentation = HighSpeedChannelPresentation.make(
            HighSpeedChannelObservation.make(display: live))
        if livePresentation.isVisible {
            return livePresentation
        }
        guard let record = recentHistoryRecords.first(where: {
            $0.attemptID == task.attemptID
        }) else {
            return .hidden
        }
        return PortHistoryFormat.channelPresentation(record)
    }

    /// 一次性后台读取只读历史快照（只读、不写盘、不联网）。夹具模式跳过，
    /// 避免把本机真实历史带入截图。
    @MainActor
    private func loadRecentHistorySnapshotIfNeeded() async {
        guard !didLoadRecentHistory else { return }
        didLoadRecentHistory = true
        guard !UIFixture.isActive else { return }
        recentHistoryRecords =
            (try? await RestoreHistoryStore().records()) ?? []
        // 深诊来源：复用既有后台重扫入口（只读目录索引，不写盘），
        // 让全新启动的主页也能列出最近一次深度诊断。
        if deepRestoreHistory.records.isEmpty {
            deepRestoreHistory.refreshInBackground()
        }
    }

    private func taskRecordSummary(_ task: RestoreTaskSnapshot) -> String {
        var parts: [String] = []
        parts.append(L10n.t(task.operation == .revive ? "唤醒" : "恢复"))
        parts.append(L10n.localizedPortName(task.target.portDisplayName))
        if let outcome = task.outcome {
            parts.append(L10n.t(PortHistoryFormat.outcomeTitle(outcome)))
        } else {
            parts.append(L10n.t("执行中"))
        }
        if let firmware = QuickRestoreSuccessPolicy.firmwareText(for: task),
           !firmware.isEmpty {
            parts.append(firmware)
        }
        return parts.joined(separator: " · ")
    }

    private func outcomeTone(_ outcome: RestoreOutcome) -> Color {
        switch outcome {
        case .success: return visual.stateSuccess
        case .failure: return visual.stateError
        case .canceled: return visual.textTertiary
        case .unknown: return visual.stateDFU
        }
    }

    /// R11.31.20（C3）：阶段折叠流入口。展开时从展示层（只读内存记录）派生
    /// 1 行/阶段；零改动 `RestoreLiveLogRecord` 与文本渲染器。
    @ViewBuilder
    private func phaseFoldSection(attemptID: UUID) -> some View {
        Button {
            showPhaseFold.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: showPhaseFold
                      ? "chevron.down" : "chevron.right")
                    .font(font(8.5, weight: .semibold))
                Text(showPhaseFold
                     ? L10n.t("收起阶段折叠流")
                     : L10n.t("展开阶段折叠流"))
                    .font(font(10, weight: .medium))
            }
            .foregroundStyle(visual.accentPrimary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("workbench-phase-fold-toggle")
        if showPhaseFold {
            let rows = RestorePhaseFold.rows(
                from: RestoreLiveChineseTimeline.shared
                    .records(for: attemptID))
            if rows.isEmpty {
                Text(L10n.t("暂无可识别阶段；阶段折叠流只折叠可识别的进度阶段。"))
                    .font(font(9.5))
                    .foregroundStyle(visual.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("workbench-phase-fold-empty")
            } else {
                VStack(alignment: .leading, spacing: scaled(2)) {
                    ForEach(rows) { row in
                        phaseFoldRow(row)
                    }
                }
                .accessibilityIdentifier("workbench-phase-fold-rows")
            }
        }
    }

    private func phaseFoldRow(_ row: RestorePhaseFoldRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: scaled(6)) {
            Text(row.title)
                .font(font(10, weight: .semibold))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(1)
            Text(row.latestPercentText ?? "—")
                .font(font(10, design: .monospaced))
                .foregroundStyle(visual.accentPrimary)
            Spacer(minLength: 4)
            Text(row.durationText.map { L10n.t("阶段耗时 ") + $0 }
                 ?? L10n.t("阶段耗时 —"))
                .font(font(9.5, design: .monospaced))
                .foregroundStyle(visual.textTertiary)
            Text("\(row.recordCount)" + L10n.t(" 条"))
                .font(font(9, design: .monospaced))
                .foregroundStyle(visual.textTertiary)
                .lineLimit(1)
        }
        .accessibilityIdentifier("workbench-phase-fold-row-" + row.id)
    }

    private var usbTreeDetailText: String {
        if panorama.busy { return L10n.t("正在读取…") }
        guard panorama.updated != nil else {
            return L10n.t("尚未读取；展开后按需读取")
        }
        return "\(panorama.nodes.count) 个节点 · " + L10n.t("只读快照")
    }

    private func requestFirmwareLibraryIfNeeded() async {
        guard !didRequestFirmwareLibrary else { return }
        didRequestFirmwareLibrary = true
        guard restore.firmwareLibraryEntries.isEmpty else { return }
        await restore.loadFirmwareLibrary()
    }

    // MARK: - 顶部信息

    private var viewingPortBanner: some View {
        VStack(spacing: 0) {
            HStack(spacing: scaled(6)) {
                Image(systemName: "eye")
                    .font(font(11, weight: .semibold))
                    .foregroundStyle(visual.accentPrimary)
                Text(L10n.t("正在查看") + " " + (viewedPortLabel ?? L10n.t("未知端口")))
                    .font(font(12, weight: .semibold))
                    .foregroundStyle(visual.textSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if let controlPortLabel {
                    Text("· " + L10n.t("物理控制") + " " + controlPortLabel)
                        .font(font(11.5))
                        .foregroundStyle(visual.textTertiary)
                        .lineLimit(2)
                }
                Spacer(minLength: scaled(4))
                Button(L10n.t("返回控制端口")) { onReturnToControl() }
                    .buttonStyle(.plain)
                    .font(font(12, weight: .medium))
                    .foregroundStyle(visual.accentPrimary)
                    .accessibilityIdentifier("workbench-return-to-control-port")
            }
            .padding(.horizontal, scaled(16))
            .padding(.vertical, scaled(6))
            .background(
                visual.accentPrimary.opacity(increaseContrast ? 0.18 : 0.08)
            )
            .accessibilityIdentifier("workbench-viewing-port-banner")

            Rectangle()
                .fill(visual.hairline)
                .frame(height: visual.dividerThickness)
        }
    }

    private var densityPickerRow: some View {
        HStack(spacing: scaled(8)) {
            Text(L10n.t("显示密度"))
                .font(font(
                    PortDeviceTypography.secondaryBodySize,
                    weight: .medium))
                .foregroundStyle(visual.textTertiary)
            Spacer()
            Picker("", selection: $observation.density) {
                ForEach(PortDisplayDensity.allCases) { density in
                    Text(L10n.t(density.title)).tag(density)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(zoomScale > PortDeviceZoom.standard.scale + 0.001
                ? .small
                : .mini)
            .id(language.resolvedCode)
            .frame(width: scaled(154))
            .accessibilityIdentifier("workbench-density")
        }
        .padding(.horizontal, scaled(16))
        .padding(.vertical, scaled(7))
    }

    private var portDetailToggle: some View {
        Button {
            portDetailExpanded.toggle()
        } label: {
            HStack(spacing: scaled(6)) {
                Text(L10n.t("端口与设备详情"))
                    .font(font(
                        PortDeviceTypography.cardTitleSize,
                        weight: .semibold))
                    .foregroundStyle(visual.textSecondary)
                Text(detailSummary)
                    .font(font(PortDeviceTypography.cardMetaSize))
                    .foregroundStyle(visual.textTertiary)
                    .lineLimit(1)
                Spacer(minLength: scaled(4))
                if !device.unassignedDFUTargets.isEmpty {
                    Text("\(device.unassignedDFUTargets.count) DFU")
                        .font(font(PortDeviceTypography.cardMetaSize, weight: .semibold))
                        .foregroundStyle(visual.stateDFU)
                }
                Image(systemName: portDetailExpanded ? "chevron.up" : "chevron.down")
                    .font(font(9.5, weight: .semibold))
                    .foregroundStyle(visual.textTertiary)
            }
            .padding(.horizontal, scaled(16))
            .padding(.vertical, scaled(7))
            .frame(minHeight: scaled(28))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("workbench-port-detail-summary")
    }

    /// 详情区跟随外层概览滚动；保留既有 `port-device-detail-scroll`
    /// 可访问性标识，避免既有布局检查与辅助功能定位失效。
    @ViewBuilder
    private var detailRegion: some View {
        VStack(spacing: 0) {
            if viewedPortKey != nil, observedPort == nil {
                unavailableViewedPortDetail
                    .padding(.horizontal, scaled(16))
                    .padding(.vertical, scaled(12))
            } else {
                SelectedPortDetailPane(
                    panorama: panorama,
                    port: observedPort,
                    density: observation.density,
                    showPanoramaSummary: false
                )
                .padding(.horizontal, scaled(16))
                .padding(.vertical, scaled(12))
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("port-device-detail-scroll")
    }

    private var detailSummary: String {
        guard let port = observedPort else {
            return viewedPortKey == nil ? L10n.t("未选择端口") : L10n.t("查看端口不可用")
        }
        let name = L10n.localizedPortName(device.label(for: port))
        if let observed = device.observedDevice(for: port) {
            return "\(name) · \(observed.mode.title)"
        }
        return "\(name) · \(L10n.t("空闲"))"
    }

    private var observedPort: LiveHostPort? {
        // 明确查看的端口优先；若该端口已消失，返回 nil（显示"不可用"），
        // 绝不回退到控制端口的设备信息。
        if viewedPortKey != nil {
            guard let key = viewedPortKey,
                  let viewed = device.orderedDisplayPorts.first(where: { $0.id == key }) else {
                return nil
            }
            return viewed
        }
        let portID = observation.observationPortID(
            controlPortID: device.selectedLiveKey,
            availablePortIDs: device.orderedDisplayPorts.map(\.id))
        return portID.flatMap { key in
            device.orderedDisplayPorts.first { $0.id == key }
        }
    }

    private var isViewingNonControlPort: Bool {
        guard let viewedPortKey else { return false }
        return viewedPortKey != controlPortID
    }

    private var unavailableViewedPortDetail: some View {
        VStack(alignment: .leading, spacing: scaled(6)) {
            Text(L10n.t("查看端口当前不可用"))
                .font(font(14, weight: .semibold))
                .foregroundStyle(visual.textPrimary)
            Text(L10n.t("该端口已不在当前设备列表中；此处不显示该端口的设备详情。"))
                .font(font(PortDeviceTypography.detailBodySize))
                .foregroundStyle(visual.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(L10n.t("物理控制") + " " + (controlPortLabel ?? L10n.t("未知端口")))
                .font(font(11.5))
                .foregroundStyle(visual.textTertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("workbench-viewed-port-unavailable")
    }

    private var viewedPortLabel: String? {
        guard let viewedPortKey,
              let port = device.orderedDisplayPorts.first(where: { $0.id == viewedPortKey }) else {
            return nil
        }
        return L10n.localizedPortName(device.label(for: port))
    }

    private var controlPortLabel: String? {
        guard let port = device.orderedDisplayPorts.first(where: { $0.id == controlPortID }) else {
            return nil
        }
        return L10n.localizedPortName(device.label(for: port))
    }

    private var treeEmptyStateText: String? {
        guard
            let observedPort,
            device.observedDevice(for: observedPort) != nil
        else {
            return nil
        }
        return L10n.t("USB 观察已看到设备，但接口树尚无可靠物理归属。")
    }
}

private struct DFUContextCueView: View {
    let message: String
    let palette: WorkbenchPalette
    let visual: MRAVisualTokens
    let reduceTransparency: Bool
    let increaseContrast: Bool
    let open: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "bolt.shield.fill")
                .foregroundStyle(visual.stateSuccess)
            Text(L10n.t(message))
                .font(.system(size: 9.7, weight: .semibold))
                .foregroundStyle(visual.textSecondary)
            Spacer()
            Button(L10n.t("前往固件与恢复"), action: open)
                .buttonStyle(.link)
                .font(.system(size: 9.4, weight: .semibold))
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(visual.textTertiary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(L10n.t("关闭提示"))
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(
            reduceTransparency
                ? visual.surfaceSubtle
                : visual.stateSuccess.opacity(0.06),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    increaseContrast
                        ? visual.hairlineStrong
                        : visual.stateSuccess.opacity(0.22),
                    lineWidth: increaseContrast ? 1 : 0.6
                )
        }
    }
}

/// R11.25：未归属 DFU 端口绑定卡（端口与设备页）。
///
/// 只读展示 ECID / USB location / 推测接口与未归属原因，并允许把该 location
/// 绑定到**已配置的现有物理端口**，或解除错误归属。所有写操作都走
/// `DeviceControlModel` 的校准绑定 API，由 `CalibrationStore` 走既有保存路径；
/// 这里不发送任何设备指令，也不新增合成端口行。
private struct UnassignedDFUBindingCard: View {
    @EnvironmentObject private var device: DeviceControlModel
    @EnvironmentObject private var calibration: CalibrationStore
    @EnvironmentObject private var restore: RestoreWorkspaceModel
    @EnvironmentObject private var language: LanguageStore
    /// R11.24：端口页专用缩放环境值；卡片随 100% / 115% / 130% 一起缩放。
    @Environment(\.portDeviceZoomScale) private var zoomScale

    let onOpenPortCalibration: () -> Void
    let visual: MRAVisualTokens
    let increaseContrast: Bool

    @State private var feedback: UnassignedDFUBindingFeedback?
    @State private var feedbackToken = UUID()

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

    private var blockedReasonKey: String? {
        if restore.isRestoreTaskActive {
            return UnassignedDFUBindingText.blockedByRestoreKey
        }
        if device.actionInFlight {
            return UnassignedDFUBindingText.blockedByActionKey
        }
        return nil
    }

    private var projection: UnassignedDFUBindingCardProjection {
        UnassignedDFUBindingPresentation.card(
            targets: device.unassignedDFUTargets,
            livePorts: device.livePorts,
            // 只列已配置的现有物理端口：候选完全由模型层给出，视图不拼接、
            // 不伪造任何端口行。
            candidatePorts: device.candidateExistingPortsForUnassignedLocation,
            calibrationPorts: calibration.ports,
            blockedReasonKey: blockedReasonKey)
    }

    var body: some View {
        let projection = projection
        Group {
            if !projection.targets.isEmpty || feedback != nil {
                cardContent(projection)
                    .padding(
                        .horizontal,
                        scaled(PortDevicePageLayout.contentInset))
                    .padding(.bottom, scaled(8))
            }
        }
        .onChange(of: projection.targets.map(\.id)) { _, targetIDs in
            // 设备消失时提示随之收敛；成功反馈保留到计时结束，失败反馈
            // 只有目标仍在时才有意义。
            guard let feedback, feedback.kind != .success,
                  !targetIDs.contains(feedback.targetID) else { return }
            self.feedback = nil
        }
    }

    private func cardContent(
        _ projection: UnassignedDFUBindingCardProjection
    ) -> some View {
        VStack(alignment: .leading, spacing: scaled(6)) {
            HStack(spacing: scaled(6)) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(font(11.5, weight: .semibold))
                    .foregroundStyle(visual.stateDFU)
                Text(L10n.t(UnassignedDFUBindingText.titleKey))
                    .font(font(
                        PortDeviceTypography.cardTitleSize,
                        weight: .semibold))
                    .foregroundStyle(visual.stateDFU)
                    .lineLimit(1)
                if !projection.targets.isEmpty {
                    Text("\(projection.targets.count)")
                        .font(font(
                            PortDeviceTypography.cardMetaSize,
                            weight: .semibold))
                        .foregroundStyle(visual.stateDFU)
                        .padding(.horizontal, scaled(5))
                        .frame(minHeight: scaled(17))
                        .background(
                            visual.stateDFU.opacity(0.14), in: Capsule())
                }
                Spacer(minLength: scaled(4))
                Button(L10n.t(UnassignedDFUBindingText.openCalibrationKey)) {
                    onOpenPortCalibration()
                }
                .buttonStyle(.plain)
                .font(font(12, weight: .medium))
                .foregroundStyle(visual.accentPrimary)
                .accessibilityIdentifier(UnassignedDFUBindingA11y.openCalibration)
            }
            .accessibilityIdentifier(UnassignedDFUBindingA11y.title)

            Text(L10n.t(UnassignedDFUBindingText.subtitleKey))
                .font(font(PortDeviceTypography.secondaryBodySize))
                .foregroundStyle(visual.textTertiary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(UnassignedDFUBindingA11y.subtitle)

            ForEach(projection.targets) { target in
                targetRow(
                    target,
                    blockedReasonKey: projection.blockedReasonKey)
            }

            if let feedback {
                feedbackRow(feedback)
            }

            Text(L10n.t(UnassignedDFUBindingText.bindHintKey))
                .font(font(PortDeviceTypography.secondaryBodySize))
                .foregroundStyle(visual.textTertiary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, scaled(12))
        .padding(.vertical, scaled(9))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            visual.surfaceSubtle.opacity(increaseContrast ? 1 : 0.55),
            in: RoundedRectangle(cornerRadius: scaled(9), style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: scaled(9), style: .continuous)
                .strokeBorder(
                    increaseContrast
                        ? visual.hairlineStrong
                        : visual.stateDFU.opacity(0.28),
                    lineWidth: increaseContrast ? 1 : 0.8)
        }
        .accessibilityIdentifier(UnassignedDFUBindingA11y.card)
    }

    private func targetRow(
        _ target: UnassignedDFUBindingTargetProjection,
        blockedReasonKey: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: scaled(4)) {
            HStack(alignment: .firstTextBaseline, spacing: scaled(6)) {
                Text(target.modeTitle)
                    .font(font(
                        PortDeviceTypography.cardMetaSize,
                        weight: .semibold,
                        design: .monospaced))
                    .foregroundStyle(visual.stateDFU)
                    .padding(.horizontal, scaled(5))
                    .frame(minHeight: scaled(17))
                    .background(
                        visual.stateDFU.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: scaled(4)))
                Text(target.productText)
                    .font(font(
                        PortDeviceTypography.secondaryBodySize,
                        weight: .medium))
                    .foregroundStyle(visual.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: scaled(4))
            }

            // ECID 与 USB location 都是关键字段：宽度足够时并排，130% 缩放
            // 或窄窗口时换行展示，绝不截断成无法核对的残值。
            ViewThatFits(in: .horizontal) {
                HStack(spacing: scaled(12)) {
                    ecidValue(target)
                    locationValue(target)
                }
                VStack(alignment: .leading, spacing: scaled(2)) {
                    ecidValue(target)
                    locationValue(target)
                }
            }

            inferredInterface(target)

            Text(L10n.t(target.reasonKey))
                .font(font(PortDeviceTypography.secondaryBodySize))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(UnassignedDFUBindingA11y.scoped(
                    UnassignedDFUBindingA11y.reasonPrefix, target.id))

            bindingControls(
                target,
                blockedReasonKey: blockedReasonKey)

            if let ownerSlot = target.ownerSlot {
                ownerRow(
                    target,
                    ownerSlot: ownerSlot,
                    blockedReasonKey: blockedReasonKey)
            }
        }
        .padding(.horizontal, scaled(8))
        .padding(.vertical, scaled(6))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            visual.textPrimary.opacity(increaseContrast ? 0.05 : 0.03),
            in: RoundedRectangle(cornerRadius: scaled(6), style: .continuous))
    }

    private func ecidValue(
        _ target: UnassignedDFUBindingTargetProjection
    ) -> some View {
        Text(target.ecidText)
            .font(font(
                PortDeviceTypography.cardMetaSize,
                weight: .semibold,
                design: .monospaced))
            .foregroundStyle(visual.textPrimary)
            .lineLimit(1)
            .textSelection(.enabled)
            .accessibilityIdentifier(UnassignedDFUBindingA11y.scoped(
                UnassignedDFUBindingA11y.ecidPrefix, target.id))
    }

    private func locationValue(
        _ target: UnassignedDFUBindingTargetProjection
    ) -> some View {
        Text(target.locationText)
            .font(font(
                PortDeviceTypography.cardMetaSize,
                weight: .medium,
                design: .monospaced))
            .foregroundStyle(visual.textSecondary)
            .lineLimit(1)
            .textSelection(.enabled)
            .accessibilityIdentifier(UnassignedDFUBindingA11y.scoped(
                UnassignedDFUBindingA11y.locationPrefix, target.id))
    }

    /// 「推测接口」只展示只读证据；真正的绑定由用户点选已配置物理端口完成。
    private func inferredInterface(
        _ target: UnassignedDFUBindingTargetProjection
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: scaled(4)) {
            Image(systemName: "scope")
                .font(font(10, weight: .semibold))
                .foregroundStyle(visual.textTertiary)
            Text(
                L10n.t(UnassignedDFUBindingText.inferredPrefixKey) + " · "
                    + L10n.t(target.inferredInterfaceKey)
                    + (target.inferredInterfaceDetail.map { " · " + $0 } ?? ""))
                .font(font(PortDeviceTypography.secondaryBodySize))
                .foregroundStyle(visual.textTertiary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(UnassignedDFUBindingA11y.scoped(
                    UnassignedDFUBindingA11y.inferredInterfacePrefix,
                    target.id))
        }
    }

    @ViewBuilder
    private func bindingControls(
        _ target: UnassignedDFUBindingTargetProjection,
        blockedReasonKey: String?
    ) -> some View {
        if target.portOptions.isEmpty {
            Text(L10n.t(UnassignedDFUBindingText.noCandidatesKey))
                .font(font(PortDeviceTypography.secondaryBodySize))
                .foregroundStyle(visual.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(UnassignedDFUBindingA11y.noCandidates)
        } else {
            HStack(spacing: scaled(8)) {
                if let quick = target.quickBindOption {
                    // R11.32A2（Fix 4.2）：已由运行期链路证据唯一匹配的物理口，
                    // 一键写入该 location 并立即完成归属。
                    Button {
                        applyBind(target: target, option: quick)
                    } label: {
                        Label(
                            L10n.t("绑定到 \(quick.physicalPort) 并记住"),
                            systemImage: "link.badge.plus")
                            .font(font(12, weight: .medium))
                    }
                    .buttonStyle(.borderless)
                    .disabled(blockedReasonKey != nil)
                    .help(L10n.t("把该 USB location 写入此物理口并立即完成归属"))
                    .accessibilityIdentifier(
                        UnassignedDFUBindingA11y.scoped(
                            "quick-bind-", target.id))
                }
                Menu {
                    // 只列已配置的现有物理端口（启用 + 数字 RID），不提供
                    // 任何合成 `dfu-<location>` 占位行。
                    ForEach(target.portOptions) { option in
                        Button {
                            applyBind(target: target, option: option)
                        } label: {
                            Text(portOptionTitle(option))
                        }
                        .accessibilityIdentifier(UnassignedDFUBindingA11y.scoped(
                            UnassignedDFUBindingA11y.bindOptionPrefix,
                            option.physicalPort))
                    }
                } label: {
                    Label(
                        L10n.t(UnassignedDFUBindingText.bindMenuKey),
                        systemImage: "link.badge.plus")
                        .font(font(12, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(blockedReasonKey != nil)
                .help(L10n.t(UnassignedDFUBindingText.bindHintKey))
                .accessibilityIdentifier(UnassignedDFUBindingA11y.scoped(
                    UnassignedDFUBindingA11y.bindMenuPrefix, target.id))
                Spacer(minLength: 0)
            }
            if let blockedReasonKey {
                Text(L10n.t(blockedReasonKey))
                    .font(font(PortDeviceTypography.secondaryBodySize))
                    .foregroundStyle(visual.stateDFU)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func ownerRow(
        _ target: UnassignedDFUBindingTargetProjection,
        ownerSlot: String,
        blockedReasonKey: String?
    ) -> some View {
        HStack(spacing: scaled(8)) {
            Text(
                L10n.t(UnassignedDFUBindingText.ownerPrefixKey)
                    + " · " + ownerSlot)
                .font(font(PortDeviceTypography.secondaryBodySize))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(1)
                .accessibilityIdentifier(UnassignedDFUBindingA11y.scoped(
                    UnassignedDFUBindingA11y.ownerPrefix, target.id))
            Button(L10n.t(UnassignedDFUBindingText.unbindKey)) {
                applyUnbind(location: target.location, targetID: target.id)
            }
            .buttonStyle(.borderless)
            .font(font(11.5, weight: .medium))
            .foregroundStyle(visual.stateDFU)
            .disabled(blockedReasonKey != nil)
            .accessibilityIdentifier(UnassignedDFUBindingA11y.scoped(
                UnassignedDFUBindingA11y.unbindPrefix, target.id))
            Spacer(minLength: 0)
        }
    }

    private func feedbackRow(
        _ feedback: UnassignedDFUBindingFeedback
    ) -> some View {
        let tone: Color
        let symbol: String
        switch feedback.kind {
        case .success:
            tone = visual.stateSuccess
            symbol = "checkmark.circle.fill"
        case .warning:
            tone = visual.stateDFU
            symbol = "exclamationmark.triangle.fill"
        case .info:
            tone = visual.textTertiary
            symbol = "info.circle"
        }
        return HStack(alignment: .firstTextBaseline, spacing: scaled(6)) {
            Image(systemName: symbol)
                .font(font(11, weight: .semibold))
                .foregroundStyle(tone)
            VStack(alignment: .leading, spacing: scaled(2)) {
                Text(
                    L10n.t(feedback.messageKey)
                        + (feedback.detail.map { " · " + $0 } ?? ""))
                    .font(font(
                        PortDeviceTypography.secondaryBodySize,
                        weight: .medium))
                    .foregroundStyle(visual.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let occupiedSlot = feedback.occupiedSlot {
                    Button(
                        L10n.t(UnassignedDFUBindingText.unbindKey)
                            + " · " + occupiedSlot
                    ) {
                        applyUnbind(
                            location: feedback.location,
                            targetID: feedback.targetID)
                    }
                    .buttonStyle(.borderless)
                    .font(font(11.5, weight: .medium))
                    .foregroundStyle(visual.stateDFU)
                    .accessibilityIdentifier(
                        UnassignedDFUBindingA11y.scoped(
                            UnassignedDFUBindingA11y.unbindPrefix,
                            "occupied-\(occupiedSlot)"))
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityIdentifier(UnassignedDFUBindingA11y.feedback)
    }

    private func portOptionTitle(_ option: UnassignedDFUPortOption) -> String {
        "\(L10n.localizedPortName(option.label)) · \(option.physicalPort) · RID \(option.rid)"
    }

    private func applyBind(
        target: UnassignedDFUBindingTargetProjection,
        option: UnassignedDFUPortOption
    ) {
        let outcome = device.bindUnassignedDFULocationOutcome(
            target.location,
            toExistingPhysicalPort: option.physicalPort)
        present(UnassignedDFUBindingOutcomeText.feedback(
            for: outcome,
            location: target.location,
            targetID: target.id))
    }

    private func applyUnbind(location: String, targetID: String) {
        let didUnbind = device.unbindUnassignedDFULocation(location)
        present(UnassignedDFUBindingOutcomeText.unbindFeedback(
            didUnbind: didUnbind,
            location: location,
            targetID: targetID))
    }

    private func present(_ newFeedback: UnassignedDFUBindingFeedback) {
        feedback = newFeedback
        let token = UUID()
        feedbackToken = token
        // 成功反馈短暂停留后自动消失；冲突/失败反馈保留到下一次操作。
        guard newFeedback.kind == .success else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            guard feedbackToken == token else { return }
            feedback = nil
        }
    }
}

private struct WorkbenchToast: View {
    let text: String
    let palette: WorkbenchPalette
    let visual: MRAVisualTokens
    let reduceTransparency: Bool
    let increaseContrast: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(visual.stateSuccess)
            Text(L10n.t(text))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(2)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 34)
        .workbenchSurface(
            palette: visual.derivedWorkbenchPalette(fallback: palette),
            radius: 10,
            strength: reduceTransparency ? 0 : 0.32,
            edgeGlow: 0.08,
            depth: 0.22,
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast
        )
    }
}

private extension RestoreOutcome {
    var displayTitle: String {
        switch self {
        case .success: return "Restore 成功"
        case .failure: return "Restore 失败"
        case .canceled: return "Restore 已取消"
        case .unknown: return "Restore 未知"
        }
    }
}

private extension RestoreTaskPhase {
    var displayTitle: String {
        switch self {
        case .userConfirmed: return "Restore 准备"
        case .processStarted: return "Restore 已启动"
        case .restoreActivityObserved: return "Restore 运行"
        case .terminal: return "Restore 已结束"
        }
    }
}

// MARK: - R11.31.20（C3）展示层阶段折叠（纯派生，零改动记录模型）

/// 折叠流的一行 = 一个阶段。只从 `RestoreLiveLogRecord`（进度类）派生：
/// 阶段 key、最新百分比、阶段耗时（首末记录时间戳差）与记录条数。
///
/// 边界：不新增/修改 `RestoreLiveLogRecord`，不改 `RestoreLiveLogTextRenderer`，
/// 不读取时间线之外的任何状态；全部为纯函数，便于单测。
struct RestorePhaseFoldRow: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let latestPercent: Int?
    let durationSeconds: TimeInterval?
    let recordCount: Int

    var latestPercentText: String? {
        latestPercent.map { "\($0)%" }
    }

    /// 阶段耗时展示：<1s 保留 2 位、<60s 保留 1 位、其余 mm:ss。
    /// 只有首末记录可解析且差值 > 0 时才有值（绝不猜 0）。
    var durationText: String? {
        guard let durationSeconds, durationSeconds > 0 else { return nil }
        if durationSeconds < 1 {
            return String(format: "%.2fs", durationSeconds)
        }
        if durationSeconds < 60 {
            return String(format: "%.1fs", durationSeconds)
        }
        let total = Int(durationSeconds.rounded())
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

/// 阶段 key：与 `RestoreLiveChineseTimeline.ingest` 内部按文案分类的阶段
/// 保持一致（dfu / asr / op78 / cfgutil-step），但这里是**只读派生**，
/// 不回头修改写入侧的任何行为。
enum RestorePhaseFold {
    enum StageKey: String, CaseIterable, Sendable {
        case dfu
        case asr
        case op78
        case cfgutilStep = "cfgutil-step"

        var title: String {
            switch self {
            case .dfu: return "DFU 引导传输"
            case .asr: return "系统镜像写入"
            case .op78: return "固件与系统卷写入"
            case .cfgutilStep: return "cfgutil 步骤"
            }
        }
    }

    static func stageKey(for record: RestoreLiveLogRecord) -> StageKey? {
        guard record.kind == .progress else { return nil }
        let text = record.chineseText
        if text.hasPrefix("DFU") { return .dfu }
        if text.contains("系统镜像") { return .asr }
        if text.contains("固件与系统卷") || text.contains("配置系统卷") {
            return .op78
        }
        return .cfgutilStep
    }

    /// 1 行/阶段，按阶段首次出现顺序返回。
    static func rows(from records: [RestoreLiveLogRecord]) -> [RestorePhaseFoldRow] {
        var order: [StageKey] = []
        var counts: [String: Int] = [:]
        var firstDate: [String: Date] = [:]
        var lastDate: [String: Date] = [:]
        var latestPercent: [String: Int] = [:]
        for record in records {
            guard let key = stageKey(for: record) else { continue }
            let id = key.rawValue
            if counts[id] == nil { order.append(key) }
            counts[id, default: 0] += 1
            if let date = date(from: record.timestampText) {
                if firstDate[id] == nil { firstDate[id] = date }
                if lastDate[id].map({ date > $0 }) ?? true {
                    lastDate[id] = date
                }
            }
            if let percent = percent(in: record.chineseText) {
                latestPercent[id] = percent
            }
        }
        return order.map { key in
            let id = key.rawValue
            let duration: TimeInterval? = {
                guard let first = firstDate[id],
                      let last = lastDate[id] else { return nil }
                let delta = last.timeIntervalSince(first)
                return delta > 0 ? delta : nil
            }()
            return RestorePhaseFoldRow(
                id: id,
                title: key.title,
                latestPercent: latestPercent[id],
                durationSeconds: duration,
                recordCount: counts[id] ?? 0)
        }
    }

    /// 记录里的时间戳文本是 `yyyy-MM-dd HH:mm:ss.SSS`（可缺毫秒）。
    static func date(from timestampText: String) -> Date? {
        let trimmed = timestampText.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for format in ["yyyy-MM-dd HH:mm:ss.SSS", "yyyy-MM-dd HH:mm:ss"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return date }
        }
        return nil
    }

    /// 取文案里第一个 `数字%` 作为最新百分比（0...100 之外忽略）。
    static func percent(in text: String) -> Int? {
        guard let regex = try? NSRegularExpression(
            pattern: #"(\d+)\s*%"#) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let digitsRange = Range(match.range(at: 1), in: text),
              let value = Int(text[digitsRange]),
              (0...100).contains(value) else { return nil }
        return value
    }
}

// MARK: - R11.32A6（Track 2）左栏微标签投影 + 软确认视图层门

/// R11.32A6（Track 2）：左栏接口行高速微标签的**视图层**投影。
///
/// 只隐藏普通速率 `正常 · 480M` 胶囊防挤断（`S4 · 左侧下方` 实测最窄），
/// 保留高速 `⚡10G`；不改 `PortRailHighSpeedState.microLabel` 语义、
/// 不改 44pt / 58pt 固定行高、不改 `port-rail-highspeed-*` AX 标识。
enum PortRailMicroBadgeProjection {
    static func text(for state: PortRailHighSpeedState) -> String? {
        switch state {
        case .highSpeedRestore:
            return "⚡10G"
        case .normalSpeedRestore, .none, .verifiedModelAvailable:
            return nil
        }
    }
}

/// R11.32A6（Track 2）：非 Apple 外设 / DP 显示器软确认的视图层状态机。
///
/// 纯交互编排：冻结目标 → 一次性防连点令牌 → `PortCommandSafetyGuard.evaluate`
/// → 放行直发 / 命中则非阻塞确认 → 「仍要发送」前重核冻结三元组与
/// `canControl`。`autoNavigation.arm(portID:)` 只在放行且即将执行前发生。
/// 依赖全部注入，单测可行为级断言「取消/关窗零发送」「目标变化拒发」等。
@MainActor
final class PortCommandSoftConfirmGate: ObservableObject {
    enum Outcome: Equatable {
        case sentImmediately
        case confirmedAndSent(deviceName: String)
        case canceled(deviceName: String)
        case targetChanged(deviceName: String)
        case duplicateIgnored
    }

    private(set) var isRunning = false
    private(set) var lastOutcome: Outcome?
    /// 观测计数（单测用于断言「防连点令牌真的拦住了第二次点击」）。
    private(set) var evaluateCount = 0
    private(set) var confirmCount = 0
    private(set) var sendCount = 0
    private(set) var armCount = 0

    func run(
        frozen: PortCommandSafetyTarget,
        evaluate: @escaping (PortCommandSafetyTarget) async -> PortCommandSafetyCheckResult,
        confirm: @escaping (String, NonAppleHazardKind) async -> Bool,
        currentTarget: @escaping () -> PortCommandSafetyTarget?,
        armAutoNavigation: ((String) -> Void)? = nil,
        perform: @escaping () -> Void
    ) async -> Outcome {
        if isRunning {
            let outcome = Outcome.duplicateIgnored
            lastOutcome = outcome
            return outcome
        }
        isRunning = true
        defer { isRunning = false }

        evaluateCount += 1
        let result = await evaluate(frozen)
        switch result {
        case .clearToSend:
            armBeforeSend(frozen: frozen, arm: armAutoNavigation)
            sendCount += 1
            perform()
            let outcome = Outcome.sentImmediately
            lastOutcome = outcome
            return outcome
        case .confirmNonAppleOrDisplay(let deviceName, let kind, _):
            confirmCount += 1
            let wantsSend = await confirm(deviceName, kind)
            guard wantsSend else {
                let outcome = Outcome.canceled(deviceName: deviceName)
                lastOutcome = outcome
                return outcome
            }
            guard let current = currentTarget(),
                  Self.matchesFrozenTarget(frozen, current) else {
                let outcome = Outcome.targetChanged(deviceName: deviceName)
                lastOutcome = outcome
                return outcome
            }
            armBeforeSend(frozen: frozen, arm: armAutoNavigation)
            sendCount += 1
            perform()
            let outcome = Outcome.confirmedAndSent(deviceName: deviceName)
            lastOutcome = outcome
            return outcome
        }
    }

    /// 冻结三元组 `(id, controller, portNumber, rid)` 一致性（校准位不作为
    /// 发送前置条件，仅随冻结值携带）。
    static func matchesFrozenTarget(
        _ frozen: PortCommandSafetyTarget,
        _ current: PortCommandSafetyTarget
    ) -> Bool {
        frozen.livePortID == current.livePortID
            && frozen.controller == current.controller
            && frozen.portNumber == current.portNumber
            && frozen.rid == current.rid
    }

    private func armBeforeSend(
        frozen: PortCommandSafetyTarget,
        arm: ((String) -> Void)?
    ) {
        guard let arm else { return }
        armCount += 1
        arm(frozen.livePortID)
    }
}
