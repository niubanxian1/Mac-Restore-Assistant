import AppKit
import Combine
import Foundation

struct RestoreTarget: Identifiable, Equatable, Sendable {
    let ecid: UInt64
    let canonicalHex: String
    let productType: String?
    let deviceClass: String?
    let boardID: Int?
    let chipID: Int?
    let locationID: String
    let connectionGeneration: UInt64
    let portKey: String?
    let portDisplayName: String
    let mode: ObservedDeviceMode
    let displayName: String
    let machineIdentifier: String?
    let identityProvenance: DeviceIdentityProvenance

    init(
        ecid: UInt64,
        canonicalHex: String,
        productType: String?,
        deviceClass: String?,
        boardID: Int?,
        chipID: Int?,
        locationID: String,
        connectionGeneration: UInt64,
        portKey: String?,
        portDisplayName: String,
        mode: ObservedDeviceMode,
        displayName: String,
        machineIdentifier: String? = nil,
        identityProvenance: DeviceIdentityProvenance = .unverifiedGeneric
    ) {
        self.ecid = ecid
        self.canonicalHex = canonicalHex
        self.productType = productType
        self.deviceClass = deviceClass
        self.boardID = boardID
        self.chipID = chipID
        self.locationID = locationID
        self.connectionGeneration = connectionGeneration
        self.portKey = portKey
        self.portDisplayName = portDisplayName
        self.mode = mode
        self.displayName = displayName
        self.machineIdentifier = machineIdentifier
        self.identityProvenance = identityProvenance
    }

    var id: String { canonicalHex }

    var displayIdentity: String {
        "\(displayName) · \(mode.title) · ECID \(canonicalHex)"
    }

    var portDescription: String {
        let location = locationID.isEmpty
            ? "USB location 未知"
            : "USB location \(locationID)"
        return "\(portDisplayName) · \(location)"
    }

    var firmwareIdentity: FirmwareTargetIdentity {
        FirmwareTargetIdentity(
            productType: productType,
            machineIdentifier: machineIdentifier,
            deviceClass: deviceClass,
            boardID: boardID,
            chipID: chipID,
            provenance: identityProvenance)
    }
}

struct RestoreBrowsePort: Identifiable, Equatable, Sendable {
    let key: String
    let displayName: String

    var id: String { key }
}

/// Fail-closed auto-selection. A single assigned target may be prepared
/// automatically; an unassigned target or any multi-target set requires an
/// explicit user selection.
enum RestoreTargetAutoSelection {
    static func autoSelectedID(
        in targets: [RestoreTarget],
        currentlySelected: String?
    ) -> String? {
        guard currentlySelected == nil,
              targets.count == 1,
              let only = targets.first,
              only.portKey != nil else { return nil }
        return only.id
    }
}

enum RestoreTargetError: Error, LocalizedError, Equatable {
    case observationFailed
    case staleSnapshot
    case targetMissing
    case targetDuplicated
    case invalidECID
    case wrongMode

    var errorDescription: String? {
        switch self {
        case .observationFailed: return "设备观察失败，无法建立启动前新鲜快照。"
        case .staleSnapshot: return "设备观察快照已过期；请刷新后再确认恢复。"
        case .targetMissing: return "所选 Restore 目标已不在最新设备观察中。"
        case .targetDuplicated: return "最新观察中出现重复 ECID，无法安全绑定单一目标。"
        case .invalidECID: return "所选目标的 ECID 无法规范化为正整数。"
        case .wrongMode: return "所选目标当前不在 DFU 或 Recovery 模式。"
        }
    }
}

enum RestoreSnapshotInspector {
    @MainActor
    static func targets(
        from devices: [ObservedDevice],
        portKeyResolver: (ObservedDevice) -> String? = { _ in nil },
        portDisplayNameResolver: (String) -> String = { _ in "端口未归属" }
    ) -> [RestoreTarget] {
        devices.compactMap { device -> RestoreTarget? in
            guard device.mode == .dfu || device.mode == .recovery,
                  let rawECID = device.ecid,
                  let identity = ECIDIdentity(hex: rawECID) else {
                return nil
            }
            let model = device.modelIdentifier
                ?? device.catalogDisplayName
                ?? MacDeviceCatalog.builtIn.record(
                    cpid: device.chipID, bdid: device.boardID)?.displayName
                ?? device.productType
                ?? device.product
            let portKey = portKeyResolver(device)
            let displayName = portKey.map(portDisplayNameResolver)
                ?? "端口未归属"
            let resolvedIdentity = MacIdentityResolver.resolve(
                device: device,
                historicalHint: nil)
            let liveIdentifier = liveMachineIdentifier(
                productType: device.productType,
                machineIdentifier: device.modelIdentifier,
                explicitMachineIdentifier: device.explicitMachineIdentifierRaw)
            return RestoreTarget(
                ecid: identity.value,
                canonicalHex: identity.canonicalHex,
                productType: device.productType
                    ?? liveIdentifier
                    ?? device.modelIdentifier,
                deviceClass: device.hardwareCode,
                boardID: device.boardID,
                chipID: device.chipID,
                locationID: device.locationID,
                connectionGeneration: device.connectionGeneration,
                portKey: portKey,
                portDisplayName: displayName,
                mode: device.mode,
                displayName: model,
                machineIdentifier:
                    liveIdentifier ?? resolvedIdentity.primaryModelIdentifier,
                identityProvenance:
                    liveIdentifier == nil
                        ? identityProvenance(from: resolvedIdentity.state)
                        : .liveConfirmed)
        }
    }

    @MainActor
    static func targets(
        from snapshot: ObservedDeviceReadSnapshot,
        portKeyResolver: (ObservedDevice) -> String? = { _ in nil },
        portDisplayNameResolver: (String) -> String = { _ in "端口未归属" }
    ) -> [RestoreTarget] {
        guard case .success(let devices) = snapshot.result else { return [] }
        return targets(
            from: devices,
            portKeyResolver: portKeyResolver,
            portDisplayNameResolver: portDisplayNameResolver)
    }

    static func validate(
        target: RestoreTarget,
        devices: [ObservedDevice]
    ) throws {
        let matches = targetsWithoutPortResolution(from: devices)
            .filter { $0.ecid == target.ecid }
        guard !matches.isEmpty else { throw RestoreTargetError.targetMissing }
        guard matches.count == 1 else { throw RestoreTargetError.targetDuplicated }
        guard matches[0].mode == .dfu || matches[0].mode == .recovery else {
            throw RestoreTargetError.wrongMode
        }
    }

    private static func targetsWithoutPortResolution(
        from devices: [ObservedDevice]
    ) -> [RestoreTarget] {
        devices.compactMap { device -> RestoreTarget? in
            guard device.mode == .dfu || device.mode == .recovery,
                  let rawECID = device.ecid,
                  let identity = ECIDIdentity(hex: rawECID) else {
                return nil
            }
            let resolvedIdentity = MacIdentityResolver.resolve(
                device: device,
                historicalHint: nil)
            let liveIdentifier = liveMachineIdentifier(
                productType: device.productType,
                machineIdentifier: device.modelIdentifier,
                explicitMachineIdentifier: device.explicitMachineIdentifierRaw)
            return RestoreTarget(
                ecid: identity.value,
                canonicalHex: identity.canonicalHex,
                productType: device.productType
                    ?? liveIdentifier
                    ?? device.modelIdentifier,
                deviceClass: device.hardwareCode,
                boardID: device.boardID,
                chipID: device.chipID,
                locationID: device.locationID,
                connectionGeneration: device.connectionGeneration,
                portKey: nil,
                portDisplayName: "端口未归属",
                mode: device.mode,
                displayName: device.modelIdentifier
                    ?? device.productType
                    ?? device.product,
                machineIdentifier:
                    liveIdentifier ?? resolvedIdentity.primaryModelIdentifier,
                identityProvenance:
                    liveIdentifier == nil
                        ? identityProvenance(from: resolvedIdentity.state)
                        : .liveConfirmed)
        }
    }

    private static func liveMachineIdentifier(
        productType: String?,
        machineIdentifier: String?,
        explicitMachineIdentifier: String?
    ) -> String? {
        let product = TargetModelCatalog.identifier(from: productType)
        let machine = TargetModelCatalog.identifier(from: machineIdentifier)
        let explicit = TargetModelCatalog.identifier(from: explicitMachineIdentifier)
        let strongValues = [product, machine, explicit].compactMap { $0 }
        guard let first = strongValues.first,
              strongValues.allSatisfy({
                  $0.caseInsensitiveCompare(first) == .orderedSame
              }) else {
            return nil
        }
        return first
    }

    private static func identityProvenance(
        from state: MacIdentityState
    ) -> DeviceIdentityProvenance {
        switch state {
        case .confirmedCurrent, .uniqueCurrentMatch:
            return .liveConfirmed
        case .historicalHintOnly:
            return .portHistoryAssisted
        case .candidates, .conflict, .unknown:
            return .unverifiedGeneric
        }
    }
}

enum RestoreTaskPhase: String, Equatable, Sendable {
    case userConfirmed = "USER_CONFIRMED"
    case processStarted = "PROCESS_STARTED"
    case restoreActivityObserved = "RESTORE_ACTIVITY_OBSERVED"
    case terminal = "TERMINAL"
}

struct RestoreTaskSnapshot: Identifiable, Equatable, Sendable {
    let id: UUID
    let attemptID: UUID
    let target: RestoreTarget
    let ipswURL: URL
    /// Explicit R9A payload. `nil` is the legacy local-IPSW projection.
    var payload: RestorePayload? = nil
    let ipswIdentity: IPSWFileIdentity?
    let firmwareLibraryEntryID: UUID?
    let buildManifestSHA256: String
    let wholeFileSHA256: String?
    var rawOutputDirectory: URL?
    let metadata: IPSWMetadata?
    let compatibility: HardwareCompatibility
    var backendLabel: String = "官方 cfgutil"
    var operation: RestoreOperation = .restore
    var prewarmFallbackReason: String? = nil
    var rlmStatus: RestoreRLMLogStatus
    var rlmOwnership: RestoreRLMOwnership
    var rlmFinalizedAt: RestoreLifecycleTimePoint?
    var rlmDrainDurationSeconds: TimeInterval?
    var rlmRawLogURL: URL?
    let rawPersistencePolicy: RestoreRawPersistencePolicy
    var rawEvidenceStatus: RestoreRawEvidenceStatus
    var rawArchive: RestoreArchiveRecord? = nil
    var rawArchiveMessage = ""
    var lifecycle: RestoreLifecycleTimes
    var attemptStage: PendingRestoreAttemptStage
    let userConfirmedAt: Date
    var processStartedAt: Date?
    var restoreActivityObservedAt: Date?
    var finishedAt: Date?
    var phase: RestoreTaskPhase
    var outcome: RestoreOutcome?
    var stepText = ""
    var stepCompleted = false
    var stageFraction: Double?
    var overallFraction: Double? = nil
    var lastOutputAt: Date?
    var exitCode: Int32?
    var terminationReason: RestoreTerminationReason = .unknown
    var sentSignals: [RestoreSentSignal] = []
    var failureText = ""
    var stdoutURL: URL?
    var stderrURL: URL?
    var stdoutSHA256 = ""
    var stderrSHA256 = ""
    var tailComplete = false
    var cfgutilOutputTail: [String] = []
    var cfgutilOutputSequence: UInt64 = 0
    var cancellationRequested = false
    var cancellationGraceExpired = false
    var forcedKill = false
    /// R11.31.20（C1）：写入/封印已完成但未等到权威终态时的展示标志。
    /// **仅展示**：不改变 `outcome`（仍为 `.unknown`），不参与成功判定。
    var completionUnconfirmed: Bool = false
    /// R11.32A3（P1-3）：终态确认来源（nil = 旧/未记录，绝不视为 helper 已确认）。
    var confirmationSource: RestoreConfirmationSource? = nil

    /// 只有当来源为「RSD 守卫推定完成」时返回契约统一披露文案。
    var confirmationDisclosure: String? {
        confirmationSource?.maintenanceDisclosure
    }
}

/// R11.31.20（C1）：`completionUnconfirmed` 的展示载体。
///
/// 语义：写入与封印已完成（或 60s 计时到期）但未收到权威终态回报，
/// 因此不得宣称成功，也不得清 UNKNOWN。`reason` 是展示用中文原因。
struct RestoreCompletionUnconfirmed: Equatable, Sendable {
    let reason: String
    let recordedAt: Date
}

/// R11.31.20（B2）：T2 完成后自动发送重启请求的持久化偏好 key。
enum T2AutoRebootPreference {
    static let key = "ui.t2AutoRebootAfterCompletion"
}

extension RestoreTaskSnapshot {
    var restorePayloadDisplayName: String {
        payload?.displayName ?? ipswURL.lastPathComponent
    }

    /// R11.24：启动前的预热路由结果只属于本次 attempt。nil 表示正常官方
    /// 通道（强制官方 / 引擎关闭 / 版本不支持 / 尚未预热），不是失败。
    mutating func applyPrewarmRouting(_ decision: PrewarmRoutingDecision) {
        prewarmFallbackReason = decision.preStartFallbackReason
    }
}

enum PendingRestoreAttemptStage: String, Equatable, Sendable {
    case userConfirmed = "USER_CONFIRMED"
    case waitingForFreshHeartbeat
    case validatingPreflight
    case preparingRLM
    case readyToLaunch
    case processLaunching
    case processRunning
    case processExited
    case bothStreamsEOF
    case outcomeConfirmed
    case finalizingEvidence
    case completed
}

struct PendingRestoreAttempt: Identifiable, Equatable, Sendable {
    let attemptID: UUID
    let taskID: UUID
    let target: RestoreTarget
    let canonicalECID: String
    let stablePortKey: String?
    let portDisplayName: String
    let ipswURL: URL
    var payload: RestorePayload? = nil
    let ipswIdentity: IPSWFileIdentity?
    let firmwareLibraryEntryID: UUID?
    let buildManifestSHA256: String
    let rawPersistencePolicy: RestoreRawPersistencePolicy
    let userConfirmedAt: RestoreLifecycleTimePoint
    var stage: PendingRestoreAttemptStage
    var lifecycle: RestoreLifecycleTimes
    var cancelRequestedAt: RestoreLifecycleTimePoint?
    var launchPermitted = true
    /// R11.31.20（B2）：attempt 创建后冻结的物理端口绑定（自动重启唯一目标来源）。
    /// 只能在 attempt 创建后由 `portBindingResolver` 解析填入；绝不读界面选中端口。
    var frozenPortBinding: FrozenRestorePortBinding? = nil

    var id: UUID { attemptID }

    var cancelRequested: Bool {
        cancelRequestedAt != nil
    }
}

@MainActor
protocol RestoreRLMPreparing: AnyObject {
    func prepare(taskID: UUID, canonicalECID: String) async -> RestoreRLMBinding
    func prepare(
        taskID: UUID,
        canonicalECID: String,
        saveRequested: Bool
    ) async -> RestoreRLMBinding
    func finish(taskID: UUID, outcome: RestoreOutcome) async
    func finalization(
        taskID: UUID,
        timeout: TimeInterval
    ) async -> RestoreRLMFinalization?
}

extension RestoreRLMCoordinator: RestoreRLMPreparing {}

extension RestoreRLMPreparing {
    func prepare(
        taskID: UUID,
        canonicalECID: String,
        saveRequested: Bool
    ) async -> RestoreRLMBinding {
        await prepare(taskID: taskID, canonicalECID: canonicalECID)
    }

    func finalization(
        taskID: UUID,
        timeout: TimeInterval
    ) async -> RestoreRLMFinalization? {
        nil
    }
}

struct RestoreConfirmationToken: Equatable, Sendable {
    let tokenID: UUID
    let targetID: String
    let canonicalECID: String
    let portKey: String?
    let connectionGeneration: UInt64
    let ipswURL: URL
    let fileIdentity: IPSWFileIdentity
    let buildManifestSHA256: String
    let rawSaveRequested: Bool
    let operation: RestoreOperation
    let createdAt: Date
    /// R11.32A3（P1-1 Core）：冻结时的硬件兼容性（确认内容不得回读全局状态）。
    var compatibility: HardwareCompatibility = HardwareCompatibility(
        status: .unverified, message: "")
    /// R11.31.20（B2）：确认冻结时的物理端口绑定（预检用）。
    /// 权威冻结值以 attempt 创建后的 `PendingRestoreAttempt.frozenPortBinding` 为准；
    /// 默认 nil 保持既有构造兼容。
    var frozenPortBinding: FrozenRestorePortBinding? = nil
}

/// R11.32A3（P1-1 Core）：按「本次冻结的目标 + 该目标自己的固件草稿」
/// 生成的启动确认弹窗内容。
///
/// 唯一真源是冻结确认令牌与该目标的 `RestoreFirmwareDraft`；
/// **绝不读取全局 `selectedTarget` / `firmwareURL`**，多机并行时不会串目标。
struct RestoreStartConfirmationContent: Equatable, Sendable {
    /// 冻结令牌的目标 ID。
    let targetID: String
    let operation: RestoreOperation
    /// 冻结目标快照（与令牌 targetID 一致的那一个）。
    let target: RestoreTarget
    /// 该目标自己的固件草稿文件。
    let firmwareURL: URL
    let firmwareFileName: String
    let firmwareVersionText: String
    let canonicalECID: String
    let chipIDText: String
    let boardIDText: String
    let portKey: String?
    let portDisplayName: String
    let compatibility: HardwareCompatibility
    /// 确认前必须展示的警告（`.unverified` 多机场景为人工确认文案）。
    let confirmationWarning: String
    let title: String
    let confirmButtonTitle: String
    /// 完整弹窗正文（目标 / ECID / CPID / BDID / 固件文件名 / 警告）。
    let message: String
    let autoRebootNotice: String?
}

/// R11.32A3（P1-6 Core）：后台导出结果的值快照（跨 Task.detached 只传值）。
struct RestoreRawExportSnapshot: Equatable, Sendable {
    let url: URL
    let bytes: Int64
    let sha256: String
}

/// R11.32A3（P1-6 Core）：原始日志导出阶段（供 UI 显示「导出中」）。
enum RestoreRawExportPhase: Equatable, Sendable {
    case idle
    case exporting
    case succeeded
    case failed
}

struct RestoreRawExportStatus: Equatable, Sendable {
    let attemptID: UUID
    let phase: RestoreRawExportPhase
    let message: String
}

// MARK: - R11.25 固件库展示与批量管理（契约 B 节）

/// 固件库行的纯投影。UI 与测试共用同一份投影，避免展示逻辑漂移；
/// 不保存任何选择状态，也不参与推荐/校验。
struct FirmwareLibraryRowPresentation: Equatable {
    let entryID: UUID
    let title: String
    let ipswSizeText: String
    let directoryPath: String
    let prewarmStatusText: String
    let locationBadge: String
}

struct FirmwareBatchPrewarmResult: Equatable {
    let queued: Int
    let skipped: Int
    /// R11.31.7（P1-4）：按原因分类的汇总文案（已加入队列 / 已有缓存 / 逐条跳过原因）。
    var summaryText: String = ""
}

struct FirmwareBatchReleaseResult: Equatable {
    let released: Int
    let freedBytes: Int64
}

struct FirmwareBatchTrashResult: Equatable {
    let trashed: Int
    let bytes: Int64
}

/// 批量固件管理的失败原因（只用于 UI 展示；不会触发任何设备动作）。
enum FirmwareBatchMutationError: Error, LocalizedError, Equatable {
    case restoreInProgress

    var errorDescription: String? {
        switch self {
        case .restoreInProgress:
            return "刷机任务进行中，批量固件管理已禁用。"
        }
    }
}

/// 批量预热/释放所需的预热管理器能力。生产环境恒为
/// `PrewarmBundleManager.shared`；测试注入记录型实现，避免触碰用户真实缓存。
@MainActor
protocol FirmwareBatchPrewarmServicing: AnyObject {
    var activePrewarmPath: String? { get }
    var activePrewarmFraction: Double { get }
    var queuedPrewarmPaths: [String] { get }
    func prewarmEligibility(
        for ipswURL: URL
    ) -> PrewarmBundleManager.PrewarmEligibility
    /// R11.31.7（P1-4）：同步入队决策。绝不在此路径做整包 SHA-256 或 `ditto`。
    func enqueuePrewarm(ipswURL: URL) -> PrewarmEnqueueDecision
    func record(forIPSWAt url: URL) -> PrewarmBundleRecord?
    func removeAsync(bundleKey: String) async -> Bool
}

extension FirmwareBatchPrewarmServicing {
    /// 逐条串行入队并汇总原因；默认实现只调用 `enqueuePrewarm`，不并发。
    func enqueuePrewarmBatch(ipswURLs: [URL]) -> PrewarmBatchEnqueueSummary {
        PrewarmBatchEnqueueSummary(items: ipswURLs.map { url in
            PrewarmBatchItemDecision(
                ipswPath: url.standardizedFileURL.path,
                decision: enqueuePrewarm(ipswURL: url))
        })
    }
}

extension PrewarmBundleManager: FirmwareBatchPrewarmServicing {}

/// R11.32A2 补充（修补 2.2）：restore 启动兼容性门禁的唯一纯函数。
///
/// - `.compatible` → 放行；
/// - `.unverified` + 人工确认资格（DFU/Recovery + ECID + 有效 IPSW + 无平台冲突）→ 放行；
/// - `.incompatible` → 永远拒绝（不提供绕过）。
enum RestoreStartCompatibilityGate {
    static func allowsStart(
        compatibility: HardwareCompatibility,
        manualConfirmationEligible: Bool
    ) -> Bool {
        switch compatibility.status {
        case .compatible: return true
        case .unverified: return manualConfirmationEligible
        case .incompatible: return false
        }
    }
}

@MainActor
final class RestoreWorkspaceModel: ObservableObject {
    @Published private(set) var availableTargets: [RestoreTarget] = []
    /// A1：最近一次观测失败时保留上次目标，并显式标记「待确认」。
    @Published private(set) var targetObservationIsStale = false
    var targetObservationDisclosure: String {
        targetObservationIsStale ? L10n.t("上次观测 · 待确认") : ""
    }
    @Published private(set) var availableBrowsePorts: [RestoreBrowsePort] = []
    @Published private(set) var browsePortScope: String?
    @Published private(set) var selectedTargetID: String?
    @Published private(set) var hasUserRestorePreparationContext = false
    @Published private(set) var lockedTarget: RestoreTarget?
    @Published private(set) var firmwareURL: URL?
    @Published private(set) var firmwareMetadata: IPSWMetadata?
    @Published private(set) var firmwareValidity: IPSWFileValidity = .unverified
    @Published private(set) var firmwareFileIdentity: IPSWFileIdentity?
    @Published private(set) var buildManifestSHA256 = ""
    @Published private(set) var hardwareCompatibility = HardwareCompatibility(
        status: .unverified,
        message: "请选择目标设备和本地 IPSW。")
    @Published private(set) var firmwareCandidates: [URL] = []
    @Published private(set) var firmwareLibraryEntries: [FirmwareLibraryEntry] = []
    /// R11.31.2A：手动「重新扫描」进行中（视图转圈 / 防止重复触发）。
    @Published private(set) var isRescanning = false

