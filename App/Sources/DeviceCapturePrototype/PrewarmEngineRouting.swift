import CryptoKit
import Foundation
import AppKit

/// R10 integration seam: decides whether a Restore may use the prewarmed
/// bundle, and adapts `PrewarmRestoreRunner` to the existing Restore engine
/// protocol. All conditions fail closed; the caller keeps using cfgutil.
private final class PrewarmLaunchTimestampBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: RestoreLifecycleTimePoint?
    func set(_ point: RestoreLifecycleTimePoint) {
        lock.lock(); value = point; lock.unlock()
    }
    func get() -> RestoreLifecycleTimePoint? {
        lock.lock(); defer { lock.unlock() }; return value
    }
}

/// R11.24：预热功能的入口状态。只有 `.enabled` 才进入缓存路由；其余都是
/// 正常的官方通道，绝不标注为失败。
enum PrewarmFeatureGate: Equatable, Sendable {
    case enabled
    case disabledByUser
    case forcedOfficial
    case fixtureDisabled
}

/// R11.24：一次启动的预热路由结果。
///
/// `bundleURL != nil` 表示本次会走预热引擎；nil 表示官方 cfgutil。
/// `preStartFallbackReason` 只覆盖「缓存已命中、但启动前校验拒绝」这类
/// 异常；强制官方 / 用户关闭 / 版本不支持 / 尚未预热都属于正常通道，
/// 该字段为 nil，不得在 UI 上标注为失败。
struct PrewarmRoutingDecision: Equatable, Sendable {
    enum Cause: Equatable, Sendable {
        case prewarmReady
        case featureDisabled
        case forcedOfficial
        case fixtureDisabled
        case versionNotApplicable(String)
        case eligibilityNotApplicable
        case cacheMissing
        case recordNotVerified(String)
        case externalRootUnavailable(String)
        case buildManifestMismatch
        case bundleDirectoryMissing
        case bootabilityBundleMissing
        case quickVerifyFailed(String)
    }

    let cause: Cause
    let bundleURL: URL?
    /// R11.31.8：与本次安全回退无关的独立诊断（例如外置预热根不可用）。
    /// 只用于可观测性，绝不替代 `preStartFallbackReason`，也不得伪装成缓存损坏。
    let diagnostics: [String]

    init(
        cause: Cause,
        bundleURL: URL?,
        diagnostics: [String] = []
    ) {
        self.cause = cause
        self.bundleURL = bundleURL
        self.diagnostics = diagnostics
    }

    var usesPrewarm: Bool { bundleURL != nil }

    /// 外置预热盘的独立诊断文本（若存在）。不得当作缓存失败原因。
    var externalDiagnosticText: String? {
        diagnostics.first
    }

    var preStartFallbackReason: String? {
        switch cause {
        case .prewarmReady, .featureDisabled, .forcedOfficial,
             .fixtureDisabled, .versionNotApplicable,
             .eligibilityNotApplicable, .cacheMissing:
            return nil
        case .recordNotVerified(let detail):
            // R11.31.8：历史缓存“待验证”不是校验失败；不得用失败文案冒充。
            if detail.contains("尚未完成验证") {
                return "预热缓存待重新验证，本次使用官方 cfgutil：" + detail
            }
            return Self.reason(
                "预热缓存尚未通过目录恢复结构校验，已回退官方 cfgutil。",
                detail: detail)
        case .externalRootUnavailable(let reason):
            return Self.reason(
                "外部预热根不可用，已回退官方 cfgutil。", detail: reason)
        case .buildManifestMismatch:
            return Self.reason(
                "预热缓存的 BuildManifest 与当前固件不一致，已回退官方 cfgutil。")
        case .bundleDirectoryMissing:
            return Self.reason("预热缓存目录不可用，已回退官方 cfgutil。")
        case .bootabilityBundleMissing:
            return Self.reason(
                "预热包缺少 BootabilityBundle，已回退官方 cfgutil 完整 IPSW。")
        case .quickVerifyFailed(let detail):
            return Self.reason(
                "预热缓存完整性校验未通过，已回退官方 cfgutil。",
                detail: detail)
        }
    }

    static func prewarm(
        _ bundleURL: URL,
        diagnostics: [String] = []
    ) -> PrewarmRoutingDecision {
        PrewarmRoutingDecision(
            cause: .prewarmReady,
            bundleURL: bundleURL,
            diagnostics: diagnostics)
    }

    static func official(
        _ cause: Cause,
        diagnostics: [String] = []
    ) -> PrewarmRoutingDecision {
        PrewarmRoutingDecision(
            cause: cause,
            bundleURL: nil,
            diagnostics: diagnostics)
    }

    private static func reason(
        _ base: String,
        detail: String? = nil
    ) -> String {
        let trimmed = (detail ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "启动前预热校验失败：" + (trimmed.isEmpty ? base : trimmed)
    }
}

/// R11.24：预热通道文案。必须基于「所选 IPSW 是否真的命中缓存记录」，
/// 而不是只看功能开关，否则 UI 会承诺启动时根本不会用到的预热加速。
enum PrewarmChannelPresentation {
    struct CacheRecordStatus: Equatable, Sendable {
        let recordFound: Bool
        let buildManifestMatchesSelectedIPSW: Bool
    }

    static func expectedChannelText(
        forceOfficial: Bool,
        engineEnabled: Bool,
        isAppleSilicon: Bool,
        compatibility: PrewarmCompatibilityStatus,
        cache: CacheRecordStatus
    ) -> String {
        if forceOfficial {
            return "预计通道：强制官方 cfgutil（已关闭预热）"
        }
        if !engineEnabled {
            return "预计通道：官方 cfgutil（预热引擎已关闭）"
        }
        if !isAppleSilicon {
            return "预计通道：官方 cfgutil（T2 不支持预热）"
        }
        switch compatibility {
        case .supported:
            break
        case .requiresStructureValidation(let reason):
            return reason
        case .unsupported(let reason), .unknown(let reason):
            return reason
        }
        if cache.recordFound, cache.buildManifestMatchesSelectedIPSW {
            return "预计通道：预热加速（已找到预热缓存，启动时校验）"
        }
        if cache.recordFound {
            return "预计通道：官方 cfgutil（预热缓存与当前固件不一致）"
        }
        return "预计通道：官方 cfgutil（未找到该固件的预热缓存）"
    }
}

/// R11.31.7（P0-A）：预热临时根目录的唯一解析点。
///
/// 实测 macOS 27 / Foundation 下 `TMPDIR` 不会改变
/// `FileManager.default.temporaryDirectory`（仍返回 `/var/folders/.../T`），
/// 因此测试与门禁必须通过显式 `MRA_TEMP_ROOT` 才能真正把预热暂存目录
/// 关进沙箱。缺省时回落到系统临时目录，生产行为不变。
enum PrewarmTempPaths {
    static let environmentKey = "MRA_TEMP_ROOT"

    static func tempRootURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let raw = environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return URL(fileURLWithPath: raw, isDirectory: true)
                .standardizedFileURL
        }
        return FileManager.default.temporaryDirectory
    }
}

// MARK: - R11.31.10（A-02）：原始管道字节 seam 与三路证据核验

/// 原始管道字节所属流。
enum PrewarmRawByteStream: Equatable, Sendable {
    case stdout
    case stderr
}

/// R11.31.10（A-02）：执行器可选的**原始管道字节**回调。
///
/// 冻结的 `PrewarmRestoreRunner` 只暴露逐行 `String`；本协议是唯一的原始
/// 字节入口：实现方必须把从管道读到的 `Data` 原样回调——不裁剪、不补换行、
/// 不按 UTF-8 重新编码。引擎据此写 `stdout.raw` / `stderr.raw`，再自行
/// 按 0x0A 分行送给中文流水与 UI。没有该 seam 的执行器绝不会被“逐行重建”
/// 冒充成原始证据。
protocol PrewarmRawByteEmitting: AnyObject {
    var onRawBytes: (@Sendable (PrewarmRawByteStream, Data) -> Void)? { get set }
}

/// 三路原始证据的来源；只有 `.rawPipe` 才是逐字节原始证据。
enum PrewarmRawEvidenceSource: String, Equatable, Sendable {
    case rawPipe
    /// 没有产生任何行：空流可与落盘结果逐字节核对（兼容冻结 runner 的零输出）。
    case emptyStream
    /// 冻结 runner 只给逐行文本且确实产生过行：拒绝伪装成原始字节。
    case lineTextUnavailable
}

