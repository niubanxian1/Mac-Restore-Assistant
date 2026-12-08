import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// R11.31.3（P2-2）：完整重扫结果的三态语义。
///
/// 「扫描完成」= 成功，「重新扫描失败」= 失败，刷机中避让 = 延后；
/// 失败绝不因为历史文案而落到成功分支。
enum FirmwareRescanSeverity: Equatable, Sendable {
    case success
    case failure
    case deferred

    static func resolve(
        outcome: FirmwareRescanOutcome?
    ) -> FirmwareRescanSeverity? {
        guard let outcome else { return nil }
        return resolve(
            summary: outcome.summary,
            skippedForRestore: outcome.skippedForRestore)
    }

    static func resolve(
        summary: String?,
        skippedForRestore: Bool = false
    ) -> FirmwareRescanSeverity? {
        let text = summary?.trimmingCharacters(
            in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { return nil }
        if skippedForRestore || text.contains("延后") { return .deferred }
        if text.contains("失败") || text.contains("错误") { return .failure }
        return .success
    }
}

/// R11.31.3（P2-2）：三态摘要的统一配色：成功绿 / 失败红 / 延后橙灰。
enum FirmwareRescanSummaryPalette {
    static func color(
        for severity: FirmwareRescanSeverity,
        visual: MRAVisualTokens
    ) -> Color {
        switch severity {
        case .success: return visual.stateSuccess
        case .failure: return visual.stateError
        case .deferred: return Color.orange.opacity(0.72)
        }
    }
}

/// R11.31.3（P2-2）：重扫完成反馈的展示模型（本地 @State 捕获后渲染）。
struct FirmwareRescanFeedback: Equatable, Sendable {
    let summary: String
    let severity: FirmwareRescanSeverity
}

/// R11.31.3（P1-4）：预热记录的异步快照加载器。
///
/// 渲染期只读发布好的纯内存索引（`indexedIPSWPaths`）与 `@State` 快照；
/// 真正的预热记录查询只发生在 `.task` / `.onChange` 驱动的
/// 异步刷新里。reader 可注入，测试不需要真实缓存目录。
@MainActor
enum PrewarmRecordSnapshotLoader {
    static func load(
        ipswURL: URL,
        reader: @MainActor (URL) -> PrewarmBundleRecord?
    ) async -> PrewarmBundleRecord? {
        await Task.yield()
        guard !Task.isCancelled else { return nil }
        return reader(ipswURL)
    }
}

/// R11.31.8（D8.1）：固件行预热状态的可见结论。
///
/// 纯值投影：只消费发布到内存的记录/校验结果与固件版本，渲染期零系统调用。
/// 状态只允许来自冻结契约 `PrewarmVerificationState.from(record:)`：
/// - `directoryRestoreVerified == true` → 目录恢复可用；
/// - `nil`（历史缓存尚未重新验证）→ **待验证**，绝不显示“已验证”；
/// - `false` / 拒绝原因 → 仅官方 cfgutil，原因来自
///   `directoryRestoreRejectionReason`（契约 `detailText`）；
/// - 无记录 → 未预热；
/// - `integrityVerified == false` 等既有失败态保留。
struct FirmwarePrewarmRowStatus: Equatable {
    enum Kind: Equatable, Sendable {
        case directoryRestoreReady
        case pendingVerification
        case officialOnly
        case failure
        case unsupported
        case idle
    }

    let kind: Kind
    let title: String
    let reason: String?

    var isFailure: Bool {
        kind == .failure || kind == .unsupported
    }

    /// 缓存记录存在、可展示释放入口。
    var hasUsableRecord: Bool {
        switch kind {
        case .directoryRestoreReady, .pendingVerification, .officialOnly:
            return true
        case .failure, .unsupported, .idle:
            return false
        }
    }

    static func make(
        record: PrewarmBundleRecord?,
        productVersion: String?,
        integrityVerified: Bool? = nil,
        prewarmError: String? = nil,
        eligibilityReason: String? = nil
    ) -> FirmwarePrewarmRowStatus {
        if let record {
            let verification = PrewarmVerificationState.from(record: record)
            switch verification {
            case .verified:
                return FirmwarePrewarmRowStatus(
                    kind: .directoryRestoreReady,
                    // 与 `PrewarmVerificationState.verified.titleText` 完全一致；
                    // 保留既有 L10n 键，避免破坏 R10 的行内徽标本契约。
                    title: L10n.t("已预热") + " · 目录恢复可用",
                    reason: verification.detailText)
            case .rejected:
                return FirmwarePrewarmRowStatus(
                    kind: .officialOnly,
                    title: verification.titleText,
                    reason: verification.detailText)
            case .pendingVerification:
                if integrityVerified == false {
                    return FirmwarePrewarmRowStatus(
                        kind: .failure,
                        title: L10n.t("校验失败"),
                        reason: "缓存内容与记录不一致，请释放后重新预热。")
                }
                let directoryStatus = PrewarmCompatibility.directoryRestoreStatus(
                    productVersion: productVersion)
                guard directoryStatus.allowsDirectoryRestore else {
                    // 版本本身不允许目录恢复：保留既有“仅官方”结论与版本原因，
                    // 不得用“待验证”掩盖版本不兼容。
                    return FirmwarePrewarmRowStatus(
                        kind: .officialOnly,
                        title: "已缓存 · 仅官方 cfgutil",
                        reason: reasonText(directoryStatus)
                            ?? verification.detailText)
                }
                return FirmwarePrewarmRowStatus(
                    kind: .pendingVerification,
                    title: verification.titleText,
                    reason: verification.detailText)
            case .notCached:
                return FirmwarePrewarmRowStatus(
                    kind: .idle, title: "未预热", reason: nil)
            }
        }
        if let prewarmError, !prewarmError.isEmpty {
            return FirmwarePrewarmRowStatus(
                kind: .failure,
                title: L10n.t("预热失败"),
                reason: prewarmError)
        }
        if let eligibilityReason, !eligibilityReason.isEmpty {
            return FirmwarePrewarmRowStatus(
                kind: .unsupported,
                title: "不支持预热",
                reason: eligibilityReason)
        }
        return FirmwarePrewarmRowStatus(
            kind: .idle, title: "未预热", reason: nil)
    }

    static func reasonText(_ status: PrewarmCompatibilityStatus) -> String? {
        switch status {
        case .supported:
            return nil
        case .requiresStructureValidation(let reason):
            return reason
        case .unsupported(let reason):
            return reason
        case .unknown(let reason):
            return reason
        }
    }
}

/// R11.31.7（P1-4）：固件行预热快照刷新令牌。
///
/// `(bundleKey, directoryRestoreVerified, generation)` 任一项变化都必须重载行快照；
/// generation 由行内计数器在记录表变化时推进，避免复用陈旧缓存。
struct FirmwarePrewarmRowSnapshotKey: Equatable {
    let bundleKey: String
    let directoryRestoreVerified: Bool
    let generation: Int

    init(
        bundleKey: String,
        directoryRestoreVerified: Bool,
        generation: Int
    ) {
        self.bundleKey = bundleKey
        self.directoryRestoreVerified = directoryRestoreVerified
        self.generation = generation
    }

    init(record: PrewarmBundleRecord?, generation: Int) {
        self.init(
            bundleKey: record?.bundleKey ?? "",
            directoryRestoreVerified: record?.directoryRestoreVerified == true,
            generation: generation)
    }
}

/// R11.31.7（P1-4）：不适用预热时的可见原因（替代 `Color.clear` 隐藏）。
enum FirmwarePrewarmAvailabilityReason {
    static func make(
        targetIsT2: Bool,
        isRestoreEligible: Bool,
        compatibility: HardwareCompatibilityStatus,
        fileName: String
    ) -> String? {
        if targetIsT2 {
            return "T2 固件走官方 cfgutil，不使用预热通道。"
        }
        if !isRestoreEligible {
            return "固件不可用或未通过校验，暂不能预热。"
        }
        if compatibility == .incompatible {
            return "固件与当前目标不兼容，不能预热。"
        }
        let url = URL(fileURLWithPath: fileName)
        guard fileName.hasPrefix("UniversalMac_"),
              url.pathExtension.lowercased() == "ipsw" else {
            return "不是可预热的 Universal Mac IPSW。"
        }
        return nil
    }
}

/// R11.31.7（P1-4）：同 `bundleKey` 并发完整性校验去重。
///
/// 多个固件行可能在同一时刻请求同一 bundleKey 的校验：这里共享同一在途
/// `Task`，只执行一次真实校验；调用方（SwiftUI `.task`）取消/离页时立即
/// 返回 nil，不再回写 UI 状态。
@MainActor
final class PrewarmIntegrityVerificationCoordinator {
    static let shared = PrewarmIntegrityVerificationCoordinator()

    typealias Operation = @MainActor (String) async -> Bool

    private struct Entry {
        let id: UUID
        let task: Task<Bool, Never>
    }

    private var inFlight: [String: Entry] = [:]

    /// 测试观测：当前仍在途的 bundleKey。
    var inFlightBundleKeys: Set<String> { Set(inFlight.keys) }

    func verify(
        bundleKey: String,
        operation: @escaping Operation
    ) async -> Bool? {
        guard !Task.isCancelled else { return nil }
        let entry: Entry
        if let existing = inFlight[bundleKey] {
            entry = existing
        } else {
            let entryID = UUID()
            // 共享任务完成后才清去重表：即使首个等待者已取消/离页，
            // 后续行仍能命中同一在途校验，不会重复启动真实校验。
            let task = Task<Bool, Never> { [weak self] in
                let value = await operation(bundleKey)
                await self?.clearInFlight(bundleKey: bundleKey, id: entryID)
                return value
            }
            let created = Entry(id: entryID, task: task)
            entry = created
            inFlight[bundleKey] = created
        }
        return await Self.waitCancellable(entry.task)
    }

    private func clearInFlight(bundleKey: String, id: UUID) {
        if inFlight[bundleKey]?.id == id {
            inFlight[bundleKey] = nil
        }
    }

    /// 等待共享校验结果；调用方任务被取消时立即返回 nil（共享校验继续服务
    /// 其它等待者，不会因单个页面的离开而丢结果）。
    private static func waitCancellable(
        _ task: Task<Bool, Never>
    ) async -> Bool? {
        let box = PrewarmVerificationResumeBox()
        return await withTaskCancellationHandler {
            await box.wait(for: task)
        } onCancel: {
            box.resume(nil)
        }
    }
}

/// 一次性恢复盒：保证 continuation 只被恢复一次（结果/取消竞态安全）。
private final class PrewarmVerificationResumeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool?, Never>?
    private var didResume = false

    func wait(for task: Task<Bool, Never>) async -> Bool? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if didResume {
                lock.unlock()
                continuation.resume(returning: nil)
                return
            }
            self.continuation = continuation
            lock.unlock()
            Task {
                let value = await task.value
                self.resume(value)
            }
        }
    }

    func resume(_ value: Bool?) {
        lock.lock()
        guard !didResume else {
            lock.unlock()
            return
        }
        didResume = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }
}

/// R11.31.3（P1-4）：原始日志目录存在性异步探测，渲染期零同步系统调用。
enum RawOutputDirectoryProbe {
    static func exists(at directory: URL) async -> Bool {
        await Task.detached(priority: .utility) {
            FileManager.default.fileExists(atPath: directory.path)
        }.value
    }
}

enum RestoreLiveEvidenceCopy {
    static let panelDescription =
        "此面板仅展示当前 cfgutil 子进程的有界内存输出；原始日志保存和 RLM 状态以锁定任务摘要为准。"
}

struct RestoreLogPaneMetrics {
    static let defaultFraction = 0.46

    static func bounds(for availableHeight: CGFloat) -> ClosedRange<CGFloat> {
        let height = max(availableHeight, 1)
        let minimumHeight = min(132, max(72, height * 0.24))
        let reservedHeight = min(190, height * 0.42)
        let maximumHeight = max(minimumHeight, height - reservedHeight)
        return (minimumHeight / height)...(maximumHeight / height)
    }

    static func constrainedFraction(
        _ fraction: Double,
        for availableHeight: CGFloat
    ) -> CGFloat {
        let bounds = bounds(for: availableHeight)
        return min(max(CGFloat(fraction), bounds.lowerBound), bounds.upperBound)
    }

    static func adjustedFraction(
        startingAt start: Double,
        translation: CGFloat,
        availableHeight: CGFloat
    ) -> Double {
        let height = max(availableHeight, 1)
        let delta = -translation / height
        let bounds = bounds(for: height)
        return Double(
            min(max(CGFloat(start) + delta, bounds.lowerBound), bounds.upperBound))
    }
}

/// UI-2 统一准备态的纯展示摘要。不保存任何选择状态，也不参与推荐/校验。
struct UI2PreparationSummary: Equatable {
    let fileName: String?
    let versionText: String?
    let sourceText: String?
    let preferenceIssue: String
    let preferenceIssueScope: RestoreWorkspaceModel.PreferenceIssueScope

    var showsPreferenceIssue: Bool { !preferenceIssue.isEmpty }
}

// MARK: - R11.32A5（Track 2）预热失败横幅与高速通道灯展示投影
//
// 纯投影：视图与行为单测共用同一份判定，渲染期零磁盘/IOKit 访问。所有状态
// 只来自 Track 1 已发布的共享快照（`PrewarmBundleManager.prewarmFailures`、
// `USBLinkSpeedCenter`），本文件不创建第二套状态来源，也不在 body/onAppear
// 写历史或晋级机型。

/// 列表层预热失败横幅中的一项。
///
/// `id` 是标准化 IPSW 路径：失败记录按固件隔离，绝不把全局 `lastError`
/// 复用到另一固件；`copyText` 只属于该项自己的完整文本（含底层错误码与字节数）。
struct Track2PrewarmFailureBannerItem: Identifiable, Equatable {
    let id: String
    let fileName: String
    let reasonText: String
    let suggestionText: String?
    let stageText: String?
    let errorCodeText: String?
    let copyText: String

    /// 从 Track 1 的结构化投影生成展示项（视图唯一取数路径）。
    static func make(
        _ presentation: PrewarmFailurePresentation
    ) -> Track2PrewarmFailureBannerItem {
        let name = presentation.ipswName.isEmpty
            ? (presentation.ipswPath as NSString).lastPathComponent
            : presentation.ipswName
        return Track2PrewarmFailureBannerItem(
            id: presentation.ipswPath,
            fileName: name,
            reasonText: presentation.summaryText,
            suggestionText: presentation.suggestionText,
            stageText: Self.stageTitle(presentation.stage),
            errorCodeText: Self.errorCodeTitle(presentation),
            copyText: presentation.copyText)
    }

    /// 失败阶段的中文标签；`.none` 表示投影未提供阶段。
    static func stageTitle(
        _ stage: PrewarmFailurePresentation.Stage
    ) -> String? {
        switch stage {
        case .eligibility: return "资格判定"
        case .lockAcquire: return "获取锁"
        case .enqueue: return "入队"
        case .sourceCheck: return "源文件检查"
        case .unpack: return "解包"
        case .publish: return "发布"
        case .index: return "索引"
        case .verify: return "完整性复验"
        case .none: return nil
        }
    }

    /// 底层错误码标签（域名 + code），没有错误码时返回 nil。
    static func errorCodeTitle(
        _ presentation: PrewarmFailurePresentation
    ) -> String? {
        guard let code = presentation.underlyingErrorCode else { return nil }
        let domain = presentation.underlyingErrorDomain ?? "ERROR"
        return "\(domain) code \(code)"
    }
}

/// R11.32A5 截图/行为夹具：仅 `UIFixture.isActive` 时生效，生产环境恒为 nil。
///
/// `MRA_UI_PREWARM_BANNER_FIXTURE`：`multi`（≥2 个不同固件失败：空间不足含
/// required/available 字节、复验失败含阶段/错误码）、`single`、`off`。
enum Track2PrewarmBannerFixtureMode: String, Equatable {
    case multi
    case single
    case off

    static func resolve(
        environment: [String: String],
        isFixtureActive: Bool
    ) -> Track2PrewarmBannerFixtureMode? {
        guard isFixtureActive else { return nil }
        let raw = environment["MRA_UI_PREWARM_BANNER_FIXTURE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.flatMap(Track2PrewarmBannerFixtureMode.init(rawValue:))
    }

    /// 夹具数据只走与生产完全相同的展示结构，便于截图与单测断言映射。
    static func items(
        for mode: Track2PrewarmBannerFixtureMode?
    ) -> [Track2PrewarmFailureBannerItem] {
        switch mode {
        case .none, .off:
            return []
        case .single:
            return [verifyFailureFixture]
        case .multi:
            return [spaceFailureFixture, verifyFailureFixture]
        }
    }

    static let spaceFailureFixture = Track2PrewarmFailureBannerItem(
        id: "/Volumes/MRA_FIXTURE/UniversalMac_15.6.1_24G90_Restore.ipsw",
        fileName: "UniversalMac_15.6.1_24G90_Restore.ipsw",
        reasonText: "预热失败：磁盘空间不足（解包所需空间大于可用空间）。",
        suggestionText: "清理磁盘空间 / 切换外置 APFS 预热盘 / 勾选官方 cfgutil。",
        stageText: "解包",
        errorCodeText: "POSIX code 28",
        copyText: """
        预热失败：磁盘空间不足
        固件：UniversalMac_15.6.1_24G90_Restore.ipsw
        失败阶段：unpack（解包）
        底层错误：POSIX errno 28（ENOSPC：设备上没有空间）
        requiredBytes=23000000000
        availableBytes=1200000000
        建议：清理磁盘空间 / 切换外置 APFS 预热盘 / 勾选官方 cfgutil
        """)

    static let verifyFailureFixture = Track2PrewarmFailureBannerItem(
        id: "/Volumes/MRA_FIXTURE/UniversalMac_26.1_25B78_Restore.ipsw",
        fileName: "UniversalMac_26.1_25B78_Restore.ipsw",
        reasonText: "预热失败：缓存完整性复验失败（缓存内容与记录不一致）。",
        suggestionText: "释放该预热缓存后重新预热。",
        stageText: "完整性复验",
        errorCodeText: "PrewarmBundleError code 7",
        copyText: """
        预热失败：缓存完整性复验失败
        固件：UniversalMac_26.1_25B78_Restore.ipsw
        失败阶段：verify（完整性复验）
        底层错误：PrewarmBundleError code 7（integrity mismatch）
        cachedBytes=18640000000
        expectedBytes=18640001024
        建议：释放该预热缓存后重新预热
        """)
}

/// 高速通道灯的纯展示投影（恢复详情页 / 历史行 / 深度诊断页共用）。
///
/// 只做文案与色调映射，不读 IOKit、不写历史：数据全部来自 Track 1 的
/// `USBLinkSpeedDisplaySnapshot` 或已落盘的历史字段。
struct Track2USBLamp: Equatable {
    enum Tone: String, Equatable {
        /// 实时实测 ≥5 Gb/s：绿灯。
        case highSpeed
        /// 实时实测 480 Mb/s：中性正常态。
        case normal
        /// 未知 / 未确认：中性，不推断高速。
        case neutral
        /// 准备态「可用高速通道」：低调强调，绝不冒充当前已跑高速。
        case available
    }

    let isVisible: Bool
    let text: String
    let secondaryText: String?
    let tone: Tone
    let accessibilityIdentifier: String

    static let hidden = Track2USBLamp(
        isVisible: false,
        text: "",
        secondaryText: nil,
        tone: .neutral,
        accessibilityIdentifier: "usb-link-lamp-hidden")
}

enum Track2USBLampPresentation {
    /// 运行态：只信任 Track 1 的三态 `usedHighSpeedChannel`，绝不按历史能力推断。
    static func running(
        _ snapshot: USBLinkSpeedDisplaySnapshot
    ) -> Track2USBLamp {
        let speed = snapshot.speedText?.trimmingCharacters(
            in: .whitespacesAndNewlines) ?? ""
        guard !speed.isEmpty else {
            return Track2USBLamp(
                isVisible: true,
                text: "USB 通道未知（等待协商速率）",
                secondaryText: nil,
                tone: .neutral,
                accessibilityIdentifier: "usb-link-lamp-unknown")
        }
        switch snapshot.usedHighSpeedChannel {
        case .some(true):
            return Track2USBLamp(
                isVisible: true,
                text: "高速通道 · " + speed,
                secondaryText: snapshot.topologyText,
                tone: .highSpeed,
                accessibilityIdentifier: "usb-link-lamp-running")
        case .some(false):
            let verified = snapshot.isAvailableHighSpeedModel == true
                ? Track2USBLampPresentation.normalizedVerifiedText(
                    snapshot.verifiedModelText)
                : nil
            return Track2USBLamp(
                isVisible: true,
                text: "正常刷机 · " + speed,
                secondaryText: verified,
                tone: .normal,
                accessibilityIdentifier: "usb-link-lamp-running")
        case .none:
            return Track2USBLamp(
                isVisible: true,
                text: "USB 协商速率 " + speed + "（通道类型未确认）",
                secondaryText: nil,
                tone: .neutral,
                accessibilityIdentifier: "usb-link-lamp-unknown")
        }
    }

    /// 准备态：仅命中实测高速机型基准时显示「可用高速通道」，未命中不亮灯。
    static func preparation(
        _ snapshot: USBLinkSpeedDisplaySnapshot
    ) -> Track2USBLamp {
        guard snapshot.isAvailableHighSpeedModel == true else {
            return .hidden
        }
        let verified = Track2USBLampPresentation.normalizedVerifiedText(
            snapshot.verifiedModelText)
        let text = verified.map { "可用高速通道（\($0)）" }
            ?? "可用高速通道（本机型曾实测高速）"
        return Track2USBLamp(
            isVisible: true,
            text: text,
            secondaryText: nil,
            tone: .available,
            accessibilityIdentifier: "usb-link-lamp-available")
    }

    /// 历史行：只展示已落盘的三态字段；`nil` 表示未记录，不猜测。
    static func history(
        linkSpeedText: String?,
        topologyText: String?,
        usedHighSpeedChannel: Bool?
    ) -> Track2USBLamp {
        let speed = linkSpeedText?.trimmingCharacters(
            in: .whitespacesAndNewlines) ?? ""
        let topology = topologyText?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        switch usedHighSpeedChannel {
        case .some(true):
            return Track2USBLamp(
                isVisible: true,
                text: "高速通道 · " + (speed.isEmpty ? "速率未记录" : speed),
                secondaryText: (topology?.isEmpty == false) ? topology : nil,
                tone: .highSpeed,
                accessibilityIdentifier: "restore-history-lamp")
        case .some(false):
            return Track2USBLamp(
                isVisible: true,
                text: "正常刷机 · " + (speed.isEmpty ? "速率未记录" : speed),
                secondaryText: (topology?.isEmpty == false) ? topology : nil,
                tone: .normal,
                accessibilityIdentifier: "restore-history-lamp")
        case .none:
            return Track2USBLamp(
                isVisible: true,
                text: "通道类型未记录",
                secondaryText: (topology?.isEmpty == false) ? topology : nil,
                tone: .neutral,
                accessibilityIdentifier: "restore-history-lamp")
        }
    }