    /// R11.31.2 截图夹具：仅在 UIFixture 进程内注入固件面板完成反馈。
    /// 条目保持真实库投影（只展示在线可用固件），完成统计按当前可见条目数
    /// 生成，保证截图数字与列表一致；不写任何持久化索引。
    func installFirmwarePanelUIFixture() {
        guard UIFixture.isActive else { return }
        isRescanning = false
        lastRescanSummary =
            "扫描完成：可用 \(visibleFirmwareLibraryEntries.count) 个固件，已清理 7 个失效条目"
    }
    /// R11.31.2A：最近一次重扫完成的中文单行反馈（含可用 N / 清理 M）。
    @Published private(set) var lastRescanSummary: String?
    @Published private(set) var firmwareLibraryEntryID: UUID?
    @Published private(set) var firmwareSelectionSource: FirmwareSelectionSource = .none
    @Published private(set) var recommendedFirmware: FirmwareRecommendation?
    @Published private(set) var firmwareLibraryMessage = ""
    @Published private(set) var firmwareLibraryRoots: [URL] = []
    @Published private(set) var isFirmwareDiscoveryActive = false
    @Published private(set) var firmwareDiscoveryMessage = ""
    @Published var autoScanFirmwareOnLaunch: Bool =
        (UserDefaults.standard.object(forKey: "firmware.autoScanOnLaunch") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(
                autoScanFirmwareOnLaunch,
                forKey: "firmware.autoScanOnLaunch")
        }
    }
    @Published private(set) var firmwareDrafts: [String: RestoreFirmwareDraft] = [:]
    @Published private(set) var firmwareDraftMessage = ""
    private(set) var firmwareDraftMessageKey: String?
    @Published private(set) var firmwarePreferenceIssue = ""
    @Published private(set) var firmwareReferenceResolutions:
        [String: FirmwareReferenceResolution] = [:]
    @Published private(set) var executionSlot: RestoreExecutionSlot?
    @Published private(set) var secondaryTask: RestoreTaskSnapshot?
    @Published private(set) var secondaryAttempt: PendingRestoreAttempt?
    private(set) var secondaryAttemptID: UUID?
    private var secondaryCancelLatched = false
    private(set) var lastSecondaryTaskSnapshot: RestoreTaskSnapshot?
    private var secondaryCore: RestoreDualRestoreCore?
    private var secondaryDraft: RestoreFirmwareDraft?
    /// R11.32A3（P1-3）：次任务实际使用的预热引擎（用于读取守卫推定来源）。
    private var secondaryPrewarmEngineRef: PrewarmRestoreEngine?
    private var primaryCoordinatorSessionID: UUID?
    private var secondaryCoordinatorSessionID: UUID?
    private var activePrewarmEngine: PrewarmRestoreEngine?
    private(set) var leaseShareCount = 0
    var activeLeaseShareCount: Int { leaseShareCount }
    /// R11.31.20b（P1-1）：本会话当前持有机器租约份额的 attemptID 集合。
    ///
    /// 事务锁存读取时排除这些 attempt 的在制事务，避免把本会话正在进行的恢复
    /// 误判为「外来 UNKNOWN 事务」而点亮锁定横幅 / 拒绝解锁。只在
    /// `acquireLeaseShare` 写事务之前登记，最后一个份额释放时清空。
    private var activeLeaseAttemptIDs: Set<UUID> = []
    var isMachineLeaseHeld: Bool { processLease.isHeld }
    @Published private(set) var lastCompletedTaskSnapshot: RestoreTaskSnapshot?
    @Published var restoreMode: RestoreWorkspaceMode = .standard
    @Published private(set) var t2OnlineConfirmation: T2OnlineConfirmation?
    @Published private(set) var progressSnapshot = RestoreProgressSnapshot()
    /// R11.31.7（P1-3）：按 `attemptID` 隔离的每任务进度表。
    /// 主任务与 `secondaryTask` 共用同一个模型，但进度绝不串台；`progressSnapshot`
    /// 作为兼容投影保留。
    @Published private(set) var progressSnapshotsByAttempt:
        [UUID: RestoreProgressSnapshot] = [:]
    /// R11.31.7（P1-3）：全局兼容快照的「回退令牌」——只有它确实属于被请求的
    /// attempt 时才允许回退，避免把主任务进度串给次任务。
    private(set) var progressSnapshotAttemptID: UUID?
    let progressStore = RestoreProgressStore()
    /// R11.31.7（P1-3）：次任务独立的进度引擎（按 attempt 隔离，不共享主任务解析器）。
    private let secondaryProgressTracker = RestoreAttemptProgressTracker()
    private var progressOutputSequence: UInt64 = 0

    /// 指定 attempt 的进度快照。
    /// 优先命中 `progressSnapshotsByAttempt`；缺失时只有令牌校验通过
    /// （全局快照由同一 attempt 写入）才回退，否则返回「未知」空快照。
    func progressSnapshot(for attemptID: UUID?) -> RestoreProgressSnapshot {
        RestoreAttemptProgressFallback.resolve(
            requestedAttemptID: attemptID,
            byAttempt: progressSnapshotsByAttempt,
            globalSnapshot: progressSnapshot,
            globalSnapshotAttemptID: progressSnapshotAttemptID)
    }

    /// 兼容/界面投影：切片 1 始终绑定当前唯一执行槽。
    private(set) var activeAttempt: PendingRestoreAttempt? {
        get { executionSlot?.attempt }
        set {
            objectWillChange.send()
            executionSlot?.attempt = newValue
        }
    }

    private(set) var currentTask: RestoreTaskSnapshot? {
        get { executionSlot?.task }
        set {
            objectWillChange.send()
            executionSlot?.task = newValue
        }
    }
    @Published private(set) var rawSaveRequestedThisRun = false
    @Published private(set) var rawSaveRequestedByPort: [String: Bool] = [:]
    /// R11.32A3（P1-6 Core）：后台导出最近一次状态（供 UI 显示「导出中」）。
    @Published private(set) var rawArchiveExportStatus: RestoreRawExportStatus?
    private var rawSaveSelectionExplicitPorts: Set<String> = []
    @Published private(set) var restoreHistoryStatistics =
        RestoreHistoryStatistics.empty
    @Published private(set) var restoreHistoryMessage = ""
    @Published private(set) var isLoadingFirmware = false
    @Published private(set) var isComputingHash = false
    @Published private(set) var firmwareSHA256 = ""
    @Published private(set) var frozenRestoreConfirmation: RestoreConfirmationToken?
    @Published var errorMessage = ""
    @Published var message = ""

    let outputRoot: URL
    /// G2：首任务与后加入任务共用的容量 2 权威注册表。
    let taskRegistry = RestoreTaskRegistry(capacity: 2)
    let maximumSnapshotAge: TimeInterval
    let heartbeatPollInterval: TimeInterval
    let cancellationGraceDelay: TimeInterval
    private let engine: any RestoreEngineRunning
    private let prewarmEngineOverride: PrewarmRestoreEngine?
    private let rlmCoordinator: any RestoreRLMPreparing
    private let observationHeartbeat: DeviceControlModel.ObservationHeartbeatChannel?
    private let portKeyResolver: (ObservedDevice) -> String?
    private let portDisplayNameResolver: (String) -> String
    private let metadataReader: (URL) throws -> IPSWMetadataReadResult
    private let firmwareLibrary: FirmwareLibraryStore
    /// R11.31.2A：重扫管线注入点（生产默认 nil → 真实 mdfind 目录发现 /
    /// 已挂载外置卷一次性零句柄浅扫）；测试注入伪实现，不触碰真实磁盘。
    var firmwareRescanDiscoveryProvider: (([URL]) async -> [URL])?
    var firmwareRescanMountedVolumeScanProvider: (() async -> [URL])?
    /// R11.31.2A：索引清理的存在性注入点（生产默认 FileManager）。
    var firmwareFileExistenceProvider: @Sendable (URL) -> Bool = {
        FirmwareLibraryFileExistence.existsOrUnconfirmable($0)
    }
    /// R11.31B：跨重插稳定磁盘指纹缓存（JSON，位于应用支持目录）。
    private let firmwareIndexCache: IPSWIndexCache
    private let firmwarePreferences: FirmwarePreferencesStore?
    private let recommendationEngine: FirmwareRecommendationEngine
    private let historyStore: any RestoreHistoryStoring
    private let rawArchivePublisher: any RestoreArchivePublishing
    private let rawArchiveObservationHook: (@MainActor () async -> Void)?
    private let loadFirmwareSuspensionHook: (@MainActor () async -> Void)?
    private let rawPersistenceDefaultsProvider:
        @MainActor () -> RestoreRawPersistenceDefaults
    private let stablePortKeyProvider: @MainActor (RestoreTarget) -> String?
    /// R11.31.20（B2）：自动重启的三处注入点。
    private let portBindingResolver: (@MainActor (String) -> FrozenPortTriple?)?
    private let rebootRequestSender:
        (@MainActor (FrozenRestorePortBinding) async -> Bool)?
    private let autoRebootPreferenceProvider: (@MainActor () -> Bool)?
    private let recentSuccessfulUsesProvider: @MainActor () -> [FirmwareUsageRecord]
    private let modelDefaultCandidateIDProvider: @MainActor (ModelFamilyKey) -> UUID?
    private let globalDefaultCandidateIDProvider: @MainActor () -> UUID?
    private var cfgutilURL: URL?
    @Published private(set) var isCfgutilAvailable: Bool = false
    @Published private(set) var deepSessionModel: DeepRestoreSessionModel?
    private let processLease: RestoreProcessLease
    private let secondaryEngineFactory: @MainActor () -> any RestoreEngineRunning
    private var allAvailableTargets: [RestoreTarget] = []
    private var latestHeartbeat = DeviceControlModel.ObservationHeartbeatSnapshot(
        observationSequence: 0,
        completedUptimeNs: nil,
        observationResult: .pending,
        devices: [])
    private var heartbeatCancellable: AnyCancellable?
    private var unknownTransactionCancellable: AnyCancellable?
    private var transactionStateCancellable: AnyCancellable?
    private var heartbeatResyncCounter = 0
    private var targetSignature = ""
    private var runTask: Task<Void, Never>? {
        get { executionSlot?.runTask }
        set { executionSlot?.runTask = newValue }
    }
    private var suppressAutomaticRecommendation = false
    private var historyUsageRecords: [FirmwareUsageRecord] = []
    private var historyRecords: [RestoreHistoryRecord] = []
    private var rawSaveSelectionExplicit = false
    private var preferenceResolutionGeneration = 0
    private var preferenceResolutionTask: Task<Void, Never>?
    private let firmwareDiscoveryService = FirmwareDiscoveryService()
    private let firmwareDirectoryWatcher = FirmwareDirectoryWatcher()
    private var firmwareDiscoveryTask: Task<Void, Never>?
    private var firmwareDiscoveryScanID: UUID?
    private var firmwareDiscoveryPending = false
    private var didAutoDiscoverFirmware = false
    /// R11.25：固件实时追踪（NSMetadataQuery/挂载事件 + 防抖，不做定时轮询）。
    /// 只有视图出现后才会 `start`，测试与被复用的模型实例零副作用。
    private lazy var firmwareRealtimeMonitor = FirmwareRealtimeMonitor()
    private var isFirmwareRealtimeTrackingActive = false
    /// R11.31.2（B1）：切 Tab 重复触发 `.task` 时的幂等标记。只在
    /// `loadRestoreHistory` / `loadFirmwareLibrary` 内部维护；加载失败立即
    /// 清除，保证下一次 `.task` 仍会重试。
    private var hasLoadedRestoreHistory = false
    private var hasLoadedFirmwareLibrary = false
    /// R11.31B：外置卷渐进秒显 / 并发受限的元数据补读服务（懒创建）。
    private var firmwareIndexMetadataService: FirmwareIndexMetadataService?
    /// R11.31B：挂载事件浅扫发现的外置卷 IPSW，按卷根 path 保存。
    /// 卸载时立即移除；Spotlight / mdfind 周期发现不再枚举外置卷。
    private var externalVolumeFirmwareURLsByVolumePath: [String: [URL]] = [:]

    init(
        capture: any RestoreCaptureLifecycle,
        engine: (any RestoreEngineRunning)? = nil,
        outputRoot: URL? = nil,
        maximumSnapshotAge: TimeInterval = 3,
        heartbeatPollInterval: TimeInterval = 0.02,
        cancellationGraceDelay: TimeInterval = 3,
        observationHeartbeat: DeviceControlModel.ObservationHeartbeatChannel? = nil,
        portKeyResolver: @escaping (ObservedDevice) -> String? = { _ in nil },
        portDisplayNameResolver: @escaping (String) -> String = { _ in "端口未归属" },
        metadataReader: @escaping (URL) throws -> IPSWMetadataReadResult = {
            try IPSWMetadataReader.read(url: $0)
        },
        cfgutilURL: URL? = nil,
        rlmCoordinator: (any RestoreRLMPreparing)? = nil,
        firmwareLibrary: FirmwareLibraryStore? = nil,
        firmwareIndexCache: IPSWIndexCache? = nil,
        firmwarePreferences: FirmwarePreferencesStore? = nil,
        recommendationEngine: FirmwareRecommendationEngine = FirmwareRecommendationEngine(),
        historyStore: (any RestoreHistoryStoring)? = nil,
        rawArchivePublisher: (any RestoreArchivePublishing)? = nil,
        rawArchiveObservationHook: (@MainActor () async -> Void)? = nil,
        loadFirmwareSuspensionHook: (@MainActor () async -> Void)? = nil,
        rawPersistenceDefaultsProvider:
            @escaping @MainActor () -> RestoreRawPersistenceDefaults = {
                .standard
            },
        stablePortKeyProvider:
            @escaping @MainActor (RestoreTarget) -> String? = { _ in nil },
        recentSuccessfulUsesProvider: @escaping @MainActor () -> [FirmwareUsageRecord] = {
            []
        },
        modelDefaultCandidateIDProvider: @escaping @MainActor (ModelFamilyKey) -> UUID? = {
            _ in nil
        },
        globalDefaultCandidateIDProvider: @escaping @MainActor () -> UUID? = {
            nil
        },
        processLease: RestoreProcessLease? = nil,
        secondaryEngineFactory:
            @escaping @MainActor () -> any RestoreEngineRunning = {
                CfgutilRestoreEngine()
            },
        prewarmEngineOverride: PrewarmRestoreEngine? = nil,
        /// R11.31.20（B2）：由稳定 portKey 解析物理端口三元组（唯一权威冻结源）。
        /// 生产装配读 `DeviceControlModel.livePorts`；测试注入桩，绝不触真机。
        portBindingResolver: (@MainActor (String) -> FrozenPortTriple?)? = nil,
        /// R11.31.20（B2）：单次重启请求发送器（不得重试）。
        rebootRequestSender: (@MainActor (FrozenRestorePortBinding) async -> Bool)? = nil,
        /// R11.31.20（B2）：自动重启偏好读取（每次发送前重读）。
        autoRebootPreferenceProvider: (@MainActor () -> Bool)? = nil
    ) {
        self.prewarmEngineOverride = prewarmEngineOverride
        self.engine = engine ?? CfgutilRestoreEngine()
        self.outputRoot = outputRoot
            ?? AppSupportLocations.directory()
                .appendingPathComponent("RestoreStaging", isDirectory: true)
        self.maximumSnapshotAge = max(0.001, maximumSnapshotAge)
        self.heartbeatPollInterval = max(0.001, heartbeatPollInterval)
        self.cancellationGraceDelay = max(0.001, cancellationGraceDelay)
        self.observationHeartbeat = observationHeartbeat
        self.portKeyResolver = portKeyResolver
        self.portDisplayNameResolver = portDisplayNameResolver
        self.metadataReader = metadataReader
        let indexCache = firmwareIndexCache ?? IPSWIndexCache(
            directory: AppSupportLocations.directory()
                .appendingPathComponent("FirmwareScanCache", isDirectory: true))
        self.firmwareIndexCache = indexCache
        if let firmwareLibrary {
            self.firmwareLibrary = firmwareLibrary
        } else {
            // R11.31B：生产固件库 metadata 读取先查稳定指纹缓存，命中时
            // 零 `/usr/bin/unzip`；未命中结果写回缓存供重插后复用。
            // R11.31.3B（P1-2）：与 App.swift 共用同一生产装配入口。
            self.firmwareLibrary = FirmwareProductionAssembly
                .makeFirmwareLibrary(
                    indexCache: indexCache,
                    metadataReader: metadataReader)
        }
        self.firmwarePreferences = firmwarePreferences
        self.recommendationEngine = recommendationEngine
        self.historyStore = historyStore ?? RestoreHistoryStore()
        self.rawArchivePublisher = rawArchivePublisher
            ?? RestoreLogRetentionManager(
                localStagingRoot: self.outputRoot)
        self.rawArchiveObservationHook = rawArchiveObservationHook
        self.loadFirmwareSuspensionHook = loadFirmwareSuspensionHook
        self.rawPersistenceDefaultsProvider = rawPersistenceDefaultsProvider
        self.stablePortKeyProvider = stablePortKeyProvider
        self.portBindingResolver = portBindingResolver
        self.rebootRequestSender = rebootRequestSender
        self.autoRebootPreferenceProvider = autoRebootPreferenceProvider
        self.rawSaveRequestedThisRun =
            rawPersistenceDefaultsProvider().autoSaveDefault
        self.recentSuccessfulUsesProvider = recentSuccessfulUsesProvider
        self.modelDefaultCandidateIDProvider = modelDefaultCandidateIDProvider
        self.globalDefaultCandidateIDProvider = globalDefaultCandidateIDProvider
        self.cfgutilURL = cfgutilURL ?? CfgutilRestoreEngine.locateCfgutil()
        self.isCfgutilAvailable = self.cfgutilURL != nil
        self.processLease = processLease ?? RestoreProcessLease.shared
        self.secondaryEngineFactory = secondaryEngineFactory
        self.rlmCoordinator = rlmCoordinator
            ?? RestoreRLMCoordinator(capture: capture)
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // P2-3：激活兜底重读事务状态（覆盖另一 lease 实例的跨进程事实）。
                self.resyncUnknownTransactionLatch()
                if !self.isCfgutilAvailable {
                    _ = self.redetectCfgutilAvailability()
                }
                // R11.25：前台返回只做 stat 级自愈检查；确认变化才按事件驱动
                // 重扫，不做任何后台定时轮询。
                self.verifyIndexedFirmwarePathsOnActivation()
            }
        }

        if let observationHeartbeat {
            latestHeartbeat = observationHeartbeat.latest
            heartbeatCancellable = observationHeartbeat.$latest.sink {
                [weak self] snapshot in
                self?.ingestHeartbeat(snapshot)
            }
        }
        // A3：深度诊断强制中止后，UNKNOWN 事务横幅必须立刻点亮，而不是等到
        // 下次刷新/重开。通知在主线程投递；模型只读取租约事实，不猜设备状态。
        unknownTransactionCancellable = NotificationCenter.default.publisher(
            for: RestoreProcessLease.unknownTransactionDidLatchNotification
        ).sink { [weak self] _ in
            // 生产投递自 MainActor（强制中止）；同步生效，避免横幅延迟一拍。
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.applyForcedAbortUnknownLatch()
                }
            } else {
                Task { @MainActor in
                    self?.applyForcedAbortUnknownLatch()
                }
            }
        }
        // R11.31.20（P2-3）：事务目录状态变化通知（成功/失败/目录不可读出口都会
        // 在主线程投递）→ 立即重新同步界面锁存；第二 lease 实例写事务也能刷新。
        transactionStateCancellable = NotificationCenter.default.publisher(
            for: RestoreProcessLease.transactionStateDidChangeNotification
        ).sink { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.resyncUnknownTransactionLatch()
                }
            } else {
                Task { @MainActor in
                    self?.resyncUnknownTransactionLatch()
                }
            }
        }
        ingestHeartbeat(latestHeartbeat)
        resyncUnknownTransactionLatch()
    }

    deinit {
        if let primaryCoordinatorSessionID {
            MainActor.assumeIsolated {
                ActiveOperationCoordinator.shared.end(id: primaryCoordinatorSessionID)
            }
        }
    }

    var selectedTarget: RestoreTarget? {
        if let activeAttempt {
            return activeAttempt.target
        }
        guard activeAttempt == nil,
              let selectedTargetID else {
            return nil
        }
        return availableTargets.first { $0.id == selectedTargetID }
    }

    var displayedTask: RestoreTaskSnapshot? {
        currentTask ?? lastCompletedTaskSnapshot
    }

    var navigationTargetInventory: [RestoreTarget] {
        allAvailableTargets
    }

    var restoreStartInFlight: Bool {
        activeAttempt != nil
    }

    var isRestoring: Bool {
        (currentTask?.processStartedAt != nil && currentTask?.outcome == nil)
            || (secondaryTask?.processStartedAt != nil && secondaryTask?.outcome == nil)
    }

    var isOperationCoordinatorBusy: Bool {
        ActiveOperationCoordinator.shared.isBusy
    }

    var isRestoreTaskActive: Bool {
        if secondaryTask != nil || secondaryAttempt != nil { return true }
        return activeAttempt != nil || runTask != nil || engine.isRunning
    }

    var canCancelRestoreTask: Bool {
        activeAttempt != nil && currentTask?.outcome == nil
    }

    var isFinalizingRestoreEvidence: Bool {
        activeAttempt != nil && currentTask?.outcome != nil
    }

    var currentAttemptID: UUID? {
        activeAttempt?.attemptID
    }

    @Published private(set) var unknownRestoreTransactionLocked = false
    @Published private(set) var unknownRestoreActiveProcesses: [String] = []

    /// R11.31.20b（P1-1）：UNKNOWN 横幅「解除锁定」按钮当前不可点的原因。
    ///
    /// 空串 = 可点；非空 = 必须原样展示给操作者（不再出现「点了没反应」）。
    /// 深度诊断未收尾 / 本会话恢复在制 / 仍持有租约份额 → 一律拒绝解锁。
    var unknownRestoreAckDisabledReason: String {
        if DeepRestoreSessionRegistry.isDeepSessionActive {
            return L10n.t("深度诊断会话尚未收尾，暂时不能解除 UNKNOWN 门禁。")
        }
        if isRestoreTaskActive {
            return L10n.t("本会话的 Restore 任务仍在进行，暂时不能解除 UNKNOWN 门禁。")
        }
        if !activeLeaseAttemptIDs.isEmpty {
            return L10n.t("本会话仍持有 Restore 在制事务，暂时不能解除 UNKNOWN 门禁。")
        }
        return ""
    }

    var canAcknowledgeUnknownRestoreTransaction: Bool {
        unknownRestoreAckDisabledReason.isEmpty
    }

    /// R11.31.20（C1）：写入/封印完成但未获权威终态时的琥珀展示态。
    /// 仅展示；`outcome` 仍为 `.unknown`，不触发任何成功路径。
    @Published private(set) var completionUnconfirmed: RestoreCompletionUnconfirmed?
    /// R11.31.20（B2）：自动重启回执文案（发送成功或失败原因的诚实回执）。
    @Published private(set) var rebootReceiptText: String?
    /// R11.31.20（C1）：60s 等待窗口是否在计时（界面展示「等待启动回报」）。
    @Published private(set) var completionAwaitingBootReport = false
    /// R11.31.20（C1）：60s 等待窗口（默认 60；测试可注入更短窗口）。
    var completionUnconfirmedTimeoutSeconds: TimeInterval = 60
    /// R11.31.20（B2）：成功后自动重启的延迟（默认 2.0s；测试可注入更短）。
    var autoRebootDelaySeconds: TimeInterval = 2.0
    private var completionUnconfirmedTimer: Task<Void, Never>?
    private var pendingAutoRebootTask: Task<Void, Never>?
    /// R11.31.20b（P1-3）：自动 / 手动重启发送的轻量互斥锁。
    /// 在飞期间第二次触发绝不重发（自动与手动共用一个物理端口，不能并发）。
    private(set) var rebootSendInFlight = false
    /// 最近一次以 `.success` 收尾的冻结绑定（手动重启入口使用；不读取界面选中端口）。
    private(set) var lastCompletedFrozenBinding: FrozenRestorePortBinding?
    /// R11.31.20（B2）：当前 attempt 是否可手动发送重启请求（冻结绑定齐备）。
    var hasFrozenPortBinding: Bool {
        activeAttempt?.frozenPortBinding != nil
    }
    /// R11.31.20（B2）：持久化偏好（默认 false）。发送前必须重读。
    var autoRebootPreferenceEnabled: Bool {
        autoRebootPreferenceProvider?() ?? false
    }

    var canStartRestore: Bool {
        !targetObservationIsStale
            && !processLease.hasUnknownTransaction()
            && !isRestoreTaskActive
            && !ActiveOperationCoordinator.shared.isBusy
            && !isLoadingFirmware
            && cfgutilURL != nil
            && selectedTarget != nil
            && firmwareURL != nil
            && firmwareValidity == .valid
            && firmwareFileIdentity != nil
            && selectedFirmwareLibraryEntryIsRestoreEligible
            && RestoreStartCompatibilityGate.allowsStart(
                compatibility: hardwareCompatibility,
                manualConfirmationEligible: unverifiedManualConfirmationEligible)
    }

    /// R11.32A2 补充（修补 2.2）：`.unverified` 的人工确认放行条件。
    ///
    /// 仅在「目标已进入 DFU/Recovery + 有合法 ECID + IPSW 有效」且
    /// **没有**跨平台/CPID-BDID 明确不兼容时成立；确认弹窗即显式人工确认。
    /// `.incompatible` 永不满足本条件。
    var unverifiedManualConfirmationEligible: Bool {
        guard hardwareCompatibility.status == .unverified,
              let target = selectedTarget,
              target.mode == .dfu || target.mode == .recovery,
              !target.canonicalHex.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty,
              firmwareURL != nil,
              firmwareValidity == .valid,
              firmwareFileIdentity != nil,
              !isLoadingFirmware else { return false }
        if let metadata = firmwareMetadata, let url = firmwareURL,
           firmwarePlatformRejection(
                for: target, metadata: metadata, url: url) != nil {
            return false
        }
        return true
    }

    var startDisabledReason: String {
        if targetObservationIsStale {
            return L10n.t("上次观测状态待确认：请等待一次成功观测后再启动恢复。")
        }
        if processLease.hasUnknownTransaction() {
            return L10n.t("上次刷机状态未知：仅可观察/导出证据；请核实设备状态后手动解除。")
        }
        if isRestoreTaskActive { return "已有 Restore 任务或启动准备正在进行。" }
        if cfgutilURL == nil { return "未找到 Apple Configurator cfgutil。" }
        if selectedTarget == nil { return "请选择一个 DFU 或 Recovery 目标。" }
        if firmwareURL == nil { return "请选择本地 IPSW。" }
        if let entry = selectedFirmwareLibraryEntry,
           !entry.isRestoreEligible {
            switch entry.accessState {
            case .unreadable:
                return "所选固件当前无法读取。"
            case .cloudNotDownloaded:
                return "所选固件是 iCloud 占位文件，尚未下载。"
            case nil:
                break
            }
            switch entry.state {
            case .missing:
                return "所选固件文件已丢失。"
            case .ambiguous:
                return "所选固件存在多个重定位候选，需人工确认。"
            case .invalid:
                return "所选固件无效或已损坏。"
            case .available:
                return "所选固件未通过文件身份或 BuildManifest 验证。"
            }
        }
        if firmwareLibraryEntryID != nil && selectedFirmwareLibraryEntry == nil {
            return "所选固件库条目已失效，请重新扫描并选择。"
        }
        if firmwareValidity == .unverified { return "正在读取固件信息。" }
        if firmwareValidity == .invalid { return "固件文件无效或已损坏。" }
        if firmwareFileIdentity == nil { return "固件文件身份不可读取。" }
        if hardwareCompatibility.status == .incompatible {
            return "固件与目标硬件明确不兼容。"
        }
        return ""
    }

    var confirmationWarning: String {
        if firmwareURL == nil {
            return "请选择目标设备和本地 IPSW。"
        }
        if let entry = selectedFirmwareLibraryEntry,
           !entry.isRestoreEligible {
            if let detail = entry.errorMessage, !detail.isEmpty {
                return "当前固件不可用于 Restore：\(detail)"
            }
            switch entry.accessState {
            case .unreadable:
                return "当前固件无法读取，不会进入 Restore 准备。"
            case .cloudNotDownloaded:
                return "当前固件是 iCloud 占位文件，尚未下载，不会进入 Restore 准备。"
            case nil:
                break
            }
            switch entry.state {
            case .missing:
                return "当前固件文件已丢失，不会进入 Restore 准备。"
            case .ambiguous:
                return "当前固件存在多个重定位候选，未经人工确认不会进入 Restore 准备。"
            case .invalid:
                return "当前固件无效或已损坏，不会进入 Restore 准备。"
            case .available:
                return "当前固件未通过文件身份或 BuildManifest 验证，不会进入 Restore 准备。"
            }
        }
        if firmwareLibraryEntryID != nil && selectedFirmwareLibraryEntry == nil {
            return "当前固件库条目已失效，请重新扫描并选择，不会进入 Restore 准备。"
        }
        if firmwareValidity == .unverified {
            return "正在读取或复验固件信息。"
        }
        if firmwareValidity == .invalid {
            return errorMessage.isEmpty
                ? "当前固件无效或已损坏，不会进入 Restore 准备。"
                : "当前固件不可用于 Restore：\(errorMessage)"
        }
        if hardwareCompatibility.status == .unverified {
            let target = selectedTarget
            let ecid = target?.canonicalHex ?? "UNKNOWN"
            let cpid = target?.chipID.map {
                String(format: "0x%X", $0)
            } ?? "UNKNOWN"
            let bdid = target?.boardID.map {
                String(format: "0x%X", $0)
            } ?? "UNKNOWN"
            return "目标机型未完成自动核验（ECID \(ecid) / CPID \(cpid) / BDID \(bdid)），"
                + "请确认所选 IPSW 与实机匹配后继续。"
                + "已核对实机型号，仍要继续。"
        }
        return hardwareCompatibility.message
    }

    private var selectedFirmwareLibraryEntry: FirmwareLibraryEntry? {
        guard let firmwareLibraryEntryID else { return nil }
        return firmwareLibraryEntries.first {
            $0.id == firmwareLibraryEntryID
        }
    }

    private var selectedFirmwareLibraryEntryIsRestoreEligible: Bool {
        firmwareLibraryEntryID == nil
            || selectedFirmwareLibraryEntry?.isRestoreEligible == true
    }

    var selectedFirmwareReference: FirmwareReference? {
        if let entry = selectedFirmwareLibraryEntry {
            return FirmwareReference(entry: entry)
        }
        guard let firmwareURL,
              let firmwareFileIdentity else {
            return nil
        }
        return FirmwareReference(
            entryID: firmwareLibraryEntryID
                ?? FirmwareReference.syntheticEntryID(
                    identity: firmwareFileIdentity),
            url: firmwareURL,
            fileIdentity: firmwareFileIdentity,
            metadata: firmwareMetadata)
    }

    var recentFirmwareUses: [FirmwareUseRecord] {
        firmwarePreferences?.recentUsed ?? []
    }

    var globalDefaultFirmwareReference: FirmwareReference? {
        firmwarePreferences?.globalDefault
    }

    var modelDefaultFirmwareKeys: [String] {
        firmwarePreferences?.modelDefaults.keys.sorted() ?? []
    }

    func modelDefaultFirmwareReference(
        for key: ModelFamilyKey
    ) -> FirmwareReference? {
        firmwarePreferences?.modelDefault(for: key)
    }

    func resolveFirmwareReference(
        _ reference: FirmwareReference?
    ) -> FirmwareReferenceResolution? {
        guard let reference else { return nil }
        if let cached = firmwareReferenceResolutions[reference.cacheKey] {
            return cached
        }
        return firmwarePreferences?.resolve(
            reference,
            in: firmwareLibraryEntries)
    }

    func setSelectedFirmwareAsGlobalDefault() -> Bool {
        guard !isRestoreTaskActive,
              let preferences = firmwarePreferences,
              !preferences.persistenceIsBlocked,
              let reference = selectedFirmwareReference,
              let entry = selectedFirmwareLibraryEntry,
              entry.isRestoreEligible else {
            message = "请先选择通过 BuildManifest 与文件身份验证的 IPSW。"
            return false
        }
        guard preferences.setGlobalDefault(reference) else {
            message = preferences.loadError
                ?? "全局默认固件未能保存。"
            return false
        }
        firmwarePreferencesDidChange()
        message = "已将 \(reference.fileName) 设为全局默认固件。"
        return true
    }

    func setSelectedFirmwareAsModelDefault() -> Bool {
        guard !isRestoreTaskActive,
              let preferences = firmwarePreferences,
              !preferences.persistenceIsBlocked,
              let reference = selectedFirmwareReference,
              let entry = selectedFirmwareLibraryEntry,
              entry.isRestoreEligible else {
            message = "请先选择通过验证的 IPSW。"
            return false
        }
        guard let target = selectedTarget,
              let key = ModelFamilyKey.resolve(
                identity: target.firmwareIdentity) else {
            message = "当前设备机型尚未可靠识别，未创建机型默认。"
            return false
        }
        guard preferences.setModelDefault(reference, for: key) else {
            message = preferences.loadError
                ?? "机型默认固件未能保存。"
            return false
        }
        firmwarePreferencesDidChange()
        message =
            "已将 \(reference.fileName) 设为 \(key.rawValue) 的默认固件。"
        return true
    }

    func useFirmwareReference(_ reference: FirmwareReference) -> Bool {
        guard !isRestoreTaskActive,
              let resolution = resolveFirmwareReference(reference),
              resolution.isUsable,
              let entry = resolution.entry else {
            message = resolveFirmwareReference(reference)?.message
                ?? "该固件当前不可用。"
            return false
        }
        selectFirmwareFromLibrary(id: entry.id)
        return true
    }

    /// 「默认固件不可用」提示的作用域：决定「清除失效默认」应清哪一项。
    enum PreferenceIssueScope: String, Equatable {
        case none, model, global, both
    }

    @Published private(set) var firmwarePreferenceIssueScope: PreferenceIssueScope = .none

    /// 只重算「失效默认」提示与作用域，不改动用户已选的固件。
    /// 「清除失效默认」点击后必须能看到红框立即消失，因此不能依赖
    /// `firmwarePreferencesDidChange()`（它在手动选择时会跳过重算）。
    func recomputeFirmwarePreferenceIssue() {
        guard let target = selectedTarget else {
            firmwarePreferenceIssue = ""
            firmwarePreferenceIssueScope = .none
            return
        }
        let key = ModelFamilyKey.resolve(identity: target.firmwareIdentity)
        var modelIssue = ""
        var globalIssue = ""
        if let key, let reference = firmwarePreferences?.modelDefault(for: key) {
            let resolved = resolvedDefaultCandidate(
                reference, target: target, label: "当前机型默认固件")
            if resolved.candidateID == nil {
                modelIssue = resolved.issue ?? "当前机型默认固件不可用。"
            }
        }
        if let reference = firmwarePreferences?.globalDefault {
            let resolved = resolvedDefaultCandidate(
                reference, target: target, label: "全局默认固件")
            if resolved.candidateID == nil {
                globalIssue = resolved.issue ?? "全局默认固件不可用。"
            }
        }
        let manualSelectionIsValid = firmwareSelectionSource == .userManualSelected
            && firmwareValidity == .valid
            && firmwareURL != nil
        let hasModel = !modelIssue.isEmpty
        let hasGlobal = !globalIssue.isEmpty
        firmwarePreferenceIssueScope = hasModel && hasGlobal ? .both
            : (hasModel ? .model : (hasGlobal ? .global : .none))
        firmwarePreferenceIssue = RestorePreferenceIssuePolicy.visibleIssue(
            computedIssue: hasModel ? modelIssue : globalIssue,
            manualSelectionIsValid: manualSelectionIsValid)
        if firmwarePreferenceIssue.isEmpty { firmwarePreferenceIssueScope = .none }
    }

    /// 一次性清除失效默认（全局 + 当前机型），并立即刷新提示。
    @discardableResult
    func clearInvalidFirmwareDefaults(
        for key: ModelFamilyKey?,
        scope: PreferenceIssueScope = .both
    ) -> Bool {
        // `.none` 表示"我不知道是哪一项失效"——此时必须彻底清零，
        // 否则按钮会变成无反应的死按钮（实机复现）。
        let effectiveScope: PreferenceIssueScope = (scope == .none) ? .both : scope
        var cleared = false
        if PreferenceClearPlan.clearsGlobal(effectiveScope),
           firmwarePreferences?.globalDefault != nil {
            if preferences_clearGlobalDefault() { cleared = true }
        }
        if PreferenceClearPlan.clearsModel(effectiveScope) {
            if let key, firmwarePreferences?.modelDefault(for: key) != nil {
                if preferences_clearModelDefault(for: key) { cleared = true }
            }
            // P1-6：`.model` 作用域只清当前机型的失效默认，绝不误删其他机型的合法默认；
            // 仅当作用域本身是 `.both`（用户明确要求全清）才遍历其它机型。
            if effectiveScope == .both, let allKeys = firmwarePreferences?.modelDefaultKeys() {
                for modelKey in allKeys where modelKey != key?.rawValue {
                    if preferences_clearModelDefaultByRawKey(modelKey) { cleared = true }
                }
            }
        }
        recomputeFirmwarePreferenceIssue()
        message = cleared
            ? "已清除失效的默认固件偏好。"
            : "没有可清除的失效默认固件。"
        return cleared
    }

    private func preferences_clearGlobalDefault() -> Bool {
        guard let preferences = firmwarePreferences else { return false }
        return preferences.clearGlobalDefault()
    }

    private func preferences_clearModelDefault(for key: ModelFamilyKey) -> Bool {
        guard let preferences = firmwarePreferences else { return false }
        return preferences.clearModelDefault(for: key)
    }

    private func preferences_clearModelDefaultByRawKey(_ rawKey: String) -> Bool {
        guard let preferences = firmwarePreferences,
              let key = ModelFamilyKey(rawValue: rawKey) else { return false }
        return preferences.clearModelDefault(for: key)
    }

    func clearGlobalFirmwareDefault() {
        guard let preferences = firmwarePreferences else {
            message = "固件偏好存储不可用，未修改全局默认固件。"
            return
        }
        guard preferences.clearGlobalDefault() else {
            message = preferences.loadError
                ?? "全局默认固件未能清除。"
            return
        }
        firmwarePreferencesDidChange()
        recomputeFirmwarePreferenceIssue()
    }

    func clearModelFirmwareDefault(for key: ModelFamilyKey) {
        guard let preferences = firmwarePreferences else {
            message = "固件偏好存储不可用，未修改机型默认固件。"
            return
        }
        guard preferences.clearModelDefault(for: key) else {
            message = preferences.loadError
                ?? "机型默认固件未能删除。"
            return
        }
        firmwarePreferencesDidChange()
    }

    @discardableResult
    func setGlobalFirmwareDefault(entryID: UUID) -> Bool {
        guard let preferences = firmwarePreferences else {
            message = "固件偏好存储不可用，未保存全局默认固件。"
            return false
        }
        guard !preferences.persistenceIsBlocked,
              let entry = firmwareLibraryEntries.first(where: {
            $0.id == entryID && $0.isRestoreEligible
        }) else {
            return false
        }
        guard preferences.setGlobalDefault(
            FirmwareReference(entry: entry)) else {
            message = preferences.loadError
                ?? "全局默认固件未能保存。"
            return false
        }
        firmwarePreferencesDidChange()
        message = "全局默认固件已保存。"
        return true
    }

    @discardableResult
    func setModelFirmwareDefault(
        entryID: UUID,
        modelFamilyKey: ModelFamilyKey
    ) -> Bool {
        guard let preferences = firmwarePreferences else {
            message = "固件偏好存储不可用，未保存机型默认固件。"
            return false
        }
        guard !preferences.persistenceIsBlocked,
              let entry = firmwareLibraryEntries.first(where: {
            $0.id == entryID && $0.isRestoreEligible
        }) else {
            return false
        }
        guard preferences.setModelDefault(
            FirmwareReference(entry: entry),
            for: modelFamilyKey) else {
            message = preferences.loadError
                ?? "机型默认固件未能保存。"
            return false
        }
        firmwarePreferencesDidChange()
        message = "机型默认固件已保存。"
        return true
    }

    func refreshFirmwarePreferenceResolutions() async {
        preferenceResolutionGeneration &+= 1
        let generation = preferenceResolutionGeneration
        guard let preferences = firmwarePreferences else {
            firmwareReferenceResolutions = [:]
            return
        }
        var references: [FirmwareReference] = []
        if let global = preferences.globalDefault {
            references.append(global)
        }
        references.append(contentsOf: preferences.modelDefaults.values)
        if let selected = preferences.lastSelected?.reference {
            references.append(selected)
        }
        if let lastUsed = preferences.lastUsed?.reference {
            references.append(lastUsed)
        }
        references.append(contentsOf: preferences.recentUsed.map(\.reference))

        var unique: [String: FirmwareReference] = [:]
        for reference in references {
            unique[reference.cacheKey] = reference
        }
        var resolutions: [String: FirmwareReferenceResolution] = [:]
        for (key, reference) in unique {
            guard !Task.isCancelled,
                  generation == preferenceResolutionGeneration else {
                return
            }
            let resolution =
                await firmwareLibrary.revalidateReference(reference)
            guard !Task.isCancelled,
                  generation == preferenceResolutionGeneration else {
                return
            }
            resolutions[key] = resolution
        }
        guard generation == preferenceResolutionGeneration else { return }
        firmwareReferenceResolutions = resolutions
        if !isRestoreTaskActive,
           firmwareSelectionSource != .userManualSelected {
            applyAutomaticRecommendation()
        } else if !isRestoreTaskActive {
            // 手动已选有效固件时，异步刷新也不能把红框重新点亮。
            recomputeFirmwarePreferenceIssue()
        }
    }

    func firmwarePreferencesDidChange() {
        guard !isRestoreTaskActive else { return }
        if firmwareSelectionSource != .userManualSelected {
            firmwareSelectionSource = .none
            applyAutomaticRecommendation()
        }
        preferenceResolutionTask?.cancel()
        preferenceResolutionTask = Task { @MainActor [weak self] in
            await self?.refreshFirmwarePreferenceResolutions()
        }
    }

    func refreshTargets() {
        if let observationHeartbeat {
            ingestHeartbeat(observationHeartbeat.latest)
        } else {
            latestHeartbeat = DeviceControlModel.ObservationHeartbeatSnapshot(
                observationSequence: latestHeartbeat.observationSequence,
                completedUptimeNs: latestHeartbeat.completedUptimeNs,
                observationResult: .failed(reason: "设备观察心跳通道不可用。"),
                devices: [])
            reconcileTargets([])
        }
    }

    func selectBrowsePort(_ key: String?) {
        let normalized = key?.isEmpty == true ? nil : key
        guard normalized != browsePortScope else { return }

        if isRestoreTaskActive {
            browsePortScope = normalized
            applyTargetProjection()
            return
        }

        clearPendingRestoreSelection()
        hasUserRestorePreparationContext = true
        suppressAutomaticRecommendation = true
        browsePortScope = normalized
        applyTargetProjection()
    }

    private var canPreparePrimary: Bool {
        activeAttempt == nil && runTask == nil && !engine.isRunning
    }

    func selectTarget(id: String) {
        guard canPreparePrimary,
              availableTargets.contains(where: { $0.id == id }) else {
            return
        }
        selectedTargetID = id
        hasUserRestorePreparationContext = true
        lockedTarget = nil
        suppressAutomaticRecommendation = false
        firmwareSelectionSource = .none
        recommendedFirmware = nil
        recomputeCompatibility()
        applyAutomaticRecommendation()
        scheduleHistoryStatisticsRefresh()
    }

    func loadFirmware(url: URL) async {
        guard canPreparePrimary else { return }
        hasUserRestorePreparationContext = true
        suppressAutomaticRecommendation = false
        isLoadingFirmware = true
        firmwareValidity = .unverified
        firmwareMetadata = nil
        firmwareFileIdentity = nil
        buildManifestSHA256 = ""
        firmwareSHA256 = ""
        errorMessage = ""
        defer { isLoadingFirmware = false }
        if let loadFirmwareSuspensionHook {
            await loadFirmwareSuspensionHook()
        }
        do {
            let entry = try await firmwareLibrary.addFile(url)
            firmwareLibraryEntries = await firmwareLibrary.allEntries()
            firmwareCandidates = firmwareLibraryEntries.map(\.url)
            // 加载后用内容身份迁移旧默认偏好（实机红框根因修复的一部分）。
            // 迁移只改写磁盘上的引用身份；解析缓存由既有的偏好变更流程刷新，
            // 这里不再自行调度任务，避免与「已冻结确认」的时序竞争（R6 回归）。
            _ = firmwarePreferences?.migrateLegacyReferencesIfContentMatches(
                in: firmwareLibraryEntries)
            firmwareLibraryMessage =
                "固件库已更新：\(firmwareLibraryEntries.count) 个固件条目。"
            applyFirmwareEntry(entry, selectionSource: .userManualSelected)
            await refreshFirmwarePreferenceResolutions()
        } catch {
            let reader = metadataReader
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try reader(url)
                }.value
                applyFirmwareResult(
                    url: url,
                    result: result,
                    selectionSource: .userManualSelected,
                    entryID: nil)
            } catch {
                firmwareURL = url
                firmwareValidity = .invalid
                firmwareMetadata = nil
                firmwareFileIdentity = nil
                buildManifestSHA256 = ""
                firmwareSelectionSource = .userManualSelected
                self.errorMessage = error.localizedDescription
                recomputeCompatibility()
            }
        }
    }

    // MARK: - P2-B 独立固件草稿（只准备，不执行）

    /// 当前设备对应的独立草稿（只读）。
    func firmwareDraftKeyForTesting(_ target: RestoreTarget) -> String? {
        stablePortKeyProvider(target)
    }

    func firmwareDraft(for target: RestoreTarget?) -> RestoreFirmwareDraft? {
        guard let target,
              let key = stablePortKeyProvider(target) else { return nil }
        return firmwareDrafts[key]
    }

    /// 草稿相对当前设备的可用状态；只读，不触碰执行状态。
    func firmwareDraftStatus(
        for target: RestoreTarget?
    ) -> RestoreFirmwareDraftStatus? {
        guard let target else { return nil }
        guard let draft = firmwareDraft(for: target) else { return nil }
        let unchanged = draft.fileUnchangedOnDisk()
        UIFixture.debugEvent("G4_DRAFT_STATUS", "key=\(draft.stablePortKey) ecid=\(draft.deviceECID) targetEcid=\(target.canonicalHex) gen=\(draft.connectionGeneration) targetGen=\(target.connectionGeneration) identity=\(draft.fileIdentity != nil) unchanged=\(unchanged) validity=\(draft.validity) compat=\(draft.compatibility.status) invalidation=\(String(describing: draft.invalidation)) manifest=\(draft.fileIdentity?.buildManifestSHA256.prefix(8) ?? "nil")")
        // R11.32A4：单次状态调用只做一次 `fileUnchangedOnDisk()`（一次 lstat 级别的
        // 磁盘检查），不再为调试文案与判定各同步查一次。
        return RestoreFirmwareDraft.status(
            for: draft,
            target: target,
            fileUnchanged: unchanged)
    }

    /// 为"查看中的第二台设备"准备固件草稿。
    ///
    /// 只写 `firmwareDrafts`，不修改 `firmwareURL` / `firmwareValidity` /
    /// `firmwareFileIdentity` / `selectedTarget` / `activeAttempt`，也不启动任何进程。
    /// 进入 B 准备页时自动带入一个已验证可用的固件草稿。
    /// 只自动“选择”，绝不自动启动；已有草稿/手动选择优先。
    @discardableResult
    func autoPrepareDraft(for target: RestoreTarget) async -> Bool {
        guard firmwareDraft(for: target) == nil else { return false }
        let family = ModelFamilyKey.resolve(identity: target.firmwareIdentity)
        func compatibleEntry(_ entry: FirmwareLibraryEntry?) -> FirmwareLibraryEntry? {
            guard let entry,
                  entry.isRestoreEligible,
                  FileManager.default.isReadableFile(atPath: entry.url.path),
                  let metadata = entry.metadata else { return nil }
            // R11.32A7：跨平台双拦截。T2（0x8012）绝不自动绑定 Apple Silicon
            // 的 `UniversalMac_*` 固件；并复用统一平台冲突判定补第二道防线，
            // 命中的条目在草稿自动选择阶段直接跳过（不改变候选顺序与门禁）。
            if target.chipID == 0x8012,
               T2LocalFirmwarePolicy.isUniversalMacEntry(entry) {
                return nil
            }
            if firmwarePlatformRejection(
                for: target,
                metadata: metadata,
                url: entry.url) != nil {
                return nil
            }
            let compatibility = IPSWCompatibilityEvaluator.evaluate(
                metadata: metadata,
                target: RestoreTargetIdentity(
                    productType: target.productType,
                    deviceClass: target.deviceClass,
                    boardID: target.boardID,
                    chipID: target.chipID))
            guard compatibility.status != .incompatible else { return nil }
            return entry
        }
        func entry(id: UUID?) -> FirmwareLibraryEntry? {
            guard let id else { return nil }
            return firmwareLibraryEntries.first { $0.id == id }
        }
        func resolved(_ reference: FirmwareReference?) -> FirmwareLibraryEntry? {
            guard let reference,
                  let resolution = resolveFirmwareReference(reference),
                  resolution.isUsable else { return nil }
            return resolution.entry
        }
        var selected: FirmwareLibraryEntry?
        var source = ""
        if let family {
            selected = compatibleEntry(
                entry(id: modelDefaultCandidateIDProvider(family)))
                ?? compatibleEntry(resolved(firmwarePreferences?.modelDefault(for: family)))
            if selected != nil { source = "当前机型默认固件" }
        }
        if selected == nil {
            selected = compatibleEntry(
                entry(id: globalDefaultCandidateIDProvider()))
                ?? compatibleEntry(resolved(firmwarePreferences?.globalDefault))
            if selected != nil { source = "全局默认固件" }
        }
        if selected == nil, let family {
            for use in firmwarePreferences?.recentUses(matching: family) ?? [] {
                if let candidate = compatibleEntry(resolved(use.reference)) {
                    selected = candidate; source = "最近使用固件"; break
                }
            }
        }
        if selected == nil,
           let last = firmwarePreferences?.lastSelected,
           last.modelFamilyKey == family,
           let candidate = compatibleEntry(resolved(last.reference)) {
            selected = candidate; source = "上次选择固件"
        }
        if selected == nil {
            selected = firmwareLibraryEntries.first { compatibleEntry($0) != nil }
            if selected != nil { source = "兼容固件库推荐" }
        }
        let draftKey = stablePortKeyProvider(target)
            ?? "unattributed|\(target.portKey ?? target.canonicalHex)"
        guard let selected else {
            firmwareDraftMessageKey = draftKey
            firmwareDraftMessage = L10n.t(
                "没有找到当前设备可用且兼容的固件；请手动选择 IPSW。")
            return false
        }
        let ok = await prepareFirmwareDraft(for: target, url: selected.url)
        if ok {
            firmwareDraftMessageKey = draftKey
            firmwareDraftMessage = L10n.t("已自动选择")
                + "：" + L10n.t(source)
                + " · " + selected.url.lastPathComponent
        }
        return ok
    }

    func prepareFirmwareDraft(
        for target: RestoreTarget,
        url: URL
    ) async -> Bool {
        firmwareDraftMessage = ""
        let reader = metadataReader
        guard let draftKey = stablePortKeyProvider(target) else {
            firmwareDraftMessage = L10n.t(
                "无法确定该设备的稳定端口键，已拒绝保存可执行草稿。")
            firmwareDraftMessageKey = nil
            return false
        }
        let previous = firmwareDrafts[draftKey]
        let result = try? await Task.detached(priority: .userInitiated) {
            try reader(url)
        }.value
        let entry = try? await firmwareLibrary.addFile(url)
        guard result != nil || entry != nil else {
            firmwareDraftMessage = L10n.t("无法读取该 IPSW 的固件信息；草稿未保存。")
            firmwareDraftMessageKey = draftKey
            return false
        }
        let identity = entry?.fileIdentity
            ?? result?.fileIdentity
            ?? (try? IPSWMetadataReader.fileIdentity(
                url: url,
                buildManifestSHA256: result?.buildManifestSHA256 ?? ""))
        let validity = entry?.validity ?? result?.validity ?? .unverified
        let metadata = entry?.metadata ?? result?.metadata
        let compatibility: HardwareCompatibility
        if let metadata {
            compatibility = IPSWCompatibilityEvaluator.evaluate(
                metadata: metadata,
                target: RestoreTargetIdentity(
                    productType: target.productType,
                    deviceClass: target.deviceClass,
                    boardID: target.boardID,
                    chipID: target.chipID))
        } else {
            compatibility = Self.defaultCompatibility
        }
        let key = draftKey
        let now = Date()
        firmwareDrafts[key] = RestoreFirmwareDraft(
            id: previous?.id ?? UUID(),
            stablePortKey: key,
            deviceECID: target.canonicalHex,
            connectionGeneration: target.connectionGeneration,
            locationID: target.locationID,
            deviceDisplayName: target.displayName,
            ipswURL: url,
            libraryEntryID: entry?.id,
            fileIdentity: identity,
            productVersion: metadata?.productVersion,
            productBuild: metadata?.productBuild,
            validity: validity,
            compatibility: compatibility,
            createdAt: previous?.createdAt ?? now,
            updatedAt: now,
            invalidation: nil)
        firmwareDraftMessageKey = key
        if validity != .valid {
            firmwareDraftMessage = L10n.t(
                "固件未通过验证；草稿已保留，但不能直接用于启动。")
        } else if compatibility.status == .incompatible {
            firmwareDraftMessage = L10n.t(
                "固件与当前设备不兼容；草稿已保留，但不能直接用于启动。")
        } else if compatibility.status == .unverified {
            firmwareDraftMessage = L10n.t(
                "兼容性未确认，需人工核验后才能使用。")
        } else {
            firmwareDraftMessage = L10n.t(
                "固件草稿已保存；可在 A 运行时手动启动 B。")
        }
        return true
    }

    /// 同一稳定端口 + 同一 ECID 的正常心跳刷新：只更新代际，不把草稿打成失效。
    /// 换机/文件变化/兼容性不足仍由 status 拒绝。
    @discardableResult
    func revalidateDraftIfSameDevice(for target: RestoreTarget) -> Bool {
        guard let key = stablePortKeyProvider(target),
              var draft = firmwareDrafts[key],
              draft.stablePortKey == key,
              draft.deviceECID.caseInsensitiveCompare(target.canonicalHex) == .orderedSame,
              draft.validity == .valid,
              draft.compatibility.status != .incompatible,
              draft.fileIdentity != nil,
              draft.fileUnchangedOnDisk() else { return false }
        guard draft.connectionGeneration != target.connectionGeneration else {
            return draft.invalidation == nil
        }
        draft.connectionGeneration = target.connectionGeneration
        draft.updatedAt = Date()
        draft.invalidation = nil
        firmwareDrafts[key] = draft
        return true
    }

    func discardFirmwareDraft(for target: RestoreTarget?) {
        guard let target,
              let key = stablePortKeyProvider(target) else { return }
        firmwareDrafts[key] = nil
        if firmwareDraftMessageKey == key {
            firmwareDraftMessage = ""
            firmwareDraftMessageKey = nil
        }
    }

    /// 只显示与当前设备键匹配的草稿消息，避免 B 的消息显示在 C 的卡片下。
    func firmwareDraftMessage(for target: RestoreTarget?) -> String {
        guard let target,
              let key = stablePortKeyProvider(target),
              firmwareDraftMessageKey == key else { return "" }
        return firmwareDraftMessage
    }

    // MARK: - R11.32A8（P0）草稿代际同步与换机清理

    /// 确认入口的草稿对齐：同口同 ECID 只同步代际；同口换机直接丢弃旧机草稿。
    ///
    /// 代际一致或没有草稿时立即返回——**零 `fileUnchangedOnDisk()` 磁盘探测**，
    /// 也不产生任何 `@Published` 重发（1Hz 心跳热路径同样遵守该红线）。
    private func synchronizeFirmwareDraftBeforeConfirmation(
        for target: RestoreTarget
    ) {
        guard let key = stablePortKeyProvider(target),
              let existingDraft = firmwareDrafts[key] else { return }
        if existingDraft.deviceECID.caseInsensitiveCompare(target.canonicalHex)
            != .orderedSame {
            // 同口换机：旧机草稿对当前设备无意义，且会让确认令牌恒失效。
            discardFirmwareDraft(for: target)
            return
        }
        guard existingDraft.connectionGeneration
                != target.connectionGeneration else { return }
        // 先做轻量比较再动作：只有代际落后才走带文件探测的安全同步。
        _ = revalidateDraftIfSameDevice(for: target)
    }

    /// 心跳驱动的草稿对齐（`reconcileTargets` 内调用）。
    ///
    /// 逐条对比「稳定端口键 → 最新在线目标」：
    /// - 同 ECID 且代际落后 → `revalidateDraftIfSameDevice`（文件未变、
    ///   有效性/兼容性仍满足才同步代际；否则保留原草稿由 status 拒绝）；
    /// - 同端口键草稿 ECID 与在线目标不一致且该端口无活跃刷机任务 → 丢弃旧机草稿；
    /// - 代际一致 / 无草稿 / 该端口无在线目标 → 零磁盘探测、零 @Published 重发。
    private func synchronizeFirmwareDraftsWithOnlineTargets() {
        guard !firmwareDrafts.isEmpty else { return }
        var onlineTargetsByKey: [String: [RestoreTarget]] = [:]
        for target in allAvailableTargets {
            guard let key = stablePortKeyProvider(target) else { continue }
            onlineTargetsByKey[key, default: []].append(target)
        }
        guard !onlineTargetsByKey.isEmpty else { return }
        for (key, targets) in onlineTargetsByKey {
            guard let draft = firmwareDrafts[key],
                  draft.stablePortKey == key else { continue }
            let matchingTarget = targets.first {
                draft.deviceECID.caseInsensitiveCompare($0.canonicalHex)
                    == .orderedSame
            }
            guard let matchingTarget else {
                // 同端口键上已无该 ECID 的在线目标：确认端口没有在制任务后
                // 丢弃旧机草稿（绝不拿旧机草稿给新机串台）。
                guard !hasActiveRestoreTask(onPortKey: key),
                      let onlineTarget = targets.first else { continue }
                discardFirmwareDraft(for: onlineTarget)
                continue
            }
            guard draft.connectionGeneration
                    != matchingTarget.connectionGeneration else { continue }
            _ = revalidateDraftIfSameDevice(for: matchingTarget)
        }
    }

    /// 该稳定端口键上是否存在活跃刷机任务（主/次 attempt 或注册表登记）。
    private func hasActiveRestoreTask(onPortKey key: String) -> Bool {
        guard !key.isEmpty else { return false }
        if let activeAttempt, activeAttempt.stablePortKey == key { return true }
        if let secondaryAttempt, secondaryAttempt.stablePortKey == key {
            return true
        }
        return taskRegistry.registrations.values.contains { $0.portKey == key }
    }

    /// R11.32A8：任务快照 → 硬件卡点诊断的只读投影（供 Track 2 快捷卡 / 深诊卡消费）。
    ///
    /// 纯内存读取（`cfgutilOutputTail` 为内存原始日志尾 + `failureText` 原始失败
    /// 摘要），渲染期零读盘、零状态写入。
    func diagnosticSummary(
        for task: RestoreTaskSnapshot?
    ) -> RestoreFailureHardwareDiagnosis? {
        guard let task else { return nil }
        return RestoreFailureHardwareDiagnosis.analyze(
            logLines: task.cfgutilOutputTail,
            failureText: task.failureText)
    }

    func scanFirmwareDirectory(_ directory: URL) async {
        guard !isRestoreTaskActive else { return }
        hasUserRestorePreparationContext = true
        isLoadingFirmware = true
        defer { isLoadingFirmware = false }
        do {
            let result = try await firmwareLibrary.addDirectory(directory)
            firmwareLibraryEntries = result.entries
            firmwareLibraryRoots = await firmwareLibrary.libraryRoots()
            refreshFirmwareDirectoryWatcher()
            _ = firmwarePreferences?.reconcileStaleIdentitiesIfContentUnchanged(
                in: result.entries)
            firmwareCandidates = result.entries.map(\.url)
            firmwareLibraryMessage = libraryMessage(for: result)
            await refreshFirmwarePreferenceResolutions()
            retryAutomaticFirmwareSelectionIfNeeded()
        } catch {
            firmwareLibraryMessage =
                "固件目录未完成索引：\(error.localizedDescription)"
        }
    }

    static func resolvedPrewarmFallbackReason(
        managerError: String?,
        snapshotFailure: String
    ) -> String {
        if let managerError, !managerError.isEmpty { return managerError }
        if !snapshotFailure.isEmpty { return snapshotFailure }
        return "预热前置校验失败"
    }

    /// R11.24：预热引擎在设备动作之前失败时的回退原因。只使用本次引擎结果，
    /// 不读取可能陈旧的全局 `PrewarmBundleManager.lastError`；文案前缀与
    /// 「启动前预热校验失败」区分，便于定位失败发生在启动前还是启动后。
    static func enginePreDeviceFallbackReason(
        snapshotFailure: String
    ) -> String {
        let detail = snapshotFailure.trimmingCharacters(
            in: .whitespacesAndNewlines)
        return detail.isEmpty
            ? "预热引擎启动前失败，已回退官方 cfgutil。"
            : "预热引擎启动前失败：\(detail)"
    }

    @discardableResult
    func redetectCfgutilAvailability() -> Bool {
        if let found = CfgutilRestoreEngine.locateCfgutil() {
            cfgutilURL = found
        }
        isCfgutilAvailable = cfgutilURL != nil
        return isCfgutilAvailable
    }

    @discardableResult
    func ensureDeepSessionModel(device: DeviceControlModel) -> DeepRestoreSessionModel {
        if let deepSessionModel { return deepSessionModel }
        let environment = AppDeepRestoreEnvironment(
            devicesProvider: {
                device.observedDevices.compactMap(DeepRestoreSheet.bridge)
            },
            busyProvider: { [weak self] in
                guard let self else { return true }
                return self.taskRegistry.activeCount > 0
                    || self.currentTask != nil
                    || self.secondaryTask != nil
            },
            wholeSHAProvider: { [weak self] url in
                let path = url.standardizedFileURL.path
                return self?.firmwareLibraryEntries.first {
                    $0.url.standardizedFileURL.path == path
                }?.wholeFileSHA256
            })
        let created = DeepRestoreSessionModel(environment: environment)
        deepSessionModel = created
        return created
    }

    /// R11.31.2（B1）：幂等加载。
    ///
    /// 父层启动时已加载过，切回「固件与恢复」Tab 再次触发 `.task` 时默认
    /// 直接复用内存态、零磁盘重读；用户主动「刷新固件库」路径必须传
    /// `force: true`（走既有 `refreshFirmwareLibrary()` 重扫磁盘）。
    func loadFirmwareLibrary(force: Bool = false) async {
        if force {
            // force 走既有磁盘重扫路径；若刷机中被既有守卫延后，标记保持
            // 未加载，下一次默认加载仍会做一次内存级重取。
            await refreshFirmwareLibrary()
            hasLoadedFirmwareLibrary = false
            return
        }
        guard !hasLoadedFirmwareLibrary else { return }
        do {
            // R11.31.2A：启动加载时先剔除已确认不存在的索引记录（只删
            // 索引，不删磁盘文件，外置盘指纹缓存不受影响）。
            await pruneMissingFirmwareIndexEntries()
            firmwareLibraryEntries = try await firmwareLibrary.loadEntries()
            _ = firmwarePreferences?.reconcileStaleIdentitiesIfContentUnchanged(
                in: firmwareLibraryEntries)
            firmwareCandidates = firmwareLibraryEntries.map(\.url)
            firmwareLibraryRoots = await firmwareLibrary.libraryRoots()
            refreshFirmwareDirectoryWatcher()
            let ignoredTemporary =
                await firmwareLibrary.ignoredTemporaryEntryCount()
            firmwareLibraryMessage =
                ignoredTemporary > 0
                    ? "已恢复 \(firmwareLibraryEntries.count) 个本地固件索引；已隔离 \(ignoredTemporary) 个遗留临时测试条目。"
                    : "已恢复 \(firmwareLibraryEntries.count) 个本地固件索引。"
            await refreshFirmwarePreferenceResolutions()
            retryAutomaticFirmwareSelectionIfNeeded()
            if autoScanFirmwareOnLaunch, !didAutoDiscoverFirmware {
                didAutoDiscoverFirmware = true
                startFirmwareDiscovery()
            }
            hasLoadedFirmwareLibrary = true
        } catch {
            hasLoadedFirmwareLibrary = false
            firmwareLibraryMessage =
                "固件索引无法读取：\(error.localizedDescription)"
        }
    }

    func refreshFirmwareLibrary() async {
        guard !isRestoreTaskActive else { return }
        hasUserRestorePreparationContext = true
        do {
            let result = try await firmwareLibrary.refresh()
            firmwareLibraryEntries = result.entries
            firmwareLibraryRoots = await firmwareLibrary.libraryRoots()
            refreshFirmwareDirectoryWatcher()
            _ = firmwarePreferences?.reconcileStaleIdentitiesIfContentUnchanged(
                in: result.entries)
            firmwareCandidates = result.entries.map(\.url)
            firmwareLibraryMessage = libraryMessage(for: result)
            await refreshFirmwarePreferenceResolutions()
            retryAutomaticFirmwareSelectionIfNeeded()
        } catch {
            firmwareLibraryMessage =
                "固件库刷新失败：\(error.localizedDescription)"
        }
    }

    /// R11.31.2A：生产固件列表投影（排除「离线·已移动」僵尸条目）。
    var visibleFirmwareLibraryEntries: [FirmwareLibraryEntry] {
        FirmwareLibraryProjection.visibleEntries(firmwareLibraryEntries)
    }

    /// R11.31.2A：从持久固件库索引剔除**已确认不存在**的失效条目。
    /// 只删索引记录，不删磁盘文件；外置盘指纹缓存（`IPSWIndexCache`）不动。
    @discardableResult
    func pruneMissingFirmwareIndexEntries() async -> FirmwareLibraryCleanupResult {
        guard !isRestoreTaskActive else { return .none }
        do {
            return try await firmwareLibrary.pruneMissingEntries(
                fileExistence: firmwareFileExistenceProvider)
        } catch {
            firmwareLibraryMessage = "固件索引清理失败：\(error.localizedDescription)"
            return .none
        }
    }

    /// R11.31.2A：无设备页「重新扫描」的统一完整刷新管线：
    /// 清理失效索引 → 真实目录发现（Spotlight/mdfind）→ 当前已挂载外置卷
    /// 一次性零句柄浅扫（复用 R11.31.1 启动浅扫路径）→ 刷新内存列表并
    /// 产出可用 / 清理中文完成反馈。单飞：扫描中重复调用直接返回。
    @discardableResult
    func rescanFirmwareLibrary() async -> FirmwareRescanOutcome {
        guard !isRescanning else {
            return FirmwareRescanOutcome(
                availableCount: FirmwareLibraryProjection.availableEntries(
                    firmwareLibraryEntries).count,
                cleanedMissingCount: 0,
                discoveredCandidateCount: 0,
                mountedVolumeCandidateCount: 0,
                summary: lastRescanSummary,
                skippedForRestore: false)
        }
        guard !isRestoreTaskActive else {
            let summary = "刷机进行中，重新扫描已延后。"
            lastRescanSummary = summary
            firmwareLibraryMessage = summary
            return FirmwareRescanOutcome.skippedForActiveRestore(
                availableCount: FirmwareLibraryProjection.availableEntries(
                    firmwareLibraryEntries).count,
                summary: summary)
        }
        isRescanning = true
        lastRescanSummary = nil
        defer { isRescanning = false }
        hasUserRestorePreparationContext = true

        let cleanup = await pruneMissingFirmwareIndexEntries()
        let roots = await firmwareLibrary.libraryRoots()
        let discovered: [URL]
        var discoveryNotice: String?
        if let provider = firmwareRescanDiscoveryProvider {
            discovered = await provider(roots)
        } else {
            discovered = await firmwareDiscoveryService.discoverIPSWURLs(
                roots: roots,
                home: FileManager.default.homeDirectoryForCurrentUser,
                minimumByteSize:
                    FirmwareIPSWSizeGate.productionMinimumByteSize)
            discoveryNotice = await firmwareDiscoveryService.lastScanNotice
        }
        let mounted: [URL]
        if let provider = firmwareRescanMountedVolumeScanProvider {
            mounted = await provider()
        } else {
            mounted = await firmwareRealtimeMonitor
                .scanMountedVolumesOnceForRescan()
        }
        do {
            let result = try await firmwareLibrary.refresh(
                discoveredURLs: discovered + mounted,
                pruneMissing: true)
            firmwareLibraryEntries = result.entries
            firmwareLibraryRoots = await firmwareLibrary.libraryRoots()
            refreshFirmwareDirectoryWatcher()
            _ = firmwarePreferences?.reconcileStaleIdentitiesIfContentUnchanged(
                in: result.entries)
            firmwareCandidates = result.entries.map(\.url)
            await refreshFirmwarePreferenceResolutions()
            retryAutomaticFirmwareSelectionIfNeeded()
            let available = FirmwareLibraryProjection.availableEntries(
                result.entries).count
            let summary =
                "扫描完成：可用 \(available) 个固件，已清理 \(cleanup.removedCount) 个失效条目"
            lastRescanSummary = summary
            firmwareLibraryMessage = summary
            firmwareDiscoveryMessage =
                Self.firmwareDiscoveryText(summary, notice: discoveryNotice)
            return FirmwareRescanOutcome(
                availableCount: available,
                cleanedMissingCount: cleanup.removedCount,
                discoveredCandidateCount: discovered.count,
                mountedVolumeCandidateCount: mounted.count,
                summary: summary,
                skippedForRestore: false)
        } catch {
            let summary = "重新扫描失败：\(error.localizedDescription)"
            lastRescanSummary = summary
            firmwareLibraryMessage = summary
            firmwareDiscoveryMessage =
                Self.firmwareDiscoveryText(summary, notice: discoveryNotice)
            return FirmwareRescanOutcome(
                availableCount: FirmwareLibraryProjection.availableEntries(
                    firmwareLibraryEntries).count,
                cleanedMissingCount: cleanup.removedCount,
                discoveredCandidateCount: discovered.count,
                mountedVolumeCandidateCount: mounted.count,
                summary: summary,
                skippedForRestore: false)
        }
    }

    /// Single-flight lightweight discovery. The main actor only manages
    /// state; mdfind and ZIP metadata reads run in their own actors.
    func startFirmwareDiscovery() {
        if isFirmwareDiscoveryActive {
            firmwareDiscoveryTask?.cancel()
            let service = firmwareDiscoveryService
            Task { await service.cancel() }
            firmwareDiscoveryTask = nil
            isFirmwareDiscoveryActive = false
        }
        switch FirmwareDiscoveryPolicy.action(
            isRestoreActive: isRestoreTaskActive,
            isScanning: isFirmwareDiscoveryActive) {
        case .deferForRestore:
            firmwareDiscoveryPending = true
            firmwareDiscoveryMessage = "Restore 进行中，自动固件扫描已延后。"
            return
        case .coalesce:
            firmwareDiscoveryPending = true
            return
        case .start:
            break
        }
        firmwareDiscoveryPending = false
        isFirmwareDiscoveryActive = true
        let scanID = UUID()
        firmwareDiscoveryScanID = scanID
        firmwareDiscoveryMessage = L10n.t("正在扫描本地 IPSW…")
        firmwareDiscoveryTask = Task(priority: .utility) { [weak self] in
            await self?.performFirmwareDiscovery(scanID: scanID)
        }
    }

    private func refreshFirmwareDirectoryWatcher() {
        firmwareDirectoryWatcher.onChange = { [weak self] in
            self?.startFirmwareDiscovery()
        }
        firmwareDirectoryWatcher.update(roots: firmwareLibraryRoots)
        if isFirmwareRealtimeTrackingActive {
            firmwareRealtimeMonitor.updateRoots(firmwareLibraryRoots)
        }
    }

    func cancelFirmwareDiscovery() {
        firmwareDiscoveryScanID = nil
        firmwareDiscoveryTask?.cancel()
        let service = firmwareDiscoveryService
        Task { await service.cancel() }
        firmwareDiscoveryTask = nil
        firmwareDiscoveryPending = false
        isFirmwareDiscoveryActive = false
        firmwareDiscoveryMessage = "固件扫描已取消。"
    }

    func resumeDeferredFirmwareDiscoveryIfNeeded() {
        guard firmwareDiscoveryPending, !isRestoreTaskActive else { return }
        startFirmwareDiscovery()
    }

    func removeFirmwareDirectory(_ directory: URL) async {
        do {
            let entries = try await firmwareLibrary.removeRoot(directory)
            firmwareLibraryEntries = entries
            firmwareLibraryRoots = await firmwareLibrary.libraryRoots()
            refreshFirmwareDirectoryWatcher()
            firmwareCandidates = entries.map(\.url)
            firmwareLibraryMessage = "已移除固件目录；文件本身未删除。"
            await refreshFirmwarePreferenceResolutions()
            retryAutomaticFirmwareSelectionIfNeeded()
        } catch {
            firmwareLibraryMessage =
                "移除固件目录失败：\(error.localizedDescription)"
        }
    }

    // MARK: - R11.25 固件库实时回调接线

    /// monitor 的提示/暂停状态变化需要让 UI 保持响应（只转发，不改变语义）。
    private var firmwareRealtimeMonitorObservation: AnyCancellable?
    /// R11.31.1B（B2）：深度诊断等操作结束时 `ActiveOperationCoordinator`
    /// 变为空闲，这里补跑被刷机避让延后的启动浅扫（幂等，只跑一次）。
    private var activeOperationBusyObservation: AnyCancellable?

    /// 视图出现后启动一次实时追踪；重复调用无副作用。
    /// 事件由 `FirmwareRealtimeMonitor` 完成 1.5–2.0s 防抖后调用本回调，再交给
    /// 既有 single-flight 扫描入口；全程事件驱动，不做任何定时轮询。
    func startFirmwareRealtimeTracking() {
        guard !isFirmwareRealtimeTrackingActive else { return }
        isFirmwareRealtimeTrackingActive = true
        if firmwareRealtimeMonitorObservation == nil {
            firmwareRealtimeMonitorObservation = firmwareRealtimeMonitor
                .objectWillChange
                .sink { [weak self] _ in
                    self?.objectWillChange.send()
                }
        }
        firmwareRealtimeMonitor.onRefreshNeeded = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard !self.isRestoreTaskActive else {
                    self.firmwareDiscoveryPending = true
                    return
                }
                self.startFirmwareDiscovery()
            }
        }
        // R11.31B：外置卷仅由挂载事件一次性浅扫，绝不进入 DispatchSource
        // 长期监听；浅扫结果交给固件库并触发缓存优先的元数据补读。
        _ = makeFirmwareIndexMetadataService()
        firmwareRealtimeMonitor.externalVolumeScanner = { volume in
            // R11.31.3B（P1-2）：外置浅扫也统一走生产装配（同一 10 MiB 门禁）。
            FirmwareProductionAssembly.scanExternalVolumeOnce(
                volumeRoot: volume)
        }
        firmwareRealtimeMonitor.onExternalVolumeScanned = { [weak self] volume, urls in
            self?.handleExternalVolumeFirmwareScan(volume: volume, urls: urls)
        }
        // R11.31.1B（B2）：启动前已挂载的外置固件盘做一次只读浅扫；
        // 刷机 / 深度诊断进行中延后，空闲后补跑一次（不轮询扫盘）。
        firmwareRealtimeMonitor.startupVolumeScanBusyProvider = { [weak self] in
            guard let self else { return true }
            return self.isRestoreTaskActive
                || ActiveOperationCoordinator.shared.isBusy
        }
        if activeOperationBusyObservation == nil {
            activeOperationBusyObservation =
                ActiveOperationCoordinator.shared.objectWillChange
                .sink { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.firmwareRealtimeMonitor
                            .runDeferredStartupExternalVolumeScanIfNeeded()
                    }
                }
        }
        firmwareRealtimeMonitor.start(roots: firmwareLibraryRoots)
    }

    /// Restore 启动 `pause()`、结束 `resume()`（补扫一次并恢复订阅）。
    /// 由任务生命周期关键点调用；UI 的 `isRestoreTaskActive` 变化兜底再调一次。
    func syncFirmwareRealtimeTrackingForTaskState() {
        guard isFirmwareRealtimeTrackingActive else { return }
        if isRestoreTaskActive {
            if !firmwareRealtimeMonitor.isPaused {
                firmwareRealtimeMonitor.pause()
            }
        } else if firmwareRealtimeMonitor.isPaused {
            firmwareRealtimeMonitor.resume()
        }
        if !isRestoreTaskActive {
            // R11.31B：刷机结束后才继续补读挂载卷 metadata（max 2 路）。
            firmwareIndexMetadataService?.pumpIfAllowed()
            // R11.31.1B（B2）：刷机让出的启动浅扫在空闲后补跑一次。
            firmwareRealtimeMonitor
                .runDeferredStartupExternalVolumeScanIfNeeded()
        }
    }

    // MARK: - R11.31B 外置卷缓存优先扫描接线

    private func makeFirmwareIndexMetadataService() -> FirmwareIndexMetadataService {
        if let firmwareIndexMetadataService {
            return firmwareIndexMetadataService
        }
        let service = FirmwareIndexMetadataService(
            cache: firmwareIndexCache,
            metadataReader: metadataReader,
            isRestoreBusyProvider: { [weak self] in
                guard let self else { return true }
                // 标准恢复 / 深度诊断进行中一律避让，绝不争抢带宽。
                return self.isRestoreTaskActive
                    || ActiveOperationCoordinator.shared.isBusy
            })
        service.onMetadataHydrated = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAfterExternalVolumeHydrationIfReady()
            }
        }
        firmwareIndexMetadataService = service
        return service
    }

    /// 挂载浅扫完成：缓存命中项立即进入扫描；未命中项先展示预览条目，
    /// 由补读队列在后台（最多 2 路）写缓存后再合并刷新。
    private func handleExternalVolumeFirmwareScan(
        volume: URL,
        urls: [URL]
    ) {
        let standardized = volume.resolvingSymlinksInPath()
            .standardizedFileURL
        let volumePath = standardized.path
        if urls.isEmpty {
            // 卸载：立刻移除该卷相关视图项与扫描结果（文件本身不动）。
            externalVolumeFirmwareURLsByVolumePath[volumePath] = nil
            removeFirmwarePresentationForUnmountedVolume(volumePath)
            return
        }
        externalVolumeFirmwareURLsByVolumePath[volumePath] = urls
        guard !isRestoreTaskActive else {
            // 刷机中：浅扫结果先记下，元数据补读由 busy provider 拦截。
            firmwareDiscoveryPending = true
            return
        }
        let service = makeFirmwareIndexMetadataService()
        var allCached = true
        for url in urls {
            let item = service.previewItem(for: url, volumeRoot: standardized)
            allCached = allCached && item.cacheHit
        }
        if allCached {
            startFirmwareDiscovery()
        }
        // 未全部命中时等待 hydration 回调，避免与固件库 metadata 读取重复解压。
    }

    private func refreshAfterExternalVolumeHydrationIfReady() {
        guard isFirmwareRealtimeTrackingActive else { return }
        guard !isRestoreTaskActive else {
            firmwareDiscoveryPending = true
            return
        }
        // R11.31.5 P1-2：不能要求每条 URL 都命中缓存——损坏的 IPSW 永远不会
        // 进入缓存，逐条判定会永久卡死整个卷。补读服务 `isIdle` 表示全部任务
        // 已跑完（失败项已被跳过），此时即合并同卷其他完好固件。
        let service = makeFirmwareIndexMetadataService()
        guard service.isIdle else { return }
        startFirmwareDiscovery()
    }

    /// 挂载卷卸载后从视图层立即移除其条目（磁盘索引保留，重插可复用）。
    private func removeFirmwarePresentationForUnmountedVolume(
        _ volumePath: String
    ) {
        guard volumePath != "/", !volumePath.isEmpty else { return }
        let prefix = volumePath + "/"
        let survivors = firmwareLibraryEntries.filter {
            let path = $0.url.standardizedFileURL.path
            return path != volumePath && !path.hasPrefix(prefix)
        }
        guard survivors.count != firmwareLibraryEntries.count else { return }
        firmwareLibraryEntries = survivors
        firmwareCandidates = survivors.map(\.url)
        if let selectedID = firmwareLibraryEntryID,
           !survivors.contains(where: { $0.id == selectedID }) {
            firmwareLibraryEntryID = nil
            recommendedFirmware = nil
        }
        let selectedPath = firmwareURL?.standardizedFileURL.path
        if let selectedPath,
           (selectedPath == volumePath || selectedPath.hasPrefix(prefix)) {
            firmwareURL = nil
            firmwareMetadata = nil
            firmwareValidity = .unverified
            firmwareFileIdentity = nil
        }
    }

    /// 非阻塞提示：存在疑似未启用 Spotlight 的外置卷。UI 只做提示，不阻塞管理。
    var firmwareRealtimeUnindexedVolumeNotice: String? {
        isFirmwareRealtimeTrackingActive
            ? firmwareRealtimeMonitor.unindexedVolumeNotice
            : nil
    }

    /// 前台返回时只对已索引条目做 stat/存在性检查；需要重扫时由 monitor
    /// 统一按同一防抖窗口回调 `onRefreshNeeded`，这里不再额外触发扫描。
    private func verifyIndexedFirmwarePathsOnActivation() {
        guard isFirmwareRealtimeTrackingActive, !isRestoreTaskActive else { return }
        firmwareRealtimeMonitor.quickVerifyIndexedPaths(firmwareLibraryEntries)
        // R11.31.1B（B2）：前台返回时补跑被延后的启动浅扫（幂等，只跑一次）。
        firmwareRealtimeMonitor
            .runDeferredStartupExternalVolumeScanIfNeeded()
    }

    // MARK: - R11.25 固件库批量管理

    /// 批量预热/释放使用的管理器（生产恒为 shared；测试注入隔离实现）。
    var firmwareBatchPrewarmService: any FirmwareBatchPrewarmServicing =
        PrewarmBundleManager.shared

    /// 批量废纸篓使用的系统删除原语（生产为系统废纸篓；测试可注入隔离实现）。
    var firmwareBatchTrashOperation: (URL) throws -> Void = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    /// 刷机进行中禁止一切批量文件变更；只读展示不受影响。
    var isFirmwareBatchMutationAllowed: Bool { !isRestoreTaskActive }

    /// 固件库行的纯投影（体积/目录/预热状态/位置徽章）。
    func firmwareLibraryRowPresentation(
        for entry: FirmwareLibraryEntry
    ) -> FirmwareLibraryRowPresentation {
        FirmwareLibraryRowPresentation(
            entryID: entry.id,
            title: Self.firmwareLibraryTitle(for: entry),
            ipswSizeText: Self.firmwareLibrarySizeText(for: entry),
            directoryPath: entry.url.deletingLastPathComponent().path,
            prewarmStatusText: firmwareLibraryPrewarmStatusText(for: entry),
            locationBadge: Self.firmwareLibraryLocationBadge(for: entry))
    }

    /// 批量预热：逐个 `enqueuePrewarm(ipswURL:)` 串行入队，绝不并发。
    /// R11.31.7（P1-4）：逐条保留决策原因，汇总使用
    /// `PrewarmBatchEnqueueSummary.summaryText` 分类计数，绝不把所有跳过混成一个数字。
    func batchEnqueuePrewarm(
        entryIDs: [UUID]
    ) async -> FirmwareBatchPrewarmResult {
        guard isFirmwareBatchMutationAllowed else {
            return FirmwareBatchPrewarmResult(
                queued: 0, skipped: 0,
                summaryText: "刷机任务进行中，批量预热已禁用。")
        }
        let service = firmwareBatchPrewarmService
        let forceOfficial = UserDefaults.standard.bool(
            forKey: "ui.forceOfficialCfgutilOnly")
        var items: [PrewarmBatchItemDecision] = []
        var seen = Set<UUID>()
        for id in entryIDs where seen.insert(id).inserted {
            guard let entry = firmwareLibraryEntries.first(where: {
                $0.id == id
            }) else {
                items.append(PrewarmBatchItemDecision(
                    ipswPath: "missing-\(id.uuidString)",
                    decision: .skipped(reason: "固件条目已不在库中")))
                continue
            }
            let path = entry.url.standardizedFileURL.path
            if forceOfficial {
                items.append(PrewarmBatchItemDecision(
                    ipswPath: path,
                    decision: .skipped(reason: "已启用强制官方 cfgutil，已跳过预热。")))
                continue
            }
            guard entry.isRestoreEligible else {
                items.append(PrewarmBatchItemDecision(
                    ipswPath: path,
                    decision: .skipped(reason: "固件不可用或未通过校验")))
                continue
            }
            if let record = service.record(forIPSWAt: entry.url) {
                items.append(PrewarmBatchItemDecision(
                    ipswPath: path,
                    decision: .alreadyPrewarmed(bundleKey: record.bundleKey)))
                continue
            }
            if service.activePrewarmPath == path
                || service.queuedPrewarmPaths.contains(path) {
                items.append(PrewarmBatchItemDecision(
                    ipswPath: path,
                    decision: .skipped(reason: "已在预热队列中")))
                continue
            }
            let eligibility = service.prewarmEligibility(for: entry.url)
            guard eligibility == .eligible else {
                items.append(PrewarmBatchItemDecision(
                    ipswPath: path,
                    decision: .skipped(
                        reason: Self.firmwareBatchPrewarmEligibilityMessage(
                            eligibility))))
                continue
            }
            // 串行：一次只入队一个，绝不使用并发 TaskGroup。
            items.append(PrewarmBatchItemDecision(
                ipswPath: path,
                decision: service.enqueuePrewarm(ipswURL: entry.url)))
        }
        let summary = PrewarmBatchEnqueueSummary(items: items)
        let skipBreakdown = Self.prewarmSkipReasonBreakdown(items)
        let message = skipBreakdown.isEmpty
            ? summary.summaryText
            : summary.summaryText + "逐条跳过原因："
                + skipBreakdown.joined(separator: "；") + "。"
        firmwareLibraryMessage = message
        return FirmwareBatchPrewarmResult(
            queued: summary.queuedCount,
            skipped: summary.skippedCount,
            summaryText: message)
    }

    /// R11.31.7（P1-4）：跳过原因按原文分类计数；同一原因才合并数字，
    /// 不同原因逐条可见，绝不把所有跳过混成一个总数。
    private static func prewarmSkipReasonBreakdown(
        _ items: [PrewarmBatchItemDecision]
    ) -> [String] {
        var counts: [String: Int] = [:]
        for item in items {
            guard case .skipped = item.decision else { continue }
            let reason = item.reasonText.isEmpty ? "原因未知" : item.reasonText
            counts[reason, default: 0] += 1
        }
        return counts.keys.sorted().map { reason in
            "\(reason) \(counts[reason] ?? 0) 个"
        }
    }

    private static func firmwareBatchPrewarmEligibilityMessage(
        _ eligibility: PrewarmBundleManager.PrewarmEligibility
    ) -> String {
        switch eligibility {
        case .eligible:
            return ""
        case .missing:
            return "IPSW 不存在或不可读"
        case .notRegularFile:
            return "IPSW 不是普通文件"
        case .notUniversalMacIPSW:
            return "不是可预热的 Universal Mac IPSW"
        case .configuredRestoreBundle:
            return "该路径已是恢复包目录，无需重复预热"
        case .versionUnsupported:
            return "该固件版本不支持预热通道，将使用官方 cfgutil"
        }
    }

    /// 批量释放：只 `removeAsync(bundleKey:)` 删除预热缓存，绝不删除原 IPSW。
    func batchReleasePrewarm(
        entryIDs: [UUID]
    ) async -> FirmwareBatchReleaseResult {
        guard isFirmwareBatchMutationAllowed else {
            return FirmwareBatchReleaseResult(released: 0, freedBytes: 0)
        }
        let service = firmwareBatchPrewarmService
        var released = 0
        var freedBytes: Int64 = 0
        var seen = Set<UUID>()
        for id in entryIDs where seen.insert(id).inserted {
            guard let entry = firmwareLibraryEntries.first(where: {
                $0.id == id
            }),
                  let record = service.record(forIPSWAt: entry.url) else {
                continue
            }
            // 唯一允许的删除动作：删 MRA 预热缓存；原 IPSW 文件不在这里出现。
            guard await service.removeAsync(bundleKey: record.bundleKey)
            else { continue }
            released += 1
            freedBytes += max(0, record.diskBytes)
        }
        firmwareLibraryMessage = released > 0
            ? "已释放 \(released) 个预热缓存，回收 \(Self.firmwareLibraryByteText(freedBytes))；原 IPSW 未删除。"
            : "所选条目没有可释放的预热缓存。"
        return FirmwareBatchReleaseResult(
            released: released,
            freedBytes: freedBytes)
    }

    /// 批量废纸篓：仅非刷机状态下可用（二次确认由 UI 负责），
    /// 使用 `trashItem` 移入系统废纸篓；被删条目若为当前选中固件立即清空选中态。
    func batchTrash(entryIDs: [UUID]) async throws -> FirmwareBatchTrashResult {
        guard isFirmwareBatchMutationAllowed else {
            throw FirmwareBatchMutationError.restoreInProgress
        }
        let requested = Set(entryIDs)
        let targets = firmwareLibraryEntries.filter {
            requested.contains($0.id)
        }
        // R11.32A4（GPT #7）：逐文件存在性检查 + 系统废纸篓调用**整体在后台**执行，
        // 主线程只接收并应用结果（批量移废纸篓不再在 @MainActor 上同步做文件 I/O）。
        let work: [(id: UUID, url: URL, bytes: Int64)] = targets.compactMap { entry in
            // iCloud 占位/不可读条目不动系统文件，避免删掉唯一引用。
            guard entry.accessState == nil else { return nil }
            return (entry.id, entry.url, Self.firmwareLibraryFileBytes(entry))
        }
        let trashOperation = firmwareBatchTrashOperation
        let errorBox = FirmwareBatchTrashErrorBox()
        let outcome = await Task.detached(priority: .utility) {
            () -> (trashed: [UUID], bytes: Int64, failed: Int) in
            var trashed: [UUID] = []
            var bytes: Int64 = 0
            var failed = 0
            for item in work {
                guard FileManager.default.fileExists(atPath: item.url.path) else {
                    continue
                }
                do {
                    try trashOperation(item.url)
                    trashed.append(item.id)
                    bytes += item.bytes
                } catch {
                    failed += 1
                    errorBox.record(error)
                }
            }
            return (trashed, bytes, failed)
        }.value
        var trashedIDs: [UUID] = outcome.trashed
        var trashedBytes: Int64 = outcome.bytes
        let failedCount = outcome.failed
        let firstError = errorBox.error
        guard !trashedIDs.isEmpty else {
            if let firstError { throw firstError }
            return FirmwareBatchTrashResult(trashed: 0, bytes: 0)
        }
        let removed = Set(trashedIDs)
        if let selectedID = firmwareLibraryEntryID,
           removed.contains(selectedID) {
            clearFirmwareSelectionAfterTrash()
        }
        // 先投影移除，保证即使索引落盘失败也不会出现“已删除但仍可选中”。
        firmwareLibraryEntries.removeAll { removed.contains($0.id) }
        firmwareCandidates = firmwareLibraryEntries.map(\.url)
        // 索引同步：仅当所有已登记目录仍在磁盘上时才做 prune，避免把
        // “外置盘暂时未挂载”的条目一并剪掉。
        let roots = firmwareLibraryRoots
        let rootsArePresent = !roots.isEmpty && roots.allSatisfy {
            FileManager.default.fileExists(atPath: $0.path)
        }
        if rootsArePresent, !isRestoreTaskActive,
           let result = try? await firmwareLibrary.refresh(pruneMissing: true) {
            firmwareLibraryEntries = result.entries
            firmwareCandidates = result.entries.map(\.url)
            firmwareLibraryRoots = await firmwareLibrary.libraryRoots()
            refreshFirmwareDirectoryWatcher()
        }
        firmwareLibraryMessage = failedCount > 0
            ? "已将 \(trashedIDs.count) 个文件（\(Self.firmwareLibraryByteText(trashedBytes))）移至系统废纸篓；\(failedCount) 个未能移动。"
            : "已将 \(trashedIDs.count) 个文件（\(Self.firmwareLibraryByteText(trashedBytes))）移至系统废纸篓。"
        return FirmwareBatchTrashResult(
            trashed: trashedIDs.count,
            bytes: trashedBytes)
    }

    /// 批量废纸篓后清空悬空的当前选中固件；设备选择与任务状态不动。
    private func clearFirmwareSelectionAfterTrash() {
        firmwareURL = nil
        firmwareMetadata = nil
        firmwareFileIdentity = nil
        buildManifestSHA256 = ""
        firmwareSHA256 = ""
        firmwareValidity = .unverified
        firmwareLibraryEntryID = nil
        firmwareSelectionSource = .none
        recommendedFirmware = nil
        firmwarePreferenceIssue = ""
        firmwarePreferenceIssueScope = .none
        hardwareCompatibility = Self.defaultCompatibility
    }

    /// R11.31.7（P1-4）：固件库标题。平台标签与恢复页共用同一分类器，
    /// 保持 `文件名 · macOS 版本 · Build · 平台标签` 的可读格式，不丢版本/Build。
    static func firmwareLibraryTitle(
        for entry: FirmwareLibraryEntry
    ) -> String {
        let version = entry.metadata?.productVersion.map { "macOS \($0)" }
            ?? "版本未知"
        let build = entry.metadata?.productBuild ?? "Build 未知"
        let platform = FirmwarePlatformClassifier.classify(
            metadata: entry.metadata,
            fileName: entry.url.lastPathComponent)
        return "\(entry.url.lastPathComponent) · \(version) · \(build) · \(platform.title)"
    }

    private static func firmwareLibrarySizeText(
        for entry: FirmwareLibraryEntry
    ) -> String {
        let bytes = firmwareLibraryFileBytes(entry)
        guard bytes > 0 else { return "体积未知" }
        return firmwareLibraryByteText(bytes)
    }

    private static func firmwareLibraryFileBytes(
        _ entry: FirmwareLibraryEntry
    ) -> Int64 {
        if let size = entry.fileIdentity?.sizeBytes {
            return Int64(clamping: size)
        }
        if let attributes = try? FileManager.default.attributesOfItem(
            atPath: entry.url.path),
           let size = attributes[.size] as? NSNumber {
            return max(0, size.int64Value)
        }
        return 0
    }

    private static func firmwareLibraryByteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(
            fromByteCount: max(0, bytes),
            countStyle: .file)
    }

    private func firmwareLibraryPrewarmStatusText(
        for entry: FirmwareLibraryEntry
    ) -> String {
        let service = firmwareBatchPrewarmService
        let path = entry.url.standardizedFileURL.path
        if service.activePrewarmPath == path {
            let fraction = min(max(service.activePrewarmFraction, 0), 1)
            return "预热中 \(Int((fraction * 100).rounded()))%"
        }
        if service.queuedPrewarmPaths.contains(path) {
            return "排队中"
        }
        if let record = service.record(forIPSWAt: entry.url) {
            return "已预热 · "
                + Self.firmwareLibraryByteText(max(0, record.diskBytes))
        }
        return "未预热"
    }

    private static func firmwareLibraryLocationBadge(
        for entry: FirmwareLibraryEntry
    ) -> String {
        switch entry.accessState {
        case .cloudNotDownloaded:
            return "iCloud 未下载"
        case .unreadable:
            return "不可读"
        case .none:
            break
        }
        switch entry.state {
        case .available:
            return "可用"
        case .missing:
            return "离线·已移动"
        case .ambiguous:
            return "待确认多副本"
        case .invalid:
            return "不可读"
        }
    }

    private func performFirmwareDiscovery(scanID: UUID) async {
        let roots = await firmwareLibrary.libraryRoots()
        let discovered = await firmwareDiscoveryService.discoverIPSWURLs(
            roots: roots,
            home: FileManager.default.homeDirectoryForCurrentUser,
            minimumByteSize:
                FirmwareIPSWSizeGate.productionMinimumByteSize)
        // R11.31.4：权限受限时模型层必须给出明确中文提示，不能静默 0 个。
        let discoveryNotice = await firmwareDiscoveryService.lastScanNotice
        // R11.31B：Spotlight / mdfind 不再返回外置卷，挂载事件一次性浅扫的
        // 结果在这里合并（同一路径去重），避免外置卷被周期扫描。
        // R11.32A4：外置卷存在性/缓存 key 判定在后台完成，扫描路径上的逐文件
        // `fileExists` 不再占用主线程；合并只做集合去重（顺序保持不变）。
        let externalReady = await externalVolumeURLsReadyForLibrary()
        let urls = Self.mergedFirmwareDiscoveryURLs(
            discovered,
            externalVolumeURLs: externalReady,
            externalURLsAlreadyVerified: true)
        guard firmwareDiscoveryScanID == scanID, !Task.isCancelled else {
            if firmwareDiscoveryScanID == scanID {
                isFirmwareDiscoveryActive = false
                firmwareDiscoveryTask = nil
                firmwareDiscoveryScanID = nil
            }
            return
        }
        guard !isRestoreTaskActive else {
            guard firmwareDiscoveryScanID == scanID else { return }
            isFirmwareDiscoveryActive = false
            firmwareDiscoveryTask = nil
            firmwareDiscoveryScanID = nil
            firmwareDiscoveryPending = true
            firmwareDiscoveryMessage = "Restore 进行中，自动固件扫描已延后。"
            return
        }
        do {
            let result = try await firmwareLibrary.refresh(
                discoveredURLs: urls,
                pruneMissing: true)
            firmwareLibraryEntries = result.entries
            firmwareLibraryRoots = await firmwareLibrary.libraryRoots()
            refreshFirmwareDirectoryWatcher()
            _ = firmwarePreferences?.reconcileStaleIdentitiesIfContentUnchanged(
                in: result.entries)
            firmwareCandidates = result.entries.map(\.url)
            firmwareLibraryMessage = libraryMessage(for: result)
            await refreshFirmwarePreferenceResolutions()
            retryAutomaticFirmwareSelectionIfNeeded()
            let base = result.scanIncomplete
                ? L10n.t("扫描完成（部分目录受权限或上限限制）。")
                : L10n.t("扫描完成。") + " \(result.discoveredCount)"
            firmwareDiscoveryMessage = Self.firmwareDiscoveryText(
                base, notice: discoveryNotice)
        } catch {
            firmwareDiscoveryMessage = Self.firmwareDiscoveryText(
                "固件扫描未完成：\(error.localizedDescription)",
                notice: discoveryNotice)
        }
        isFirmwareDiscoveryActive = false
        firmwareDiscoveryTask = nil
        if firmwareDiscoveryPending, !isRestoreTaskActive {
            firmwareDiscoveryPending = false
            startFirmwareDiscovery()
        }
    }

    /// R11.31.4：权限提示与扫描结果拼接（纯函数，便于单测）。
    nonisolated static func firmwareDiscoveryText(
        _ base: String, notice: String?
    ) -> String {
        guard let notice, !notice.isEmpty else { return base }
        return base + " " + notice
    }

    /// 只有指纹缓存已就绪的外置卷 URL 才交给固件库读取 metadata，
    /// 否则固件库 loading 与后台补读会重复解压同一文件。
    ///
    /// R11.32A4：逐文件 `fileExists` 与缓存 key 计算（真实 stat/采样）整体在后台
    /// 完成；主线程只消费「已存在且缓存命中」的 URL（顺序保持原样）。
    private func externalVolumeURLsReadyForLibrary() async -> [URL] {
        let candidates = externalVolumeFirmwareURLsByVolumePath.values.flatMap { $0 }
        let keyed: [(URL, IPSWIndexCacheKey)] = await Task.detached(priority: .utility) {
            let keyBuilder = IPSWIndexCacheKeyBuilder()
            var pairs: [(URL, IPSWIndexCacheKey)] = []
            for url in candidates {
                guard FileManager.default.fileExists(atPath: url.path),
                      let key = keyBuilder.key(forFileAt: url) else { continue }
                pairs.append((url, key))
            }
            return pairs
        }.value
        return keyed.compactMap { pair in
            firmwareIndexCache.entry(for: pair.1) != nil ? pair.0 : nil
        }
    }

    /// 合并 Spotlight 发现与挂载浅扫结果：同一路径去重，只保留仍存在的文件。
    nonisolated static func mergedFirmwareDiscoveryURLs(
        _ discovered: [URL],
        externalVolumeURLs: [URL]
    ) -> [URL] {
        mergedFirmwareDiscoveryURLs(
            discovered,
            externalVolumeURLs: externalVolumeURLs,
            externalURLsAlreadyVerified: false)
    }

    /// R11.32A4：存在性已由**后台批量 stat**证明时使用的合并入口。
    ///
    /// 主线程只做内存集合去重；`externalURLsAlreadyVerified == false` 时仍逐条
    /// `fileExists`（保留旧同步入口语义，供既有调用/测试使用）。顺序不变：
    /// 先 `discovered` 原序，再外置卷原序。
    nonisolated static func mergedFirmwareDiscoveryURLs(
        _ discovered: [URL],
        externalVolumeURLs: [URL],
        externalURLsAlreadyVerified: Bool
    ) -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()
        for url in discovered {
            let standardized = url.standardizedFileURL
            guard seen.insert(standardized.path).inserted else { continue }
            result.append(standardized)
        }
        for url in externalVolumeURLs {
            let standardized = url.standardizedFileURL
            guard seen.insert(standardized.path).inserted else { continue }
            if externalURLsAlreadyVerified {
                result.append(standardized)
            } else if FileManager.default.fileExists(atPath: standardized.path) {
                result.append(standardized)
            }
        }
        return result
    }

    func selectFirmwareFromLibrary(id: UUID) {
        guard !isRestoreTaskActive,
              let entry = firmwareLibraryEntries.first(where: { $0.id == id }) else {
            return
        }
        hasUserRestorePreparationContext = true
        suppressAutomaticRecommendation = false
        recommendedFirmware = nil
        applyFirmwareEntry(entry, selectionSource: .userManualSelected)
    }

    /// 固件库异步到达后，按最新目标/手动选择状态重算默认固件。
    /// 不改变推荐优先级；手动选择、活动任务和明确失效默认由既有逻辑处理。
    func retryAutomaticFirmwareSelectionIfNeeded() {
        guard !isRestoreTaskActive,
              selectedTarget != nil,
              firmwareSelectionSource != .userManualSelected else {
            return
        }
        applyAutomaticRecommendation()
    }

    func restoreAutomaticRecommendation() {
        guard !isRestoreTaskActive else { return }
        hasUserRestorePreparationContext = true
        suppressAutomaticRecommendation = false
        firmwareSelectionSource = .none
        firmwareLibraryEntryID = nil
        recommendedFirmware = nil
        applyAutomaticRecommendation()
    }

    /// R11.10: terminal card and the top-right Restore badge must disappear
    /// immediately when the user returns to preparation (non-UNKNOWN only).
    @discardableResult
    func dismissCompletedTaskForPresentation(attemptID: UUID? = nil) -> Bool {
        guard !isRestoreTaskActive else { return false }
        let attemptIDToCheck = attemptID ?? currentTask?.attemptID
            ?? lastCompletedTaskSnapshot?.attemptID
        let terminalIsCanceled = attemptIDToCheck.map { id in
            currentTask?.attemptID == id && currentTask?.outcome == .canceled
                || lastCompletedTaskSnapshot?.attemptID == id
                    && lastCompletedTaskSnapshot?.outcome == .canceled
                || lastSecondaryTaskSnapshot?.attemptID == id
                    && lastSecondaryTaskSnapshot?.outcome == .canceled
        } ?? false
        guard terminalIsCanceled || !processLease.hasUnknownTransaction()
        else { return false }
        if let attemptID {
            var cleared = false
            if lastCompletedTaskSnapshot?.attemptID == attemptID {
                lastCompletedTaskSnapshot = nil
                cleared = true
            }
            if lastSecondaryTaskSnapshot?.attemptID == attemptID {
                lastSecondaryTaskSnapshot = nil
                cleared = true
            }
            return cleared
        }
        currentTask = nil
        lastCompletedTaskSnapshot = nil
        return true
    }

    func resumeAutomaticNavigationAfterUserAction() {
        guard !isRestoreTaskActive else { return }
        hasUserRestorePreparationContext = false
    }

    func computeFirmwareSHA256() async {
        guard !isRestoreTaskActive, let firmwareURL else { return }
        isComputingHash = true
        defer { isComputingHash = false }
        firmwareSHA256 = await Task.detached(priority: .utility) {
            (try? RestoreWorkspaceModel.sha256(ofFileAt: firmwareURL)) ?? ""
        }.value
    }

    func setRawSaveRequestedThisRun(_ value: Bool) {
        guard !isRestoreTaskActive else { return }
        hasUserRestorePreparationContext = true
        rawSaveSelectionExplicit = true
        rawSaveRequestedThisRun = value
        if let target = selectedTarget {
            let key = stablePortKeyProvider(target) ?? target.portKey ?? target.id
            rawSaveSelectionExplicitPorts.insert(key)
            rawSaveRequestedByPort[key] = value
        }
    }

    func rawSaveRequested(for target: RestoreTarget?) -> Bool {
        guard let target else { return rawSaveRequestedThisRun }
        let key = stablePortKeyProvider(target) ?? target.portKey ?? target.id
        return rawSaveRequestedByPort[key]
            ?? rawPersistenceDefaultsProvider().autoSaveDefault
    }

    func isTaskActive(for target: RestoreTarget?) -> Bool {
        guard let target else { return isRestoreTaskActive }
        return currentTask?.target.id == target.id
            || secondaryTask?.target.id == target.id
    }

    func setRawSaveRequested(_ value: Bool, for target: RestoreTarget?) {
        guard let target,
              !isTaskActive(for: target) else { return }
        let key = stablePortKeyProvider(target) ?? target.portKey ?? target.id
        hasUserRestorePreparationContext = true
        rawSaveSelectionExplicitPorts.insert(key)
        rawSaveRequestedByPort[key] = value
        rawSaveRequestedThisRun = value
    }

    func refreshRawSaveSelectionFromSettingsIfNeeded() {
        guard !isRestoreTaskActive,
              !rawSaveSelectionExplicit else {
            return
        }
        rawSaveRequestedThisRun =
            rawPersistenceDefaultsProvider().autoSaveDefault
    }

    func successDurationReference(
        for target: RestoreTarget,
        metadata: IPSWMetadata? = nil
    ) -> RestoreSuccessDurationReference? {
        successDurationReference(
            for: target,
            productVersion: metadata?.productVersion,
            productBuild: metadata?.productBuild)
    }

    func successDurationReference(
        for target: RestoreTarget,
        productVersion: String?,
        productBuild: String?
    ) -> RestoreSuccessDurationReference? {
        RestoreSuccessDurationMatcher.match(
            records: historyRecords,
            target: target,
            productVersion: productVersion,
            productBuild: productBuild)
    }

    /// R11.31.2（B1）：幂等加载（同 `loadFirmwareLibrary(force:)`）。
    func loadRestoreHistory(force: Bool = false) async {
        guard force || !hasLoadedRestoreHistory else { return }
        do {
            let records = try await historyStore.records()
            historyRecords = records
            historyUsageRecords =
                (try? await historyStore.firmwareUsageRecords()) ?? []
            restoreHistoryMessage = records.isEmpty
                ? "暂无可信恢复历史。"
                : "已载入 \(records.count) 条轻量恢复历史。"
            await refreshRestoreHistoryStatistics()
            applyAutomaticRecommendation()
            hasLoadedRestoreHistory = true
        } catch {
            hasLoadedRestoreHistory = false
            historyUsageRecords = []
            restoreHistoryStatistics = .empty
            restoreHistoryMessage =
                "历史库不可用；手动 IPSW 选择仍可正常使用。"
        }
    }

    func linkedTaskIDs(
        forRLMSessionID sessionID: String
    ) async -> [UUID] {
        do {
            return try await historyStore.records()
                .filter { $0.rlmSessionID == sessionID }
                .map(\.taskID)
        } catch {
            return []
        }
    }

    private func beginRestoreAfterConfirmation() async {
        await beginRestoreAfterConfirmation(operation: .restore)
    }

    /// R11.31.20b（P1-4）：新一轮 attempt 的统一状态复位。
    ///
    /// 标准恢复与 T2 在线两个入口**必须**共用本入口：只复位进度而上轮 C1 琥珀态 /
    /// B2 待发自动重启 / 重启回执仍在，会让新一轮顶着旧轮的错误展示与副作用运行。
    private func beginNewAttemptState() {
        resetProgressTracking()
        // R11.31.20（C1/B2）：新一轮恢复开始 → 取消上一轮的完成未确认计时、
        // 自动重启待发任务与回执；旧状态绝不跨轮存活。
        resetCompletionUnconfirmedState()
        pendingAutoRebootTask?.cancel()
        pendingAutoRebootTask = nil
        rebootReceiptText = nil
    }

    private func beginRestoreAfterConfirmation(operation: RestoreOperation) async {
        // 每次启动尝试先清空上一次的提示，避免把旧错误带进本次拒绝。
        errorMessage = ""
        message = ""
        beginNewAttemptState()

        guard activeAttempt == nil,
              runTask == nil,
              !engine.isRunning else {
            errorMessage = L10n.t(
                "当前已有首任务正在运行，请先完成当前任务。")
            return
        }
        guard taskRegistry.activeCount < taskRegistry.capacity else {
            errorMessage = L10n.t("当前已有两个 Restore 任务，无法再启动第三个。")
            return
        }

        guard let target = selectedTarget,
              let cfgutilURL,
              let firmwareURL,
              let firmwareFileIdentity else {
            errorMessage = startDisabledReason
            return
        }
        guard firmwareValidity == .valid else {
            errorMessage = startDisabledReason
            return
        }
        // R11.31.20（B1）：平台冲突硬拒绝（T2+UniversalMac / ASI+iBridge），
        // 与 `canStartRestore` 的 `.compatible` 门禁双保险。
        if let platformRejection = firmwarePlatformRejection(
            for: target,
            metadata: firmwareMetadata,
            url: firmwareURL) {
            firmwarePreferenceIssue = platformRejection
            errorMessage = platformRejection
            return
        }
        guard RestoreStartCompatibilityGate.allowsStart(
            compatibility: hardwareCompatibility,
            manualConfirmationEligible: unverifiedManualConfirmationEligible) else {
            var missing: [String] = []
            if target.productType == nil { missing.append("ProductType") }
            if target.deviceClass == nil { missing.append("DeviceClass") }
            if target.boardID == nil { missing.append("BoardID") }
            if target.chipID == nil { missing.append("ChipID") }
            errorMessage = missing.isEmpty
                ? L10n.t("固件尚未通过本机 BuildIdentity 精确验证，已拒绝启动。")
                : L10n.t("目标身份缺少必需字段：")
                    + missing.joined(separator: "、")
                    + L10n.t("；已保留 IPSW，修正前禁止启动。")
            return
        }
        let payload = RestorePayload.localIPSW(
            url: firmwareURL,
            contentDigest: firmwareFileIdentity.buildManifestSHA256)
        guard let operationSnapshot = ActiveOperationCoordinator.shared.begin(
            kind: .standardRestore,
            ecidCanonicalHex: target.canonicalHex,
            cpid: UInt32(clamping: target.chipID ?? -1),
            bdid: UInt32(clamping: target.boardID ?? -1),
            payload: payload,
            portDescription: target.portDisplayName) else {
            errorMessage = L10n.t("已有恢复或诊断会话正在进行，已拒绝启动。")
            return
        }
        primaryCoordinatorSessionID = operationSnapshot.id
        defer {
            ActiveOperationCoordinator.shared.end(id: operationSnapshot.id)
            if primaryCoordinatorSessionID == operationSnapshot.id {
                primaryCoordinatorSessionID = nil
            }
        }
        // 机器级租约：首个任务取得，第二任务通过份额加入；最后一个收尾后释放。
        let attemptID = UUID()
        guard acquireLeaseShare(
            attemptID: attemptID, operation: operation) else { return }
        let userConfirmed = RestoreLifecycleClock.now()
        let rawPolicy = rawPersistenceDefaultsProvider().policy(
            saveThisRun: rawSaveRequested(for: target))
        let stablePortKey = stablePortKeyProvider(target) ?? target.portKey
        let taskDirectory = rawPolicy.saveThisRun
            ? outputRoot.appendingPathComponent(
                attemptID.uuidString,
                isDirectory: true)
            : nil

        lockedTarget = target
        let lifecycle = RestoreLifecycleTimes(
            userConfirmed: userConfirmed)
        var attempt = PendingRestoreAttempt(
            attemptID: attemptID,
            taskID: attemptID,
            target: target,
            canonicalECID: target.canonicalHex,
            stablePortKey: stablePortKey,
            portDisplayName: target.portDisplayName,
            ipswURL: firmwareURL,
            ipswIdentity: firmwareFileIdentity,
            firmwareLibraryEntryID: firmwareLibraryEntryID,
            buildManifestSHA256: buildManifestSHA256,
            rawPersistencePolicy: rawPolicy,
            userConfirmedAt: userConfirmed,
            stage: .waitingForFreshHeartbeat,
            lifecycle: lifecycle)
        // R11.31.20（B2）：attempt 创建后**立即**冻结物理端口三元组。
        // 冻结源唯一 = portBindingResolver(stablePortKey)；绝不读选中端口。
        attempt.frozenPortBinding = makeFrozenPortBinding(
            target: target,
            attemptID: attemptID,
            stablePortKey: stablePortKey)
        var initialTask = RestoreTaskSnapshot(
            id: attemptID,
            attemptID: attemptID,
            target: target,
            ipswURL: firmwareURL,
            ipswIdentity: firmwareFileIdentity,
            firmwareLibraryEntryID: firmwareLibraryEntryID,
            buildManifestSHA256: buildManifestSHA256,
            wholeFileSHA256: firmwareSHA256.isEmpty ? nil : firmwareSHA256,
            rawOutputDirectory: taskDirectory,
            metadata: firmwareMetadata,
            compatibility: hardwareCompatibility,
            rlmStatus: .notRequested,
            rlmOwnership: .notRequested,
            rlmFinalizedAt: nil,
            rlmDrainDurationSeconds: nil,
            rlmRawLogURL: nil,
            rawPersistencePolicy: rawPolicy,
            rawEvidenceStatus: rawPolicy.saveThisRun
                ? .incompleteProtected
                : .notSavedByChoice,
            lifecycle: lifecycle,
            attemptStage: .waitingForFreshHeartbeat,
            userConfirmedAt: userConfirmed.wallTime,
            phase: .userConfirmed,
            outcome: nil)
        initialTask.operation = operation
        do {
            try taskRegistry.reserve(
                attemptID: attemptID,
                canonicalECID: attempt.canonicalECID,
                portKey: attempt.stablePortKey ?? target.portKey)
        } catch {
            lockedTarget = nil
            releaseLeaseShare()
            errorMessage = L10n.t("任务注册失败，已拒绝启动。")
            return
        }
        executionSlot = RestoreExecutionSlot(
            attempt: attempt,
            task: initialTask)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runRestoreAttempt(
                attemptID: attemptID,
                operation: operation,
                target: target,
                cfgutilURL: cfgutilURL,
                firmwareURL: firmwareURL,
                expectedIPSWIdentity: firmwareFileIdentity,
                taskDirectory: taskDirectory)
        }
        runTask = task
        // R11.25：Restore 启动即暂停固件实时追踪，避免扫描/预热与刷机并发。
        syncFirmwareRealtimeTrackingForTaskState()
        await task.value
        releaseLeaseShare()
    }

    /// G2：零占用时把任一端口路由到首任务入口；一占用时走并发入口。
    /// 两个入口共享 capacity-2 registry 与 P1 份额。
    @discardableResult
    func freezeRestoreConfirmation(
        targetID: String,
        operation: RestoreOperation = .restore
    ) -> Bool {
        guard let target = availableTargets.first(where: { $0.id == targetID }) else {
            errorMessage = L10n.t("目标已不在可用列表中，无法确认。")
            return false
        }
        // R11.32A8（P0）：先让「该端口草稿」与本条在线目标对齐，再冻结令牌，
        // 根治「目标已变化，确认已撤销」永久死锁（同口闪断重连后 generation
        // 自增，旧草稿代际落后会让 frozenStartConfirmationContent 恒失败）：
        // - 同口同 ECID 且代际落后：安全同步代际（仅文件未变、有效性/兼容性
        //   仍满足时同步，安全门禁不放松）；
        // - 同口换机（ECID 不同）：丢弃旧机草稿，绝不让旧机草稿毒化新机令牌；
        // - 代际一致 / 无草稿：零文件探测、零 @Published 重发。
        synchronizeFirmwareDraftBeforeConfirmation(for: target)
        let draft = firmwareDraft(for: target)
        let identity: IPSWFileIdentity?
        let url: URL?
        let manifest: String
        if let draft {
            identity = draft.fileIdentity
            url = draft.ipswURL
            manifest = draft.fileIdentity?.buildManifestSHA256 ?? ""
        } else if targetID == selectedTargetID {
            identity = firmwareFileIdentity
            url = firmwareURL
            manifest = buildManifestSHA256
        } else {
            identity = nil; url = nil; manifest = ""
        }
        guard let url, let identity else {
            errorMessage = L10n.t("尚无已校验的 IPSW，无法确认。")
            return false
        }
        // R11.32A3：兼容性必须随令牌冻结；确认内容不得回读全局固件状态。
        let compatibility: HardwareCompatibility
        if let draft {
            compatibility = draft.compatibility
        } else if target.id == selectedTargetID {
            compatibility = hardwareCompatibility
        } else {
            compatibility = HardwareCompatibility(
                status: .unverified, message: "")
        }
        frozenRestoreConfirmation = RestoreConfirmationToken(
            tokenID: UUID(),
            targetID: target.id,
            canonicalECID: target.canonicalHex,
            portKey: stablePortKeyProvider(target) ?? target.portKey,
            connectionGeneration: target.connectionGeneration,
            ipswURL: url,
            fileIdentity: identity,
            buildManifestSHA256: manifest,
            rawSaveRequested: rawSaveRequested(for: target),
            operation: operation,
            createdAt: Date(),
            compatibility: compatibility)
        return true
    }

    func invalidateRestoreConfirmation() {
        frozenRestoreConfirmation = nil
    }

    private func validateFrozenConfirmation(
        target: RestoreTarget,
        draft: RestoreFirmwareDraft?
    ) -> String? {
        guard let token = frozenRestoreConfirmation else { return L10n.t("确认已失效，请重新确认。") }
        guard token.targetID == target.id,
              token.canonicalECID.caseInsensitiveCompare(target.canonicalHex) == .orderedSame,
              token.portKey == (stablePortKeyProvider(target) ?? target.portKey),
              token.connectionGeneration == target.connectionGeneration,
              token.rawSaveRequested == rawSaveRequested(for: target) else {
            return L10n.t("确认对象已变化，请重新确认。")
        }
        let currentIdentity = draft?.fileIdentity ?? firmwareFileIdentity
        let currentURL = draft?.ipswURL ?? firmwareURL
        guard currentURL?.standardizedFileURL == token.ipswURL.standardizedFileURL,
              currentIdentity == token.fileIdentity,
              (draft?.fileIdentity?.buildManifestSHA256 ?? buildManifestSHA256)
                == token.buildManifestSHA256 else {
            return L10n.t("IPSW 或文件身份已变化，请重新确认。")
        }
        return nil
    }

    /// R11.32A3（P1-1 Core）：生成「本次冻结目标」的确认内容。
    ///
    /// - 只读 `frozenRestoreConfirmation` 与 `firmwareDraft(for:)`，绝不读
    ///   `selectedTarget` / `firmwareURL`；
    /// - 复用冻结令牌校验（targetID / ECID / 端口 / 连接代次 / 文件身份 /
    ///   manifest / 操作）；
    /// - 目标消失、草稿缺失、文件身份变化或兼容性变为 `.incompatible` 时
    ///   返回 nil；界面必须立即关闭弹窗并调用 `invalidateRestoreConfirmation()`
    ///   撤销确认态（本方法在 view body 中调用，绝不直接修改 @Published 状态）。
    func frozenStartConfirmationContent(
        targetID: String
    ) -> RestoreStartConfirmationContent? {
        guard let token = frozenRestoreConfirmation,
              token.targetID == targetID else {
            return nil
        }
        guard let target = availableTargets.first(where: { $0.id == targetID }) else {
            // 目标消失：返回 nil。确认态由界面在内容失效时调用
            // `invalidateRestoreConfirmation()` 立即撤销（避免在 view body 内
            // 修改 @Published 造成「Publishing changes from within view updates」）。
            return nil
        }
        // 目标侧冻结字段必须仍与令牌一致（ECID / 端口 / 连接代次 / 操作）。
        guard token.canonicalECID.caseInsensitiveCompare(target.canonicalHex)
                == .orderedSame,
              token.portKey == (stablePortKeyProvider(target) ?? target.portKey),
              token.connectionGeneration == target.connectionGeneration,
              token.rawSaveRequested == rawSaveRequested(for: target) else {
            return nil
        }
        // 固件真源：优先该目标自己的固件草稿；主目标无草稿时使用令牌内
        // 冻结的 URL / 文件身份 / manifest（同为冻结值，绝不回读全局选择）。
        let draft = firmwareDraft(for: target)
        let firmwareURL: URL
        let firmwareFileName: String
        let firmwareVersionText: String
        let compatibility: HardwareCompatibility
        if let draft {
            guard draft.deviceECID.caseInsensitiveCompare(token.canonicalECID)
                    == .orderedSame,
                  draft.connectionGeneration == token.connectionGeneration,
                  draft.ipswURL.standardizedFileURL
                    == token.ipswURL.standardizedFileURL,
                  let identity = draft.fileIdentity,
                  identity == token.fileIdentity,
                  (identity.buildManifestSHA256.isEmpty
                    ? token.buildManifestSHA256
                    : identity.buildManifestSHA256) == token.buildManifestSHA256 else {
                return nil
            }
            firmwareURL = draft.ipswURL
            firmwareFileName = draft.firmwareDisplayName
            firmwareVersionText = draft.versionDisplay
            compatibility = draft.compatibility
        } else {
            // 主目标确认路径：freeze() 已把当时的固件 URL / 文件身份 / manifest /
            // 兼容性一并冻结进令牌，这里只消费令牌值（绝不回读全局强选择）。
            firmwareURL = token.ipswURL
            firmwareFileName = token.ipswURL.lastPathComponent
            firmwareVersionText = token.ipswURL.deletingPathExtension()
                .lastPathComponent
            compatibility = token.compatibility
        }
        // 兼容性在确认期间变坏时不得继续（.incompatible 永远拒绝）。
        guard compatibility.status != .incompatible else {
            return nil
        }
        let chipIDText = target.chipID.map {
            String(format: "0x%X", $0)
        } ?? "UNKNOWN"
        let boardIDText = target.boardID.map {
            String(format: "0x%X", $0)
        } ?? "UNKNOWN"
        let warning: String
        switch compatibility.status {
        case .unverified:
            warning = "目标机型未完成自动核验（ECID \(target.canonicalHex) / "
                + "CPID \(chipIDText) / BDID \(boardIDText)），"
                + "请确认所选 IPSW 与实机匹配后继续。已核对实机型号，仍要继续。"
        case .incompatible:
            warning = "固件与目标硬件明确不兼容。"
        case .compatible:
            warning = ""
        }
        let operationText = token.operation == .revive
            ? "保资料 Revive"
            : "抹盘 Restore"
        let autoRebootNotice = autoRebootPreferenceEnabled
            ? "本次完成后将自动发送重启请求"
            : nil
        let title = token.operation == .revive
            ? "开始 Revive（唤醒，保资料）？"
            : "开始 Restore（抹盘恢复）？"
        let confirmButtonTitle = token.operation == .revive
            ? "确认开始 Revive"
            : "确认开始 Restore"
        var message = "目标：" + target.displayName
            + "（" + target.portDisplayName + "）"
            + "\nECID：" + target.canonicalHex
            + "\nCPID：" + chipIDText + " · BDID：" + boardIDText
            + "\n固件：" + firmwareFileName
            + "\n操作：" + operationText
            + "\n确认后只会启动一次任务，冻结本目标端口、连接代次与固件文件身份。"
        if !warning.isEmpty {
            message += "\n\n" + warning
        }
        if let autoRebootNotice {
            message += "\n\n" + autoRebootNotice
        }
        return RestoreStartConfirmationContent(
            targetID: target.id,
            operation: token.operation,
            target: target,
            firmwareURL: firmwareURL,
            firmwareFileName: firmwareFileName,
            firmwareVersionText: firmwareVersionText,
            canonicalECID: target.canonicalHex,
            chipIDText: chipIDText,
            boardIDText: boardIDText,
            portKey: token.portKey,
            portDisplayName: target.portDisplayName,
            compatibility: compatibility,
            confirmationWarning: warning,
            title: title,
            confirmButtonTitle: confirmButtonTitle,
            message: message,
            autoRebootNotice: autoRebootNotice)
    }

    /// 绑定目标是否仍有可用的冻结确认内容（界面用于决定弹窗是否保持）。
    func hasFrozenStartConfirmation(targetID: String) -> Bool {
        frozenStartConfirmationContent(targetID: targetID) != nil
    }

    @discardableResult
    func beginReviveAfterConfirmation(targetID: String) async -> Bool {
        guard let token = frozenRestoreConfirmation,
              token.targetID == targetID,
              token.operation == .revive else {
            errorMessage = L10n.t("确认已失效或不是 Revive 保资料确认，已拒绝启动。")
            return false
        }
        return await beginUnifiedRestoreAfterConfirmation(
            targetID: targetID, expectedToken: token)
    }

    @discardableResult
    func beginRestoreOnlyAfterConfirmation(targetID: String) async -> Bool {
        guard let token = frozenRestoreConfirmation,
              token.targetID == targetID,
              token.operation == .restore else {
            errorMessage = L10n.t("确认已失效或不是抹盘恢复确认，已拒绝启动。")
            return false
        }
        return await beginUnifiedRestoreAfterConfirmation(
            targetID: targetID, expectedToken: token)
    }

    @discardableResult
    func beginUnifiedRestoreAfterConfirmation(
        targetID: String,
        expectedToken: RestoreConfirmationToken? = nil
    ) async -> Bool {
        if canPreparePrimary {
            guard let target = availableTargets.first(where: { $0.id == targetID }) else {
                errorMessage = L10n.t("目标已不在可用列表中，已拒绝启动。")
                return false
            }
            let draft = firmwareDraft(for: target)
            if let issue = validateFrozenConfirmation(target: target, draft: draft) {
                errorMessage = issue
                return false
            }
            let confirmedURL = draft?.ipswURL
                ?? (target.id == selectedTargetID ? firmwareURL : nil)
            guard let confirmedURL else {
                errorMessage = L10n.t("该设备的固件尚未准备，已拒绝启动。")
                return false
            }
            selectTarget(id: target.id)
            await loadFirmware(url: confirmedURL)
            // Never fall back to selectedTarget: after the await the original
            // device may have vanished and a same-port replacement may be
            // selected. Resolve strictly by the confirmed targetID.
            guard let freshTarget = allAvailableTargets.first(where: {
                $0.id == targetID
            }),
                  let token = frozenRestoreConfirmation,
                  expectedToken?.tokenID == nil
                    || token.tokenID == expectedToken?.tokenID,
                  freshTarget.id == token.targetID,
                  freshTarget.canonicalHex.caseInsensitiveCompare(
                    token.canonicalECID) == .orderedSame,
                  token.portKey == (stablePortKeyProvider(freshTarget)
                      ?? freshTarget.portKey),
                  token.connectionGeneration == freshTarget.connectionGeneration,
                  selectedTarget?.id == freshTarget.id,
                  selectedTarget?.connectionGeneration
                      == freshTarget.connectionGeneration,
                  firmwareFileIdentity == token.fileIdentity,
                  buildManifestSHA256 == token.buildManifestSHA256 else {
                errorMessage = L10n.t("IPSW 文件身份、目标或确认令牌在固件加载期间已变化，已安全退出并保留确认信息。")
                return false
            }
            let operation = token.operation
            frozenRestoreConfirmation = nil
            let before = lastCompletedTaskSnapshot?.id
            await beginRestoreAfterConfirmation(operation: operation)
            let changed = lastCompletedTaskSnapshot?.id != nil
                && lastCompletedTaskSnapshot?.id != before
            UIFixture.debugEvent("G4_UNIFIED_RESULT", "target=\(target.id) current=\(currentTask != nil) lastChanged=\(changed) err=\(errorMessage.prefix(60)) fail=\(lastCompletedTaskSnapshot?.failureText.prefix(80) ?? "")")
            return currentTask != nil || changed
        }
        guard let target = availableTargets.first(where: { $0.id == targetID }) else {
            errorMessage = L10n.t("目标已不在可用列表中，已拒绝启动。")
            return false
        }
        let draft = firmwareDraft(for: target)
        if let issue = validateFrozenConfirmation(target: target, draft: draft) {
            errorMessage = issue
            return false
        }
        let operation = frozenRestoreConfirmation?.operation ?? .restore
        frozenRestoreConfirmation = nil
        return await beginSecondaryRestoreAfterConfirmation(
            targetID: targetID, operation: operation)
    }

    // MARK: - 切片 2：第二任务（复用 P3-A 双任务核心，租约由本模型持有）

    var hasSecondaryRestore: Bool { secondaryTask != nil }

    var canStartSecondaryRestore: Bool {
        currentTask != nil && secondaryTask == nil && secondaryAttempt == nil
    }

    private func secondaryTargetStillValid() -> Bool {
        guard let attempt = secondaryAttempt,
              let draft = secondaryDraft,
              secondaryCoordinatorSessionID != nil else {
            UIFixture.debugEvent("B_SPAWN_CHECK", "fail=missing")
            return false
        }
        guard draft.fileUnchangedOnDisk() else {
            UIFixture.debugEvent("B_SPAWN_CHECK", "fail=draftChanged")
            return false
        }
        let heartbeat = observationHeartbeat?.latest ?? latestHeartbeat
        guard heartbeat.isFreshSuccess(
            atUptimeNs: DispatchTime.now().uptimeNanoseconds,
            maximumAgeNs: UInt64(maximumSnapshotAge * 1_000_000_000)) else {
            UIFixture.debugEvent("B_SPAWN_CHECK", "fail=stale")
            return false
        }
        let matches = allAvailableTargets.filter {
            $0.canonicalHex == attempt.canonicalECID
        }
        guard matches.count == 1, let current = matches.first else {
            UIFixture.debugEvent(
                "B_SPAWN_CHECK", "fail=matches=\(matches.count)")
            return false
        }
        let fields: [(String, Bool)] = [
            ("port", current.portKey == attempt.target.portKey),
            ("location", current.locationID == attempt.target.locationID),
            ("generation", current.connectionGeneration == attempt.target.connectionGeneration),
            ("provenance", current.identityProvenance == attempt.target.identityProvenance),
            ("product", current.productType == attempt.target.productType),
            ("class", current.deviceClass == attempt.target.deviceClass),
            ("board", current.boardID == attempt.target.boardID),
            ("chip", current.chipID == attempt.target.chipID),
            ("machine", current.machineIdentifier == attempt.target.machineIdentifier),
            ("mode", current.mode == attempt.target.mode),
        ]
        if let bad = fields.first(where: { !$0.1 }) {
            UIFixture.debugEvent("B_SPAWN_CHECK", "fail=identity:\(bad.0)")
            return false
        }
        UIFixture.debugEvent("B_SPAWN_CHECK", "ok")
        return true
    }

    @discardableResult
    private func endSecondaryCoordinatorChild() {
        guard let secondaryCoordinatorSessionID else { return }
        ActiveOperationCoordinator.shared.end(id: secondaryCoordinatorSessionID)
        self.secondaryCoordinatorSessionID = nil
        ActiveOperationCoordinator.shared.endChild()
    }

    /// R11.32A4（GPT #7）：B 机异步复核用的成对快照。
    /// 只能在主线程读取 @MainActor 状态；后台任务不得调用。
    private func secondaryAdmissionFingerprint(
        primaryTask: RestoreTaskSnapshot?,
        target: RestoreTarget?,
        draft: RestoreFirmwareDraft?,
        operation: RestoreOperation
    ) -> SecondaryIPSWAdmissionFingerprint? {
        guard let primaryTask, let target, let draft else { return nil }
        return SecondaryIPSWAdmissionFingerprint(
            primaryAttemptID: primaryTask.attemptID,
            primaryStageRaw: primaryTask.attemptStage.rawValue,
            primaryTargetECID: primaryTask.target.canonicalHex,
            primaryRLMOwnershipRaw: primaryTask.rlmOwnership.rawValue,
            primaryRLMStatusRaw: primaryTask.rlmStatus.rawValue,
            primaryRLMRawLogPath: primaryTask.rlmRawLogURL?.path,
            targetID: target.id,
            targetECID: target.canonicalHex,
            targetPortKey: target.portKey,
            targetConnectionGeneration: target.connectionGeneration,
            operationRaw: operation.rawValue,
            draftIPSWPath: draft.ipswURL.path,
            draftFileIdentity: draft.fileIdentity,
            draftManifest: draft.fileIdentity?.buildManifestSHA256 ?? "",
            draftFileUnchanged: draft.fileUnchangedOnDisk())
    }

    private func beginSecondaryRestoreAfterConfirmation(
        targetID: String,
        operation: RestoreOperation
    ) async -> Bool {
        UIFixture.debugEvent("B_MODEL_START_ENTER", "target=\(targetID)")
        errorMessage = ""
        message = ""
        guard let primaryTask = currentTask,
              activeAttempt != nil else {
            errorMessage = L10n.t("请先开始第一台 Restore。")
            UIFixture.debugEvent("B_ADMISSION_RESULT", "reject=noPrimary")
            return false
        }
        guard secondaryTask == nil, secondaryAttempt == nil else {
            errorMessage = L10n.t("当前已有两个 Restore 任务，无法再启动第三个。")
            UIFixture.debugEvent("B_ADMISSION_RESULT", "reject=capacity")
            return false
        }
        guard let target = allAvailableTargets.first(where: { $0.id == targetID }) else {
            errorMessage = L10n.t("第二台设备已不在可用目标中，请重新核验。")
            UIFixture.debugEvent("B_ADMISSION_RESULT", "reject=targetGone")
            return false
        }
        guard target.canonicalHex.caseInsensitiveCompare(
                primaryTask.target.canonicalHex) != .orderedSame else {
            errorMessage = L10n.t("第二台与第一台是同一设备，已拒绝。")
            UIFixture.debugEvent("B_ADMISSION_RESULT", "reject=sameECID")
            return false
        }
        guard let port = target.portKey, !port.isEmpty,
              port != primaryTask.target.portKey else {
            errorMessage = L10n.t("第二台与第一台占用同一物理端口，已拒绝。")
            UIFixture.debugEvent("B_ADMISSION_RESULT", "reject=samePort")
            return false
        }
        // 与 A 相同的身份门禁：ECID 必须唯一，观察必须新鲜。
        guard allAvailableTargets.filter({ $0.canonicalHex == target.canonicalHex }).count == 1 else {
            errorMessage = L10n.t("第二台设备身份不唯一，已拒绝启动。")
            UIFixture.debugEvent("B_ADMISSION_RESULT", "reject=duplicateECID")
            return false
        }
        let heartbeat = observationHeartbeat?.latest ?? latestHeartbeat
        guard heartbeat.isFreshSuccess(
            atUptimeNs: DispatchTime.now().uptimeNanoseconds,
            maximumAgeNs: UInt64(maximumSnapshotAge * 1_000_000_000)) else {
            errorMessage = L10n.t("设备观察快照不新鲜，已拒绝启动第二台。")
            UIFixture.debugEvent("B_ADMISSION_RESULT", "reject=staleHeartbeat")
            return false
        }
        // RLM 承诺在 A 完成 prepare 后才写入；准备阶段加入 B 会形成竞态。
        let rlmReadyStages: [PendingRestoreAttemptStage] = [
            .readyToLaunch, .processLaunching, .processRunning,
            .processExited, .bothStreamsEOF, .outcomeConfirmed,
        ]
        guard rlmReadyStages.contains(primaryTask.attemptStage) else {
            errorMessage = L10n.t(
                "第一台仍在确认目标与日志策略，请稍后再加入第二台。")
            UIFixture.debugEvent("B_ADMISSION_RESULT", "reject=primaryStage")
            return false
        }
        guard let draft = firmwareDraft(for: target),
              firmwareDraftStatus(for: target) == .ready,
              draft.fileUnchangedOnDisk() else {
            errorMessage = L10n.t("第二台的固件草稿未就绪或文件已变化。")
            UIFixture.debugEvent("B_ADMISSION_RESULT", "reject=draft")
            return false
        }
        // 与首任务同等：启动前重读完整文件身份与 BuildManifest。
        guard let expected = draft.fileIdentity else {
            errorMessage = L10n.t("第二台缺少已冻结的文件身份，已拒绝启动。")
            return false
        }
        guard !expected.buildManifestSHA256.isEmpty else {
            errorMessage = L10n.t("第二台缺少有效的 BuildManifest 身份，已拒绝启动。")
            return false
        }
        // R11.32A4（GPT #7）：BuildManifest 重读是真实文件 I/O（zip 中央目录 +
        // 最多 32MiB member），整体在后台执行；后台任务只做纯 I/O，绝不读
        // @MainActor 状态。回到主线程后再用**同一份 generational 快照**完整复核：
        // A 的 attempt/阶段/RLM、B 的 ECID/端口/连接代次、草稿身份、操作类型、
        // 心跳、RLM 独占与剩余槽位；任一不符 → 旧结果零发布、零登记、零启动。
        guard let beforeFingerprint = secondaryAdmissionFingerprint(
            primaryTask: primaryTask,
            target: target,
            draft: draft,
            operation: operation) else {
            errorMessage = L10n.t("第二台的固件草稿或目标在复核前已失效，已拒绝启动。")
            UIFixture.debugEvent("B_ADMISSION_RESULT", "reject=asyncSnapshotUnavailable")
            return false
        }
        let rereadResult = await SecondaryIPSWAdmission.readOffMain(
            reader: metadataReader,
            url: draft.ipswURL)
        let refreshedTarget = allAvailableTargets.first(where: { $0.id == targetID })
        let refreshedDraft = refreshedTarget.flatMap { firmwareDraft(for: $0) }
        guard let afterFingerprint = secondaryAdmissionFingerprint(
            primaryTask: currentTask,
            target: refreshedTarget,
            draft: refreshedDraft,
            operation: operation) else {
            errorMessage = L10n.t(
                "异步校验期间第二台目标或固件草稿已变化，已拒绝启动第二台。")
            UIFixture.debugEvent("B_ADMISSION_RESULT", "reject=asyncWindowLost")
            return false
        }
        if let rejection = SecondaryIPSWAdmission.rejectionReason(
            before: beforeFingerprint,
            after: afterFingerprint,
            reread: rereadResult) {
            errorMessage = rejection
            UIFixture.debugEvent("B_ADMISSION_RESULT", "reject=asyncRevalidation")
            return false
        }
        // 心跳必须在异步窗口之后重新判定：窗口内快照可能刚好过期。
        let postWindowHeartbeat = observationHeartbeat?.latest ?? latestHeartbeat
        guard postWindowHeartbeat.isFreshSuccess(
            atUptimeNs: DispatchTime.now().uptimeNanoseconds,
            maximumAgeNs: UInt64(maximumSnapshotAge * 1_000_000_000)) else {
            errorMessage = L10n.t("异步校验期间设备观察快照已过期，已拒绝启动第二台。")
            UIFixture.debugEvent("B_ADMISSION_RESULT", "reject=staleHeartbeatAfterAsync")
            return false
        }
        // 剩余槽位（容量）在异步窗口之后再次确认：绝不登记第三个任务。
        guard secondaryTask == nil, secondaryAttempt == nil else {
            errorMessage = L10n.t("异步校验期间第二台槽位已被占用，已拒绝本次启动。")
            UIFixture.debugEvent("B_ADMISSION_RESULT", "reject=capacityAfterAsync")
            return false
        }
        let primary = primaryTask
        if primary.rlmOwnership != .notRequested
            || primary.rlmStatus == .recordingReused
            || primary.rlmStatus == .startedOwnedSession
            || primary.rlmRawLogURL != nil {
            errorMessage = L10n.t(
                "第一台正在使用独立 RLM 日志，无法安全加入第二台；第二台草稿已保留。")
            UIFixture.debugEvent("B_ADMISSION_RESULT", "reject=rlm")
            return false
        }
        guard let cfgutilURL else {
            errorMessage = L10n.t("未找到可执行的 cfgutil。")
            UIFixture.debugEvent("B_ADMISSION_RESULT", "reject=cfgutil")
            return false
        }
        let secondaryTargetCPID = UInt32(clamping: target.chipID ?? 0)
        let secondaryTargetBDID = UInt32(clamping: target.boardID ?? 0)
        if processLease.hasUnknownTransaction(
            excluding: [primaryTask.attemptID]) {
            errorMessage = L10n.t("存在未决 UNKNOWN 事务，已拒绝第二台启动。")
            return false
        }
        guard secondaryCoordinatorSessionID == nil,
              let operationSession = ActiveOperationCoordinator.shared.begin(
                kind: .standardRestore,
                ecidCanonicalHex: target.canonicalHex,
                cpid: secondaryTargetCPID,
                bdid: secondaryTargetBDID,
                payload: .localIPSW(
                    url: draft.ipswURL,
                    contentDigest: draft.fileIdentity?.buildManifestSHA256 ?? ""),
                portDescription: target.portDisplayName) else {
            errorMessage = L10n.t("第二台恢复会话无法独立登记，已拒绝启动。")
            return false
        }
        secondaryCoordinatorSessionID = operationSession.id
        let attemptID = UUID()
        guard acquireLeaseShare(attemptID: attemptID, operation: operation) else {
            endSecondaryCoordinatorChild()
            return false
        }
        let confirmed = RestoreLifecycleClock.now()
        let rawPolicy = rawPersistenceDefaultsProvider().policy(
            saveThisRun: rawSaveRequested(for: target))
        let directory = rawPolicy.saveThisRun
            ? outputRoot.appendingPathComponent(attemptID.uuidString, isDirectory: true)
            : nil
        let attempt = PendingRestoreAttempt(
            attemptID: attemptID,
            taskID: attemptID,
            target: target,
            canonicalECID: target.canonicalHex,
            stablePortKey: stablePortKeyProvider(target),
            portDisplayName: target.portDisplayName,
            ipswURL: draft.ipswURL,
            ipswIdentity: draft.fileIdentity,
            firmwareLibraryEntryID: draft.libraryEntryID,
            buildManifestSHA256: draft.fileIdentity?.buildManifestSHA256 ?? "",
            rawPersistencePolicy: rawPolicy,
            userConfirmedAt: confirmed,
            stage: .waitingForFreshHeartbeat,
            lifecycle: RestoreLifecycleTimes(userConfirmed: confirmed))
        var task = RestoreTaskSnapshot(
            id: attemptID,
            attemptID: attemptID,
            target: target,
            ipswURL: draft.ipswURL,
            ipswIdentity: draft.fileIdentity,
            firmwareLibraryEntryID: draft.libraryEntryID,
            buildManifestSHA256: draft.fileIdentity?.buildManifestSHA256 ?? "",
            wholeFileSHA256: nil,
            rawOutputDirectory: directory,
            metadata: nil,
            compatibility: draft.compatibility,
            rlmStatus: .notRequested,
            rlmOwnership: .notRequested,
            rlmFinalizedAt: nil,
            rlmDrainDurationSeconds: nil,
            rlmRawLogURL: nil,
            rawPersistencePolicy: rawPolicy,
            rawEvidenceStatus: rawPolicy.saveThisRun
                ? .incompleteProtected
                : .notSavedByChoice,
            lifecycle: RestoreLifecycleTimes(userConfirmed: confirmed),
            attemptStage: .waitingForFreshHeartbeat,
            userConfirmedAt: confirmed.wallTime,
            phase: .userConfirmed,
            outcome: nil)
        task.operation = operation
        secondaryAttempt = attempt
        secondaryAttemptID = attemptID
        secondaryCancelLatched = false
        secondaryDraft = draft
        syncFirmwareRealtimeTrackingForTaskState()
        // R11.24：与首任务共用同一决策入口；T2 / 强制官方由决策内的
        // 资格与开关返回正常官方通道，不标注为失败。
        let secondaryPrewarmDecision = await PrewarmEngineRouting.resolveRouting(
            ipswURL: draft.ipswURL,
            cpid: secondaryTargetCPID,
            operation: operation,
            isDeep: false,
            expectedBuildManifestSHA256: draft.fileIdentity?.buildManifestSHA256 ?? "",
            productVersion: rereadResult?.metadata?.productVersion)
        let secondaryPrewarmBundle = secondaryPrewarmDecision.bundleURL
        let secondaryFallbackFactory = secondaryEngineFactory
        let secondaryPrewarmEngine = secondaryPrewarmBundle.flatMap {
            PrewarmEngineRouting.makeEngine(
                bundleURL: $0,
                outputDirectory: directory,
                targetCPID: secondaryTargetCPID,
                targetBDID: secondaryTargetBDID,
                expectedBuildManifestSHA256: draft.fileIdentity?.buildManifestSHA256 ?? "",
                originalIPSWPath: draft.ipswURL,
                targetIdentityKey: target.canonicalHex,
                fallbackEngine: secondaryFallbackFactory(),
                onFallbackToOfficial: { [weak self] (reason: String) in
                    Task { @MainActor in
                        guard let self, self.secondaryAttemptID == attemptID else { return }
                        self.secondaryTask?.backendLabel = "官方 cfgutil"
                        self.secondaryTask?.prewarmFallbackReason =
                            Self.enginePreDeviceFallbackReason(
                                snapshotFailure: reason)
                        self.message = L10n.t("第二台预热前置失败，已回退官方 cfgutil。")
                    }
                })
        }
        secondaryPrewarmEngineRef = secondaryPrewarmEngine
        task.backendLabel = secondaryPrewarmEngine == nil
            ? "官方 cfgutil"
            : (operation == .revive ? "预热 Revive" : "预热加速")
        task.applyPrewarmRouting(secondaryPrewarmDecision)
        secondaryTask = task
        let effectiveFactory: @MainActor () -> any RestoreEngineRunning = {
            secondaryPrewarmEngine ?? self.secondaryEngineFactory()
        }
        let core = RestoreDualRestoreCore(
            registry: taskRegistry,
            releaseRegistryOnComplete: false,
            lease: processLease,
            engineFactory: effectiveFactory)
        // 启动前再次确认：目标仍在、仍是同一连接代际、IPSW 未被替换。
        core.launchGuard = { [weak self] _ in
            self?.secondaryTargetStillValid() ?? false
        }
        secondaryCore = core
        let execution = RestoreTaskExecutionRequest(
            attemptID: attemptID,
            taskID: attemptID,
            canonicalECID: target.canonicalHex,
            portKey: port,
            ipswURL: draft.ipswURL,
            request: CfgutilRestoreRequest(
                taskID: attemptID,
                executableURL: cfgutilURL,
                ipswURL: draft.ipswURL,
                targetECID: target.ecid,
                canonicalECID: target.canonicalHex,
                targetCPID: secondaryTargetCPID,
                operation: operation,
                outputDirectory: directory))
        if secondaryCancelLatched {
            secondaryAttempt = nil
            secondaryTask = nil
            secondaryAttemptID = nil
            secondaryCore = nil
            secondaryDraft = nil
            endSecondaryCoordinatorChild()
            releaseLeaseShare()
            errorMessage = L10n.t("第二台任务在启动前已取消，未创建子进程。")
            return false
        }
        do {
            // R11.32A5（Track 1）：子进程真正启动前绑定唯一 USB 通道协调器。
            beginUSBChannelTracking(
                attemptID: attemptID, canonicalECID: target.canonicalHex)
            try core.start(
                execution,
                leaseOwnership: .ownedExternally,
                onUpdate: { [weak self] id, snapshot in
                    self?.applySecondarySnapshot(id, snapshot)
                },
                onFinish: { [weak self] record in
                    self?.finishSecondary(record)
                })
        } catch {
            stopUSBChannelTracking(attemptID: attemptID)
            secondaryAttempt = nil
            secondaryTask = nil
            secondaryAttemptID = nil
            secondaryCore = nil
            secondaryDraft = nil
            endSecondaryCoordinatorChild()
            releaseLeaseShare()
            errorMessage = L10n.t(
                "第二台 Restore 无法启动：占用或租约冲突，已拒绝。")
            return false
        }
        UIFixture.debugEvent("B_ADMISSION_RESULT", "ok")
        UIFixture.debugEvent("B_SLOT_RESULT", "created")
        UIFixture.debugEvent(
            "B_SLOT_RESULT",
            "attempt=\(attemptID.uuidString.prefix(8)) created=true")
        message = L10n.t("第二台 Restore 已开始。")
        return true
    }

    // MARK: - R9A T2 bridgeOS online

    var selectedTargetIsT2: Bool {
        selectedTarget?.chipID == 0x8012
    }

    var t2OnlineDisabledReason: String {
        if restoreMode == .deepDiagnosis {
            return L10n.t("T2 不支持深度诊断；请切回标准恢复。")
        }
        if isRestoreTaskActive || ActiveOperationCoordinator.shared.isBusy {
            return L10n.t("已有恢复或诊断会话正在进行。")
        }
        guard let target = selectedTarget else {
            return L10n.t("请选择一个 DFU 或 Recovery 目标。")
        }
        guard target.chipID == 0x8012 else {
            return L10n.t("联网 BridgeOS 仅适用于 T2（CPID 0x8012）。")
        }
        guard target.mode == .dfu || target.mode == .recovery else {
            return L10n.t("目标必须处于 DFU 或 Recovery。")
        }
        guard cfgutilURL != nil else {
            return L10n.t("未找到 Apple Configurator cfgutil。")
        }
        guard ECIDIdentity(hex: target.canonicalHex) != nil else {
            return L10n.t("ECID 为空或格式无效。")
        }
        return ""
    }

    var canStartT2Online: Bool {
        !processLease.hasUnknownTransaction()
            && t2OnlineDisabledReason.isEmpty
    }

    private func applyForcedAbortUnknownLatch() {
        unknownRestoreTransactionLocked = true
        unknownRestoreActiveProcesses =
            RestoreProcessLease.runningRestoreProcessNames() ?? []
        message = L10n.t(
            "已强制中止深度诊断：设备终态未知，已锁存 UNKNOWN 事务门禁。")
    }

    /// Explicit operator acknowledgement after manually verifying device state.
    ///
    /// R11.31.20b（P1-1）：守卫与横幅禁用原因共用同一
    /// `unknownRestoreAckDisabledReason`，界面禁用态与实际拒绝原因绝不漂移；
    /// 成功后按权威同步读立即熄灭横幅（不等待下一次通知/心跳）。
    @discardableResult
    func acknowledgeUnknownRestoreTransaction() -> Bool {
        let disabledReason = unknownRestoreAckDisabledReason
        guard disabledReason.isEmpty else {
            message = disabledReason
            return false
        }
        var activeIDs = activeLeaseAttemptIDs
        if let id = activeAttempt?.attemptID { activeIDs.insert(id) }
        if let id = secondaryAttemptID { activeIDs.insert(id) }
        let ok = processLease.acknowledgeUnknownTransaction(
            activeAttemptIDs: activeIDs)
        // P2-3：无论解除成功与否，都以权威同步读刷新一次锁存。
        resyncUnknownTransactionLatch()
        if ok {
            unknownRestoreTransactionLocked = false
            unknownRestoreActiveProcesses = []
            message = L10n.t("已手动解除上次刷机 UNKNOWN 门禁。")
        }
        return ok
    }

    /// R11.31.20（P2-3）：重新同步 UNKNOWN 事务锁存（唯一读取点）。
    ///
    /// 保留 `canStartRestore` 的权威同步读作为门禁本体；本方法只负责把同一事实
    /// 投影到 `@Published` 展示态。通知、激活、心跳兜底与界面 `.onAppear` 共用。
    ///
    /// R11.31.20b（P1-1）：读取时排除本会话自己的在制尝试（租约份额 + 当前
    /// attempt + 次任务 attempt），本会话正在刷机绝不点亮锁定横幅。
    func resyncUnknownTransactionLatch() {
        var activeIDs = activeLeaseAttemptIDs
        if let id = activeAttempt?.attemptID { activeIDs.insert(id) }
        if let id = secondaryAttemptID { activeIDs.insert(id) }
        let snapshot = processLease.restoreTransactionStateSnapshot(
            excluding: activeIDs)
        if unknownRestoreTransactionLocked != snapshot.hasUnknown {
            unknownRestoreTransactionLocked = snapshot.hasUnknown
        }
        if unknownRestoreActiveProcesses != snapshot.activeProcesses {
            unknownRestoreActiveProcesses = snapshot.activeProcesses
        }
    }

    @discardableResult
    func freezeT2OnlineConfirmation(
        targetID: String,
        operation: RestoreOperation
    ) -> Bool {
        guard canStartT2Online,
              let target = availableTargets.first(where: { $0.id == targetID }),
              target.chipID == 0x8012,
              let cpid = MacDeviceCatalog.normalize(target.chipID),
              let bdid = MacDeviceCatalog.normalize(target.boardID),
              ECIDIdentity(hex: target.canonicalHex) != nil else {
            errorMessage = t2OnlineDisabledReason.isEmpty
                ? L10n.t("无法冻结 T2 联网目标。") : t2OnlineDisabledReason
            return false
        }
        t2OnlineConfirmation = T2OnlineConfirmation(
            targetID: target.id,
            canonicalECID: target.canonicalHex,
            cpid: cpid,
            bdid: bdid,
            operation: operation,
            portKey: target.portKey,
            connectionGeneration: target.connectionGeneration)
        return true
    }

    func clearT2OnlineConfirmation() {
        t2OnlineConfirmation = nil
    }

    @discardableResult
    func beginT2OnlineAfterConfirmation() async -> Bool {
        // R11.31.20b（P1-4）：T2 在线入口与标准恢复共用同一轮初复位，
        // 上一轮 C1 琥珀态 / B2 待发自动重启 / 重启回执绝不跨轮残留。
        beginNewAttemptState()
        guard let confirmation = t2OnlineConfirmation,
              restoreMode == .standard,
              canStartT2Online,
              let target = availableTargets.first(where: {
                  $0.id == confirmation.targetID
              }),
              target.canonicalHex == confirmation.canonicalECID,
              target.connectionGeneration == confirmation.connectionGeneration,
              target.chipID == 0x8012,
              let cfgutilURL else {
            errorMessage = t2OnlineDisabledReason.isEmpty
                ? L10n.t("确认目标已变化，已拒绝启动。") : t2OnlineDisabledReason
            clearT2OnlineConfirmation()
            return false
        }
        t2OnlineConfirmation = nil
        let payload = RestorePayload.bridgeOSOnline
        guard let operationSnapshot = ActiveOperationCoordinator.shared.begin(
            kind: confirmation.operation == .revive
                ? .t2OnlineRevive : .t2OnlineRestore,
            ecidCanonicalHex: target.canonicalHex,
            cpid: confirmation.cpid,
            bdid: confirmation.bdid,
            payload: payload,
            portDescription: target.portDisplayName) else {
            errorMessage = L10n.t("已有恢复或诊断会话正在进行，已拒绝启动。")
            return false
        }
        let attemptID = UUID()
        guard acquireLeaseShare(
            attemptID: attemptID, operation: confirmation.operation) else {
            ActiveOperationCoordinator.shared.end(id: operationSnapshot.id)
            return false
        }
        let rawPolicy = RestoreRawPersistenceDefaults.standard.policy(
            saveThisRun: false)
        let now = RestoreLifecycleClock.now()
        let dummyURL = URL(fileURLWithPath: "bridgeos-online")
        let stablePortKey = stablePortKeyProvider(target) ?? target.portKey
        var attempt = PendingRestoreAttempt(
            attemptID: attemptID,
            taskID: attemptID,
            target: target,
            canonicalECID: target.canonicalHex,
            stablePortKey: stablePortKey,
            portDisplayName: target.portDisplayName,
            ipswURL: dummyURL,
            payload: payload,
            ipswIdentity: nil,
            firmwareLibraryEntryID: nil,
            buildManifestSHA256: "",
            rawPersistencePolicy: rawPolicy,
            userConfirmedAt: now,
            stage: .waitingForFreshHeartbeat,
            lifecycle: RestoreLifecycleTimes(userConfirmed: now))
        // R11.31.20（B2/P1-2）：T2 在线路径同样在 attempt 创建后冻结物理端口三元组，
        // 走同一 scheduleAutoRebootAfterSuccess 与同一 8 项全合取（双路径接线）。
        attempt.frozenPortBinding = makeFrozenPortBinding(
            target: target,
            attemptID: attemptID,
            stablePortKey: stablePortKey)
        var task = RestoreTaskSnapshot(
            id: attemptID,
            attemptID: attemptID,
            target: target,
            ipswURL: dummyURL,
            payload: payload,
            ipswIdentity: nil,
            firmwareLibraryEntryID: nil,
            buildManifestSHA256: "",
            wholeFileSHA256: nil,
            rawOutputDirectory: nil,
            metadata: nil,
            compatibility: HardwareCompatibility(
                status: .unverified,
                message: "联网 BridgeOS（无本地 IPSW）。"),
            rlmStatus: .notRequested,
            rlmOwnership: .notRequested,
            rlmFinalizedAt: nil,
            rlmDrainDurationSeconds: nil,
            rlmRawLogURL: nil,
            rawPersistencePolicy: rawPolicy,
            rawEvidenceStatus: .notSavedByChoice,
            lifecycle: RestoreLifecycleTimes(userConfirmed: now),
            attemptStage: .waitingForFreshHeartbeat,
            userConfirmedAt: now.wallTime,
            phase: .userConfirmed,
            outcome: nil)
        task.operation = confirmation.operation
        do {
            try taskRegistry.reserve(
                attemptID: attemptID,
                canonicalECID: target.canonicalHex,
                portKey: attempt.stablePortKey ?? target.portKey)
        } catch {
            releaseLeaseShare()
            ActiveOperationCoordinator.shared.end(id: operationSnapshot.id)
            errorMessage = L10n.t("T2 任务注册失败，已拒绝启动。")
            return false
        }
        executionSlot = RestoreExecutionSlot(attempt: attempt, task: task)
        let run = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runT2OnlineAttempt(
                attemptID: attemptID,
                target: target,
                cfgutilURL: cfgutilURL,
                operation: confirmation.operation,
                payload: payload,
                coordinatorID: operationSnapshot.id)
        }
        runTask = run
        await run.value
        releaseLeaseShare()
        ActiveOperationCoordinator.shared.end(id: operationSnapshot.id)
        return true
    }

    private func runT2OnlineAttempt(
        attemptID: UUID,
        target: RestoreTarget,
        cfgutilURL: URL,
        operation: RestoreOperation,
        payload: RestorePayload,
        coordinatorID: UUID
    ) async {
        // R11.32A5（Track 1）：T2 在线路径同样只读跟踪 USB 协商速率。
        beginUSBChannelTracking(
            attemptID: attemptID, canonicalECID: target.canonicalHex)
        defer { stopUSBChannelTracking(attemptID: attemptID) }
        switch await waitForFreshHeartbeat(attemptID: attemptID, target: target) {
        case .canceled:
            await completeAttempt(attemptID: attemptID, outcome: .canceled,
                                  runResult: nil, failureText: "",
                                  classification: .cancellationBeforeLaunch)
            return
        case .failed(let reason):
            await completeAttempt(attemptID: attemptID, outcome: .failure,
                                  runResult: nil, failureText: reason,
                                  classification: .preflight)
            return
        case .ready:
            break
        }
        guard target.chipID == 0x8012,
              let current = allAvailableTargets.first(where: {
                  $0.canonicalHex == target.canonicalHex
              }),
              current.chipID == target.chipID,
              current.boardID == target.boardID,
              current.connectionGeneration == target.connectionGeneration,
              let snapshot = ActiveOperationCoordinator.shared.snapshot,
              snapshot.id == coordinatorID,
              ActiveOperationCoordinator.shared.matchesForLaunch(
                  snapshot,
                  ecidCanonicalHex: target.canonicalHex,
                  cpid: snapshot.cpid,
                  bdid: snapshot.bdid,
                  payload: payload,
                  portDescription: target.portDisplayName) else {
            await completeAttempt(
                attemptID: attemptID, outcome: .failure, runResult: nil,
                failureText: "确认后目标或操作快照已变化，cfgutil 未启动。",
                classification: .preflight)
            return
        }
        updateAttemptStage(attemptID: attemptID, stage: .readyToLaunch)
        let request = CfgutilRestoreRequest(
            taskID: attemptID,
            executableURL: cfgutilURL,
            targetECID: target.ecid,
            canonicalECID: target.canonicalHex,
            targetCPID: UInt32(clamping: target.chipID ?? -1),
            operation: operation,
            outputDirectory: nil)
        guard request.validationError == nil else {
            await completeAttempt(
                attemptID: attemptID, outcome: .failure, runResult: nil,
                failureText: request.validationError ?? "T2 参数无效。",
                classification: .preflight)
            return
        }
        guard processLease.writeInProgress(
            operation: operation == .revive ? .revive : .restore,
            portKey: target.portKey,
            ecidIdentity: target.canonicalHex,
            attemptID: attemptID) else {
            await completeAttempt(
                attemptID: attemptID, outcome: .failure, runResult: nil,
                failureText: "无法写入 T2 在制事务，已阻止启动。",
                classification: .preflight)
            return
        }
        var markerOutcome: RestoreOutcome?
        defer {
            if RestoreTransactionTerminalPolicy.shouldClear(markerOutcome) {
                _ = processLease.clearInProgress(attemptID: attemptID)
            }
        }
        updateAttemptStage(attemptID: attemptID, stage: .processLaunching)
        let result = await engine.run(
            request: request,
            launchPermitted: { [weak self] in
                self?.isLaunchPermitted(attemptID) == true
            }
        ) { [weak self] snapshot in
            self?.applyEngineSnapshot(snapshot, attemptID: attemptID)
        }
        guard isCurrentAttempt(attemptID) else { return }
        markerOutcome = result.outcome
        updateAttemptLifecycleFromRunResult(attemptID: attemptID, runResult: result)
        publishTerminalOutcomeBeforeEvidenceFinalization(
            attemptID: attemptID, runResult: result)
        await completeAttempt(
            attemptID: attemptID,
            outcome: result.outcome,
            runResult: result,
            failureText: result.snapshot.failureText,
            classification: classification(for: result))
    }

    func cancelRestore(attemptID: UUID) {
        if attemptID == activeAttempt?.attemptID {
            cancelRestore()
            return
        }
        guard attemptID == secondaryAttemptID else {
            message = L10n.t("取消对象已变化，取消未执行。")
            return
        }
        guard let secondaryCore else {
            secondaryCancelLatched = true
            if var attempt = secondaryAttempt {
                attempt.cancelRequestedAt = attempt.cancelRequestedAt
                    ?? RestoreLifecycleClock.now()
                attempt.launchPermitted = false
                secondaryAttempt = attempt
            }
            secondaryTask?.cancellationRequested = true
            message = L10n.t("已锁存次任务取消，启动前将不会创建子进程。")
            return
        }
        secondaryCore.cancel(attemptID)
        secondaryTask?.cancellationRequested = true
        message = L10n.t("正在取消次任务：已发送中断信号，等待进程退出…")
        scheduleSecondaryCancellationGrace(attemptID: attemptID)
    }

    func forceKillSecondaryRestore(attemptID: UUID) {
        guard attemptID == secondaryAttemptID,
              secondaryTask?.cancellationRequested == true else {
            message = L10n.t("强杀对象已变化或尚未请求取消，强杀未执行。")
            return
        }
        secondaryCore?.forceKill(attemptID)
        secondaryTask?.forcedKill = true
        message = L10n.t("已对次任务发送强制结束信号。")
    }

    private func applySecondarySnapshot(
        _ attemptID: UUID,
        _ snapshot: RestoreOutputSnapshot
    ) {
        guard secondaryAttemptID == attemptID, var task = secondaryTask else { return }
        task.stepText = snapshot.stepText
        task.stepCompleted = snapshot.stepCompleted
        task.stageFraction = snapshot.stageFraction
        if let overall = snapshot.overallFraction {
            task.overallFraction = min(1, max(0, overall))
        }
        task.failureText = snapshot.failureText
        task.lastOutputAt = snapshot.lastOutputAt
        task.cfgutilOutputTail = Array(snapshot.outputTail.suffix(48))
        task.cfgutilOutputSequence = snapshot.outputSequence
        if let launched = snapshot.processLaunched,
           task.lifecycle.processLaunched == nil {
            task.phase = .processStarted
            task.processStartedAt = launched.wallTime
            task.lifecycle.processLaunched = launched
            task.attemptStage = .processRunning
        }
        if snapshot.restoreActivityObserved {
            task.phase = .restoreActivityObserved
            if task.lifecycle.firstRestoreActivity == nil {
                task.lifecycle.firstRestoreActivity = RestoreLifecycleClock.now()
            }
        }
        // R11.31.7（P1-3）：次任务使用按 attempt 隔离的独立进度引擎，
        // 并把该 attempt 的进度写入分表；绝不改写主任务的全局兼容快照。
        let attemptProgress = secondaryProgressTracker.ingest(
            snapshot,
            attemptID: attemptID)
        progressSnapshotsByAttempt[attemptID] = attemptProgress
        secondaryTask = task
    }

    private func finishSecondary(_ record: RestoreTaskTerminalRecord) {
        UIFixture.debugEvent(
            "B_MODEL_FINISH_SECONDARY",
            "attempt=\(record.attemptID.uuidString.prefix(8)) status=\(record.status.rawValue)")
        // R11.32A5（Track 1）：次任务终态即解绑 USB 跟踪（冻结值仍可读）。
        stopUSBChannelTracking(attemptID: record.attemptID)
        UIFixture.debugEvent(
            "B_FINISH",
            "status=\(record.status.rawValue) attempt=\(record.attemptID.uuidString.prefix(8))")
        guard let attemptID = secondaryAttemptID,
              record.attemptID == attemptID,
              let attempt = secondaryAttempt,
              var task = secondaryTask else { return }
        let outcome: RestoreOutcome
        switch record.status {
        case .succeeded: outcome = .success
        case .failed: outcome = .failure
        case .canceled: outcome = .canceled
        case .unknown: outcome = .unknown
        }
        task.outcome = outcome
        if outcome == .success {
            task.overallFraction = 1.0
            RestoreLiveChineseTimeline.shared.recordSuccess(attemptID: record.attemptID)
        }
        task.phase = .terminal
        task.finishedAt = Date()
        task.exitCode = record.exitCode
        task.stdoutURL = record.stdoutURL
        task.stderrURL = record.stderrURL
        if let lifecycle = record.lifecycle {
            task.lifecycle = lifecycle
        }
        task.terminationReason = record.terminationReason
        task.sentSignals = record.sentSignals
        task.cancellationRequested = record.status == .canceled
        task.attemptStage = .completed
        task.rawEvidenceStatus = record.rawEvidenceStatus
        // R11.32A3（P1-3）：次任务同样记录结构化确认来源；
        // 只有守卫推定完成 / helper 明确终态才写入，其余保持「来源未记录」。
        switch secondaryPrewarmEngineRef?.lastConfirmationSource {
        case .some(.rsdGuardInferred):
            task.confirmationSource = .rsdGuardInferred
        case .some(.helperConfirmed):
            task.confirmationSource = .helperConfirmed
        default:
            break
        }
        secondaryPrewarmEngineRef = nil
        if record.lifecycle?.processLaunched == nil,
           outcome == .canceled || outcome == .failure {
            _ = processLease.clearInProgress(attemptID: record.attemptID)
        } else if RestoreTransactionTerminalPolicy.shouldClear(outcome) {
            _ = processLease.clearInProgress(attemptID: record.attemptID)
        }
        let finishedTask = task
        // 终态先投影；历史写完前保留 secondaryTask，阻止新的 B 抢占。
        secondaryTask = finishedTask
        // R11.31.7（P1-3）：释放该 attempt 的独立进度引擎；分表中的终态快照保留，
        // 供消费点按 attempt 读取（终态展示以 task.outcome 为准，不依赖进度数字）。
        secondaryProgressTracker.remove(attemptID: record.attemptID)
        secondaryAttempt = nil
        secondaryAttemptID = nil
        secondaryCore = nil
        secondaryDraft = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.rawArchiveObservationHook?()
            var archivedTask = finishedTask
            await self.archiveSecondaryRawIfNeeded(task: &archivedTask)
            await self.persistSecondaryHistory(
                task: archivedTask,
                attempt: attempt)
            self.lastSecondaryTaskSnapshot = archivedTask
            // R11.32A3（P1-3）：守卫推定完成不得进入成功基准包。
            if archivedTask.confirmationSource != .rsdGuardInferred {
                GoldenBaselineStore.shared.handleTerminalTask(archivedTask)
            }
            self.secondaryTask = nil
            self.taskRegistry.release(attemptID)
            self.endSecondaryCoordinatorChild()
            self.releaseLeaseShare()
            // R11.25：次任务收尾后才可能真正“任务结束”，这里补扫并恢复追踪。
            self.syncFirmwareRealtimeTrackingForTaskState()
        }
    }

    private func archiveSecondaryRawIfNeeded(
        task: inout RestoreTaskSnapshot
    ) async {
        guard task.rawPersistencePolicy.saveThisRun,
              let stagingDirectory = task.rawOutputDirectory else {
            UIFixture.debugEvent("B_RAW_ARCHIVE", "skip=noPolicyOrDir")
            return
        }
        UIFixture.debugEvent(
            "B_RAW_ARCHIVE", "start attempt=\(task.attemptID.uuidString.prefix(8))")
        let candidate = RestoreArchiveCandidate(
            taskID: task.id,
            attemptID: task.attemptID,
            targetDisplayName: task.target.displayName,
            modelFamilyKey: ModelFamilyKey.resolve(
                identity: task.target.firmwareIdentity),
            modelYear: nil,
            productVersion: task.metadata?.productVersion,
            productBuild: task.metadata?.productBuild,
            outcome: task.outcome ?? .unknown,
            liveConfirmed: task.outcome == .success,
            tailComplete: task.tailComplete,
            rawWriteComplete: task.rawEvidenceStatus == .complete,
            summaryComplete: task.rawEvidenceStatus == .complete,
            manuallyLocked: false,
            linkedTaskIDs: [task.attemptID],
            linkedRLMSessionID: nil,
            generatedAt: Date())
        do {
            let configuredDestination =
                task.rawPersistencePolicy.destinationDirectory
            let destinationRoot = configuredDestination.isEmpty
                ? outputRoot.deletingLastPathComponent()
                    .appendingPathComponent("RestoreRawArchives", isDirectory: true)
                : URL(fileURLWithPath: configuredDestination, isDirectory: true)
            guard !UIFixture.isActive
                    || UIFixture.isPathIsolated(destinationRoot) else {
                task.rawArchiveMessage =
                    "G4 隔离失败：Raw 归档目标不在夹具根目录，已拒绝写入。"
                return
            }
            let publication = try await rawArchivePublisher.publish(
                stagingDirectory: stagingDirectory,
                destinationRoot: destinationRoot,
                candidate: candidate)
            task.rawArchive = publication.record
            task.rawOutputDirectory = publication.finalDirectory
            task.rawArchive = publication.record
            task.rawOutputDirectory = publication.finalDirectory
            task.rawArchiveMessage = publication.directorySyncLevel.isDurable
                ? "第二台原始日志已校验并安全发布。"
                : "第二台原始日志已发布；目标卷不支持完整目录同步。"
            UIFixture.debugEvent(
                "B_RAW_ARCHIVE", "ok archive=\(publication.record.archiveID)")
        } catch {
            task.rawArchiveMessage =
                "第二台原始日志归档失败；Restore 执行结果不受影响。"
            UIFixture.debugEvent(
                "B_RAW_ARCHIVE", "fail=\(error.localizedDescription.prefix(120))")
        }
    }

    func rawArchiveRecord(for attemptID: UUID) -> RestoreArchiveRecord? {
        let candidates = [
            lastCompletedTaskSnapshot,
            lastSecondaryTaskSnapshot,
            currentTask,
            secondaryTask,
        ].compactMap { $0 }
        return candidates.first {
            $0.attemptID == attemptID && $0.rawArchive != nil
        }?.rawArchive
    }

    /// R11.32A3（P1-6 Core）：同步导出入口（既有测试/调用方保留，不在 UI 主线程使用）。
    func exportRawArchive(
        attemptID: UUID,
        to destination: URL
    ) throws -> RestoreRawExportResult {
        guard let archive = rawArchiveRecord(for: attemptID) else {
            throw RestoreRawExportError.noArchive
        }
        return try RestoreRawArchiveExporter.export(
            archive: archive,
            attemptID: attemptID,
            destination: destination)
    }

    /// R11.32A3（P1-6 Core）：主线程只冻结 `attemptID` + 归档记录 + 目的 URL，
    /// 然后由 `Task.detached` 执行同步 exporter（`ditto` + 逐文件读取/哈希），
    /// 完成后回到主线程更新本任务导出状态。绝不在主线程做磁盘/压缩工作。
    @MainActor
    @discardableResult
    func exportRawArchiveAsync(
        attemptID: UUID,
        to destination: URL
    ) async throws -> RestoreRawExportResult {
        guard let archive = rawArchiveRecord(for: attemptID) else {
            rawArchiveExportStatus = RestoreRawExportStatus(
                attemptID: attemptID,
                phase: .failed,
                message: RestoreRawExportError.noArchive.localizedDescription)
            throw RestoreRawExportError.noArchive
        }
        let frozenDestination = destination.standardizedFileURL
        rawArchiveExportStatus = RestoreRawExportStatus(
            attemptID: attemptID,
            phase: .exporting,
            message: "正在后台导出原始日志归档…")
        let outcome: Result<RestoreRawExportSnapshot, RestoreRawExportError> =
            await Task.detached(priority: .userInitiated) {
                () -> Result<RestoreRawExportSnapshot, RestoreRawExportError> in
                do {
                    let result = try RestoreRawArchiveExporter.export(
                        archive: archive,
                        attemptID: attemptID,
                        destination: frozenDestination)
                    return .success(RestoreRawExportSnapshot(
                        url: result.url,
                        bytes: result.bytes,
                        sha256: result.sha256))
                } catch let error as RestoreRawExportError {
                    return .failure(error)
                } catch {
                    return .failure(.publishFailed(error.localizedDescription))
                }
            }.value
        switch outcome {
        case .success(let snapshot):
            let result = RestoreRawExportResult(
                url: snapshot.url,
                bytes: snapshot.bytes,
                sha256: snapshot.sha256)
            rawArchiveExportStatus = RestoreRawExportStatus(
                attemptID: attemptID,
                phase: .succeeded,
                message: "原始日志归档已导出："
                    + snapshot.url.lastPathComponent)
            return result
        case .failure(let error):
            rawArchiveExportStatus = RestoreRawExportStatus(
                attemptID: attemptID,
                phase: .failed,
                message: error.localizedDescription)
            throw error
        }
    }

    private func persistSecondaryHistory(
        task: RestoreTaskSnapshot,
        attempt: PendingRestoreAttempt
    ) async {
        let modelFamilyKey =
            ModelFamilyKey.resolve(identity: task.target.firmwareIdentity)
        let hardwareBindingKey =
            HardwareBindingKey.resolve(identity: task.target.firmwareIdentity)
        let classification: RestoreErrorClassification
        switch task.outcome {
        case .success?: classification = .none
        case .failure?: classification = .explicitFailure
        case .canceled?: classification = .cancellationInterruption
        default: classification = .none
        }
        // R11.32A5（Track 1）：第二台同样落盘冻结的 USB 通道三字段。
        let usbFields = USBLinkSpeedCenter.shared.historyFields(
            attemptID: task.attemptID)
        let record = RestoreHistoryRecord(
            taskID: task.id,
            attemptID: task.attemptID,
            operationType: task.operation == .revive ? .revive : .restore,
            deviceDisplayName: task.target.displayName,
            modelFamilyKey: modelFamilyKey,
            hardwareBindingKey: hardwareBindingKey,
            stablePortKey: attempt.stablePortKey,
            firmwareLibraryEntryID: task.firmwareLibraryEntryID,
            firmwareFileName: task.ipswURL.lastPathComponent,
            ipswIdentity: task.ipswIdentity,
            productVersion: task.metadata?.productVersion,
            productBuild: task.metadata?.productBuild,
            deviceECID: task.target.canonicalHex,
            lifecycle: task.lifecycle,
            outcome: task.outcome ?? .unknown,
            errorClassification: classification,
            exitCode: task.exitCode,
            terminationReason: .unknown,
            cancellationRequested: task.cancellationRequested,
            sentSignals: [],
            failureSummary: task.failureText,
            rawPersistencePolicy: task.rawPersistencePolicy,
            rawEvidenceStatus: task.rawEvidenceStatus,
            rawArchive: task.rawArchive,
            rlmSessionID: nil,
            rlmStatus: .notRequested,
            rlmOwnership: .notRequested,
            rlmFinalizedAt: nil,
            rlmDrainDurationSeconds: nil,
            recordSource: .nativeV1703Verified,
            verificationComplete: false,
            confirmationSource: task.confirmationSource,
            usbLinkSpeedText: usbFields.usbLinkSpeedText,
            usbTopologyText: usbFields.usbTopologyText,
            usedHighSpeedChannel: usbFields.usedHighSpeedChannel)
        do {
            try await historyStore.upsert(record)
            // R11.32A5（Track 1）：第二台成功同样可幂等晋级（同一红线）。
            considerUSBHighSpeedPromotion(
                task: task,
                modelFamilyKey: modelFamilyKey,
                hardwareBindingKey: hardwareBindingKey)
        } catch {
            restoreHistoryMessage = "第二台 Restore 历史写入失败；执行结果不受影响。"
        }
    }

    func cancelRestore() {
        guard canCancelRestoreTask,
              var attempt = activeAttempt else {
            message = L10n.t("当前任务已结束或不可取消，取消未执行。")
            return
        }
        if attempt.cancelRequested && !attempt.launchPermitted {
            message = L10n.t("取消已请求，正在等待进程退出…")
            return
        }
        attempt.cancelRequestedAt =
            attempt.cancelRequestedAt ?? RestoreLifecycleClock.now()
        attempt.launchPermitted = false
        activeAttempt = attempt
        currentTask?.cancellationRequested = true
        if let activePrewarmEngine {
            activePrewarmEngine.cancel()
            scheduleCancellationGrace(attemptID: attempt.attemptID)
            message = "正在请求取消预热 Restore；已启动进程仍按受控收尾。"
            return
        }
        message = engine.isRunning
            ? "正在请求取消 cfgutil；已启动进程仍按 SIGINT → SIGTERM 顺序收尾。"
            : "正在取消本次恢复准备；cfgutil 尚未启动。"

        guard engine.isRunning || activePrewarmEngine != nil else { return }
        if let activePrewarmEngine {
            activePrewarmEngine.cancel()
        } else {
            engine.cancel()
        }
        scheduleCancellationGrace(attemptID: attempt.attemptID)
    }

    func forceKillRestore() {
        guard isRestoreTaskActive,
              currentTask?.cancellationRequested == true,
              engine.isRunning || activePrewarmEngine != nil else {
            message = L10n.t("强杀不可用：任务已结束、未请求取消或进程已退出。")
            return
        }
        currentTask?.forcedKill = true
        if let activePrewarmEngine {
            activePrewarmEngine.forceKill()
        } else {
            engine.forceKill()
        }
    }

    func setCancellationGraceExpiredForPresentation() {
        guard currentTask?.cancellationRequested == true else { return }
        if engine.cancellationGraceExpired {
            currentTask?.cancellationGraceExpired = true
            message = "已发送取消信号，cfgutil 进程仍在等待系统响应。"
        }
    }

    func releaseAttemptIfCurrent(attemptID: UUID) {
        guard activeAttempt?.attemptID == attemptID else { return }
        taskRegistry.release(attemptID)
        activeAttempt = nil
    }

    // MARK: - 切片 2：机器租约份额（一个 App 一把锁）

    private func acquireLeaseShare(
        attemptID: UUID,
        operation: RestoreOperation
    ) -> Bool {
        if leaseShareCount == 0 {
            switch processLease.acquire() {
            case .acquired:
                break
            case .busy:
                errorMessage = L10n.t(
                    "当前已有 Restore 任务正在运行，请先完成当前任务。")
                return false
            case .unavailable(let reason):
                errorMessage = L10n.t(
                    "无法取得 Restore 独占锁，已阻止启动以避免并发冲突。")
                    + " (\(reason))"
                return false
            }
        }
        if leaseShareCount == 0 {
            // R11.31.20b（P1-1）：登记在制 attempt 必须发生在写事务之前——
            // `writeInProgress` 会在主线程同步投递事务状态通知，若此时集合还是
            // 空的，本会话自己的在制事务会被误点亮为 UNKNOWN 横幅。
            activeLeaseAttemptIDs.insert(attemptID)
            guard processLease.writeInProgress(
                operation: operation == .revive ? .revive : .restore,
                attemptID: attemptID) else {
                activeLeaseAttemptIDs.remove(attemptID)
                processLease.release()
                errorMessage = L10n.t(
                    "无法写入 Restore 在制事务，已阻止启动以避免并发冲突。")
                return false
            }
        } else {
            // 第二/第三个份额：同一把机器锁，但每个 attempt 的事务同样需要排除。
            activeLeaseAttemptIDs.insert(attemptID)
        }
        leaseShareCount += 1
        return true
    }

    private func releaseLeaseShare() {
        leaseShareCount = max(0, leaseShareCount - 1)
        guard leaseShareCount == 0 else { return }
        // P1-1：最后一个份额释放后，本会话不再持有任何在制 attempt。
        activeLeaseAttemptIDs.removeAll()
        // Never clear the transaction here. Only explicit terminal evidence may.
        processLease.release()
        // R11.6 / P2-3: an early return/cancel after the marker was written must
        // light the in-app UNKNOWN banner immediately, from the authoritative read.
        resyncUnknownTransactionLatch()
    }

    /// 主任务收尾：仍有第二任务时保留在制标记与机器锁。
    private func clearMarkerIfLastShare(
        terminalOutcome: RestoreOutcome?,
        attemptID: UUID,
        processLaunched: Bool = true
    ) {
        if !processLaunched,
           terminalOutcome == .canceled || terminalOutcome == .failure {
            processLease.clearInProgress(attemptID: attemptID)
            resyncUnknownTransactionLatch()
            return
        }
        guard RestoreTransactionTerminalPolicy.shouldClear(terminalOutcome) else {
            // Another share may still hold an active attempt. The final lease
            // release owns the authoritative UNKNOWN decision.
            if leaseShareCount <= 1 {
                resyncUnknownTransactionLatch()
            }
            return
        }
        processLease.clearInProgress(attemptID: attemptID)
        if leaseShareCount <= 1 {
            resyncUnknownTransactionLatch()
        }
    }

    private func runRestoreAttempt(
        attemptID: UUID,
        operation: RestoreOperation,
        target: RestoreTarget,
        cfgutilURL: URL,
        firmwareURL: URL,
        expectedIPSWIdentity: IPSWFileIdentity,
        taskDirectory: URL?
    ) async {
        let requestedOperation = operation
        // R11.32A5（Track 1）：本次任务绑定唯一 USB 通道协调器（attemptID+冻结 ECID）。
        beginUSBChannelTracking(
            attemptID: attemptID, canonicalECID: target.canonicalHex)
        defer { stopUSBChannelTracking(attemptID: attemptID) }
        // R11.24：新 attempt 先清空上一任务遗留的预热回退原因；本次原因只由
        // 启动前路由结果或本次引擎失败写入，避免旧原因误标本次通道。
        currentTask?.prewarmFallbackReason = nil
        let waitResult = await waitForFreshHeartbeat(
            attemptID: attemptID,
            target: target)
        switch waitResult {
        case .canceled:
            await completeAttempt(
                attemptID: attemptID,
                outcome: .canceled,
                runResult: nil,
                failureText: "",
                classification: .cancellationBeforeLaunch)
            return
        case .failed(let reason):
            await completeAttempt(
                attemptID: attemptID,
                outcome: .failure,
                runResult: nil,
                failureText: reason,
                classification: .preflight)
            return
        case .ready:
            break
        }

        updateAttemptStage(attemptID: attemptID, stage: .validatingPreflight)
        guard isCurrentAttempt(attemptID), isLaunchPermitted(attemptID) else {
            await completeAttempt(
                attemptID: attemptID,
                outcome: .canceled,
                runResult: nil,
                failureText: "",
                classification: .cancellationBeforeLaunch)
            return
        }

        guard self.firmwareURL?.standardizedFileURL
                == firmwareURL.standardizedFileURL,
              activeAttempt?.ipswIdentity == expectedIPSWIdentity else {
            await completeAttempt(
                attemptID: attemptID,
                outcome: .failure,
                runResult: nil,
                failureText: "启动前 IPSW 选择或冻结身份已变化，cfgutil 未启动。",
                classification: .preflight)
            return
        }

        let reader = metadataReader
        let revalidation: Result<IPSWMetadataReadResult, Error> =
            await Task.detached(priority: .userInitiated) {
                Result {
                    try reader(firmwareURL)
                }
            }.value
        guard isCurrentAttempt(attemptID), isLaunchPermitted(attemptID) else {
            await completeAttempt(
                attemptID: attemptID,
                outcome: .canceled,
                runResult: nil,
                failureText: "",
                classification: .cancellationBeforeLaunch)
            return
        }
        let revalidatedResult: IPSWMetadataReadResult
        switch revalidation {
        case .success(let result):
            revalidatedResult = result
        case .failure(let error):
            await completeAttempt(
                attemptID: attemptID,
                outcome: .failure,
                runResult: nil,
                failureText:
                    "启动前 IPSW 身份复验失败：\(error.localizedDescription)",
                classification: .preflight)
            return
        }
        guard revalidatedResult.validity == .valid,
              let revalidatedMetadata = revalidatedResult.metadata,
              let actualIdentity = normalizedIdentity(
                url: firmwareURL,
                result: revalidatedResult) else {
            await completeAttempt(
                attemptID: attemptID,
                outcome: .failure,
                runResult: nil,
                failureText:
                    "启动前 IPSW 身份或 BuildManifest 已变化，cfgutil 未启动。"
                    + (revalidatedResult.error.map { " \($0)" } ?? ""),
                classification: .preflight)
            return
        }
        // 只按内容身份（路径 / 大小 / BuildManifest）设门槛；dev/ino/mtime/ctime
        // 属于元数据，复制、移动或写入扩展属性都会变，不得因此拒绝合法固件。
        let contentDiff = actualIdentity.contentDiffDescription(
            comparedTo: expectedIPSWIdentity)
        guard contentDiff == nil,
              actualIdentity.buildManifestSHA256
                == activeAttempt?.buildManifestSHA256 else {
            let drift = actualIdentity.metadataDriftDescription(
                comparedTo: expectedIPSWIdentity)
            await completeAttempt(
                attemptID: attemptID,
                outcome: .failure,
                runResult: nil,
                failureText:
                    "启动前 IPSW 内容身份与已绑定元数据不一致，cfgutil 未启动。"
                    + (contentDiff.map { " 内容差异：\($0)。" } ?? "")
                    + " 元数据变化：\(drift)。",
                classification: .preflight)
            return
        }
        firmwareMetadata = revalidatedMetadata
        firmwareValidity = .valid
        firmwareFileIdentity = actualIdentity
        buildManifestSHA256 = actualIdentity.buildManifestSHA256
        // R11.31.20（B1）：启动前二次硬拒绝；平台冲突时 cfgutil 绝不启动。
        if let platformRejection = firmwarePlatformRejection(
            for: target,
            metadata: revalidatedMetadata,
            url: firmwareURL) {
            firmwarePreferenceIssue = platformRejection
            await completeAttempt(
                attemptID: attemptID,
                outcome: .failure,
                runResult: nil,
                failureText: platformRejection,
                classification: .preflight)
            return
        }
        recomputeCompatibility()
        guard hardwareCompatibility.status != .incompatible else {
            await completeAttempt(
                attemptID: attemptID,
                outcome: .failure,
                runResult: nil,
                failureText:
                    "启动前 IPSW 兼容性复验为不兼容，cfgutil 未启动。",
                classification: .preflight)
            return
        }

        updateAttemptStage(attemptID: attemptID, stage: .preparingRLM)
        let rawSaveRequested =
            activeAttempt?.rawPersistencePolicy.saveThisRun == true
        // Raw persistence is the cfgutil sink's own policy. It must never
        // start or take ownership of the independent RLM session.
        let binding = await rlmCoordinator.prepare(
            taskID: attemptID,
            canonicalECID: target.canonicalHex,
            saveRequested: false)

        guard isCurrentAttempt(attemptID), isLaunchPermitted(attemptID) else {
            await completeAttempt(
                attemptID: attemptID,
                outcome: .canceled,
                runResult: nil,
                failureText: "",
                classification: .cancellationBeforeLaunch)
            return
        }
        currentTask?.rlmStatus = binding.status
        currentTask?.rlmOwnership = binding.ownership
        currentTask?.rlmRawLogURL = binding.rawLogURL

        updateAttemptStage(attemptID: attemptID, stage: .readyToLaunch)
        guard isCurrentAttempt(attemptID), isLaunchPermitted(attemptID) else {
            await completeAttempt(
                attemptID: attemptID,
                outcome: .canceled,
                runResult: nil,
                failureText: "",
                classification: .cancellationBeforeLaunch)
            return
        }

        guard let operationSnapshot = ActiveOperationCoordinator.shared.snapshot,
              operationSnapshot.id == primaryCoordinatorSessionID,
              ActiveOperationCoordinator.shared.matchesForLaunch(
                  operationSnapshot,
                  ecidCanonicalHex: target.canonicalHex,
                  cpid: UInt32(clamping: target.chipID ?? -1),
                  bdid: UInt32(clamping: target.boardID ?? -1),
                  payload: .localIPSW(
                      url: firmwareURL,
                      contentDigest: expectedIPSWIdentity.buildManifestSHA256),
                  portDescription: target.portDisplayName) else {
            await completeAttempt(
                attemptID: attemptID,
                outcome: .failure,
                runResult: nil,
                failureText: "确认后目标或操作快照已变化，cfgutil 未启动。",
                classification: .preflight)
            return
        }
        let targetCPID = UInt32(clamping: target.chipID ?? -1)
        let targetBDID = UInt32(clamping: target.boardID ?? -1)
        // R11.24：单一决策入口。IPSW 被移动/改名后仍必须继续命中同一预热
        // 记录；启动前校验失败会带出具体原因，正常官方通道不标注失败。
        let prewarmDecision = await PrewarmEngineRouting.resolveRouting(
            ipswURL: firmwareURL,
            cpid: targetCPID,
            operation: requestedOperation,
            isDeep: false,
            expectedBuildManifestSHA256: expectedIPSWIdentity.buildManifestSHA256,
            productVersion: firmwareMetadata?.productVersion)
        let prewarmBundle = prewarmDecision.bundleURL
        let prewarmEngine = prewarmEngineOverride ?? prewarmBundle.flatMap {
            PrewarmEngineRouting.makeEngine(
                bundleURL: $0,
                outputDirectory: taskDirectory,
                targetCPID: targetCPID,
                targetBDID: targetBDID,
                expectedBuildManifestSHA256: expectedIPSWIdentity.buildManifestSHA256,
                originalIPSWPath: firmwareURL,
                targetIdentityKey: target.canonicalHex)
        }
        let effectiveEngine: any RestoreEngineRunning = prewarmEngine ?? engine
        currentTask?.backendLabel = prewarmEngine == nil
            ? "官方 cfgutil"
            : (requestedOperation == .revive ? "预热 Revive" : "预热加速")
        currentTask?.applyPrewarmRouting(prewarmDecision)
        activePrewarmEngine = prewarmEngine
        defer { activePrewarmEngine = nil }
        let request = CfgutilRestoreRequest(
            taskID: attemptID,
            executableURL: cfgutilURL,
            ipswURL: firmwareURL,
            targetECID: target.ecid,
            canonicalECID: target.canonicalHex,
            targetCPID: target.chipID.map { UInt32(clamping: $0) },
            operation: requestedOperation,
            outputDirectory: taskDirectory)
        updateAttemptStage(attemptID: attemptID, stage: .processLaunching)
        // 在制标记：App 崩溃/被强退时，重启的实例会据此发现"可能仍有 cfgutil 在刷机"
        // 并 fail-closed，而不是误开第二个 Restore。
        guard processLease.writeInProgress(
            backend: prewarmEngine == nil ? .cfgutil : .prewarm,
            operation: requestedOperation == .revive ? .revive : .restore,
            portKey: target.portKey,
            ecidIdentity: target.canonicalHex,
            attemptID: attemptID) else {
            await completeAttempt(
                attemptID: attemptID,
                outcome: .failure,
                runResult: nil,
                failureText:
                    "无法写入 Restore 在制事务日志，已阻止启动以避免并发冲突。",
                classification: .preflight)
            return
        }
        var terminalOutcomeForMarker: RestoreOutcome?
        var primaryProcessLaunched = false
        defer { clearMarkerIfLastShare(
            terminalOutcome: terminalOutcomeForMarker,
            attemptID: attemptID,
            processLaunched: primaryProcessLaunched) }

        var result = await effectiveEngine.run(
            request: request,
            launchPermitted: { [weak self] in
                self?.isLaunchPermitted(attemptID) == true
            }
        ) { [weak self] snapshot in
            self?.applyEngineSnapshot(
                snapshot,
                attemptID: attemptID)
        }

        // P2-4: only pre-device failures may re-route to official cfgutil.
        if let prewarmEngine,
           PrewarmFallbackPolicy.shouldRetryOfficial(
            preDeviceFallbackAllowed: prewarmEngine.lastPreDeviceFallbackAllowed,
            isCurrent: isCurrentAttempt(attemptID),
            launchPermitted: isLaunchPermitted(attemptID)) {
            activePrewarmEngine = nil
            currentTask?.backendLabel = "官方 cfgutil"
            // R11.24：这里是「启动后、设备动作前」的引擎失败，原因只取本次
            // 引擎结果；不再优先读取全局可能陈旧的 lastError。
            let fallbackReason = Self.enginePreDeviceFallbackReason(
                snapshotFailure: result.snapshot.failureText)
            currentTask?.prewarmFallbackReason = fallbackReason
            RestoreLiveChineseTimeline.shared.ingest(
                attemptID: attemptID, source: .model,
                line: "通道回退：已自动切回官方 cfgutil（原因：\(fallbackReason)）")
            result = await engine.run(
                request: request,
                launchPermitted: { [weak self] in
                    self?.isLaunchPermitted(attemptID) == true
                }
            ) { [weak self] snapshot in
                self?.applyEngineSnapshot(snapshot, attemptID: attemptID)
            }
        }

        terminalOutcomeForMarker = result.outcome
        primaryProcessLaunched = result.lifecycle.processLaunched != nil
        guard isCurrentAttempt(attemptID) else { return }
        updateAttemptLifecycleFromRunResult(
            attemptID: attemptID,
            runResult: result)
        publishTerminalOutcomeBeforeEvidenceFinalization(
            attemptID: attemptID,
            runResult: result)
        await rawArchiveObservationHook?()
        if rawSaveRequested,
           let taskDirectory,
           result.rawEvidence.status == .complete {
            await archiveRawEvidenceIfNeeded(
                attemptID: attemptID,
                stagingDirectory: taskDirectory,
                result: result)
        }
        await completeAttempt(
            attemptID: attemptID,
            outcome: result.outcome,
            runResult: result,
            failureText: result.snapshot.failureText,
            classification: classification(for: result))
    }

    private func publishTerminalOutcomeBeforeEvidenceFinalization(
        attemptID: UUID,
        runResult: CfgutilRestoreRunResult
    ) {
        guard isCurrentAttempt(attemptID) else { return }
        switch runResult.outcome {
        case .success: RestoreAlertSounds.shared.play(.success)
        case .failure: RestoreAlertSounds.shared.play(.failure)
        case .canceled, .unknown: break
        }
        currentTask?.phase = .terminal
        currentTask?.outcome = runResult.outcome
        currentTask?.overallFraction = RestoreProgressDisplayText.terminalFraction(
            for: runResult.outcome,
            current: currentTask?.overallFraction)
        currentTask?.finishedAt =
            runResult.lifecycle.outcomeConfirmed?.wallTime
            ?? RestoreLifecycleClock.now().wallTime
        currentTask?.failureText = runResult.snapshot.failureText
        currentTask?.attemptStage = .finalizingEvidence
    }

    private func archiveRawEvidenceIfNeeded(
        attemptID: UUID,
        stagingDirectory: URL,
        result: CfgutilRestoreRunResult
    ) async {
        guard let task = currentTask,
              let stdoutURL = result.stdoutURL,
              let stderrURL = result.stderrURL,
              FileManager.default.fileExists(atPath: stdoutURL.path),
              FileManager.default.fileExists(atPath: stderrURL.path) else {
            currentTask?.rawArchiveMessage =
                "原始日志未形成可归档的完整本机 Staging；Restore 终态未改变。"
            return
        }
        let policy = task.rawPersistencePolicy
        let destinationRoot =
            policy.destinationDirectory
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
            ? outputRoot
            : URL(
                fileURLWithPath: policy.destinationDirectory,
                isDirectory: true)
        let candidate = RestoreArchiveCandidate(
            taskID: task.id,
            attemptID: task.attemptID,
            targetDisplayName: task.target.displayName,
            modelFamilyKey: ModelFamilyKey.resolve(
                identity: task.target.firmwareIdentity),
            modelYear: nil,
            productVersion: task.metadata?.productVersion,
            productBuild: task.metadata?.productBuild,
            outcome: result.outcome,
            liveConfirmed:
                task.target.identityProvenance == .liveConfirmed,
            tailComplete: result.tailComplete,
            rawWriteComplete: result.rawEvidence.writeComplete,
            summaryComplete: true,
            manuallyLocked: false,
            linkedTaskIDs: [attemptID],
            linkedRLMSessionID:
                task.rlmRawLogURL?
                    .deletingLastPathComponent()
                    .lastPathComponent,
            generatedAt: Date())
        do {
            let publication = try await rawArchivePublisher.publish(
                stagingDirectory: stagingDirectory,
                destinationRoot: destinationRoot,
                candidate: candidate)
            currentTask?.rawArchive = publication.record
            currentTask?.rawOutputDirectory =
                publication.finalDirectory
            currentTask?.rawArchiveMessage =
                publication.directorySyncLevel.isDurable
                ? "原始日志已校验并安全发布。"
                : "原始日志已发布；目标卷不支持完整目录同步，本机 Staging 已保留。"
        } catch {
            currentTask?.rawArchiveMessage =
                "原始日志归档未完成，本机 Staging 已保留；Restore 终态未改变。"
        }
    }

    private enum HeartbeatWaitResult {
        case ready
        case canceled
        case failed(String)
    }

    private func waitForFreshHeartbeat(
        attemptID: UUID,
        target: RestoreTarget
    ) async -> HeartbeatWaitResult {
        let maximumAgeNs = UInt64(maximumSnapshotAge * 1_000_000_000)
        let deadline = DispatchTime.now().uptimeNanoseconds &+ maximumAgeNs
        var lastFailureReason = ""

        while true {
            guard isCurrentAttempt(attemptID) else { return .canceled }
            guard isLaunchPermitted(attemptID) else { return .canceled }

            let now = DispatchTime.now().uptimeNanoseconds
            let snapshot = observationHeartbeat?.latest ?? latestHeartbeat
            if snapshot.isFreshSuccess(
                atUptimeNs: now,
                maximumAgeNs: maximumAgeNs) {
                switch validateHeartbeat(snapshot, against: target) {
                case nil:
                    return .ready
                case .some(let reason):
                    return .failed(reason)
                }
            }
            if case .failed(let reason) = snapshot.observationResult {
                lastFailureReason = reason
            }
            guard now < deadline else {
                let suffix = lastFailureReason.isEmpty
                    ? ""
                    : "；最近一次观察失败：\(lastFailureReason)"
                return .failed(
                    "设备观察快照过期或超时，未启动恢复。"
                        + suffix)
            }
            let remaining = deadline - now
            let sleepNs = min(
                UInt64(heartbeatPollInterval * 1_000_000_000),
                remaining)
            try? await Task.sleep(nanoseconds: max(1, sleepNs))
        }
    }

    private func validateHeartbeat(
        _ snapshot: DeviceControlModel.ObservationHeartbeatSnapshot,
        against target: RestoreTarget
    ) -> String? {
        let targets = RestoreSnapshotInspector.targets(
            from: snapshot.devices,
            portKeyResolver: portKeyResolver,
            portDisplayNameResolver: portDisplayNameResolver)
        let matches = targets.filter { $0.ecid == target.ecid }
        guard !matches.isEmpty else {
            return "最新观察中已找不到冻结的 ECID；端口切换不会重定向本次 Restore。"
        }
        guard matches.count == 1 else {
            return "最新观察中出现重复 ECID，无法安全启动单一 Restore 目标。"
        }
        let candidate = matches[0]
        guard candidate.mode == target.mode,
              candidate.locationID == target.locationID,
              candidate.connectionGeneration == target.connectionGeneration,
              candidate.portKey == target.portKey else {
            return "冻结目标的端口、模式或连接代际已变化，cfgutil 未启动。"
        }
        guard candidate.productType == target.productType,
              candidate.machineIdentifier == target.machineIdentifier,
              candidate.deviceClass == target.deviceClass,
              candidate.boardID == target.boardID,
              candidate.chipID == target.chipID,
              candidate.identityProvenance == target.identityProvenance else {
            return "冻结目标的硬件身份与同轮心跳不一致，cfgutil 未启动。"
        }
        return nil
    }

    private func isCurrentAttempt(_ attemptID: UUID) -> Bool {
        activeAttempt?.attemptID == attemptID
            && currentTask?.id == attemptID
    }

    private func isLaunchPermitted(_ attemptID: UUID) -> Bool {
        guard let attempt = activeAttempt,
              attempt.attemptID == attemptID else {
            return false
        }
        return attempt.launchPermitted && !attempt.cancelRequested
    }

    private func updateAttemptStage(
        attemptID: UUID,
        stage: PendingRestoreAttemptStage
    ) {
        guard var attempt = activeAttempt,
              attempt.attemptID == attemptID else {
            return
        }
        attempt.stage = stage
        activeAttempt = attempt
        currentTask?.attemptStage = stage
    }

    private func applyEngineSnapshot(
        _ snapshot: RestoreOutputSnapshot,
        attemptID: UUID
    ) {
        guard isCurrentAttempt(attemptID) else { return }
        guard var task = currentTask else { return }
        if RestoreProgressDisplayText.ignoresLateProgress(
            outcome: task.outcome,
            currentFraction: task.overallFraction) {
            return
        }
        task.lastOutputAt = snapshot.lastOutputAt
        let localizedStep = RestoreDiagnosticLocalizer.stage(snapshot.stepText)
        if activePrewarmEngine != nil {
            if !snapshot.stepText.isEmpty {
                task.stepText = snapshot.stepText
            }
        } else if !localizedStep.isEmpty {
            task.stepText = localizedStep
        }
        if activePrewarmEngine != nil, snapshot.restoreActivityObserved {
            task.phase = .restoreActivityObserved
        }
        task.failureText = RestoreDiagnosticLocalizer.failure(snapshot.failureText)
        task.stepCompleted = snapshot.stepCompleted
        task.stageFraction = snapshot.stageFraction
        if let overall = snapshot.overallFraction {
            task.overallFraction = min(1, max(0, overall))
        }
        task.failureText = snapshot.failureText
        task.cfgutilOutputTail = Array(snapshot.outputTail.suffix(240))
        task.cfgutilOutputSequence = snapshot.outputSequence
        if activePrewarmEngine == nil {
            ingestProgress(snapshot)
            if let fraction = progressSnapshot.fraction,
               task.overallFraction == nil {
                task.overallFraction = min(0.99, max(0, fraction))
            }
        }

        if let launched = snapshot.processLaunched {
            let isFirstLaunchObservation =
                task.lifecycle.processLaunched == nil
            task.phase = .processStarted
            task.processStartedAt = launched.wallTime
            task.lifecycle.processLaunched = launched
            if var attempt = activeAttempt,
               attempt.attemptID == attemptID {
                attempt.lifecycle.processLaunched = launched
                attempt.stage = .processRunning
                activeAttempt = attempt
                task.attemptStage = .processRunning
            }
            if isFirstLaunchObservation {
                recordFirmwareUseAfterProcessLaunch(at: launched.wallTime)
            }
        }
        if let activity = snapshot.firstRestoreActivityTime {
            task.phase = .restoreActivityObserved
            task.restoreActivityObservedAt = activity.wallTime
            task.lifecycle.firstRestoreActivity = activity
            if var attempt = activeAttempt,
               attempt.attemptID == attemptID {
                attempt.lifecycle.firstRestoreActivity = activity
                activeAttempt = attempt
            }
        }
        // R11.31.9A：一次提交，避免逐字段 setter 触发多次 objectWillChange。
        if currentTask != task {
            currentTask = task
        }
    }

    private func resetProgressTracking() {
        progressStore.reset()
        progressSnapshot = progressStore.snapshot
        progressSnapshotAttemptID = nil
        progressSnapshotsByAttempt.removeAll(keepingCapacity: true)
        secondaryProgressTracker.reset()
        progressOutputSequence = 0
    }

    private func ingestProgress(_ snapshot: RestoreOutputSnapshot) {
        guard snapshot.outputSequence != progressOutputSequence else { return }
        let tail = snapshot.outputTail
        let previous = progressOutputSequence
        progressOutputSequence = snapshot.outputSequence
        let delta = snapshot.outputSequence >= previous
            ? Int(min(UInt64(tail.count), snapshot.outputSequence - previous))
            : tail.count
        let lines = delta > 0 ? Array(tail.suffix(delta)) : tail
        for line in lines where !RestoreDiagnosticLocalizer.isNoise(line) {
            _ = progressStore.ingest(line)
        }
        progressSnapshot = progressStore.refresh()
        if let attemptID = currentTask?.attemptID {
            progressSnapshotsByAttempt[attemptID] = progressSnapshot
            progressSnapshotAttemptID = attemptID
        }
    }

    private func recordFirmwareUseAfterProcessLaunch(at date: Date) {
        guard let preferences = firmwarePreferences,
              let task = currentTask,
              let identity = task.ipswIdentity else {
            return
        }
        let entryID = task.firmwareLibraryEntryID
            ?? FirmwareReference.syntheticEntryID(identity: identity)
        let reference = FirmwareReference(
            entryID: entryID,
            url: task.ipswURL,
            fileIdentity: identity,
            metadata: task.metadata,
            recordedAt: date)
        let persisted = preferences.recordUsed(
            reference,
            modelFamilyKey: ModelFamilyKey.resolve(
                identity: task.target.firmwareIdentity),
            at: date)
        if !persisted {
            firmwarePreferenceIssue =
                preferences.loadError
                ?? "本次 Restore 已启动，但最近使用记录未能保存。"
        }
    }

    private func updateAttemptLifecycleFromRunResult(
        attemptID: UUID,
        runResult: CfgutilRestoreRunResult
    ) {
        guard var attempt = activeAttempt,
              attempt.attemptID == attemptID else {
            return
        }
        let lifecycle = RestoreLifecycleTimes(
            userConfirmed: attempt.userConfirmedAt,
            processLaunched: runResult.lifecycle.processLaunched
                ?? attempt.lifecycle.processLaunched,
            firstRestoreActivity: runResult.lifecycle.firstRestoreActivity
                ?? attempt.lifecycle.firstRestoreActivity,
            processExited: runResult.lifecycle.processExited
                ?? attempt.lifecycle.processExited,
            bothStreamsEOF: runResult.lifecycle.bothStreamsEOF
                ?? attempt.lifecycle.bothStreamsEOF,
            outcomeConfirmed: runResult.lifecycle.outcomeConfirmed,
            rlmFinalized: attempt.lifecycle.rlmFinalized)
        attempt.lifecycle = lifecycle
        attempt.stage = .outcomeConfirmed
        activeAttempt = attempt
        currentTask?.lifecycle = lifecycle
        currentTask?.attemptStage = .outcomeConfirmed
        if let launched = lifecycle.processLaunched {
            currentTask?.processStartedAt = launched.wallTime
            currentTask?.phase = .processStarted
        }
        if let activity = lifecycle.firstRestoreActivity {
            currentTask?.restoreActivityObservedAt = activity.wallTime
            currentTask?.phase = .restoreActivityObserved
        }
    }

    private func classification(
        for result: CfgutilRestoreRunResult
    ) -> RestoreErrorClassification {
        switch result.outcome {
        case .success:
            return .none
        case .failure:
            if result.snapshot.sawIndependentFailure {
                return .explicitFailure
            }
            return result.lifecycle.processLaunched == nil
                ? .launchFailure
                : .explicitFailure
        case .canceled:
            if result.lifecycle.processLaunched == nil {
                return .cancellationBeforeLaunch
            }
            if result.snapshot.sawCancellationInterruptionFailure {
                return .cancellationInterruption
            }
            return result.sentSignals.isEmpty
                ? .missingOutcome
                : .terminationSignal
        case .unknown:
            return result.tailComplete
                ? .missingOutcome
                : .incompleteEvidence
        }
    }

    private func completeAttempt(
        attemptID: UUID,
        outcome: RestoreOutcome,
        runResult: CfgutilRestoreRunResult?,
        failureText: String,
        classification: RestoreErrorClassification
    ) async {
        guard isCurrentAttempt(attemptID) else { return }
        if currentTask?.lifecycle.processLaunched == nil,
           outcome == .canceled || outcome == .failure {
            _ = processLease.clearInProgress(attemptID: attemptID)
        }

        // R11.32A2（Fix 6 / A1-5）：run 已返回但 lifecycle 没写
        // outcomeConfirmed 时，补写一次收口时刻，避免终态已用时继续增长。
        if runResult != nil,
           currentTask?.lifecycle.outcomeConfirmed == nil {
            let confirmed = RestoreLifecycleClock.now()
            currentTask?.lifecycle.outcomeConfirmed = confirmed
            if var attempt = activeAttempt {
                attempt.lifecycle.outcomeConfirmed = confirmed
                activeAttempt = attempt
            }
        }
        let finishedAt =
            runResult?.lifecycle.outcomeConfirmed?.wallTime
            ?? RestoreLifecycleClock.now().wallTime
        currentTask?.phase = .terminal
        currentTask?.outcome = outcome
        if outcome == .success {
            RestoreLiveChineseTimeline.shared.recordSuccess(attemptID: attemptID)
        }
        currentTask?.overallFraction = RestoreProgressDisplayText.terminalFraction(
            for: outcome,
            current: currentTask?.overallFraction)
        currentTask?.finishedAt = finishedAt
        currentTask?.attemptStage = .finalizingEvidence
        if let runResult {
            currentTask?.exitCode = runResult.exitCode
            currentTask?.stepText = runResult.snapshot.stepText
            currentTask?.stepCompleted = runResult.snapshot.stepCompleted
            currentTask?.stageFraction = runResult.snapshot.stageFraction
            currentTask?.failureText = runResult.snapshot.failureText
            currentTask?.stdoutURL = runResult.stdoutURL
            currentTask?.stderrURL = runResult.stderrURL
            currentTask?.stdoutSHA256 = runResult.stdoutSHA256
            currentTask?.stderrSHA256 = runResult.stderrSHA256
            currentTask?.tailComplete = runResult.tailComplete
            currentTask?.cancellationRequested = runResult.cancellationRequested
            currentTask?.forcedKill = runResult.forcedKill
            currentTask?.terminationReason =
                runResult.terminationReason
            currentTask?.sentSignals = runResult.sentSignals
            currentTask?.rawEvidenceStatus =
                runResult.rawEvidence.status
        } else {
            currentTask?.failureText = failureText
            currentTask?.tailComplete = false
            currentTask?.cancellationRequested = outcome == .canceled
            currentTask?.lifecycle.outcomeConfirmed =
                RestoreLifecycleClock.now()
            currentTask?.rawEvidenceStatus =
                currentTask?.rawPersistencePolicy.saveThisRun == true
                    ? .incompleteProtected
                    : .notSavedByChoice
            if var attempt = activeAttempt {
                attempt.lifecycle.outcomeConfirmed =
                    currentTask?.lifecycle.outcomeConfirmed
                activeAttempt = attempt
            }
        }

        // R11.32A3（P1-3）：结构化终态确认来源。
        // 预热引擎知道守卫是否收口（含「RestoreOS 成功但 helper 未回终态」）；
        // 官方 cfgutil 只有确实看到终态摘要才记为 helper 确认，否则保持未记录。
        if let prewarmSource = activePrewarmEngine?.lastConfirmationSource {
            currentTask?.confirmationSource = prewarmSource
        } else if let runResult {
            currentTask?.confirmationSource =
                runResult.snapshot.terminalSummarySeen
                ? .helperConfirmed
                : .unrecordedLegacy
        }

        await rlmCoordinator.finish(taskID: attemptID, outcome: outcome)

        if var task = currentTask {
            if let sessionID = task.rlmRawLogURL?
                .deletingLastPathComponent()
                .lastPathComponent {
                let ownedDrainActive =
                    task.rlmOwnership == .restoreOwned
                    && task.rlmStatus == .startedOwnedSession
                do {
                    try await RestoreLogRetentionStore.shared
                        .registerSessionProtection(
                            RestoreRLMSessionProtection(
                                sessionID: sessionID,
                                ownership: task.rlmOwnership,
                                linkedTaskIDs: [attemptID],
                                linkedTaskOutcomes: [outcome],
                                manuallyLocked: false,
                                hasExportedBundle: false,
                                recording: ownedDrainActive,
                                finalizing: ownedDrainActive,
                                historyComplete: !ownedDrainActive,
                                lifecycleOwnerTaskID:
                                    ownedDrainActive
                                    ? attemptID
                                    : nil))
                } catch {
                    restoreHistoryMessage =
                        "RLM 会话保护状态未能持久写入；未知会话默认保持保护。"
                }
            }
            task.attemptStage = .finalizingEvidence
            lastCompletedTaskSnapshot = task
            await persistHistoryRecord(
                task: task,
                classification: classification)
            if let persisted = lastCompletedTaskSnapshot {
                scheduleRLMFinalization(
                    attemptID: attemptID,
                    taskID: persisted.id)
            }
            // R11.31（工单 A）：终态统一交给基准包系统——success 后台脱敏建档，
            // 其余终态只计算差异；绝不写入任何基准文件。
            if let completed = lastCompletedTaskSnapshot,
               completed.attemptID == attemptID,
               // R11.32A3（P1-3）：守卫推定完成不得进入成功基准包。
               completed.confirmationSource != .rsdGuardInferred {
                GoldenBaselineStore.shared.handleTerminalTask(completed)
            }
        }

        // R11.31.20：终态后判定 C1 展示态与 B2 自动重启（仅在权威成功时调度）。
        if let binding = activeAttempt?.frozenPortBinding {
            lastCompletedFrozenBinding = binding
        }
        // R11.31.20b（P1-4）：成功/失败是权威终态 → 任何上一轮残留的琥珀展示态
        // 必须在终态投影时同步清除；只有 `.unknown` 才允许进入 C1 等待窗口。
        if outcome == .success || outcome == .failure {
            resetCompletionUnconfirmedState()
        }
        beginCompletionUnconfirmedEvaluation(
            attemptID: attemptID, outcome: outcome, runResult: runResult)
        // R11.32A3（P1-3）：依赖「已确认成功」的后续动作排除守卫推定完成。
        if currentTask?.confirmationSource != .rsdGuardInferred {
            scheduleAutoRebootAfterSuccess(attemptID: attemptID, outcome: outcome)
        }

        guard isCurrentAttempt(attemptID) else { return }
        taskRegistry.release(attemptID)
        activeAttempt = nil
        currentTask = nil
        lockedTarget = nil
        runTask = nil
        hasUserRestorePreparationContext = false
        rawSaveSelectionExplicit = false
        rawSaveRequestedThisRun =
            rawPersistenceDefaultsProvider().autoSaveDefault
        message = outcome.rawValue
        // R11.25：任务全部结束后补扫一次并恢复固件实时追踪订阅。
        syncFirmwareRealtimeTrackingForTaskState()
    }

    // MARK: - R11.31.20（C1）完成未确认 + （B2）自动重启

    /// C1：终态后判定「写入/封印已完成但未获权威终态」，启动 60s 等待窗口。
    ///
    /// 入口条件（全部成立才进入等待）：
    /// - `outcome == .unknown`（绝不把 unknown 改写成 success）；
    /// - 引擎快照观察到本次目标的系统已恢复（写入/封印完成）；
    /// - 未观察到明确 failure；
    /// - 恢复进程已退出（本方法只在 run 返回后调用）——helper 仍存活时不可能启动计时。
    private func beginCompletionUnconfirmedEvaluation(
        attemptID: UUID,
        outcome: RestoreOutcome,
        runResult: CfgutilRestoreRunResult?
    ) {
        guard outcome == .unknown,
              let runResult,
              runResult.snapshot.sawRestoredSystemForTarget,
              !runResult.snapshot.sawFailure else {
            return
        }
        resetCompletionUnconfirmedState()
        completionAwaitingBootReport = true
        let delay = max(0.01, completionUnconfirmedTimeoutSeconds)
        completionUnconfirmedTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            guard self.lastCompletedTaskSnapshot?.attemptID == attemptID
                    || self.currentAttemptID == attemptID else { return }
            // 未获权威终态 → 进入琥珀展示态；outcome 仍为 .unknown。
            self.completionAwaitingBootReport = false
            self.completionUnconfirmed = RestoreCompletionUnconfirmed(
                reason: L10n.t(
                    "写入与封印已完成（未等开机回报）· 请确认目标 Mac 正常开机"),
                recordedAt: Date())
            if var completed = self.lastCompletedTaskSnapshot,
               completed.attemptID == attemptID {
                completed.completionUnconfirmed = true
                self.lastCompletedTaskSnapshot = completed
            }
        }
    }

    /// C1：取消 60s 计时并清空展示态（finish / 取消 / 新一轮恢复）。
    private func resetCompletionUnconfirmedState() {
        completionUnconfirmedTimer?.cancel()
        completionUnconfirmedTimer = nil
        completionAwaitingBootReport = false
        completionUnconfirmed = nil
    }

    /// B2：权威 `.success` + 进程完全退出后，延迟 `autoRebootDelaySeconds`
    /// 做发送前全合取校验，然后**单次**发送（不重试）。任何失败/未知/中止绝不发送。
    private func scheduleAutoRebootAfterSuccess(
        attemptID: UUID,
        outcome: RestoreOutcome
    ) {
        // 尚书省裁定 1：自动重启语义是「T2 目标的完成」，仅 T2（chipID 0x8012）
        // 允许调度；双路径接线（T2 在线 / 标准恢复）保留，非 T2 绝不发送。
        guard outcome == .success,
              let binding = activeAttempt?.frozenPortBinding,
              activeAttempt?.target.chipID == FirmwarePlatformClassifier.t2ChipID
        else { return }
        guard autoRebootPreferenceProvider?() == true else { return }
        pendingAutoRebootTask?.cancel()
        let delay = max(0, autoRebootDelaySeconds)
        pendingAutoRebootTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            await self.attemptAutoReboot(
                binding: binding, attemptID: attemptID)
        }
    }

    /// B2 发送前全合取校验：任何一项不成立即 fail-closed（不发送）。
    private func autoRebootConjunctsHold(
        binding: FrozenRestorePortBinding,
        attemptID: UUID
    ) -> Bool {
        guard binding.attemptID == attemptID else { return false }
        guard let completed = lastCompletedTaskSnapshot,
              completed.attemptID == attemptID,
              completed.outcome == .success else { return false }
        // 裁定 1：非 T2（Apple Silicon）目标绝不发送自动重启。
        guard completed.target.chipID
            == FirmwarePlatformClassifier.t2ChipID else { return false }
        guard currentTask == nil, runTask == nil, !engine.isRunning,
              !isRestoreTaskActive else { return false }
        guard !ActiveOperationCoordinator.shared.isBusy else { return false }
        guard !processLease.hasUnknownTransaction() else { return false }
        // R11.31.20b（P1-3）：发送前必须有一次**新鲜成功**心跳，且目标观测未 stale。
        // 旧实现只在准备阶段依赖心跳，发送时会把上一拍成功快照当成当前事实；
        // 观测失败/过期 → 一律 fail-closed（不发送）。
        // R11.32A4：与其它启动门禁一致，使用模型配置的快照新鲜窗口
        // （生产默认 3s；合成夹具可放宽），而非硬编码 3s。
        guard latestHeartbeat.isFreshSuccess(
            atUptimeNs: DispatchTime.now().uptimeNanoseconds,
            maximumAgeNs: UInt64(maximumSnapshotAge * 1_000_000_000)) else {
            return false
        }
        guard !targetObservationIsStale else { return false }
        guard selectedTargetID == completed.target.id,
              let target = availableTargets.first(where: {
                $0.id == completed.target.id
              }),
              target.connectionGeneration == binding.connectionGeneration else {
            return false
        }
        // R11.31.20b（P1-3）：冻结端口上必须至少有一台观测设备，且**每一台**都
        // 必须有可解析、且等于冻结 canonicalECID 的真实 ECID。缺失/空/不一致
        // 一律拒绝——旧实现的 `continue` 会把「ECID 缺失」当成通过而误发。
        let portDevices = latestHeartbeat.devices.filter {
            $0.locationID == binding.locationID
        }
        guard !portDevices.isEmpty else { return false }
        for device in portDevices {
            guard let ecid = device.ecid, !ecid.isEmpty,
                  let identity = ECIDIdentity(hex: ecid),
                  identity.canonicalHex.caseInsensitiveCompare(
                    binding.canonicalECID) == .orderedSame else {
                return false
            }
        }
        return true
    }

    /// 单次发送自动重启请求；不重试。回执只写诚实文案。
    private func attemptAutoReboot(
        binding: FrozenRestorePortBinding,
        attemptID: UUID
    ) async {
        // P1-3：自动/手动互斥。发送在飞时新的自动触发不重发。
        guard !rebootSendInFlight else {
            pendingAutoRebootTask = nil
            return
        }
        guard autoRebootConjunctsHold(
            binding: binding, attemptID: attemptID) else {
            pendingAutoRebootTask = nil
            return
        }
        // 发送前重读偏好（自动路径）；手动路径由调用方显式触发。
        guard autoRebootPreferenceProvider?() == true else {
            pendingAutoRebootTask = nil
            return
        }
        let sender = rebootRequestSender
        pendingAutoRebootTask = nil
        rebootSendInFlight = true
        defer { rebootSendInFlight = false }
        let sent = await sender?(binding) ?? false
        rebootReceiptText = sent
            ? L10n.t("已发送重启请求（回执，请观察目标机是否开机）")
            : L10n.t("未发送重启请求：目标绑定或设备状态已变化。")
    }

    /// R11.31.20（B2/P1-2）：统一的 attempt 后冻结实现（标准恢复 / T2 在线共用）。
    private func makeFrozenPortBinding(
        target: RestoreTarget,
        attemptID: UUID,
        stablePortKey: String?
    ) -> FrozenRestorePortBinding? {
        guard let portBindingResolver, let stablePortKey,
              let triple = portBindingResolver(stablePortKey) else {
            return nil
        }
        return FrozenRestorePortBinding(
            attemptID: attemptID,
            controller: triple.controller,
            portNumber: triple.portNumber,
            rid: triple.rid,
            livePortID: "\(triple.controller):\(triple.portNumber)",
            locationID: target.locationID,
            canonicalECID: target.canonicalHex,
            connectionGeneration: target.connectionGeneration,
            stablePortKey: stablePortKey)
    }

    /// B2：界面「立即发送重启请求」入口。
    ///
    /// 与自动路径使用同一冻结绑定与同一全合取；只允许在最近一次权威成功后
    /// 手动触发，并且只发送一次（不重试）。
    func requestManualReboot() {
        guard let binding = lastCompletedFrozenBinding,
              let attemptID = lastCompletedTaskSnapshot?.attemptID else {
            rebootReceiptText = L10n.t(
                "未发送重启请求：没有可用的冻结端口绑定。")
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            // P1-3：自动/手动互斥。自动发送在飞时手动点击不重发，只写诚实回执。
            guard !self.rebootSendInFlight else {
                self.rebootReceiptText = L10n.t(
                    "重启请求发送中：本次点击不再重复发送。")
                return
            }
            guard self.autoRebootConjunctsHold(
                binding: binding, attemptID: attemptID) else {
                self.rebootReceiptText = L10n.t(
                    "未发送重启请求：目标绑定或设备状态已变化。")
                return
            }
            let sender = self.rebootRequestSender
            self.rebootSendInFlight = true
            defer { self.rebootSendInFlight = false }
            let sent = await sender?(binding) ?? false
            self.rebootReceiptText = sent
                ? L10n.t("已发送重启请求（回执，请观察目标机是否开机）")
                : L10n.t("未发送重启请求：目标绑定或设备状态已变化。")
        }
    }

    // MARK: - R11.32A5（Track 1）USB 通道绑定/解绑与晋级

    /// 绑定本次 attempt 到全应用唯一 USB 协调器（仅活动任务期间存在兜底定时器）。
    private func beginUSBChannelTracking(
        attemptID: UUID,
        canonicalECID: String?
    ) {
        guard let canonicalECID,
              ECIDIdentity(hex: canonicalECID) != nil else { return }
        USBLinkSpeedCenter.shared.startTracking(
            attemptID: attemptID, canonicalECID: canonicalECID)
    }

    /// 解绑（幂等）：最后一个活动任务结束后协调器立即停表。
    private func stopUSBChannelTracking(attemptID: UUID) {
        USBLinkSpeedCenter.shared.stopTracking(attemptID: attemptID)
    }

    /// 普通刷机收尾的唯一晋级入口（失败静默，绝不影响刷机结果）。
    private func considerUSBHighSpeedPromotion(
        task: RestoreTaskSnapshot,
        modelFamilyKey: ModelFamilyKey?,
        hardwareBindingKey: HardwareBindingKey
    ) {
        let chipID = hardwareBindingKey.chipID.flatMap { UInt32(exactly: $0) }
        let boardID = hardwareBindingKey.boardID.flatMap { UInt32(exactly: $0) }
        USBLinkSpeedCenter.shared.considerRestoreHistoryPromotion(
            attemptID: task.attemptID,
            isRevive: task.operation == .revive,
            outcome: task.outcome ?? .unknown,
            confirmationSource: task.confirmationSource,
            modelIdentifier: modelFamilyKey?.rawValue,
            cpid: chipID,
            bdid: boardID,
            productVersion: task.metadata?.productVersion,
            productBuild: task.metadata?.productBuild,
            durationSeconds: task.lifecycle.processWallDurationSeconds)
    }

    private func persistHistoryRecord(
        task: RestoreTaskSnapshot,
        classification: RestoreErrorClassification
    ) async {
        guard let attempt = activeAttempt,
              attempt.attemptID == task.attemptID else {
            return
        }
        let modelFamilyKey =
            ModelFamilyKey.resolve(identity: task.target.firmwareIdentity)
        let hardwareBindingKey =
            HardwareBindingKey.resolve(identity: task.target.firmwareIdentity)
        let hasCompleteCoreTiming =
            task.lifecycle.processLaunched != nil
            && task.lifecycle.firstRestoreActivity != nil
            && task.lifecycle.processExited != nil
            && task.lifecycle.bothStreamsEOF != nil
            && task.lifecycle.outcomeConfirmed != nil
        let verificationComplete =
            task.outcome == .success
            && hasCompleteCoreTiming
            && modelFamilyKey != nil
            && attempt.stablePortKey != nil
        // R11.32A5（Track 1）：落盘冻结的 USB 通道三字段（已净化；nil 未知）。
        let usbFields = USBLinkSpeedCenter.shared.historyFields(
            attemptID: task.attemptID)
        let record = RestoreHistoryRecord(
            taskID: task.id,
            attemptID: task.attemptID,
            operationType: task.operation == .revive ? .revive : .restore,
            deviceDisplayName: task.target.displayName,
            modelFamilyKey: modelFamilyKey,
            hardwareBindingKey: hardwareBindingKey,
            stablePortKey: attempt.stablePortKey,
            firmwareLibraryEntryID: attempt.firmwareLibraryEntryID,
            firmwareFileName: task.ipswURL.lastPathComponent,
            ipswIdentity: task.ipswIdentity,
            productVersion: task.metadata?.productVersion,
            productBuild: task.metadata?.productBuild,
            deviceECID: task.target.canonicalHex,
            lifecycle: task.lifecycle,
            outcome: task.outcome ?? .unknown,
            errorClassification: classification,
            exitCode: task.exitCode,
            terminationReason: task.terminationReason,
            cancellationRequested: task.cancellationRequested,
            sentSignals: task.sentSignals,
            failureSummary: task.failureText,
            rawPersistencePolicy: task.rawPersistencePolicy,
            rawEvidenceStatus: task.rawEvidenceStatus,
            rawArchive: task.rawArchive,
            rlmSessionID:
                task.rlmRawLogURL?
                    .deletingLastPathComponent()
                    .lastPathComponent,
            rlmStatus: task.rlmStatus,
            rlmOwnership: task.rlmOwnership,
            rlmFinalizedAt: task.rlmFinalizedAt,
            rlmDrainDurationSeconds: task.rlmDrainDurationSeconds,
            recordSource: .nativeV1703Verified,
            verificationComplete: verificationComplete,
            confirmationSource: task.confirmationSource,
            usbLinkSpeedText: usbFields.usbLinkSpeedText,
            usbTopologyText: usbFields.usbTopologyText,
            usedHighSpeedChannel: usbFields.usedHighSpeedChannel)
        do {
            try await historyStore.upsert(record)
            restoreHistoryMessage = "本次恢复已写入轻量历史。"
            historyUsageRecords =
                (try? await historyStore.firmwareUsageRecords()) ?? []
            if var completed = lastCompletedTaskSnapshot,
               completed.id == task.id {
                completed.attemptStage = .completed
                lastCompletedTaskSnapshot = completed
            }
            await refreshRestoreHistoryStatistics()
            // R11.32A5（Track 1）：只在真实抹盘 Restore + 明确设备成功终态
            // + 本 attempt 绑定 ≥5Gb/s 样本时幂等晋级；失败静默。
            considerUSBHighSpeedPromotion(
                task: task,
                modelFamilyKey: modelFamilyKey,
                hardwareBindingKey: hardwareBindingKey)
        } catch {
            restoreHistoryMessage =
                "轻量历史写入失败；cfgutil 终态不受影响。"
        }
    }

    private func scheduleRLMFinalization(
        attemptID: UUID,
        taskID: UUID
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let finalization = await self.rlmCoordinator.finalization(
                taskID: attemptID,
                timeout: 45)
            guard let finalization else { return }
            if var task = self.lastCompletedTaskSnapshot,
               task.id == taskID {
                task.rlmOwnership = finalization.ownership
                task.rlmFinalizedAt = finalization.finalizedAt
                task.rlmDrainDurationSeconds =
                    finalization.drainDurationSeconds
                task.lifecycle.rlmFinalized = finalization.finalizedAt
                self.lastCompletedTaskSnapshot = task
            }
            do {
                if let sessionID = finalization.rawLogURL?
                    .deletingLastPathComponent()
                    .lastPathComponent {
                    try await RestoreLogRetentionStore.shared
                        .resolveOwnedSessionFinalization(
                            sessionID: sessionID,
                            taskID: attemptID,
                            finalized:
                                finalization.disposition
                                    == .finalizedOwnedSession)
                }
                try await self.historyStore.updateRLMFinalization(
                    attemptID: attemptID,
                    finalizedAt: finalization.finalizedAt,
                    drainDurationSeconds:
                        finalization.drainDurationSeconds,
                    disposition: finalization.disposition,
                    reason: finalization.reason)
            } catch {
                self.restoreHistoryMessage =
                    "RLM 收尾摘要未能更新历史；会话与 Restore 终态未改变。"
            }
        }
    }

    private func refreshRestoreHistoryStatistics() async {
        guard let target = selectedTarget,
              let modelFamilyKey =
                ModelFamilyKey.resolve(identity: target.firmwareIdentity) else {
            restoreHistoryStatistics = .empty
            return
        }
        let build = firmwareMetadata?.productBuild
        do {
            let statistics = try await historyStore.statistics(
                modelFamilyKey: modelFamilyKey,
                productBuild: build)
            guard selectedTarget?.firmwareIdentity == target.firmwareIdentity,
                  firmwareMetadata?.productBuild == build else {
                return
            }
            restoreHistoryStatistics = statistics
        } catch {
            restoreHistoryStatistics = .empty
        }
    }

    private func scheduleHistoryStatisticsRefresh() {
        Task { @MainActor [weak self] in
            await self?.refreshRestoreHistoryStatistics()
        }
    }

    private func scheduleSecondaryCancellationGrace(attemptID: UUID) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(
                nanoseconds: UInt64(
                    self.cancellationGraceDelay * 1_000_000_000))
            guard self.secondaryAttemptID == attemptID else { return }
            self.secondaryTask?.cancellationGraceExpired = true
            self.message = L10n.t("次任务仍未退出，可使用强制结束。")
        }
    }

    private func scheduleCancellationGrace(attemptID: UUID) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(
                nanoseconds: UInt64(
                    self.cancellationGraceDelay * 1_000_000_000))
            guard self.isCurrentAttempt(attemptID),
                  self.engine.isRunning else {
                return
            }
            self.currentTask?.cancellationGraceExpired = true
            self.message = "已发送取消信号，cfgutil 进程仍在等待系统响应。"
        }
    }

    private func ingestHeartbeat(
        _ snapshot: DeviceControlModel.ObservationHeartbeatSnapshot
    ) {
        latestHeartbeat = snapshot
        // P2-3：心跳兜底重读（节流，避免每次 1Hz 观测都扫进程表）。
        heartbeatResyncCounter &+= 1
        if heartbeatResyncCounter % 10 == 0 {
            resyncUnknownTransactionLatch()
        }
        switch snapshot.observationResult {
        case .pending:
            if targetObservationIsStale { targetObservationIsStale = false }
            reconcileTargets([])
        case .failed:
            // A1：保留 lastKnownTargets 并标记 stale；禁止 reconcileTargets([])。
            // 恢复启动仍由 isFreshSuccess 对 .failed 拒绝，安全门禁绝不放宽。
            if !allAvailableTargets.isEmpty, !targetObservationIsStale {
                targetObservationIsStale = true
            }
        case .successChanged, .successUnchanged:
            if targetObservationIsStale { targetObservationIsStale = false }
            let targets = RestoreSnapshotInspector.targets(
                from: snapshot.devices,
                portKeyResolver: portKeyResolver,
                portDisplayNameResolver: portDisplayNameResolver)
            reconcileTargets(targets)
        }
    }

    private func reconcileTargets(_ targets: [RestoreTarget]) {
        let sortedTargets = targets.sorted {
            if $0.canonicalHex != $1.canonicalHex {
                return $0.canonicalHex < $1.canonicalHex
            }
            return ($0.portKey ?? "") < ($1.portKey ?? "")
        }
        // P0: the 1 Hz observation must not publish an equal array every tick.
        if allAvailableTargets != sortedTargets {
            allAvailableTargets = sortedTargets
        }
        // R11.32A8（P0）：心跳内对齐草稿代际 / 清理同口换机残留草稿。
        // 红线：代际一致时零 `fileUnchangedOnDisk()`、零 `@Published` 重发，
        // 先做轻量比较（ECID / generation）再决定是否动作。
        synchronizeFirmwareDraftsWithOnlineTargets()
        let browsePorts = Dictionary(
            grouping: allAvailableTargets.compactMap { target -> RestoreBrowsePort? in
                guard let key = target.portKey else { return nil }
                return RestoreBrowsePort(
                    key: key,
                    displayName: target.portDisplayName)
            },
            by: \.key)
            .compactMap { $0.value.first }
            .sorted {
                if $0.displayName != $1.displayName {
                    return $0.displayName.localizedStandardCompare($1.displayName)
                        == .orderedAscending
                }
                return $0.key < $1.key
            }
        if availableBrowsePorts != browsePorts {
            availableBrowsePorts = browsePorts
        }

        if let browsePortScope,
           !availableBrowsePorts.contains(where: { $0.key == browsePortScope }) {
            self.browsePortScope = nil
        }

        let signature = allAvailableTargets.map {
            [
                $0.canonicalHex,
                String(describing: $0.mode),
                $0.locationID,
                String($0.connectionGeneration),
                $0.portKey ?? "",
                $0.productType ?? "",
                $0.machineIdentifier ?? "",
                $0.deviceClass ?? "",
                $0.boardID.map(String.init) ?? "",
                $0.chipID.map(String.init) ?? "",
                $0.identityProvenance.rawValue,
                $0.displayName
            ].joined(separator: "|")
        }.joined(separator: "\n")

        if signature != targetSignature {
            targetSignature = signature
            applyTargetProjection()
        } else if isRestoreTaskActive {
            applyTargetProjection()
        }
    }

    private func applyTargetProjection() {
        let projected: [RestoreTarget]
        if let browsePortScope {
            projected = allAvailableTargets.filter {
                $0.portKey == browsePortScope
            }
        } else {
            projected = allAvailableTargets
        }
        if availableTargets != projected {
            availableTargets = projected
        }

        guard !isRestoreTaskActive else { return }
        if let selectedTargetID,
           !projected.contains(where: { $0.id == selectedTargetID }) {
            self.selectedTargetID = nil
        }
        if let automatic = RestoreTargetAutoSelection.autoSelectedID(
            in: projected,
            currentlySelected: selectedTargetID) {
            selectedTargetID = automatic
        }
        if selectedTargetID == nil {
            lockedTarget = nil
        }
        recomputeCompatibility()
        applyAutomaticRecommendation()
    }

    private func clearPendingRestoreSelection() {
        guard !isRestoreTaskActive else { return }
        hasUserRestorePreparationContext = false
        selectedTargetID = nil
        lockedTarget = nil
        firmwareURL = nil
        firmwareMetadata = nil
        firmwareFileIdentity = nil
        buildManifestSHA256 = ""
        firmwareSHA256 = ""
        firmwareValidity = .unverified
        firmwareLibraryEntryID = nil
        firmwareSelectionSource = .none
        recommendedFirmware = nil
        firmwarePreferenceIssue = ""
        hardwareCompatibility = Self.defaultCompatibility
        currentTask = nil
        restoreHistoryStatistics = .empty
        rawSaveSelectionExplicit = false
        rawSaveRequestedThisRun =
            rawPersistenceDefaultsProvider().autoSaveDefault
        errorMessage = ""
        message = ""
    }

    private func applyFirmwareEntry(
        _ entry: FirmwareLibraryEntry,
        selectionSource: FirmwareSelectionSource
    ) {
        firmwareURL = entry.url
        firmwareMetadata = entry.metadata
        firmwareValidity = entry.validity
        firmwareFileIdentity = entry.fileIdentity
        buildManifestSHA256 =
            entry.fileIdentity?.buildManifestSHA256 ?? ""
        firmwareSHA256 = entry.wholeFileSHA256 ?? ""
        firmwareLibraryEntryID = entry.id
        firmwareSelectionSource = selectionSource
        errorMessage = entry.errorMessage ?? ""
        recomputeCompatibility()
        scheduleHistoryStatisticsRefresh()
        if selectionSource == .userManualSelected {
            // 手动选中兼容固件后，失效默认的红框必须立即消失（实机复现项）。
            firmwarePreferenceIssue = ""
            firmwarePreferenceIssueScope = .none
            recordManualFirmwareSelection(FirmwareReference(entry: entry))
            recomputeFirmwarePreferenceIssue()
        }
        // R11.31.20（B1）：平台冲突必须在手动选择后仍然可见，绝不被上面的
        // 「清除失效默认红框」覆盖。
        if let target = selectedTarget {
            applyFirmwarePlatformRejectionFilter(
                target: target, metadata: firmwareMetadata)
        }
    }

    private func applyFirmwareResult(
        url: URL,
        result: IPSWMetadataReadResult,
        selectionSource: FirmwareSelectionSource,
        entryID: UUID?
    ) {
        let identity = normalizedIdentity(url: url, result: result)
        firmwareURL = url
        firmwareMetadata = result.metadata
        firmwareValidity = result.validity
        firmwareFileIdentity = identity
        buildManifestSHA256 =
            identity?.buildManifestSHA256
                ?? result.buildManifestSHA256
        firmwareSHA256 = result.wholeFileSHA256 ?? ""
        firmwareLibraryEntryID = entryID
        firmwareSelectionSource = selectionSource
        errorMessage = result.error ?? ""
        recomputeCompatibility()
        scheduleHistoryStatisticsRefresh()
        if selectionSource == .userManualSelected {
            let referenceID = entryID
                ?? identity.map {
                    FirmwareReference.syntheticEntryID(identity: $0)
                }
            if let referenceID {
            recordManualFirmwareSelection(
                FirmwareReference(
                    entryID: referenceID,
                    url: url,
                    fileIdentity: identity,
                    metadata: result.metadata))
            }
        }
        // R11.31.20（B1）：平台冲突同样在手动选文件路径上生效。
        if let target = selectedTarget {
            applyFirmwarePlatformRejectionFilter(
                target: target, metadata: firmwareMetadata)
        }
    }

    private func recordManualFirmwareSelection(
        _ reference: FirmwareReference
    ) {
        guard let firmwarePreferences else { return }
        let persisted = firmwarePreferences.recordSelection(
            reference,
            modelFamilyKey: selectedTarget.flatMap {
                ModelFamilyKey.resolve(identity: $0.firmwareIdentity)
            })
        if !persisted {
            firmwarePreferenceIssue =
                firmwarePreferences.loadError
                ?? "上次选择未能保存。"
        }
    }

    private func normalizedIdentity(
        url: URL,
        result: IPSWMetadataReadResult
    ) -> IPSWFileIdentity? {
        if let identity = result.fileIdentity {
            return identity
        }
        return try? IPSWMetadataReader.fileIdentity(
            url: url,
            buildManifestSHA256: result.buildManifestSHA256)
    }

    private func applyAutomaticRecommendation() {
        guard !isRestoreTaskActive,
              !suppressAutomaticRecommendation else {
            return
        }
        guard let target = selectedTarget else {
            recommendedFirmware = nil
            firmwarePreferenceIssue = ""
            return
        }
        let candidates = firmwareLibraryEntries
            .filter(\.isRestoreEligible)
            .map { entry in
            let compatibility = entry.metadata.map {
                IPSWCompatibilityEvaluator.evaluate(
                    metadata: $0,
                    target: RestoreTargetIdentity(
                        productType: target.productType,
                        deviceClass: target.deviceClass,
                        boardID: target.boardID,
                        chipID: target.chipID))
            } ?? HardwareCompatibility(
                status: .unverified,
                message: "固件缺少可用 BuildManifest。")
            return FirmwareRecommendationCandidate(
                entry: entry,
                compatibility: compatibility)
        }
        let modelFamilyKey = ModelFamilyKey.resolve(identity: target.firmwareIdentity)
        let providerModelDefaultCandidateID = modelFamilyKey.flatMap {
            modelDefaultCandidateIDProvider($0)
        }
        let providerGlobalDefaultCandidateID =
            globalDefaultCandidateIDProvider()
        let modelDefaultReference = modelFamilyKey.flatMap {
            firmwarePreferences?.modelDefault(for: $0)
        }
        let globalDefaultReference = firmwarePreferences?.globalDefault

        var preferenceIssue = ""
        var modelDefaultCandidateID = providerModelDefaultCandidateID
        let modelDefaultIsConfigured =
            modelDefaultReference != nil
                || providerModelDefaultCandidateID != nil
        if let modelDefaultReference {
            let resolved = resolvedDefaultCandidate(
                modelDefaultReference,
                target: target,
                label: "当前机型默认固件")
            if let candidateID = resolved.candidateID {
                modelDefaultCandidateID = candidateID
            } else {
                modelDefaultCandidateID = nil
                preferenceIssue = resolved.issue
                    ?? "当前机型默认固件不可用。"
            }
        }

        var globalDefaultCandidateID =
            providerGlobalDefaultCandidateID
        let globalDefaultIsConfigured =
            globalDefaultReference != nil
                || providerGlobalDefaultCandidateID != nil
        if let globalDefaultReference {
            let resolved = resolvedDefaultCandidate(
                globalDefaultReference,
                target: target,
                label: "全局默认固件")
            if let candidateID = resolved.candidateID {
                globalDefaultCandidateID = candidateID
            } else {
                globalDefaultCandidateID = nil
                if preferenceIssue.isEmpty {
                    preferenceIssue = resolved.issue
                        ?? "全局默认固件不可用。"
                }
            }
        }

        var recentUsedCandidateIDs: [UUID] = []
        if let modelFamilyKey {
            let recentUses =
                firmwarePreferences?.recentUses(
                    matching: modelFamilyKey) ?? []
            for use in recentUses {
                guard let resolution =
                        resolveFirmwareReference(use.reference),
                      resolution.isUsable,
                      let entry = resolution.entry else {
                    continue
                }
                if !recentUsedCandidateIDs.contains(entry.id) {
                    recentUsedCandidateIDs.append(entry.id)
                }
            }
            let successfulHistory = (
                historyUsageRecords + recentSuccessfulUsesProvider())
                .filter {
                    $0.modelFamilyKey == modelFamilyKey
                        && $0.outcome == .success
                        && $0.source == .nativeV1703Verified
                        && $0.verificationComplete
                }
                .sorted { $0.occurredAt > $1.occurredAt }
            for use in successfulHistory
            where !recentUsedCandidateIDs.contains(use.candidateID) {
                recentUsedCandidateIDs.append(use.candidateID)
            }
        }

        let lastSelectedCandidateID: UUID?
        if let modelFamilyKey,
           let lastSelected = firmwarePreferences?.lastSelected,
           lastSelected.modelFamilyKey == modelFamilyKey,
           let resolution =
                resolveFirmwareReference(lastSelected.reference),
           resolution.isUsable,
           let entry = resolution.entry {
            lastSelectedCandidateID = entry.id
        } else {
            lastSelectedCandidateID = nil
        }

        let request = FirmwareRecommendationRequest(
            target: target.firmwareIdentity,
            candidates: candidates,
            recentSuccessfulUses:
                historyUsageRecords + recentSuccessfulUsesProvider(),
            recentUsedCandidateIDs: recentUsedCandidateIDs,
            lastSelectedCandidateID: lastSelectedCandidateID,
            modelDefaultCandidateID: modelDefaultCandidateID,
            modelDefaultIsConfigured: modelDefaultIsConfigured,
            globalDefaultCandidateID: globalDefaultCandidateID,
            globalDefaultIsConfigured: globalDefaultIsConfigured,
            manualCandidateID:
                firmwareSelectionSource == .userManualSelected
                    ? firmwareLibraryEntryID
                    : nil)
        let recommendation = recommendationEngine.recommend(request)
        recommendedFirmware = recommendation
        // 失效默认只是"没有可用默认"的提示：一旦用户已手动选中有效固件
        // （或固件库选中后可用），它就不再成立，必须立即消失。
        let manualSelectionIsValid = firmwareSelectionSource == .userManualSelected
            && firmwareValidity == .valid
            && firmwareURL != nil
        firmwarePreferenceIssue = RestorePreferenceIssuePolicy.visibleIssue(
            computedIssue: preferenceIssue,
            manualSelectionIsValid: manualSelectionIsValid)

        guard firmwareSelectionSource != .userManualSelected,
              let recommendation else {
            if firmwareSelectionSource != .userManualSelected {
                firmwareURL = nil
                firmwareMetadata = nil
                firmwareFileIdentity = nil
                buildManifestSHA256 = ""
                firmwareSHA256 = ""
                firmwareValidity = .unverified
                firmwareLibraryEntryID = nil
                hardwareCompatibility = Self.defaultCompatibility
            }
            return
        }
        guard recommendation.selectionSource
                == FirmwareSelectionSource.systemRecommended else {
            return
        }
        applyFirmwareEntry(
            recommendation.candidate.entry,
            selectionSource: .systemRecommended)
    }

    private func resolvedDefaultCandidate(
        _ reference: FirmwareReference,
        target: RestoreTarget,
        label: String
    ) -> (candidateID: UUID?, issue: String?) {
        let resolution = resolveFirmwareReference(reference)
        guard let resolution,
              resolution.isUsable,
              let entry = resolution.entry else {
            return (
                nil,
                resolution?.message
                    ?? "\(label)当前不可用。")
        }
        guard let metadata = entry.metadata else {
            return (nil, "\(label)缺少可验证的 BuildManifest。")
        }
        let compatibility = IPSWCompatibilityEvaluator.evaluate(
            metadata: metadata,
            target: RestoreTargetIdentity(
                productType: target.productType,
                deviceClass: target.deviceClass,
                boardID: target.boardID,
                chipID: target.chipID))
        guard compatibility.status != .incompatible else {
            return (
                nil,
                "\(label)与当前设备不兼容：\(compatibility.message)")
        }
        return (entry.id, nil)
    }

    private func libraryMessage(for result: FirmwareLibraryScanResult) -> String {
        var parts = [
            "已发现 \(result.discoveredCount) 个 IPSW，其中 \(result.indexedCount) 个有效。"
        ]
        if result.invalidCount > 0 {
            parts.append("\(result.invalidCount) 个无效或无法解析。")
        }
        if result.unreadableCount > 0 {
            parts.append("\(result.unreadableCount) 个当前不可读取。")
        }
        if result.cloudNotDownloadedCount > 0 {
            parts.append(
                "\(result.cloudNotDownloadedCount) 个 iCloud 文件尚未下载。")
        }
        if result.unreadableDirectoryCount > 0 {
            parts.append(
                "\(result.unreadableDirectoryCount) 个子目录无法读取。")
        }
        if result.attributeReadFailureCount > 0 {
            parts.append(
                "\(result.attributeReadFailureCount) 个目录项属性无法读取。")
        }
        if result.scanLimitReached {
            parts.append(
                "扫描达到安全深度、条目或固件数量上限；未扫描到的旧索引不会标记为丢失。")
        } else if result.scanIncomplete
                    && result.unreadableDirectoryCount == 0
                    && result.attributeReadFailureCount == 0 {
            parts.append("扫描不完整；未扫描到的旧索引不会标记为丢失。")
        }
        if !result.relocatedEntryIDs.isEmpty {
            parts.append("唯一重定位 \(result.relocatedEntryIDs.count) 个。")
        }
        if !result.ambiguousEntryIDs.isEmpty {
            parts.append(
                "\(result.ambiguousEntryIDs.count) 个索引存在多候选重定位，需人工确认。")
        }
        return parts.joined(separator: " ")
    }

    private static var defaultCompatibility: HardwareCompatibility {
        HardwareCompatibility(
            status: .unverified,
            message: "请选择目标设备和本地 IPSW。")
    }

    private func recomputeCompatibility() {
        guard let metadata = firmwareMetadata,
              let target = selectedTarget else {
            hardwareCompatibility = Self.defaultCompatibility
            return
        }
        hardwareCompatibility = IPSWCompatibilityEvaluator.evaluate(
            metadata: metadata,
            target: RestoreTargetIdentity(
                productType: target.productType,
                deviceClass: target.deviceClass,
                boardID: target.boardID,
                chipID: target.chipID))
        applyFirmwarePlatformRejectionFilter(target: target, metadata: metadata)
    }

    /// R11.31.20（B1）：平台冲突的模型层过滤器。
    ///
    /// 唯一硬事实来源：`FirmwarePlatformClassifier` + `RestoreTarget` 身份。
    /// 命中即写入 `.incompatible`，并把具体中文原因同时写入 `errorMessage` /
    /// `firmwarePreferenceIssue`，保证界面可见且 `canStartRestore` 必然为 false。
    func firmwarePlatformRejection(
        for target: RestoreTarget,
        metadata: IPSWMetadata?,
        url: URL
    ) -> String? {
        guard let metadata else { return nil }
        let firmwarePlatform = FirmwarePlatformClassifier.classify(
            metadata: metadata, url: url)
        guard firmwarePlatform != .unknownPlatform else { return nil }
        let identity = RestoreTargetIdentity(
            productType: target.productType,
            deviceClass: target.deviceClass,
            boardID: target.boardID,
            chipID: target.chipID)
        guard let targetPlatform = IPSWCompatibilityEvaluator.targetPlatform(
            for: identity) else { return nil }
        if targetPlatform == firmwarePlatform { return nil }
        switch (targetPlatform, firmwarePlatform) {
        case (.t2IntelMac, .appleSiliconMac):
            return L10n.t("T2 Intel 设备不能使用 Apple Silicon（UniversalMac）固件。")
        case (.appleSiliconMac, .t2IntelMac):
            return L10n.t("Apple Silicon 设备不能使用 T2（iBridge）固件。")
        default:
            return L10n.t("固件平台与目标设备平台不一致，已禁止启动。")
        }
    }

    /// 统一过滤器：命中平台冲突时把兼容性降为 `.incompatible` 并给出原因。
    @discardableResult
    private func applyFirmwarePlatformRejectionFilter(
        target: RestoreTarget,
        metadata: IPSWMetadata?
    ) -> String? {
        guard let metadata,
              let url = firmwareURL,
              let rejection = firmwarePlatformRejection(
                for: target, metadata: metadata, url: url) else { return nil }
        hardwareCompatibility = HardwareCompatibility(
            status: .incompatible,
            message: rejection)
        firmwarePreferenceIssue = rejection
        return rejection
    }

    nonisolated private static func sha256(ofFileAt url: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        process.arguments = ["-a", "256", url.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8),
              let hash = text.split(whereSeparator: \.isWhitespace).first else {
            throw CocoaError(.fileReadUnknown)
        }
        return String(hash)
    }
}