struct PrewarmRawStreamVerification: Equatable, Sendable {
    let url: URL?
    let byteCount: Int64
    let sha256: String
    let verifiedOnDisk: Bool

    static let missing = PrewarmRawStreamVerification(
        url: nil, byteCount: 0, sha256: "", verifiedOnDisk: false)
}

/// R11.31.10（A-02）：`stdout.raw` / `stderr.raw` / `framework.log` 三路
/// 字节完整性与真 `CryptoKit.SHA256` 的核验结果。
struct PrewarmRawEvidenceVerification: Equatable, Sendable {
    let source: PrewarmRawEvidenceSource
    let stdout: PrewarmRawStreamVerification
    let stderr: PrewarmRawStreamVerification
    let framework: PrewarmRawStreamVerification
    let isComplete: Bool
    let issue: String?
}

/// 线程安全的原始字节缓冲；只追加，不解释、不重编码。
private final class PrewarmRawByteCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var stdoutData = Data()
    private var stderrData = Data()

    func append(_ data: Data, stream: PrewarmRawByteStream) {
        guard !data.isEmpty else { return }
        lock.lock()
        switch stream {
        case .stdout: stdoutData.append(data)
        case .stderr: stderrData.append(data)
        }
        lock.unlock()
    }

    func snapshot() -> (stdout: Data, stderr: Data) {
        lock.lock()
        defer { lock.unlock() }
        return (stdoutData, stderrData)
    }
}

/// 把原始字节按 0x0A 分行**仅供展示**：跨块残留保持 `Data`，先重组完整行
/// 再解码，避免跨块多字节 UTF-8 被破坏；原始证据本身不受影响。
final class PrewarmRawLineDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private var stdoutResidue = Data()
    private var stderrResidue = Data()

    func append(_ data: Data, stream: PrewarmRawByteStream) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        var buffer = stream == .stdout ? stdoutResidue : stderrResidue
        buffer.append(data)
        var lines: [String] = []
        // R11.32A2（Fix 1.3）：兼容 \n、\r\n 与 CR-only。单独末尾的 \r 先保留，
        // 等下一块确认是否属于 \r\n，避免把一个换行拆成两条空行。
        while let newline = buffer.firstIndex(where: {
            $0 == 0x0A || $0 == 0x0D
        }) {
            let isCarriageReturn = buffer[newline] == 0x0D
            let afterNewline = buffer.index(after: newline)
            if isCarriageReturn, afterNewline == buffer.endIndex { break }
            var consumed = afterNewline
            if isCarriageReturn, buffer[afterNewline] == 0x0A {
                consumed = buffer.index(after: afterNewline)
            }
            let lineData = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex..<consumed)
            let text = Self.displayText(lineData)
            if !text.isEmpty { lines.append(text) }
        }
        if stream == .stdout {
            stdoutResidue = buffer
        } else {
            stderrResidue = buffer
        }
        return lines
    }

    /// 末尾无换行的半行也送入展示；原始字节仍以 capture 为准。
    func flush() -> (stdout: String?, stderr: String?) {
        lock.lock()
        defer { lock.unlock() }
        let stdoutLine = Self.displayText(stdoutResidue)
        let stderrLine = Self.displayText(stderrResidue)
        stdoutResidue = Data()
        stderrResidue = Data()
        return (stdoutLine.isEmpty ? nil : stdoutLine,
                stderrLine.isEmpty ? nil : stderrLine)
    }

    private static func displayText(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 冻结 runner 的逐行文本计数：只有一行都没有时才允许按空流核对落盘。
private final class PrewarmLegacyLineCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var stdoutCount = 0
    private var stderrCount = 0

    func recordStdout() { lock.lock(); stdoutCount += 1; lock.unlock() }
    func recordStderr() { lock.lock(); stderrCount += 1; lock.unlock() }

    var isSilent: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stdoutCount == 0 && stderrCount == 0
    }
}

/// R11.31.10（A-01）：活跃预热引擎 run 代次的唯一登记处。
///
/// 每次 `run` 分配单调递增代次；同任务新 run 会立即吊销旧代次。预热前置失败
/// 回退官方 cfgutil 时，旧代次被吊销，任何仍排在主队列/定时器上的旧预热回调
/// 都不得再进入 `onUpdate` 消费处。
@MainActor
enum PrewarmEngineRunRegistry {
    private static var activeGenerations: [UUID: UInt64] = [:]
    private static var counter: UInt64 = 0

    static func begin(taskID: UUID) -> UInt64 {
        counter &+= 1
        activeGenerations[taskID] = counter
        return counter
    }

    static func isActive(taskID: UUID, generation: UInt64) -> Bool {
        activeGenerations[taskID] == generation
    }

    static func end(taskID: UUID, generation: UInt64) {
        guard activeGenerations[taskID] == generation else { return }
        activeGenerations.removeValue(forKey: taskID)
    }

    static func resetForTesting() {
        activeGenerations.removeAll()
        counter = 0
    }
}