    /// `verifiedModelText` 契约已是「本机型曾实测 10 Gb/s」整句；空值返回 nil。
    static func normalizedVerifiedText(_ raw: String?) -> String? {
        let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    /// 详情折叠区的拓扑后缀；空值不追加任何猜测文本。
    static func detailSuffix(topology: String?) -> String {
        let text = topology?.trimmingCharacters(
            in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "" : " · " + text
    }
}

/// 双机并行轻提示：只合并 Track 1 缓存的文案，绝不拦路、绝不新增查询。
enum Track2USBDualHintPresentation {
    static func texts(_ hint: USBDualDeviceHint?) -> [String] {
        guard let hint else { return [] }
        return [hint.sameBusText, hint.powerText].compactMap { raw in
            let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : text
        }
    }
}

/// UI-2 固件库列表：自带搜索状态，只过滤已展示数组，不参与任何模型选择。
private struct UI2FirmwareLibraryList: View {
    let entries: [FirmwareLibraryEntry]
    /// R11.31.20（B1-UI）：T2 本地模式的过滤提示（nil 表示未过滤）。
    var filterNotice: String? = nil
    let target: RestoreTarget
    let highlightID: UUID?
    let primaryMode: Bool
    let sourceText: String?
    let isRestoreTaskActive: Bool
    let visual: MRAVisualTokens
    let isScanning: Bool
    let rescanFeedback: FirmwareRescanFeedback?
    let onSelect: (FirmwareLibraryEntry) -> Void
    let onPrepare: (FirmwareLibraryEntry) -> Void
    let onAddDirectory: () -> Void
    let onRescan: () -> Void
    let onSetModelDefault: (FirmwareLibraryEntry) -> Void
    let onSetGlobalDefault: (FirmwareLibraryEntry) -> Void

    @State private var query = ""
    @State private var showIncompatible = false
    /// R11.32A5（Track 2）：列表层预热失败横幅的当前展开项（标准化 IPSW 路径）。
    @State private var expandedPrewarmFailureID: String?
    @State private var prewarmFailureCopyFeedback = ""
    /// R11.32A4（Track 3 / GPT #2）：预热记录索引变化时重渲染；渲染期零磁盘探测。
    @ObservedObject private var prewarm = PrewarmBundleManager.shared
    @AppStorage(PrewarmEnginePreferences.enabledKey)
    private var prewarmEngineEnabled = PrewarmEnginePreferences.defaultEnabled
    @AppStorage("ui.forceOfficialCfgutilOnly")
    private var forceOfficialCfgutilOnly = false

    private var visibleEntries: [FirmwareLibraryEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let present = entries.filter { $0.state != .missing }
        let filtered = q.isEmpty ? present : present.filter { entry in
            let fields = [
                entry.url.lastPathComponent,
                entry.metadata?.productVersion ?? "",
                entry.metadata?.productBuild ?? ""
            ]
            return fields.contains {
                $0.localizedCaseInsensitiveContains(q)
            }
        }
        return filtered.sorted { lhs, rhs in
            let left = sortRank(lhs)
            let right = sortRank(rhs)
            if left != right { return left < right }
            return lhs.url.lastPathComponent.localizedStandardCompare(
                rhs.url.lastPathComponent) == .orderedAscending
        }
    }

    private var usableEntries: [FirmwareLibraryEntry] {
        visibleEntries.filter { !incompatible($0) }
    }

    private var incompatibleEntries: [FirmwareLibraryEntry] {
        visibleEntries.filter { incompatible($0) }
    }

    /// R11.32A4（Track 3 / GPT #2）：纯内存预热记录（零系统调用）。
    ///
    /// 只消费已发布到内存的 `indexedIPSWPaths` + `entries`：不再走
    /// `PrewarmBundleManager` 的记录查询入口（其回退分支会 lstat/manifest
    /// 采样），渲染期与点击动作都不触发同步磁盘探测。
    private func indexedPrewarmRecord(
        for entry: FirmwareLibraryEntry
    ) -> PrewarmBundleRecord? {
        let canonical = PrewarmRecordLookupIndex.canonicalPath(for: entry.url)
        guard prewarm.indexedIPSWPaths.contains(canonical) else { return nil }
        return prewarm.entries.first {
            PrewarmRecordLookupIndex.canonicalPath($0.ipswPath) == canonical
        }
    }

    private func incompatible(_ entry: FirmwareLibraryEntry) -> Bool {
        !entry.isRestoreEligible
            || compatibility(for: entry).status == .incompatible
    }

    private func sortRank(_ entry: FirmwareLibraryEntry) -> Int {
        if entry.id == highlightID { return 0 }
        guard entry.isRestoreEligible else { return 4 }
        switch compatibility(for: entry).status {
        case .compatible: return 1
        case .unverified: return 2
        case .incompatible: return 3
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(L10n.t("本地固件库"))
                    .font(MRAFont.label(11))
                    .tracking(0.35)
                    .foregroundStyle(visual.textSecondary)
                    .accessibilityIdentifier("ui2-prep-library")
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(visual.textTertiary)
                    TextField(L10n.t("搜索 IPSW…"), text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                        .frame(width: 112)
                }
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(visual.surfaceSubtle, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(visual.hairline, lineWidth: 1)
                }
                .accessibilityIdentifier("ui2-prep-library-search")
                if isScanning {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 14, height: 14)
                        .accessibilityIdentifier("ui2-prep-library-scanning")
                }
                Button(L10n.t("添加目录…"), action: onAddDirectory)
                    .buttonStyle(.borderless)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(visual.accentPrimary)
                    .disabled(isScanning)
                    .accessibilityIdentifier("ui2-prep-library-add")
                Button(L10n.t("重新扫描"), action: onRescan)
                    .buttonStyle(.borderless)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(visual.accentPrimary)
                    .disabled(isScanning)
                    .accessibilityIdentifier("ui2-prep-library-rescan")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)

            if let filterNotice {
                Text(L10n.t(filterNotice))
                    .font(.system(size: 10))
                    .foregroundStyle(visual.textTertiary)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(
                        "t2-local-firmware-filter-notice")
            }

            if let rescanFeedback {
                Text(L10n.t(rescanFeedback.summary))
                    .font(.system(size: 10))
                    .foregroundStyle(FirmwareRescanSummaryPalette.color(
                        for: rescanFeedback.severity,
                        visual: visual))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 4)
                    .accessibilityIdentifier(
                        "ui2-prep-library-rescan-feedback")
            }

            // R11.32A5（Track 2）：列表层预热失败横幅。失败项按标准化 IPSW 路径
            // 隔离，独立 accessibilityIdentifier；不进入行内 132×30pt 单元格，
            // 既有按钮标识与点击行为保持 100% 不变。
            if !prewarmFailureBannerItems.isEmpty {
                prewarmFailureBanner(prewarmFailureBannerItems)
            }

            header
            VStack(alignment: .leading, spacing: 5) {
                if entries.isEmpty {
                    FirmwareDropZoneView()
                }
                R11FirmwareSigningView(modelIdentifier: target.productType)
            }
            .padding(.horizontal, 14)

            if visibleEntries.isEmpty {
                Text(query.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty
                    ? L10n.t("固件库为空。")
                    : L10n.t("没有匹配的 IPSW。"))
                    .font(.system(size: 11))
                    .foregroundStyle(visual.textTertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(12)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(usableEntries) { entry in
                            row(entry)
                            Rectangle()
                                .fill(visual.hairline)
                                .frame(height: 1)
                                .opacity(0.7)
                        }
                        if !incompatibleEntries.isEmpty {
                            DisclosureGroup(
                                L10n.t("其他不兼容固件") + " (\(incompatibleEntries.count))",
                                isExpanded: $showIncompatible
                            ) {
                                ForEach(incompatibleEntries) { entry in
                                    row(entry)
                                }
                            }
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(visual.textSecondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    // MARK: - R11.32A5（Track 2）列表层预热失败横幅

    /// 夹具优先；生产路径只消费 Track 1 按固件发布的 `prewarmFailures`，
    /// 并用当前固件库路径集合过滤，绝不读取/复用全局 `lastError`。
    private var prewarmFailureBannerItems: [Track2PrewarmFailureBannerItem] {
        if let mode = Track2PrewarmBannerFixtureMode.resolve(
            environment: ProcessInfo.processInfo.environment,
            isFixtureActive: UIFixture.isActive) {
            return Track2PrewarmBannerFixtureMode.items(for: mode)
        }
        let libraryPaths = entries.map {
            PrewarmRecordLookupIndex.canonicalPath(for: $0.url)
        }
        return prewarm.prewarmFailures(forIPSWPaths: libraryPaths)
            .sorted { lhs, rhs in
                lhs.ipswName.localizedStandardCompare(rhs.ipswName)
                    == .orderedAscending
            }
            .map(Track2PrewarmFailureBannerItem.make)
    }

    /// 当前展开项：显式展开优先；默认展开第一项。复制只读取这一项的完整文本。
    private func activePrewarmFailure(
        _ items: [Track2PrewarmFailureBannerItem]
    ) -> Track2PrewarmFailureBannerItem? {
        if let expandedPrewarmFailureID,
           let match = items.first(where: { $0.id == expandedPrewarmFailureID }) {
            return match
        }
        return items.first
    }

    @ViewBuilder
    private func prewarmFailureBanner(
        _ items: [Track2PrewarmFailureBannerItem]
    ) -> some View {
        let active = activePrewarmFailure(items)
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(visual.stateDFU)
                Text(L10n.t("预热失败") + " · " + "\(items.count)"
                     + L10n.t(" 个固件"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(visual.stateDFU)
                    .accessibilityIdentifier("ui2-prep-prewarm-failure-title")
                Spacer(minLength: 4)
                if let active {
                    Button(L10n.t("一键复制")) {
                        copyPrewarmFailureText(active)
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(visual.accentPrimary)
                    .help(L10n.t(
                        "复制当前展开项的完整失败文本（含底层错误码与字节数）"))
                    .accessibilityIdentifier("ui2-prep-prewarm-failure-copy")
                }
                if !prewarmFailureCopyFeedback.isEmpty {
                    Text(L10n.t(prewarmFailureCopyFeedback))
                        .font(.system(size: 9))
                        .foregroundStyle(visual.stateSuccess)
                }
            }
            ForEach(items) { item in
                prewarmFailureRow(item, expanded: item.id == active?.id)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            visual.stateDFU.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(visual.stateDFU.opacity(0.22), lineWidth: 0.8)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
        .accessibilityIdentifier("ui2-prep-prewarm-failure-banner")
    }

    @ViewBuilder
    private func prewarmFailureRow(
        _ item: Track2PrewarmFailureBannerItem,
        expanded: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                expandedPrewarmFailureID = item.id
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: expanded
                          ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(visual.textTertiary)
                        .frame(width: 8)
                    Text(item.fileName)
                        .font(MRAFont.mono(9.5))
                        .foregroundStyle(visual.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item.fileName)
                    if let stage = item.stageText {
                        Text(L10n.t("阶段") + "：" + L10n.t(stage))
                            .font(.system(size: 9))
                            .foregroundStyle(visual.textTertiary)
                    }
                    if let code = item.errorCodeText {
                        Text(code)
                            .font(MRAFont.mono(9))
                            .foregroundStyle(visual.textTertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(
                "ui2-prep-prewarm-failure-item-\(stableFailureToken(item.fileName))")
            // 每个失败项都多行展示具体中文原因与操作建议；展开只决定
            // 「一键复制」当前复制哪一项的完整文本。
            Text(L10n.t(item.reasonText))
                .font(.system(size: 10))
                .foregroundStyle(visual.stateError)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("ui2-prep-prewarm-failure-reason")
            if let suggestion = item.suggestionText, !suggestion.isEmpty {
                Text(L10n.t("建议") + "：" + L10n.t(suggestion))
                    .font(.system(size: 9.5))
                    .foregroundStyle(visual.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(
                        "ui2-prep-prewarm-failure-suggestion")
            }
            if expanded {
                Text(L10n.t("一键复制将复制该固件的完整失败文本（含底层错误码与字节数）。"))
                    .font(.system(size: 9))
                    .foregroundStyle(visual.textTertiary)
                    .accessibilityIdentifier(
                        "ui2-prep-prewarm-failure-selected-hint")
            }
        }
    }

    /// 仅点击动作：读取「当前展开项」自己的 copyText，绝不拼接全局状态。
    private func copyPrewarmFailureText(
        _ item: Track2PrewarmFailureBannerItem
    ) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(item.copyText, forType: .string)
        prewarmFailureCopyFeedback = "已复制"
    }

    /// AX identifier 的稳定片段：只用文件名，绝不带路径分隔符或 ECID。
    private func stableFailureToken(_ fileName: String) -> String {
        let stem = fileName.hasSuffix(".ipsw")
            ? String(fileName.dropLast(".ipsw".count)) : fileName
        return stem.replacingOccurrences(of: " ", with: "_")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("").frame(width: 22)
            Text(L10n.t("IPSW 文件"))
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(L10n.t("版本 / Build"))
                .frame(width: 100, alignment: .leading)
            Text(L10n.t("兼容性"))
                .frame(width: 76, alignment: .leading)
            if prewarmEngineEnabled {
                Text(L10n.t("预热"))
                    .frame(width: 132, alignment: .leading)
                    .padding(.trailing, 14)
            }
        }
        .font(.system(size: 9.5, weight: .semibold))
        .foregroundStyle(visual.textTertiary)
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(visual.surfaceSubtle.opacity(0.55))
        .overlay(alignment: .bottom) {
            Rectangle().fill(visual.hairline).frame(height: 1)
        }
    }

    private func row(_ entry: FirmwareLibraryEntry) -> some View {
        let compatibility = compatibility(for: entry)
        let highlighted = entry.id == highlightID
        let clickable = primaryMode
            ? !isRestoreTaskActive
            : (entry.isRestoreEligible
                && compatibility.status != .incompatible)
        let version = versionText(
            entry.metadata?.productVersion,
            entry.metadata?.productBuild) ?? L10n.t("未获取")
        let showsPrewarm = prewarmEngineEnabled
            && allowsPrewarm(entry, compatibility: compatibility)
        return HStack(spacing: 0) {
            Button {
                guard clickable else { return }
                if primaryMode {
                    onSelect(entry)
                } else {
                    onPrepare(entry)
                }
            } label: {
                rowLabel(
                    entry,
                    highlighted: highlighted,
                    clickable: clickable,
                    version: version,
                    compatibility: compatibility)
            }
            .buttonStyle(.plain)
            .disabled(!clickable)
            .contextMenu {
                let canDefault = entry.isRestoreEligible
                    && compatibility.status != .incompatible
                Button(L10n.t("设为本机型默认")) {
                    onSetModelDefault(entry)
                }
                .disabled(!canDefault)
                Button(L10n.t("设为全局默认")) {
                    onSetGlobalDefault(entry)
                }
                .disabled(!canDefault)
                Divider()
                Button(L10n.t("在 Finder 中显示")) {
                    NSWorkspace.shared.activateFileViewerSelecting([entry.url])
                }
                .disabled(entry.state != .available)
                Divider()
                Button(L10n.t("预热此固件")) {
                    PrewarmBundleManager.shared.enqueuePrewarm(ipswURL: entry.url)
                }
                .disabled(!showsPrewarm)
                Button(L10n.t("释放预热缓存")) {
                    // R11.24：缓存状态必须与启动路由一致，按记录（支持跨路径
                    // 内容匹配）而不是只按索引里的原始路径查找。
                    // R11.32A4（Track 3 / GPT #2）：记录来自发布到内存的
                    // entries + indexedIPSWPaths，点击动作也零磁盘探测。
                    if let record = indexedPrewarmRecord(for: entry) {
                        Task { _ = await PrewarmBundleManager.shared.removeAsync(
                            bundleKey: record.bundleKey) }
                    }
                }
                // R11.32A4（Track 3 / GPT #2）：渲染期只读后台发布的
                // 纯内存索引（零系统调用），绝不在 .disabled 里触发预热
                // 记录的同步文件探测。
                .disabled(indexedPrewarmRecord(for: entry) == nil)
            }
            .accessibilityIdentifier(
                "ui2-prep-library-row-\(entry.id.uuidString)")
            .accessibilityLabel(entry.url.lastPathComponent)
            if prewarmEngineEnabled {
                Group {
                    if showsPrewarm {
                        FirmwarePrewarmControl(
                            entry: entry,
                            visual: visual,
                            isRestoreTaskActive: isRestoreTaskActive)
                    } else {
                        // R11.31.7（P1-4）：不再用全透明占位隐藏预热状态/原因，
                        // 不适用预热时逐行显示客观资格原因。
                        FirmwarePrewarmUnavailableLabel(
                            entry: entry,
                            target: target,
                            compatibility: compatibility,
                            visual: visual)
                    }
                }
                .frame(width: 132, alignment: .leading)
                .padding(.trailing, 14)
            }
        }
        .frame(height: 30)
        .background(highlighted ? visual.surfaceSubtle : .clear)
        .overlay(alignment: .leading) {
            if highlighted {
                Rectangle()
                    .fill(visual.accentPrimary)
                    .frame(width: 2)
            }
        }
    }

    @ViewBuilder
    private func rowLabel(
        _ entry: FirmwareLibraryEntry,
        highlighted: Bool,
        clickable: Bool,
        version: String,
        compatibility: HardwareCompatibility
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName:
                highlighted ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(
                    highlighted
                        ? visual.accentPrimary
                        : visual.textTertiary.opacity(0.5))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.metadata?.productVersion.map { "macOS \($0)" }
                    ?? L10n.t("版本未知"))
                    .font(.system(
                        size: 12.5,
                        weight: highlighted ? .semibold : .regular))
                    .foregroundStyle(
                        clickable ? visual.textPrimary : visual.textTertiary)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Text(version)
                        .font(MRAFont.mono(10))
                        .foregroundStyle(visual.textSecondary)
                    Text("·")
                        .foregroundStyle(visual.textTertiary)
                    Text(entry.url.lastPathComponent)
                        .font(.system(size: 9.5))
                        .foregroundStyle(visual.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(entry.url.lastPathComponent)
                    Text("·")
                        .foregroundStyle(visual.textTertiary)
                    // R11.31.7（P1-4）：与固件库标题共用同一平台分类器，
                    // iPhone/iPad/T2/未知都逐行可见，不猜平台。
                    Text(FirmwarePlatformClassifier.classify(
                        metadata: entry.metadata,
                        fileName: entry.url.lastPathComponent).title)
                        .font(.system(size: 9))
                        .foregroundStyle(visual.textTertiary)
                        .lineLimit(1)
                        .accessibilityIdentifier(
                            "ui2-prep-library-platform-\(entry.id.uuidString)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(compatibilityLabel(compatibility.status))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(
                    compatibilityTone(compatibility.status))
                .lineLimit(1)
                .frame(width: 76, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .frame(height: 30)
        .contentShape(Rectangle())
    }

    /// 预热只加速 M 系列抹盘 Restore；T2 与 Revive 永远走官方 cfgutil。
    /// 这里做 UI 级预筛（元数据 + 目标芯片），最终权威判定在
    /// `PrewarmBundleManager.prewarmEligibility(for:)`。
    private func allowsPrewarm(
        _ entry: FirmwareLibraryEntry,
        compatibility: HardwareCompatibility
    ) -> Bool {
        if target.chipID == 0x8012 { return false }
        guard entry.isRestoreEligible,
              compatibility.status != .incompatible else { return false }
        guard entry.url.lastPathComponent.hasPrefix("UniversalMac_"),
              entry.url.pathExtension.lowercased() == "ipsw" else {
            return false
        }
        // Metadata identity availability varies by firmware; do not hide the
        // prewarm control just because an identity/deviceClass is missing.
        // The manager's prewarmEligibility remains the authoritative gate.
        return true
    }


    private func compatibility(
        for entry: FirmwareLibraryEntry
    ) -> HardwareCompatibility {
        guard let metadata = entry.metadata else {
            return HardwareCompatibility(status: .unverified, message: "")
        }
        return IPSWCompatibilityEvaluator.evaluate(
            metadata: metadata,
            target: RestoreTargetIdentity(
                productType: target.productType,
                deviceClass: target.deviceClass,
                boardID: target.boardID,
                chipID: target.chipID))
    }

    private func compatibilityLabel(
        _ status: HardwareCompatibilityStatus
    ) -> String {
        switch status {
        case .compatible: return L10n.t("兼容")
        case .unverified: return L10n.t("未验证")
        case .incompatible: return L10n.t("不兼容")
        }
    }

    private func compatibilityTone(
        _ status: HardwareCompatibilityStatus
    ) -> Color {
        switch status {
        case .compatible: return visual.stateSuccess
        case .unverified: return visual.stateDFU
        case .incompatible: return visual.stateError
        }
    }

    private func versionText(
        _ version: String?,
        _ build: String?
    ) -> String? {
        guard version != nil || build != nil else { return nil }
        return (version ?? L10n.t("版本未知"))
            + " · " + (build ?? L10n.t("Build 未知"))
    }
}


/// R11.8: dark circular ring with a green arc driven by real unpack progress.
private struct PrewarmProgressRing: View {
    let fraction: Double
    let visual: MRAVisualTokens

    var body: some View {
        ZStack {
            Circle()
                .stroke(visual.textPrimary.opacity(0.12), lineWidth: 2.2)
            Circle()
                .trim(from: 0, to: min(1, max(0, fraction)))
                .stroke(visual.stateSuccess,
                        style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.25), value: fraction)
        }
        .frame(width: 14, height: 14)
        .accessibilityValue("\(Int(fraction * 100))%")
    }
}

/// R11.31.7（P1-4）：不适用预热时的逐行可见原因（替代旧的 `Color.clear` 隐藏）。
private struct FirmwarePrewarmUnavailableLabel: View {
    let entry: FirmwareLibraryEntry
    let target: RestoreTarget
    let compatibility: HardwareCompatibility
    let visual: MRAVisualTokens

    private var reason: String? {
        FirmwarePrewarmAvailabilityReason.make(
            targetIsT2: target.chipID == 0x8012,
            isRestoreEligible: entry.isRestoreEligible,
            compatibility: compatibility.status,
            fileName: entry.url.lastPathComponent)
    }

    var body: some View {
        let text = L10n.t(reason ?? "不适用预热")
        return HStack(spacing: 4) {
            Circle()
                .fill(visual.textTertiary)
                .frame(width: 5, height: 5)
            Text(text)
                .font(.system(size: 9))
                .foregroundStyle(visual.textTertiary)
                .lineLimit(2)
                .help(text)
        }
        .frame(width: 132, alignment: .leading)
        .accessibilityIdentifier(
            "r11-31-7-prewarm-unavailable-\(entry.id.uuidString)")
    }
}

/// R10：固件列表行的内联预热控件。
///
/// R11.31.7（P1-4）：逐行状态区分「目录恢复可用 / 待验证 / 仅官方 cfgutil /
/// 失败或不支持原因」，原因文本直接可见（不再被 `Color.clear` 或纯 help 隐藏）；
/// 行快照按 (bundleKey, directoryRestoreVerified, generation) 刷新，完整性校验
/// 经 `PrewarmIntegrityVerificationCoordinator` 按 bundleKey 去重，取消即退。
private struct FirmwarePrewarmControl: View {
    let entry: FirmwareLibraryEntry
    let visual: MRAVisualTokens
    let isRestoreTaskActive: Bool

    @ObservedObject private var prewarm = PrewarmBundleManager.shared
    @State private var isRunning = false
    @State private var integrity: Bool?
    @State private var errorText = ""
    /// R11.31.3（P1-4）：异步刷新后的记录快照；渲染期只读它。
    @State private var recordSnapshot: PrewarmBundleRecord?
    /// R11.31.7（P1-4）：记录表代数；entries 变化时推进，避免复用陈旧快照。
    @State private var refreshGeneration = 0

    private var ipswPath: String { entry.url.standardizedFileURL.path }
    private var isActive: Bool { prewarm.activePrewarmPath == ipswPath }
    private var isQueued: Bool { prewarm.queuedPrewarmPaths.contains(ipswPath) }

    /// R11.31.3（P1-4）：渲染期只读发布好的纯内存索引（零系统调用）。
    private var isPrewarmedInIndex: Bool {
        prewarm.indexedIPSWPaths.contains(
            PrewarmRecordLookupIndex.canonicalPath(for: entry.url))
    }

    /// R11.31.7（P1-4）：纯内存记录投影（渲染期不做任何磁盘读取）。
    /// 只有索引命中才扫描记录表，已失效/未预热行不会展示陈旧「已预热」。
    private var indexedRecord: PrewarmBundleRecord? {
        guard isPrewarmedInIndex else { return nil }
        let canonical = PrewarmRecordLookupIndex.canonicalPath(for: entry.url)
        return prewarm.entries.first {
            PrewarmRecordLookupIndex.canonicalPath($0.ipswPath) == canonical
        }
    }

    /// 行内展示用的记录：异步快照优先，异步完成前用索引命中的纯内存记录。
    private var displayRecord: PrewarmBundleRecord? {
        recordSnapshot ?? indexedRecord
    }

    /// R11.31.7（P1-4）：行快照刷新令牌。
    private var rowSnapshotKey: FirmwarePrewarmRowSnapshotKey {
        FirmwarePrewarmRowSnapshotKey(
            record: displayRecord,
            generation: refreshGeneration)
    }

    /// 纯版本资格原因（零系统调用）：不支持预热时行内直接显示原因。
    private var versionEligibilityReason: String? {
        let name = entry.url.lastPathComponent
        let url = URL(fileURLWithPath: name)
        guard name.hasPrefix("UniversalMac_"),
              url.pathExtension.lowercased() == "ipsw" else {
            return "不是可预热的 Universal Mac IPSW。"
        }
        let version = PrewarmCompatibility.productVersion(
            fromIPSWFileName: name)
        let status = PrewarmCompatibility.cachePreparationStatus(
            productVersion: version)
        guard !status.allowsCachePreparation else { return nil }
        return FirmwarePrewarmRowStatus.reasonText(status)
    }

    private var rowStatus: FirmwarePrewarmRowStatus {
        FirmwarePrewarmRowStatus.make(
            record: displayRecord,
            productVersion: entry.metadata?.productVersion
                ?? PrewarmCompatibility.productVersion(
                    fromIPSWFileName: entry.url.lastPathComponent),
            integrityVerified: integrity,
            prewarmError: prewarm.prewarmErrors[ipswPath]
                ?? (errorText.isEmpty ? nil : errorText),
            eligibilityReason: versionEligibilityReason)
    }

    var body: some View {
        HStack(spacing: 5) {
            content
        }
        .frame(width: 132, alignment: .leading)
        .task(id: isPrewarmedInIndex) {
            await refreshRowSnapshot()
        }
        .task(id: rowSnapshotKey) {
            await refreshRowSnapshot()
        }
        .onChange(of: prewarm.entries) { _, _ in
            refreshGeneration &+= 1
        }
    }

    @ViewBuilder
    private var content: some View {
        if isActive {
            PrewarmProgressRing(fraction: prewarm.activePrewarmFraction,
                                visual: visual)
            Text(prewarm.activePrewarmRemainingSeconds.map {
                L10n.t("约剩 \($0)s")
            } ?? L10n.t("已用 \(prewarm.activePrewarmElapsedSeconds)s"))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(1)
        } else if isQueued {
            Circle().stroke(visual.textTertiary.opacity(0.45), lineWidth: 1)
                .frame(width: 12, height: 12)
            Text(L10n.t("排队中…"))
                .font(.system(size: 9.5))
                .foregroundStyle(visual.textSecondary)
            Button(L10n.t("移出")) {
                prewarm.cancelQueuedPrewarm(ipswURL: entry.url)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 9))
        } else if isRunning {
            ProgressView().controlSize(.mini)
            Text(L10n.t("预热中…"))
                .font(.system(size: 9.5))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(1)
        } else if rowStatus.kind == .idle {
            prewarmButton
        } else {
            prewarmRowStatusContent(rowStatus)
        }
    }

    private func start() {
        if UserDefaults.standard.bool(forKey: "ui.forceOfficialCfgutilOnly") {
            errorText = L10n.t("已启用强制官方 cfgutil，已跳过预热。")
            return
        }
        let eligibility = prewarm.prewarmEligibility(for: entry.url)
        guard eligibility == .eligible else {
            errorText = Self.eligibilityText(eligibility)
            return
        }
        errorText = ""
        prewarm.enqueuePrewarm(ipswURL: entry.url)
    }

    private var prewarmButton: some View {
        Button(L10n.t("预热")) { start() }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .font(.system(size: 9.5, weight: .medium))
            .disabled(prewarm.isBusy || isRestoreTaskActive)
            .accessibilityIdentifier(
                "r10-prewarm-start-\(entry.id.uuidString)")
            .help(L10n.t(
                "仅解包本地 IPSW 以加速 M 系列抹盘 Restore；不会自动刷机。"))
    }

    @ViewBuilder
    private func prewarmRowStatusContent(
        _ status: FirmwarePrewarmRowStatus
    ) -> some View {
        Circle()
            .fill(statusDotTone(status))
            .frame(width: 6, height: 6)
        VStack(alignment: .leading, spacing: 1) {
            Text(L10n.t(status.title))
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(statusTitleTone(status))
                .lineLimit(1)
                .accessibilityIdentifier(
                    "r11-31-7-prewarm-status-\(entry.id.uuidString)")
            if let reason = status.reason, !reason.isEmpty {
                Text(L10n.t(reason))
                    .font(.system(size: 8.5))
                    .foregroundStyle(status.isFailure
                        ? visual.stateError : visual.textTertiary)
                    .lineLimit(2)
                    .help(L10n.t(reason))
                    .accessibilityIdentifier(
                        "r11-31-7-prewarm-reason-\(entry.id.uuidString)")
            }
        }
        Spacer(minLength: 0)
        if status.hasUsableRecord, let record = displayRecord {
            releaseButton(record)
        }
        if status.kind == .failure {
            Button(L10n.t("重试")) { retry() }
                .buttonStyle(.borderless)
                .font(.system(size: 9))
                .foregroundStyle(visual.accentPrimary)
                .disabled(prewarm.isBusy || isRestoreTaskActive)
                .accessibilityIdentifier(
                    "r11-31-7-prewarm-retry-\(entry.id.uuidString)")
            Button(L10n.t("关闭")) { dismissFailure() }
                .buttonStyle(.borderless)
                .font(.system(size: 9))
                .foregroundStyle(visual.textTertiary)
        }
    }

    private func statusDotTone(_ status: FirmwarePrewarmRowStatus) -> Color {
        switch status.kind {
        case .directoryRestoreReady:
            return visual.stateSuccess
        case .pendingVerification, .officialOnly, .unsupported:
            return visual.stateDFU
        case .failure:
            return visual.stateError
        case .idle:
            return visual.textTertiary
        }
    }

    private func statusTitleTone(_ status: FirmwarePrewarmRowStatus) -> Color {
        switch status.kind {
        case .directoryRestoreReady:
            return visual.stateSuccess
        case .pendingVerification, .officialOnly:
            return visual.stateDFU
        case .failure:
            return visual.stateError
        case .unsupported:
            return visual.textSecondary
        case .idle:
            return visual.textSecondary
        }
    }

    /// R11.31.7（P1-4）：行快照 + 完整性校验刷新；取消/离页立即退出。
    @MainActor
    private func refreshRowSnapshot() async {
        guard !Task.isCancelled else { return }
        guard isPrewarmedInIndex else {
            recordSnapshot = nil
            integrity = nil
            return
        }
        recordSnapshot = await PrewarmRecordSnapshotLoader.load(
            ipswURL: entry.url) { _ in
                // R11.32A4（Track 3 / GPT #2）：只消费发布到内存的记录
                // （indexedIPSWPaths + entries），不再走同步记录查询入口。
                indexedRecord
            }
        guard !Task.isCancelled else { return }
        guard let key = recordSnapshot?.bundleKey else {
            integrity = nil
            return
        }
        // The record is published slightly before isBusy clears; wait so a
        // freshly prewarmed row does not flash a false verification failure.
        while prewarm.isBusy {
            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let verified = await PrewarmIntegrityVerificationCoordinator.shared
            .verify(bundleKey: key) { bundleKey in
                await PrewarmBundleManager.shared.verifyBundleIntegrity(
                    bundleKey: bundleKey)
            }
        guard !Task.isCancelled else { return }
        integrity = verified
    }

    private func releaseButton(_ record: PrewarmBundleRecord) -> some View {
        Button(L10n.t("释放")) {
            release(record)
        }
        .buttonStyle(.borderless)
        .font(.system(size: 9.5, weight: .medium))
        .foregroundStyle(visual.accentPrimary)
        .disabled(prewarm.isBusy || isRestoreTaskActive)
        .accessibilityIdentifier(
            "r10-prewarm-release-\(record.bundleKey)")
        .help(L10n.t("释放这个 MRA 预热包；不会删除原始 IPSW。"))
    }

    private func retry() {
        prewarm.clearPrewarmError(ipswURL: entry.url)
        errorText = ""
        start()
    }

    private func dismissFailure() {
        prewarm.clearPrewarmError(ipswURL: entry.url)
        errorText = ""
    }

    private func release(_ record: PrewarmBundleRecord) {
        guard !prewarm.isBusy, !isRestoreTaskActive else { return }
        Task { @MainActor in
            guard await prewarm.removeAsync(bundleKey: record.bundleKey) else {
                errorText = PrewarmBundleManager.shared.lastError
                    ?? L10n.t("释放失败：可能有刷机正在进行，或存储不可写。")
                return
            }
            integrity = nil
            errorText = ""
        }
    }

    private static func eligibilityText(
        _ eligibility: PrewarmBundleManager.PrewarmEligibility
    ) -> String {
        switch eligibility {
        case .eligible: return ""
        case .missing: return L10n.t("IPSW 不存在或不可读。")
        case .notRegularFile: return L10n.t("不是普通文件。")
        case .notUniversalMacIPSW:
            return L10n.t("不是可预热的 Universal Mac IPSW。")
        case .configuredRestoreBundle:
            return L10n.t("该路径已是恢复包目录，无需重复预热。")
        case .versionUnsupported:
            return L10n.t("该固件版本为 macOS 27+ 或版本未知，预热通道暂不可用；将使用官方 cfgutil。")
        }
    }
}

private enum UI3RunningColors {
    static let terminalBackground = Color(
        .sRGB, red: 11 / 255, green: 13 / 255, blue: 17 / 255)
    static let terminalText = Color(
        .sRGB, red: 215 / 255, green: 222 / 255, blue: 232 / 255)
    static let progress = Color(
        .sRGB, red: 34 / 255, green: 211 / 255, blue: 238 / 255)
}

/// UI-3 实时 cfgutil 预览。只展示当前任务的有界内存尾部；不是完整原始日志。
private struct UI3LiveLogView: View {
    // R11.31.11 Track A：旧 SwiftUI ScrollViewReader 与 "live-log-bottom"
    // 锚点滚动已整体删除；实时日志改用 RestoreLiveLogTextView（原生
    // NSScrollView + NSTextView），自动滚底由 clipView bounds 通知驱动。
    enum LiveLogMode: String, CaseIterable {
        case chinese = "中文简略"
        case raw = "原始英文"
    }

    let task: RestoreTaskSnapshot
    let visual: MRAVisualTokens

    @Environment(\.workbenchFontScale) private var workbenchFontScale
    @State private var mode: LiveLogMode = .chinese
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            header
            RestoreLiveLogTextView(
                snapshot: snapshot,
                fontSize: workbenchFontScale.logFontSize(11.5),
                rawLineTone: .normal,
                returnBottomAccessibilityIdentifier: "ui3-log-return-bottom")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        .background(Color(nsColor: .textBackgroundColor))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(visual.hairline, lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("restore-live-output")
    }

    private var snapshot: RestoreLiveLogSnapshot {
        switch mode {
        case .chinese:
            return .chinese(
                records: chineseRecords,
                placeholder: L10n.t("等待可识别的中文流水…"))
        case .raw:
            return .raw(
                lines: RestoreTailPresentation.displayed(task.cfgutilOutputTail),
                sequence: task.cfgutilOutputSequence,
                placeholder: L10n.t(
                    task.processStartedAt == nil
                        ? "cfgutil 尚未实际启动；当前没有子进程输出。"
                        : "等待 cfgutil 输出…"))
        }
    }

    private var header: some View {
        HStack(spacing: 7) {
            Image(systemName: "terminal")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color(nsColor: .controlAccentColor))
            Text(L10n.t("实时日志预览"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color(nsColor: .labelColor))
            Text(task.backendLabel.contains("预热")
                ? L10n.t("预热引擎内存尾部 · 非完整原始日志")
                : L10n.t("cfgutil 内存尾部 · 非完整原始日志"))
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(Color(nsColor: .labelColor).opacity(0.55))
                .lineLimit(1)
            Spacer(minLength: 4)
            Picker("", selection: $mode) {
                ForEach(LiveLogMode.allCases, id: \.self) { value in
                    Text(L10n.t(value.rawValue)).tag(value)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 160)
            .accessibilityIdentifier("ui3-log-mode-picker")
            Text("\(mode == .chinese ? chineseRecords.count : task.cfgutilOutputTail.count)")
                .font(MRAFont.mono(9.5))
                .foregroundStyle(Color(nsColor: .labelColor).opacity(0.55))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color(nsColor: .labelColor).opacity(0.12))
                .frame(height: 1)
        }
        .accessibilityIdentifier("ui3-log-header")
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Text(L10n.t("仅展示有界内存尾部；完整原始日志请使用 Raw 保存/归档导出。"))
                .font(.system(size: 9))
                .foregroundStyle(Color(nsColor: .labelColor).opacity(0.55))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(L10n.t(copied ? "已复制原始预览" : "复制原始预览")) {
                copyPreview()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(task.cfgutilOutputTail.isEmpty)
            .accessibilityIdentifier("ui3-log-copy-preview")
        }
        .padding(.horizontal, 9)
        .padding(.top, 4)
        .padding(.bottom, 7)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color(nsColor: .labelColor).opacity(0.12))
                .frame(height: 1)
        }
    }

    private var chineseRecords: [RestoreLiveLogRecord] {
        RestoreLiveChineseTimeline.shared.records(for: task.attemptID)
    }

    private func copyPreview() {
        let text = RestoreLiveChineseTimeline.copyText(
            mode: mode.rawValue,
            rawTail: task.cfgutilOutputTail,
            records: chineseRecords)
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            copied = false
        }
    }
}


/// R11.25：无 DFU / Recovery 设备时仍完整可用的固件库管理面板。
///
/// - 行内容全部来自 `RestoreWorkspaceModel.firmwareLibraryRowPresentation(for:)`
///   纯投影（体积 / 目录 / 预热状态与缓存体积 / 位置徽章）；
/// - 批量预热逐个串行入队；批量释放只删预热缓存、不碰原 IPSW；
/// - 批量废纸篓必须二次确认，刷机进行中禁用，删除后清空悬空选中。
private struct FirmwareLibraryBatchPanel: View {
    @ObservedObject var restore: RestoreWorkspaceModel
    let visual: MRAVisualTokens
    var onAddDirectory: () -> Void = {}
    var onRescan: () -> Void = {}

    @State private var selectedIDs: Set<UUID> = []
    @State private var isWorking = false
    @State private var feedback = ""
    @State private var feedbackIsError = false
    @State private var showTrashConfirmation = false

    private var entries: [FirmwareLibraryEntry] {
        // R11.31.2（A1）：生产面板只消费模型过滤后的在线投影，
        // 已确认失效的索引记录不再进入列表。
        restore.visibleFirmwareLibraryEntries
    }

    /// R11.31.2（B2）：生产面板隐藏 `.missing`（无设备时不再出现
    /// 「离线·已移动」行）；模型投影同样排除，双保险。
    private var visibleEntries: [FirmwareLibraryEntry] {
        entries.filter { $0.state != .missing }
    }

    private var selectedEntries: [FirmwareLibraryEntry] {
        entries.filter { selectedIDs.contains($0.id) }
    }

    private var selectedTotalBytes: Int64 {
        selectedEntries.reduce(0) { $0 + Self.fileBytes($1) }
    }

    private var allSelected: Bool {
        !visibleEntries.isEmpty
            && selectedIDs.count == visibleEntries.count
    }

    private var mutationAllowed: Bool {
        restore.isFirmwareBatchMutationAllowed
    }

    private var trashConfirmationMessage: String {
        L10n.t("将把 \(selectedEntries.count) 个 IPSW 文件（\(Self.byteText(selectedTotalBytes))）移到系统废纸篓；该操作可恢复，且不会启动任何刷机动作。")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if let notice = restore.firmwareRealtimeUnindexedVolumeNotice,
               !notice.isEmpty {
                Label(notice, systemImage: "exclamationmark.circle")
                    .font(.system(size: 9.5))
                    .foregroundStyle(visual.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("r11-25-firmware-realtime-notice")
            }
            toolbar
            if !mutationAllowed {
                Label(
                    L10n.t("刷机任务进行中：批量预热、释放与废纸篓已禁用（只读展示不受影响）。"),
                    systemImage: "lock.fill")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(visual.stateDFU)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("r11-25-firmware-batch-disabled")
            }
            Rectangle()
                .fill(visual.hairline)
                .frame(height: 1)
            content
            if !feedback.isEmpty {
                Label(
                    feedback,
                    systemImage: feedbackIsError
                        ? "exclamationmark.triangle.fill"
                        : "checkmark.circle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(
                        feedbackIsError
                            ? visual.stateError
                            : visual.stateSuccess)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(
                        "r11-25-firmware-batch-feedback")
            }
        }
        .padding(12)
        .background(
            visual.surfaceSubtle.opacity(0.38),
            in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(visual.hairline, lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("r11-25-firmware-library-panel")
        .confirmationDialog(
            L10n.t("确认将所选固件移至废纸篓？"),
            isPresented: $showTrashConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.t("移到废纸篓"), role: .destructive) {
                performTrash()
            }
            Button(L10n.t("取消"), role: .cancel) {}
        } message: {
            Text(trashConfirmationMessage)
        }
        .onChange(of: entries.map(\.id)) { _, ids in
            selectedIDs.formIntersection(Set(ids))
            if selectedIDs.isEmpty { feedback = "" }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "internaldrive")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(visual.accentPrimary)
            Text(L10n.t("固件库管理"))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(visual.textPrimary)
            Text(L10n.t("\(visibleEntries.count) 个条目"))
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(visual.textTertiary)
            if restore.isFirmwareDiscoveryActive {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 13, height: 13)
                    .accessibilityIdentifier("r11-25-firmware-panel-scanning")
            }
            Spacer(minLength: 4)
            Button(L10n.t("添加目录…"), action: onAddDirectory)
                .buttonStyle(.borderless)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(visual.accentPrimary)
                .disabled(isWorking)
                .accessibilityIdentifier("r11-25-firmware-panel-add")
            if restore.isRescanning {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 13, height: 13)
                    .accessibilityIdentifier("r11-31-2-panel-rescan-progress")
            }
            Button(L10n.t("重新扫描"), action: onRescan)
                .buttonStyle(.borderless)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(visual.accentPrimary)
                .disabled(isWorking || restore.isFirmwareDiscoveryActive
                    || restore.isRescanning)
                .accessibilityIdentifier("r11-25-firmware-panel-rescan")
        }
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            Button(allSelected ? L10n.t("取消全选") : L10n.t("全选")) {
                toggleSelectAll()
            }
            .font(.system(size: 9.5, weight: .medium))
            .disabled(visibleEntries.isEmpty || isWorking)
            .accessibilityIdentifier("r11-25-firmware-select-all")
            Button(L10n.t("清空")) {
                selectedIDs.removeAll()
                feedback = ""
            }
            .font(.system(size: 9.5, weight: .medium))
            .disabled(selectedIDs.isEmpty || isWorking)
            .accessibilityIdentifier("r11-25-firmware-clear-selection")
            Text(L10n.t("已选 \(selectedIDs.count) 项 · \(Self.byteText(selectedTotalBytes))"))
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button(L10n.t("批量预热")) { performPrewarm() }
                .disabled(!mutationAllowed || selectedIDs.isEmpty || isWorking)
                .help(L10n.t("逐个串行加入预热队列；已预热或不适用条目会被跳过。"))
                .accessibilityIdentifier("r11-25-firmware-batch-prewarm")
            Button(L10n.t("释放预热缓存")) { performRelease() }
                .disabled(!mutationAllowed || selectedIDs.isEmpty || isWorking)
                .help(L10n.t("只删除 MRA 预热缓存，绝不会删除原始 IPSW。"))
                .accessibilityIdentifier("r11-25-firmware-batch-release")
            Button(L10n.t("移至废纸篓…")) {
                feedback = ""
                showTrashConfirmation = true
            }
            .disabled(!mutationAllowed || selectedIDs.isEmpty || isWorking)
            .help(mutationAllowed
                ? L10n.t("二次确认后使用系统废纸篓，可恢复。")
                : L10n.t("刷机进行中，禁止修改固件文件。"))
            .accessibilityIdentifier("r11-25-firmware-batch-trash")
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
    }

    @ViewBuilder
    private var content: some View {
        if visibleEntries.isEmpty {
            Text(L10n.t("固件库为空；拖入或选择 .ipsw 后即可在此管理。"))
                .font(.system(size: 10.5))
                .foregroundStyle(visual.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
                .accessibilityIdentifier("r11-25-firmware-panel-empty")
        } else {
            LazyVStack(spacing: 0) {
                ForEach(visibleEntries) { entry in
                    row(entry)
                    if entry.id != visibleEntries.last?.id {
                        Rectangle()
                            .fill(visual.hairline)
                            .frame(height: 1)
                            .opacity(0.6)
                    }
                }
            }
        }
    }

    private func row(_ entry: FirmwareLibraryEntry) -> some View {
        let presentation = restore.firmwareLibraryRowPresentation(for: entry)
        let selected = selectedIDs.contains(entry.id)
        return HStack(spacing: 8) {
            Button {
                toggle(entry.id)
            } label: {
                Image(systemName: selected
                    ? "checkmark.circle.fill"
                    : "circle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(selected
                        ? visual.accentPrimary
                        : visual.textTertiary.opacity(0.6))
            }
            .buttonStyle(.plain)
            .help(selected ? L10n.t("取消选择") : L10n.t("选择"))
            .accessibilityLabel(
                selected ? L10n.t("取消选择") : L10n.t("选择"))
            .accessibilityIdentifier(
                "r11-25-firmware-select-\(entry.id.uuidString)")

            VStack(alignment: .leading, spacing: 2) {
                Text(presentation.title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(visual.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(presentation.title)
                Text(presentation.directoryPath)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(visual.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(presentation.directoryPath)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { toggle(entry.id) }

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([entry.url])
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(visual.textSecondary)
            }
            .buttonStyle(.plain)
            .help(L10n.t("在 Finder 中显示"))
            .disabled(entry.state != .available)
            .accessibilityIdentifier(
                "r11-25-firmware-reveal-\(entry.id.uuidString)")

            Text(presentation.ipswSizeText)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(visual.textSecondary)
                .frame(width: 66, alignment: .trailing)
                .lineLimit(1)
                .help(presentation.ipswSizeText)

            Text(presentation.locationBadge)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(badgeTone(entry))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(
                    badgeTone(entry).opacity(0.12),
                    in: Capsule())
                .frame(width: 82)
                .lineLimit(1)
                .help(presentation.locationBadge)
                .accessibilityIdentifier(
                    "r11-25-firmware-badge-\(entry.id.uuidString)")

            Text(presentation.prewarmStatusText)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(prewarmTone(presentation.prewarmStatusText))
                .frame(width: 112, alignment: .leading)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(presentation.prewarmStatusText)
                .accessibilityIdentifier(
                    "r11-25-firmware-prewarm-\(entry.id.uuidString)")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(
            selected ? visual.surfaceSubtle : Color.clear,
            in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(
            "r11-25-firmware-row-\(entry.id.uuidString)")
    }

    private func toggle(_ id: UUID) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
        feedback = ""
    }

    private func toggleSelectAll() {
        if allSelected {
            selectedIDs.removeAll()
        } else {
            selectedIDs = Set(visibleEntries.map(\.id))
        }
        feedback = ""
    }

    private func performPrewarm() {
        let ids = Array(selectedIDs)
        guard mutationAllowed, !ids.isEmpty, !isWorking else { return }
        isWorking = true
        feedback = ""
        Task { @MainActor in
            let result = await restore.batchEnqueuePrewarm(entryIDs: ids)
            isWorking = false
            feedbackIsError = result.queued == 0 && result.skipped > 0
            // R11.31.7（P1-4）：提示按原因分类计数，不把不同跳过原因合并成一个数字。
            feedback = result.summaryText.isEmpty
                ? L10n.t("没有条目加入预热队列（已预热或不满足预热条件）。")
                : result.summaryText
        }
    }

    private func performRelease() {
        let ids = Array(selectedIDs)
        guard mutationAllowed, !ids.isEmpty, !isWorking else { return }
        isWorking = true
        feedback = ""
        Task { @MainActor in
            let result = await restore.batchReleasePrewarm(entryIDs: ids)
            isWorking = false
            feedbackIsError = result.released == 0
            feedback = result.released > 0
                ? L10n.t("已释放 \(result.released) 个预热缓存，回收 \(Self.byteText(result.freedBytes))；原 IPSW 未删除。")
                : L10n.t("所选条目没有可释放的预热缓存。")
        }
    }

    private func performTrash() {
        let ids = Array(selectedIDs)
        guard mutationAllowed, !ids.isEmpty, !isWorking else { return }
        isWorking = true
        feedback = ""
        Task { @MainActor in
            do {
                let result = try await restore.batchTrash(entryIDs: ids)
                isWorking = false
                feedbackIsError = false
                selectedIDs.subtract(ids)
                feedback = L10n.t("已将 \(result.trashed) 个文件（\(Self.byteText(result.bytes))）移至系统废纸篓。")
            } catch {
                isWorking = false
                feedbackIsError = true
                feedback = L10n.t("批量移至废纸篓未完成：") + error.localizedDescription
            }
        }
    }

    private func badgeTone(_ entry: FirmwareLibraryEntry) -> Color {
        if entry.accessState == .cloudNotDownloaded {
            return visual.textSecondary
        }
        if entry.accessState == .unreadable {
            return visual.stateError
        }
        switch entry.state {
        case .available: return visual.stateSuccess
        case .missing, .ambiguous: return visual.stateDFU
        case .invalid: return visual.stateError
        }
    }

    private func prewarmTone(_ statusText: String) -> Color {
        if statusText.hasPrefix("已预热") { return visual.stateSuccess }
        if statusText.hasPrefix("预热中") || statusText.hasPrefix("排队中") {
            return visual.stateDFU
        }
        return visual.textTertiary
    }

    /// R11.31.2（B2）：渲染期只读内存身份，不再同步读取文件属性。
    private static func fileBytes(_ entry: FirmwareLibraryEntry) -> Int64 {
        guard let size = entry.fileIdentity?.sizeBytes else { return 0 }
        return Int64(clamping: size)
    }

    private static func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(
            fromByteCount: max(0, bytes),
            countStyle: .file)
    }
}

struct FirmwareRestoreWorkspaceView: View {
    @AppStorage(PrewarmEnginePreferences.enabledKey)
    private var prewarmEngineEnabled = PrewarmEnginePreferences.defaultEnabled
    @AppStorage("ui.forceOfficialCfgutilOnly")
    private var forceOfficialCfgutilOnly = false
    @EnvironmentObject private var device: DeviceControlModel
    @EnvironmentObject private var restore: RestoreWorkspaceModel
    @EnvironmentObject private var rawPersistenceSettings:
        RestoreRawPersistenceSettings
    @EnvironmentObject private var appearance: WorkbenchAppearancePreferences
    /// R11.32A（A1-6）：真实排版字号阶梯（实时日志字号同步生效）。
    @Environment(\.workbenchFontScale) private var workbenchFontScale
    @ObservedObject private var goldenBaselines = GoldenBaselineStore.shared
    /// R11.32A5（Track 2）：Track 1 发布的实时 USB 协商速率快照。只读消费，
    /// 视图不创建第二套监听器、不做 IOKit 查询。
    @ObservedObject private var usbLinkSpeedCenter = USBLinkSpeedCenter.shared
    /// R11.31.20（C2-UI）：Track A 提供的结构化 IOKit 移除事实（只读）。
    /// 由父层 `MinimalWorkbenchView` 唯一监事实例传入；本视图只读取匹配结果。
    @ObservedObject var usbHotplugMonitor: USBHotplugMonitor
    @Environment(\.colorScheme) private var colorScheme
    /// R11.31.20（C2-UI）：Apple 签名连通指示。夹具模式自动 `.skipped`、绝不联网；
    /// 只在 `.task` 里异步刷新，body 不做任何网络/磁盘阻塞。
    @StateObject private var appleSigningReachability =
        AppleSigningReachability()
    /// R11.31.20（B2-UI）：T2 完成后自动发送重启请求（持久化 opt-in，默认关闭）。
    @AppStorage(T2AutoRebootPreference.key)
    private var t2AutoRebootAfterCompletion = false
    @Binding var navigationPortID: String?
    /// P2-B：当前查看中的第二台设备（非活动 Restore 目标时为非 nil）。
    var viewedTarget: RestoreTarget? = nil
    var viewedPortKey: String? = nil
    var viewedTaskID: UUID? = nil
    var onClearViewedTask: () -> Void = {}
    var onOpenPortCalibration: () -> Void = {}
    let palette: WorkbenchPalette
    let increaseContrast: Bool
    @AppStorage("ui.restoreLogPanelFraction")
    private var restoreLogPanelFraction = RestoreLogPaneMetrics.defaultFraction
    @State private var showFileImporter = false
    @State private var showDeepRestore = false
    @State private var showStartConfirmation = false
    @State private var showReviveConfirmation = false
    @State private var showCancelConfirmation = false
    @State private var showForceKillConfirmation = false
    @State private var pendingCancelAttemptID: UUID?
    @State private var pendingForceKillAttemptID: UUID?
    @State private var showSecondaryForceKillConfirmation = false
    @State private var pendingSecondaryForceKillAttemptID: UUID?
    @State private var secondaryForceKillDeviceLabel = ""
    @State private var secondaryForceKillPortLabel = ""
    @State private var restoreActionFeedback: String?
    @State private var startFailureMessage = ""
    @AppStorage("ui.restoreCompletionSound") private var completionSoundEnabled = true
    @State private var lastPlayedSoundTaskID: UUID?
    @State private var copiedIdentityNotice = ""
    @State private var copyNoticeTask: Task<Void, Never>?
    @State private var showSecondaryStartConfirmation = false
    @State private var pendingSecondaryTargetID: String?
    @State private var pendingPrimaryTargetID: String?
    @State private var showSecondaryCancelConfirmation = false
    @State private var pendingSecondaryCancelAttemptID: UUID?
    @State private var secondaryCancelDeviceLabel = ""
    @State private var secondaryCancelPortLabel = ""
    @State private var rawExportFeedback = ""
    @State private var showRawExportFeedback = false
    /// R11.32A3（P1-6 UI）：raw archive 后台导出进行中（不阻塞主线程）。
    @State private var isExportingRawArchive = false
    @State private var restoreLogDragStartFraction: Double?
    @State private var restoreLogResizerHovered = false
    @State private var ui3DismissedFinishedTaskID: UUID?
    /// R11.30（P0-4）：成功结果横幅；`查看本次日志` 只切换到只读终态视图。
    @State private var ui3DismissedSuccessBannerID: UUID?
    @State private var ui3RequestedSuccessLogID: UUID?
    @State private var navigationContextPortID: String?
    @State private var navigationCandidateTargetID: String?
    @State private var showT2OnlineConfirmation = false
    @State private var pendingT2Operation: RestoreOperation = .revive
    @State private var t2UseLocalFirmware = false
    @State private var showUnknownAckConfirmation = false
    /// Last non-empty physical port selected while the default view follows the
    /// left control port. Kept only for terminal-result presentation.
    @State private var retainedFollowPortKey = ""
    /// R11.31.3（P2-2）：最近一次完整重扫结果的三态（本地捕获）。
    @State private var rescanSeverity: FirmwareRescanSeverity?
    /// R11.31.3（P1-4）：所选固件预热记录的异步快照。
    @State private var selectedFirmwarePrewarmRecord: PrewarmBundleRecord?
    /// R11.31.3（P1-4）：原始日志目录存在性异步快照（按目录路径缓存）。
    @State private var rawOutputDirectoryExists: [String: Bool] = [:]

    private var ipswType: UTType {
        UTType(filenameExtension: "ipsw") ?? .data
    }

    /// UI-2 直接复用 UI-1 的 V2 Token（`.precision` 为规范基线，其余样式沿用 palette）。
    private var visual: MRAVisualTokens {
        MRAVisualTokens.resolve(
            style: appearance.visualStyle,
            scheme: colorScheme,
            palette: palette)
    }

    var body: some View {
        Group {
            if restore.restoreMode == .deepDiagnosis {
                deepInlineWorkspace
            } else if restore.isRestoreTaskActive {
                // P0: active restore always wins over an empty re-enumerated port.
                activeRestoreLayout
            } else if restore.isRestoring {
                if let taskID = viewedTaskID {
                    if taskID == restore.currentTask?.id,
                       let task = restore.currentTask {
                        secondaryLiveLayout(task, target: task.target)
                    } else if let secondary = restore.secondaryTask,
                              secondary.attemptID == taskID {
                        secondaryLiveLayout(secondary, target: secondary.target)
                    } else if let canceled = ui3CanceledTaskForPreparation {
                        canceledPreparationLayout(
                            target: canceled.target,
                            canceled: canceled)
                    } else if let finished = ui3FinishedTaskForViewing {
                        ui3TaskWorkspace(finished)
                    } else {
                        activeRestoreLayout
                    }
                } else if viewedPortKey != nil {
                    if let target = viewedTarget {
                        if target.id == restore.currentTask?.target.id,
                           let task = restore.currentTask {
                            secondaryLiveLayout(task, target: target)
                        } else if let secondary = restore.secondaryTask,
                                  secondary.target.id == target.id {
                            secondaryLiveLayout(secondary, target: target)
                        } else if let canceled = ui3CanceledTaskForPreparation {
                            canceledPreparationLayout(
                                target: canceled.target,
                                canceled: canceled)
                        } else if let finished = ui3FinishedTaskForViewing {
                            ui3TaskWorkspace(finished)
                        } else {
                            devicePreparationLayout(target: target)
                        }
                    } else if let canceled = ui3CanceledTaskForPreparation {
                        canceledPreparationLayout(
                            target: canceled.target,
                            canceled: canceled)
                    } else if let finished = ui3FinishedTaskForViewing {
                        ui3TaskWorkspace(finished)
                    } else {
                        emptyPortView
                    }
                } else if let target = viewedTarget {
                    if target.id == restore.currentTask?.target.id,
                       let task = restore.currentTask {
                        secondaryLiveLayout(task, target: target)
                    } else if let secondary = restore.secondaryTask,
                              secondary.target.id == target.id {
                        secondaryLiveLayout(secondary, target: target)
                    } else if let canceled = ui3CanceledTaskForPreparation {
                        canceledPreparationLayout(
                            target: canceled.target,
                            canceled: canceled)
                    } else if let finished = ui3FinishedTaskForViewing {
                        ui3TaskWorkspace(finished)
                    } else {
                        devicePreparationLayout(target: target)
                    }
                } else if viewedTaskID == nil {
                    emptyPortView
                } else if let task = restore.currentTask {
                    secondaryLiveLayout(task, target: task.target)
                } else {
                    activeRestoreLayout
                }
            } else if let successLog = ui3RequestedSuccessLogTask {
                // R11.30（P0-4）：成功后被点开的只读终态日志（冻结 attemptID）。
                ui3TaskWorkspace(successLog)
            } else if let success = ui3SuccessTaskForBanner {
                // R11.30（P0-4）：无报错成功 → 自动回准备界面 + 绿色结果横幅。
                ui3SuccessReturnLayout(success)
            } else if let finished = ui3FinishedTaskForViewing {
                // R11.30（P0-4）：FAILED / CANCELED / UNKNOWN 原地锁死在终态日志界面。
                ui3TaskWorkspace(finished)
            } else if viewedPortKey != nil,
                      viewedTaskID == nil {
                if let target = viewedTarget {
                    devicePreparationLayout(target: target)
                } else {
                    emptyPortView
                }
            } else if viewedTaskID == nil,
                      let target = viewedTarget {
                devicePreparationLayout(target: target)
            } else if viewedPortKey != nil,
                      viewedTaskID == nil,
                      let target = restore.selectedTarget {
                devicePreparationLayout(target: target)
            } else if viewedTaskID == nil {
                emptyPortView
            } else if let target = viewedTarget ?? restore.selectedTarget {
                devicePreparationLayout(target: target)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            if let viewedTarget,
                               restore.firmwareDraft(for: viewedTarget) != nil {
                                savedDraftSection(target: viewedTarget)
                            }
                            targetSection
                                .id("restore-target")
                            navigationCandidateSection
                            firmwareSection
                                .id("restore-firmware")
                            currentTaskSection(
                                showsActions: !restore.isRestoreTaskActive)
                            PortRecentTaskSummaryView(
                                portKey: historyPortKey,
                                hasCurrentDevice: restore.selectedTarget != nil,
                                currentActiveTaskID: restore.currentAttemptID,
                                palette: palette,
                                increaseContrast: increaseContrast)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onAppear {
                        consumeNavigationRequest(scrollProxy: proxy)
                    }
                    .onChange(of: navigationPortID) { _, _ in
                        consumeNavigationRequest(scrollProxy: proxy)
                    }
                    .onChange(of: restore.availableTargets) { _, _ in
                        consumeNavigationRequest(scrollProxy: proxy)
                    }
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if restore.canCancelRestoreTask {
                            preparationCancelInset
                        } else if restore.isFinalizingRestoreEvidence {
                            finalizingEvidenceInset
                        }
                    }
                }
            }
        }
        .onKeyPress(.return) {
            // Deep mode has no hidden Return shortcut; never let a stale
            // keyboard path start a destructive operation.
            restore.restoreMode == .deepDiagnosis ? .handled : .ignored
        }
        .onAppear {
            restore.refreshRawSaveSelectionFromSettingsIfNeeded()
            if !restore.isRestoreTaskActive {
                restore.refreshTargets()
            }
            if !device.selectedLiveKey.isEmpty {
                retainedFollowPortKey = device.selectedLiveKey
            }
        }
        .onChange(of: device.selectedLiveKey) { _, newValue in
            if !newValue.isEmpty {
                retainedFollowPortKey = newValue
            }
        }
        .onChange(of: viewedPortKey) { _, _ in
            ui3DismissedFinishedTaskID = nil
            startFailureMessage = ""
        }
        .onChange(of: viewedTaskID) { _, _ in
            ui3DismissedFinishedTaskID = nil
            startFailureMessage = ""
        }
        .onChange(of: restore.selectedTargetID) { _, _ in
            startFailureMessage = ""
        }
        .onChange(of: restore.isRestoreTaskActive) { _, active in
            // R11.25：Restore 期间暂停固件实时追踪，结束后补扫并恢复订阅。
            restore.syncFirmwareRealtimeTrackingForTaskState()
            if !active { restore.resumeDeferredFirmwareDiscoveryIfNeeded() }
        }
        .onChange(
            of: rawPersistenceSettings.autoSaveRestoreRawLogs
        ) { _, _ in
            restore.refreshRawSaveSelectionFromSettingsIfNeeded()
        }
        .task {
            await restore.loadRestoreHistory()
            await restore.loadFirmwareLibrary()
            // R11.25：视图出现后才启动固件实时追踪（事件驱动 + 防抖）。
            restore.startFirmwareRealtimeTracking()
        }
        .task {
            // R11.31.20（C2-UI）：连通指示只在需要时探测一次（60s TTL）；
            // 夹具模式直接跳过，不发起任何网络请求。
            await appleSigningReachability.refreshIfNeeded()
        }
        .task(id: restore.firmwareURL) {
            guard let url = restore.firmwareURL,
                  restore.selectedTarget?.chipID != 0x8012 else { return }
            await device.applyIPSWBuildManifestCatalog(url: url)
        }
        .task(id: selectedFirmwarePrewarmSnapshotKey) {
            await refreshSelectedFirmwarePrewarmSnapshot()
        }
        .onReceive(PrewarmBundleManager.shared.$indexedIPSWPaths) { _ in
            Task { @MainActor in
                await refreshSelectedFirmwarePrewarmSnapshot()
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [ipswType],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            Task { await restore.loadFirmware(url: url) }
        }
        .overlay(alignment: .bottom) {
            if let restoreActionFeedback {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(restoreActionFeedback)
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(2)
                    Spacer(minLength: 6)
                    Button(L10n.t("关闭")) {
                        self.restoreActionFeedback = nil
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.orange.opacity(0.45)))
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                .accessibilityIdentifier("restore-action-feedback")
            }
        }
        // R11.32A3（P1-6 UI）：导出期间可见的状态提示；磁盘与压缩工作在后台。
        .overlay(alignment: .bottom) {
            if isExportingRawArchive {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.t("正在后台导出原始日志…（主线程保持可响应）"))
                        .font(.system(size: 10.5, weight: .medium))
                    Spacer(minLength: 6)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.secondary.opacity(0.35)))
                .padding(.horizontal, 16)
                .padding(.bottom, 52)
                .accessibilityIdentifier("restore-raw-export-progress")
            }
        }
        .alert(L10n.t("确认抹除并恢复？"), isPresented: $showStartConfirmation) {
            Button(L10n.t("抹除并恢复"), role: .destructive) {
                if let targetID = pendingPrimaryTargetID {
                    Task { _ = await restore.beginRestoreOnlyAfterConfirmation(
                        targetID: targetID) }
                }
            }
            Button(L10n.t("取消"), role: .cancel) {
                restore.invalidateRestoreConfirmation()
            }
        } message: {
            confirmationMessage
        }
        .alert(L10n.t("确认修复固件并保留资料？"), isPresented: $showReviveConfirmation) {
            Button(L10n.t("修复固件（保留资料）")) {
                if let targetID = pendingPrimaryTargetID {
                    Task { _ = await restore.beginReviveAfterConfirmation(
                        targetID: targetID) }
                }
            }
            Button(L10n.t("取消"), role: .cancel) {
                restore.invalidateRestoreConfirmation()
            }
        } message: {
            Text(reviveConfirmationMessage)
        }
        .confirmationDialog(
            pendingT2Operation == .revive
                ? L10n.t("确认联网唤醒 Revive？")
                : L10n.t("确认联网恢复 Restore？"),
            isPresented: $showT2OnlineConfirmation,
            titleVisibility: .visible
        ) {
            if pendingT2Operation == .revive {
                Text(L10n.t("修复固件 (Revive) 由官方 cfgutil 在线获取签名固件（保留资料），无需本地 IPSW。"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // R11.31.20（B2-UI）：偏好开启时在确认弹窗内预告自动重启。
            if t2AutoRebootPreferenceEnabledForNotice {
                Text(L10n.t("本次完成后将自动发送重启请求"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(pendingT2Operation == .revive
                ? L10n.t("联网唤醒 Revive（保留数据）")
                : L10n.t("联网恢复 Restore（抹除整机）"),
                   role: pendingT2Operation == .revive ? nil : .destructive) {
                Task { @MainActor in
                    _ = await restore.beginT2OnlineAfterConfirmation()
                }
            }
            Button(L10n.t("取消"), role: .cancel) {
                restore.clearT2OnlineConfirmation()
            }
        } message: {
            Text(pendingT2Operation == .revive
                ? L10n.t("联网唤醒会尝试保留用户数据，但仍可能因服务器或 BridgeOS 状态失败；本机不执行真机操作。")
                : L10n.t("联网恢复会抹除目标 Mac 内部 SSD 全部数据并销毁加密密钥，完成后需要联网重装 macOS。此操作不可撤销。"))
        }
        .confirmationDialog(
            L10n.t("正在执行固件恢复，请求取消可能中断写入并导致设备停留在恢复/DFU 模式，确定请求取消吗？"),
            isPresented: $showCancelConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.t("请求取消恢复"), role: .destructive) {
                confirmCancelRestore()
            }
            Button(L10n.t("继续等待"), role: .cancel) {}
        }
        .confirmationDialog(
            L10n.t("强制结束无响应进程会中断当前写入，原始输出可能不完整。确定继续吗？"),
            isPresented: $showForceKillConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.t("强制结束"), role: .destructive) {
                confirmForceKillRestore()
            }
            Button(L10n.t("取消"), role: .cancel) {}
        }
        .confirmationDialog(
            L10n.t("强制结束 \(secondaryForceKillDeviceLabel) 的 Restore？仅作用于冻结的次任务，不影响另一台。"),
            isPresented: $showSecondaryForceKillConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.t("强制结束 \(secondaryForceKillDeviceLabel)"), role: .destructive) {
                guard let captured = pendingSecondaryForceKillAttemptID else { return }
                pendingSecondaryForceKillAttemptID = nil
                restore.forceKillSecondaryRestore(attemptID: captured)
            }
            Button(L10n.t("取消"), role: .cancel) {}
        }
        .confirmationDialog(
            unifiedStartConfirmationTitle,
            isPresented: $showSecondaryStartConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.t("开始此设备的 Restore")) {
                startSecondaryConfirmed()
            }
            Button(L10n.t("取消"), role: .cancel) {
                restore.invalidateRestoreConfirmation()
            }
        } message: {
            Text(unifiedStartConfirmationMessage)
        }
        .alert(L10n.t("原始日志导出"), isPresented: $showRawExportFeedback) {
            Button(L10n.t("好"), role: .cancel) {}
        } message: {
            Text(rawExportFeedback)
        }
        .confirmationDialog(
            L10n.t("取消 \(secondaryCancelDeviceLabel) 的 Restore？仅作用于打开弹窗时冻结的任务，不影响另一台。"),
            isPresented: $showSecondaryCancelConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.t("请求取消 \(secondaryCancelDeviceLabel)"), role: .destructive) {
                confirmSecondaryCancel()
            }
            Button(L10n.t("继续等待"), role: .cancel) {}
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if restore.unknownRestoreTransactionLocked {
                unknownRestoreBanner
            }
        }
        .confirmationDialog(
            L10n.t("已人工核实设备状态？"),
            isPresented: $showUnknownAckConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.t("已人工核实设备状态，解除锁定"), role: .destructive) {
                _ = restore.acknowledgeUnknownRestoreTransaction()
            }
            Button(L10n.t("取消"), role: .cancel) {}
        } message: {
            Text(L10n.t("解除后会重新允许 Restore/Revive/T2。请先确认设备已脱离 DFU/恢复模式、没有其他刷机进程或助手仍在运行。"))
        }
    }

    private var unknownRestoreBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("上次刷机状态未知，已禁止新刷机"))
                    .font(.system(size: 11, weight: .semibold))
                Text(L10n.t("保留事务日志；仅可观察/导出证据。请人工核实设备状态后再解除。"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                if !restore.unknownRestoreActiveProcesses.isEmpty {
                    Text(L10n.t("检测到活跃刷机进程：")
                         + restore.unknownRestoreActiveProcesses.joined(separator: "、"))
                        .font(.system(size: 9))
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
                // R11.31.20b（P1-1）：不可解锁时必须直接展示原因，
                // 绝不让按钮「点了没反应」。
                if !restore.unknownRestoreAckDisabledReason.isEmpty {
                    Text(restore.unknownRestoreAckDisabledReason)
                        .font(.system(size: 9))
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                        .accessibilityIdentifier(
                            "r11-unknown-ack-disabled-reason")
                }
            }
            Spacer()
            Button(L10n.t("已人工核实设备状态，解除锁定")) {
                showUnknownAckConfirmation = true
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
            Rectangle().fill(Color.orange.opacity(0.45)).frame(height: 1)
        }
    }

    private var unifiedStartConfirmationTitle: String {
        guard let token = restore.frozenRestoreConfirmation else {
            return L10n.t("开始此设备的 Restore？")
        }
        let target = restore.availableTargets.first {
            $0.id == token.targetID
        }
        return L10n.t("开始此设备的 Restore？") + "\n"
            + (target?.portDisplayName ?? token.portKey ?? "")
            + " · ECID " + token.canonicalECID
            + "\n" + token.ipswURL.lastPathComponent
    }

    /// 冻结端口/ECID/IPSW 已由标题读自 `restore.frozenRestoreConfirmation`；
    /// 这里只补充擦除风险，不重复、不编造任何身份值。
    private var unifiedStartConfirmationMessage: String {
        L10n.t("Restore 会抹除目标 Mac 上的数据。本工具不会自动开始，也不会检测到设备后自动刷机。")
    }

    private func exportRawArchive(attemptID: UUID) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.zip]
        if UIFixture.isActive, let isolatedRoot = UIFixture.isolatedRoot {
            panel.directoryURL = isolatedRoot
        }
        panel.nameFieldStringValue =
            "MRA-Restore-raw-\(attemptID.uuidString.prefix(8)).zip"
        // R11.32A3（P1-6 UI）：非阻塞 sheet + Track 1 异步导出切分
        // （attemptID/归档/目的 URL 在主线程冻结，ditto 与逐文件读取在后台）。
        NonBlockingPanel.present(panel) { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                isExportingRawArchive = true
                defer { isExportingRawArchive = false }
                do {
                    try await restore.exportRawArchiveAsync(
                        attemptID: attemptID,
                        to: url)
                    if let status = restore.rawArchiveExportStatus?.message,
                       !status.isEmpty {
                        rawExportFeedback = status
                    } else {
                        rawExportFeedback = L10n.t(
                            "已导出到 \(url.path)")
                    }
                } catch {
                    rawExportFeedback = error.localizedDescription
                }
                showRawExportFeedback = true
            }
        }
    }