/// R11.32A4：批量废纸篓后台任务的错误承载（首个错误回传主线程）。
final class FirmwareBatchTrashErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?

    var error: Error? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func record(_ error: Error) {
        lock.lock()
        if stored == nil { stored = error }
        lock.unlock()
    }
}


/// R11.32A4（GPT #7）：第二台（B）启动前异步 IPSW 复核的成对快照。
///
/// 全部字段都在主线程从 @MainActor 状态采样；后台任务（BuildManifest 重读）
/// 不读取任何 `@MainActor` 属性，返回后再比对 before/after 两份快照。
struct SecondaryIPSWAdmissionFingerprint: Equatable, Sendable {
    let primaryAttemptID: UUID
    let primaryStageRaw: String
    let primaryTargetECID: String
    let primaryRLMOwnershipRaw: String
    let primaryRLMStatusRaw: String
    let primaryRLMRawLogPath: String?
    let targetID: String
    let targetECID: String
    let targetPortKey: String?
    let targetConnectionGeneration: UInt64
    let operationRaw: String
    let draftIPSWPath: String
    let draftFileIdentity: IPSWFileIdentity?
    let draftManifest: String
    let draftFileUnchanged: Bool
}

/// R11.32A4（GPT #7）：B 机 IPSW 复核的两段式实现。
///
/// - `readOffMain`：后台只做纯 I/O（BuildManifest 重读）；
/// - `rejectionReason`：回主线程后的完整复核（纯函数，可离线单测）。
///   全部通过返回 nil；任一项不符返回中文拒绝原因（fail-closed）。
enum SecondaryIPSWAdmission {
    /// 后台重读 IPSW 元数据。失败返回 nil（调用方按「无法重新读取」拒绝）。
    static func readOffMain(
        reader: @escaping (URL) throws -> IPSWMetadataReadResult,
        url: URL
    ) async -> IPSWMetadataReadResult? {
        await Task.detached(priority: .utility) {
            try? reader(url)
        }.value
    }