@MainActor
enum PrewarmEngineRouting {
    /// R11.31.7：启动自愈巡检的唯一挂接点（ContentView 启动时单次异步触发）。
    /// Stub（R11.31.7 实现前）：保持既有 best-effort 临时目录清理。
    static func cleanupOrphanPrewarmDirectories(
        activeTaskIDs: Set<UUID> = [],
        tempRootOverride: URL? = nil
    ) {
        // R11.31.7（A3-4）：临时根内的孤儿清理用独立 `.prewarm-temp.lock` 保护；
        // 另一进程持锁时立即跳过，绝不无锁删除。
        let tmp = tempRootOverride ?? PrewarmTempPaths.tempRootURL()
        guard let lock = try? PrewarmFileLock.acquire(
            at: PrewarmLockFiles.tempLockURL(tempRoot: tmp),
            mode: .exclusive) else { return }
        defer { lock.release() }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: tmp, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]) else { return }
        for url in entries where url.lastPathComponent.hasPrefix("MRA-Prewarm-") {
            let suffix = url.lastPathComponent.dropFirst("MRA-Prewarm-".count)
            if let id = UUID(uuidString: String(suffix)),
               activeTaskIDs.contains(id) { continue }
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey]),
                  values.isDirectory == true else { continue }
            try? fm.removeItem(at: url)
        }
    }
    static func featureGate(
        defaults: UserDefaults = .standard
    ) -> PrewarmFeatureGate {
        if UIFixture.isActive { return .fixtureDisabled }
        if defaults.bool(forKey: "ui.forceOfficialCfgutilOnly") {
            return .forcedOfficial
        }
        if defaults.object(forKey: PrewarmEnginePreferences.enabledKey) == nil {
            return PrewarmEnginePreferences.defaultEnabled
                ? .enabled : .disabledByUser
        }
        return defaults.bool(forKey: PrewarmEnginePreferences.enabledKey)
            ? .enabled : .disabledByUser
    }

    static var isEnabled: Bool {
        featureGate() == .enabled
    }

    /// Resolves a verified bundle for an Apple Silicon erase Restore.
    /// Any miss/failure returns nil, which means "official cfgutil fallback".
    static func resolveBundleURL(
        ipswURL: URL,
        cpid: UInt32,
        operation: RestoreOperation,
        isDeep: Bool,
        expectedBuildManifestSHA256: String,
        productVersion: String? = nil,
        manager: PrewarmBundleManager = .shared
    ) async -> URL? {
        await resolveRouting(
            ipswURL: ipswURL,
            cpid: cpid,
            operation: operation,
            isDeep: isDeep,
            expectedBuildManifestSHA256: expectedBuildManifestSHA256,
            productVersion: productVersion,
            manager: manager).bundleURL
    }

    /// R11.24：唯一的预热路由决策。任何校验失败都 fail-closed 返回官方通道，
    /// 并把「为什么」放进 `preStartFallbackReason`；正常通道该字段为 nil。
    ///
    /// R11.31.8（D6/P3）：外置预热根不再是前置否决条件。预热数据始终来自内部
    /// 缓存；外置根当前只承担资格/标记语义（不存放预热数据），因此只做轻量
    /// statfs/lstat/marker 诊断。内部缓存已 `.verified` 时**绝不**读取 IPSW 的
    /// BuildManifest（旧实现会在主线程同步 spawn `/usr/bin/unzip -p`，最长 25s）。
    /// 外置异常只写入独立 `diagnostics`，绝不替代 `preStartFallbackReason`。
    ///
    /// `externalEnvironment` 是外置根只读诊断的注入点（默认生产实现）。
    /// 测试用它模拟只读 / ExFAT 卷，绝不挂载真实卷，也不改变生产默认行为。
    static func resolveRouting(
        ipswURL: URL,
        cpid: UInt32,
        operation: RestoreOperation,
        isDeep: Bool,
        expectedBuildManifestSHA256: String,
        productVersion: String? = nil,
        manager: PrewarmBundleManager = .shared,
        externalEnvironment: ExternalPrewarmEnvironment = .production()
    ) async -> PrewarmRoutingDecision {
        switch featureGate() {
        case .enabled:
            break
        case .disabledByUser:
            return .official(.featureDisabled)
        case .forcedOfficial:
            return .official(.forcedOfficial)
        case .fixtureDisabled:
            return .official(.fixtureDisabled)
        }
        let effectiveProductVersion = productVersion
            ?? PrewarmCompatibility.productVersion(
                fromIPSWFileName: ipswURL.lastPathComponent)
        // R11.31.7：路由资格按 `directoryRestoreStatus` 判定。12/13/14 只允许
        // 在记录通过客观结构校验后走目录恢复；15/26/27 直接支持。
        switch PrewarmCompatibility.directoryRestoreStatus(
            productVersion: effectiveProductVersion) {
        case .supported, .requiresStructureValidation:
            break
        case .unsupported(let reason), .unknown(let reason):
            return .official(.versionNotApplicable(reason))
        }
        guard PrewarmRestoreEligibility.allows(
            cpid: cpid,
            operation: operation,
            isDeep: isDeep) else {
            return .official(.eligibilityNotApplicable)
        }
        // R11.31.11（P1）：启动前路由只做**轻量状态读取**（内存索引 + 验证状态）。
        //
        // `refresh()` 会同步浅扫外置受管根并重新校验每个外置包；如果每次点击
        // 刷机都无条件执行，就会在 @MainActor 上制造可感知的顿挫。这里由
        // 「索引 / 外置根 stat 签名」门禁决定是否刷新：内存快照是默认来源，
        // 只有磁盘状态真的变化（新增/删除/重新预热/插拔外置盘）才允许刷新一次；
        // 启动巡检会在后台预先刷新并记录签名基线。
        let externalConfiguration = ExternalPrewarmPreferences.load()
        if PrewarmRoutingRefreshGate.shouldRefresh(
            rootURL: manager.storageRootURL,
            externalConfiguration: externalConfiguration) {
            await manager.refreshAsync()
        }
        // 保持 R11.24 既有 autoPrewarmOnRestore 行为不变（当前 UI 下不可达；
        // D7 不属本轮修复范围）。该分支仍要求没有已绑定记录。
        if !manager.hasBoundRecord(forIPSWAt: ipswURL),
           !ActiveOperationCoordinator.shared.isBusy,
           UserDefaults.standard.bool(forKey: "ui.autoPrewarmOnRestore") {
            // M-series erase Restore only; eligibility was checked above.
            _ = await manager.prewarm(ipswURL: ipswURL)
            await manager.refreshAsync()
        }
        let verification = manager.verificationState(forIPSWAt: ipswURL)
        // R11.31.11（P1）：外置卷探测/准备（statfs/lstat/marker）同样离开
        // 主线程；外置异常仍只作为独立 diagnostics，绝不否决内部已验证缓存。
        let externalDiagnostics: [String]
        if externalConfiguration.enabled {
            let environmentSnapshot = externalEnvironment
            externalDiagnostics = await Task.detached(
                priority: .userInitiated
            ) {
                Self.externalRootDiagnostics(
                    configuration: externalConfiguration,
                    environment: environmentSnapshot)
            }.value
        } else {
            externalDiagnostics = []
        }
        switch verification {
        case .notCached:
            // 未预热是正常官方通道；外置配置不改变该语义，也不是缓存失败。
            return .official(.cacheMissing, diagnostics: externalDiagnostics)
        case .pendingVerification:
            // 历史记录：触发后台补验证，但本 attempt 绝不使用未验证缓存；
            // 后台结果只影响下一次路由，不阻塞、不改动已冻结的 Attempt。
            let reason = Self.pendingVerificationReason(
                manager.boundRecord(forIPSWAt: ipswURL))
            _ = Task {
                await manager.verifyLegacyRecordIfNeeded(forIPSWAt: ipswURL)
            }
            return .official(
                .recordNotVerified(reason), diagnostics: externalDiagnostics)
        case .rejected:
            // 已验证失败：保留客观拒绝原因，绝不自动升级为可用。
            let reason = Self.rejectedRecordReason(
                manager.boundRecord(forIPSWAt: ipswURL))
            return .official(
                .recordNotVerified(reason), diagnostics: externalDiagnostics)
        case .verified:
            guard let record = manager.verifiedRecord(forIPSWAt: ipswURL) else {
                // 状态与内存索引同源，理论不可达；并发刷新时一律 fail-closed。
                return .official(
                    .recordNotVerified(
                        "缓存记录在读取时被刷新，本次不采信未验证缓存。"),
                    diagnostics: externalDiagnostics)
            }
            return await Self.verifiedRoutingDecision(
                record: record,
                expectedBuildManifestSHA256: expectedBuildManifestSHA256,
                manager: manager,
                diagnostics: externalDiagnostics)
        }
    }

    /// `.verified` 之后的既有内部检查：全部通过才允许预热；任一失败时 cause
    /// 指向内部缓存。R11.31.8：外置诊断在成功与失败两个分支都原样保留。
    ///
    /// R11.31.11（P1）：`verifyQuick` 必须在 `Task.detached` 中执行——它会真实
    /// 读取预热目录、对 BuildManifest 做全量 SHA-256 并对核心镜像采样；在
    /// @MainActor 上同步执行会在点击刷机的第一瞬间卡住主线程。
    private static func verifiedRoutingDecision(
        record: PrewarmBundleRecord,
        expectedBuildManifestSHA256: String,
        manager: PrewarmBundleManager,
        diagnostics: [String]
    ) async -> PrewarmRoutingDecision {
        guard let bundleURL = manager.bundleURL(
            forBundleKey: record.bundleKey) else {
            return .official(.bundleDirectoryMissing, diagnostics: diagnostics)
        }
        guard record.buildManifestSHA256 == expectedBuildManifestSHA256 else {
            return .official(.buildManifestMismatch, diagnostics: diagnostics)
        }
        // P0: macOS 27's private directory restore fails at 99% with
        // "bootability bundle not found" when this sub-bundle is absent.
        // Never start a long prewarm restore without it; fall back to cfgutil.
        guard Self.hasBootabilityBundle(bundleURL) else {
            manager.reportRoutingFallback(
                "预热包缺少 BootabilityBundle，已自动回退官方 cfgutil 完整 IPSW。")
            return .official(.bootabilityBundleMissing, diagnostics: diagnostics)
        }
        // P2-1: before every launch use the millisecond-scale strong check;
        // Settings still offers the explicit full verify.
        let quick = await Task.detached(priority: .userInitiated) {
            PrewarmIntegrityChecker.verifyQuick(
                bundleURL: bundleURL, record: record)
        }.value
        guard quick.isValid else {
            manager.reportRoutingFallback(quick.summary)
            return .official(
                .quickVerifyFailed(quick.summary),
                diagnostics: diagnostics)
        }
        return .prewarm(bundleURL, diagnostics: diagnostics)
    }

    // MARK: - R11.31.11（P1）路由快照刷新门禁

    /// `refresh()` 的轻量签名门禁。
    ///
    /// 只对「索引文件」与「外置受管根目录」做 stat 签名比较：签名未变时路由
    /// 直接使用管理器内存快照（零扫盘），签名变化时才刷新一次。启动巡检在
    /// 后台完成首次刷新并记录基线，因此点击刷机不再同步重扫外置盘。
    @MainActor
    private enum PrewarmRoutingRefreshGate {
        private static var lastSignatures: [String: String] = [:]

        static func shouldRefresh(
            rootURL: URL,
            externalConfiguration: ExternalPrewarmConfiguration
        ) -> Bool {
            let signature = makeSignature(
                rootURL: rootURL,
                externalConfiguration: externalConfiguration)
            let key = rootURL.standardizedFileURL.path
            guard let previous = lastSignatures[key] else {
                lastSignatures[key] = signature
                return true
            }
            guard previous != signature else { return false }
            lastSignatures[key] = signature
            return true
        }

        static func markCurrent(
            rootURL: URL,
            externalConfiguration: ExternalPrewarmConfiguration
        ) {
            lastSignatures[rootURL.standardizedFileURL.path] = makeSignature(
                rootURL: rootURL,
                externalConfiguration: externalConfiguration)
        }

        private static func makeSignature(
            rootURL: URL,
            externalConfiguration: ExternalPrewarmConfiguration
        ) -> String {
            let indexSignature = statSignature(
                rootURL.appendingPathComponent("index.json"))
            var externalSignature = "external-disabled"
            if externalConfiguration.enabled,
               let rawPath = externalConfiguration.trimmedRootPath {
                externalSignature = statSignature(
                    URL(fileURLWithPath: rawPath, isDirectory: true))
            }
            return indexSignature + "|" + externalSignature
        }

        private static func statSignature(_ url: URL) -> String {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                return "missing:\(errno)"
            }
            return "\(info.st_size):\(info.st_ino):"
                + "\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
        }
    }

    /// 启动巡检完成一次快照刷新后记录签名基线（由 `PrewarmStartupMaintenance`
    /// 在后台调用），让点击路径直接命中内存快照。
    static func noteRoutingSnapshotRefreshed(manager: PrewarmBundleManager) {
        PrewarmRoutingRefreshGate.markCurrent(
            rootURL: manager.storageRootURL,
            externalConfiguration: ExternalPrewarmPreferences.load())
    }


    /// R11.31.8（D6/P3）：外置根的只读轻量诊断。
    ///
    /// 只调用 `prepare`（statfs / lstat / marker），**绝不**读取 IPSW 的
    /// BuildManifest，也不把外置根当作缓存源：外置根当前只做资格/标记，
    /// 预热数据始终在内部缓存根。返回空数组表示外置根可用或外置未启用。
    ///
    /// R11.31.11（P1）：声明为 `nonisolated`，由 `resolveRouting` 在
    /// `Task.detached` 中调用——外置卷 statfs / 建目录 / 写 marker 不得占用
    /// 主线程（卷无响应时尤其如此）。
    private nonisolated static func externalRootDiagnostics(
        configuration: ExternalPrewarmConfiguration,
        environment: ExternalPrewarmEnvironment
    ) -> [String] {
        guard configuration.enabled else { return [] }
        // R11.31.8：与既有设置页/路由一致，使用轻量 `prepare`（statfs/lstat/
        // marker；必要时补写 marker），但绝不读取 IPSW 的 BuildManifest。
        let decision = ExternalPrewarmStore.prepare(
            configuration: configuration,
            environment: environment)
        guard !decision.isActive, let issue = decision.issue else { return [] }
        return ["外部预热根不可用：\(issue.message)"]
    }

    /// R11.31.7 既有透出格式：已拒绝记录必须让 UI 看到客观校验原因。
    private static func rejectedRecordReason(
        _ record: PrewarmBundleRecord?
    ) -> String {
        let detail = record?.directoryRestoreRejectionReason?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let base =
            "缓存记录未通过目录恢复结构校验（directoryRestoreVerified != true）"
        return detail.isEmpty ? base : "\(base)：\(detail)"
    }

    /// `.pendingVerification`：历史记录尚未完成重新验证，本 attempt 不可用。
    private static func pendingVerificationReason(
        _ record: PrewarmBundleRecord?
    ) -> String {
        let detail = record?.directoryRestoreRejectionReason?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let base =
            "缓存记录尚未完成验证（directoryRestoreVerified 为 nil），本次使用官方 cfgutil"
        return detail.isEmpty ? base : "\(base)：\(detail)"
    }

    /// Required by MobileDevice's prewarm directory mode.
    static func hasBootabilityBundle(_ bundleURL: URL) -> Bool {
        let root = bundleURL.appendingPathComponent(
            "BootabilityBundle", isDirectory: true)
        let brain = root.appendingPathComponent(
            "Restore/Bootability/BootabilityBrain.framework",
            isDirectory: true)
        let restorePlist = root.appendingPathComponent(
            "Restore/Restore.plist")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: brain.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        var info = stat()
        guard lstat(restorePlist.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 2 else { return false }
        return true
    }

    static func classification(for outcome: PrewarmRestoreOutcome) -> RestoreOutcome {
        PrewarmOutcomeClassification.restoreOutcome(
            status: outcome.status,
            interrupted: outcome.interrupted,
            exitCode: outcome.exitCode,
            finalReason: outcome.finalReason,
            finalInterrupted: outcome.finalInterrupted,
            finalTerminal: outcome.finalTerminal)
    }

    // MARK: - R11.32A2（Fix 1.1）守卫收口的终端交叉校验

    struct RSDGuardResolution: Equatable {
        let authoritative: Bool
        let note: String?
    }

    /// R11.32A3（P1-3）：把守卫收口映射为结构化确认来源。
    ///
    /// 明确终态（成功或失败）→ `.helperConfirmed`；守卫推定完成 →
    /// `.rsdGuardInferred`；无终态且守卫未收口 → `.unrecordedLegacy`。
    static func confirmationSource(
        resolved: Bool,
        authoritative: Bool,
        terminalStatus: String?
    ) -> RestoreConfirmationSource {
        if rsdSuccessfulTerminal(terminalStatus)
            || rsdExplicitFailureTerminal(terminalStatus) {
            return .helperConfirmed
        }
        if resolved, authoritative { return .rsdGuardInferred }
        return .unrecordedLegacy
    }

    /// 唯一守卫收口判定：取消/强杀/明确失败终态一律不得假成功。
    static func rsdGuardResolution(
        resolved: Bool,
        cancelRequested: Bool,
        forcedKillRequested: Bool,
        terminalStatus: String?
    ) -> RSDGuardResolution {
        guard resolved else {
            return RSDGuardResolution(authoritative: false, note: nil)
        }
        let cancelled = cancelRequested || forcedKillRequested
        let failure = rsdExplicitFailureTerminal(terminalStatus)
        let authoritative = !cancelled && !failure
        let note = rsdCompletionNote(
            base: L10n.t("RestoreOS 写入成功，已跳过 RSD 10 分钟等待"),
            authoritative: authoritative,
            terminalConfirmed: rsdSuccessfulTerminal(terminalStatus),
            cancelled: cancelled)
        return RSDGuardResolution(
            authoritative: authoritative,
            note: note)
    }

    /// 守卫权威收口时同步清零失败痕迹，供 runner 与单测共用。
    static func applyRSDGuardResolution(
        _ snapshot: inout RestoreOutputSnapshot,
        note: String
    ) {
        snapshot.stepText = note
        snapshot.overallFraction = 1.0
        snapshot.sawSuccessSummary = true
        snapshot.terminalSummarySeen = true
        snapshot.sawFailure = false
        snapshot.failureText = ""
    }

    static func rsdSuccessfulTerminal(_ status: String?) -> Bool {
        guard let status else { return false }
        return status.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare("Successful") == .orderedSame
    }

    static func rsdExplicitFailureTerminal(_ status: String?) -> Bool {
        guard let status else { return false }
        return !rsdSuccessfulTerminal(status)
    }

    /// 守卫触发的唯一展示文案：绝不把「未确认终态」冒充权威成功。
    static func rsdCompletionNote(
        base: String,
        authoritative: Bool,
        terminalConfirmed: Bool,
        cancelled: Bool
    ) -> String {
        guard authoritative else {
            return cancelled
                ? L10n.t("已触发 RSD 死等守卫，但任务已取消，未按成功收口。")
                : L10n.t("已触发 RSD 死等守卫，但 helper 报告失败终态，未按成功收口。")
        }
        return terminalConfirmed
            ? base
            : base + L10n.t("（终态未由 helper 回调确认）")
    }

    static func makeEngine(
        bundleURL: URL,
        outputDirectory: URL?,
        targetCPID: UInt32,
        targetBDID: UInt32,
        expectedBuildManifestSHA256: String,
        originalIPSWPath: URL? = nil,
        targetIdentityKey: String = "",
        fallbackEngine: (any RestoreEngineRunning)? = nil,
        onFallbackToOfficial: ((String) -> Void)? = nil
    ) -> PrewarmRestoreEngine? {
        let helper = Bundle.main.bundleURL
            .appendingPathComponent(
                "Contents/Frameworks/mra-deep-restore-helper")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            return nil
        }
        return PrewarmRestoreEngine(
            helperURL: helper,
            bundleURL: bundleURL,
            outputDirectory: outputDirectory,
            targetCPID: targetCPID,
            targetBDID: targetBDID,
            expectedBuildManifestSHA256: expectedBuildManifestSHA256,
            originalIPSWPath: originalIPSWPath,
            targetIdentityKey: targetIdentityKey,
            fallbackEngine: fallbackEngine,
            onFallbackToOfficial: onFallbackToOfficial)
    }
}