    private func startSecondaryConfirmed() {
        guard let targetID = pendingSecondaryTargetID else {
            UIFixture.debugEvent("B_CONFIRM_ACTION_ENTER", "target=nil")
            startFailureMessage = L10n.t("目标已变化，未启动 Restore。")
            return
        }
        UIFixture.debugEvent("B_CONFIRM_ACTION_ENTER", "target=\(targetID)")
        pendingSecondaryTargetID = nil
        startFailureMessage = ""
        Task { @MainActor in
            UIFixture.debugEvent("B_START_HANDLER_ENTER", "target=\(targetID)")
            let ok = await restore.beginRestoreOnlyAfterConfirmation(
                targetID: targetID)
            if !ok {
                startFailureMessage = restore.errorMessage.isEmpty
                    ? L10n.t("Restore 未能启动，请检查目标设备与固件兼容性。")
                    : restore.errorMessage
            } else {
                startFailureMessage = ""
            }
            let count = (restore.currentTask == nil ? 0 : 1)
                + (restore.secondaryTask == nil ? 0 : 1)
            UIFixture.debugEvent(
                "B_START_HANDLER_RESULT",
                "ok=\(ok) count=\(count) shares=\(restore.activeLeaseShareCount) err=\(restore.errorMessage.prefix(80))")
        }
    }