    /// 异步窗口后的完整复核。
    static func rejectionReason(
        before: SecondaryIPSWAdmissionFingerprint,
        after: SecondaryIPSWAdmissionFingerprint,
        reread: IPSWMetadataReadResult?
    ) -> String? {
        // 1) 异步窗口内 A/B/草稿/操作类型的成对身份必须完全不变。
        guard before == after else {
            return L10n.t(
                "异步校验期间第一台任务阶段/RLM、第二台目标/端口/连接代次、操作类型或固件草稿已变化，已拒绝启动第二台。")
        }
        // 2) 冻结身份必须自带有效 BuildManifest。
        guard !before.draftManifest.isEmpty else {
            return L10n.t("第二台缺少有效的 BuildManifest 身份，已拒绝启动。")
        }
        // 3) 后台重读必须成功且内容有效。
        guard let reread else {
            return L10n.t("第二台的 IPSW 无法重新读取，已拒绝启动。")
        }
        guard reread.validity == .valid, reread.metadata != nil else {
            return L10n.t("第二台的 IPSW 当前内容无效，已拒绝启动。")
        }
        guard let actual = reread.fileIdentity else {
            return L10n.t("第二台当前 IPSW 缺少文件身份，已拒绝启动。")
        }
        // 4) 重读到的 BuildManifest 必须与冻结草稿一致。
        let currentManifest = reread.buildManifestSHA256
        guard !currentManifest.isEmpty,
              currentManifest == before.draftManifest,
              actual.buildManifestSHA256 == before.draftManifest else {
            return L10n.t("第二台的 IPSW 文件身份或 BuildManifest 已变化，已拒绝启动。")
        }
        // 5) 完整文件身份（路径/大小/inode/mtime/BuildManifest）必须与冻结草稿一致。
        guard let expected = before.draftFileIdentity, actual == expected else {
            return L10n.t("第二台的 IPSW 文件身份或 BuildManifest 已变化，已拒绝启动。")
        }
        return nil
    }
}