/// R11.31.7（A4-2）：ContentView 启动时的**单次**异步自愈巡检挂接。
/// 只在这里触发一次；重复 onAppear 不会重复巡检。
@MainActor
enum PrewarmStartupMaintenance {
    private static var kickedOff = false
    private(set) static var lastReport: PrewarmStartupAuditReport?

    /// 返回本次唯一一次巡检任务；重复调用返回 nil（不重复巡检）。
    @discardableResult
    static func kickoff(
        manager: PrewarmBundleManager = .shared
    ) -> Task<Void, Never>? {
        guard !kickedOff else { return nil }
        kickedOff = true
        // 单次异步：不阻塞首帧；巡检内部三步严格串行。
        let task = Task { @MainActor in
            let report = await manager.auditAndHealOnStartup()
            lastReport = report
            // R11.31.11（P1）：把预热快照刷新挪到启动后台巡检，并记录 stat
            // 签名基线；点击刷机时的路由因此只读内存快照，不再同步扫盘。
            await manager.refreshAsync()
            PrewarmEngineRouting.noteRoutingSnapshotRefreshed(manager: manager)
            // 保留既有 best-effort 临时目录清理（独立 .prewarm-temp.lock）。
            PrewarmEngineRouting.cleanupOrphanPrewarmDirectories()
        }
        return task
    }