    private func confirmSecondaryCancel() {
        guard let captured = pendingSecondaryCancelAttemptID else { return }
        pendingSecondaryCancelAttemptID = nil
        guard restore.secondaryAttemptID == captured
                || restore.secondaryTask?.attemptID == captured else {
            restoreActionFeedback = L10n.t("任务已变化，取消未执行。")
            return
        }
        restore.cancelRestore(attemptID: captured)
    }

    /// P2-A1：取消/强杀以"打开确认时捕获的 attempt UUID"为准，
    /// 确认期间任务变化则拒绝执行，避免打到别的任务。
    private func confirmCancelRestore() {
        guard let captured = pendingCancelAttemptID else { return }
        guard restore.currentAttemptID == captured,
              restore.canCancelRestoreTask else {
            restoreActionFeedback = L10n.t("任务已变化，取消未执行")
            pendingCancelAttemptID = nil
            return
        }
        restore.cancelRestore()
        pendingCancelAttemptID = nil
    }

    private func confirmForceKillRestore() {
        guard let captured = pendingForceKillAttemptID else { return }
        // `isRestoreTaskActive` 在 FINALIZING 期间仍为 true；强杀必须要求进程仍在运行
        // 且结果尚未落定，否则只给明确反馈，绝不触发。
        guard restore.currentAttemptID == captured,
              restore.isRestoring,
              restore.canCancelRestoreTask else {
            restoreActionFeedback = L10n.t("任务已结束，强杀未执行")
            pendingForceKillAttemptID = nil
            return
        }
        restore.forceKillRestore()
        pendingForceKillAttemptID = nil
    }

    private var historyPortKey: String? {
        restore.currentTask?.target.portKey ?? restore.selectedTarget?.portKey
    }

    private func consumeNavigationRequest(
        scrollProxy: ScrollViewProxy
    ) {
        guard !restore.isRestoreTaskActive,
              let navigationPortID else {
            return
        }
        restore.refreshTargets()
        navigationContextPortID = navigationPortID
        navigationCandidateTargetID = RestoreNavigationTargetResolver.uniqueTargetID(
            in: restore.navigationTargetInventory,
            matchingPortID: navigationPortID)
        self.navigationPortID = nil
        scrollToFirmwarePreparation(scrollProxy: scrollProxy)
    }