    /// 测试重置入口。
    static func resetForTesting() {
        kickedOff = false
        lastReport = nil
    }
}

/// P2-4: the single decision point for a cfgutil retry after prewarm failure.
/// Only a pre-device failure may retry; a started/terminal/unknown restore never
/// may, so no second erase can be launched by this path.
enum PrewarmFallbackPolicy {
    static func shouldRetryOfficial(
        preDeviceFallbackAllowed: Bool,
        isCurrent: Bool,
        launchPermitted: Bool
    ) -> Bool {
        preDeviceFallbackAllowed && isCurrent && launchPermitted
    }
}

/// Existing `RestoreEngineRunning` adapter around the prewarm runner.
/// It never changes the success rule: only a terminal `Successful` callback
/// becomes `.success`; an async-start boolean and exit code are not success.
@MainActor
final class PrewarmRestoreEngine: RestoreEngineRunning {
    private let helperURL: URL
    private let bundleURL: URL
    private let outputDirectory: URL?
    private let targetCPID: UInt32
    private let targetBDID: UInt32
    private let expectedBuildManifestSHA256: String
    private let originalIPSWPath: URL?
    private let targetIdentityKey: String
    private let runner: any PrewarmRestoreExecuting
    private let fallbackEngine: (any RestoreEngineRunning)?
    private let onFallbackToOfficial: ((String) -> Void)?
    private(set) var isRunning = false
    private(set) var cancellationGraceExpired = false
    private(set) var lastPreDeviceFallbackAllowed = false
    private var cancelRequested = false
    private var forcedKillRequested = false
    private var sentSignals: [RestoreSentSignal] = []
    /// R11.31.10（A-01）：最近一次 run 的代次与三路证据核验结果，仅供观测/测试。
    private(set) var lastRunGeneration: UInt64?
    private(set) var lastRawEvidenceVerification: PrewarmRawEvidenceVerification?
    /// R11.32A3（P1-3）：最近一次 run 的终态确认来源。
    ///
    /// helper 明确终态 → `.helperConfirmed`；RSD 守卫推定 RestoreOS 成功但
    /// 未收到 helper 终态 → `.rsdGuardInferred`；其余无终态 → `.unrecordedLegacy`。
    /// 上层 `RestoreWorkspaceModel` 据此把守卫推定完成隔离在已确认成功之外。
    private(set) var lastConfirmationSource: RestoreConfirmationSource = .unrecordedLegacy
    private var activeRunTaskID: UUID?
    private var activeRunGeneration: UInt64?

    init(
        helperURL: URL,
        bundleURL: URL,
        outputDirectory: URL?,
        targetCPID: UInt32,
        targetBDID: UInt32,
        expectedBuildManifestSHA256: String,
        originalIPSWPath: URL? = nil,
        targetIdentityKey: String = "",
        runner: any PrewarmRestoreExecuting = PrewarmRestoreRunner(),
        fallbackEngine: (any RestoreEngineRunning)? = nil,
        onFallbackToOfficial: ((String) -> Void)? = nil
    ) {
        self.fallbackEngine = fallbackEngine
        self.onFallbackToOfficial = onFallbackToOfficial
        self.runner = runner
        self.helperURL = helperURL
        self.bundleURL = bundleURL
        self.outputDirectory = outputDirectory
        self.targetCPID = targetCPID
        self.targetBDID = targetBDID
        self.expectedBuildManifestSHA256 = expectedBuildManifestSHA256
        self.originalIPSWPath = originalIPSWPath
        self.targetIdentityKey = targetIdentityKey
    }

    func run(
        request: CfgutilRestoreRequest,
        launchPermitted: @escaping @MainActor () -> Bool,
        onUpdate: (@MainActor (RestoreOutputSnapshot) -> Void)?
    ) async -> CfgutilRestoreRunResult {
        let started = RestoreLifecycleClock.now()
        // R11.32A3：每次 run 都从「来源未记录」重新开始，绝不沿用上一次的确认来源。
        lastConfirmationSource = .unrecordedLegacy
        guard launchPermitted() else {
            return Self.canceledResult(started: started)
        }
        // R11.31.7（A3-2）：helper 读占用 = 进程内 reader + 跨进程共享锁。
        // 任一失败立即中止并回退官方路径，绝不无锁读缓存。
        guard let readGuard = PrewarmCacheReadGuard.begin(
            rootURL: bundleURL.deletingLastPathComponent()) else {
            lastPreDeviceFallbackAllowed = launchPermitted()
            return Self.failureResult(
                started: started,
                message: "预热缓存正被另一任务清理，已回退官方路径。")
        }
        defer { readGuard.end() }
        guard request.operation == .restore || request.operation == .revive,
              PrewarmRestoreEligibility.allows(
                cpid: targetCPID,
                operation: request.operation,
                isDeep: false) else {
            return Self.failureResult(
                started: started,
                message: "预热引擎资格不符，已回退官方路径。")
        }
        guard let salt = DeepRestoreIdentity.isUsableSalt(
                DeepRestoreIdentity.makeSessionSalt())
                ? DeepRestoreIdentity.makeSessionSalt() : nil,
              let fingerprint = DeepRestoreIdentity.fingerprint(
                salt: salt,
                ecidCanonicalHex: request.canonicalECID) else {
            return Self.failureResult(
                started: started,
                message: "无法生成预热会话盐/指纹，已拒绝预热。")
        }
        let directory = outputDirectory ?? PrewarmTempPaths.tempRootURL()
            .appendingPathComponent(
                "MRA-Prewarm-\(request.taskID.uuidString)",
                isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            return Self.failureResult(
                started: started,
                message: "无法创建预热日志目录：\(error.localizedDescription)")
        }
        defer {
            if request.outputDirectory == nil,
               outputDirectory == nil || directory != outputDirectory {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        let logURL = directory.appendingPathComponent("prewarm-helper.log")
        let prewarmRequest = PrewarmRestoreRequest(
            helperURL: helperURL,
            bundleURL: bundleURL,
            originalIPSWPath: originalIPSWPath,
            stableDeviceKey: targetIdentityKey,
            logURL: logURL,
            outputDirectoryURL: directory,
            sessionSaltHex: DeepRestoreIdentity.hexString(salt),
            expectedFingerprint: fingerprint,
            cpid: targetCPID,
            bdid: targetBDID,
            expectedBuildManifestSHA256: expectedBuildManifestSHA256,
            terminalTimeout: 3600,
            drainTimeout: 5,
            confirmErase: true,
            operation: request.operation)
        let effectiveRequest = prewarmRequest
        let lineBuffer = PrewarmOutputLineBuffer()
        let rawCapture = PrewarmRawByteCapture()
        let rawLineDecoder = PrewarmRawLineDecoder()
        let legacyLineCounter = PrewarmLegacyLineCounter()
        let usesRawByteSeam = runner is PrewarmRawByteEmitting
        let firstLineAt = RestoreLifecycleClock.now()
        let progressTracker = PrewarmUIProgressTracker(
            revive: request.operation == .revive)
        // R11.32A（A1-7）：RestoreOS 成功后 RSD 10 分钟死等守卫。
        // 只在「明确成功 + 过渡态 + 过渡期断开/RSD 异常 + 无失败终态」同时成立时
        // 才开 15–20s 宽限窗口；宽限期内 helper 正常返回则让位给原终态。
        let rsdGuard = RSDDeadWaitGuard(
            configuration: .fromEnvironment(),
            nowNanoseconds: { MonotonicClock.nowNanoseconds() })
        let rsdSupervisor = RSDDeadWaitSupervisor(
            guardUnit: rsdGuard,
            terminateChild: { [runner] in
                // 只对本软件自己启动的子进程发 TERM；runner 随后补 SIGKILL。
                runner.terminateChild()
            })
        // R11.31.9A：仅合并 UI 展示通知；raw 日志/timeline 仍逐行处理。
        // 普通快照最多 100ms 投递一次；terminal/final/refused 立即投递并关闭普通更新。
        // R11.31.10（A-01）：每次 run 绑定单调 generation，并在 onUpdate 消费处
        // 校验活跃代次；回退官方后旧预热回调不得覆盖新通道展示。
        let generation = PrewarmEngineRunRegistry.begin(taskID: request.taskID)
        lastRunGeneration = generation
        activeRunTaskID = request.taskID
        activeRunGeneration = generation
        defer {
            if activeRunGeneration == generation {
                activeRunTaskID = nil
                activeRunGeneration = nil
            }
        }
        let uiCoalescer = onUpdate.map { update in
            PrewarmUIUpdateCoalescer(
                taskID: request.taskID,
                generation: generation,
                interval: PrewarmUIUpdateCoalescer.defaultInterval,
                delivery: { snapshot in
                    Self.deliverIfCurrent(
                        snapshot,
                        taskID: request.taskID,
                        generation: generation,
                        to: update)
                })
        }
        defer { uiCoalescer?.finish() }
        let publish = { (line: String, source: RestoreLiveLogSource) in
            // R11.31.10（A-02）：这里只做中文流水/UI 展示；stdout.raw/stderr.raw
            // 完全由原始管道 Data 直接落盘，绝不用 String + "\n" 重建。
            rsdSupervisor.observe(line)
            RestoreLiveChineseTimeline.shared.ingest(
                attemptID: request.taskID, source: source, line: line)
            let appended = lineBuffer.appendAndSnapshot(line)
            var snapshot = RestoreOutputSnapshot()
            snapshot.outputTail = appended.tail
            snapshot.outputSequence = appended.sequence
            if let update = progressTracker.ingest(line) {
                snapshot.stepText = update.stepText
                snapshot.overallFraction = update.overallFraction
                snapshot.restoreActivityObserved = true
            } else if line.localizedCaseInsensitiveContains("restore_started") {
                snapshot.restoreActivityObserved = true
            }
            let mode: PrewarmUIUpdateCoalescer.Mode
            switch PrewarmUIUpdateCoalescer.priority(forLine: line) {
            case .none:
                mode = .normal
            case .immediate:
                mode = .immediate
            case .terminal:
                mode = .terminal
            }
            uiCoalescer?.submit(snapshot, generation: generation, mode: mode)
        }
        if let rawRunner = runner as? PrewarmRawByteEmitting {
            // 原始字节 seam 是唯一真相来源：不再消费逐行回调做证据重建。
            runner.onLine = nil
            runner.onStderrLine = nil
            rawRunner.onRawBytes = { stream, data in
                rawCapture.append(data, stream: stream)
                for line in rawLineDecoder.append(data, stream: stream) {
                    switch stream {
                    case .stdout:
                        publish(line, .prewarmStdout)
                    case .stderr:
                        rsdSupervisor.observe(line)
                        RestoreLiveChineseTimeline.shared.ingest(
                            attemptID: request.taskID,
                            source: .prewarmStderr,
                            line: line)
                    }
                }
            }
        } else {
            // 冻结 runner 只有逐行文本：只用于中文流水/UI，不再伪造原始字节。
            runner.onLine = { line in
                legacyLineCounter.recordStdout()
                publish(line, .prewarmStdout)
            }
            runner.onStderrLine = { line in
                legacyLineCounter.recordStderr()
                rsdSupervisor.observe(line)
                RestoreLiveChineseTimeline.shared.ingest(
                    attemptID: request.taskID, source: .prewarmStderr, line: line)
            }
        }
        let launchBox = PrewarmLaunchTimestampBox()
        runner.onProcessLaunched = {
            let launchedAt = RestoreLifecycleClock.now()
            launchBox.set(launchedAt)
            var launched = RestoreOutputSnapshot()
            launched.processLaunched = launchedAt
            launched.stepText = "预热引擎已启动"
            uiCoalescer?.submit(launched, generation: generation, mode: .immediate)
        }
        isRunning = true
        // P2-3: helper's own framework log is the source for ASR / operation
        // 78 / checkpoint lines. Tail it without ever writing the bundle.
        var tailResidue = ""
        let tailLock = NSLock()
        var tailOffset: UInt64 = 0
        let progressTail = Task.detached(priority: .utility) {
            var offset: UInt64 = 0
            while !Task.isCancelled {
                if let handle = try? FileHandle(forReadingFrom: logURL) {
                    defer { try? handle.close() }
                    if let size = try? handle.seekToEnd(), size > offset {
                        try? handle.seek(toOffset: offset)
                        if let data = try? handle.readToEnd(), !data.isEmpty {
                            offset += UInt64(data.count)
                            tailLock.lock(); tailOffset = offset; tailLock.unlock()
                            let chunk = tailResidue
                                + String(decoding: data, as: UTF8.self)
                            let pieces = chunk.split(
                                separator: "\n", omittingEmptySubsequences: false)
                            tailResidue = pieces.last.map(String.init) ?? ""
                            for line in pieces.dropLast() where !line.isEmpty {
                                publish(String(line), .prewarmFramework)
                            }
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
        let outcome = await runner.run(request: effectiveRequest)
        // R11.32A（A1-7）：子进程已返回；宽限期内正常完成 → 守卫让位原终态。
        rsdSupervisor.childDidFinish()
        progressTail.cancel()
        _ = await progressTail.value
        if usesRawByteSeam {
            // 末尾无换行的半行也展示；原始证据字节不受影响。
            let residue = rawLineDecoder.flush()
            if let stdoutLine = residue.stdout {
                publish(stdoutLine, .prewarmStdout)
            }
            if let stderrLine = residue.stderr {
                RestoreLiveChineseTimeline.shared.ingest(
                    attemptID: request.taskID,
                    source: .prewarmStderr,
                    line: stderrLine)
            }
        }
        // Final EOF read after the child exits captures the last <=120 ms writes.
        let finalOffsetSnapshot: UInt64 = {
            tailLock.lock(); defer { tailLock.unlock() }
            return tailOffset
        }()
        let logChunk = tailResidue
        let finalLines: [String] = await Task.detached(priority: .userInitiated) { () -> [String] in
            guard let handle = try? FileHandle(forReadingFrom: logURL) else {
                return []
            }
            defer { try? handle.close() }
            guard (try? handle.seek(toOffset: finalOffsetSnapshot)) != nil,
                  let data = try? handle.readToEnd(), !data.isEmpty else {
                return []
            }
            let chunk = logChunk + String(decoding: data, as: UTF8.self)
            return chunk.split(separator: "\n").filter { !$0.isEmpty }.map(String.init)
        }.value
        for line in finalLines {
            publish(line, .prewarmFramework)
        }
        isRunning = false
        // R11.31.7（A2-3）：只有「明确未收到 restore_started 且为调用前明确拒绝」
        // 才允许按原操作回退 cfgutil 一次。取消后 / launchPermitted 已失效时，
        // 即使 outcome 声称可回退也一律清空，绝不二次启动。
        lastPreDeviceFallbackAllowed =
            outcome.preDeviceFallbackAllowed
            && !cancelRequested
            && launchPermitted()
        if lastPreDeviceFallbackAllowed {
            // 预热前置失败：本次预热代次立即失效，即使回退由上层模型发起，
            // 已排队的旧预热回调也不得在官方通道启动后覆盖展示。
            PrewarmEngineRunRegistry.end(
                taskID: request.taskID, generation: generation)
        }
        if outcome.bundleUnchanged == false {
            PrewarmBundleManager.shared.invalidate(
                bundleKey: bundleURL.lastPathComponent,
                reason: "预热目录在 Restore 期间被改写")
        }
        var snapshot = Self.snapshot(
            outcome: outcome,
            message: outcome.diagnostics.joined(separator: " · "))
        // Never let the final helper JSON line erase the failure tail.
        snapshot.outputTail = lineBuffer.snapshot()
        snapshot.outputSequence = lineBuffer.lastSequence
        // R11.32A（A1-7）/ R11.32A2（Fix 1.1）：宽限期满仍死等 → 只有
        // 「未取消 + 无失败终态 + 守卫严格满足全部组合条件」才按守卫收口。
        // 取消/强杀/明确失败终态一律不得假成功。
        let rsdResolution = PrewarmEngineRouting.rsdGuardResolution(
            resolved: rsdSupervisor.isResolved,
            cancelRequested: cancelRequested,
            forcedKillRequested: forcedKillRequested,
            terminalStatus: outcome.terminalStatus)
        let rsdGuardAuthoritative = rsdResolution.authoritative
        // R11.32A3（P1-3）：「工作流已结束」与「helper 回调确认终态」分离。
        lastConfirmationSource = PrewarmEngineRouting.confirmationSource(
            resolved: rsdSupervisor.isResolved,
            authoritative: rsdGuardAuthoritative,
            terminalStatus: outcome.terminalStatus)
        if let rsdCompletionNote = rsdResolution.note {
            snapshot.outputTail.append("[MRA] " + rsdCompletionNote)
            RestoreLiveChineseTimeline.shared.ingest(
                attemptID: request.taskID,
                source: .prewarmFramework,
                line: rsdCompletionNote)
        }
        if rsdGuardAuthoritative, let note = rsdResolution.note {
            // 守卫收口时同步清零失败痕迹，禁止随后按日志尾回写 failureText。
            PrewarmEngineRouting.applyRSDGuardResolution(
                &snapshot, note: note)
        }
        if !outcome.succeeded, !rsdGuardAuthoritative,
           let failureLine = snapshot.outputTail.last(where: {
               $0.localizedCaseInsensitiveContains("bootability bundle not found")
                   || $0.localizedCaseInsensitiveContains("restore failed")
           }) {
            snapshot.failureText = failureLine
        }
        if outcome.preDeviceFallbackAllowed, !cancelRequested,
           launchPermitted(), let fallbackEngine {
            // 旧预热路径不得在 fallback 期间继续投递普通 UI 快照。
            uiCoalescer?.finish()
            let reason = outcome.diagnostics.joined(separator: " · ")
            onFallbackToOfficial?(reason.isEmpty ? "预热前置失败" : reason)
            return await fallbackEngine.run(
                request: request,
                launchPermitted: launchPermitted,
                onUpdate: onUpdate)
        }
        let restoreOutcome: RestoreOutcome = rsdGuardAuthoritative
            ? .success
            : PrewarmEngineRouting.classification(for: outcome)
        var stdoutURL: URL?
        var stderrURL: URL?
        var stdoutSHA = ""
        var stderrSHA = ""
        var rawEvidence = RestoreRawEvidenceResult.notSavedByChoice
        lastRawEvidenceVerification = nil
        if request.outputDirectory != nil {
            let source: PrewarmRawEvidenceSource = usesRawByteSeam
                ? .rawPipe
                : (legacyLineCounter.isSilent
                    ? .emptyStream
                    : .lineTextUnavailable)
            let captured = rawCapture.snapshot()
            let stdoutBytes: Data? = source == .lineTextUnavailable
                ? nil : captured.stdout
            let stderrBytes: Data? = source == .lineTextUnavailable
                ? nil : captured.stderr
            let stage = directory.appendingPathComponent("stdout.raw")
            let stageErr = directory.appendingPathComponent("stderr.raw")
            let framework = directory.appendingPathComponent("framework.log")

            let io = await Task.detached(priority: .userInitiated) {
                var wroteOut = false
                if let stdoutBytes {
                    wroteOut = Self.writeEvidenceFile(stdoutBytes, to: stage)
                }
                var wroteErr = false
                if let stderrBytes {
                    wroteErr = Self.writeEvidenceFile(stderrBytes, to: stageErr)
                }
                let frameworkSource = try? Data(contentsOf: logURL)
                let wroteFramework = frameworkSource.map {
                    Self.writeEvidenceFile($0, to: framework)
                } ?? false
                let stdoutVerification = Self.rawStreamVerification(
                    url: wroteOut ? stage : nil, expected: stdoutBytes)
                let stderrVerification = Self.rawStreamVerification(
                    url: wroteErr ? stageErr : nil, expected: stderrBytes)
                let frameworkVerification = Self.rawStreamVerification(
                    url: wroteFramework ? framework : nil,
                    expected: frameworkSource)
                return (wroteOut, wroteErr, wroteFramework, frameworkSource,
                        stdoutVerification, stderrVerification,
                        frameworkVerification)
            }.value
            let wroteOut = io.0
            let wroteErr = io.1
            let wroteFramework = io.2
            let frameworkSource = io.3
            let stdoutVerification = io.4
            let stderrVerification = io.5
            let frameworkVerification = io.6

            let complete = source != .lineTextUnavailable
                && wroteOut && wroteErr && wroteFramework
                && stdoutVerification.verifiedOnDisk
                && stderrVerification.verifiedOnDisk
                && frameworkVerification.verifiedOnDisk
                && !stdoutVerification.sha256.isEmpty
                && !stderrVerification.sha256.isEmpty
                && !frameworkVerification.sha256.isEmpty

            var issue: String?
            var failures: [RestoreRawWriteFailure] = []
            if !complete {
                if source == .lineTextUnavailable {
                    issue = "预热 runner 未提供原始管道字节回调；已拒绝把逐行文本重建为 stdout/stderr 原始证据。"
                    failures = [RestoreRawWriteFailure(
                        stage: .fileCreate,
                        errno: nil,
                        message: issue ?? "raw evidence unavailable")]
                } else {
                    var reasons: [String] = []
                    if !wroteOut {
                        failures.append(RestoreRawWriteFailure(
                            stage: .stdoutWrite, errno: nil,
                            message: "stdout.raw 写入失败"))
                        reasons.append("stdout.raw 写入失败")
                    }
                    if !wroteErr {
                        failures.append(RestoreRawWriteFailure(
                            stage: .stderrWrite, errno: nil,
                            message: "stderr.raw 写入失败"))
                        reasons.append("stderr.raw 写入失败")
                    }
                    if !wroteFramework {
                        failures.append(RestoreRawWriteFailure(
                            stage: .fileCreate, errno: nil,
                            message: "framework.log 不可读取/写入"))
                        reasons.append("framework.log 不可读取/写入")
                    }
                    if wroteOut, !stdoutVerification.verifiedOnDisk {
                        failures.append(RestoreRawWriteFailure(
                            stage: .fileVerification, errno: nil,
                            message: "stdout.raw 读回校验不一致"))
                        reasons.append("stdout.raw 读回校验不一致")
                    }
                    if wroteErr, !stderrVerification.verifiedOnDisk {
                        failures.append(RestoreRawWriteFailure(
                            stage: .fileVerification, errno: nil,
                            message: "stderr.raw 读回校验不一致"))
                        reasons.append("stderr.raw 读回校验不一致")
                    }
                    if wroteFramework, !frameworkVerification.verifiedOnDisk {
                        failures.append(RestoreRawWriteFailure(
                            stage: .fileVerification, errno: nil,
                            message: "framework.log 读回校验不一致"))
                        reasons.append("framework.log 读回校验不一致")
                    }
                    issue = reasons.isEmpty
                        ? "stdout/stderr/framework 三路原始证据不完整"
                        : reasons.joined(separator: "；")
                }
            }

            if complete {
                stdoutURL = stage
                stderrURL = stageErr
                stdoutSHA = stdoutVerification.sha256
                stderrSHA = stderrVerification.sha256
                rawEvidence = RestoreRawEvidenceResult(
                    status: .complete,
                    stdoutURL: stage,
                    stderrURL: stageErr,
                    stdoutSHA256: stdoutSHA,
                    stderrSHA256: stderrSHA,
                    stdoutBytes: stdoutVerification.byteCount,
                    stderrBytes: stderrVerification.byteCount,
                    writeComplete: true,
                    tailPartialReason: nil,
                    failures: [])
            } else {
                rawEvidence = RestoreRawEvidenceResult(
                    status: .incompleteProtected,
                    stdoutURL: nil,
                    stderrURL: nil,
                    stdoutSHA256: "",
                    stderrSHA256: "",
                    stdoutBytes: 0,
                    stderrBytes: 0,
                    writeComplete: false,
                    tailPartialReason: issue,
                    failures: failures)
            }
            lastRawEvidenceVerification = PrewarmRawEvidenceVerification(
                source: source,
                stdout: stdoutVerification,
                stderr: stderrVerification,
                framework: frameworkVerification,
                isComplete: complete,
                issue: issue)
        } else if directory.lastPathComponent.hasPrefix("MRA-Prewarm-") {
            await Task.detached(priority: .userInitiated) {
                try? FileManager.default.removeItem(at: directory)
            }.value
        }
        return CfgutilRestoreRunResult(
            outcome: restoreOutcome,
            exitCode: outcome.exitCode,
            stdoutURL: stdoutURL,
            stderrURL: stderrURL,
            stdoutSHA256: stdoutSHA,
            stderrSHA256: stderrSHA,
            tailComplete: request.outputDirectory != nil
                && rawEvidence.status == .complete,
            cancellationRequested: cancelRequested,
            forcedKill: forcedKillRequested,
            snapshot: snapshot,
            lifecycle: RestoreLifecycleTimes(
                userConfirmed: started,
                processLaunched: launchBox.get()),
            terminationReason: forcedKillRequested ? .uncaughtSignal : .unknown,
            sentSignals: sentSignals,
            rawEvidence: rawEvidence)
    }

    func cancel() {
        if !cancelRequested {
            cancelRequested = true
            sentSignals.append(RestoreSentSignal(
                kind: .terminate, time: RestoreLifecycleClock.now()))
        }
        revokeActiveRunGeneration()
        runner.terminateChild()
    }

    func forceKill() {
        forcedKillRequested = true
        cancelRequested = true
        sentSignals.append(RestoreSentSignal(
            kind: .kill, time: RestoreLifecycleClock.now()))
        revokeActiveRunGeneration()
        runner.terminateChild()
        cancellationGraceExpired = true
    }

    // MARK: - R11.31.10（A-01/A-02）内部工具

    /// 只在本次 run 仍是该任务的活跃代次时才把快照交给上层消费。
    @MainActor
    static func deliverIfCurrent(
        _ snapshot: RestoreOutputSnapshot,
        taskID: UUID,
        generation: UInt64,
        to update: @MainActor (RestoreOutputSnapshot) -> Void
    ) {
        guard PrewarmEngineRunRegistry.isActive(
            taskID: taskID, generation: generation) else { return }
        update(snapshot)
    }

    private func revokeActiveRunGeneration() {
        guard let taskID = activeRunTaskID,
              let generation = activeRunGeneration else { return }
        PrewarmEngineRunRegistry.end(
            taskID: taskID, generation: generation)
    }

    private nonisolated static func writeEvidenceFile(_ data: Data, to url: URL) -> Bool {
        FileManager.default.createFile(
            atPath: url.path,
            contents: data,
            attributes: [.posixPermissions: 0o600])
    }

    /// 逐字节读回核验 + 真 `CryptoKit.SHA256`；任何不一致都不得判 complete。
    private nonisolated static func rawStreamVerification(
        url: URL?,
        expected: Data?
    ) -> PrewarmRawStreamVerification {
        guard let url, let expected else { return .missing }
        let expectedSHA = sha256(expected)
        guard let onDisk = try? Data(contentsOf: url) else {
            return PrewarmRawStreamVerification(
                url: url,
                byteCount: Int64(expected.count),
                sha256: expectedSHA,
                verifiedOnDisk: false)
        }
        let onDiskSHA = sha256(onDisk)
        return PrewarmRawStreamVerification(
            url: url,
            byteCount: Int64(onDisk.count),
            sha256: onDiskSHA,
            verifiedOnDisk: onDisk == expected && onDiskSHA == expectedSHA)
    }

    private static func snapshot(
        outcome: PrewarmRestoreOutcome,
        message: String
    ) -> RestoreOutputSnapshot {
        var snapshot = RestoreOutputSnapshot()
        snapshot.stepText = outcome.succeeded
            ? "预热 Restore 完成（日志显示）"
            : "预热 Restore 结束"
        snapshot.overallFraction = outcome.succeeded ? 1 : nil
        snapshot.sawSuccessSummary = outcome.succeeded
        snapshot.sawFailure = !outcome.succeeded
        snapshot.failureText = outcome.succeeded ? "" : message
        return snapshot
    }

    private static func failureResult(
        started: RestoreLifecycleTimePoint,
        message: String
    ) -> CfgutilRestoreRunResult {
        var snapshot = RestoreOutputSnapshot()
        snapshot.stepText = "预热 Restore 未启动"
        snapshot.sawFailure = true
        snapshot.failureText = message
        return CfgutilRestoreRunResult(
            outcome: .failure,
            exitCode: nil,
            stdoutURL: nil,
            stderrURL: nil,
            stdoutSHA256: "",
            stderrSHA256: "",
            tailComplete: false,
            cancellationRequested: false,
            forcedKill: false,
            snapshot: snapshot,
            lifecycle: RestoreLifecycleTimes(userConfirmed: started),
            terminationReason: .unknown,
            sentSignals: [],
            rawEvidence: .notSavedByChoice)
    }

    private nonisolated static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func canceledResult(
        started: RestoreLifecycleTimePoint
    ) -> CfgutilRestoreRunResult {
        var snapshot = RestoreOutputSnapshot()
        snapshot.stepText = "预热 Restore 取消"
        snapshot.failureText = "启动前取消"
        return CfgutilRestoreRunResult(
            outcome: .canceled,
            exitCode: nil,
            stdoutURL: nil,
            stderrURL: nil,
            stdoutSHA256: "",
            stderrSHA256: "",
            tailComplete: false,
            cancellationRequested: true,
            forcedKill: false,
            snapshot: snapshot,
            lifecycle: RestoreLifecycleTimes(userConfirmed: started),
            terminationReason: .unknown,
            sentSignals: [],
            rawEvidence: .notSavedByChoice)
    }
}


/// Retains the live helper tail across prewarm line callbacks. The final helper
/// JSON event must never erase the preceding failure evidence from the UI.
private final class PrewarmOutputLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private var sequence: UInt64 = 0
    private let capacity = 200

    func append(_ line: String) -> UInt64 {
        lock.lock()
        sequence &+= 1
        lines.append(line)
        if lines.count > capacity {
            lines.removeFirst(lines.count - capacity)
        }
        let value = sequence
        lock.unlock()
        return value
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    /// R11.31.9A：原子 append + snapshot，防止 stdout/framework 双线程
    /// 在 append 与 snapshot 之间错位。
    func appendAndSnapshot(_ line: String) -> (sequence: UInt64, tail: [String]) {
        lock.lock()
        defer { lock.unlock() }
        sequence &+= 1
        lines.append(line)
        if lines.count > capacity {
            lines.removeFirst(lines.count - capacity)
        }
        return (sequence, lines)
    }

    var lastSequence: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return sequence
    }
}