    private func scrollToFirmwarePreparation(
        scrollProxy: ScrollViewProxy
    ) {
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.16)) {
                scrollProxy.scrollTo("restore-firmware", anchor: .top)
            }
        }
    }

    // MARK: - P2-B 第二台设备的独立固件草稿

    private func draftStatusText(
        _ status: RestoreFirmwareDraftStatus?
    ) -> String {
        guard let status else { return L10n.t("还没有为这台设备准备固件。") }
        switch status {
        case .ready:
            if restore.isRestoreTaskActive {
                return L10n.t("固件准备完成，可启动此设备；另一台继续运行。")
            }
            return L10n.t("固件准备完成，可启动此设备。")
        case .requiresReverification:
            return L10n.t("状态已变化，需重新核验后才能使用。")
        case .unusable(let reason):
            switch reason {
            case .deviceMissing:
                return L10n.t("当前未检测到可靠设备身份，不能确认固件归属。")
            case .deviceChanged:
                return L10n.t("该草稿属于另一台设备，不可用于当前设备。")
            case .connectionChanged:
                return L10n.t("设备连接代际已变化，需重新核验。")
            case .fileChanged:
                return L10n.t("固件文件已被替换或移动，需重新选择。")
            case .firmwareInvalid:
                return L10n.t("固件未通过验证，不能用于启动。")
            case .compatibilityUnverified:
                return L10n.t("兼容性未确认，需人工核验后才能使用。")
            case .ownershipAmbiguous:
                return L10n.t("端口归属不唯一，不能自动绑定该草稿。")
            }
        }
    }

    private var emptyPortView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "cable.connector.slash")
                        .foregroundStyle(.orange)
                    Text(L10n.t("未连接 DFU 设备（可先管理与预热本地固件）"))
                        .font(.system(size: 14, weight: .semibold))
                }
                Text(L10n.t("本地固件库、扫描、拖入、批量预热/释放、批量废纸篓与官方签名查询仍可用；修复和恢复需先将目标 Mac 置入 DFU 模式。"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                if restore.visibleFirmwareLibraryEntries.isEmpty {
                    FirmwareDropZoneView()
                }
                HStack(spacing: 8) {
                    Button(L10n.t("选择本地 IPSW…")) { showFileImporter = true }
                        .buttonStyle(.borderedProminent)
                    Button(L10n.t("刷新固件库")) {
                        Task { await restore.loadFirmwareLibrary(force: true) }
                    }
                    .buttonStyle(.bordered)
                }
                // R11.25：无 DFU/Recovery 设备时固件库仍是完整可管理的一等视图，
                // 不要求先选中设备。
                FirmwareLibraryBatchPanel(
                    restore: restore,
                    visual: visual,
                    onAddDirectory: { chooseFirmwareDirectory() },
                    onRescan: { runFirmwareRescan() })
                // R11.31.2（A3）：真实完整重扫的进度与完成反馈，单行不截断。
                if restore.isRescanning {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text(L10n.t("正在重新扫描固件库…"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("r11-31-2-rescan-progress")
                } else if let summary = rescanFeedbackSummary {
                    Text(L10n.t(summary))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(FirmwareRescanSummaryPalette.color(
                            for: rescanFeedbackSeverity ?? .success,
                            visual: visual))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("r11-31-2-rescan-summary")
                }
                Text(L10n.t("请先将目标 Mac 置入 DFU 模式。"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.orange)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(24)
        }
        .accessibilityIdentifier("restore-empty-port")
    }

    // MARK: - R11.31.3（P2-2）：完整重扫入口与三态反馈

    /// 两处「重新扫描」共享同一个完整重扫管线，并把结果三态捕获到本地
    /// `@State`；扫描中由 `restore.isRescanning` 驱动转圈与禁用防重复。
    private func runFirmwareRescan() {
        Task { @MainActor in
            let outcome = await restore.rescanFirmwareLibrary()
            rescanSeverity = FirmwareRescanSeverity.resolve(outcome: outcome)
        }
    }

    private var rescanFeedbackSummary: String? {
        restore.lastRescanSummary
    }

    private var rescanFeedbackSeverity: FirmwareRescanSeverity? {
        FirmwareRescanSeverity.resolve(summary: restore.lastRescanSummary)
            ?? rescanSeverity
    }

    private var rescanFeedbackPresentation: FirmwareRescanFeedback? {
        guard let summary = rescanFeedbackSummary else { return nil }
        return FirmwareRescanFeedback(
            summary: summary,
            severity: rescanFeedbackSeverity ?? .success)
    }

    /// R11.31.8（D8.2）：当前/最近一次任务的路由回退原因（准备区直接可见）。
    /// 只读任务快照；不改变原始日志、终态投影或路由语义。
    private func prepPrewarmFallbackReason(
        target: RestoreTarget
    ) -> String? {
        let candidates = [
            restore.currentTask,
            restore.lastCompletedTaskSnapshot,
            restore.secondaryTask,
            restore.lastSecondaryTaskSnapshot,
        ].compactMap { $0 }
            .filter { $0.target.id == target.id }
        for snapshot in candidates {
            if let reason = Self.normalizedPrewarmFallbackReason(
                snapshot.prewarmFallbackReason) {
                return reason
            }
        }
        return nil
    }

    private static func normalizedPrewarmFallbackReason(
        _ reason: String?
    ) -> String? {
        let trimmed = reason?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// R11.31.8（D8.2）：预热回退原因必须在准备/任务状态区直接可见，
    /// 不能只藏在折叠的「任务详情」里；也不改写原始日志/终态投影。
    private func prewarmFallbackNotice(
        _ reason: String
    ) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(visual.stateDFU)
            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.t("预热回退：\(reason)"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(visual.stateDFU)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("r11-31-8-prewarm-fallback")
                Text(L10n.t("已自动切回官方 cfgutil；预热缓存未参与该次 Restore。"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(visual.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(visual.stateDFU.opacity(0.10))
    }

    @ViewBuilder
    private func devicePreparationLayout(target: RestoreTarget) -> some View {
        if let secondary = restore.secondaryTask {
            secondaryLiveLayout(secondary, target: target)
        } else {
        let draft = restore.firmwareDraft(for: target)
        // R11.32A4（Track 3）：`firmwareDraftStatus` 的磁盘复核已由 Track 2 在
        // 模型内部移到后台合并（同步签名保持可用），渲染期只读结果快照。
        let status = restore.firmwareDraftStatus(for: target)
        let primaryMode = restore.currentTask == nil
            && restore.secondaryTask == nil
        let summary = prepSummary(
            target: target,
            draft: draft,
            primaryMode: primaryMode)
            VStack(spacing: 0) {
                if let active = restore.currentTask {
                    prepActiveTaskBar(active)
                }
                prepIdentitySection(target: target)
                if let fallback = prepPrewarmFallbackReason(target: target) {
                    prewarmFallbackNotice(fallback)
                }
                if target.chipID == 0x8012, !t2UseLocalFirmware {
                    prepDivider
                    t2OnlineSection(target: target)
                } else {
                    prepDivider
                    prepCompactFirmwareRow(
                        target: target,
                        draft: draft,
                        primaryMode: primaryMode,
                        summary: summary)
                    prepDivider
                    prepFirmwareLibrarySection(
                        target: target,
                        draft: draft,
                        primaryMode: primaryMode,
                        summary: summary)
                    prepDivider
                    prepActionBar(
                        target: target,
                        draft: draft,
                        status: status,
                        primaryMode: primaryMode,
                        summary: summary)
                    if target.chipID == 0x8012 {
                        Button(L10n.t("返回联网 BridgeOS")) {
                            t2UseLocalFirmware = false
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 10))
                    }
                }
            }
            .frame(
                maxWidth: .infinity,
                maxHeight: .infinity,
                alignment: .topLeading)
            .background(visual.canvasPrimary)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("p2b-second-device-draft")
            .task(id: target.id) {
                t2UseLocalFirmware = false
                if restore.currentTask == nil, restore.secondaryTask == nil {
                    restore.selectTarget(id: target.id)
                } else {
                    _ = restore.revalidateDraftIfSameDevice(for: target)
                    await restore.autoPrepareDraft(for: target)
                }
            }
            .onChange(of: target.connectionGeneration) { _, _ in
                _ = restore.revalidateDraftIfSameDevice(for: target)
            }
        }
    }

    /// UI-3.1：CANCELED 的只读准备态。绕开 devicePreparationLayout 的
    /// secondaryTask 抢占与 .task（selectTarget/autoPrepareDraft/revalidate）。
    private func canceledPreparationLayout(
        target: RestoreTarget,
        canceled: RestoreTaskSnapshot
    ) -> some View {
        let isPrimaryTask = canceled.attemptID
            == restore.lastCompletedTaskSnapshot?.attemptID
        let draft = restore.firmwareDraft(for: target)
        // R11.32A4（Track 3）：同 devicePreparationLayout，磁盘复核在 Track 2
        // 模型内部后台完成，此处不触发同步 I/O。
        let status = restore.firmwareDraftStatus(for: target)
        let summary = prepSummary(
            target: target,
            draft: draft,
            primaryMode: isPrimaryTask)
        return VStack(spacing: 0) {
            prepIdentitySection(target: target)
            if let fallback = Self.normalizedPrewarmFallbackReason(
                canceled.prewarmFallbackReason) {
                prewarmFallbackNotice(fallback)
            }
            prepDivider
            prepCompactFirmwareRow(
                target: target,
                draft: draft,
                primaryMode: isPrimaryTask,
                summary: summary)
            prepDivider
            prepFirmwareLibrarySection(
                target: target,
                draft: draft,
                primaryMode: isPrimaryTask,
                summary: summary)
            prepDivider
            prepActionBar(
                target: target,
                draft: draft,
                status: status,
                primaryMode: isPrimaryTask,
                summary: summary)
        }
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: .topLeading)
        .background(visual.canvasPrimary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ui3-canceled-prep")
    }

    private var restoreModePicker: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            Picker("", selection: $restore.restoreMode) {
                Text(L10n.t("标准恢复")).tag(RestoreWorkspaceMode.standard)
                Text(L10n.t("深度诊断"))
                    .tag(RestoreWorkspaceMode.deepDiagnosis)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            // R11.31.20（C4）：恢复模式分段控件放大到常规尺寸，与其它
            // 常规尺寸控件一致；identifier/行为不变。
            .controlSize(RestoreModePickerMetrics.controlSize)
            .tint(restore.restoreMode == .deepDiagnosis
                ? visual.stateDFU : visual.accentPrimary)
            .disabled(restore.isRestoreTaskActive
                || ActiveOperationCoordinator.shared.isBusy)
            .accessibilityIdentifier("restore-mode-picker")
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
    }

    @ViewBuilder
    private var deepInlineWorkspace: some View {
        let target = viewedTarget ?? restore.selectedTarget
        VStack(spacing: 0) {
            restoreModePicker
            if let target, target.chipID == 0x8012 {
                VStack(alignment: .leading, spacing: 8) {
                    Label(L10n.t("T2 不支持深度诊断"), systemImage: "nosign")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(visual.stateDFU)
                    Text(L10n.t("深度诊断仅适用于 Apple Silicon 机型；T2 请使用标准恢复的联网 Revive/Restore，或手动指定本地 BridgeOS IPSW。"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: .topLeading)
                .padding(20)
            } else {
                if let deepModel = restore.deepSessionModel {
                    DeepRestoreSheet(
                        model: deepModel,
                        device: device,
                        restore: restore,
                        onOpenPortCalibration: onOpenPortCalibration,
                        inline: true)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onAppear {
                            _ = restore.ensureDeepSessionModel(device: device)
                        }
                }
            }
        }
        .background(visual.canvasPrimary)
        .accessibilityIdentifier("deep-restore-inline")
    }

    private func t2OnlineSection(target: RestoreTarget) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label(L10n.t("联网自动恢复 BridgeOS"),
                      systemImage: "network")
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 4)
                Text("CPID 0x8012")
                    .font(MRAFont.mono(10))
                    .foregroundStyle(visual.textTertiary)
            }
            Text(L10n.t("使用 Apple Configurator 联网恢复 BridgeOS；不会向本工具传入本地 IPSW。"))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if restore.t2OnlineDisabledReason.isEmpty {
                Text(L10n.t("Revive 尝试保留数据；Restore 会抹除内部 SSD 与加密密钥，完成后需联网重装 macOS。"))
                    .font(.system(size: 10))
                    .foregroundStyle(visual.stateDFU)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(L10n.t(restore.t2OnlineDisabledReason))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(visual.stateDFU)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button(L10n.t("联网唤醒 Revive（保留数据）")) {
                    guard restore.freezeT2OnlineConfirmation(
                        targetID: target.id, operation: .revive) else { return }
                    pendingT2Operation = .revive
                    showT2OnlineConfirmation = true
                }
                .buttonStyle(.borderedProminent)
                .disabled(!restore.canStartT2Online)
                .accessibilityIdentifier("t2-online-revive")

                Button(L10n.t("联网恢复 Restore（抹除整机）")) {
                    guard restore.freezeT2OnlineConfirmation(
                        targetID: target.id, operation: .restore) else { return }
                    pendingT2Operation = .restore
                    showT2OnlineConfirmation = true
                }
                .buttonStyle(.borderedProminent)
                .tint(visual.stateError)
                .disabled(!restore.canStartT2Online)
                .accessibilityIdentifier("t2-online-restore")

                Spacer(minLength: 0)
            }
            Button(L10n.t("手动指定本地 BridgeOS IPSW…")) {
                t2UseLocalFirmware = true
                showFileImporter = true
            }
            .buttonStyle(.link)
            .font(.system(size: 10.5))
            .accessibilityIdentifier("t2-local-bridgeos-override")
            Divider()
            // R11.31.20（B2-UI）：T2 完成后可选自动重启（持久化 opt-in，默认关）。
            Toggle(L10n.t("T2 完成后自动发送重启请求"),
                   isOn: $t2AutoRebootAfterCompletion)
                .toggleStyle(.switch)
                .controlSize(.small)
                .help(L10n.t("默认关闭。仅当权威成功、恢复进程完全退出且冻结端口三元组仍一致时，延迟约 2 秒发送一次重启请求；失败不重试，且绝不广播。"))
                .accessibilityIdentifier("t2-auto-reboot-after-completion")
            signingReachabilityRow
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(visual.surfaceSubtle)
        .accessibilityIdentifier("t2-online-card")
    }

    /// R11.31.20（C2-UI）：Apple 签名连通指示（诚实标注：非刷机成功保证）。
    private var signingReachabilityRow: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(signingReachabilityTone)
                .frame(width: 5, height: 5)
            Text(L10n.t("Apple 签名") + "："
                 + appleSigningReachability.shortStatusText)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(visual.textSecondary)
            Text("· " + L10n.t("仅作连通指示，非刷机成功保证"))
                .font(.system(size: 9))
                .foregroundStyle(visual.textTertiary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .help(appleSigningReachability.annotationText)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ui3-apple-signing-reachability")
    }

    private var signingReachabilityTone: Color {
        switch appleSigningReachability.state {
        case .reachable: return visual.stateSuccess
        case .checking: return visual.accentPrimary
        case .unreachable: return visual.stateError
        case .unknown, .skipped: return visual.textTertiary
        }
    }

    private var prepDivider: some View {
        Rectangle()
            .fill(visual.hairline)
            .frame(height: visual.dividerThickness)
    }

    // MARK: - UI-2 四段式统一准备态

    private func prepActiveTaskBar(_ active: RestoreTaskSnapshot) -> some View {
        let progress = RestoreStageProgressPresentation(task: active)
        return HStack(spacing: 8) {
            Image(systemName: "bolt.horizontal.circle")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(visual.stateDFU)
            Text(L10n.t("A 正在 Restore") + " · "
                + active.target.portDisplayName + " · "
                + L10n.t(progress.phaseText))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 6)
            if restore.canCancelRestoreTask {
                Button(L10n.t("取消 A 的 Restore…")) {
                    pendingCancelAttemptID = restore.currentAttemptID
                    showCancelConfirmation = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("restore-cancel-visible")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(visual.stateDFU.opacity(0.10))
        .overlay(alignment: .bottom) {
            Rectangle().fill(visual.hairline).frame(height: 1)
        }
        .accessibilityIdentifier("p2b-active-task-bar")
    }

    private func prepIdentitySection(target: RestoreTarget) -> some View {
        let port = device.orderedDisplayPorts.first {
            $0.id == target.portKey
        }
        let repairCode = RepairCodeCatalog.aNumber(
            cpid: target.chipID,
            bdid: target.boardID)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(L10n.localizedPortName(target.portDisplayName))
                    .font(MRAFont.title(14))
                    .foregroundStyle(visual.textPrimary)
                    .lineLimit(1)
                    .accessibilityIdentifier("ui2-prep-identity")
                Text("·")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(visual.textTertiary)
                Text(L10n.t(target.displayName)
                    + (repairCode.map { " (\($0))" } ?? ""))
                    .font(MRAFont.body(13))
                    .foregroundStyle(visual.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
                prepModeBadge(target.mode)
                Spacer(minLength: 4)
                Picker("", selection: $restore.restoreMode) {
                    Text(L10n.t("标准恢复")).tag(RestoreWorkspaceMode.standard)
                    Text(L10n.t("深度诊断"))
                        .tag(RestoreWorkspaceMode.deepDiagnosis)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                // R11.31.20（C4）：与顶部同款 picker 同步放大到常规尺寸，
                // 保持两处视觉一致（identifier/行为不变）。
                .controlSize(RestoreModePickerMetrics.controlSize)
                .frame(width: 190)
                .disabled(restore.isRestoreTaskActive
                    || ActiveOperationCoordinator.shared.isBusy)
                .accessibilityIdentifier("restore-mode-picker")
            }
            HStack(spacing: 12) {
                prepMonoField(
                    "ECID",
                    target.canonicalHex,
                    emphasized: true,
                    copyValue: target.canonicalHex,
                    decimalValue: UInt64(target.canonicalHex, radix: 16)
                        .map(String.init))
                prepMonoField(
                    "BoardID",
                    hexOrMissing(target.boardID),
                    copyValue: target.boardID.map { String(format: "0x%X", $0) })
                prepMonoField(
                    "ChipID",
                    hexOrMissing(target.chipID),
                    copyValue: target.chipID.map { String(format: "0x%X", $0) })
                prepMonoField(
                    "PortNumber",
                    port.map { "\($0.portNumber)" } ?? missingValue)
                prepMonoField("RID", port.map { "\($0.rid)" } ?? missingValue)
                Spacer(minLength: 0)
            }
            // R11.32A5（Track 2）：准备态只在命中实测高速机型基准时显示
            // 「可用高速通道（本机型曾实测 …）」，绝不冒充当前已跑高速。
            prepUSBLampRow(target: target)
            if !copiedIdentityNotice.isEmpty {
                Text(L10n.t("已复制") + " " + copiedIdentityNotice)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(visual.stateSuccess)
                    .accessibilityIdentifier("identity-copy-toast")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(visual.hairline, lineWidth: 0.8)
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
    }

    // MARK: - R11.32A5（Track 2）高速通道灯（只读 Track 1 共享快照）

    @ViewBuilder
    private func prepUSBLampRow(target: RestoreTarget) -> some View {
        let lamp = Track2USBLampPresentation.preparation(
            usbLinkSpeedCenter.availabilitySnapshot(
                modelIdentifier: target.productType))
        if lamp.isVisible {
            track2USBLampRow(lamp)
        }
    }

    @ViewBuilder
    private func runningUSBLampRow(_ task: RestoreTaskSnapshot) -> some View {
        let lamp = Track2USBLampPresentation.running(
            usbLinkSpeedCenter.displaySnapshot(
                attemptID: task.attemptID,
                canonicalECID: task.target.canonicalHex,
                modelIdentifier: task.target.productType))
        track2USBLampRow(lamp)
    }

    private func track2USBLampRow(_ lamp: Track2USBLamp) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(track2USBLampTone(lamp.tone))
                .frame(width: 6, height: 6)
            Text(lamp.text)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(track2USBLampTone(lamp.tone))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if let secondary = lamp.secondaryText, !secondary.isEmpty {
                Text("· " + secondary)
                    .font(.system(size: 9.5))
                    .foregroundStyle(visual.textTertiary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .accessibilityLabel(lamp.text)
        .accessibilityValue(lamp.secondaryText ?? "")
        .accessibilityIdentifier(lamp.accessibilityIdentifier)
    }

    private func track2USBLampTone(_ tone: Track2USBLamp.Tone) -> Color {
        switch tone {
        case .highSpeed: return visual.stateSuccess
        case .normal: return visual.textSecondary
        case .neutral: return visual.textTertiary
        case .available: return visual.accentPrimary
        }
    }

    /// 仅当主/次两台同时活动时，消费 Track 1 缓存的轻提示文案；绝不拦路。
    private func dualDeviceHintLines() -> [String] {
        guard let primary = restore.currentTask,
              let secondary = restore.secondaryTask else { return [] }
        let hint = usbLinkSpeedCenter.dualDeviceHint(
            locationA: primary.target.locationID,
            locationB: secondary.target.locationID)
        return Track2USBDualHintPresentation.texts(hint)
    }

    private func prepModeBadge(_ mode: ObservedDeviceMode) -> some View {
        let tone: Color
        switch mode {
        case .dfu: tone = visual.stateDFU
        case .recovery: tone = visual.accentPrimary
        case .connected: tone = visual.stateSuccess
        case .unknown: tone = visual.stateNeutral
        }
        return Text(L10n.t(mode.title))
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(tone)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(tone.opacity(0.12), in: Capsule())
    }

    private func prepMonoField(
        _ label: String,
        _ value: String,
        emphasized: Bool = false,
        copyValue: String? = nil,
        decimalValue: String? = nil,
        annotation: String? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(visual.textTertiary)
                .lineLimit(1)
            Text(value)
                .font(MRAFont.mono(MRAFont.monoSmallSize))
                .foregroundStyle(
                    emphasized ? visual.textPrimary : visual.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .textSelection(.enabled)
            if let annotation {
                Text(annotation)
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(visual.textTertiary)
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard let copyValue else { return }
            copyIdentity(label, copyValue)
        }
        .contextMenu {
            if let copyValue, let decimalValue {
                Button(L10n.t("复制十六进制")) { copyIdentity(label, copyValue) }
                Button(L10n.t("复制十进制")) { copyIdentity(label, decimalValue) }
            } else if let copyValue {
                Button(L10n.t("复制")) { copyIdentity(label, copyValue) }
            }
        }
        .accessibilityIdentifier("identity-field-\(label)")
    }

    private func copyIdentity(_ label: String, _ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copiedIdentityNotice = label
        copyNoticeTask?.cancel()
        copyNoticeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            copiedIdentityNotice = ""
        }
    }

    private var missingValue: String { L10n.t("未获取") }

    private func hexOrMissing(_ value: Int?) -> String {
        guard let value else { return missingValue }
        return String(format: "0x%X", value)
    }

    private func prepSummary(
        target: RestoreTarget,
        draft: RestoreFirmwareDraft?,
        primaryMode: Bool
    ) -> UI2PreparationSummary {
        if primaryMode {
            return UI2PreparationSummary(
                fileName: restore.firmwareURL?.lastPathComponent,
                versionText: prepVersionText(
                    restore.firmwareMetadata?.productVersion,
                    restore.firmwareMetadata?.productBuild),
                sourceText: prepSourceText(primaryMode: true),
                preferenceIssue: restore.firmwarePreferenceIssue,
                preferenceIssueScope: restore.firmwarePreferenceIssueScope)
        }
        return UI2PreparationSummary(
            fileName: draft?.firmwareDisplayName,
            versionText: prepVersionText(
                draft?.productVersion,
                draft?.productBuild),
            sourceText: L10n.t("未获取"),
            preferenceIssue: restore.firmwarePreferenceIssue,
            preferenceIssueScope: restore.firmwarePreferenceIssueScope)
    }

    private func prepVersionText(
        _ version: String?,
        _ build: String?
    ) -> String? {
        guard version != nil || build != nil else { return nil }
        return (version ?? L10n.t("版本未知"))
            + " · " + (build ?? L10n.t("Build 未知"))
    }

    /// A 来源必须 manual-first；B 没有可信来源字段，固定 `未获取`。
    private func prepSourceText(primaryMode: Bool) -> String {
        guard primaryMode else { return L10n.t("未获取") }
        if restore.firmwareSelectionSource == .userManualSelected {
            return L10n.t("手动选择")
        }
        if let recommendation = restore.recommendedFirmware {
            return firmwareSourceLabel(recommendation)
        }
        return L10n.t("未获取")
    }

    private func prepEffectiveFirmwareSection(
        target: RestoreTarget,
        draft: RestoreFirmwareDraft?,
        primaryMode: Bool,
        summary: UI2PreparationSummary
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text(L10n.t("当前生效固件"))
                    .font(MRAFont.label(11))
                    .tracking(0.35)
                    .foregroundStyle(visual.textSecondary)
                    .accessibilityIdentifier("ui2-prep-effective-ipsw")
                Spacer(minLength: 4)
                if primaryMode {
                    Button(L10n.t("手动选择 IPSW…")) {
                        showFileImporter = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(
                        restore.isRestoreTaskActive
                            || restore.isLoadingFirmware)
                    if restore.firmwareSelectionSource == .userManualSelected {
                        Button(L10n.t("恢复自动推荐")) {
                            restore.restoreAutomaticRecommendation()
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 10.5, weight: .medium))
                        .disabled(restore.isRestoreTaskActive)
                    }
                } else {
                    Button(L10n.t("手动选择 IPSW…")) {
                        chooseDraftFirmware(for: target)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(
                        restore.isTaskActive(for: target)
                            || restore.isLoadingFirmware)
                }
            }

            prepPreferenceIssueBannerIfNeeded(summary, target: target)

            if let fileName = summary.fileName {
                VStack(alignment: .leading, spacing: 4) {
                    Text(fileName)
                        .font(MRAFont.title(14))
                        .foregroundStyle(visual.textPrimary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .help(fileName)
                    HStack(spacing: 6) {
                        if let versionText = summary.versionText {
                            Text(versionText)
                                .font(MRAFont.mono(11))
                                .foregroundStyle(visual.textSecondary)
                        }
                        if let sourceText = summary.sourceText {
                            prepTag(
                                L10n.t("来源") + " " + sourceText,
                                tone: visual.textTertiary)
                        }
                        if primaryMode {
                            prepTag(
                                prepValidityLabel(restore.firmwareValidity),
                                tone: prepValidityTone(restore.firmwareValidity))
                            prepTag(
                                prepCompatibilityLabel(
                                    restore.hardwareCompatibility.status),
                                tone: prepCompatibilityTone(
                                    restore.hardwareCompatibility.status))
                        } else if let draft {
                            prepTag(
                                prepValidityLabel(draft.validity),
                                tone: prepValidityTone(draft.validity))
                            prepTag(
                                prepCompatibilityLabel(draft.compatibility.status),
                                tone: prepCompatibilityTone(
                                    draft.compatibility.status))
                        }
                        Spacer(minLength: 0)
                    }
                    let compatibilityMessage = primaryMode
                        ? restore.hardwareCompatibility.message
                        : (draft?.compatibility.message ?? "")
                    if !compatibilityMessage.isEmpty {
                        Text(L10n.t(compatibilityMessage))
                            .font(.system(size: 10.5))
                            .foregroundStyle(
                                primaryMode
                                    ? prepCompatibilityTone(
                                        restore.hardwareCompatibility.status)
                                    : prepCompatibilityTone(
                                        draft?.compatibility.status ?? .unverified))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let reference = restore.successDurationReference(
                        for: target,
                        productVersion: primaryMode
                            ? restore.firmwareMetadata?.productVersion
                            : draft?.productVersion,
                        productBuild: primaryMode
                            ? restore.firmwareMetadata?.productBuild
                            : draft?.productBuild) {
                        Text(L10n.t("参考上次成功") + " " + durationText(reference.seconds))
                            .font(MRAFont.mono(10))
                            .foregroundStyle(visual.textTertiary)
                            .help(referenceHelp(reference))
                            .accessibilityIdentifier("restore-success-reference")
                    }
                }
            } else {
                Text(primaryMode
                    ? L10n.t("尚未选择固件；请从下方固件库选择。")
                    : L10n.t("还没有为这台设备准备固件。"))
                    .font(MRAFont.body(12))
                    .foregroundStyle(visual.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let finished = restore.lastSecondaryTaskSnapshot,
               finished.target.id == target.id {
                secondaryResultCard(finished)
            } else if let finished = restore.lastCompletedTaskSnapshot,
                      finished.target.id == target.id {
                primaryResultCard(finished)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func prepCompactFirmwareRow(
        target: RestoreTarget,
        draft: RestoreFirmwareDraft?,
        primaryMode: Bool,
        summary: UI2PreparationSummary
    ) -> some View {
        let version = primaryMode
            ? restore.firmwareMetadata?.productVersion
            : draft?.productVersion
        let build = primaryMode
            ? restore.firmwareMetadata?.productBuild
            : draft?.productBuild
        let identity = primaryMode
            ? restore.firmwareFileIdentity
            : draft?.fileIdentity
        let sizeText = identity.map {
            ByteCountFormatter.string(
                fromByteCount: Int64($0.sizeBytes), countStyle: .file)
        }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(version.map { "macOS \($0)" } ?? L10n.t("尚未选择固件"))
                    .font(MRAFont.title(15))
                    .foregroundStyle(visual.textPrimary)
                    .lineLimit(1)
                if let build {
                    Text(build)
                        .font(MRAFont.mono(10.5))
                        .foregroundStyle(visual.textSecondary)
                        .lineLimit(1)
                }
                if let sizeText {
                    Text("·")
                        .foregroundStyle(visual.textTertiary)
                    Text(sizeText)
                        .font(MRAFont.mono(10.5))
                        .foregroundStyle(visual.textSecondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "info.circle")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(visual.textTertiary)
                    .help([summary.fileName, summary.sourceText,
                           summary.versionText].compactMap { $0 }.joined(separator: "\n"))
                    .accessibilityLabel(L10n.t("固件详情"))
            }
            HStack(spacing: 6) {
                if primaryMode {
                    prepTag(prepValidityLabel(restore.firmwareValidity),
                            tone: prepValidityTone(restore.firmwareValidity))
                    prepTag(prepCompatibilityLabel(restore.hardwareCompatibility.status),
                            tone: prepCompatibilityTone(restore.hardwareCompatibility.status))
                    if restore.firmwareSelectionSource == .userManualSelected {
                        prepTag(L10n.t("手动选择"), tone: visual.textTertiary)
                    }
                } else if let draft {
                    prepTag(prepValidityLabel(draft.validity),
                            tone: prepValidityTone(draft.validity))
                    prepTag(prepCompatibilityLabel(draft.compatibility.status),
                            tone: prepCompatibilityTone(draft.compatibility.status))
                }
                if let fileName = summary.fileName {
                    Text(fileName)
                        .font(.system(size: 9.5))
                        .foregroundStyle(visual.textTertiary)
                        .lineLimit(1)
                        .help(fileName)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .accessibilityIdentifier("restore-selected-firmware-compact")
    }

    @ViewBuilder
    private func prepPreferenceIssueBannerIfNeeded(
        _ summary: UI2PreparationSummary,
        target: RestoreTarget
    ) -> some View {
        if summary.showsPreferenceIssue {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(visual.stateError)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("默认固件不可用"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(visual.stateError)
                    Text(L10n.t(summary.preferenceIssue))
                        .font(.system(size: 11))
                        .foregroundStyle(visual.stateError)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(L10n.t("请重新选择 IPSW，或恢复自动推荐。"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(visual.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L10n.t("清除失效默认")) {
                        // 用作用域决定清除范围：只按文案子串匹配会导致
                        // 「固件文件身份已变化…」这类消息点击完全无反应。
                        let key = ModelFamilyKey.resolve(
                            identity: target.firmwareIdentity)
                        restore.clearInvalidFirmwareDefaults(
                            for: key,
                            scope: summary.preferenceIssueScope)
                    }
                    // 必须是一个清晰可点击的按钮，而不是弱化的文字链接。
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(.system(size: 11, weight: .semibold))
                    .accessibilityIdentifier("clear-invalid-firmware-default")
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .background(
                visual.stateError.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        visual.stateError.opacity(0.25),
                        lineWidth: 1)
            }
            .accessibilityIdentifier("ui2-prep-preference-issue")
        }
    }

    private func prepTag(_ text: String, tone: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(tone)
            .padding(.horizontal, 5)
            .frame(height: 16)
            .background(
                tone.opacity(0.10),
                in: RoundedRectangle(cornerRadius: 3))
            .lineLimit(1)
    }

    private func prepValidityLabel(_ validity: IPSWFileValidity) -> String {
        switch validity {
        case .valid: return L10n.t("有效")
        case .unverified: return L10n.t("未验证")
        case .invalid: return L10n.t("无效")
        }
    }

    private func prepValidityTone(_ validity: IPSWFileValidity) -> Color {
        switch validity {
        case .valid: return visual.stateSuccess
        case .unverified: return visual.stateDFU
        case .invalid: return visual.stateError
        }
    }

    private func prepCompatibilityTone(
        _ status: HardwareCompatibilityStatus
    ) -> Color {
        switch status {
        case .compatible: return visual.stateSuccess
        case .unverified: return visual.stateDFU
        case .incompatible: return visual.stateError
        }
    }

    private func prepFirmwareLibrarySection(
        target: RestoreTarget,
        draft: RestoreFirmwareDraft?,
        primaryMode: Bool,
        summary: UI2PreparationSummary
    ) -> some View {
        let highlightID = primaryMode
            ? restore.firmwareLibraryEntryID
            : draft?.libraryEntryID
        // R11.31.20（B1-UI）：T2 本地模式（手动指定 BridgeOS IPSW）只认
        // bridgeOS/iBridge 固件；这里过滤掉 Apple Silicon 的 UniversalMac
        // 固件，避免给出一个必然不兼容的可选项。权威判定仍在模型层。
        let targetIsT2 = target.chipID == 0x8012
        let libraryEntries = T2LocalFirmwarePolicy.filteredEntries(
            restore.firmwareLibraryEntries,
            targetIsT2: targetIsT2 && t2UseLocalFirmware)
        let hiddenUniversalMacCount =
            restore.firmwareLibraryEntries.count - libraryEntries.count
        return UI2FirmwareLibraryList(
            entries: libraryEntries,
            filterNotice: hiddenUniversalMacCount > 0
                ? "T2 本地模式已隐藏 \(hiddenUniversalMacCount) 个 Apple Silicon（UniversalMac）固件。"
                : nil,
            target: target,
            highlightID: highlightID,
            primaryMode: primaryMode,
            sourceText: summary.sourceText,
            isRestoreTaskActive: restore.isRestoreTaskActive,
            visual: visual,
            isScanning: restore.isFirmwareDiscoveryActive
                || restore.isRescanning,
            rescanFeedback: rescanFeedbackPresentation,
            onSelect: { entry in
                restore.selectFirmwareFromLibrary(id: entry.id)
            },
            onPrepare: { entry in
                Task { @MainActor in
                    _ = await restore.prepareFirmwareDraft(
                        for: target,
                        url: entry.url)
                }
            },
            onAddDirectory: { chooseFirmwareDirectory() },
            onRescan: { runFirmwareRescan() },
            onSetModelDefault: { entry in
                if let key = ModelFamilyKey.resolve(
                    identity: target.firmwareIdentity) {
                    _ = restore.setModelFirmwareDefault(
                        entryID: entry.id,
                        modelFamilyKey: key)
                }
            },
            onSetGlobalDefault: { entry in
                _ = restore.setGlobalFirmwareDefault(entryID: entry.id)
            })
        .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url, url.pathExtension.lowercased() == "ipsw" else { return }
                Task { @MainActor in
                    await restore.loadFirmware(url: url)
                }
            }
            return true
        }
        .frame(maxHeight: .infinity)
    }

    private func prepCompatibilityLabel(
        _ status: HardwareCompatibilityStatus
    ) -> String {
        switch status {
        case .compatible: return L10n.t("兼容")
        case .unverified: return L10n.t("未验证")
        case .incompatible: return L10n.t("不兼容")
        }
    }

    private var prepRLMConflict: Bool {
        restore.currentTask.map { current in
            current.rlmOwnership != .notRequested
                || current.rlmStatus == .recordingReused
                || current.rlmStatus == .startedOwnedSession
                || current.rlmRawLogURL != nil
        } ?? false
    }

    private func rawLogExplanation(_ draftMessage: String) -> String {
        var parts = [
            L10n.t("只作用于下一次 Restore；关闭时不创建 raw/Staging 副本。"),
            L10n.t("原始日志按当前保存设置写入此任务自己的目录；本任务不启动独立 RLM 采集。")
        ]
        if !draftMessage.isEmpty { parts.append(draftMessage) }
        if !restore.errorMessage.isEmpty { parts.append(restore.errorMessage) }
        return parts.joined(separator: "\n")
    }

    private func statusAccessibilityValue(_ draftMessage: String) -> String {
        [restore.errorMessage, draftMessage]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// 深度诊断 Restore 的唯一 UI 入口。默认被动监听模式不受影响。
    @ViewBuilder
    private func deepRestoreEntry() -> some View {
        HStack(spacing: 8) {
            Button {
                showDeepRestore = true
            } label: {
                Label(L10n.t("深度诊断 Restore（仅抹盘）"),
                      systemImage: "waveform.path.ecg.rectangle")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(restore.taskRegistry.activeCount > 0)
            .help(L10n.t("以独立签名子进程开启设备端文件日志，仅用于故障板定位；只开放抹盘 Restore。"))
            .accessibilityIdentifier("deep-restore-entry")
            Image(systemName: "info.circle")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(visual.textTertiary)
                .help(L10n.t("被动监听模式仍是默认入口；深度模式不会自动触发。"))
            Spacer(minLength: 6)
        }
    }

    private func prepActionBar(
        target: RestoreTarget,
        draft: RestoreFirmwareDraft?,
        status: RestoreFirmwareDraftStatus?,
        primaryMode: Bool,
        summary: UI2PreparationSummary,
        allowStart: Bool = true
    ) -> some View {
        let rlmConflict = prepRLMConflict
        let targetIsSelected = restore.selectedTarget?.id == target.id
        let restartPrimaryWhileSecondary = allowStart
            && primaryMode
            && restore.currentTask == nil
            && restore.secondaryTask != nil
            && targetIsSelected
            && restore.availableTargets.contains { $0.id == target.id }
            && restore.firmwareURL != nil
            && restore.firmwareValidity == .valid
            && restore.firmwareFileIdentity != nil
            && restore.hardwareCompatibility.status == .compatible
            && restore.taskRegistry.activeCount < 2
            && !restore.isLoadingFirmware
        let canStart: Bool
        if !allowStart {
            canStart = false
        } else if primaryMode {
            canStart = targetIsSelected
                && (restore.canStartRestore
                    || restartPrimaryWhileSecondary)
                && restore.taskRegistry.activeCount < 2
                && restore.hardwareCompatibility.status == .compatible
        } else {
            canStart = status == .ready
                && draft?.compatibility.status == .compatible
                && restore.taskRegistry.activeCount < 2
                && (restore.taskRegistry.activeCount == 0
                    || restore.currentTask != nil)
                && !rlmConflict
        }
        let reason = allowStart
            ? prepBlockedReason(
                target: target,
                status: status,
                primaryMode: primaryMode,
                rlmConflict: rlmConflict)
            : L10n.t("任务已结束，请返回准备态确认后重新开始。")
        let draftMessage = primaryMode
            ? ""
            : restore.firmwareDraftMessage(for: target)
        return VStack(alignment: .leading, spacing: 6) {
            Toggle(L10n.t("强制使用官方 cfgutil（Apple Configurator）"),
                   isOn: $forceOfficialCfgutilOnly)
                .toggleStyle(.checkbox)
                .disabled(restore.isRestoreTaskActive)
                .accessibilityIdentifier("prep-force-official-toggle")
            // R11.31.20（B2-UI，尚书省裁定 1）：本页恢复偏好条镜像 T2 在线卡
            // 的同一偏好入口——同一个 `T2AutoRebootPreference.key`、同一默认值
            // （默认关）；不改 Settings 12 tab 顺序。
            Toggle(L10n.t("T2 完成后自动发送重启请求"),
                   isOn: $t2AutoRebootAfterCompletion)
                .toggleStyle(.checkbox)
                .disabled(restore.isRestoreTaskActive)
                .help(L10n.t("默认关闭。仅 T2 目标权威成功、恢复进程完全退出且冻结端口三元组仍一致时，延迟约 2 秒发送一次重启请求；失败不重试，绝不广播。"))
                .accessibilityIdentifier(
                    "prep-t2-auto-reboot-after-completion")
            Text(prewarmChannelText(target: target))
                .font(.system(size: 9.5))
                .foregroundStyle(visual.textSecondary)
                .lineLimit(2)
                .accessibilityIdentifier("prep-prewarm-channel")
            if !restore.isCfgutilAvailable {
                HStack(spacing: 6) {
                    Text(L10n.t("未找到 Apple Configurator cfgutil。"))
                        .font(.system(size: 10))
                        .foregroundStyle(visual.stateDFU)
                    Button(L10n.t("重新检测")) {
                        _ = restore.redetectCfgutilAvailability()
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("cfgutil-redetect-prep")
                }
            }
            // R11.32A5（Track 2）：窄窗（920×680 / 130%）下允许自动重排，
            // 确保主操作按钮始终可见不裁切；identifier 与点击行为不变。
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    prepRawLogToggle(target: target, primaryMode: primaryMode)
                    prepRawLogInfo(draftMessage: draftMessage)
                    Spacer(minLength: 6)
                    prepPrimaryActionButtons(
                        target: target,
                        canStart: canStart)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        prepRawLogToggle(
                            target: target,
                            primaryMode: primaryMode)
                        prepRawLogInfo(draftMessage: draftMessage)
                        Spacer(minLength: 0)
                    }
                    prepPrimaryActionButtons(
                        target: target,
                        canStart: canStart)
                }
            }
            if canStart {
                Text(L10n.t("固件准备完成，可启动此设备。"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(visual.stateSuccess)
                    .lineLimit(1)
                    .help(statusAccessibilityValue(draftMessage))
                    .accessibilityValue(Text(statusAccessibilityValue(draftMessage)))
                    .accessibilityIdentifier("ui2-prep-action-bar")
            } else {
                Text(reason)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(visual.stateDFU)
                    .lineLimit(1)
                    .help(statusAccessibilityValue(draftMessage))
                    .accessibilityValue(Text(statusAccessibilityValue(draftMessage)))
                    .accessibilityIdentifier("ui2-prep-action-bar")
            }
            if !startFailureMessage.isEmpty {
                Text(L10n.t(startFailureMessage))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(visual.stateError)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("ui2-prep-start-error")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(visual.surfaceSubtle)
        .overlay(alignment: .top) {
            Rectangle().fill(visual.hairlineStrong).frame(height: 1)
        }
    }

    @ViewBuilder
    private func prepRawLogToggle(
        target: RestoreTarget,
        primaryMode: Bool
    ) -> some View {
        Toggle(
            L10n.t("保存本次 Restore 原始日志"),
            isOn: Binding(
                get: { restore.rawSaveRequested(for: target) },
                set: { restore.setRawSaveRequested($0, for: target) }))
            .toggleStyle(.checkbox)
            .disabled(restore.isTaskActive(for: target))
            .accessibilityIdentifier(
                primaryMode
                    ? "restore-save-raw-this-run"
                    : "restore-save-raw-this-run-secondary")
    }

    @ViewBuilder
    private func prepRawLogInfo(draftMessage: String) -> some View {
        Image(systemName: "info.circle")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(visual.textTertiary)
            .help(rawLogExplanation(draftMessage))
            .accessibilityLabel(L10n.t("原始日志说明"))
            .accessibilityIdentifier("ui2-prep-raw-info")
    }

    @ViewBuilder
    private func prepPrimaryActionButtons(
        target: RestoreTarget,
        canStart: Bool
    ) -> some View {
        Button {
            startFailureMessage = ""
            guard restore.freezeRestoreConfirmation(
                targetID: target.id, operation: .revive) else {
                startFailureMessage = restore.errorMessage.isEmpty
                    ? L10n.t("Revive 未能启动，请检查目标设备与固件兼容性。")
                    : restore.errorMessage
                return
            }
            pendingPrimaryTargetID = target.id
            showReviveConfirmation = true
        } label: {
            Label(L10n.t("修复固件（Revive · 保留资料）"),
                  systemImage: "wrench.and.screwdriver")
                .font(.system(size: 12, weight: .semibold))
        }
        .buttonStyle(.borderedProminent)
        .tint(.blue)
        .controlSize(.large)
        .disabled(!canStart)
        .accessibilityIdentifier("prep-revive-primary")

        Button {
            startFailureMessage = ""
            guard restore.freezeRestoreConfirmation(
                targetID: target.id) else {
                startFailureMessage = restore.errorMessage.isEmpty
                    ? L10n.t("Restore 未能启动，请检查目标设备与固件兼容性。")
                    : restore.errorMessage
                return
            }
            pendingSecondaryTargetID = target.id
            showSecondaryStartConfirmation = true
        } label: {
            Label(
                L10n.t(canStart
                    ? "抹盘恢复（Restore · 清空数据）"
                    : "当前无法开始 Restore"),
                systemImage: canStart ? "play.fill" : "lock.fill")
                .font(.system(size: 12, weight: .semibold))
        }
        .buttonStyle(.borderedProminent)
        .tint(.red)
        .controlSize(.large)
        .disabled(!canStart)
        .accessibilityIdentifier("secondary-start-button")
    }

    private var targetChipIsAppleSilicon: Bool {
        restore.selectedTarget?.chipID != 0x8012
    }

    /// R11.31.3（P1-4）：渲染期零同步 I/O —— 布尔态只读发布好的纯内存
    /// 索引，完整记录（含 BuildManifest 字段）由 `.task(id:)` 异步刷新到
    /// `@State` 快照。
    private var cachedPrewarmRecordForSelectedFirmware: PrewarmBundleRecord? {
        selectedFirmwarePrewarmRecord
    }

    private var cachedPrewarmForSelectedFirmware: Bool {
        guard let url = restore.firmwareURL else { return false }
        return PrewarmBundleManager.shared.indexedIPSWPaths.contains(
            PrewarmRecordLookupIndex.canonicalPath(for: url))
    }

    /// 索引命中状态变化时重算：`#missing` → `#prewarmed` 触发一次异步刷新。
    private var selectedFirmwarePrewarmSnapshotKey: String {
        guard let url = restore.firmwareURL else { return "none" }
        let path = PrewarmRecordLookupIndex.canonicalPath(for: url)
        return PrewarmBundleManager.shared.indexedIPSWPaths.contains(path)
            ? path + "#prewarmed" : path + "#missing"
    }

    private func refreshSelectedFirmwarePrewarmSnapshot() async {
        guard let url = restore.firmwareURL,
              PrewarmBundleManager.shared.indexedIPSWPaths.contains(
                PrewarmRecordLookupIndex.canonicalPath(for: url)) else {
            selectedFirmwarePrewarmRecord = nil
            return
        }
        selectedFirmwarePrewarmRecord = await PrewarmRecordSnapshotLoader.load(
            ipswURL: url) { ipswURL in
                // R11.32A4（Track 3 / GPT #2）：只读发布到内存的记录表，
                // 不再走同步记录查询入口（其回退分支会探测磁盘）。
                let canonical = PrewarmRecordLookupIndex.canonicalPath(
                    for: ipswURL)
                return PrewarmBundleManager.shared.entries.first {
                    PrewarmRecordLookupIndex.canonicalPath($0.ipswPath)
                        == canonical
                }
            }
    }

    private var reviveConfirmationMessage: String {
        let prewarmUsable = prewarmEngineEnabled
            && !forceOfficialCfgutilOnly
            && targetChipIsAppleSilicon
            && cachedPrewarmForSelectedFirmware
            && restore.firmwareMetadata.map {
                PrewarmCompatibility.status(
                    productVersion: $0.productVersion).allowsPrewarm
            } == true
        return prewarmUsable
            ? L10n.t("当前通道：本地预热 Revive（不解包 IPSW，约 2–3 分钟）。仅修复系统固件并保留用户数据，已启用防误擦校验；失败绝不自动转为抹盘 Restore。")
            : L10n.t("当前通道：官方 cfgutil Revive。仅修复系统固件并保留用户数据；失败不会自动转为抹盘 Restore。")
    }

    private func prewarmChannelText(target: RestoreTarget) -> String {
        // R11.24：文案只基于「所选 IPSW 是否真的命中缓存记录」；没有缓存时
        // 不承诺预热加速。记录查询只读索引字段，不做摘要/完整性校验。
        let record = (!forceOfficialCfgutilOnly
            && prewarmEngineEnabled
            && target.chipID != 0x8012)
            ? cachedPrewarmRecordForSelectedFirmware
            : nil
        let selectedManifest = restore.firmwareFileIdentity?
            .buildManifestSHA256 ?? restore.buildManifestSHA256
        let cache = PrewarmChannelPresentation.CacheRecordStatus(
            recordFound: record != nil,
            buildManifestMatchesSelectedIPSW: record.map {
                !selectedManifest.isEmpty
                    && $0.buildManifestSHA256 == selectedManifest
            } ?? false)
        return L10n.t(PrewarmChannelPresentation.expectedChannelText(
            forceOfficial: forceOfficialCfgutilOnly,
            engineEnabled: prewarmEngineEnabled,
            isAppleSilicon: target.chipID != 0x8012,
            compatibility: PrewarmCompatibility.status(
                productVersion: restore.firmwareMetadata?.productVersion),
            cache: cache))
    }

    private func unverifiedCompatibilityReason(target: RestoreTarget) -> String {
        var missing: [String] = []
        if target.productType == nil { missing.append("ProductType") }
        if target.deviceClass == nil { missing.append("DeviceClass") }
        if target.boardID == nil { missing.append("BoardID") }
        if target.chipID == nil { missing.append("ChipID") }
        if missing.isEmpty {
            return L10n.t("兼容性未验证，不能开始 Restore；请检查固件与设备身份。")
        }
        return L10n.t("兼容性未验证，缺少：")
            + missing.joined(separator: "、")
            + L10n.t("；不能开始 Restore。")
    }

    private func prepBlockedReason(
        target: RestoreTarget,
        status: RestoreFirmwareDraftStatus?,
        primaryMode: Bool,
        rlmConflict: Bool
    ) -> String {
        if primaryMode {
            let reason = restore.startDisabledReason
            if !reason.isEmpty { return L10n.t(reason) }
            if restore.hardwareCompatibility.status == .unverified {
                return unverifiedCompatibilityReason(target: target)
            }
            if restore.taskRegistry.activeCount >= 2 {
                return L10n.t("已有两个 Restore 任务在执行。")
            }
            return L10n.t("当前无法开始 Restore")
        }
        if let status, status != .ready {
            return draftStatusText(status)
        }
        if restore.taskRegistry.activeCount >= 2 {
            return L10n.t("已有两个 Restore 任务在执行。")
        }
        if restore.taskRegistry.activeCount > 0,
           restore.currentTask == nil {
            return L10n.t("需要 A 已越过目标/日志确认、B 草稿 ready、设备与端口唯一。")
        }
        if rlmConflict {
            return L10n.t("另一台正在使用独立 RLM 日志，此设备将被拒绝启动。")
        }
        if let draft = restore.firmwareDraft(for: target) {
            if draft.compatibility.status == .unverified {
                return unverifiedCompatibilityReason(target: target)
            }
            if draft.compatibility.status == .incompatible {
                return L10n.t(draft.compatibility.message)
            }
            if draft.validity != .valid {
                return L10n.t("固件未通过验证，不能用于启动。")
            }
        }
        return L10n.t("需要 A 已越过目标/日志确认、B 草稿 ready、设备与端口唯一。")
    }


    @ViewBuilder
    private func primaryResultCard(_ finished: RestoreTaskSnapshot) -> some View {
        prepResultRow(finished, exportIdentifier: "raw-export-button")
    }

    @ViewBuilder
    private func secondaryResultCard(_ finished: RestoreTaskSnapshot) -> some View {
        prepResultRow(finished, exportIdentifier: "raw-export-button-b")
    }

    /// UI-2：结果条保留原信息与导出入口，但改为 1px 分隔的紧凑行，不再套卡片。
    /// 收口：失败时在同一区域**持久**展示摘要 / 阶段 / 错误码，卡片消失后仍可见。
    private func prepResultRow(
        _ finished: RestoreTaskSnapshot,
        exportIdentifier: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(L10n.t("设备最近结果"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(visual.textSecondary)
                    .lineLimit(1)
                Text(L10n.t(
                    "任务 \(finished.attemptID.uuidString.prefix(8)) · \(finished.outcome?.rawValue ?? "UNKNOWN")"))
                    .font(MRAFont.mono(10))
                    .foregroundStyle(visual.textTertiary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let archive = finished.rawArchive {
                    Button(L10n.t("导出原始日志…")) {
                        exportRawArchive(attemptID: archive.attemptID)
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 10, weight: .medium))
                    .accessibilityIdentifier(exportIdentifier)
                    .help(archive.directoryPath)
                    .disabled(isExportingRawArchive)
                } else if !finished.rawArchiveMessage.isEmpty {
                    Text(L10n.t(finished.rawArchiveMessage))
                        .font(.system(size: 9.5))
                        .foregroundStyle(visual.stateDFU)
                        .lineLimit(1)
                } else if !finished.rawPersistencePolicy.saveThisRun {
                    Text(L10n.t("本次未保存完整原始日志。"))
                        .font(.system(size: 9.5))
                        .foregroundStyle(visual.textTertiary)
                        .lineLimit(1)
                } else {
                    Text(L10n.t("正在整理原始日志，稍后可导出。"))
                        .font(.system(size: 9.5))
                        .foregroundStyle(visual.stateDFU)
                        .lineLimit(1)
                }
            }
            .padding(.vertical, 4)
            .overlay(alignment: .top) {
                Rectangle().fill(visual.hairline).frame(height: 1)
            }
            // R11.32A3（P1-3 UI）：RSD 守卫推定完成的统一披露口径；
            // 只展示，绝不把「终态待确认」写成 helper 已确认成功。
            if let disclosure = finished.confirmationDisclosure,
               !disclosure.isEmpty {
                Text(L10n.t(disclosure))
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(visual.stateDFU)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(
                        exportIdentifier + "-rsd-guard-disclosure")
            }
            if let failure = RestoreFailurePresentation.failure(for: finished) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(L10n.t("失败摘要："))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(visual.stateDFU)
                        Text(failure.summary)
                            .font(.system(size: 9.5))
                            .foregroundStyle(visual.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(L10n.t("阶段："))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(visual.textTertiary)
                        Text(failure.stage)
                            .font(MRAFont.mono(9.5))
                            .foregroundStyle(visual.textTertiary)
                        Text(L10n.t("错误码："))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(visual.textTertiary)
                        Text(failure.errorCode)
                            .font(MRAFont.mono(9.5))
                            .foregroundStyle(visual.textTertiary)
                    }
                }
                .accessibilityIdentifier("restore-persistent-failure-\(exportIdentifier)")
            }
        }
    }

    private func secondaryLiveLayout(
        _ task: RestoreTaskSnapshot,
        target: RestoreTarget
    ) -> some View {
        ui3TaskWorkspace(task)
    }

    /// R11.21B: failed terminal stays pinned for the port the operator is
    /// viewing, even while the other machine keeps running.
    private var ui3PinnedFailureForViewing: RestoreTaskSnapshot? {
        let snapshots = [
            restore.lastCompletedTaskSnapshot,
            restore.lastSecondaryTaskSnapshot
        ].compactMap { $0 }.filter { ui3DismissedFinishedTaskID != $0.id }
        let candidates = snapshots.map {
            RestorePinnedFailureCandidate(
                id: $0.id, attemptID: $0.attemptID,
                outcome: $0.outcome ?? .unknown,
                portKey: $0.target.portKey)
        }
        var runningIDs: Set<UUID> = []
        var runningPorts: Set<String> = []
        for task in [restore.currentTask, restore.secondaryTask].compactMap({ $0 }) {
            runningIDs.insert(task.id)
            runningIDs.insert(task.attemptID)
            if let port = task.target.portKey { runningPorts.insert(port) }
        }
        guard let candidate = RestorePinnedFailurePolicy.resolve(
            viewedTaskID: viewedTaskID,
            viewedPortKey: viewedPortKey,
            selectedPortKey: device.selectedLiveKey,
            finished: candidates,
            runningTaskIDs: runningIDs,
            runningPortKeys: runningPorts) else { return nil }
        return snapshots.first { $0.id == candidate.id }
    }

    // MARK: - R11.30（P0-4）成功自动回准备 + 绿色结果横幅

    /// 成功结果横幅绑定的冻结任务：只在无活跃任务、未被 × 关闭时出现。
    private var ui3SuccessTaskForBanner: RestoreTaskSnapshot? {
        guard ui3RequestedSuccessLogID == nil else { return nil }
        let candidates = [
            restore.lastCompletedTaskSnapshot,
            restore.lastSecondaryTaskSnapshot,
        ].compactMap { $0 }
            .filter {
                RestoreTerminalPresentationPolicy.autoReturnsToPrepare($0.outcome)
                    && ui3DismissedSuccessBannerID != $0.id
            }
        var match: RestoreTaskSnapshot?
        if let id = viewedTaskID {
            match = candidates.first { $0.id == id }
        }
        if match == nil, let portKey = viewedPortKey {
            match = candidates.first { $0.target.portKey == portKey }
        }
        if match == nil, viewedTaskID == nil, viewedPortKey == nil {
            let fallbackPort = RestoreTerminalFollowPolicy.effectivePortKey(
                selectedLiveKey: device.selectedLiveKey,
                selectedTargetPortKey: restore.selectedTarget?.portKey,
                retainedPortKey: retainedFollowPortKey)
            if let fallbackPort, !fallbackPort.isEmpty {
                match = candidates.first { $0.target.portKey == fallbackPort }
            }
        }
        return match
    }

    /// 「查看本次日志」后展示的只读终态任务（绑定冻结 attemptID，不清空历史）。
    private var ui3RequestedSuccessLogTask: RestoreTaskSnapshot? {
        guard let id = ui3RequestedSuccessLogID else { return nil }
        return [
            restore.lastCompletedTaskSnapshot,
            restore.lastSecondaryTaskSnapshot,
            restore.currentTask,
            restore.secondaryTask,
        ].compactMap { $0 }
            .first { $0.id == id && $0.outcome == .success }
    }

    /// 成功 = 自动回「准备就绪」界面，上方保留一条紧凑绿色结果横幅。
    private func ui3SuccessReturnLayout(
        _ task: RestoreTaskSnapshot
    ) -> some View {
        VStack(spacing: 0) {
            ui3SuccessBanner(task)
            Rectangle()
                .fill(increaseContrast
                      ? Color.secondary.opacity(0.5)
                      : Color.secondary.opacity(0.22))
                .frame(height: 1)
            canceledPreparationLayout(target: task.target, canceled: task)
        }
        .background(visual.canvasPrimary)
        .accessibilityIdentifier("restore-success-return")
    }

    private func ui3SuccessBanner(_ task: RestoreTaskSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(visual.stateSuccess)
            Text(
                L10n.t("✅ 上次刷机成功 · ")
                + task.target.displayName
                + " (" + task.target.portDisplayName + ") · "
                + ui3SuccessFirmwareLabel(task)
                + " · " + L10n.t("耗时 ")
                + ui3FrozenDurationText(task))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(visual.textPrimary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            Button(L10n.t("查看本次日志")) {
                ui3RequestedSuccessLogID = task.id
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityIdentifier("restore-success-view-log")
            Button {
                ui3DismissedSuccessBannerID = task.id
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(visual.textTertiary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(L10n.t("关闭结果横幅"))
            .accessibilityIdentifier("restore-success-banner-close")
            // R11.31.20（B2-UI）：T2 成功后提供「立即发送重启请求」快捷按钮。
            if task.target.chipID == 0x8012 {
                Button(L10n.t("立即发送重启请求")) {
                    restore.requestManualReboot()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(restore.lastCompletedFrozenBinding == nil)
                .help(L10n.t("仅在本次成功后、冻结端口三元组仍一致时发送一次；失败不重试，绝不广播。"))
                .accessibilityIdentifier("t2-manual-reboot")
            }
        }
        if let receipt = restore.rebootReceiptText, !receipt.isEmpty {
            Text(receipt)
                .font(.system(size: 9.5))
                .foregroundStyle(visual.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("t2-reboot-receipt")
        }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(visual.stateSuccess.opacity(0.12))
        .accessibilityIdentifier("restore-success-banner")
    }

    // MARK: - R11.31.20（C2-UI）封印前断线三合取判定

    /// 本 attempt 是否已观察到「封印」或启动回报（只读中文流水）。
    private func sealObserved(attemptID: UUID) -> Bool {
        RestoreLiveChineseTimeline.shared.records(for: attemptID).contains {
            $0.chineseText.contains("封印")
                || $0.chineseText.contains("BootedOS")
                || $0.chineseText.contains("系统与固件已写入")
        }
    }

    /// 三合取：目标原本在 DFU/Recovery 且（结构化 IOKit 移除 **或** 有效观测
    /// 代理信号）→ 恢复进程已退出/终态 → 最后已知阶段尚未封印。
    ///
    /// 信号口径（尚书省裁定）：
    /// - **首选**结构化 IOKit removal：`usbHotplugMonitor.lastRemovalMatches(
    ///   locationID:)`（Track A `USBHotplugMonitor` 的 IOUSBHostDevice
    ///   terminated 事实，按 USB location 规范化匹配）；
    /// - **兜底**代理信号：仅在有效观测（`!observationIsDegraded`）下
    ///   `device.livePorts` 中该目标端口已观察不到设备；观察失败**绝不**当断开。
    private func preSealDisconnectHintText(
        for task: RestoreTaskSnapshot
    ) -> String? {
        guard let portKey = task.target.portKey, !portKey.isEmpty else {
            return nil
        }
        let structuredRemoval = usbHotplugMonitor.lastRemovalMatches(
            locationID: task.target.locationID)
        let port = device.livePorts.first { $0.id == portKey }
        let currentlyObserved = port.map {
            device.observedDevice(for: $0) != nil
        } ?? false
        let proxyRemoval = !currentlyObserved
        let processEnded = task.outcome != nil
            || task.lifecycle.processExited != nil
        let show = RestorePreSealDisconnectHint.shouldShow(
            targetWasDFUOrRecovery: task.target.mode == .dfu
                || task.target.mode == .recovery,
            observationValid: !device.observationIsDegraded,
            proxyRemovalObserved: proxyRemoval,
            structuredRemovalObserved: structuredRemoval,
            restoreProcessEnded: processEnded,
            sealObserved: sealObserved(attemptID: task.attemptID))
        guard show else { return nil }
        return L10n.t("可能已断开")
    }

    private func ui3SuccessFirmwareLabel(
        _ task: RestoreTaskSnapshot
    ) -> String {
        let version = task.metadata?.productVersion?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let build = task.metadata?.productBuild?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch (version?.isEmpty == false ? version : nil,
                build?.isEmpty == false ? build : nil) {
        case let (version?, build?): return "\(version) (\(build))"
        case let (version?, nil): return version
        case let (nil, build?): return build
        case (nil, nil): return task.ipswURL.lastPathComponent
        }
    }

    /// 纯 View 路由：任务结束后通过“查看任务”（viewedTaskID）或查看对应
    /// 物理端口（viewedPortKey）回看冻结终态；不改变任何设备/任务状态。
    private var ui3FinishedTaskForViewing: RestoreTaskSnapshot? {
        let candidates = [
            restore.lastCompletedTaskSnapshot,
            restore.lastSecondaryTaskSnapshot,
            restore.currentTask,
            restore.secondaryTask
        ].compactMap { $0 }
        var match: RestoreTaskSnapshot?
        if let id = viewedTaskID {
            match = candidates.first {
                $0.id == id && $0.outcome != nil
            }
        }
        if match == nil, let portKey = viewedPortKey {
            match = candidates.first {
                $0.outcome != nil && $0.target.portKey == portKey
            }
        }
        if match == nil, viewedTaskID == nil, viewedPortKey == nil {
            // Default follow: bind to the physical port selected on the left,
            // even while the device is briefly offline/re-enumerating.
            let fallbackPort = RestoreTerminalFollowPolicy.effectivePortKey(
                selectedLiveKey: device.selectedLiveKey,
                selectedTargetPortKey: restore.selectedTarget?.portKey,
                retainedPortKey: retainedFollowPortKey)
            if let fallbackPort, !fallbackPort.isEmpty {
                match = candidates.first {
                    $0.outcome != nil && $0.target.portKey == fallbackPort
                }
            }
        }
        guard let finished = match,
              // R11.30（P0-4）：成功由「自动回准备 + 绿色横幅」接管；其余
              // FAILED / CANCELED / UNKNOWN 全部留在终态日志界面。
              RestoreTerminalPresentationPolicy.staysInTerminal(finished.outcome),
              ui3DismissedFinishedTaskID != finished.id else { return nil }
        return finished
    }

    /// CANCELED 已在底层确认结束：自动回到该端口的只读准备态，不重用
    /// devicePreparationLayout（避免 secondaryTask 抢占与 .task 模型副作用）。
    private var ui3CanceledTaskForPreparation: RestoreTaskSnapshot? {
        // R11.30（P0-4）：取消任务不再自动跳回准备界面——必须留在终态日志
        // 界面直到用户手动点击「返回准备」。函数与只读准备布局保留以便复用。
        return nil
    }

    private var ui3CanceledTaskForPreparationLegacy: RestoreTaskSnapshot? {
        let canceled = [
            restore.lastCompletedTaskSnapshot,
            restore.lastSecondaryTaskSnapshot
        ].compactMap { $0 }.filter { $0.outcome == .canceled }
        if let id = viewedTaskID,
           let match = canceled.first(where: { $0.id == id }) {
            return match
        }
        if let portKey = viewedPortKey,
           let match = canceled.first(where: {
               $0.target.portKey == portKey
           }) {
            return match
        }
        return nil
    }

    /// UI-3：A/B 共用的统一运行/终态工作台。
    private func ui3TaskWorkspace(_ task: RestoreTaskSnapshot) -> some View {
        let isPrimary = ui3IsPrimary(task)
        let isTerminal = task.outcome != nil
        return VStack(spacing: 0) {
            ui3IdentityHeader(task, isPrimary: isPrimary)
            ui3Divider
            if !isTerminal {
                ui3ProgressAndControls(task, isPrimary: isPrimary)
                ui3Divider
                UI3LiveLogView(task: task, visual: visual)
                    .id(task.attemptID)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                UI3LiveLogView(task: task, visual: visual)
                    .id(task.attemptID)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                ui3TerminalOutcome(task, isPrimary: isPrimary)
                    .padding(12)
                    .background(
                        Color(nsColor: .controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(visual.hairline, lineWidth: 0.8)
                    }
                    .padding(12)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: .topLeading)
        .background(visual.canvasPrimary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("secondary-live-task")
    }

    private var ui3Divider: some View {
        Rectangle()
            .fill(visual.hairline)
            .frame(height: visual.dividerThickness)
    }

    private func ui3IdentityHeader(
        _ task: RestoreTaskSnapshot,
        isPrimary: Bool
    ) -> some View {
        let port = device.orderedDisplayPorts.first {
            $0.id == task.target.portKey
        }
        let slot = port.flatMap {
            device.uniquelyMappedBuiltInSlot(for: $0)?.slot
        }
        let portTitle = slot
            ?? L10n.localizedPortName(task.target.portDisplayName)
        let version = ui3VersionText(task)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                Text(portTitle)
                    .font(MRAFont.title(14))
                    .foregroundStyle(visual.textPrimary)
                    .lineLimit(1)
                Text("·")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(visual.textTertiary)
                Text(L10n.t(task.target.displayName))
                    .font(MRAFont.body(13))
                    .foregroundStyle(visual.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
                prepModeBadge(task.target.mode)
                ui3StateBadge(task)
                Spacer(minLength: 4)
            }
            HStack(spacing: 8) {
                Text(task.restorePayloadDisplayName)
                    .font(MRAFont.mono(10.5))
                    .foregroundStyle(visual.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(task.restorePayloadDisplayName)
                    .textSelection(.enabled)
                Text(task.backendLabel)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(UI3RunningColors.progress)
                    .padding(.horizontal, 7)
                    .frame(height: 19)
                    .background(UI3RunningColors.progress.opacity(0.12), in: Capsule())
                Spacer(minLength: 4)
                ui3TaskDetails(task)
            }
            // R11.32A5（Track 2）：运行态实时通道灯（高速=绿 / 普通=中性）；
            // 命中实测基准时并列历史能力，绝不把历史能力误读为当前已跑高速。
            runningUSBLampRow(task)
            if let fallback = Self.normalizedPrewarmFallbackReason(
                task.prewarmFallbackReason) {
                Text(L10n.t("预热回退：\(fallback)"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(visual.stateDFU)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .help(fallback)
                    .accessibilityIdentifier("r11-31-8-prewarm-fallback")
            }
            // R11.32A5（Track 2）：仅主/次两台同时活动且命中时展示缓存轻提示
            //（同 USB 根总线 / 主机电池供电）；只读 Track 1 文案，绝不拦路。
            if isPrimary {
                let dualHints = dualDeviceHintLines()
                if !dualHints.isEmpty {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(dualHints, id: \.self) { hint in
                            Text(L10n.t(hint))
                                .font(.system(size: 9.5))
                                .foregroundStyle(visual.textTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityIdentifier("ui3-dual-device-hint")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 7)
        .padding(.bottom, 5)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ui3-task-identity")
    }

    private func ui3IsPrimary(_ task: RestoreTaskSnapshot) -> Bool {
        if let secondary = restore.secondaryTask,
           task.attemptID == secondary.attemptID { return false }
        if let current = restore.currentAttemptID {
            return task.attemptID == current
        }
        if let last = restore.lastCompletedTaskSnapshot {
            return task.attemptID == last.attemptID
        }
        return true
    }

    private func ui3FrozenDurationText(
        _ task: RestoreTaskSnapshot
    ) -> String {
        if let seconds = task.lifecycle.processWallDurationSeconds {
            return durationText(seconds)
        }
        if let seconds = RestoreLifecycleClock.seconds(
            from: task.lifecycle.processLaunched,
            to: task.lifecycle.processExited) {
            return durationText(seconds)
        }
        if let finished = task.finishedAt {
            let start = task.processStartedAt ?? task.userConfirmedAt
            return durationText(max(0, finished.timeIntervalSince(start)))
        }
        return L10n.t("未获取")
    }

    private func ui3VersionText(_ task: RestoreTaskSnapshot) -> String? {
        let version = task.metadata?.productVersion
        let build = task.metadata?.productBuild
        guard version != nil || build != nil else { return nil }
        return (version ?? L10n.t("版本未知"))
            + " · " + (build ?? L10n.t("Build 未知"))
    }

    private func ui3TaskDetails(_ task: RestoreTaskSnapshot) -> some View {
        DisclosureGroup(L10n.t("任务详情")) {
            VStack(alignment: .leading, spacing: 3) {
                Text("ATTEMPT " + task.attemptID.uuidString)
                Text("ECID " + task.target.canonicalHex)
                    .textSelection(.enabled)
                if let version = ui3VersionText(task) {
                    Text("固件版本 " + version)
                }
                // R11.32A5（Track 2）：任务详情折叠区展示本次 attempt 的
                // 通道类型、协商速率与拓扑（未知如实显示未知，绝不推断）。
                let usbSnapshot = usbLinkSpeedCenter.displaySnapshot(
                    attemptID: task.attemptID,
                    canonicalECID: task.target.canonicalHex,
                    modelIdentifier: task.target.productType)
                let usbLamp = Track2USBLampPresentation.running(usbSnapshot)
                Text(L10n.t("USB 通道：") + usbLamp.text
                     + Track2USBLampPresentation.detailSuffix(
                        topology: usbSnapshot.topologyText))
                    .accessibilityIdentifier("ui3-task-usb-details")
                Button(L10n.t("复制完整 attempt UUID")) {
                    copyAttemptUUID(task.attemptID)
                }
                .buttonStyle(.link)
                .font(MRAFont.mono(9.5))
                Text(L10n.t(
                    "RLM：\(L10n.t(rlmTitle(task.rlmStatus))) · 真实阶段：\(ui3PhaseTitle(task))"))
                if let fallback = task.prewarmFallbackReason {
                    Text(L10n.t("通道回退：已自动切回官方 cfgutil（原因：\(fallback)）"))
                        .foregroundStyle(visual.stateDFU)
                }
                if !task.buildManifestSHA256.isEmpty {
                    Text("BuildManifest SHA-256: \(task.buildManifestSHA256)")
                }
                if let whole = task.wholeFileSHA256, !whole.isEmpty {
                    Text("IPSW SHA-256: \(whole)")
                }
                Text(L10n.t(
                    task.rawPersistencePolicy.saveThisRun
                        ? "本次原始日志：已请求保存"
                        : "本次原始日志：未保存"))
                Text(L10n.t(
                    "控制目标不会被左侧端口或右侧查看端口切换"))
                Text(ui3ControlHint(task))
                Text(L10n.t("该百分比只对应当前 Step，不能推导整体完成情况。"))
            }
            .font(MRAFont.mono(9.5))
            .foregroundStyle(visual.textSecondary)
            .textSelection(.enabled)
            .padding(.top, 4)
            .accessibilityIdentifier("ui3-task-details")
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(visual.textTertiary)
    }

    private func ui3StateBadge(_ task: RestoreTaskSnapshot) -> some View {
        if let outcome = task.outcome {
            return AnyView(ui3OutcomeBadge(outcome))
        }
        let text: String
        let tone: Color
        if task.cancellationRequested {
            text = L10n.t("正在取消")
            tone = visual.stateDFU
        } else {
            text = L10n.t(ui3PhaseTitle(task))
            tone = UI3RunningColors.progress
        }
        return AnyView(
            Text(text)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tone)
                .padding(.horizontal, 6)
                .frame(height: 18)
                .background(tone.opacity(0.12), in: Capsule()))
    }

    private func ui3OutcomeBadge(_ outcome: RestoreOutcome) -> some View {
        let text: String
        let tone: Color
        switch outcome {
        case .success:
            text = "SUCCESS"; tone = visual.stateSuccess
        case .failure:
            text = "FAILED"; tone = visual.stateError
        case .canceled:
            text = "CANCELED"; tone = visual.textSecondary
        case .unknown:
            text = "UNKNOWN"; tone = visual.stateDFU
        }
        return Text(text)
            .font(MRAFont.mono(10))
            .foregroundStyle(tone)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(tone.opacity(0.12), in: Capsule())
    }

    private func ui3PhaseTitle(_ task: RestoreTaskSnapshot) -> String {
        if task.processStartedAt == nil {
            return task.cancellationRequested
                ? "正在取消恢复准备"
                : "恢复启动准备中"
        }
        return phaseTitle(task.phase)
    }

    private func ui3ProgressAndControls(
        _ task: RestoreTaskSnapshot,
        isPrimary: Bool
    ) -> some View {
        let progress = RestoreStageProgressPresentation(task: task)
        // R11.31.7（P1-3）：运行中区域统一使用进度投影；进度按 attempt 作用域读取，
        // 条与数字同源（只有 projection.fraction / percentText），无可信数据保持未知。
        let snapshot = restore.progressSnapshot(for: task.attemptID)
        let projection = RestoreLiveProgressProjection.make(
            task: task, snapshot: snapshot)
        let displayFraction = projection?.fraction
        let trustedStepText = projection.flatMap { projection in
            projection.stepText.isEmpty ? nil : projection.stepText
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text(L10n.t(trustedStepText ?? progress.phaseText))
                    .font(MRAFont.label(13))
                    .foregroundStyle(visual.textPrimary)
                    .lineLimit(1)
                Text(task.backendLabel)
                    .font(MRAFont.mono(9.5))
                    .foregroundStyle(visual.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let projection, displayFraction != nil {
                    Text(projection.percentText)
                        .font(.system(size: 20, weight: .bold, design: .monospaced))
                        .foregroundStyle(UI3RunningColors.progress)
                        .monospacedDigit()
                        .accessibilityIdentifier("ui3-progress-percent")
                } else {
                    Text(L10n.t("进行中"))
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundStyle(UI3RunningColors.progress)
                }
            }
            ui3ProgressBar(progress, fraction: displayFraction)
            // R11.31.20（C1-UI）：封印后副文案（不改变 99% 上限行为）。
            if restore.completionAwaitingBootReport {
                Text(L10n.t("系统与固件已写入并封印，目标 Mac 正在开机走进度条，等待启动回报…"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(visual.stateDFU)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(
                        "ui3-sealed-awaiting-boot-report")
            }
            // R11.31.20（C2-UI）：封印前中途断线的诚实提示（三合取成立才显示）。
            if let hint = preSealDisconnectHintText(for: task) {
                Text(hint)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(visual.stateDFU)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(L10n.t("观察超时 ≠ 设备断开"))
                    .accessibilityIdentifier(
                        "ui3-pre-seal-disconnect-hint")
            }
            signingReachabilityRow
            HStack(spacing: 12) {
                // R11.32A（A1-5）：实时已用时 + 同型号参考并排显示；有可靠参考且
                // 未超时才附「参考剩余约 mm:ss」；无参考绝不伪造倒计时。
                // 结束/失败/取消时按最终耗时定格（projection 终态取 outcomeConfirmed）。
                let reference = restore.successDurationReference(
                    for: task.target,
                    metadata: task.metadata)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let projection = RestoreLiveProgressProjection.make(
                        task: task,
                        snapshot: restore.progressSnapshot(
                            for: task.attemptID))
                    let display = RestoreElapsedDisplay(
                        elapsedSeconds: projection?.elapsedSeconds ?? 0,
                        referenceSeconds: reference?.seconds,
                        isTerminal: task.outcome != nil)
                    Text(display.line)
                        .font(MRAFont.mono(10.5))
                        .foregroundStyle(visual.textSecondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .help(reference.map(referenceHelp)
                            ?? L10n.t("本机暂无同型号成功参考；不显示倒计时。"))
                        .accessibilityValue(Text(display.elapsedText))
                        .accessibilityIdentifier("ui3-success-reference")
                }
                Spacer(minLength: 4)
            }
            if let fraction = progress.stageFraction,
               fraction == 0,
               task.stepText.localizedCaseInsensitiveContains("安装系统")
                || task.stepText.localizedCaseInsensitiveContains("Installing system") {
                Text(L10n.t("正在解压/校验固件，首次进度更新可能需要数分钟…"))
                    .font(.system(size: 10))
                    .foregroundStyle(UI3RunningColors.terminalText.opacity(0.62))
                    .accessibilityIdentifier("ui3-zero-percent-hint")
            }
            HStack(spacing: 7) {
                Spacer(minLength: 4)
                if ui3CanCancel(task, isPrimary: isPrimary) {
                    Button(L10n.t("取消 Restore…")) {
                        ui3RequestCancel(task, isPrimary: isPrimary)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(visual.stateError)
                    .accessibilityIdentifier("restore-cancel-visible")
                }
                if ui3ShowsForceKill(task, isPrimary: isPrimary) {
                    Button(L10n.t("强制结束…")) {
                        ui3RequestForceKill(task, isPrimary: isPrimary)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(visual.stateError)
                    .accessibilityIdentifier("restore-force-kill-visible")
                }
                if let directory = task.rawOutputDirectory {
                    Button(L10n.t("打开原始日志目录")) {
                        NSWorkspace.shared.open(directory)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(rawOutputDirectoryExists[directory.path] != true)
                    .task(id: directory.path) {
                        rawOutputDirectoryExists[directory.path] =
                            await RawOutputDirectoryProbe.exists(
                                at: directory)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ui3-task-progress")
    }

    @ViewBuilder
    private func ui3ProgressBar(
        _ progress: RestoreStageProgressPresentation,
        fraction: Double?
    ) -> some View {
        if let fraction {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(visual.hairline)
                    Capsule()
                        .fill(UI3RunningColors.progress)
                        .frame(
                            width: max(
                                2,
                                geo.size.width * CGFloat(fraction)))
                }
            }
            .frame(height: 9)
            .frame(maxWidth: .infinity)
        } else if progress.isIndeterminate {
            ProgressView()
                .progressViewStyle(.linear)
                .tint(UI3RunningColors.progress)
                .frame(maxWidth: .infinity)
        } else {
            Capsule()
                .fill(visual.hairline)
                .frame(height: 9)
                .frame(maxWidth: .infinity)
        }
    }

    private func ui3ControlHint(_ task: RestoreTaskSnapshot) -> String {
        if task.cancellationRequested {
            return L10n.t("正在取消：已发送中断信号，等待进程退出…")
        }
        return L10n.t(
            task.processStartedAt == nil
                ? "Restore 启动准备中；cfgutil 尚未确认运行。"
                : "Restore 正在执行；取消入口保持可见。")
    }

    private func ui3CanCancel(
        _ task: RestoreTaskSnapshot,
        isPrimary: Bool
    ) -> Bool {
        if isPrimary {
            return task.attemptID == restore.currentAttemptID
                && restore.canCancelRestoreTask
        }
        return task.outcome == nil
            && task.attemptID == restore.secondaryTask?.attemptID
    }

    private func ui3ShowsForceKill(
        _ task: RestoreTaskSnapshot,
        isPrimary: Bool
    ) -> Bool {
        guard task.cancellationGraceExpired else { return false }
        if isPrimary {
            return restore.isRestoring
                && restore.canCancelRestoreTask
        }
        return task.outcome == nil
    }

    private func ui3RequestCancel(
        _ task: RestoreTaskSnapshot,
        isPrimary: Bool
    ) {
        if isPrimary {
            pendingCancelAttemptID = task.attemptID
            showCancelConfirmation = true
        } else {
            pendingSecondaryCancelAttemptID = task.attemptID
            secondaryCancelDeviceLabel = task.target.displayName
            secondaryCancelPortLabel = task.target.portDisplayName
            showSecondaryCancelConfirmation = true
        }
    }

    private func ui3RequestForceKill(
        _ task: RestoreTaskSnapshot,
        isPrimary: Bool
    ) {
        if isPrimary {
            pendingForceKillAttemptID = task.attemptID
            showForceKillConfirmation = true
        } else {
            pendingSecondaryForceKillAttemptID = task.attemptID
            secondaryForceKillDeviceLabel = task.target.displayName
            secondaryForceKillPortLabel = task.target.portDisplayName
            showSecondaryForceKillConfirmation = true
        }
    }

    @ViewBuilder
    private func ui3TerminalOutcome(
        _ task: RestoreTaskSnapshot,
        isPrimary: Bool
    ) -> some View {
        if let outcome = task.outcome {
            VStack(alignment: .leading, spacing: 5) {
                if outcome != .success,
                   let diff = goldenBaselines.lastDiffSummary {
                    GoldenBaselineDiffCard(
                        summary: diff,
                        visual: visual,
                        increaseContrast: increaseContrast)
                }
                HStack(spacing: 8) {
                    ui3OutcomeBadge(outcome)
                    HStack(spacing: 3) {
                        Text(L10n.t("执行耗时"))
                        Text(ui3FrozenDurationText(task))
                    }
                    .font(MRAFont.mono(10.5))
                    .foregroundStyle(visual.textSecondary)
                    if let exit = task.exitCode {
                        Text("exit \(exit)")
                            .font(MRAFont.mono(10))
                            .foregroundStyle(
                                outcome == .success
                                    ? visual.stateSuccess
                                    : visual.stateError)
                    }
                    Spacer(minLength: 4)
                    if let archive = task.rawArchive {
                        Button(L10n.t("导出原始日志…")) {
                            exportRawArchive(attemptID: archive.attemptID)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier(
                            isPrimary
                                ? "raw-export-button"
                                : "raw-export-button-b")
                        .disabled(isExportingRawArchive)
                    }
                    if let directory = task.rawOutputDirectory {
                        Button(L10n.t("打开原始日志目录")) {
                            NSWorkspace.shared.open(directory)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(
                            rawOutputDirectoryExists[directory.path] != true)
                        .task(id: directory.path) {
                            rawOutputDirectoryExists[directory.path] =
                                await RawOutputDirectoryProbe.exists(
                                    at: directory)
                        }
                    }
                    if outcome == .failure {
                        Button(L10n.t("复制失败摘要")) {
                            copyFailureSummary(task)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("ui3-copy-failure-summary")
                    }
                    Button(L10n.t("返回准备")) {
                        if restore.dismissCompletedTaskForPresentation(
                            attemptID: task.attemptID) {
                            ui3DismissedFinishedTaskID = task.id
                            ui3RequestedSuccessLogID = nil
                            retainedFollowPortKey = ""
                            onClearViewedTask()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("ui3-terminal-back-to-prep")
                }
                // R11.32A3（P1-3 UI）：终态卡片展示 RSD 守卫推定完成披露；
                // `.success` 徽章不因此升级为「已确认成功」。
                if let disclosure = task.confirmationDisclosure,
                   !disclosure.isEmpty {
                    Text(L10n.t(disclosure))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(visual.stateDFU)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(
                            "ui3-terminal-rsd-guard-disclosure")
                }
                if outcome == .failure {
                    HStack(spacing: 5) {
                        Text(L10n.t("失败阶段：") + ui3PhaseTitle(task))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(visual.stateError)
                        Text(task.failureText.isEmpty
                            ? L10n.t("未提供更多失败原因。")
                            : task.failureText)
                            .font(MRAFont.mono(10))
                            .foregroundStyle(visual.stateError)
                            .textSelection(.enabled)
                            .lineLimit(3)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                } else if outcome == .canceled {
                    Text(L10n.t("取消已确认；任务已结束。"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(visual.textSecondary)
                } else if outcome == .unknown {
                    Text(L10n.t("底层未给出可判定的终态；请以原始日志与归档为准。"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(visual.stateDFU)
                } else {
                    Text(L10n.t("任务已完成。"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(visual.stateSuccess)
                }
                // R11.31.20（C1-UI）：写入/封印完成但未获权威终态的琥珀态。
                // 仅展示：绝不宣称成功，也不清 UNKNOWN。
                if let unconfirmed = restore.completionUnconfirmed {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.t("写入与封印已完成（未等开机回报）· 请确认目标 Mac 正常开机"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(visual.stateDFU)
                            .fixedSize(horizontal: false, vertical: true)
                        if !unconfirmed.reason.isEmpty {
                            Text(unconfirmed.reason)
                                .font(.system(size: 9.5))
                                .foregroundStyle(visual.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityIdentifier("ui3-completion-unconfirmed")
                }
                // R11.31.20（B2-UI）：T2 完成后的手动重启快捷入口 + 诚实回执。
                if task.target.chipID == 0x8012, outcome == .success {
                    HStack(spacing: 8) {
                        Button(L10n.t("立即发送重启请求")) {
                            restore.requestManualReboot()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(restore.lastCompletedFrozenBinding == nil)
                        .help(L10n.t("仅在本次成功后、冻结端口三元组仍一致时发送一次；失败不重试，绝不广播。"))
                        .accessibilityIdentifier("t2-manual-reboot")
                        if let receipt = restore.rebootReceiptText,
                           !receipt.isEmpty {
                            Text(receipt)
                                .font(.system(size: 9.5))
                                .foregroundStyle(visual.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("t2-reboot-receipt")
                        }
                        Spacer(minLength: 0)
                    }
                }
                if !task.failureText.isEmpty && outcome != .failure {
                    Text(task.failureText)
                        .font(MRAFont.mono(10))
                        .foregroundStyle(visual.textSecondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
                HStack(spacing: 8) {
                    Text("ATTEMPT " + task.attemptID.uuidString)
                        .font(MRAFont.mono(9.5))
                        .foregroundStyle(visual.textTertiary)
                        .textSelection(.enabled)
                    if let archive = task.rawArchive {
                        Text(archive.directoryPath)
                            .font(MRAFont.mono(9.5))
                            .foregroundStyle(visual.textTertiary)
                            .lineLimit(1)
                            .help(archive.directoryPath)
                    } else if !task.rawArchiveMessage.isEmpty {
                        Text(L10n.t(task.rawArchiveMessage))
                            .font(.system(size: 9.5))
                            .foregroundStyle(visual.stateDFU)
                            .lineLimit(2)
                    } else if !task.rawPersistencePolicy.saveThisRun {
                        Text(L10n.t("本次未保存完整原始日志。"))
                            .font(.system(size: 9.5))
                            .foregroundStyle(visual.textTertiary)
                    } else {
                        Text(L10n.t("正在写入原始证据与历史记录，导出暂不可用。"))
                            .font(.system(size: 9.5))
                            .foregroundStyle(visual.stateDFU)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(visual.surfaceSubtle)
            .overlay(alignment: .top) {
                Rectangle().fill(visual.hairlineStrong).frame(height: 1)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("ui3-terminal-outcome")
        }
    }

    private func copyFailureSummary(_ task: RestoreTaskSnapshot) {
        let target = task.target
        let aNumber = RepairCodeCatalog.aNumber(
            cpid: target.chipID,
            bdid: target.boardID)
        var lines = [
            "MRA Restore FAILED summary",
            "Model: \(target.displayName)" +
                (aNumber.map { " / \($0)" } ?? ""),
            "ProductType: \(target.productType ?? "未获取")",
            "ECID: \(target.canonicalHex)",
            "BoardID: \(target.boardID.map { String(format: "0x%X", $0) } ?? "未获取")",
            "ChipID: \(target.chipID.map { String(format: "0x%X", $0) } ?? "未获取")",
            "IPSW: \(task.restorePayloadDisplayName)",
            "Version/Build: \((task.metadata?.productVersion ?? "未获取")) / \((task.metadata?.productBuild ?? "未获取"))",
            "Failure stage: \(ui3PhaseTitle(task))",
            "Failure: \(task.failureText.isEmpty ? "未提供更多失败原因。" : task.failureText)",
            "Exit code: \(task.exitCode.map(String.init) ?? "未获取")"
        ]
        let tail = task.cfgutilOutputTail.suffix(15)
        if !tail.isEmpty {
            lines.append("Preview tail (last 15 lines):")
            lines.append(contentsOf: tail)
        }
        let redacted = FailureSummaryRedactor.redact(
            lines.joined(separator: "\n"),
            ecidCanonicalHex: target.canonicalHex)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(redacted, forType: .string)
    }

    private func copyAttemptUUID(_ id: UUID) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(id.uuidString, forType: .string)
    }


    private func savedDraftSection(target: RestoreTarget) -> some View {
        let draft = restore.firmwareDraft(for: target)
        let status = restore.firmwareDraftStatus(for: target)
        return sectionCard(title: L10n.t("已保存的 B 固件草稿")) {
            VStack(alignment: .leading, spacing: 6) {
                if let draft {
                    Text(draft.firmwareDisplayName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                    Text(draftStatusText(status))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button(L10n.t("重新核验并载入")) {
                            Task { @MainActor in
                                restore.selectTarget(id: target.id)
                                guard restore.selectedTarget?.id == target.id else {
                                    restoreActionFeedback = L10n.t(
                                        "目标设备已变化，未载入草稿。")
                                    return
                                }
                                await restore.loadFirmware(url: draft.ipswURL)
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(
                            restore.isRestoreTaskActive
                                || (status != .ready
                                    && status != .requiresReverification))
                        Button(L10n.t("清除草稿")) {
                            restore.discardFirmwareDraft(for: target)
                        }
                        .buttonStyle(.bordered)
                        Spacer()
                    }
                }
            }
        }
    }

    private func firmwareSourceLabel(_ recommendation: FirmwareRecommendation) -> String {
        switch recommendation.source {
        case .modelDefault: return L10n.t("机型默认")
        case .globalDefault, .unknownIdentityGlobalDefault: return L10n.t("全局默认")
        case .firmwareLibraryAutoMatch: return L10n.t("固件库自动匹配")
        case .recentUsedCompatible: return L10n.t("最近使用")
        case .lastSelectedCompatible: return L10n.t("上次选择")
        case .userManualSelection: return L10n.t("手动选择")
        }
    }

    private func chooseDraftFirmware(for target: RestoreTarget) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [ipswType]
        panel.prompt = L10n.t("选择")
        // R11.32A3（P1-6 UI）：非阻塞 sheet，取消/关窗不改变草稿。
        NonBlockingPanel.present(panel) { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                await restore.prepareFirmwareDraft(for: target, url: url)
            }
        }
    }

    @ViewBuilder
    private var navigationCandidateSection: some View {
        if let navigationContextPortID {
            let candidate = navigationCandidateTargetID.flatMap { targetID in
                restore.navigationTargetInventory.first {
                    $0.id == targetID
                }
            }
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "arrow.down.right.circle")
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.t("已确认 DFU，可继续准备 Restore"))
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(
                        L10n.t("操作端口：")
                        + navigationPortName(for: navigationContextPortID))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    if let candidate {
                        Text(L10n.t(candidate.displayIdentity))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        if restore.selectedTargetID == candidate.id {
                            Text(L10n.t("目标已选中；请选择本地 IPSW。"))
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        } else {
                            Button(L10n.t("准备此目标")) {
                                restore.selectTarget(id: candidate.id)
                                self.navigationCandidateTargetID = nil
                                self.navigationContextPortID = nil
                            }
                            .buttonStyle(.bordered)
                        }
                    } else {
                        Text(L10n.t("该物理端口已确认出现 DFU；尚无可唯一归属的 Restore 目标，请等待观察刷新。"))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    self.navigationContextPortID = nil
                    self.navigationCandidateTargetID = nil
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.t("关闭提示"))
            }
            .padding(10)
            .background(
                Color.accentColor.opacity(0.075),
                in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(
                        Color.accentColor.opacity(0.20),
                        lineWidth: 0.7)
            }
        }
    }

    private func navigationPortName(for portID: String) -> String {
        device.orderedDisplayPorts
            .first(where: { $0.id == portID })
            .map { L10n.localizedPortName(device.label(for: $0)) }
            ?? L10n.t("端口身份待确认")
    }

    private var activeRestoreLayout: some View {
        if let pinned = ui3PinnedFailureForViewing {
            return AnyView(ui3TaskWorkspace(pinned))
        }
        if let route = RestoreActiveTaskRoutePolicy.resolve(
            viewedTaskID: viewedTaskID,
            primaryID: restore.currentTask?.id,
            primaryAttemptID: restore.currentTask?.attemptID,
            secondaryID: restore.secondaryTask?.id,
            secondaryAttemptID: restore.secondaryTask?.attemptID),
           let task = [restore.currentTask, restore.secondaryTask]
            .compactMap({ $0 })
            .first(where: { $0.attemptID == route.attemptID }) {
            return AnyView(ui3TaskWorkspace(task))
        }
        if restore.currentTask == nil, let secondary = restore.secondaryTask {
            return AnyView(secondaryLiveLayout(
                secondary,
                target: secondary.target))
        }
        if let viewedTarget,
           viewedTarget.id != restore.currentTask?.target.id {
            return AnyView(devicePreparationLayout(target: viewedTarget))
        }
        return AnyView(activeRestoreLayoutCore)
    }

    private var activeRestoreLayoutCore: some View {
        if let task = restore.currentTask ?? restore.displayedTask {
            return AnyView(ui3TaskWorkspace(task))
        }
        return AnyView(
            Text(L10n.t("当前没有可展示的 Restore 任务。"))
                .font(.system(size: 12))
                .foregroundStyle(visual.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity))
    }

    private func restoreLogResizeHandle(
        currentFraction: CGFloat,
        availableHeight: CGFloat
    ) -> some View {
        ZStack {
            Color.clear
            Capsule()
                .fill(
                    restoreLogResizerHovered
                        ? Color.accentColor.opacity(0.7)
                        : Color.secondary.opacity(0.34))
                .frame(
                    width: restoreLogResizerHovered ? 44 : 36,
                    height: 3)
        }
        .frame(height: 10)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if restoreLogDragStartFraction == nil {
                        restoreLogDragStartFraction = restoreLogPanelFraction
                    }
                    restoreLogPanelFraction = RestoreLogPaneMetrics
                        .adjustedFraction(
                            startingAt: restoreLogDragStartFraction
                                ?? restoreLogPanelFraction,
                            translation: value.translation.height,
                            availableHeight: availableHeight)
                }
                .onEnded { _ in
                    restoreLogDragStartFraction = nil
                })
        .onHover { hovering in
            guard restoreLogResizerHovered != hovering else { return }
            restoreLogResizerHovered = hovering
            if hovering {
                NSCursor.resizeUpDown.push()
            } else {
                NSCursor.pop()
            }
        }
        .onDisappear {
            if restoreLogResizerHovered {
                restoreLogResizerHovered = false
                NSCursor.pop()
            }
        }
        .help(L10n.t("Restore 实时输出"))
        .accessibilityElement()
        .accessibilityLabel(L10n.t("Restore 实时输出"))
        .accessibilityValue("\(Int((currentFraction * 100).rounded()))%")
        .accessibilityAdjustableAction { direction in
            let step: Double
            switch direction {
            case .increment:
                step = 0.05
            case .decrement:
                step = -0.05
            @unknown default:
                return
            }
            restoreLogPanelFraction = RestoreLogPaneMetrics.adjustedFraction(
                startingAt: restoreLogPanelFraction + step,
                translation: 0,
                availableHeight: availableHeight)
        }
        .accessibilityIdentifier("restore-log-resizer")
    }

    private func activeTaskIdentityBar(
        _ task: RestoreTaskSnapshot
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("锁定的 Restore 目标"))
                    .font(.system(size: 11, weight: .semibold))
                Text(L10n.t(task.target.displayIdentity))
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(2)
                Text(L10n.t(
                    "\(task.target.portDescription) · ECID \(task.target.canonicalHex)"))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            statusBadge(
                currentPhaseTitle(task),
                tone: restore.isRestoring
                    ? .accentColor
                    : .orange)
        }
    }

    private func activeTaskSupportingDetails(
        _ task: RestoreTaskSnapshot
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 12) {
                Label(
                    task.restorePayloadDisplayName,
                    systemImage: "shippingbox")
                    .lineLimit(1)
                Text(L10n.t(
                    task.rawPersistencePolicy.saveThisRun
                        ? "本次原始日志：已请求保存"
                        : "本次原始日志：未保存"))
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.secondary)

            DisclosureGroup(
                L10n.t("查看锁定目标与本次日志策略")) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t(
                        "控制目标不会被左侧端口或右侧查看端口切换"))
                    Text(L10n.t(
                        "Restore 尝试：\(task.attemptID.uuidString)"))
                    Text(L10n.t(
                        "RLM：\(rlmTitle(task.rlmStatus)) · 真实阶段：\(currentPhaseTitle(task))"))
                    if !task.buildManifestSHA256.isEmpty {
                        Text("BuildManifest SHA-256: \(task.buildManifestSHA256)")
                    }
                    if let whole = task.wholeFileSHA256, !whole.isEmpty {
                        Text("IPSW SHA-256: \(whole)")
                    }
                }
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .padding(.top, 5)
            }
            .font(.system(size: 10.5, weight: .medium))

            if !task.failureText.isEmpty {
                Text(task.failureText)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .lineLimit(5)
            }
        }
    }

    private var restoreLiveOutputSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Label(
                    L10n.t("Restore 实时输出"),
                    systemImage: "terminal")
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                Text(L10n.t("cfgutil 内存尾部"))
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Text(L10n.t(RestoreLiveEvidenceCopy.panelDescription))
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
            // R11.31.11 Track A：逐行 SwiftUI Text 渲染已整体替换为原生
            // RestoreLiveLogTextView；自动滚底在 AppKit 内完成。
            RestoreLiveLogTextView(
                snapshot: .raw(
                    lines: restore.currentTask?.cfgutilOutputTail ?? [],
                    sequence: restore.currentTask?.cfgutilOutputSequence ?? 0,
                    placeholder: L10n.t(
                        restore.isRestoring
                            ? "等待 cfgutil 输出…"
                            : "cfgutil 尚未实际启动；当前没有子进程输出。")),
                fontSize: workbenchFontScale.logFontSize(9.7),
                rawLineTone: .info)
                .frame(maxWidth: .infinity, minHeight: 96)
                .background(
                    Color(nsColor: .textBackgroundColor)
                        .opacity(0.34),
                    in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(
                            Color.secondary.opacity(0.16),
                            lineWidth: 0.7)
                }
        }
        .accessibilityIdentifier("restore-live-output")
    }

    private var preparationCancelInset: some View {
        activeCancelBar
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
            .overlay(alignment: .top) {
                Divider()
            }
            .accessibilityIdentifier("restore-preparation-cancel-pinned")
    }

    private var finalizingEvidenceInset: some View {
        HStack(spacing: 8) {
            Label(
                L10n.t("Restore 已结束，正在写入日志与历史记录；此阶段不可取消。"),
                systemImage: "clock.arrow.circlepath")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) {
            Divider()
        }
        .accessibilityIdentifier("restore-finalizing-pinned")
    }

    private var activeCancelBar: some View {
        HStack(spacing: 8) {
            Text(L10n.t(
                restore.currentTask?.cancellationRequested == true
                    ? "正在取消：已发送中断信号，等待进程退出…"
                    : (restore.isRestoring
                        ? "Restore 正在执行；取消入口保持可见。"
                        : "Restore 启动准备中；cfgutil 尚未确认运行。")))
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 6)
            if restore.canCancelRestoreTask,
               let task = restore.currentTask {
                Button(L10n.t(task.cancellationRequested
                    ? "取消请求已发送"
                    : (task.processStartedAt == nil
                        ? "取消恢复准备…"
                        : "取消恢复…"))) {
                    pendingCancelAttemptID = restore.currentAttemptID
                    showCancelConfirmation = true
                }
                .buttonStyle(.bordered)
                .disabled(task.cancellationRequested)
                .accessibilityIdentifier("restore-cancel-visible")
            }
            if restore.isRestoring,
               restore.currentTask?.cancellationGraceExpired == true {
                Button(L10n.t("强制结束无响应进程…")) {
                    pendingForceKillAttemptID = restore.currentAttemptID
                    showForceKillConfirmation = true
                }
                .buttonStyle(.bordered)
                .tint(.red)
            }
            if let directory = restore.currentTask?.rawOutputDirectory {
                Button(L10n.t("打开本次原始日志目录")) {
                    NSWorkspace.shared.open(directory)
                }
                .buttonStyle(.bordered)
                .disabled(rawOutputDirectoryExists[directory.path] != true)
                .task(id: directory.path) {
                    rawOutputDirectoryExists[directory.path] =
                        await RawOutputDirectoryProbe.exists(at: directory)
                }
            }
        }
    }

    private var targetSection: some View {
        sectionCard(title: "1  Restore 目标") {
            HStack(spacing: 10) {
                Picker(
                    L10n.t("Restore 浏览端口"),
                    selection: Binding(
                        get: { restore.browsePortScope },
                        set: { restore.selectBrowsePort($0) })
                ) {
                    Text(L10n.t("全部可见端口"))
                        .tag(Optional<String>.none)
                    ForEach(restore.availableBrowsePorts) { port in
                        Text(L10n.t(port.displayName))
                            .tag(Optional(port.key))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)

                if restore.activeAttempt != nil {
                    Text(L10n.t("任务启动中 · 浏览端口不会改变冻结目标"))
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
            }

            if let attempt = restore.activeAttempt {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t(attempt.target.displayIdentity))
                        .font(.system(size: 13, weight: .semibold))
                    Text(L10n.t(
                        "\(attempt.portDisplayName) · ECID \(attempt.canonicalECID) · 任务期间目标已锁定"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 10) {
                    Picker(
                        L10n.t("DFU / Recovery 目标"),
                        selection: Binding(
                            get: { restore.selectedTargetID },
                            set: {
                                if let id = $0 {
                                    restore.selectTarget(id: id)
                                }
                            })
                    ) {
                        if restore.availableTargets.isEmpty {
                            Text(restore.targetObservationIsStale
                                ? restore.targetObservationDisclosure
                                : L10n.t("未发现 DFU / Recovery 目标"))
                                .tag(Optional<String>.none)
                        }
                        ForEach(restore.availableTargets) { target in
                            HStack(spacing: 5) {
                                Text(L10n.t(target.displayIdentity))
                                if target.portKey == nil {
                                    Text(L10n.t("未归属"))
                                        .foregroundStyle(.orange)
                                }
                            }
                            .tag(Optional(target.id))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if restore.targetObservationIsStale {
                        Text(restore.targetObservationDisclosure)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if restore.selectedTarget == nil, !restore.availableTargets.isEmpty {
                        Text(L10n.t("请选择目标"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.orange)
                    } else if let selected = restore.selectedTarget,
                              selected.portKey == nil {
                        Text(L10n.t("端口未归属（未校准）"))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    }

                    Button(L10n.t("刷新")) {
                        restore.refreshTargets()
                    }
                    .buttonStyle(.bordered)
                }
                if let target = restore.selectedTarget {
                    Text(L10n.t(
                        "\(target.productType ?? "ProductType 未知") · \(target.portDescription)"))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var firmwareSection: some View {
        sectionCard(title: "2  本地 IPSW") {
            HStack(spacing: 8) {
                Button(L10n.t("选择本地 IPSW…")) {
                    showFileImporter = true
                }
                .buttonStyle(.borderedProminent)
                .disabled(restore.isRestoreTaskActive || restore.isLoadingFirmware)

                Button(L10n.t("选择固件文件夹…")) {
                    chooseFirmwareDirectory()
                }
                .buttonStyle(.bordered)
                .disabled(restore.isRestoreTaskActive || restore.isLoadingFirmware)

                Spacer(minLength: 0)
            }

            if !restore.firmwareLibraryEntries.isEmpty {
                HStack(spacing: 8) {
                    Picker(
                        L10n.t("固件库"),
                        selection: Binding(
                            get: { restore.firmwareLibraryEntryID },
                            set: { id in
                                if let id {
                                    restore.selectFirmwareFromLibrary(id: id)
                                }
                            })
                    ) {
                        ForEach(restore.firmwareLibraryEntries) { entry in
                            Text(entryLabel(entry))
                                .tag(Optional(entry.id))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .disabled(restore.isRestoreTaskActive || restore.isLoadingFirmware)

                    Button(L10n.t("刷新固件库")) {
                        Task { await restore.refreshFirmwareLibrary() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(restore.isRestoreTaskActive || restore.isLoadingFirmware)
                }
            }

            HStack(spacing: 8) {
                Menu {
                    if restore.recentFirmwareUses.isEmpty {
                        Text(L10n.t("尚无最近使用记录"))
                    } else {
                        ForEach(restore.recentFirmwareUses) { use in
                            Button(
                                "\(use.reference.fileName) · \(use.reference.versionLabel) · \(use.modelFamilyKey?.rawValue ?? L10n.t("机型未知"))"
                            ) {
                                _ = restore.useFirmwareReference(
                                    use.reference)
                            }
                            .disabled(
                                restore.resolveFirmwareReference(
                                    use.reference)?.isUsable != true)
                        }
                    }
                } label: {
                    Label(L10n.t("最近使用"), systemImage: "clock.arrow.circlepath")
                }
                .menuStyle(.borderlessButton)
                .disabled(restore.isRestoreTaskActive)

                Button(L10n.t("设为全局默认")) {
                    _ = restore.setSelectedFirmwareAsGlobalDefault()
                }
                .buttonStyle(.bordered)
                .disabled(
                    restore.isRestoreTaskActive
                        || restore.firmwareLibraryEntryID == nil
                        || restore.firmwareValidity != .valid)

                Button(L10n.t("设为当前机型默认")) {
                    _ = restore.setSelectedFirmwareAsModelDefault()
                }
                .buttonStyle(.bordered)
                .disabled(
                    restore.isRestoreTaskActive
                        || restore.firmwareLibraryEntryID == nil
                        || restore.firmwareValidity != .valid
                        || restore.selectedTarget.map {
                            ModelFamilyKey.resolve(
                                identity: $0.firmwareIdentity) == nil
                        } ?? true)
                Spacer(minLength: 0)
            }
            .font(.system(size: 10))

            if !restore.firmwarePreferenceIssue.isEmpty {
                Label(
                    L10n.t(restore.firmwarePreferenceIssue),
                    systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if restore.firmwareSelectionSource != .none {
                HStack(spacing: 8) {
                    statusBadge(
                        L10n.t(selectionSourceTitle),
                        tone: restore.firmwareSelectionSource == .userManualSelected
                            ? .blue
                            : .secondary)
                    if let recommendation = restore.recommendedFirmware {
                        if let tier = recommendation.tier {
                            statusBadge(
                                "Tier \(tier.rawValue)",
                                tone: .secondary)
                        }
                        Text(L10n.t(trustTitle(recommendation.trust)))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        if recommendation.requiresManualConfirmation {
                            statusBadge(
                                L10n.t("需人工确认"),
                                tone: .orange)
                        }
                    }
                    if restore.firmwareSelectionSource == .userManualSelected {
                        Button(L10n.t("恢复自动推荐")) {
                            restore.restoreAutomaticRecommendation()
                        }
                        .buttonStyle(.link)
                    }
                }
            }

            if let recommendation = restore.recommendedFirmware {
                Text(L10n.t(recommendation.basis))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let url = restore.firmwareURL {
                VStack(alignment: .leading, spacing: 5) {
                    Text(url.lastPathComponent)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    HStack(spacing: 8) {
                        statusBadge(
                            restore.firmwareValidity.rawValue,
                            tone: validityTone)
                        statusBadge(
                            restore.hardwareCompatibility.status.rawValue,
                            tone: compatibilityTone)
                        if restore.isLoadingFirmware {
                            ProgressView().controlSize(.small)
                        }
                    }
                    if let metadata = restore.firmwareMetadata {
                        Text(L10n.t(
                            "版本 \(metadata.productVersion ?? "未知") · Build \(metadata.productBuild ?? "未知")"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Text(L10n.t(restore.hardwareCompatibility.message))
                        .font(.system(size: 11))
                        .foregroundStyle(compatibilityTone)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(L10n.t("Apple 签名状态：未知（仅验证本地硬件 Manifest）"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    if !restore.buildManifestSHA256.isEmpty {
                        Text("BuildManifest SHA-256: \(restore.buildManifestSHA256)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(2)
                    }
                    HStack(spacing: 8) {
                        Button(L10n.t("校验完整 IPSW SHA-256…")) {
                            Task { await restore.computeFirmwareSHA256() }
                        }
                        .buttonStyle(.bordered)
                        .disabled(restore.isComputingHash || restore.isLoadingFirmware)
                        if restore.isComputingHash {
                            ProgressView().controlSize(.small)
                        }
                    }
                    if !restore.firmwareSHA256.isEmpty {
                        Text("完整 IPSW SHA-256: \(restore.firmwareSHA256)")
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(2)
                    }
                }
            }

            if !restore.firmwareCandidates.isEmpty {
                Text(L10n.t("文件夹内发现 \(restore.firmwareCandidates.count) 个 IPSW"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            if !restore.firmwareLibraryMessage.isEmpty {
                Text(L10n.t(restore.firmwareLibraryMessage))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var confirmationSection: some View {
        sectionCard(title: "3  开始恢复") {
            if restore.firmwareURL != nil,
               restore.firmwareValidity == .valid,
               restore.hardwareCompatibility.status == .unverified {
                Label(
                    L10n.t(restore.confirmationWarning),
                    systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle(
                L10n.t("保存本次 Restore 原始日志"),
                isOn: Binding(
                    get: { restore.rawSaveRequested(for: restore.selectedTarget) },
                    set: { restore.setRawSaveRequested($0, for: restore.selectedTarget) })
            )
            .toggleStyle(.checkbox)
            .disabled(restore.isTaskActive(for: restore.selectedTarget))
            .accessibilityIdentifier("restore-save-raw-this-run")
            Text(L10n.t(
                "此选择只作用于下一次 Restore，不改变全局默认。关闭时不会创建 Restore raw、Staging 或隐藏副本。"))
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button(L10n.t("修复固件（Revive · 保留资料）")) {
                    guard let targetID = restore.selectedTarget?.id,
                          restore.freezeRestoreConfirmation(
                            targetID: targetID, operation: .revive) else {
                        return
                    }
                    pendingPrimaryTargetID = targetID
                    showReviveConfirmation = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!restore.canStartRestore)
                .accessibilityIdentifier("restore-revive-primary")

                Button(L10n.t("确认擦除数据并恢复…")) {
                    guard let targetID = restore.selectedTarget?.id,
                          restore.freezeRestoreConfirmation(targetID: targetID) else {
                        return
                    }
                    pendingPrimaryTargetID = targetID
                    showStartConfirmation = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!restore.canStartRestore)

                if !restore.isRestoreTaskActive && !restore.startDisabledReason.isEmpty {
                    HStack(spacing: 6) {
                        Text(L10n.t(restore.startDisabledReason))
                        if !restore.isCfgutilAvailable {
                            Button(L10n.t("重新检测")) {
                                _ = restore.redetectCfgutilAvailability()
                            }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("cfgutil-redetect")
                        }
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(L10n.t("Restore 会抹除目标 Mac 上的数据。本工具不会自动开始，也不会检测到设备后自动刷机。"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !restore.restoreHistoryMessage.isEmpty {
                Text(L10n.t(restore.restoreHistoryMessage))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func currentTaskSection(
        showsActions: Bool = true
    ) -> some View {
        sectionCard(title: "4  当前任务") {
            if let task = restore.displayedTask {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.t(task.target.displayIdentity))
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(2)
                            Text(L10n.t(task.restorePayloadDisplayName))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Text(L10n.t(currentPhaseTitle(task)))
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                    }

                    if let attempt = restore.activeAttempt,
                       task.processStartedAt == nil {
                        Text(L10n.t("准备阶段：\(attemptStageTitle(attempt.stage))"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }

                    RestoreStageProgressView(task: task)

                    if task.processStartedAt != nil {
                        TimelineView(.periodic(from: .now, by: 5)) { context in
                            Text(L10n.t("运行：\(runDurationText(task))"))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let outcome = task.outcome {
                        HStack(spacing: 8) {
                            statusBadge(outcome.rawValue, tone: outcomeTone(outcome))
                            Text(L10n.t("退出码：\(task.exitCode.map(String.init) ?? "未知")"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Text(L10n.t(task.tailComplete ? "stdout/stderr 尾部已收齐" : "输出尾部不完整"))
                                .font(.system(size: 11))
                                .foregroundStyle(
                                    task.tailComplete ? Color.secondary : Color.orange)
                        }
                        // R11.32A3（P1-3 UI）：历史/详情卡统一披露 RSD 守卫
                        // 推定完成；独立于成功统计，不冒充已确认成功。
                        if let disclosure = task.confirmationDisclosure,
                           !disclosure.isEmpty {
                            Text(L10n.t(disclosure))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Color.orange)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier(
                                    "restore-task-detail-rsd-guard-disclosure")
                        }
                    }

                    Text(L10n.t("RLM 日志：\(rlmTitle(task.rlmStatus))"))
                        .font(.system(size: 11))
                        .foregroundStyle(task.rlmStatus == .unavailable ? .orange : .secondary)
                    if let raw = task.rlmRawLogURL {
                        Text(raw.path)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .textSelection(.enabled)
                    }

                    Text(L10n.t(
                        task.rawPersistencePolicy.saveThisRun
                            ? "本次已请求保存完整原始日志。"
                            : "本次未保存完整原始日志；结束后可能无法补导出。"))
                        .font(.system(size: 10))
                        .foregroundStyle(
                            task.rawPersistencePolicy.saveThisRun
                                ? Color.secondary
                                : Color.orange)
                    if task.rawPersistencePolicy.saveThisRun
                        || task.rawEvidenceStatus
                            != .notSavedByChoice {
                        Text(L10n.t(
                            "原始证据：\(rawEvidenceTitle(task.rawEvidenceStatus))"))
                            .font(.system(size: 10))
                            .foregroundStyle(
                                task.rawEvidenceStatus == .complete
                                    ? Color.secondary
                                    : Color.orange)
                    }
                    if !task.rawArchiveMessage.isEmpty {
                        Text(L10n.t(task.rawArchiveMessage))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    if let archive = task.rawArchive {
                        Button(L10n.t("导出原始日志…")) {
                            exportRawArchive(attemptID: archive.attemptID)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("raw-export-button")
                        .disabled(isExportingRawArchive)
                    }

                    if restore.restoreHistoryStatistics.hasTrustedDuration {
                        let average = restore.restoreHistoryStatistics.averageDurationSeconds ?? 0
                        let median = restore.restoreHistoryStatistics.medianDurationSeconds ?? 0
                        Text(L10n.t(
                            "可信历史参考：平均 \(durationText(average)) · 中位 \(durationText(median)) · 样本 \(restore.restoreHistoryStatistics.trustedRuntimeSampleCount)"))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    } else if task.outcome != nil {
                        Text(L10n.t("同机型同固件暂无可信耗时参考"))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    // R11.32A3（P1-3 UI）：RSD 守卫推定完成独立展示，
                    // 明确排除在「已确认成功」与可信耗时统计之外。
                    if restore.restoreHistoryStatistics
                        .rsdGuardInferredCount > 0 {
                        Text(L10n.t(
                            "另有 \(restore.restoreHistoryStatistics.rsdGuardInferredCount) 条「RestoreOS 阶段成功；已结束主机等待，设备终态待确认」未计入已确认成功与可信耗时。"))
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier(
                                "restore-rsd-guard-inferred-stats")
                    }

                    if !task.failureText.isEmpty {
                        Text(task.failureText)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                            .lineLimit(6)
                    }

                    if showsActions {
                        HStack(spacing: 8) {
                            if restore.canCancelRestoreTask {
                                Button(L10n.t(task.cancellationRequested
                                    ? "取消请求已发送"
                                    : (task.processStartedAt == nil ? "取消恢复准备…" : "取消恢复…"))) {
                                    pendingCancelAttemptID = restore.currentAttemptID
                                    showCancelConfirmation = true
                                }
                                .buttonStyle(.bordered)
                                .disabled(task.cancellationRequested)
                            }
                            if restore.isRestoring && task.cancellationGraceExpired {
                                Button(L10n.t("强制结束无响应进程…")) {
                                    pendingForceKillAttemptID = restore.currentAttemptID
                                    showForceKillConfirmation = true
                                }
                                .buttonStyle(.bordered)
                                .tint(.red)
                            }
                            if let directory = task.rawOutputDirectory {
                                Button(L10n.t("打开本次原始日志目录")) {
                                    NSWorkspace.shared.open(directory)
                                }
                                .buttonStyle(.bordered)
                                .disabled(
                                    rawOutputDirectoryExists[directory.path]
                                        != true)
                                .task(id: directory.path) {
                                    rawOutputDirectoryExists[directory.path] =
                                        await RawOutputDirectoryProbe.exists(
                                            at: directory)
                                }
                            }
                        }
                    }
                }
            } else {
                Text(L10n.t("暂无恢复任务"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            if !restore.errorMessage.isEmpty {
                Text(L10n.t(restore.errorMessage))
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !restore.message.isEmpty, restore.displayedTask == nil {
                Text(L10n.t(restore.message))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var confirmationMessage: Text {
        guard let target = restore.selectedTarget else {
            return Text(L10n.t("请先选择 Restore 目标。"))
        }
        return Text(L10n.t("""
        目标：\(target.displayName)
        ECID：\(target.canonicalHex)
        端口：\(target.portDescription)
        \(target.portKey == nil ? "端口未归属（未校准）；ECID/CPID/BDID 绑定仍有效，请再次核对物理连接。" : "")
        IPSW：\(restore.firmwareURL?.lastPathComponent ?? "未选择")

        \(restore.confirmationWarning)

        \(restore.rawSaveRequestedThisRun
            ? "本次将保存完整原始日志；保存失败只影响证据完整性，不改写 Restore 结果。"
            : "本次完整原始日志不会保存，结束后可能无法补导出。Restore 执行、状态、结果和取消不受影响。")

        这将抹除目标 Mac 上的所有数据，且不可撤销。
        """))
        + autoRebootConfirmationNotice
    }

    /// R11.31.20（B2-UI）：确认弹窗预告本次完成后会自动发送重启请求。
    /// 只在偏好开启时展示；文案与实际发送条件保持诚实一致。
    private var autoRebootConfirmationNotice: Text {
        guard t2AutoRebootPreferenceEnabledForNotice else { return Text("") }
        return Text("\n\n" + L10n.t("本次完成后将自动发送重启请求"))
    }

    private var t2AutoRebootPreferenceEnabledForNotice: Bool {
        t2AutoRebootAfterCompletion
    }

    private func sectionCard<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(L10n.t(title))
                .font(.system(size: 13, weight: .semibold))
            content()
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.14), lineWidth: 1))
    }

    private func statusBadge(_ text: String, tone: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(tone.opacity(0.12)))
            .foregroundStyle(tone)
    }

    private var validityTone: Color {
        switch restore.firmwareValidity {
        case .valid: return .secondary
        case .unverified: return .orange
        case .invalid: return .red
        }
    }

    private var compatibilityTone: Color {
        switch restore.hardwareCompatibility.status {
        case .compatible: return .green
        case .unverified: return .orange
        case .incompatible: return .red
        }
    }

    private func outcomeTone(_ outcome: RestoreOutcome) -> Color {
        switch outcome {
        case .success: return .green
        case .failure: return .red
        case .canceled: return .orange
        case .unknown: return .secondary
        }
    }

    private func phaseTitle(_ phase: RestoreTaskPhase) -> String {
        switch phase {
        case .userConfirmed: return "已确认，准备采集"
        case .processStarted: return "cfgutil 已启动"
        case .restoreActivityObserved: return "已观察到恢复活动"
        case .terminal: return "任务已结束"
        }
    }

    private func currentPhaseTitle(_ task: RestoreTaskSnapshot) -> String {
        if let attempt = restore.activeAttempt,
           task.processStartedAt == nil {
            return attempt.cancelRequested
                ? "正在取消恢复准备"
                : "恢复启动准备中"
        }
        return phaseTitle(task.phase)
    }

    private func attemptStageTitle(_ stage: PendingRestoreAttemptStage) -> String {
        switch stage {
        case .userConfirmed:
            return "已创建恢复尝试"
        case .waitingForFreshHeartbeat:
            return "等待新鲜设备观察"
        case .validatingPreflight:
            return "复验冻结目标、端口与 IPSW"
        case .preparingRLM:
            return "准备日志会话"
        case .readyToLaunch:
            return "提交最终启动许可"
        case .processLaunching:
            return "启动 cfgutil"
        case .processRunning:
            return "cfgutil 运行中"
        case .processExited:
            return "进程已退出，等待双流收尾"
        case .bothStreamsEOF:
            return "双流 EOF 已完成"
        case .outcomeConfirmed:
            return "结果已确认"
        case .finalizingEvidence:
            return "写入轻量历史与证据状态"
        case .completed:
            return "任务完成"
        }
    }

    private func rlmTitle(_ status: RestoreRLMLogStatus) -> String {
        switch status {
        case .recordingReused: return "复用当前录制会话"
        case .startedOwnedSession: return "已由本任务启动单一会话"
        case .notRequested: return "未请求 Restore 自有日志"
        case .unavailable: return "不可用（不阻断 cfgutil）"
        case .completedWithPartialEvidence: return "已写入；完整性仍需验证"
        }
    }

    private func rawEvidenceTitle(
        _ status: RestoreRawEvidenceStatus
    ) -> String {
        switch status {
        case .notRequested:
            return "未请求"
        case .notSavedByChoice:
            return "按用户选择未保存"
        case .pendingBatch4:
            return "兼容旧记录"
        case .complete:
            return "完整并已校验"
        case .incompleteProtected:
            return "不完整，已保护"
        case .unavailable:
            return "不可用"
        }
    }

    private var selectionSourceTitle: String {
        switch restore.firmwareSelectionSource {
        case .none: return "未选择固件来源"
        case .systemRecommended: return "系统自动推荐"
        case .userManualSelected: return "用户手动选择"
        }
    }

    private func trustTitle(_ trust: FirmwareRecognitionTrust) -> String {
        switch trust {
        case .recentUserUsage: return "最近实际启动记录"
        case .explicitUserDefault: return "用户显式默认"
        case .firmwareLibraryAutoMatch: return "固件库自动匹配"
        case .previousUserSelection: return "上次手动选择"
        case .manualUserSelection: return "用户手动选择"
        }
    }

    private func entryLabel(_ entry: FirmwareLibraryEntry) -> String {
        let state: String
        if let accessState = entry.accessState {
            switch accessState {
            case .unreadable: state = "无法读取"
            case .cloudNotDownloaded: state = "iCloud 未下载"
            }
        } else {
            switch entry.state {
            case .available: state = "可用"
            case .missing: state = "文件丢失"
            case .ambiguous: state = "重定位有歧义"
            case .invalid: state = "无效"
            }
        }
        let version = entry.metadata?.productVersion ?? "未知版本"
        let build = entry.metadata?.productBuild ?? "未知 Build"
        return L10n.t(
            "\(entry.url.lastPathComponent) · \(version) · \(build) · \(state)")
    }

    private func runDurationText(_ task: RestoreTaskSnapshot) -> String {
        let seconds: TimeInterval
        if let duration = task.lifecycle.processWallDurationSeconds {
            seconds = duration
        } else if let launched = task.lifecycle.processLaunched {
            let now = RestoreLifecycleClock.now()
            seconds = RestoreLifecycleClock.seconds(
                from: launched,
                to: now) ?? 0
        } else {
            return L10n.t("尚未启动")
        }
        return durationText(seconds)
    }

    private func referenceHelp(_ reference: RestoreSuccessDurationReference) -> String {
        let firmware = [reference.firmwareVersion, reference.firmwareBuild]
            .compactMap { $0 }.joined(separator: " · ")
        switch reference.priority {
        case .sameECIDAndFirmware:
            return L10n.t("同 ECID 同固件") + (firmware.isEmpty ? "" : " · " + firmware)
        case .sameModelAndFirmware:
            return L10n.t("同机型同固件") + (firmware.isEmpty ? "" : " · " + firmware)
        case .sameModelRecent:
            return L10n.t("同机型最近成功") + (firmware.isEmpty ? "" : " · " + firmware)
        }
    }

    private func durationText(_ duration: TimeInterval) -> String {
        let seconds = max(0, Int(duration.rounded()))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private func chooseFirmwareDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.t("选择")
        // R11.32A3（P1-6 UI）：非阻塞 sheet，取消/关窗直接返回。
        NonBlockingPanel.present(panel) { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await restore.scanFirmwareDirectory(url) }
        }
    }
}

// MARK: - R11.31.20（C2-UI）封印前断线提示（纯展示判定，绝不发命令）

/// 封印前中途断线提示的三合取判定。
///
/// 移除事实有两个来源（任一成立即可，**首选结构化 IOKit removal**）：
/// - `structuredRemovalObserved`：`USBHotplugMonitor.lastRemovalMatches(
///   locationID:)` 的 IOUSBHostDevice terminated 事实；
/// - `proxyRemovalObserved`：**仅当观测有效时**该目标端口在当前 `livePorts`
///   中已观察不到设备（观察失败不算断开，由 `observationValid` 把门）。
///
/// (a) 目标原本在 DFU/Recovery，且移除事实成立；
/// (b) 恢复进程已退出 / 任务已进入终态；
/// (c) 最后已知阶段尚未观察到封印/启动回报。
///
/// 只有三项同时成立才提示「可能已断开」；任何一项不成立一律不显示。
enum RestorePreSealDisconnectHint {
    static func shouldShow(
        targetWasDFUOrRecovery: Bool,
        observationValid: Bool,
        proxyRemovalObserved: Bool,
        structuredRemovalObserved: Bool,
        restoreProcessEnded: Bool,
        sealObserved: Bool
    ) -> Bool {
        guard targetWasDFUOrRecovery else { return false }
        let removalObserved = structuredRemovalObserved
            || (observationValid && proxyRemovalObserved)
        guard removalObserved else { return false }
        guard restoreProcessEnded else { return false }
        return !sealObserved
    }
}
