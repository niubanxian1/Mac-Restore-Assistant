import Combine
import Darwin
import CryptoKit
import Foundation

// MARK: - R10 预热缓存记录
//
// 一条记录对应一个已解包的 IPSW 缓存目录：
// `~/Library/Application Support/MRA/PrewarmBundles/<bundleKey>/`
//
// 索引只保存证明缓存身份所需的元数据；完整文件清单保存在缓存目录内部的
// `.mra-prewarm-manifest.json`，由 PrewarmIntegrityChecker 生成并校验。

struct PrewarmBundleRecord: Identifiable, Codable, Equatable {
    var id: String { bundleKey }

    let bundleKey: String
    let ipswPath: String
    let ipswSize: Int64
    let ipswSHA256: String
    let createdAt: Date
    let unpackDuration: TimeInterval
    /// R11.31.10：外置发现会按真实目录重新统计占用，因此允许更新。
    var diskBytes: Int64
    let buildManifestSHA256: String

    /// R11.31.7（P1-1）：同一份固件被移动/复制后的全部已绑定路径。
    /// 旧 `index.json` 没有该字段时必须继续解码成功（可选、向后兼容）。
    var linkedIPSWPaths: [String]? = nil

    /// R11.31.7（P0-B）：12/13/14 目录恢复前的客观结构校验结果。
    var directoryRestoreVerified: Bool? = nil
    var directoryRestoreRejectionReason: String? = nil

    /// 主路径在前，去重后的别名路径在后。
    var allIPSWPaths: [String] {
        var paths = [ipswPath]
        for candidate in linkedIPSWPaths ?? [] {
            let canonical = PrewarmRecordLookupIndex.canonicalPath(candidate)
            guard !paths.contains(where: {
                PrewarmRecordLookupIndex.canonicalPath($0) == canonical
            }) else { continue }
            paths.append(candidate)
        }
        return paths
    }

    /// R11.31.10（D-04）：记录的真实存储位置。
    /// 旧 `index.json` 没有该字段，`nil` 必须继续按内置缓存解释。
    var storageLocationKind: PrewarmStorageLocationKind? = nil

    /// 外置记录的外置受管根（卷 UUID + 相对路径）；内置记录为 nil。
    /// 绝不保存宿主绝对路径：挂载点变化/换机后由 UUID + 相对路径重新解析。
    var managedRoot: PrewarmManagedRootDescriptor? = nil

    var effectiveStorageLocationKind: PrewarmStorageLocationKind {
        if let storageLocationKind { return storageLocationKind }
        return managedRoot == nil ? .internalCache : .externalVolume
    }

    var isStoredOnExternalVolume: Bool {
        effectiveStorageLocationKind == .externalVolume
    }

    /// UI 展示用：源 IPSW 文件名。
    var ipswName: String {
        URL(fileURLWithPath: ipswPath).lastPathComponent
    }
}

// MARK: - 错误

enum PrewarmBundleError: Error, Equatable, LocalizedError {
    case ipswUnavailable(String)
    case freeSpaceUnknown
    case freeSpaceInsufficient(requiredBytes: Int64, availableBytes: Int64)
    case hashingFailed(String)
    case sourceChangedDuringPrewarm
    case unpackFailed(String)
    case bundleInvalid(String)
    case publishFailed(String)
    case manifestWriteFailed(String)
    case rootUnavailable(String)
    case indexReadFailed(String)
    case indexWriteFailed(String)
    case deleteFailed(String)

    var errorDescription: String? {
        switch self {
        case .ipswUnavailable(let path):
            return "IPSW 文件不可用：\(path)"
        case .freeSpaceUnknown:
            return "无法确认目标卷的可用空间，已拒绝解包。"
        case .freeSpaceInsufficient(let required, let available):
            return "目标卷可用空间不足：需要至少 \(PrewarmDiskGuard.formatBytes(required))（IPSW 大小 ×1.3 + 20 GB 保留），当前可用 \(PrewarmDiskGuard.formatBytes(available))。"
        case .hashingFailed(let path):
            return "计算源 IPSW SHA-256 失败：\(path)"
        case .sourceChangedDuringPrewarm:
            return "源 IPSW 在预热过程中发生变化，已中止。"
        case .unpackFailed(let reason):
            return "解包 IPSW 失败：\(reason)"
        case .bundleInvalid(let reason):
            return "IPSW 解包结果无效：\(reason)"
        case .publishFailed(let reason):
            return "缓存目录原子发布失败：\(reason)"
        case .manifestWriteFailed(let reason):
            return "写入预热清单失败：\(reason)"
        case .rootUnavailable(let reason):
            return "预热缓存根目录不可用：\(reason)"
        case .indexReadFailed(let reason):
            return "读取预热索引失败：\(reason)"
        case .indexWriteFailed(let reason):
            return "写入预热索引失败：\(reason)"
        case .deleteFailed(let reason):
            return "删除预热缓存失败：\(reason)"
        }
    }
}

// MARK: - R11.32A5（Track 1）预热失败结构化投影
//
// 根治两类吞错：
// 1. 跨进程锁 get 失败被压成 `nil`，调用方一律误报「另一任务清理」；
// 2. 发布后完整性复验失败不写错误表，pending 永久滞留且 UI 无原因。
//
// 单行、右键与批量预热入口共用同一 `PrewarmFailurePresentation` 投影：
// 现场看中文原因 + 可执行建议，开发者复制文本能拿到原始字节数与错误码。

struct PrewarmFailurePresentation: Equatable, Sendable {
    /// 失败阶段（与「原因类型」正交：空间不足可以发生在解包前 guard 或解包中）。
    enum Stage: String, Equatable, Sendable {
        case eligibility
        case lockAcquire
        case enqueue
        case sourceCheck
        case unpack
        case publish
        case index
        case verify
        case none
    }

    /// 原因类型（严格区分锁不支持 / 争用 / 权限 / 空间 / 输入 / 解包 / 发布复验）。
    enum Kind: String, Equatable, Sendable {
        case lockUnsupported
        case lockBusy
        case lockPermissionDenied
        case freeSpaceUnknown
        case freeSpaceInsufficient
        case sourceUnreadable
        case sourceCorrupt
        case unpackFailed
        case publishFailed
        case verifyFailed
        case indexFailed
        case cancelled
        case other
    }

    let kind: Kind
    let stage: Stage
    /// 标准化 IPSW 路径（错误表的唯一键）。
    let ipswPath: String
    let ipswName: String
    /// 本次请求 ID；延迟返回用它判定是否已被更新的请求取代。
    let requestID: UUID
    let summaryText: String
    let suggestionText: String?
    /// 一键复制全文：保留 requiredBytes / availableBytes / 阶段 / 底层错误码。
    let copyText: String
    let requiredBytes: Int64?
    let availableBytes: Int64?
    let underlyingErrorCode: Int32?
    let underlyingErrorDomain: String?
    /// 稳定机读码（`freeSpaceInsufficient` / `lockUnsupported` …）。
    let reasonCode: String
    /// 该请求是否仍是该路径的当前请求（旧请求不得覆盖新请求）。
    let isFresh: Bool

    func markingFresh(_ fresh: Bool) -> PrewarmFailurePresentation {
        PrewarmFailurePresentation(
            kind: kind,
            stage: stage,
            ipswPath: ipswPath,
            ipswName: ipswName,
            requestID: requestID,
            summaryText: summaryText,
            suggestionText: suggestionText,
            copyText: copyText,
            requiredBytes: requiredBytes,
            availableBytes: availableBytes,
            underlyingErrorCode: underlyingErrorCode,
            underlyingErrorDomain: underlyingErrorDomain,
            reasonCode: reasonCode,
            isFresh: fresh)
    }
}

/// 非失败态单独表达（缓存命中 / 重复入队 / 忙等待 / 取消），
/// 绝不混进失败表。
enum PrewarmTaskState: Equatable, Sendable {
    case idle
    case queued
    case unpacking
    case cacheHit(bundleKey: String)
    case busyWaiting(reason: String)
    case cancelled
    case skipped(reason: String)
    case failed

    var text: String {
        switch self {
        case .idle: return ""
        case .queued: return "已在串行预热队列中等待"
        case .unpacking: return "正在解包预热"
        case .cacheHit: return "已命中预热缓存，无需重复解包"
        case .busyWaiting(let reason): return reason
        case .cancelled: return "已取消本固件的预热排队"
        case .skipped(let reason): return reason
        case .failed: return "预热失败"
        }
    }
}

struct PrewarmTaskStatePresentation: Equatable, Sendable {
    let state: PrewarmTaskState
    let requestID: UUID
    var text: String { state.text }
}

enum PrewarmFailureProjection {
    /// `PrewarmBundleError` → 结构化失败。
    static func make(
        from error: PrewarmBundleError,
        stage: PrewarmFailurePresentation.Stage,
        ipswURL: URL,
        requestID: UUID
    ) -> PrewarmFailurePresentation {
        let path = ipswURL.standardizedFileURL.path
        let name = ipswURL.lastPathComponent
        var kind: PrewarmFailurePresentation.Kind
        var effectiveStage = stage
        var required: Int64?
        var available: Int64?
        var code: Int32?
        switch error {
        case .ipswUnavailable:
            kind = .sourceUnreadable
            effectiveStage = .sourceCheck
        case .freeSpaceUnknown:
            kind = .freeSpaceUnknown
            effectiveStage = .unpack
        case .freeSpaceInsufficient(let requiredBytes, let availableBytes):
            kind = .freeSpaceInsufficient
            effectiveStage = .unpack
            required = requiredBytes
            available = availableBytes
        case .hashingFailed:
            kind = .sourceUnreadable
            effectiveStage = .sourceCheck
        case .sourceChangedDuringPrewarm:
            kind = .sourceCorrupt
            effectiveStage = .sourceCheck
        case .unpackFailed:
            kind = .unpackFailed
            effectiveStage = .unpack
        case .bundleInvalid:
            kind = .sourceCorrupt
            effectiveStage = .unpack
        case .publishFailed, .manifestWriteFailed:
            kind = .publishFailed
            effectiveStage = .publish
        case .rootUnavailable:
            kind = .publishFailed
            effectiveStage = .unpack
        case .indexReadFailed, .indexWriteFailed:
            kind = .indexFailed
            effectiveStage = .index
        case .deleteFailed:
            kind = .other
        }
        let summary = error.errorDescription ?? "预热失败。"
        let suggestion = suggestion(for: kind)
        return build(
            kind: kind,
            stage: effectiveStage,
            ipswPath: path,
            ipswName: name,
            requestID: requestID,
            summaryText: summary,
            suggestionText: suggestion,
            requiredBytes: required,
            availableBytes: available,
            underlyingErrorCode: code,
            underlyingErrorDomain: "PrewarmBundleError",
            reasonCode: kind.rawValue)
    }

    /// 跨进程锁错误 → 结构化失败（严格区分不支持 / 争用 / 权限 / 其它）。
    static func make(
        from error: PrewarmLockError,
        ipswURL: URL,
        requestID: UUID
    ) -> PrewarmFailurePresentation {
        let path = ipswURL.standardizedFileURL.path
        let name = ipswURL.lastPathComponent
        let kind: PrewarmFailurePresentation.Kind
        var code: Int32?
        var summary: String
        switch error {
        case .unsupported:
            kind = .lockUnsupported
            summary = "目标卷不支持文件锁（常见于部分外置盘 / 网络卷），已安全中止本次预热。"
            code = nil
        case .busy:
            // 合同 §二.1：真实争用与「锁不支持 / 权限不足」必须各有结构化的
            // 专属文案；「另一任务清理」笼统旧文案已被取代，只在 reasonCode
            // （lockBusy）与底层错误码（EWOULDBLOCK）上保留机读区分。
            kind = .lockBusy
            summary = "预热缓存正被另一任务使用（真实的跨进程争用），已安全中止本次预热。"
            code = EWOULDBLOCK
        case .permissionDenied(_, let errnoCode):
            kind = .lockPermissionDenied
            summary = "当前账号无权创建/写入预热锁文件（errno \(errnoCode)），已安全中止本次预热。"
            code = errnoCode
        case .symbolicLink:
            kind = .other
            summary = error.errorDescription ?? "预热锁文件异常。"
            code = ELOOP
        case .unavailable(_, let errnoCode):
            kind = .other
            summary = error.errorDescription ?? "无法取得预热锁。"
            code = errnoCode
        }
        return build(
            kind: kind,
            stage: .lockAcquire,
            ipswPath: path,
            ipswName: name,
            requestID: requestID,
            summaryText: summary,
            suggestionText: suggestion(for: kind),
            requiredBytes: nil,
            availableBytes: nil,
            underlyingErrorCode: code,
            underlyingErrorDomain: "PrewarmLockError",
            reasonCode: lockReasonCode(error))
    }

    static func lockReasonCode(_ error: PrewarmLockError) -> String {
        switch error {
        case .unsupported: return "lockUnsupported"
        case .busy: return "lockBusy"
        case .permissionDenied: return "lockPermissionDenied"
        case .symbolicLink: return "lockSymbolicLink"
        case .unavailable: return "lockUnavailable"
        }
    }

    static func suggestion(
        for kind: PrewarmFailurePresentation.Kind
    ) -> String? {
        switch kind {
        case .lockUnsupported:
            return "请把预热盘切换到内置缓存或 APFS 外置盘后重试；该卷不支持 flock 时，本软件按设计拒绝无锁写入。"
        case .lockBusy:
            return "确有另一个 MRA 任务正在解包/清理同一预热缓存；等待该任务结束后重试即可。"
        case .lockPermissionDenied:
            return "请检查预热缓存根目录的属主与权限（必要时在终端修复），或切换到内置缓存后重试。"
        case .freeSpaceUnknown:
            return "无法读取目标卷可用空间（卷可能离线或权限受限）；请确认预热盘仍挂载后重试。"
        case .freeSpaceInsufficient:
            return "请清理目标盘空间、切换外置 APFS 预热盘，或勾选「仅使用官方 cfgutil」跳过预热。"
        case .sourceUnreadable:
            return "请确认 IPSW 文件完整、可读且未被移动/中断下载；可先核对文件大小后重试。"
        case .sourceCorrupt:
            return "请重新下载或校验该 IPSW 的完整性后重试。"
        case .unpackFailed:
            return "请重试预热；若持续失败，检查磁盘空间与 IPSW 完整性，或改用官方 cfgutil。"
        case .publishFailed:
            return "请检查预热缓存根的可用空间与权限；重试预热会重新原子发布缓存目录。"
        case .verifyFailed:
            return "缓存复验未通过，pending 记录已保留；请重试预热以重建该缓存。"
        case .indexFailed:
            return "预热索引读写失败；请确认缓存根目录可读写后重试。"
        case .cancelled:
            return nil
        case .other:
            return "请重试；若持续失败请复制本段文本反馈。"
        }
    }

    /// 复验失败（发布后完整性校验未通过）：保留 pending 并发布原因。
    static func verifyFailure(
        reason: String,
        ipswURL: URL,
        requestID: UUID
    ) -> PrewarmFailurePresentation {
        genericFailure(
            kind: .verifyFailed,
            stage: .verify,
            summaryText: reason,
            ipswURL: ipswURL,
            requestID: requestID)
    }

    /// 通用失败投影（锁/资格/发布等已有具体错误类型之外的路径）。
    static func genericFailure(
        kind: PrewarmFailurePresentation.Kind,
        stage: PrewarmFailurePresentation.Stage,
        summaryText: String,
        ipswURL: URL,
        requestID: UUID
    ) -> PrewarmFailurePresentation {
        build(
            kind: kind,
            stage: stage,
            ipswPath: ipswURL.standardizedFileURL.path,
            ipswName: ipswURL.lastPathComponent,
            requestID: requestID,
            summaryText: summaryText,
            suggestionText: suggestion(for: kind),
            requiredBytes: nil,
            availableBytes: nil,
            underlyingErrorCode: nil,
            underlyingErrorDomain: nil,
            reasonCode: kind.rawValue)
    }

    /// 资格判定失败的 kind 映射（不可读 vs 其它配置/版本问题）。
    static func eligibilityKind(
        for eligibility: PrewarmBundleManager.PrewarmEligibility
    ) -> PrewarmFailurePresentation.Kind {
        switch eligibility {
        case .missing, .notRegularFile:
            return .sourceUnreadable
        case .eligible, .notUniversalMacIPSW, .configuredRestoreBundle,
             .versionUnsupported:
            return .other
        }
    }

    private static func build(
        kind: PrewarmFailurePresentation.Kind,
        stage: PrewarmFailurePresentation.Stage,
        ipswPath: String,
        ipswName: String,
        requestID: UUID,
        summaryText: String,
        suggestionText: String?,
        requiredBytes: Int64?,
        availableBytes: Int64?,
        underlyingErrorCode: Int32?,
        underlyingErrorDomain: String?,
        reasonCode: String
    ) -> PrewarmFailurePresentation {
        var lines: [String] = []
        lines.append("【预热失败】")
        lines.append("IPSW：\(ipswPath)")
        lines.append("文件名：\(ipswName)")
        lines.append("失败阶段：\(stage.rawValue)")
        lines.append("失败类型：\(kind.rawValue)")
        lines.append("原因：\(summaryText)")
        if let suggestionText {
            lines.append("建议：\(suggestionText)")
        }
        if let requiredBytes {
            lines.append("requiredBytes：\(requiredBytes)")
        }
        if let availableBytes {
            lines.append("availableBytes：\(availableBytes)")
        }
        if let underlyingErrorCode {
            lines.append(
                "底层错误码：\(underlyingErrorDomain ?? "unknown") \(underlyingErrorCode)")
        } else if let underlyingErrorDomain {
            lines.append("底层错误来源：\(underlyingErrorDomain)")
        }
        lines.append("reasonCode：\(reasonCode)")
        return PrewarmFailurePresentation(
            kind: kind,
            stage: stage,
            ipswPath: ipswPath,
            ipswName: ipswName,
            requestID: requestID,
            summaryText: summaryText,
            suggestionText: suggestionText,
            copyText: lines.joined(separator: "\n"),
            requiredBytes: requiredBytes,
            availableBytes: availableBytes,
            underlyingErrorCode: underlyingErrorCode,
            underlyingErrorDomain: underlyingErrorDomain,
            reasonCode: reasonCode,
            isFresh: true)
    }
}

// MARK: - 可注入环境
//
// 生产环境全部使用真实 POSIX / ditto 实现；测试注入临时根目录、可用空间、
// 解包闭包（用于失败/计数）以及删除原语。Environment 会跨到后台任务，
// 因此标注 `@unchecked Sendable`：除 `operationBusy` 只允许在主线程调用外，
// 其余闭包必须线程安全。
struct PrewarmBundleEnvironment: @unchecked Sendable {
    var rootURL: URL
    var indexFileName: String = "index.json"
    var now: () -> Date = { Date() }
    var currentUID: () -> UInt32 = { UInt32(getuid()) }
    var operationBusy: () -> Bool = {
        MainActor.assumeIsolated { ActiveOperationCoordinator.shared.isBusy }
    }
    var availableBytes: (URL) -> Int64? = { url in
        PrewarmVolumeCapacity.availableBytes(for: url)
    }
    var runUnpack: (URL, URL) throws -> Void = { source, destination in
        try PrewarmUnpacker.dittoExtract(
            ipswURL: source,
            into: destination)
    }
    var removeTree: (URL, UInt64, UInt64) throws -> Int64 = { url, device, inode in
        try PrewarmTreeRemoval.remove(
            at: url,
            expectedDevice: device,
            expectedInode: inode)
    }
    /// R11.31.7：整包 SHA-256 的唯一注入点。别名绑定在后台调用；同步入队路径
    /// 绝不调用它（测试用计数器证明）。
    var computeWholeSHA256: (URL) throws -> String = { url in
        try PrewarmIntegrityChecker.sha256(ofFileAt: url)
    }
    /// R11.31.7：卷在线状态。卷离线时启动巡检只延期，绝不删除/消耗重试额度。
    var volumeIsOnline: (URL) -> Bool = { url in
        FileManager.default.fileExists(atPath: url.path)
    }
    /// R11.31.7：启动巡检步骤观察钩子（测试用于证明三步顺序）。
    var auditStepObserver: (@Sendable (String) -> Void)? = nil
    /// R11.31.7：pending-prewarm.json 原子写 fsync 观察钩子（`file` / `parent`）。
    var fsyncObserver: (@Sendable (String) -> Void)? = nil
    /// R11.31.8（P2）：启动巡检对 pending 自动重试的延迟秒数（默认 2 秒）。
    /// 延迟期间绝不消耗 `autoAttempts`、绝不改 journal；测试注入 0.05 或 0。
    var pendingRetryDelaySeconds: TimeInterval = 2.0
    /// R11.31.10（D-04）：外置受管根状态。生产读 UserDefaults + statfs/marker，
    /// 测试注入固定状态，绝不挂载真实外置卷。
    var externalRootStateProvider: () -> ExternalPrewarmManagedRootState = {
        ExternalPrewarmManagedRootResolver.resolve()
    }
    /// R11.31.10（D-04）：新增预热的写盘策略（默认内置）。
    var externalWritePolicy: () -> PrewarmExternalWritePolicy = {
        ExternalPrewarmPreferences.loadWritePolicy()
    }
    /// R11.31.10（D-04）：迁移/落盘的目录树复制原语。
    /// R11.31.12：默认 nil 走高速流式 copier；测试注入闭包时保留旧路径。
    var copyBundleTree: ((URL, URL) throws -> Void)? = nil

    static func production() -> PrewarmBundleEnvironment {
        PrewarmBundleEnvironment(rootURL: PrewarmPaths.defaultRootURL())
    }
}

// MARK: - 路径 / 磁盘门禁 / 卷容量

enum PrewarmPaths {
    /// 固定的 App 私有缓存根目录，普通用户权限即可读写，无需 root / 完全磁盘访问。
    static func defaultRootURL() -> URL {
        // R11.10: zero-space path. MobileDevice's private directory restore
        // mishandles `Application Support` and reports bootability not found.
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Caches/com.mra.devicecontrol/PrewarmBundles",
                isDirectory: true)
    }

    /// 创建并校验根目录：最终组件必须是真实目录，符号链接一律拒绝。
    static func ensureRootDirectory(_ url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            let type = info.st_mode & S_IFMT
            if type == S_IFLNK {
                throw PrewarmBundleError.rootUnavailable(
                    "根目录是符号链接，已拒绝：\(url.path)")
            }
            guard type == S_IFDIR else {
                throw PrewarmBundleError.rootUnavailable(
                    "根路径不是目录：\(url.path)")
            }
            return
        }
        guard errno == ENOENT else {
            throw PrewarmBundleError.rootUnavailable(
                "无法访问根目录（errno \(errno)）：\(url.path)")
        }
        do {
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true)
        } catch {
            throw PrewarmBundleError.rootUnavailable(
                "无法创建根目录：\(error.localizedDescription)")
        }
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR else {
            throw PrewarmBundleError.rootUnavailable(
                "根目录创建后校验失败：\(url.path)")
        }
    }

    static func isRealDirectory(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR
    }
}

enum PrewarmDiskGuard {
    /// 解包后必须保留的空闲空间：20 GB。
    static let minimumReserveBytes: Int64 = 20 * 1024 * 1024 * 1024
    /// 解包所需空间相对 IPSW 大小的余量。
    static let unpackHeadroomMultiplier: Double = 1.3

    static func requiredFreeBytes(forIPSWSize size: Int64) -> Int64? {
        guard size > 0 else { return nil }
        let multiplied = Double(size) * unpackHeadroomMultiplier
        guard multiplied.isFinite,
              multiplied >= 0,
              multiplied <= Double(Int64.max) else {
            return Int64.max
        }
        let headroom = Int64(multiplied.rounded(.up))
        let (required, overflow) =
            headroom.addingReportingOverflow(minimumReserveBytes)
        return overflow ? Int64.max : required
    }

    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

enum PrewarmVolumeCapacity {
    /// 目标卷可用字节数；无法确定时返回 nil，调用方必须 fail-closed。
    static func availableBytes(for url: URL) -> Int64? {
        var probe = url.standardizedFileURL
        let fileManager = FileManager.default
        while !fileManager.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            guard parent.path != probe.path, !parent.path.isEmpty else {
                return nil
            }
            probe = parent
        }
        guard let values = try? probe.resourceValues(
            forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey,
            ]) else {
            return nil
        }
        if let important = values.volumeAvailableCapacityForImportantUsage,
           important >= 0 {
            return Int64(important)
        }
        if let capacity = values.volumeAvailableCapacity, capacity >= 0 {
            return Int64(capacity)
        }
        return nil
    }
}

// MARK: - ditto 解包

enum PrewarmUnpacker {
    /// `ditto -x -k <ipsw> <sibling-temp-dir>`。
    static func dittoExtract(ipswURL: URL, into destinationURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = [
            "-x",
            "-k",
            ipswURL.path,
            destinationURL.path,
        ]
        let errorPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        do {
            try process.run()
        } catch {
            throw PrewarmBundleError.unpackFailed(
                "无法启动 ditto：\(error.localizedDescription)")
        }
        // 先读空管道再等待退出，避免 stderr 写满管道导致死锁。
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(
                decoding: errorData.prefix(2048),
                as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = message.isEmpty ? "" : "：\(message)"
            throw PrewarmBundleError.unpackFailed(
                "ditto 退出码 \(process.terminationStatus)\(suffix)")
        }
    }
}

// MARK: - fd 相对、O_NOFOLLOW 的安全删除原语
//
// 只删除缓存根目录的直接子目录；每一层都以 `O_DIRECTORY | O_NOFOLLOW` 打开，
// 目录内的符号链接只 unlink、绝不跟随。删除前用 lstat 的 (dev, inode) 做
// TOCTOU 复核，绝不触碰原始 IPSW 或根目录之外的任何路径。
enum PrewarmTreeRemoval {
    static let maximumDepth = 64

    static func remove(
        at url: URL,
        expectedDevice: UInt64,
        expectedInode: UInt64
    ) throws -> Int64 {
        let parentURL = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        guard PrewarmIntegrityChecker.isSafeRelativeComponent(name) else {
            throw PrewarmDeleteError.unsafePath(url.path)
        }
        let parentDescriptor = open(
            parentURL.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard parentDescriptor >= 0 else {
            throw PrewarmDeleteError.classify(errno: errno, path: parentURL.path)
        }
        defer { close(parentDescriptor) }

        var parentInfo = stat()
        guard fstat(parentDescriptor, &parentInfo) == 0 else {
            throw PrewarmDeleteError.classify(errno: errno, path: parentURL.path)
        }
        guard (parentInfo.st_mode & S_IFMT) == S_IFDIR else {
            throw PrewarmDeleteError.notDirectory(parentURL.path)
        }

        var childInfo = stat()
        guard name.withCString({ pointer in
            fstatat(
                parentDescriptor,
                pointer,
                &childInfo,
                AT_SYMLINK_NOFOLLOW)
        }) == 0 else {
            throw PrewarmDeleteError.classify(errno: errno, path: url.path)
        }
        let childType = childInfo.st_mode & S_IFMT
        if childType == S_IFLNK {
            throw PrewarmDeleteError.symbolicLink(url.path)
        }
        guard childType == S_IFDIR else {
            throw PrewarmDeleteError.notDirectory(url.path)
        }
        guard UInt64(childInfo.st_dev) == expectedDevice,
              UInt64(childInfo.st_ino) == expectedInode else {
            throw PrewarmDeleteError.unsafePath(url.path)
        }

        let childDescriptor = name.withCString { pointer in
            openat(
                parentDescriptor,
                pointer,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW,
                0)
        }
        guard childDescriptor >= 0 else {
            throw PrewarmDeleteError.classify(errno: errno, path: url.path)
        }
        var openedInfo = stat()
        guard fstat(childDescriptor, &openedInfo) == 0,
              UInt64(openedInfo.st_dev) == expectedDevice,
              UInt64(openedInfo.st_ino) == expectedInode else {
            close(childDescriptor)
            throw PrewarmDeleteError.unsafePath(url.path)
        }
        let reclaimed = try removeContents(
            directoryDescriptor: childDescriptor,
            path: url.path,
            depth: 1)
        guard name.withCString({ pointer in
            unlinkat(parentDescriptor, pointer, AT_REMOVEDIR)
        }) == 0 else {
            throw PrewarmDeleteError.classify(errno: errno, path: url.path)
        }
        return reclaimed
    }

    private static func removeContents(
        directoryDescriptor: Int32,
        path: String,
        depth: Int
    ) throws -> Int64 {
        guard depth <= maximumDepth else {
            close(directoryDescriptor)
            throw PrewarmDeleteError.unsafePath(
                "\(path)（目录层级超过 \(maximumDepth) 层）")
        }
        guard let directory = fdopendir(directoryDescriptor) else {
            let code = errno
            close(directoryDescriptor)
            throw PrewarmDeleteError.classify(errno: code, path: path)
        }
        defer { closedir(directory) }
        let directoryFD = dirfd(directory)

        var reclaimed: Int64 = 0
        while let entry = readdir(directory) {
            let name = entryName(entry)
            if name == "." || name == ".." { continue }
            guard PrewarmIntegrityChecker.isSafeRelativeComponent(name) else {
                throw PrewarmDeleteError.unsafePath("\(path)/\(name)")
            }
            let entryPath = "\(path)/\(name)"
            var info = stat()
            let statResult = name.withCString { pointer in
                fstatat(
                    directoryFD,
                    pointer,
                    &info,
                    AT_SYMLINK_NOFOLLOW)
            }
            if statResult != 0 {
                if errno == ENOENT { continue }
                throw PrewarmDeleteError.classify(errno: errno, path: entryPath)
            }
            let type = info.st_mode & S_IFMT
            if type == S_IFDIR {
                let childDescriptor = name.withCString { pointer in
                    openat(
                        directoryFD,
                        pointer,
                        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW,
                        0)
                }
                if childDescriptor < 0 {
                    switch errno {
                    case ENOENT:
                        continue
                    case ELOOP, ENOTDIR:
                        // 竞态：目录被换成符号链接/其它类型；按条目 unlink，
                        // 绝不跟随。
                        guard name.withCString({ pointer in
                            unlinkat(directoryFD, pointer, 0)
                        }) == 0 || errno == ENOENT else {
                            throw PrewarmDeleteError.classify(
                                errno: errno,
                                path: entryPath)
                        }
                        continue
                    default:
                        throw PrewarmDeleteError.classify(
                            errno: errno,
                            path: entryPath)
                    }
                }
                reclaimed += try removeContents(
                    directoryDescriptor: childDescriptor,
                    path: entryPath,
                    depth: depth + 1)
                guard name.withCString({ pointer in
                    unlinkat(directoryFD, pointer, AT_REMOVEDIR)
                }) == 0 || errno == ENOENT else {
                    throw PrewarmDeleteError.classify(errno: errno, path: entryPath)
                }
            } else {
                reclaimed += Int64(max(0, info.st_blocks)) * 512
                guard name.withCString({ pointer in
                    unlinkat(directoryFD, pointer, 0)
                }) == 0 || errno == ENOENT else {
                    throw PrewarmDeleteError.classify(errno: errno, path: entryPath)
                }
            }
        }
        return reclaimed
    }

    private static func entryName(_ entry: UnsafeMutablePointer<dirent>) -> String {
        withUnsafePointer(to: entry.pointee.d_name) { pointer in
            pointer.withMemoryRebound(
                to: CChar.self,
                capacity: Int(MAXNAMLEN) + 1
            ) { String(cString: $0) }
        }
    }
}

enum PrewarmDeleteError: Error, Equatable, LocalizedError {
    case unsafePath(String)
    case symbolicLink(String)
    case notDirectory(String)
    case permissionDenied(String, Int32)
    case notFound(String)
    case unexpected(String, Int32)

    var errorDescription: String? {
        switch self {
        case .unsafePath(let path):
            return "路径不安全，已拒绝删除：\(path)"
        case .symbolicLink(let path):
            return "目标是符号链接，已拒绝删除：\(path)"
        case .notDirectory(let path):
            return "目标不是目录，已拒绝删除：\(path)"
        case .permissionDenied(let path, let code):
            return "删除权限不足（errno \(code)）：\(path)"
        case .notFound(let path):
            return "目标不存在：\(path)"
        case .unexpected(let path, let code):
            return "删除失败（errno \(code)）：\(path)"
        }
    }

    static func classify(errno code: Int32, path: String) -> PrewarmDeleteError {
        switch code {
        case ENOENT:
            return .notFound(path)
        case EPERM, EACCES:
            return .permissionDenied(path, code)
        case ELOOP:
            return .symbolicLink(path)
        case ENOTDIR:
            return .notDirectory(path)
        default:
            return .unexpected(path, code)
        }
    }
}

// MARK: - 后台任务数据模型

private struct PrewarmSourceIdentity: Sendable {
    let readURL: URL
    let recordPath: String
    let size: Int64
    let sampleDigest: String
}

private struct PrewarmProduct: Sendable {
    let record: PrewarmBundleRecord
}

// MARK: - 后台预热执行器

private enum PrewarmWorker {
    static func perform(
        identity: PrewarmSourceIdentity,
        environment: PrewarmBundleEnvironment,
        progress: @escaping @Sendable (Double) -> Void
    ) throws -> PrewarmProduct {
        progress(0.02)
        try PrewarmPaths.ensureRootDirectory(environment.rootURL)

        // 1) 解包前的磁盘门禁：必须先通过才允许 ditto。
        guard let available = environment.availableBytes(environment.rootURL),
              available >= 0 else {
            throw PrewarmBundleError.freeSpaceUnknown
        }
        guard let required = PrewarmDiskGuard.requiredFreeBytes(
            forIPSWSize: identity.size) else {
            throw PrewarmBundleError.ipswUnavailable(identity.recordPath)
        }
        guard available >= required else {
            throw PrewarmBundleError.freeSpaceInsufficient(
                requiredBytes: required,
                availableBytes: available)
        }
        progress(0.03)

        // 2) 源文件身份复核（紧接重活之前的 TOCTOU 检查）。
        guard regularFileSize(at: identity.readURL) == identity.size else {
            throw PrewarmBundleError.sourceChangedDuringPrewarm
        }

        // 3) 源 IPSW 全量 SHA-256（记录 + bundleKey 的一部分）。
        let ipswSHA256: String
        do {
            ipswSHA256 = try PrewarmIntegrityChecker.sha256(
                ofFileAt: identity.readURL,
                progress: { fraction in
                    progress(0.02 + 0.18 * fraction)
                })
        } catch {
            throw PrewarmBundleError.hashingFailed(
                error.localizedDescription)
        }
        guard regularFileSize(at: identity.readURL) == identity.size else {
            throw PrewarmBundleError.sourceChangedDuringPrewarm
        }
        progress(0.20)

        // 4) 同卷 sibling 临时目录；任何失败都由 defer 清理。
        let tempURL = environment.rootURL.appendingPathComponent(
            ".tmp-\(UUID().uuidString)",
            isDirectory: true)
        PrewarmTempRegistry.shared.markActive(tempURL.lastPathComponent)
        defer { PrewarmTempRegistry.shared.markInactive(tempURL.lastPathComponent) }
        do {
            try FileManager.default.createDirectory(
                at: tempURL,
                withIntermediateDirectories: false)
        } catch {
            throw PrewarmBundleError.rootUnavailable(
                "无法创建临时目录：\(error.localizedDescription)")
        }
        var tempInfo = stat()
        guard lstat(tempURL.path, &tempInfo) == 0 else {
            throw PrewarmBundleError.rootUnavailable(
                "无法确认临时目录身份：\(tempURL.path)")
        }
        let tempDevice = UInt64(tempInfo.st_dev)
        let tempInode = UInt64(tempInfo.st_ino)
        var published = false
        defer {
            if !published {
                _ = try? PrewarmTreeRemoval.remove(
                    at: tempURL,
                    expectedDevice: tempDevice,
                    expectedInode: tempInode)
            }
        }

        let unpackStarted = environment.now()
        do {
            try environment.runUnpack(identity.readURL, tempURL)
        } catch let error as PrewarmBundleError {
            throw error
        } catch {
            throw PrewarmBundleError.unpackFailed(
                error.localizedDescription)
        }
        let unpackDuration = max(
            0,
            environment.now().timeIntervalSince(unpackStarted))
        progress(0.85)

        // 5) 只读扫描解包结果：BuildManifest + 核心 .aea/.dmg 基线 + 完整文件清单。
        let scan: PrewarmBundleScan
        do {
            scan = try PrewarmIntegrityChecker.scanBundle(at: tempURL)
        } catch {
            throw PrewarmBundleError.bundleInvalid(
                error.localizedDescription)
        }
        progress(0.93)

        let bundleKey = PrewarmIntegrityChecker.bundleKey(
            buildManifestSHA256: scan.buildManifestSHA256,
            coreImageBaseline: scan.coreImageBaseline,
            ipswSHA256: ipswSHA256)
        guard PrewarmIntegrityChecker.isValidBundleKey(bundleKey) else {
            throw PrewarmBundleError.publishFailed("缓存键不合法")
        }
        let finalURL = environment.rootURL.appendingPathComponent(
            bundleKey,
            isDirectory: true)

        // 6) 清单先写在临时目录内，最后整目录原子 rename 发布。
        var manifest = PrewarmManifest(
            schemaVersion: PrewarmIntegrityChecker.manifestSchemaVersion,
            bundleKey: bundleKey,
            sourceIPSWPath: identity.recordPath,
            sourceIPSPSize: identity.size,
            sourceIPSWSHA256: ipswSHA256,
            sourceIPSWSampleDigest: identity.sampleDigest,
            unpackDuration: unpackDuration,
            diskBytes: 0,
            createdAt: environment.now(),
            buildManifestSHA256: scan.buildManifestSHA256,
            coreImageBaseline: scan.coreImageBaseline,
            entries: scan.entries)
        do {
            try PrewarmIntegrityChecker.writeManifest(manifest, to: tempURL)
        } catch {
            throw PrewarmBundleError.manifestWriteFailed(
                error.localizedDescription)
        }
        let diskBytes = (try? PrewarmIntegrityChecker.allocatedBytesOfBundle(
            at: tempURL)) ?? scan.totalAllocatedBytes
        manifest.diskBytes = diskBytes
        do {
            try PrewarmIntegrityChecker.writeManifest(manifest, to: tempURL)
            // P1-3: fsync the manifest and its directory before the atomic
            // rename publishes the bundle. A crash cannot leave a visible
            // bundle whose manifest was not durable.
            try Self.fsyncFile(
                tempURL.appendingPathComponent(
                    PrewarmIntegrityChecker.manifestFileName))
            try Self.fsyncDirectory(tempURL)
        } catch {
            throw PrewarmBundleError.manifestWriteFailed(
                error.localizedDescription)
        }

        // 7) 同内容缓存已存在（例如同一 IPSW 换了路径再次预热）⇒ 复用。
        if let existing = reusableManifest(
            at: finalURL,
            bundleKey: bundleKey,
            ipswSHA256: ipswSHA256) {
            _ = try? PrewarmTreeRemoval.remove(
                at: tempURL,
                expectedDevice: tempDevice,
                expectedInode: tempInode)
            published = true
            progress(0.97)
            return PrewarmProduct(
                record: record(
                    from: existing,
                    ipswPath: identity.recordPath))
        }

        // 8) 目标位置若有旧/损坏的同键目录，先安全删除再原子 rename。
        if let stale = directoryIdentity(at: finalURL) {
            guard stale.uid == environment.currentUID() else {
                throw PrewarmBundleError.publishFailed(
                    "目标缓存目录不属于当前用户")
            }
            do {
                _ = try PrewarmTreeRemoval.remove(
                    at: finalURL,
                    expectedDevice: stale.device,
                    expectedInode: stale.inode)
            } catch {
                throw PrewarmBundleError.publishFailed(
                    "清理旧缓存失败：\(error.localizedDescription)")
            }
        } else {
            var occupied = stat()
            if lstat(finalURL.path, &occupied) == 0 {
                // 目标名已被非目录（含符号链接/普通文件）占用：不覆盖、不跟随。
                throw PrewarmBundleError.publishFailed(
                    "目标缓存路径已被非目录条目占用")
            }
        }

        let renameResult = tempURL.path.withCString { sourcePointer in
            finalURL.path.withCString { destinationPointer in
                rename(sourcePointer, destinationPointer)
            }
        }
        guard renameResult == 0 else {
            throw PrewarmBundleError.publishFailed("errno \(errno)")
        }
        published = true
        _ = try? Self.fsyncDirectory(environment.rootURL)
        progress(0.97)
        return PrewarmProduct(
            record: record(from: manifest, ipswPath: identity.recordPath))
    }

    private static func fsyncFile(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else {
            throw PrewarmBundleError.manifestWriteFailed("open fsync failed")
        }
        defer { close(fd) }
        guard fsync(fd) == 0 else {
            throw PrewarmBundleError.manifestWriteFailed("fsync failed")
        }
    }

    private static func fsyncDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else {
            throw PrewarmBundleError.manifestWriteFailed("open dir fsync failed")
        }
        defer { close(fd) }
        guard fsync(fd) == 0 else {
            throw PrewarmBundleError.manifestWriteFailed("dir fsync failed")
        }
    }

    private static func regularFileSize(at url: URL) -> Int64? {
        var info = stat()
        guard url.path.withCString({ stat($0, &info) }) == 0 else {
            return nil
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Int64(max(0, info.st_size))
    }

    private static func reusableManifest(
        at url: URL,
        bundleKey: String,
        ipswSHA256: String
    ) -> PrewarmManifest? {
        guard PrewarmPaths.isRealDirectory(url) else { return nil }
        guard let manifest = PrewarmIntegrityChecker.loadManifest(from: url) else {
            return nil
        }
        guard manifest.schemaVersion == PrewarmIntegrityChecker.manifestSchemaVersion,
              manifest.bundleKey == bundleKey,
              PrewarmIntegrityChecker.isValidBundleKey(manifest.bundleKey),
              manifest.sourceIPSWSHA256 == ipswSHA256 else {
            return nil
        }
        return manifest
    }

    private struct DirectoryIdentity {
        let device: UInt64
        let inode: UInt64
        let uid: UInt32
    }

    private static func directoryIdentity(at url: URL) -> DirectoryIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }
        return DirectoryIdentity(
            device: UInt64(info.st_dev),
            inode: UInt64(info.st_ino),
            uid: info.st_uid)
    }

    private static func record(
        from manifest: PrewarmManifest,
        ipswPath: String
    ) -> PrewarmBundleRecord {
        PrewarmBundleRecord(
            bundleKey: manifest.bundleKey,
            ipswPath: ipswPath,
            ipswSize: manifest.sourceIPSPSize,
            ipswSHA256: manifest.sourceIPSWSHA256,
            createdAt: manifest.createdAt,
            unpackDuration: manifest.unpackDuration,
            diskBytes: manifest.diskBytes,
            buildManifestSHA256: manifest.buildManifestSHA256)
    }
}

// MARK: - 预热缓存管理器

@MainActor
/// Process-local reader/deleter lock. A prewarm Restore holds a reader while
/// the helper consumes the bundle; async deletion is refused while any reader
/// is active, and new readers are refused while a delete is in flight.
final class PrewarmUsageRegistry: @unchecked Sendable {
    nonisolated static let shared = PrewarmUsageRegistry()
    nonisolated init() {}
    private nonisolated(unsafe) static let lock = NSLock()
    private nonisolated(unsafe) static var activeReaders = 0
    private nonisolated(unsafe) static var deleting = false
    nonisolated func beginReader() -> Bool {
        Self.lock.lock(); defer { Self.lock.unlock() }
        guard !Self.deleting else { return false }
        Self.activeReaders += 1
        return true
    }
    nonisolated func endReader() {
        Self.lock.lock(); Self.activeReaders = max(0, Self.activeReaders - 1); Self.lock.unlock()
    }
    nonisolated func beginDelete() -> Bool {
        Self.lock.lock(); defer { Self.lock.unlock() }
        guard !Self.deleting, Self.activeReaders == 0 else { return false }
        Self.deleting = true
        return true
    }
    nonisolated func endDelete() {
        Self.lock.lock(); Self.deleting = false; Self.lock.unlock()
    }
}

/// Process-local ownership of live `.tmp-*` prewarm directories. The cleanup
/// coordinator must never delete a directory whose worker is still alive.
final class PrewarmTempRegistry: @unchecked Sendable {
    nonisolated static let shared = PrewarmTempRegistry()
    nonisolated init() {}
    private nonisolated(unsafe) static let stateLock = NSLock()
    private nonisolated(unsafe) static var active: Set<String> = []
    nonisolated func markActive(_ name: String) {
        Self.stateLock.lock(); Self.active.insert(name); Self.stateLock.unlock()
    }
    nonisolated func markInactive(_ name: String) {
        Self.stateLock.lock(); Self.active.remove(name); Self.stateLock.unlock()
    }
    nonisolated func isActive(_ name: String) -> Bool {
        Self.stateLock.lock(); defer { Self.stateLock.unlock() }
        return Self.active.contains(name)
    }

    nonisolated func activeNames() -> Set<String> {
        Self.stateLock.lock(); defer { Self.stateLock.unlock() }
        return Self.active
    }
}

@MainActor
final class PrewarmBundleManager: ObservableObject {
    enum PrewarmEligibility: Equatable, Sendable {
        case eligible
        case missing
        case notRegularFile
        case notUniversalMacIPSW
        case configuredRestoreBundle
        case versionUnsupported
    }

    private struct IndexFile: Codable {
        var schemaVersion: Int
        var records: [PrewarmBundleRecord]
    }

    /// R11.31.10：外置受管根的便携索引。只记录「卷 UUID + 相对路径」，绝不
    /// 记录宿主绝对根路径；发现时一律重新校验包，不盲信索引内容。
    private struct ExternalIndexFile: Codable {
        var schemaVersion: Int
        var volumeUUID: String
        var managedRootRelativePath: String
        var records: [PrewarmBundleRecord]
    }

    private struct ExternalDiscovery {
        var rootPath: String?
        var volumeUUID: String?
        var records: [PrewarmBundleRecord] = []
        var issues: [String] = []
        var isAvailable = false
    }

    // R11.32A4：同步/异步发现共用 nonisolated static 实现，这两个常量必须可
    // 从非主 actor 上下文读取（Sendable 不可变值，语义不变）。
    private nonisolated static let indexSchemaVersion = 1
    private nonisolated static let maximumIndexBytes: Int64 = 64 * 1024 * 1024

    /// R11.32A4（GPT #2）：生产单例首次访问绝不在主线程同步读索引 / 浅扫外置根 /
    /// 枚举候选 / 校验 manifest / 采样 IPSW。`shared` 初始化只组装空内存快照，
    /// 真实刷新立即投递后台（`refreshAsync`），完成后再经 `@Published` 发布。
    static let shared = PrewarmBundleManager(deferInitialRefresh: true)
    /// 最近一次索引 / 外置根 stat 签名：入队路径只在签名变化时投递后台刷新，
    /// 绝不同步 `refresh()`。
    private var lastIndexSignature: String?
    /// 入队路径触发的后台刷新是否在飞（合并多次入队，避免重复刷新）。
    private var backgroundRefreshScheduled = false

    static var isForceOfficial: Bool {
        UserDefaults.standard.bool(forKey: "ui.forceOfficialCfgutilOnly")
    }

    @Published private(set) var entries: [PrewarmBundleRecord] = []
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var isBusy = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var lastError: String?
    @Published private(set) var invalidatedBundleKeys: Set<String> = []
    /// R11.31.2（B2）：纯内存记录索引；只在 refresh / commit / remove /
    /// invalidate 时重建，render 期查询零系统调用。
    private var recordLookupIndex = PrewarmRecordLookupIndex()
    /// R11.31.10（D-04）：外置受管根状态（拔盘/同名卷/离线都明确可见）。
    @Published private(set) var externalStatus: ExternalPrewarmManagedRootState =
        .notConfigured
    /// R11.31.10（D-04）：本次刷新时从外置受管根浅扫并通过校验的外置包。
    @Published private(set) var externalPrewarmRecords: [PrewarmBundleRecord] = []
    /// R11.31.10（D-04）：外置发现过程中被拒绝/忽略的包与索引提示。
    @Published private(set) var externalDiscoveryIssues: [String] = []
    /// R11.31.10（D-04）：外置索引里存在、但当前卷不可用/目录缺失的 bundleKey。
    @Published private(set) var externalUnavailableBundleKeys: Set<String> = []
    /// R11.31.10（D-04）：一键迁移进度（0…1）与结果反馈。
    @Published private(set) var isMigratingPrewarmBundles = false
    @Published private(set) var migrationFraction: Double = 0
    @Published private(set) var migrationMessage: String = ""
    // R11.31.12：真实字节进度/速度（≤200ms 节流回 MainActor）
    @Published private(set) var migrationCopiedBytes: Int64 = 0
    @Published private(set) var migrationTotalBytes: Int64 = 0
    @Published private(set) var migrationBytesPerSecond: Double = 0
    @Published private(set) var migrationCurrentBundleName: String = ""
    @Published private(set) var migrationCompletedBundleCount: Int = 0
    @Published private(set) var migrationTotalBundleCount: Int = 0
    private var stateGeneration: UInt64 = 0
    private lazy var migrationProgressReporter = MigrationProgressReporter(
        manager: self)
    /// 最近一次外置发现结果（含离线保留的内存记录）。
    private var externalDiscovery = ExternalDiscovery()
    /// 跨机内容匹配后绑定到本机 IPSW 路径的内存别名（零磁盘热路径）。
    private var portableAliases: [String: String] = [:]
    /// 跨路径回退匹配的采样摘要缓存（只在内存表未命中时使用）。
    private var sampleDigestCache: [String: String] = [:]
    /// 测试观测：跨路径回退匹配的调用次数。渲染热路径命中内存表时恒为 0。
    private(set) var legacyMovedMatchInvocationCount = 0
    /// 供 UI 直接读取的纯内存路径集合（已排除失效记录），替代 render 期
    /// `record(forIPSWAt:)` 调用。
    @Published private(set) var indexedIPSWPaths: Set<String> = []
    @Published private(set) var queuedPrewarmPaths: [String] = []
    @Published private(set) var activePrewarmPath: String?
    @Published private(set) var activePrewarmFraction: Double = 0
    @Published private(set) var activePrewarmStartedAt: Date?
    private var activePrewarmRunID: UUID?
    @Published private(set) var prewarmErrors: [String: String] = [:]
    /// R11.32A5（Track 1）：结构化失败表，按**标准化 IPSW 路径**隔离。
    ///
    /// 与 `prewarmErrors`（兼容旧 UI 的纯文本表）并行存在：结构化表供单行、
    /// 右键与批量入口共用同一投影；固件 B 成功只清 B 自己的路径，绝不抹掉
    /// A 的失败记录。
    @Published private(set) var prewarmFailures:
        [String: PrewarmFailurePresentation] = [:]
    /// 非失败态（缓存命中 / 重复入队 / 忙等待 / 取消）单独表达。
    @Published private(set) var prewarmTaskStates:
        [String: PrewarmTaskStatePresentation] = [:]
    /// 每路径的当前请求 ID：延迟返回不得覆盖下一次请求。
    private var prewarmRequestIDs: [String: UUID] = [:]
    private var queueDrainTask: Task<Void, Never>?
    /// R11.31.8（D5）：同一 bundleKey 的旧记录验证在途去重。
    private var legacyVerificationInFlight: Set<String> = []
    /// R11.31.8（P2）：延迟后的 pending 自动重试任务（每 manager 至多一个）。
    private var pendingRetryTask: Task<Void, Never>?

    /// C（UI）读取的友好别名。
    var totalDiskBytes: Int64 { totalBytes }

    /// 预热缓存根目录（可在 Finder 中展示）。
    var storageRootURL: URL { environment.rootURL }

    // MARK: R11.31.10（D-04）双根投影（UI 只读）

    var isExternalVolumeOnline: Bool { externalStatus.isActive }

    var externalRootURL: URL? { externalStatus.activeRoot?.url }

    var externalRootDisplayPath: String? { externalStatus.activeRoot?.path }

    var externalAvailabilityText: String { externalStatus.statusText }

    var externalOfflineReason: String? { externalStatus.unavailableReason }

    /// 内置（且当前可用）的已预热数量与真实占用。
    var internalPrewarmCount: Int {
        entries.filter {
            $0.effectiveStorageLocationKind == .internalCache
        }.count
    }

    var internalPrewarmBytes: Int64 {
        entries.filter {
            $0.effectiveStorageLocationKind == .internalCache
        }.reduce(0) { $0 + max(0, $1.diskBytes) }
    }

    /// 外置受管根上真实存在且通过校验的已预热数量与真实占用。
    var externalPrewarmCount: Int { externalPrewarmRecords.count }

    var externalPrewarmBytes: Int64 {
        externalPrewarmRecords.reduce(0) { $0 + max(0, $1.diskBytes) }
    }

    /// 当前生效的写盘策略（UI 开关读它）。
    var currentExternalWritePolicy: PrewarmExternalWritePolicy {
        environment.externalWritePolicy()
    }

    /// 外置记录是否真实可读（不发起新的磁盘探测，使用刷新发布的集合）。
    func isExternalRecordUnavailable(_ record: PrewarmBundleRecord) -> Bool {
        record.isStoredOnExternalVolume
            && externalUnavailableBundleKeys.contains(record.bundleKey)
    }

    private let environment: PrewarmBundleEnvironment
    private let sleepAssertion = RestoreSleepAssertion()

    init(
        environment: PrewarmBundleEnvironment = .production(),
        deferInitialRefresh: Bool = false
    ) {
        self.environment = environment
        if deferInitialRefresh {
            // 主线程只持有内存快照（初始为空），真实刷新投递后台；
            // 这是生产 `shared` 的唯一路径（首帧/首启零同步扫盘）。
            Task { @MainActor [weak self] in
                await self?.refreshAsync()
            }
        } else {
            // 兼容显式注入 environment 的既有调用方与冻结单测：保持同步初始化语义。
            refresh()
        }
    }

    // MARK: 查询

    /// R11.31.7（A4-1）：普通 `refresh()` 纯只读。绝不删除 `.tmp-*`、绝不改写索引。
    /// 孤儿清理只允许由启动巡检（显式 EX 锁 + 条件）执行。
    ///
    /// R11.31.10（D-04）：刷新同时浅扫外置受管根，并对每个直属 `pm-*` 重新
    /// 校验 manifest / 完整性 / 结构后才合入内存索引；外置在线时读取优先，
    /// 离线时记录保留但不可路由。
    /// R11.31.13：把 loadIndex + 外置根发现 + 逐包校验整体移出主线程；
    /// 完成后由原有 `refresh()` 收口发布（保持同步版本兼容冻结单测）。
    /// R11.31.14：索引读取 + 外置扫描 + verifyQuick/allocatedBytes 全部在
    /// 后台执行；主线程只合并结果并发布。
    func refreshAsync() async {
        let startGeneration = stateGeneration
        let environmentSnapshot = environment
        let previousDiscovery = externalDiscovery
        let snapshot = await Task.detached(priority: .userInitiated) {
            Self.computeRefreshSnapshot(
                environment: environmentSnapshot,
                previousDiscovery: previousDiscovery)
        }.value
        guard stateGeneration == startGeneration else { return }
        externalStatus = snapshot.status
        externalDiscovery = snapshot.discovery
        publish(
            indexRecords: snapshot.records,
            discovery: snapshot.discovery,
            loadError: snapshot.loadError)
    }

    func refresh() {
        let indexRecords: [PrewarmBundleRecord]
        var loadError: String?
        do {
            indexRecords = try loadIndex()
        } catch {
            indexRecords = []
            loadError = "读取预热缓存索引失败：\(error.localizedDescription)"
        }
        let discovery = discoverExternalRoot()
        publish(
            indexRecords: indexRecords,
            discovery: discovery,
            loadError: loadError)
    }

    /// R11.32A4：入队路径唯一允许的刷新动作——索引 stat 签名变化时**投递**一次
    /// 后台刷新并立即返回；主线程同步阶段不读索引、不浅扫外置根、不校验 manifest。
    private func refreshInBackgroundIfIndexChanged() {
        let signature = Self.indexSignature(
            rootURL: environment.rootURL,
            indexFileName: environment.indexFileName)
        guard signature != lastIndexSignature,
              !backgroundRefreshScheduled else { return }
        backgroundRefreshScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshAsync()
            self.backgroundRefreshScheduled = false
        }
    }

    private nonisolated static func indexSignature(
        rootURL: URL,
        indexFileName: String
    ) -> String {
        let indexURL = rootURL.appendingPathComponent(indexFileName)
        var info = stat()
        guard lstat(indexURL.path, &info) == 0 else {
            return "missing:\(errno)"
        }
        return "\(info.st_size):\(info.st_ino):"
            + "\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
    }

    private struct RefreshSnapshot {
        var records: [PrewarmBundleRecord]
        var discovery: ExternalDiscovery
        var loadError: String?
        var status: ExternalPrewarmManagedRootState
    }

    /// R11.31.15：同步/异步刷新共用的索引读取门禁（ENOENT→[]、拒绝符号链接、
    /// 64MiB 上限、schemaVersion、字段合法性）。
    private nonisolated static func loadIndexRecords(
        environment: PrewarmBundleEnvironment
    ) throws -> [PrewarmBundleRecord] {
        let indexURL = environment.rootURL.appendingPathComponent(
            environment.indexFileName)
        var info = stat()
        guard lstat(indexURL.path, &info) == 0 else {
            if errno == ENOENT { return [] }
            throw PrewarmBundleError.indexReadFailed(
                "无法访问索引（errno \(errno)）")
        }
        let type = info.st_mode & S_IFMT
        if type == S_IFLNK {
            throw PrewarmBundleError.indexReadFailed("索引是符号链接")
        }
        guard type == S_IFREG,
              Int64(info.st_size) <= PrewarmBundleManager.maximumIndexBytes else {
            throw PrewarmBundleError.indexReadFailed("索引类型或体积异常")
        }
        let data = try Data(contentsOf: indexURL)
        let file = try JSONDecoder().decode(IndexFile.self, from: data)
        guard file.schemaVersion == PrewarmBundleManager.indexSchemaVersion else {
            throw PrewarmBundleError.indexReadFailed(
                "索引版本不受支持：\(file.schemaVersion)")
        }
        var seen = Set<String>()
        return file.records.filter { record in
            PrewarmIntegrityChecker.isValidBundleKey(record.bundleKey)
                && !record.ipswPath.isEmpty && record.ipswSize > 0
                && record.ipswSHA256.count == 64
                && record.buildManifestSHA256.count == 64
                && seen.insert(record.bundleKey).inserted
        }
    }

    private nonisolated static func computeRefreshSnapshot(
        environment: PrewarmBundleEnvironment,
        previousDiscovery: ExternalDiscovery
    ) -> RefreshSnapshot {
        let records: [PrewarmBundleRecord]
        var loadError: String?
        do {
            records = try Self.loadIndexRecords(environment: environment)
        } catch {
            records = []
            loadError = "读取预热缓存索引失败：\(error.localizedDescription)"
        }
        let state = environment.externalRootStateProvider()
        // R11.32A4：与同步 `refresh()` 共用同一发现实现（含外置索引恢复），
        // 保证「同步版 :1366 / 异步版 :1193-1213」发现结果完全等价。
        let discovery = Self.computeExternalDiscovery(
            state: state,
            previousRecords: previousDiscovery.records,
            environment: environment)
        return RefreshSnapshot(
            records: records, discovery: discovery,
            loadError: loadError, status: state)
    }

    /// 记录表变化的唯一收口：同步 entries/totalBytes/纯内存索引，并合并当前
    /// 外置发现结果（外置优先、同一 bundleKey 不重复）。
    private func applyRecords(_ records: [PrewarmBundleRecord]) {
        publish(
            indexRecords: records,
            discovery: externalDiscovery,
            loadError: nil)
    }

    private func publish(
        indexRecords: [PrewarmBundleRecord],
        discovery: ExternalDiscovery,
        loadError: String?
    ) {
        stateGeneration &+= 1
        externalDiscovery = discovery
        externalPrewarmRecords = discovery.records
        externalDiscoveryIssues = discovery.issues
        var externalKeys = Set(discovery.records.map(\.bundleKey))
        var unavailableExternalKeys: Set<String> = []
        for record in indexRecords
        where record.effectiveStorageLocationKind == .externalVolume {
            if !discovery.isAvailable || !externalKeys.contains(record.bundleKey) {
                unavailableExternalKeys.insert(record.bundleKey)
            }
        }
        for record in discovery.records {
            externalKeys.insert(record.bundleKey)
        }
        externalUnavailableBundleKeys = unavailableExternalKeys

        var merged = indexRecords
        let indexKeys = Set(indexRecords.map(\.bundleKey))
        // 外置在线且已校验的同键包：用最新校验结论刷新索引里的外置记录。
        for index in merged.indices {
            let record = merged[index]
            guard record.effectiveStorageLocationKind == .externalVolume,
                  let fresh = discovery.records.first(where: {
                      $0.bundleKey == record.bundleKey
                  }) else { continue }
            var updated = record
            updated.diskBytes = fresh.diskBytes
            updated.directoryRestoreVerified = fresh.directoryRestoreVerified
            updated.directoryRestoreRejectionReason =
                fresh.directoryRestoreRejectionReason
            if let managedRoot = fresh.managedRoot {
                updated.managedRoot = managedRoot
            }
            merged[index] = updated
        }
        for record in discovery.records
        where !indexKeys.contains(record.bundleKey) {
            merged.append(record)
        }
        entries = Self.sortedRecords(merged)
        totalBytes = Self.totalBytes(of: entries)
        syncRecordLookupIndex()
        let liveKeys = Set(entries.map(\.bundleKey))
        portableAliases = portableAliases.filter {
            liveKeys.contains($0.value)
        }
        lastError = loadError
        // R11.32A4：发布即记录索引 stat 签名基线；入队路径据此判断是否需要
        // 投递一次后台刷新（零同步读索引）。
        lastIndexSignature = Self.indexSignature(
            rootURL: environment.rootURL,
            indexFileName: environment.indexFileName)
    }

    private func withStoreLock<T>(
        mode: PrewarmLockMode,
        _ body: () throws -> T
    ) throws -> T {
        let handle = try PrewarmFileLock.acquire(
            at: PrewarmLockFiles.storeLockURL(rootURL: environment.rootURL),
            mode: mode)
        defer { handle.release() }
        return try body()
    }

    private func busyOrUnavailableMessage(for error: Error) -> String {
        if let lockError = error as? PrewarmLockError {
            return lockError.localizedDescription
        }
        return error.localizedDescription
    }

    /// R11.31.2（B2）：把记录表与失效集合同步进纯内存索引。
    private func syncRecordLookupIndex() {
        recordLookupIndex.rebuild(
            records: entries,
            invalidatedBundleKeys: invalidatedBundleKeys)
        let paths = recordLookupIndex.indexedIPSWPaths
        if paths != indexedIPSWPaths {
            indexedIPSWPaths = paths
        }
    }

    // MARK: - R11.31.10（D-04）外置受管根发现 / 索引

    /// 只读解析外置受管根并浅扫其直属 `pm-*`。绝不写盘、绝不信任陌生
    /// `index.json` 中的路径；每个包都必须重新通过 manifest + 完整性 + 结构校验。
    ///
    /// R11.32A4：同步版与异步版**共用同一实现** `computeExternalDiscovery`，
    /// 统一了外置索引的可携带路径恢复语义（此前异步版漏掉索引恢复，导致
    /// 「重启/换机后同步 refresh 能看到、refreshAsync 看不到」的发现分叉）。
    private func discoverExternalRoot() -> ExternalDiscovery {
        let state = environment.externalRootStateProvider()
        if externalStatus != state {
            externalStatus = state
        }
        return Self.computeExternalDiscovery(
            state: state,
            previousRecords: externalDiscovery.records,
            environment: environment)
    }

    /// 同步 / 异步刷新共用的外置受管根发现（等价性由同一实现保证）。
    private nonisolated static func computeExternalDiscovery(
        state: ExternalPrewarmManagedRootState,
        previousRecords: [PrewarmBundleRecord],
        environment: PrewarmBundleEnvironment
    ) -> ExternalDiscovery {
        switch state {
        case .notConfigured:
            return ExternalDiscovery()
        case .unavailable(let reason):
            var discovery = ExternalDiscovery()
            discovery.issues = [reason]
            // 卷离线：保留上次在线发现的外置记录用于展示，但明确不可路由。
            discovery.records = previousRecords
            discovery.isAvailable = false
            return discovery
        case .active(let root, let descriptor):
            return scanExternalRoot(
                root: root,
                descriptor: descriptor,
                environment: environment)
        }
    }

    private nonisolated static func scanExternalRoot(
        root: ExternalPrewarmRoot,
        descriptor: PrewarmManagedRootDescriptor,
        environment: PrewarmBundleEnvironment
    ) -> ExternalDiscovery {
        var discovery = ExternalDiscovery()
        discovery.rootPath = root.path
        discovery.volumeUUID = descriptor.volumeUUID
        discovery.isAvailable = true
        guard PrewarmPaths.isRealDirectory(root.url) else {
            discovery.issues.append("外置受管根目录不可用。")
            discovery.isAvailable = false
            return discovery
        }
        let uid = environment.currentUID()
        let names = (try? FileManager.default.contentsOfDirectory(
            atPath: root.path)) ?? []
        for name in names.sorted()
        where PrewarmIntegrityChecker.isValidBundleKey(name) {
            let bundleURL = root.url.appendingPathComponent(
                name, isDirectory: true)
            if let record = externallyValidatedRecord(
                at: bundleURL,
                bundleKey: name,
                descriptor: descriptor,
                uid: uid) {
                discovery.records.append(record)
            } else {
                discovery.issues.append("外置缓存校验未通过，已拒绝复用：\(name)")
            }
        }
        // 外置索引只作为加速提示：卷 UUID 必须一致，记录仍要重新校验；
        // 卷 UUID + 相对路径允许跨目录/跨机可携带恢复。
        if let index = loadExternalIndexFile(
            root: root.url,
            environment: environment,
            descriptor: descriptor,
            discoveryInout: &discovery) {
            let known = Set(discovery.records.map(\.bundleKey))
            for record in index.records
            where PrewarmIntegrityChecker.isValidBundleKey(record.bundleKey)
                && !known.contains(record.bundleKey) {
                guard let bundleURL = externalBundleURL(
                    for: record,
                    currentRoot: root,
                    currentDescriptor: descriptor) else { continue }
                if let validated = externallyValidatedRecord(
                    at: bundleURL,
                    bundleKey: record.bundleKey,
                    descriptor: descriptor,
                    uid: uid) {
                    discovery.records.append(validated)
                }
            }
        }
        return discovery
    }

    /// 只读校验核心（可离开 MainActor 执行于迁移/发现的后台任务）。
    private nonisolated static func externallyValidatedRecord(
        at bundleURL: URL,
        bundleKey: String,
        descriptor: PrewarmManagedRootDescriptor,
        uid: UInt32
    ) -> PrewarmBundleRecord? {
        var info = stat()
        guard lstat(bundleURL.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == uid else {
            return nil
        }
        guard let manifest = PrewarmIntegrityChecker.loadManifest(
            from: bundleURL),
            manifest.schemaVersion
                == PrewarmIntegrityChecker.manifestSchemaVersion,
            manifest.bundleKey == bundleKey,
            manifest.sourceIPSPSize > 0,
            manifest.sourceIPSWSHA256.count == 64,
            manifest.buildManifestSHA256.count == 64 else {
            return nil
        }
        let version = PrewarmCompatibility.productVersion(
            fromIPSWFileName: URL(
                fileURLWithPath: manifest.sourceIPSWPath).lastPathComponent)
        guard PrewarmCompatibility.cachePreparationStatus(
            productVersion: version).allowsCachePreparation else {
            return nil
        }
        var record = record(from: manifest)
        record.storageLocationKind = .externalVolume
        record.managedRoot = descriptor
        guard PrewarmIntegrityChecker.verifyQuick(
            bundleURL: bundleURL,
            record: record).isValid else {
            return nil
        }
        let validation = PrewarmDirectoryRestoreValidator.validate(
            bundleURL: bundleURL, productVersion: version)
        record.directoryRestoreVerified = validation.isValid
        record.directoryRestoreRejectionReason = validation.rejectionCode
        record.diskBytes = (try? PrewarmIntegrityChecker.allocatedBytesOfBundle(
            at: bundleURL)) ?? record.diskBytes
        return record
    }

    /// 外置记录 → 当前挂载下的真实目录。只用「卷 UUID + 相对路径」，绝不用
    /// 另一台主机留下的绝对路径。（R11.32A4：同步/异步发现共用，故为 nonisolated）
    private nonisolated static func externalBundleURL(
        for record: PrewarmBundleRecord,
        currentRoot: ExternalPrewarmRoot,
        currentDescriptor: PrewarmManagedRootDescriptor
    ) -> URL? {
        guard let managedRoot = record.managedRoot,
              managedRoot.volumeUUID == currentDescriptor.volumeUUID else {
            return nil
        }
        if managedRoot.relativePath == currentDescriptor.relativePath {
            return currentRoot.url.appendingPathComponent(
                record.bundleKey, isDirectory: true)
        }
        let rootURL = ExternalPrewarmManagedRootResolver.portableRootURL(
            descriptor: managedRoot,
            volumeMountPoint: currentRoot.mountPoint)
        return rootURL.appendingPathComponent(
            record.bundleKey, isDirectory: true)
    }

    private func loadExternalIndex(
        root: URL,
        descriptor: PrewarmManagedRootDescriptor,
        discoveryInout discovery: inout ExternalDiscovery
    ) -> ExternalIndexFile? {
        Self.loadExternalIndexFile(
            root: root,
            environment: environment,
            descriptor: descriptor,
            discoveryInout: &discovery)
    }

    /// R11.32A4：只读外置索引文件（同步/异步发现共用，可离开 MainActor）。
    private nonisolated static func loadExternalIndexFile(
        root: URL,
        environment: PrewarmBundleEnvironment,
        descriptor: PrewarmManagedRootDescriptor,
        discoveryInout discovery: inout ExternalDiscovery
    ) -> ExternalIndexFile? {
        let indexURL = root.appendingPathComponent(environment.indexFileName)
        var info = stat()
        guard lstat(indexURL.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              Int64(info.st_size) <= Self.maximumIndexBytes else {
            return nil
        }
        guard let data = try? Data(contentsOf: indexURL),
              let file = try? JSONDecoder().decode(
                ExternalIndexFile.self, from: data),
              file.schemaVersion == Self.indexSchemaVersion else {
            discovery.issues.append("外置索引不可读或版本不符，已忽略。")
            return nil
        }
        guard file.volumeUUID == descriptor.volumeUUID else {
            discovery.issues.append("外置索引卷身份不一致，已忽略（同名卷已拒绝）。")
            return nil
        }
        return file
    }

    private func writeExternalIndex(
        _ records: [PrewarmBundleRecord],
        root: URL,
        descriptor: PrewarmManagedRootDescriptor
    ) throws {
        let file = ExternalIndexFile(
            schemaVersion: Self.indexSchemaVersion,
            volumeUUID: descriptor.volumeUUID,
            managedRootRelativePath: descriptor.relativePath,
            records: records)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(file)
        let indexURL = root.appendingPathComponent(environment.indexFileName)
        try data.write(to: indexURL, options: .atomic)
    }

    private func updateExternalIndex(
        root: URL,
        descriptor: PrewarmManagedRootDescriptor,
        upsert record: PrewarmBundleRecord? = nil,
        removeBundleKey: String? = nil
    ) throws {
        let indexURL = root.appendingPathComponent(environment.indexFileName)
        var records: [PrewarmBundleRecord] = []
        var info = stat()
        if lstat(indexURL.path, &info) == 0,
           let data = try? Data(contentsOf: indexURL),
           let file = try? JSONDecoder().decode(
            ExternalIndexFile.self, from: data),
           file.schemaVersion == Self.indexSchemaVersion,
           file.volumeUUID == descriptor.volumeUUID {
            records = file.records
        }
        if let removeBundleKey {
            records.removeAll { $0.bundleKey == removeBundleKey }
        }
        if let record {
            records.removeAll { $0.bundleKey == record.bundleKey }
            records.append(record)
        }
        try writeExternalIndex(
            Self.sortedRecords(records),
            root: root,
            descriptor: descriptor)
    }

    /// 当前外置受管根的可用状态（每次从注入 provider 读取，绝不缓存过期卷）。
    private func externalStateNow() -> ExternalPrewarmManagedRootState {
        environment.externalRootStateProvider()
    }

    /// 当前在线外置根（没有则 nil）。
    private func activeExternalRoot() -> (
        root: ExternalPrewarmRoot,
        descriptor: PrewarmManagedRootDescriptor
    )? {
        guard case .active(let root, let descriptor) = externalStateNow() else {
            return nil
        }
        return (root: root, descriptor: descriptor)
    }

    /// 给定 IPSW 的已预热缓存目录（用于在 Finder 中显示）；未预热时返回 nil。
    func invalidate(bundleKey: String, reason: String) {
        guard PrewarmIntegrityChecker.isValidBundleKey(bundleKey) else { return }
        invalidatedBundleKeys.insert(bundleKey)
        recordLookupIndex.invalidate(bundleKey: bundleKey)
        publishIndexedPathsIfNeeded()
        lastError = "预热缓存已标记失效（\(reason)）：\(bundleKey)"
    }

    private func publishIndexedPathsIfNeeded() {
        let paths = recordLookupIndex.indexedIPSWPaths
        if paths != indexedIPSWPaths {
            indexedIPSWPaths = paths
        }
    }

    /// P1-3: crash leftovers `.tmp-*` are never publishable bundles. Cleanup
    /// runs off the main actor and skips a live worker's registered temp.
    /// R11.31.10（D-04）：外置受管根上的 `.tmp-*` / `.tmp-migrate-*` 同样清理。
    private var cleanupScheduled = false
    private func scheduleOrphanTempCleanup() {
        guard !cleanupScheduled else { return }
        cleanupScheduled = true
        let roots = cleanupRoots()
        let uid = environment.currentUID()
        let environment = self.environment
        Task.detached(priority: .utility) {
            for root in roots {
                Self.cleanupOrphanTempRoot(
                    root, uid: uid, environment: environment)
            }
            await MainActor.run { [weak self] in self?.cleanupScheduled = false }
        }
    }

    private func cleanupRoots() -> [URL] {
        var roots: [URL] = [environment.rootURL]
        if let external = activeExternalRoot() {
            let internalPath = environment.rootURL.standardizedFileURL.path
            if external.root.url.standardizedFileURL.path != internalPath {
                roots.append(external.root.url)
            }
        }
        return roots
    }

    private nonisolated static func cleanupOrphanTempRoot(
        _ root: URL, uid: UInt32, environment: PrewarmBundleEnvironment
    ) {
        // R11.31.7（A3-3）：删除/清理必须持跨进程排他锁；拿不到就整体跳过。
        guard let lock = try? PrewarmFileLock.acquire(
            at: PrewarmLockFiles.storeLockURL(rootURL: root),
            mode: .exclusive) else { return }
        defer { lock.release() }
        guard PrewarmPaths.isRealDirectory(root),
              let names = try? FileManager.default.contentsOfDirectory(
                atPath: root.path) else { return }
        for name in names where name.hasPrefix(".tmp-") {
            guard !PrewarmTempRegistry.shared.isActive(name) else { continue }
            let url = root.appendingPathComponent(name, isDirectory: true)
            var info = stat()
            guard lstat(url.path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == uid else { continue }
            _ = try? environment.removeTree(
                url, UInt64(info.st_dev), UInt64(info.st_ino))
        }
    }

    /// Test seam; production refresh schedules the same work in the background.
    func cleanupOrphanTempDirectoriesForTesting() async {
        let roots = cleanupRoots()
        let uid = environment.currentUID()
        let environment = self.environment
        await Task.detached(priority: .utility) {
            for root in roots {
                Self.cleanupOrphanTempRoot(
                    root, uid: uid, environment: environment)
            }
        }.value
    }

    /// R11.31.2（B2）：查询入口。
    ///
    /// 主路径是 O(1) 纯内存索引（零系统调用）：渲染热路径查询的路径都来自
    /// 固件库条目，必命中。仅当未命中（移动/改名后的 IPSW、未预热文件）时
    /// 才回退到旧实现的跨路径匹配语义（`lstat` + 大小 + 采样摘要），保证
    /// `record(forIPSWAt:)` 对外行为与 R11.31.1 完全一致。
    func record(forIPSWAt url: URL) -> PrewarmBundleRecord? {
        if let record = recordLookupIndex.record(forIPSWAt: url) {
            return record
        }
        if let record = legacyMovedMatch(forIPSWAt: url) {
            bindPortableAlias(for: url, record: record)
            return record
        }
        return nil
    }

    /// R11.31.10（D-04）：跨机外置包的内容身份匹配。只检查已通过校验的外置
    /// 记录（大小 + manifest 采样摘要），命中后把本机路径绑定到内存别名，
    /// 后续路由/渲染零磁盘探测。没有外置记录时立即返回 nil。
    private func portableExternalMatch(
        forIPSWAt url: URL
    ) -> PrewarmBundleRecord? {
        let externalRecords = entries.filter {
            $0.isStoredOnExternalVolume
                && !externalUnavailableBundleKeys.contains($0.bundleKey)
        }
        guard !externalRecords.isEmpty else { return nil }
        let target = Self.canonicalPath(url.standardizedFileURL.path)
        if let key = portableAliases[target],
           let record = entries.first(where: { $0.bundleKey == key }) {
            return record
        }
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0 else { return nil }
        let size = Int64(info.st_size)
        let mtime = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000
            + Int64(info.st_mtimespec.tv_nsec)
        guard let sample = sampleDigest(
            for: url, key: "\(target)|\(size)|\(mtime)") else {
            return nil
        }
        for record in externalRecords where record.ipswSize == size {
            guard let bundle = bundleURL(forBundleKey: record.bundleKey),
                  let manifest = PrewarmIntegrityChecker.loadManifest(
                    from: bundle),
                  manifest.sourceIPSWSampleDigest == sample else { continue }
            bindPortableAlias(for: url, record: record)
            return record
        }
        return nil
    }

    private func bindPortableAlias(
        for url: URL,
        record: PrewarmBundleRecord
    ) {
        guard record.isStoredOnExternalVolume else { return }
        portableAliases[
            Self.canonicalPath(url.standardizedFileURL.path)
        ] = record.bundleKey
    }

    /// 内存索引 + 本次会话的便携别名（绝不发起磁盘探测）。
    private func lookupRecord(forIPSWAt url: URL) -> PrewarmBundleRecord? {
        if let record = recordLookupIndex.record(forIPSWAt: url) {
            return record
        }
        let target = Self.canonicalPath(url.standardizedFileURL.path)
        if let key = portableAliases[target],
           let record = entries.first(where: { $0.bundleKey == key }) {
            return record
        }
        return nil
    }

    /// 旧实现（R11.31.1 及以前）的跨路径匹配：先按「路径全等 + 大小」快查，
    /// 再按「大小 + BuildManifest 采样摘要」匹配移动/改名后的同一份 IPSW。
    /// 只在内存索引未命中时调用，渲染热路径不会进入这里。
    private func legacyMovedMatch(forIPSWAt url: URL) -> PrewarmBundleRecord? {
        legacyMovedMatchInvocationCount += 1
        let target = Self.canonicalPath(url.standardizedFileURL.path)
        var currentInfo = stat()
        var currentSize: Int64?
        var mtime: Int64 = 0
        if lstat(url.path, &currentInfo) == 0,
           (currentInfo.st_mode & S_IFMT) == S_IFREG {
            currentSize = Int64(max(0, currentInfo.st_size))
            mtime = Int64(currentInfo.st_mtimespec.tv_sec) * 1_000_000_000
                + Int64(currentInfo.st_mtimespec.tv_nsec)
        }
        // Fast path: exact path + size, pure in-memory; never read the IPSW.
        for record in entries {
            guard PrewarmIntegrityChecker.isValidBundleKey(record.bundleKey),
                  !invalidatedBundleKeys.contains(record.bundleKey),
                  Self.canonicalPath(record.ipswPath) == target,
                  currentSize.map({ $0 == record.ipswSize }) == true,
                  bundleURL(forBundleKey: record.bundleKey) != nil else { continue }
            return record
        }
        let pathCandidates = entries.filter { record in
            PrewarmIntegrityChecker.isValidBundleKey(record.bundleKey)
                && !invalidatedBundleKeys.contains(record.bundleKey)
                && currentSize.map { size in size == record.ipswSize } == true
        }
        guard !pathCandidates.isEmpty,
              let sample = sampleDigest(
                for: url, key: "\(target)|\(currentSize ?? -1)|\(mtime)")
        else { return nil }
        for record in pathCandidates {
            guard let bundleURL = bundleURL(forBundleKey: record.bundleKey),
                  let manifest = PrewarmIntegrityChecker.loadManifest(from: bundleURL),
                  manifest.sourceIPSWSampleDigest == sample else { continue }
            return record
        }
        return nil
    }

    private func sampleDigest(for url: URL, key: String) -> String? {
        if let cached = sampleDigestCache[key] { return cached }
        guard let digest = IPSWSampleDigest.digest(of: url) else { return nil }
        sampleDigestCache[key] = digest
        return digest
    }

    func bundlePath(forIPSWAt url: URL) -> String? {
        guard let record = record(forIPSWAt: url),
              let bundleURL = bundleURL(forBundleKey: record.bundleKey) else {
            return nil
        }
        return bundleURL.path
    }

    /// 给定缓存键的缓存目录（用于列表行的“在 Finder 中显示”）；不存在时返回 nil。
    /// R11.31.10（D-04）：外置受管根在线时优先返回外置目录；离线时无缝退回
    /// 内置同键目录（若有）。任一目录都不是符号链接。
    func bundleURL(forBundleKey bundleKey: String) -> URL? {
        guard PrewarmIntegrityChecker.isValidBundleKey(bundleKey) else {
            return nil
        }
        if let external = activeExternalRoot(),
           externalPrewarmRecords.contains(where: {
               $0.bundleKey == bundleKey
           }) {
            // 只有本次刷新真正通过 manifest/完整性/结构校验的外置包才可读取；
            // 陌生 index.json 或损坏目录绝不作为读路径。
            let externalURL = external.root.url.appendingPathComponent(
                bundleKey, isDirectory: true)
            if PrewarmPaths.isRealDirectory(externalURL) {
                return externalURL
            }
        }
        let internalURL = environment.rootURL.appendingPathComponent(
            bundleKey,
            isDirectory: true)
        guard PrewarmPaths.isRealDirectory(internalURL) else { return nil }
        return internalURL
    }

    // MARK: 资格判断

    /// 只接受真实存在、普通文件（或指向普通文件的符号链接）、且文件名形如
    /// `UniversalMac_*.ipsw` 的 Apple 芯片固件；明确拒绝 Configurator 的
    /// `restore_bundle_*` 临时目录。
    func reportRoutingFallback(_ message: String) {
        lastError = message
    }

    func prewarmEligibility(for ipswURL: URL) -> PrewarmEligibility {
        guard ipswURL.isFileURL, ipswURL.path.hasPrefix("/") else {
            return .missing
        }
        let components = ipswURL.standardizedFileURL.pathComponents
        if components.contains(where: { $0.hasPrefix("restore_bundle_") }) {
            return .configuredRestoreBundle
        }
        var info = stat()
        guard ipswURL.path.withCString({ lstat($0, &info) }) == 0 else {
            return .missing
        }
        let type = info.st_mode & S_IFMT
        var size = Int64(max(0, info.st_size))
        if type == S_IFLNK {
            let resolved = ipswURL.resolvingSymlinksInPath()
            var targetInfo = stat()
            guard resolved.path.withCString({ stat($0, &targetInfo) }) == 0 else {
                return .missing
            }
            guard (targetInfo.st_mode & S_IFMT) == S_IFREG else {
                return .notRegularFile
            }
            size = Int64(max(0, targetInfo.st_size))
        } else {
            guard type == S_IFREG else { return .notRegularFile }
        }
        guard size > 0 else { return .notRegularFile }
        let name = ipswURL.lastPathComponent
        guard name.hasPrefix("UniversalMac_"),
              name.lowercased().hasSuffix(".ipsw") else {
            return .notUniversalMacIPSW
        }
        let version = PrewarmCompatibility.productVersion(
            fromIPSWFileName: name)
        // R11.31.7：缓存准备资格与目录恢复资格分离；12/13/14 允许建缓存，
        // 能否走目录恢复由 `directoryRestoreStatus` + 客观结构校验决定。
        guard PrewarmCompatibility.cachePreparationStatus(
            productVersion: version).allowsCachePreparation else {
            return .versionUnsupported
        }
        return .eligible
    }

    func canPrewarm(ipswURL: URL) -> Bool {
        prewarmEligibility(for: ipswURL) == .eligible
    }

    // MARK: - R11.31.10（D-04）写盘目标选择

    private enum PrewarmWriteDestination {
        case internalCache(rootURL: URL)
        case externalVolume(
            root: ExternalPrewarmRoot,
            descriptor: PrewarmManagedRootDescriptor)
        case refused(reason: String)

        var rootURL: URL {
            switch self {
            case .internalCache(let rootURL):
                return rootURL
            case .externalVolume(let root, _):
                return root.url
            case .refused:
                preconditionFailure("refused destination has no root URL")
            }
        }

        var isExternal: Bool {
            if case .externalVolume = self { return true }
            return false
        }

        var descriptor: PrewarmManagedRootDescriptor? {
            if case .externalVolume(_, let descriptor) = self {
                return descriptor
            }
            return nil
        }
    }

    /// 新增预热的写盘目标：
    /// - 默认 `.internalDefault`：维持既有内置根行为；
    /// - `.externalNewOnly` 且外置在线：直接写外置受管根；
    /// - 用户选择外置但卷离线：fail-closed 拒绝，绝不静默占满内置 SSD。
    private func resolveWriteDestination() -> PrewarmWriteDestination {
        guard environment.externalWritePolicy() == .externalNewOnly else {
            return .internalCache(rootURL: environment.rootURL)
        }
        switch environment.externalRootStateProvider() {
        case .active(let root, let descriptor):
            guard PrewarmPaths.isRealDirectory(root.url) else {
                return .refused(
                    reason: "外置预热盘目录不可用，已拒绝写入；请重新连接外置盘或切回内置。")
            }
            return .externalVolume(root: root, descriptor: descriptor)
        case .notConfigured:
            return .internalCache(rootURL: environment.rootURL)
        case .unavailable(let reason):
            return .refused(
                reason: "外置预热盘不可用：\(reason) 已拒绝写入并保留内置空间；请重新连接外置盘或切回内置。")
        }
    }

    // MARK: 预热

    /// 预热单个 IPSW。成功返回记录；失败返回 nil，并把可展示的原因写入
    /// `lastError`。缓存命中（同路径/大小/采样摘要且清单一致）时不会重新解包。
    // MARK: - R11.8 serial prewarm queue

    /// Queue-compatible entry. Multiple compatible M-series IPSWs are unpacked
    /// one at a time on a single main-actor queue; never concurrently.
    @discardableResult
    func enqueuePrewarm(ipswURL: URL) -> PrewarmEnqueueDecision {
        let path = ipswURL.standardizedFileURL.path
        if Self.isForceOfficial {
            let reason = "已启用强制官方 cfgutil，已跳过预热。"
            lastError = reason
            let requestID = beginPrewarmRequest(forIPSWPath: path)
            setPrewarmTaskState(
                .skipped(reason: reason),
                forIPSWPath: path,
                requestID: requestID)
            return .skipped(reason: reason)
        }
        if queuedPrewarmPaths.contains(path) || activePrewarmPath == path {
            // 重复入队单独表达，不写失败表。
            let requestID = prewarmRequestIDs[path]
                ?? beginPrewarmRequest(forIPSWPath: path)
            setPrewarmTaskState(
                .queued, forIPSWPath: path, requestID: requestID)
            return .skipped(reason: "已在预热队列中")
        }
        let eligibility = prewarmEligibility(for: ipswURL)
        if eligibility != .eligible {
            let reason = Self.message(for: eligibility)
            lastError = reason
            let requestID = beginPrewarmRequest(forIPSWPath: path)
            let presentation = PrewarmFailureProjection.genericFailure(
                kind: PrewarmFailureProjection.eligibilityKind(for: eligibility),
                stage: .eligibility,
                summaryText: reason,
                ipswURL: ipswURL,
                requestID: requestID)
            publishPrewarmFailure(presentation, forIPSWPath: path)
            return .skipped(reason: reason)
        }
        // 纯内存/轻量检查：命中已有记录或「大小+采样」候选时同步返回，
        // **绝不**在入队路径做整包 SHA-256，也绝不 ditto。
        // R11.32A4：入队路径**禁止**同步 `refresh()`（同步读索引 / 浅扫外置根 /
        // 枚举候选 / manifest 校验与 IPSW 采样）。内存快照即权威来源；只有索引
        // stat 签名变化时才投递一次后台刷新，本次判断仍用现有内存快照。
        refreshInBackgroundIfIndexChanged()
        if let record = indexedRecord(forIPSWAt: ipswURL) {
            let requestID = beginPrewarmRequest(forIPSWPath: path)
            setPrewarmTaskState(
                .cacheHit(bundleKey: record.bundleKey),
                forIPSWPath: path,
                requestID: requestID)
            clearPrewarmFailure(forIPSWPath: path, requestID: requestID)
            return .alreadyPrewarmed(bundleKey: record.bundleKey)
        }
        if let candidate = aliasCandidate(for: ipswURL) {
            let requestID = beginPrewarmRequest(forIPSWPath: path)
            setPrewarmTaskState(
                .queued, forIPSWPath: path, requestID: requestID)
            startAliasVerification(candidate: candidate, ipswURL: ipswURL)
            return .queuedForAliasVerification(
                candidateBundleKey: candidate.bundleKey)
        }
        queuedPrewarmPaths.append(path)
        let requestID = beginPrewarmRequest(forIPSWPath: path)
        setPrewarmTaskState(.queued, forIPSWPath: path, requestID: requestID)
        persistPendingEnqueue(ipswURL: ipswURL)
        drainPrewarmQueueIfNeeded()
        return .queued
    }

    /// 「大小 + 采样」候选：只读采样，不做整包哈希。命中后由后台核验
    /// BuildManifest + 整包 SHA-256 并绑定别名（0 次 ditto）。
    private func aliasCandidate(for ipswURL: URL) -> PrewarmBundleRecord? {
        var info = stat()
        guard lstat(ipswURL.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0 else { return nil }
        let size = Int64(info.st_size)
        let canonical = PrewarmRecordLookupIndex.canonicalPath(
            ipswURL.standardizedFileURL.path)
        let key = "\(canonical)|\(size)"
        let sample: String
        if let cached = sampleDigestCache[key] {
            sample = cached
        } else {
            guard let digest = IPSWSampleDigest.digest(of: ipswURL) else {
                return nil
            }
            sampleDigestCache[key] = digest
            sample = digest
        }
        for record in entries {
            guard PrewarmIntegrityChecker.isValidBundleKey(record.bundleKey),
                  !invalidatedBundleKeys.contains(record.bundleKey),
                  record.ipswSize == size,
                  let bundle = bundleURL(forBundleKey: record.bundleKey),
                  let manifest = PrewarmIntegrityChecker.loadManifest(
                    from: bundle),
                  manifest.sourceIPSWSampleDigest == sample else { continue }
            return record
        }
        return nil
    }

    /// 入队时把 pending 意图持久化（崩溃后启动巡检可对账/自动重试一次）。
    private func persistPendingEnqueue(ipswURL: URL) {
        var info = stat()
        guard lstat(ipswURL.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else { return }
        let path = ipswURL.standardizedFileURL.path
        let size = Int64(max(0, info.st_size))
        let sample = IPSWSampleDigest.digest(of: ipswURL) ?? ""
        let entry = PrewarmPendingEntry(
            path: path,
            sourceSize: size,
            sampleDigest: sample,
            generation: UUID().uuidString,
            state: "pending",
            autoAttempts: 0,
            userCancelled: false)
        let journal = PrewarmPendingJournal(
            rootURL: environment.rootURL,
            fsyncObserver: environment.fsyncObserver)
        do {
            try journal.upsert(entry)
        } catch {
            lastError = "pending 记录写入失败：\(error.localizedDescription)"
        }
    }

    private func removePendingEntry(ipswPath: String) {
        let journal = PrewarmPendingJournal(
            rootURL: environment.rootURL,
            fsyncObserver: environment.fsyncObserver)
        try? journal.remove(path: ipswPath)
    }

    // MARK: - R11.32A5（Track 1）结构化失败与请求代次

    /// 开始一次新请求：为路径分配新 requestID，并把旧失败标记为 stale。
    ///
    /// 语义：延迟返回（旧请求）只要 requestID 不再等于当前值，就**不得**写入
    /// 失败表/任务态，绝不覆盖用户刚发起的新一次预热。
    @discardableResult
    func beginPrewarmRequest(forIPSWPath path: String) -> UUID {
        let id = UUID()
        prewarmRequestIDs[path] = id
        if let previous = prewarmFailures[path] {
            prewarmFailures[path] = previous.markingFresh(false)
        }
        prewarmErrors[path] = nil
        return id
    }

    /// 该 requestID 是否仍是该路径的当前请求。
    func isCurrentPrewarmRequest(
        _ requestID: UUID,
        forIPSWPath path: String
    ) -> Bool {
        prewarmRequestIDs[path] == requestID
    }

    /// 单行/右键/批量入口共用的结构化失败投影。
    func prewarmFailurePresentation(for ipswURL: URL) -> PrewarmFailurePresentation? {
        prewarmFailurePresentation(
            forIPSWPath: ipswURL.standardizedFileURL.path)
    }

    func prewarmFailurePresentation(
        forIPSWPath path: String
    ) -> PrewarmFailurePresentation? {
        prewarmFailures[path]
    }

    func prewarmFailures(forIPSWPaths paths: [String]) -> [PrewarmFailurePresentation] {
        paths.compactMap { prewarmFailures[$0] }
    }

    /// 任务态（缓存命中/排队/忙等待/取消）；与失败态严格分开。
    func prewarmTaskState(for ipswURL: URL) -> PrewarmTaskState? {
        prewarmTaskStates[ipswURL.standardizedFileURL.path]?.state
    }

    /// 仅当 requestID 仍新鲜时才写入失败表。
    func publishPrewarmFailure(
        _ presentation: PrewarmFailurePresentation,
        forIPSWPath path: String
    ) {
        if let current = prewarmRequestIDs[path],
           current != presentation.requestID {
            // 旧请求的延迟返回：丢弃，不覆盖新请求。
            return
        }
        prewarmFailures[path] = presentation.markingFresh(true)
        prewarmErrors[path] = presentation.summaryText
        prewarmTaskStates[path] = PrewarmTaskStatePresentation(
            state: .failed, requestID: presentation.requestID)
        lastError = presentation.summaryText
    }

    /// 成功/取消只清自己的路径，且仅当 requestID 新鲜。
    func clearPrewarmFailure(forIPSWPath path: String, requestID: UUID) {
        guard prewarmRequestIDs[path] == requestID else { return }
        prewarmFailures[path] = nil
        prewarmErrors[path] = nil
        if prewarmTaskStates[path]?.state == .failed {
            prewarmTaskStates[path] = nil
        }
    }

    func setPrewarmTaskState(
        _ state: PrewarmTaskState,
        forIPSWPath path: String,
        requestID: UUID
    ) {
        guard prewarmRequestIDs[path] == requestID else { return }
        prewarmTaskStates[path] = PrewarmTaskStatePresentation(
            state: state, requestID: requestID)
    }

    func clearPrewarmError(ipswURL: URL) {
        let path = ipswURL.standardizedFileURL.path
        prewarmErrors[path] = nil
        prewarmFailures[path] = nil
        prewarmTaskStates[path] = nil
    }

    func cancelQueuedPrewarm(ipswURL: URL) {
        let path = ipswURL.standardizedFileURL.path
        queuedPrewarmPaths.removeAll { $0 == path }
        // 取消必须持久化；旧代次因此不会被启动巡检自动重试。
        let journal = PrewarmPendingJournal(
            rootURL: environment.rootURL,
            fsyncObserver: environment.fsyncObserver)
        try? journal.markUserCancelled(path: path)
        // 仅当该路径没有在解包时才作废旧请求；正在解包的请求要允许其
        // 真实终态落表（prewarm() 自己会写）。
        if activePrewarmPath != path {
            let requestID = beginPrewarmRequest(forIPSWPath: path)
            setPrewarmTaskState(
                .cancelled, forIPSWPath: path, requestID: requestID)
        } else {
            prewarmTaskStates[path] = PrewarmTaskStatePresentation(
                state: .cancelled,
                requestID: prewarmRequestIDs[path] ?? UUID())
        }
    }

    private func drainPrewarmQueueIfNeeded() {
        guard queueDrainTask == nil, !queuedPrewarmPaths.isEmpty else { return }
        if ActiveOperationCoordinator.shared.isBusy {
            // 忙等待单独表达（不是失败）；队列头保留，恢复结束后自动继续。
            for path in queuedPrewarmPaths {
                let requestID = prewarmRequestIDs[path]
                    ?? beginPrewarmRequest(forIPSWPath: path)
                setPrewarmTaskState(
                    .busyWaiting(reason: "恢复/诊断任务进行中，预热排队等待中"),
                    forIPSWPath: path,
                    requestID: requestID)
            }
            queueDrainTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                self?.queueDrainTask = nil
                self?.drainPrewarmQueueIfNeeded()
            }
            return
        }
        guard !isBusy else { return }
        let next = queuedPrewarmPaths.removeFirst()
        activePrewarmPath = next
        activePrewarmFraction = 0
        activePrewarmStartedAt = Date()
        // R11.32A5（Track 1）：本次排队请求 ID —— 延迟返回不得覆盖下一次请求。
        let requestID = beginPrewarmRequest(forIPSWPath: next)
        setPrewarmTaskState(.unpacking, forIPSWPath: next, requestID: requestID)
        queueDrainTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runQueueStep(next: next, requestID: requestID)
            // 收尾：先清活动态，再补跑下一次排队。
            self.activePrewarmPath = nil
            self.activePrewarmStartedAt = nil
            self.activePrewarmFraction = 0
            self.queueDrainTask = nil
            self.drainPrewarmQueueIfNeeded()
        }
    }

    /// 单次排队步骤（失败原因按 requestID 落结构化失败表）。
    @MainActor
    private func runQueueStep(next: String, requestID: UUID) async {
        if let record = await prewarm(
            ipswURL: URL(fileURLWithPath: next),
            requestID: requestID) {
            let verification = await verifyBundleIntegrityDetailed(
                bundleKey: record.bundleKey)
            // 旧请求的延迟返回：不写失败表、不改任务态。
            guard isCurrentPrewarmRequest(
                requestID, forIPSWPath: next) else {
                return
            }
            if verification.isVerified, entries.contains(where: {
                $0.bundleKey == record.bundleKey
            }) {
                // 发布 + 写索引 + verify 全部通过后才移除 pending 条目。
                removePendingEntry(ipswPath: next)
                clearPrewarmFailure(
                    forIPSWPath: next, requestID: requestID)
            } else {
                // 复验失败：**保留 pending**，并向对应文件发布原因。
                let presentation = verification.failurePresentation(
                    ipswURL: URL(fileURLWithPath: next),
                    requestID: requestID)
                publishPrewarmFailure(presentation, forIPSWPath: next)
            }
        } else if isCurrentPrewarmRequest(
            requestID, forIPSWPath: next),
            prewarmFailures[next] == nil {
            // prewarm() 未落表的兜底（正常情况下它已按同一 requestID 发布）。
            let presentation = PrewarmFailureProjection.genericFailure(
                kind: .other,
                stage: .none,
                summaryText: lastError ?? "预热失败：原因未知。",
                ipswURL: URL(fileURLWithPath: next),
                requestID: requestID)
            publishPrewarmFailure(presentation, forIPSWPath: next)
        }
    }

    /// ETA only after enough signal; before 5% / 2s show elapsed instead.
    var activePrewarmRemainingSeconds: Int? {
        guard let started = activePrewarmStartedAt,
              activePrewarmFraction >= 0.05 else { return nil }
        let elapsed = max(0, Date().timeIntervalSince(started))
        guard elapsed > 2 else { return nil }
        let remaining = elapsed * (1 - activePrewarmFraction) / activePrewarmFraction
        return max(0, Int(remaining.rounded()))
    }

    var activePrewarmElapsedSeconds: Int {
        guard let started = activePrewarmStartedAt else { return 0 }
        return max(0, Int(Date().timeIntervalSince(started)))
    }

    /// 预热单个 IPSW。成功返回记录；失败返回 nil 并落结构化失败表。
    ///
    /// R11.32A5（Track 1）：
    /// - `requestID` 由排队入口传入；独立调用时自动登记新请求；
    /// - 所有失败路径按「锁不支持 / 真实争用 / 权限 / 空间未知 / 空间不足 /
    ///   输入不可读或损坏 / 解包失败 / 发布或复验失败」分类落表；
    /// - 延迟返回只有 requestID 仍新鲜时才写表，绝不覆盖下一次请求。
    func prewarm(
        ipswURL: URL,
        requestID: UUID? = nil
    ) async -> PrewarmBundleRecord? {
        let taskPath = ipswURL.standardizedFileURL.path
        let requestID = requestID ?? beginPrewarmRequest(forIPSWPath: taskPath)
        func publish(_ presentation: PrewarmFailurePresentation) {
            publishPrewarmFailure(presentation, forIPSWPath: taskPath)
        }
        func fail(
            kind: PrewarmFailurePresentation.Kind,
            stage: PrewarmFailurePresentation.Stage,
            summary: String
        ) -> PrewarmBundleRecord? {
            let presentation = PrewarmFailureProjection.genericFailure(
                kind: kind,
                stage: stage,
                summaryText: summary,
                ipswURL: ipswURL,
                requestID: requestID)
            publish(presentation)
            lastError = presentation.summaryText
            progress = 0
            return nil
        }
        guard !Self.isForceOfficial else {
            let reason = "已启用强制官方 cfgutil，已跳过预热。"
            lastError = reason
            setPrewarmTaskState(
                .skipped(reason: reason),
                forIPSWPath: taskPath,
                requestID: requestID)
            return nil
        }
        guard !ActiveOperationCoordinator.shared.isBusy else {
            let reason = "恢复/诊断任务进行中，已拒绝启动预热解包。"
            lastError = reason
            setPrewarmTaskState(
                .busyWaiting(reason: reason),
                forIPSWPath: taskPath,
                requestID: requestID)
            return nil
        }
        guard !isBusy else {
            let reason = "已有预热/缓存任务正在进行，请稍候。"
            lastError = reason
            setPrewarmTaskState(
                .busyWaiting(reason: reason),
                forIPSWPath: taskPath,
                requestID: requestID)
            return nil
        }
        let eligibility = prewarmEligibility(for: ipswURL)
        guard eligibility == .eligible else {
            let reason = Self.message(for: eligibility)
            return fail(
                kind: PrewarmFailureProjection.eligibilityKind(
                    for: eligibility),
                stage: .eligibility,
                summary: reason)
        }
        lastError = nil
        guard let identity = Self.sourceIdentity(for: ipswURL) else {
            return fail(
                kind: .sourceUnreadable,
                stage: .sourceCheck,
                summary: "无法读取 IPSW 文件信息（文件可能已被移动或权限不足）。")
        }
        // R11.31.10（D-04）：先确定本次新预热的真实写盘根。
        let destination: PrewarmWriteDestination
        let resolvedDestination = resolveWriteDestination()
        switch resolvedDestination {
        case .refused(let reason):
            return fail(kind: .other, stage: .eligibility, summary: reason)
        case .internalCache, .externalVolume:
            destination = resolvedDestination
        }
        // R11.31.7（A3-2）：解包/缓存命中判定期间持跨进程共享锁；EX 清理
        // 进行中立即中止，绝不无锁运行。提交索引前释放共享锁再取排他锁。
        // R11.31.10：目标为外置盘时同时持内置根与外置根的共享锁。
        var readGuards: [PrewarmCacheReadGuard] = []
        var guardRoots: [URL] = [environment.rootURL]
        if case .externalVolume(let externalRoot, _) = destination {
            let internalPath = environment.rootURL.standardizedFileURL.path
            if externalRoot.url.standardizedFileURL.path != internalPath {
                guardRoots.append(externalRoot.url)
            }
        }
        for root in guardRoots {
            switch PrewarmCacheReadGuard.beginResult(rootURL: root) {
            case .success(let handle):
                readGuards.append(handle)
            case .failure(let lockError):
                // 多根锁部分成功：先安全释放已取得的共享锁，再如实落表。
                readGuards.forEach { $0.end() }
                readGuards.removeAll()
                let presentation = PrewarmFailureProjection.make(
                    from: lockError,
                    ipswURL: ipswURL,
                    requestID: requestID)
                publish(presentation)
                lastError = presentation.summaryText
                progress = 0
                return nil
            }
        }
        func endReadGuards() {
            readGuards.forEach { $0.end() }
            readGuards.removeAll()
        }
        if let cached = cachedRecord(for: identity) {
            endReadGuards()
            progress = 1
            setPrewarmTaskState(
                .cacheHit(bundleKey: cached.bundleKey),
                forIPSWPath: taskPath,
                requestID: requestID)
            // 缓存命中不是失败：只清自己的路径，绝不动其它固件的失败记录。
            clearPrewarmFailure(forIPSWPath: taskPath, requestID: requestID)
            return healCachedRecord(cached)
        }
        defer { endReadGuards() }

        isBusy = true
        progress = 0
        let prewarmSleepID = UUID()
        _ = sleepAssertion.begin(sessionID: prewarmSleepID)
        defer {
            _ = sleepAssertion.end(sessionID: prewarmSleepID)
            isBusy = false
        }

        let environment = self.environment
        // 进度回跳只弱持有 manager，避免后台任务延长其生命周期；外部任务闭包
        // 不再隐式强捕获 self（Swift 6 捕获警告）。
        var sampler: Task<Void, Never>?
        if activePrewarmPath == nil { activePrewarmPath = taskPath }
        let runID = UUID()
        activePrewarmRunID = runID
        activePrewarmStartedAt = Date()
        let baselineRegisteredTemps = PrewarmTempRegistry.shared.activeNames()
        defer {
            if activePrewarmPath == taskPath, activePrewarmRunID == runID {
                activePrewarmPath = nil
                activePrewarmRunID = nil
                activePrewarmFraction = 0
                activePrewarmStartedAt = nil
            }
        }
        let rootForSampling = destination.rootURL
        let sourceSize = (try? FileManager.default.attributesOfItem(
            atPath: ipswURL.path)[.size] as? Int64) ?? 1
        // Explainable denominator: expected unpacked bytes ≈ 1.3 × compressed IPSW.
        let expectedUnpackBytes = max(1, Int64(Double(sourceSize) * 1.3))
        sampler = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled,
                      self.activePrewarmPath == taskPath,
                      self.activePrewarmRunID == runID else { return }
                let activeTemps = PrewarmTempRegistry.shared.activeNames()
                    .subtracting(baselineRegisteredTemps)
                let tmp = activeTemps.map {
                    rootForSampling.appendingPathComponent($0, isDirectory: true)
                }
                let bytes = await Task.detached(priority: .utility) {
                    tmp.reduce(Int64(0)) { partial, url in
                        partial + Self.recursiveFileBytes(at: url)
                    }
                }.value
                guard !Task.isCancelled,
                      self.activePrewarmPath == taskPath,
                      self.activePrewarmRunID == runID else { return }
                if bytes > 0 {
                    let ratio = min(1, Double(bytes) / Double(expectedUnpackBytes))
                    let published = max(self.progress, 0.20 + 0.65 * ratio)
                    self.progress = published
                    self.activePrewarmFraction = published
                }
            }
        }
        defer { sampler?.cancel() }
        let progressHandler: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor [weak self] in
                self?.reportProgress(fraction, taskPath: taskPath, runID: runID)
            }
        }
        do {
            // R11.31.10（D-04）：解包临时目录与最终 pm-* 直接落在目标受管根；
            // 内置根在外置策略下完全不被写入。
            var workerEnvironment = environment
            workerEnvironment.rootURL = destination.rootURL
            let product = try await Task.detached(
                priority: .userInitiated
            ) { [workerEnvironment, progressHandler] () throws -> PrewarmProduct in
                try PrewarmWorker.perform(
                    identity: identity,
                    environment: workerEnvironment,
                    progress: progressHandler)
            }.value
            // 索引读-改-原子写必须在排他锁内完成；共享锁先释放。
            endReadGuards()
            let committed = try commit(product, destination: destination)
            progress = 1
            // 成功只清自己的路径；固件 B 成功绝不抹掉固件 A 的失败记录。
            clearPrewarmFailure(forIPSWPath: taskPath, requestID: requestID)
            return committed
        } catch let error as PrewarmBundleError {
            let presentation = PrewarmFailureProjection.make(
                from: error,
                stage: .unpack,
                ipswURL: ipswURL,
                requestID: requestID)
            publish(presentation)
            lastError = presentation.summaryText
            progress = 0
            return nil
        } catch {
            return fail(
                kind: .other,
                stage: .unpack,
                summary: "预热失败：\(error.localizedDescription)")
        }
    }

    // MARK: 校验

    /// R11.32A5（Track 1）：发布后完整性复验结果（保留失败原因）。
    ///
    /// 旧 `verifyBundleIntegrity() -> Bool` 只给布尔值，排队路径因此**丢掉了**
    /// 复验失败原因（pending 永久滞留且 UI 无提示）。本结构保留原因，供对应
    /// IPSW 发布结构化失败。
    struct PrewarmIntegrityVerificationOutcome: Equatable, Sendable {
        let isVerified: Bool
        let failureReason: String?

        static func verified() -> PrewarmIntegrityVerificationOutcome {
            PrewarmIntegrityVerificationOutcome(
                isVerified: true, failureReason: nil)
        }

        static func failed(_ reason: String) -> PrewarmIntegrityVerificationOutcome {
            PrewarmIntegrityVerificationOutcome(
                isVerified: false, failureReason: reason)
        }

        func failurePresentation(
            ipswURL: URL,
            requestID: UUID
        ) -> PrewarmFailurePresentation {
            PrewarmFailureProjection.verifyFailure(
                reason: failureReason ?? "预热缓存复验未通过（原因未知）。",
                ipswURL: ipswURL,
                requestID: requestID)
        }
    }

    /// 只读全量校验：清单、记录与磁盘内容必须完全一致。
    /// 缺失 / 损坏 / 未登记条目等任何异常都返回 false；不会写入缓存目录。
    func verifyBundleIntegrityDetailed(
        bundleKey: String
    ) async -> PrewarmIntegrityVerificationOutcome {
        guard !isBusy else {
            let reason = "预热/删除任务进行中，暂不能校验。"
            lastError = reason
            return .failed(reason)
        }
        // R11.31.7：校验读占用 = 进程内 reader + 跨进程共享锁。
        switch PrewarmCacheReadGuard.beginResult(rootURL: environment.rootURL) {
        case .failure(let lockError):
            // 合同 §二.1：锁错误如实分类，真实争用与锁不支持/权限不足/符号
            // 链接各有专属说明，绝不再一律冒用笼统旧文案。
            let summary: String
            switch lockError {
            case .busy: summary = "预热缓存正被另一任务使用，暂不能校验。"
            case .unsupported: summary = "当前卷不支持文件锁，暂不能校验。"
            case .permissionDenied: summary = "无权创建预热锁文件，暂不能校验。"
            case .symbolicLink, .unavailable:
                summary = "无法取得预热校验锁（\(lockError.errorDescription ?? "未知错误")）。"
            }
            lastError = summary
            return .failed(summary)
        case .success(let readGuard):
            isBusy = true
            defer { isBusy = false; readGuard.end() }
            guard let record = entries.first(where: {
                $0.bundleKey == bundleKey
            }) else {
                let reason = "找不到预热缓存记录：\(bundleKey)"
                lastError = reason
                return .failed(reason)
            }
            guard PrewarmIntegrityChecker.isValidBundleKey(bundleKey) else {
                let reason = "缓存键不合法，已拒绝校验。"
                lastError = reason
                return .failed(reason)
            }
            guard let bundleURL = bundleURL(forBundleKey: bundleKey) else {
                let reason = "预热缓存目录不可用（外置盘可能已离线）：\(bundleKey)"
                lastError = reason
                return .failed(reason)
            }
            let result = await Task.detached(priority: .userInitiated) {
                PrewarmIntegrityChecker.verifyQuick(
                    bundleURL: bundleURL,
                    record: record)
            }.value
            if !result.isValid {
                lastError = result.summary
                return .failed(result.summary)
            }
            return .verified()
        }
    }

    func verifyBundleIntegrity(bundleKey: String) async -> Bool {
        let outcome = await verifyBundleIntegrityDetailed(bundleKey: bundleKey)
        return outcome.isVerified
    }

    /// R11.31.7：纯内存索引查询（含别名路径），绝不发起弱采样 / 文件读取。
    /// R11.31.10：额外命中本会话已绑定的跨机便携别名（仍是纯内存）。
    func indexedRecord(forIPSWAt url: URL) -> PrewarmBundleRecord? {
        lookupRecord(forIPSWAt: url)
    }

    /// R11.31.7：路由/直点恢复唯一允许采信的记录：已绑定 + 结构校验通过。
    /// R11.31.10：跨机外置包按内容身份匹配后同样可参与路由（读外置优先）。
    func verifiedRecord(forIPSWAt url: URL) -> PrewarmBundleRecord? {
        guard let record = portableAwareRecord(forIPSWAt: url),
              record.directoryRestoreVerified == true else { return nil }
        return record
    }

    /// R11.31.7：已绑定（含别名）但**未**通过结构校验的记录，用于把拒绝原因
    /// 透传给 UI；绝不参与路由。
    func boundRecord(forIPSWAt url: URL) -> PrewarmBundleRecord? {
        portableAwareRecord(forIPSWAt: url)
    }

    func hasBoundRecord(forIPSWAt url: URL) -> Bool {
        portableAwareRecord(forIPSWAt: url) != nil
    }

    /// R11.31.10：内存索引命中优先；未命中时才允许一次跨机内容身份匹配
    /// （仅当存在可用外置记录；内部缓存热路径行为完全不变）。
    private func portableAwareRecord(
        forIPSWAt url: URL
    ) -> PrewarmBundleRecord? {
        if let record = lookupRecord(forIPSWAt: url) {
            return record
        }
        return portableExternalMatch(forIPSWAt: url)
    }

    /// R11.31.8：UI/路由共用的验证状态投影（纯内存，零系统调用）。
    /// `nil`（历史未验证）必须投影为 `.pendingVerification`，不得当作通过。
    func verificationState(forIPSWAt url: URL) -> PrewarmVerificationState {
        PrewarmVerificationState.from(
            record: portableAwareRecord(forIPSWAt: url))
    }

    /// R11.31.8（D5）：历史记录的后台真实自愈入口。
    ///
    /// 只处理 `.pendingVerification`；`.verified` / `.rejected` / `.notCached`
    /// 直接返回。重型 I/O（结构校验 + quick 完整性校验）在 detached utility
    /// 任务里执行，两者都通过才允许写回 `true`；任何失败写回 `false` + 具体
    /// 拒绝原因。写回在 EX 锁内重新 `loadIndex()` 并按 bundleKey 复核
    /// buildManifestSHA256 / ipswSHA256 / ipswSize 身份，记录被替换时放弃写回。
    ///
    /// 全程不阻塞 MainActor、不删除 bundle、不改 pending-prewarm.json、不触发
    /// 解包；活动 Restore 或同一 bundleKey 验证在途时直接跳过。
    @discardableResult
    func verifyLegacyRecordIfNeeded(
        forIPSWAt url: URL
    ) async -> PrewarmVerificationState {
        guard let record = recordLookupIndex.record(forIPSWAt: url) else {
            return .notCached
        }
        let currentState = PrewarmVerificationState.from(record: record)
        guard case .pendingVerification = currentState else {
            return currentState
        }
        switch await healLegacyRecord(record) {
        case .verified:
            return .verified
        case .rejected(let reason):
            return .rejected(reason: reason)
        case .deferred:
            return verificationState(forIPSWAt: url)
        }
    }

    private enum LegacyVerificationOutcome {
        case verified
        case rejected(reason: String)
        case deferred
    }

    private enum LegacyBundleValidation: Sendable {
        case verified
        case failed(reason: String)
    }

    private struct LegacyRecordIdentity: Sendable {
        let buildManifestSHA256: String
        let ipswSHA256: String
        let ipswSize: Int64
    }

    /// 单条旧记录的真实重新验证（在途去重 + 身份复核 + 原子写回）。
    private func healLegacyRecord(
        _ record: PrewarmBundleRecord
    ) async -> LegacyVerificationOutcome {
        let state = PrewarmVerificationState.from(record: record)
        guard case .pendingVerification = state else {
            switch state {
            case .verified:
                return .verified
            case .rejected(let reason):
                return .rejected(reason: reason)
            case .pendingVerification, .notCached:
                return .deferred
            }
        }
        guard !environment.operationBusy() else { return .deferred }
        let bundleKey = record.bundleKey
        guard !legacyVerificationInFlight.contains(bundleKey) else {
            return .deferred
        }
        legacyVerificationInFlight.insert(bundleKey)
        defer { legacyVerificationInFlight.remove(bundleKey) }
        guard let bundleURL = bundleURL(forBundleKey: bundleKey) else {
            return .deferred
        }
        let validation = await Task.detached(priority: .utility) {
            Self.validateLegacyBundle(record: record, bundleURL: bundleURL)
        }.value
        if Task.isCancelled { return .deferred }
        let verified: Bool
        let rejectionReason: String?
        switch validation {
        case .verified:
            verified = true
            rejectionReason = nil
        case .failed(let reason):
            verified = false
            rejectionReason = reason
        }
        let identity = LegacyRecordIdentity(
            buildManifestSHA256: record.buildManifestSHA256,
            ipswSHA256: record.ipswSHA256,
            ipswSize: record.ipswSize)
        do {
            let committed = try withStoreLock(mode: .exclusive) { () -> Bool in
                let onDisk = try loadIndex()
                guard let latest = onDisk.first(where: {
                    $0.bundleKey == bundleKey
                }), !invalidatedBundleKeys.contains(bundleKey),
                latest.buildManifestSHA256 == identity.buildManifestSHA256,
                latest.ipswSHA256 == identity.ipswSHA256,
                latest.ipswSize == identity.ipswSize else {
                    // 记录已被替换或失效：放弃写回，保留磁盘上的最新记录。
                    return false
                }
                if latest.directoryRestoreVerified == true {
                    return true
                }
                guard latest.directoryRestoreVerified != verified
                        || latest.directoryRestoreRejectionReason
                            != rejectionReason else {
                    return true
                }
                var updated = latest
                updated.directoryRestoreVerified = verified
                updated.directoryRestoreRejectionReason = rejectionReason
                var records = onDisk.filter { $0.bundleKey != bundleKey }
                records.append(updated)
                let sorted = Self.sortedRecords(records)
                try writeIndex(sorted)
                applyRecords(sorted)
                return true
            }
            guard committed else { return .deferred }
        } catch {
            lastError = "历史缓存重新验证写回失败："
                + busyOrUnavailableMessage(for: error)
            return .deferred
        }
        return verified
            ? .verified
            : .rejected(
                reason: rejectionReason ?? "预热包结构或完整性校验未通过。")
    }

    /// 后台只读校验：结构校验与 quick 完整性校验都必须通过。
    private nonisolated static func validateLegacyBundle(
        record: PrewarmBundleRecord,
        bundleURL: URL
    ) -> LegacyBundleValidation {
        let version = PrewarmCompatibility.productVersion(
            fromIPSWFileName: record.ipswName)
        let validation = PrewarmDirectoryRestoreValidator.validate(
            bundleURL: bundleURL, productVersion: version)
        let quick = PrewarmIntegrityChecker.verifyQuick(
            bundleURL: bundleURL, record: record)
        guard validation.isValid, quick.isValid else {
            if !validation.isValid {
                let code = validation.rejectionCode ?? "VALIDATION_FAILED"
                let detail = validation.rejectionDetail ?? validation.summary
                return .failed(reason: "\(code)：\(detail)")
            }
            return .failed(reason: "完整性校验未通过：\(quick.summary)")
        }
        return .verified
    }

    // MARK: R11.31.7（A3-5）后台别名核验（0 次 ditto）

    private var pendingAliasVerificationCount = 0

    /// 测试等待入口：所有后台别名核验完成后返回。
    func awaitAliasVerificationsForTesting() async {
        let deadline = Date().addingTimeInterval(30)
        while pendingAliasVerificationCount > 0, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private enum AliasVerificationResult {
        case success(canonicalIPSWPath: String)
        case failure(String)
    }

    private func startAliasVerification(
        candidate: PrewarmBundleRecord,
        ipswURL: URL
    ) {
        pendingAliasVerificationCount += 1
        let environment = self.environment
        Task.detached(priority: .utility) { [weak self] in
            let result = Self.verifyAliasCandidate(
                record: candidate,
                ipswURL: ipswURL,
                environment: environment)
            switch result {
            case .success(let canonicalPath):
                let committed = await MainActor.run { () -> Bool in
                    self?.commitAlias(
                        candidateBundleKey: candidate.bundleKey,
                        canonicalIPSWPath: canonicalPath) ?? false
                }
                if !committed {
                    await MainActor.run {
                        self?.lastError = self?.lastError
                            ?? "别名绑定失败：索引写入失败"
                    }
                }
            case .failure(let message):
                await MainActor.run { self?.lastError = message }
            }
            await MainActor.run {
                guard let self else { return }
                self.pendingAliasVerificationCount = max(
                    0, self.pendingAliasVerificationCount - 1)
            }
        }
    }

    /// 后台核验：BuildManifest + 整包 SHA-256（== record.ipswSHA256）+ 文件身份
    /// 复核。绝不 ditto、绝不改 bundle。
    private nonisolated static func verifyAliasCandidate(
        record: PrewarmBundleRecord,
        ipswURL: URL,
        environment: PrewarmBundleEnvironment
    ) -> AliasVerificationResult {
        let readURL = ipswURL.resolvingSymlinksInPath().standardizedFileURL
        var before = stat()
        guard readURL.path.withCString({ stat($0, &before) }) == 0,
              (before.st_mode & S_IFMT) == S_IFREG,
              before.st_size > 0 else {
            return .failure("别名核验失败：候选 IPSW 不可读")
        }
        guard let buildData = (try? IPSWMetadataReader.readBuildManifestData(
            url: readURL)) ?? nil else {
            return .failure("别名核验失败：无法读取候选 IPSW 的 BuildManifest")
        }
        let buildSHA = SHA256.hash(data: buildData)
            .map { String(format: "%02x", $0) }.joined()
        guard buildSHA == record.buildManifestSHA256 else {
            return .failure("别名核验失败：BuildManifest SHA-256 与记录不一致")
        }
        let wholeSHA: String
        do {
            wholeSHA = try environment.computeWholeSHA256(readURL)
        } catch {
            return .failure(
                "别名核验失败：整包哈希计算失败：\(error.localizedDescription)")
        }
        guard wholeSHA == record.ipswSHA256 else {
            return .failure("别名核验失败：整包 SHA-256 与记录不一致")
        }
        var after = stat()
        guard readURL.path.withCString({ stat($0, &after) }) == 0,
              after.st_dev == before.st_dev,
              after.st_ino == before.st_ino,
              after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec else {
            return .failure("别名核验失败：候选文件身份在核验期间发生变化")
        }
        return .success(
            canonicalIPSWPath: PrewarmRecordLookupIndex.canonicalPath(
                ipswURL.standardizedFileURL.path))
    }

    @discardableResult
    private func commitAlias(
        candidateBundleKey: String,
        canonicalIPSWPath: String
    ) -> Bool {
        do {
            return try withStoreLock(mode: .exclusive) {
                let onDisk = try loadIndex()
                let record = onDisk.first(where: {
                    $0.bundleKey == candidateBundleKey
                }) ?? externalPrewarmRecords.first(where: {
                    $0.bundleKey == candidateBundleKey
                })
                guard let record,
                      !invalidatedBundleKeys.contains(candidateBundleKey),
                      bundleURL(forBundleKey: candidateBundleKey) != nil else {
                    throw PrewarmBundleError.indexWriteFailed(
                        "候选记录已失效或缓存目录已删")
                }
                var updated = record
                var paths = updated.linkedIPSWPaths ?? []
                let canonical = PrewarmRecordLookupIndex.canonicalPath(
                    canonicalIPSWPath)
                if !paths.contains(where: {
                    PrewarmRecordLookupIndex.canonicalPath($0) == canonical
                }) {
                    paths.append(canonicalIPSWPath)
                }
                updated.linkedIPSWPaths = paths
                var records = onDisk.filter {
                    $0.bundleKey != candidateBundleKey
                }
                records.append(updated)
                let sorted = Self.sortedRecords(records)
                try writeIndex(sorted)
                applyRecords(sorted)
                return true
            }
        } catch {
            lastError = "别名绑定失败：\(busyOrUnavailableMessage(for: error))"
            return false
        }
    }

    /// 释放任一别名：同步清理该 bundleKey 的全部路径登记（保留缓存目录）。
    @discardableResult
    func releaseAlias(ipswPath: String) -> Bool {
        let canonical = PrewarmRecordLookupIndex.canonicalPath(ipswPath)
        do {
            return try withStoreLock(mode: .exclusive) {
                let onDisk = try loadIndex()
                guard let record = onDisk.first(where: { candidate in
                    candidate.allIPSWPaths.contains {
                        PrewarmRecordLookupIndex.canonicalPath($0) == canonical
                    }
                }) else { return false }
                invalidatedBundleKeys.insert(record.bundleKey)
                let records = onDisk.filter {
                    $0.bundleKey != record.bundleKey
                }
                try writeIndex(records)
                applyRecords(records)
                return true
            }
        } catch {
            lastError = "别名释放失败：\(busyOrUnavailableMessage(for: error))"
            return false
        }
    }

    // MARK: R11.31.8（P1/D5）启动自愈巡检（严格四步，重型 I/O 离开 MainActor）

    /// 启动自愈巡检。严格顺序：
    /// ① 恢复有效孤儿（只补登、不删除；EX 锁快照 → detached 校验 → EX 锁复核登记）；
    /// ② 在 EX 锁、无活动 Restore、索引可读、卷在线条件下安全清理确认损坏
    ///   （EX 锁快照名称 → 释放 → detached 校验 → 重新 EX 锁身份复核 → 删除）；
    /// ③ 旧 schema 记录（`directoryRestoreVerified == nil`）的后台真实重新验证；
    /// ④ pending-prewarm.json 对账（额度持久化、取消持久化、完成三条件）。
    ///
    /// R11.31.8（P1）：MainActor 只负责枚举、加锁、结果应用、删除/登记；耗时
    /// 的 verifyQuick / 结构校验 / manifest 读取全部在 detached utility 执行，
    /// 且 await 期间绝不持有跨进程锁。
    func auditAndHealOnStartup() async -> PrewarmStartupAuditReport {
        var report = PrewarmStartupAuditReport()
        environment.auditStepObserver?("restoreOrphans")
        report.order.append(.restoreOrphans)
        await auditRestoreOrphans(&report)
        environment.auditStepObserver?("cleanup")
        report.order.append(.cleanup)
        await auditCleanup(&report)
        environment.auditStepObserver?("legacyVerification")
        report.order.append(.legacyVerification)
        await auditLegacyVerification(&report)
        environment.auditStepObserver?("pending")
        report.order.append(.pending)
        await auditPending(&report)
        return report
    }

    private struct OrphanRestoreCandidate: Sendable {
        let name: String
        let device: UInt64
        let inode: UInt64
        let record: PrewarmBundleRecord
    }

    private struct CleanupSnapshot: Sendable {
        let records: [PrewarmBundleRecord]
        let names: [String]
    }

    private enum CleanupSnapshotOutcome: Sendable {
        case ready(CleanupSnapshot)
        case restoreBusy
        case volumeOffline
        case enumerableFailed
    }

    private struct CleanupDeletionCandidate: Sendable {
        let name: String
        let device: UInt64
        let inode: UInt64
        let isTemp: Bool
    }

    private struct CleanupScanResult: Sendable {
        var deletions: [CleanupDeletionCandidate] = []
        var issues: [String] = []
    }

    private func auditRestoreOrphans(
        _ report: inout PrewarmStartupAuditReport
    ) async {
        let root = environment.rootURL
        let snapshot: (records: [PrewarmBundleRecord], names: [String])?
        do {
            snapshot = try withStoreLock(mode: .exclusive) {
                let records = try loadIndex()
                guard let names = try? FileManager.default.contentsOfDirectory(
                    atPath: root.path) else { return nil }
                return (records, names.sorted())
            }
        } catch let lockError as PrewarmLockError {
            report.issues.append(
                "恢复孤儿跳过：\(busyOrUnavailableMessage(for: lockError))")
            return
        } catch {
            report.issues.append("索引不可读，跳过孤儿恢复")
            return
        }
        guard let snapshot else { return }
        let registered = Set(snapshot.records.map(\.bundleKey))
        let uid = environment.currentUID()
        let candidates = await Task.detached(priority: .utility) {
            Self.scanRestorableOrphans(
                root: root,
                names: snapshot.names,
                registered: registered,
                uid: uid)
        }.value
        guard !candidates.isEmpty else { return }
        do {
            try withStoreLock(mode: .exclusive) {
                let onDisk = try loadIndex()
                var registeredNow = Set(onDisk.map(\.bundleKey))
                var updated = onDisk
                var accepted: [String] = []
                for candidate in candidates {
                    guard !registeredNow.contains(candidate.name) else {
                        continue
                    }
                    let url = root.appendingPathComponent(
                        candidate.name, isDirectory: true)
                    var info = stat()
                    guard lstat(url.path, &info) == 0,
                          (info.st_mode & S_IFMT) == S_IFDIR,
                          info.st_uid == uid,
                          UInt64(info.st_dev) == candidate.device,
                          UInt64(info.st_ino) == candidate.inode else {
                        continue
                    }
                    updated.append(candidate.record)
                    registeredNow.insert(candidate.name)
                    accepted.append(candidate.name)
                }
                guard !accepted.isEmpty else { return }
                let sorted = Self.sortedRecords(updated)
                try writeIndex(sorted)
                applyRecords(sorted)
                report.restoredOrphanBundleKeys.append(contentsOf: accepted)
            }
        } catch {
            report.issues.append(
                "孤儿补登失败：\(error.localizedDescription)")
        }
    }

    /// 孤儿只读校验（detached）：manifest + quick 完整性 + 目录恢复结构。
    private nonisolated static func scanRestorableOrphans(
        root: URL,
        names: [String],
        registered: Set<String>,
        uid: UInt32
    ) -> [OrphanRestoreCandidate] {
        var candidates: [OrphanRestoreCandidate] = []
        for name in names {
            guard PrewarmIntegrityChecker.isValidBundleKey(name),
                  !registered.contains(name) else { continue }
            let url = root.appendingPathComponent(name, isDirectory: true)
            var info = stat()
            guard lstat(url.path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == uid,
                  let manifest = PrewarmIntegrityChecker.loadManifest(
                    from: url),
                  manifest.bundleKey == name,
                  manifest.schemaVersion
                    == PrewarmIntegrityChecker.manifestSchemaVersion else {
                continue
            }
            let record = Self.record(from: manifest)
            guard PrewarmIntegrityChecker.verifyQuick(
                bundleURL: url, record: record).isValid else { continue }
            let version = PrewarmCompatibility.productVersion(
                fromIPSWFileName: URL(
                    fileURLWithPath: manifest.sourceIPSWPath).lastPathComponent)
            let validation = PrewarmDirectoryRestoreValidator.validate(
                bundleURL: url, productVersion: version)
            var healed = record
            healed.directoryRestoreVerified = validation.isValid
            healed.directoryRestoreRejectionReason = validation.rejectionCode
            candidates.append(
                OrphanRestoreCandidate(
                    name: name,
                    device: UInt64(info.st_dev),
                    inode: UInt64(info.st_ino),
                    record: healed))
        }
        return candidates
    }

    private func auditCleanup(
        _ report: inout PrewarmStartupAuditReport
    ) async {
        let root = environment.rootURL
        let outcome: CleanupSnapshotOutcome
        do {
            outcome = try withStoreLock(mode: .exclusive) {
                guard !environment.operationBusy() else {
                    return .restoreBusy
                }
                guard environment.volumeIsOnline(root) else {
                    return .volumeOffline
                }
                let records = try loadIndex()
                guard let names = try? FileManager.default.contentsOfDirectory(
                    atPath: root.path) else {
                    return .enumerableFailed
                }
                return .ready(
                    CleanupSnapshot(records: records, names: names.sorted()))
            }
        } catch let lockError as PrewarmLockError {
            report.cleanupSkippedReason =
                "预热存储锁被另一任务持有，已跳过清理"
            report.issues.append(
                "清理跳过：\(busyOrUnavailableMessage(for: lockError))")
            return
        } catch {
            report.cleanupSkippedReason = "预热索引不可读，已跳过清理"
            report.issues.append(
                "清理跳过：索引不可读（\(error.localizedDescription)）")
            return
        }
        let snapshot: CleanupSnapshot
        switch outcome {
        case .ready(let value):
            snapshot = value
        case .restoreBusy:
            report.cleanupSkippedReason = "检测到活动 Restore 租约，已跳过清理"
            return
        case .volumeOffline:
            report.cleanupSkippedReason = "预热卷离线，已跳过清理"
            return
        case .enumerableFailed:
            report.cleanupSkippedReason = "无法枚举预热根目录，已跳过清理"
            return
        }
        let uid = environment.currentUID()
        let scan = await Task.detached(priority: .utility) {
            Self.scanCleanupDeletions(
                root: root,
                names: snapshot.names,
                records: snapshot.records,
                uid: uid)
        }.value
        report.issues.append(contentsOf: scan.issues)
        guard !scan.deletions.isEmpty else { return }

        // 重新取 EX 锁：await 期间绝不持锁；删除前复核 dev/ino 身份。
        let lock: PrewarmFileLockHandle
        do {
            lock = try PrewarmFileLock.acquire(
                at: PrewarmLockFiles.storeLockURL(rootURL: root),
                mode: .exclusive)
        } catch {
            report.cleanupSkippedReason =
                "预热存储锁被另一任务持有，已跳过清理"
            report.issues.append(
                "清理跳过：\(busyOrUnavailableMessage(for: error))")
            return
        }
        defer { lock.release() }
        guard !environment.operationBusy() else {
            report.cleanupSkippedReason = "检测到活动 Restore 租约，已跳过清理"
            return
        }
        guard environment.volumeIsOnline(root) else {
            report.cleanupSkippedReason = "预热卷离线，已跳过清理"
            return
        }
        let registeredNow: Set<String>
        do {
            registeredNow = Set(try loadIndex().map(\.bundleKey))
        } catch {
            // 复核窗口内索引不可读：宁可全部跳过，绝不删除无法确认身份的缓存。
            report.cleanupSkippedReason = "预热索引不可读，已跳过清理"
            report.issues.append(
                "清理跳过：索引不可读（\(error.localizedDescription)）")
            return
        }
        for candidate in scan.deletions {
            let url = root.appendingPathComponent(
                candidate.name, isDirectory: true)
            var info = stat()
            guard lstat(url.path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == environment.currentUID(),
                  UInt64(info.st_dev) == candidate.device,
                  UInt64(info.st_ino) == candidate.inode else { continue }
            if candidate.isTemp {
                guard !PrewarmTempRegistry.shared.isActive(candidate.name)
                else { continue }
            } else if registeredNow.contains(candidate.name) {
                continue
            }
            do {
                _ = try environment.removeTree(
                    url, candidate.device, candidate.inode)
                if candidate.isTemp {
                    report.removedTempDirectoryNames.append(candidate.name)
                } else {
                    report.removedBundleKeys.append(candidate.name)
                }
            } catch {
                if candidate.isTemp {
                    report.issues.append(
                        "删除非活跃 .tmp-* 失败：\(candidate.name)：\(error.localizedDescription)")
                } else {
                    report.issues.append(
                        "删除损坏缓存失败：\(candidate.name)：\(error.localizedDescription)")
                }
            }
        }
    }

    /// 清理分类（detached）：只汇总需要删除的候选与保留提示，不执行删除。
    private nonisolated static func scanCleanupDeletions(
        root: URL,
        names: [String],
        records: [PrewarmBundleRecord],
        uid: UInt32
    ) -> CleanupScanResult {
        var result = CleanupScanResult()
        let registered = Dictionary(
            uniqueKeysWithValues: records.map { ($0.bundleKey, $0) })
        for name in names {
            let url = root.appendingPathComponent(name, isDirectory: true)
            if PrewarmIntegrityChecker.isValidBundleKey(name) {
                var info = stat()
                guard lstat(url.path, &info) == 0,
                      (info.st_mode & S_IFMT) == S_IFDIR,
                      info.st_uid == uid else { continue }
                let quick: PrewarmIntegrityResult
                if let record = registered[name] {
                    quick = PrewarmIntegrityChecker.verifyQuick(
                        bundleURL: url, record: record)
                } else if let manifest
                            = PrewarmIntegrityChecker.loadManifest(from: url),
                          manifest.bundleKey == name {
                    let record = Self.record(from: manifest)
                    quick = PrewarmIntegrityChecker.verifyQuick(
                        bundleURL: url, record: record)
                    if quick.isValid {
                        result.issues.append(
                            "未登记但健康的缓存保留待补登：\(name)")
                        continue
                    }
                } else {
                    quick = .failure("缺少缓存清单")
                }
                if quick.isValid { continue }
                if Self.isUndecidableOrTemporary(quick) { continue }
                result.deletions.append(
                    CleanupDeletionCandidate(
                        name: name,
                        device: UInt64(info.st_dev),
                        inode: UInt64(info.st_ino),
                        isTemp: false))
            } else if name.hasPrefix(".tmp-") {
                guard !PrewarmTempRegistry.shared.isActive(name) else {
                    continue
                }
                var info = stat()
                guard lstat(url.path, &info) == 0,
                      (info.st_mode & S_IFMT) == S_IFDIR,
                      info.st_uid == uid else { continue }
                result.deletions.append(
                    CleanupDeletionCandidate(
                        name: name,
                        device: UInt64(info.st_dev),
                        inode: UInt64(info.st_ino),
                        isTemp: true))
            }
        }
        return result
    }

    /// R11.31.8（D5）启动巡检第三步：旧 schema 记录的真实重新验证。
    /// 位置严格固定在 cleanup 之后、pending 之前；不依赖 Restore 忙碌期的
    /// `prewarm()`。单条重活均在 `healLegacyRecord` 的 detached 任务中完成。
    private func auditLegacyVerification(
        _ report: inout PrewarmStartupAuditReport
    ) async {
        let pendingRecords = entries.filter { record in
            if case .pendingVerification
                    = PrewarmVerificationState.from(record: record) {
                return true
            }
            return false
        }
        for record in pendingRecords {
            switch await healLegacyRecord(record) {
            case .verified:
                report.legacyVerifiedBundleKeys.append(record.bundleKey)
            case .rejected:
                report.legacyRejectedBundleKeys.append(record.bundleKey)
            case .deferred:
                report.legacyDeferredBundleKeys.append(record.bundleKey)
            }
        }
    }

    /// 未知 schema / 暂时读错 / 仅 mtime 单项变化：一律不删除。
    private nonisolated static func isUndecidableOrTemporary(
        _ result: PrewarmIntegrityResult
    ) -> Bool {
        let text = result.issues.joined(separator: " ")
        for marker in [
            "版本不受支持", "无法读取缓存内容", "缓存内容读取失败",
            "缓存清单无法解析", "缓存目录不可用", "mtime 已变化",
            "暂时",
        ] where text.contains(marker) {
            return true
        }
        return false
    }

    private func auditPending(
        _ report: inout PrewarmStartupAuditReport
    ) async {
        let journal = PrewarmPendingJournal(
            rootURL: environment.rootURL,
            fsyncObserver: environment.fsyncObserver)
        let loaded = journal.load()
        if let backup = loaded.corruptBackupPath {
            report.pendingCorruptBackupPath = backup
            report.issues.append("pending-prewarm.json 损坏，已保留为 .corrupt")
        }
        report.issues.append(contentsOf: loaded.issues)
        var retryablePaths: [String] = []
        for entry in loaded.entries {
            if entry.userCancelled {
                try? journal.remove(path: entry.path)
                continue
            }
            guard environment.volumeIsOnline(environment.rootURL) else {
                report.pendingDeferredPaths.append(entry.path)
                continue
            }
            guard !environment.operationBusy() else {
                report.pendingDeferredPaths.append(entry.path)
                continue
            }
            guard entry.autoAttempts
                    < PrewarmPendingJournal.maximumAutoAttempts else {
                report.pendingDeferredPaths.append(entry.path)
                continue
            }
            retryablePaths.append(entry.path)
        }
        guard !retryablePaths.isEmpty else { return }
        let delay = max(0, environment.pendingRetryDelaySeconds)
        if delay > 0 {
            // R11.31.8（P2）：启动时不立即重试，避让首帧。延迟期间绝不消费
            // autoAttempts、绝不改 journal；真正执行时用最新 journal 重新对账。
            report.pendingDeferredPaths.append(contentsOf: retryablePaths)
            scheduleDeferredPendingRetry(after: delay)
        } else {
            await performPendingRetries(&report)
        }
    }

    /// R11.31.8（P2）：可注入延迟后的 pending 自动重试（每 manager 至多一个）。
    private func scheduleDeferredPendingRetry(after delay: TimeInterval) {
        guard pendingRetryTask == nil else { return }
        let nanoseconds = UInt64(max(0, delay) * 1_000_000_000)
        pendingRetryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                self?.pendingRetryTask = nil
                return
            }
            guard let self, !Task.isCancelled else { return }
            var discarded = PrewarmStartupAuditReport()
            await self.performPendingRetries(&discarded)
            self.pendingRetryTask = nil
        }
    }

    /// pending 重试主体：额度持久化、取消持久化、完成三条件全部保留。
    /// 延迟结束/即时两条入口都在这里重新读取 journal，因此取消、代次、
    /// 卷离线与 Restore 忙碌的判定始终基于最新状态。
    private func performPendingRetries(
        _ report: inout PrewarmStartupAuditReport
    ) async {
        let journal = PrewarmPendingJournal(
            rootURL: environment.rootURL,
            fsyncObserver: environment.fsyncObserver)
        let loaded = journal.load()
        if let backup = loaded.corruptBackupPath {
            report.pendingCorruptBackupPath = backup
            report.issues.append("pending-prewarm.json 损坏，已保留为 .corrupt")
        }
        report.issues.append(contentsOf: loaded.issues)
        for entry in loaded.entries {
            if entry.userCancelled {
                try? journal.remove(path: entry.path)
                continue
            }
            guard environment.volumeIsOnline(environment.rootURL) else {
                report.pendingDeferredPaths.append(entry.path)
                continue
            }
            guard !environment.operationBusy() else {
                report.pendingDeferredPaths.append(entry.path)
                continue
            }
            guard entry.autoAttempts
                    < PrewarmPendingJournal.maximumAutoAttempts else {
                report.pendingDeferredPaths.append(entry.path)
                continue
            }
            guard journal.consumeAutoAttempt(
                path: entry.path, generation: entry.generation) else {
                report.pendingDeferredPaths.append(entry.path)
                continue
            }
            report.pendingRetriedPaths.append(entry.path)
            refresh()
            guard let record = await prewarm(
                ipswURL: URL(fileURLWithPath: entry.path)) else { continue }
            let verified = await verifyBundleIntegrity(
                bundleKey: record.bundleKey)
            refresh()
            let indexed = entries.contains {
                $0.bundleKey == record.bundleKey
            }
            let published = bundleURL(
                forBundleKey: record.bundleKey) != nil
            guard indexed, published, verified else { continue }
            try? journal.remove(path: entry.path)
            report.pendingCompletedPaths.append(entry.path)
        }
    }

    /// manifest → record（孤儿恢复 / 清理分类共用）。
    private nonisolated static func record(
        from manifest: PrewarmManifest
    ) -> PrewarmBundleRecord {
        PrewarmBundleRecord(
            bundleKey: manifest.bundleKey,
            ipswPath: manifest.sourceIPSWPath,
            ipswSize: manifest.sourceIPSPSize,
            ipswSHA256: manifest.sourceIPSWSHA256,
            createdAt: manifest.createdAt,
            unpackDuration: manifest.unpackDuration,
            diskBytes: manifest.diskBytes,
            buildManifestSHA256: manifest.buildManifestSHA256)
    }

    // MARK: 删除（R11.31.10 D-01 统一判定）

    private enum PrewarmRemovalRoot {
        case internalCache
        case externalVolume(
            root: ExternalPrewarmRoot,
            descriptor: PrewarmManagedRootDescriptor)

        var isExternal: Bool {
            if case .externalVolume = self { return true }
            return false
        }
    }

    private enum PrewarmRemovalTarget {
        case delete(
            root: PrewarmRemovalRoot,
            url: URL,
            device: UInt64,
            inode: UInt64,
            record: PrewarmBundleRecord?)
        case prune(root: PrewarmRemovalRoot, record: PrewarmBundleRecord?)
        case rejected(reason: String)
    }

    private struct PrewarmRemovalSession {
        let bundleKey: String
        let target: PrewarmRemovalTarget
        let locks: [PrewarmFileLockHandle]

        func releaseLocks() {
            locks.forEach { $0.release() }
        }
    }

    private enum PrewarmLSTATResult {
        case present(stat)
        case missing
        case failed(Int32)
    }

    private func lstatResult(at url: URL) -> PrewarmLSTATResult {
        var info = stat()
        if lstat(url.path, &info) == 0 { return .present(info) }
        return errno == ENOENT ? .missing : .failed(errno)
    }

    /// 删除/摘除的唯一判定入口（同步 `remove`、异步 `removeAsync` 共用）：
    ///
    /// - 只有「根目录已挂载、身份正确」且目标目录 `lstat` 返回 `ENOENT` 时，
    ///   才允许摘除索引（`.prunedMissingRecord`）；
    /// - `EACCES` / `EIO` / 卷离线 / 目录身份变化一律保留记录并报错；
    /// - 所有索引写失败都返回 `.partialIndexWriteFailed`，绝不先改内存假成功。
    private func beginRemovalSession(
        bundleKey: String
    ) -> PrewarmRemovalSession {
        func rejected(_ reason: String, locks: [PrewarmFileLockHandle]) -> PrewarmRemovalSession {
            PrewarmRemovalSession(
                bundleKey: bundleKey,
                target: .rejected(reason: reason),
                locks: locks)
        }
        guard PrewarmIntegrityChecker.isValidBundleKey(bundleKey) else {
            return rejected("缓存键不合法，已拒绝删除。", locks: [])
        }
        let internalLock: PrewarmFileLockHandle
        do {
            internalLock = try PrewarmFileLock.acquire(
                at: PrewarmLockFiles.storeLockURL(rootURL: environment.rootURL),
                mode: .exclusive)
        } catch {
            lastError = "预热缓存正被另一任务清理，已拒绝删除。"
            return rejected("预热缓存正被另一任务清理，已拒绝删除。", locks: [])
        }
        var locks: [PrewarmFileLockHandle] = [internalLock]

        let persistedRecords: [PrewarmBundleRecord]
        do {
            persistedRecords = try loadIndex()
        } catch {
            // 索引本身不可读（EACCES/EIO/路径异常）时无法确认记录归属：保留
            // 全部记录并报错，绝不在未知状态下删除缓存目录。
            let reason = "无法读取预热索引，已拒绝删除（记录保留）："
                + busyOrUnavailableMessage(for: error)
            lastError = reason
            return rejected(reason, locks: locks)
        }
        let persistedRecord = persistedRecords.first {
            $0.bundleKey == bundleKey
        }
        let discoveredRecord = externalPrewarmRecords.first {
            $0.bundleKey == bundleKey
        }
        let record = persistedRecord ?? discoveredRecord

        if let record, record.isStoredOnExternalVolume {
            return planExternalRemoval(
                bundleKey: bundleKey,
                record: record,
                locks: &locks)
        }
        if let record {
            return planInternalRemoval(
                bundleKey: bundleKey,
                record: record,
                locks: &locks)
        }
        return planUnknownOwnerRemoval(
            bundleKey: bundleKey,
            discoveredRecord: discoveredRecord,
            locks: &locks)
    }

    private func planInternalRemoval(
        bundleKey: String,
        record: PrewarmBundleRecord?,
        locks: inout [PrewarmFileLockHandle]
    ) -> PrewarmRemovalSession {
        func rejected(_ reason: String) -> PrewarmRemovalSession {
            lastError = reason
            return PrewarmRemovalSession(
                bundleKey: bundleKey,
                target: .rejected(reason: reason),
                locks: locks)
        }
        // 内置根必须已挂载且是真实目录；根缺失/符号链接绝不推断 ENOENT。
        guard PrewarmPaths.isRealDirectory(environment.rootURL) else {
            return rejected("内置预热缓存根目录不可用或身份异常，已保留记录并拒绝删除。")
        }
        let url = environment.rootURL.appendingPathComponent(
            bundleKey, isDirectory: true)
        switch lstatResult(at: url) {
        case .missing:
            return PrewarmRemovalSession(
                bundleKey: bundleKey,
                target: .prune(root: .internalCache, record: record),
                locks: locks)
        case .failed(let code):
            return rejected("无法访问内置预热缓存（errno \(code)），已保留记录并拒绝删除。")
        case .present(let info):
            let type = info.st_mode & S_IFMT
            if type == S_IFLNK {
                return rejected("缓存目标是符号链接，已拒绝删除。")
            }
            guard type == S_IFDIR else {
                return rejected("缓存目标不是目录，已拒绝删除。")
            }
            guard info.st_uid == environment.currentUID() else {
                return rejected("缓存目标不属于当前用户，已拒绝删除。")
            }
            return PrewarmRemovalSession(
                bundleKey: bundleKey,
                target: .delete(
                    root: .internalCache,
                    url: url,
                    device: UInt64(info.st_dev),
                    inode: UInt64(info.st_ino),
                    record: record),
                locks: locks)
        }
    }

    private func planExternalRemoval(
        bundleKey: String,
        record: PrewarmBundleRecord,
        locks: inout [PrewarmFileLockHandle]
    ) -> PrewarmRemovalSession {
        func rejected(_ reason: String) -> PrewarmRemovalSession {
            lastError = reason
            return PrewarmRemovalSession(
                bundleKey: bundleKey,
                target: .rejected(reason: reason),
                locks: locks)
        }
        let state = externalStateNow()
        let root: ExternalPrewarmRoot
        let descriptor: PrewarmManagedRootDescriptor
        switch state {
        case .active(let activeRoot, let activeDescriptor):
            root = activeRoot
            descriptor = activeDescriptor
        case .notConfigured:
            return rejected("外置预热配置已关闭，记录保留但无法删除；请重新启用外置预热盘后再释放。")
        case .unavailable(let reason):
            return rejected("外置盘离线或未挂载（\(reason)），已保留外置记录，未删除任何缓存。")
        }
        guard let managed = record.managedRoot else {
            return rejected("外置记录缺少受管根身份（卷 UUID + 相对路径），已保留记录并拒绝删除。")
        }
        guard managed.volumeUUID == descriptor.volumeUUID else {
            return rejected("外置卷身份与记录不一致（同名卷已拒绝），已保留记录。")
        }
        do {
            let externalLock = try PrewarmFileLock.acquire(
                at: PrewarmLockFiles.storeLockURL(rootURL: root.url),
                mode: .exclusive)
            locks.append(externalLock)
        } catch {
            return rejected("外置预热盘正被另一任务使用，已拒绝删除。")
        }
        let url = root.url.appendingPathComponent(
            bundleKey, isDirectory: true)
        switch lstatResult(at: url) {
        case .missing:
            return PrewarmRemovalSession(
                bundleKey: bundleKey,
                target: .prune(
                    root: .externalVolume(root: root, descriptor: descriptor),
                    record: record),
                locks: locks)
        case .failed(let code):
            return rejected("无法访问外置预热缓存（errno \(code)），已保留记录并拒绝删除。")
        case .present(let info):
            let type = info.st_mode & S_IFMT
            if type == S_IFLNK {
                return rejected("缓存目标是符号链接，已拒绝删除。")
            }
            guard type == S_IFDIR else {
                return rejected("缓存目标不是目录，已拒绝删除。")
            }
            guard info.st_uid == environment.currentUID() else {
                return rejected("缓存目标不属于当前用户，已拒绝删除。")
            }
            return PrewarmRemovalSession(
                bundleKey: bundleKey,
                target: .delete(
                    root: .externalVolume(
                        root: root,
                        descriptor: descriptor),
                    url: url,
                    device: UInt64(info.st_dev),
                    inode: UInt64(info.st_ino),
                    record: record),
                locks: locks)
        }
    }

    private func planUnknownOwnerRemoval(
        bundleKey: String,
        discoveredRecord: PrewarmBundleRecord?,
        locks: inout [PrewarmFileLockHandle]
    ) -> PrewarmRemovalSession {
        if PrewarmPaths.isRealDirectory(environment.rootURL) {
            let internalURL = environment.rootURL.appendingPathComponent(
                bundleKey, isDirectory: true)
            switch lstatResult(at: internalURL) {
            case .present(let info):
                let type = info.st_mode & S_IFMT
                if type == S_IFLNK {
                    let reason = "缓存目标是符号链接，已拒绝删除。"
                    lastError = reason
                    return PrewarmRemovalSession(
                        bundleKey: bundleKey,
                        target: .rejected(reason: reason),
                        locks: locks)
                }
                if type == S_IFDIR, info.st_uid == environment.currentUID() {
                    return PrewarmRemovalSession(
                        bundleKey: bundleKey,
                        target: .delete(
                            root: .internalCache,
                            url: internalURL,
                            device: UInt64(info.st_dev),
                            inode: UInt64(info.st_ino),
                            record: nil),
                        locks: locks)
                }
            case .failed(let code):
                let reason = "无法访问内置预热缓存（errno \(code)），已拒绝删除。"
                lastError = reason
                return PrewarmRemovalSession(
                    bundleKey: bundleKey,
                    target: .rejected(reason: reason),
                    locks: locks)
            case .missing:
                break
            }
        }
        if let external = activeExternalRoot() {
            do {
                let externalLock = try PrewarmFileLock.acquire(
                    at: PrewarmLockFiles.storeLockURL(
                        rootURL: external.root.url),
                    mode: .exclusive)
                locks.append(externalLock)
            } catch {
                let reason = "外置预热盘正被另一任务使用，已拒绝删除。"
                lastError = reason
                return PrewarmRemovalSession(
                    bundleKey: bundleKey,
                    target: .rejected(reason: reason),
                    locks: locks)
            }
            let url = external.root.url.appendingPathComponent(
                bundleKey, isDirectory: true)
            switch lstatResult(at: url) {
            case .missing:
                if discoveredRecord != nil {
                    return PrewarmRemovalSession(
                        bundleKey: bundleKey,
                        target: .prune(
                            root: .externalVolume(
                                root: external.root,
                                descriptor: external.descriptor),
                            record: discoveredRecord),
                        locks: locks)
                }
            case .present(let info):
                let type = info.st_mode & S_IFMT
                if type == S_IFDIR, info.st_uid == environment.currentUID() {
                    return PrewarmRemovalSession(
                        bundleKey: bundleKey,
                        target: .delete(
                            root: .externalVolume(
                                root: external.root,
                                descriptor: external.descriptor),
                            url: url,
                            device: UInt64(info.st_dev),
                            inode: UInt64(info.st_ino),
                            record: discoveredRecord),
                        locks: locks)
                }
            case .failed(let code):
                let reason = "无法访问外置预热缓存（errno \(code)），已拒绝删除。"
                lastError = reason
                return PrewarmRemovalSession(
                    bundleKey: bundleKey,
                    target: .rejected(reason: reason),
                    locks: locks)
            }
        }
        let reason = "找不到预热缓存：\(bundleKey)"
        lastError = reason
        return PrewarmRemovalSession(
            bundleKey: bundleKey,
            target: .rejected(reason: reason),
            locks: locks)
    }

    private func finishRemovalSession(
        _ session: PrewarmRemovalSession,
        deletion: Result<Int64, Error>?
    ) -> PrewarmRemovalOutcome {
        defer { session.releaseLocks() }
        switch session.target {
        case .rejected(let reason):
            lastError = reason
            return .rejected(reason: reason)
        case .prune(let root, let record):
            return finalizeRemoval(
                bundleKey: session.bundleKey,
                root: root,
                record: record,
                reclaimedBytes: 0,
                pruned: true)
        case .delete(let root, _, _, _, let record):
            guard let deletion else {
                let reason = "删除预热缓存失败。"
                lastError = reason
                return .rejected(reason: reason)
            }
            switch deletion {
            case .success(let reclaimed):
                return finalizeRemoval(
                    bundleKey: session.bundleKey,
                    root: root,
                    record: record,
                    reclaimedBytes: reclaimed,
                    pruned: false)
            case .failure(let error):
                if let deleteError = error as? PrewarmDeleteError,
                   case .notFound = deleteError {
                    // lstat 之后目录被并发摘除：仍然是真实 ENOENT。
                    return finalizeRemoval(
                        bundleKey: session.bundleKey,
                        root: root,
                        record: record,
                        reclaimedBytes: 0,
                        pruned: true)
                }
                let reason = error.localizedDescription
                lastError = reason
                return .rejected(reason: reason)
            }
        }
    }

    private func finalizeRemoval(
        bundleKey: String,
        root: PrewarmRemovalRoot,
        record: PrewarmBundleRecord?,
        reclaimedBytes: Int64,
        pruned: Bool
    ) -> PrewarmRemovalOutcome {
        let onDisk: [PrewarmBundleRecord]
        do {
            onDisk = try loadIndex()
        } catch {
            let reason = "目录已删、索引待修复："
                + busyOrUnavailableMessage(for: error)
            lastError = reason
            return .partialIndexWriteFailed(reason: reason)
        }
        var records = onDisk
        if onDisk.contains(where: { $0.bundleKey == bundleKey }) {
            records = onDisk.filter { $0.bundleKey != bundleKey }
            do {
                try writeIndex(records)
            } catch {
                let reason = "目录已删、索引待修复："
                    + busyOrUnavailableMessage(for: error)
                lastError = reason
                return .partialIndexWriteFailed(reason: reason)
            }
        }
        if case .externalVolume(let externalRoot, let descriptor) = root {
            do {
                try updateExternalIndex(
                    root: externalRoot.url,
                    descriptor: descriptor,
                    removeBundleKey: bundleKey)
            } catch {
                // 外置索引只是可重建的辅助缓存；主索引已成功写回后不阻塞释放。
                externalDiscovery.issues.append(
                    "外置索引清理失败（可重建）：\(error.localizedDescription)")
            }
            externalDiscovery.records.removeAll {
                $0.bundleKey == bundleKey
            }
        }
        invalidatedBundleKeys.remove(bundleKey)
        _ = record
        applyRecords(records)
        lastError = nil
        return pruned
            ? .prunedMissingRecord
            : .removed(reclaimedBytes: reclaimedBytes)
    }

    /// D-01 严格语义入口（同步）：索引写失败返回 `.partialIndexWriteFailed`。
    func removeWithOutcome(bundleKey: String) -> PrewarmRemovalOutcome {
        lastError = nil
        guard !isBusy else {
            lastError = "预热/校验任务进行中，暂不能删除缓存。"
            return .rejected(reason: lastError ?? "预热/校验任务进行中。")
        }
        guard PrewarmUsageRegistry.shared.beginDelete() else {
            lastError = "预热缓存正在使用中，暂不能删除。"
            return .rejected(reason: lastError ?? "预热缓存正在使用中。")
        }
        defer { PrewarmUsageRegistry.shared.endDelete() }
        guard PrewarmIntegrityChecker.isValidBundleKey(bundleKey) else {
            lastError = "缓存键不合法，已拒绝删除。"
            return .rejected(reason: lastError ?? "缓存键不合法。")
        }
        guard !environment.operationBusy() else {
            lastError = "检测到正在进行的恢复会话，已拒绝删除预热缓存。"
            return .rejected(reason: lastError ?? "恢复会话进行中。")
        }
        isBusy = true
        defer { isBusy = false }
        let session = beginRemovalSession(bundleKey: bundleKey)
        guard case .delete(_, let url, let device, let inode, _) = session.target else {
            return finishRemovalSession(session, deletion: nil)
        }
        let environment = self.environment
        let deletion: Result<Int64, Error>
        do {
            deletion = .success(
                try environment.removeTree(url, device, inode))
        } catch {
            deletion = .failure(error)
        }
        return finishRemovalSession(session, deletion: deletion)
    }

    /// D-01 严格语义入口（异步，生产 UI 使用）：重型 unlink/rmdir 在后台执行，
    /// 索引写失败返回 `.partialIndexWriteFailed`，绝不假成功。
    func removeAsyncWithOutcome(
        bundleKey: String
    ) async -> PrewarmRemovalOutcome {
        lastError = nil
        guard !isBusy, PrewarmIntegrityChecker.isValidBundleKey(bundleKey),
              !environment.operationBusy(),
              PrewarmUsageRegistry.shared.beginDelete() else {
            lastError = "预热/恢复任务进行中、正在校验或缓存键不合法，已拒绝删除。"
            return .rejected(reason: lastError ?? "已拒绝删除。")
        }
        isBusy = true
        defer {
            isBusy = false
            PrewarmUsageRegistry.shared.endDelete()
        }
        let session = beginRemovalSession(bundleKey: bundleKey)
        guard case .delete(_, let url, let device, let inode, _) = session.target else {
            return finishRemovalSession(session, deletion: nil)
        }
        let environment = self.environment
        let deletion: Result<Int64, Error> = await Task.detached(
            priority: .userInitiated
        ) {
            do {
                return .success(try environment.removeTree(url, device, inode))
            } catch {
                return .failure(error)
            }
        }.value
        return finishRemovalSession(session, deletion: deletion)
    }

    /// P2-2: production UI uses this async path; recursive unlink/rmdir runs
    /// on a detached task. Bool 映射与严格 outcome 一致。
    @discardableResult
    func removeAsync(bundleKey: String) async -> Bool {
        let outcome = await removeAsyncWithOutcome(bundleKey: bundleKey)
        // 严格 outcome 内部已由 applyRecords/recordLookupIndex 同步；Bool 兼容
        // 入口再发布一次纯内存索引，保证两个入口看到完全一致的 entries。
        syncRecordLookupIndex()
        switch outcome {
        case .removed, .prunedMissingRecord:
            return true
        case .partialIndexWriteFailed, .rejected:
            return false
        }
    }

    /// P2-2: remove all bundles off the main thread, one by one.
    func removeAllAsync() async -> (removed: Int, failed: Int) {
        await cleanupOrphanTempDirectoriesForTesting()
        var removed = 0
        var failed = 0
        for record in entries {
            if await removeAsync(bundleKey: record.bundleKey) { removed += 1 }
            else { failed += 1 }
        }
        return (removed, failed)
    }

    /// 同步入口：与 `removeAsync` 共用完全相同的 ENOENT/索引写失败判定；
    /// 索引写失败（`.partialIndexWriteFailed`）同样返回 false，绝不假成功。
    /// 需要完整结果原因时使用 `removeWithOutcome` / `removeAsyncWithOutcome`。
    @discardableResult
    func remove(bundleKey: String) -> Bool {
        let outcome = removeWithOutcome(bundleKey: bundleKey)
        syncRecordLookupIndex()
        switch outcome {
        case .removed, .prunedMissingRecord:
            return true
        case .partialIndexWriteFailed, .rejected:
            return false
        }
    }

    /// 删除缓存根目录下全部预热目录（包括索引丢失后的孤儿目录）。
    /// 原 IPSW 与根目录外的文件永远不会被触碰。
    func removeAll() -> (removed: Int, failed: Int) {
        var keys = Set(entries.map(\.bundleKey))
        // 只有根目录本身是真实目录时才枚举孤儿缓存；根目录是符号链接时绝不
        // 顺着它扫描别处。
        if PrewarmPaths.isRealDirectory(environment.rootURL),
           let names = try? FileManager.default.contentsOfDirectory(
            atPath: environment.rootURL.path) {
            for name in names where PrewarmIntegrityChecker.isValidBundleKey(name) {
                keys.insert(name)
            }
        }
        if let external = activeExternalRoot(),
           PrewarmPaths.isRealDirectory(external.root.url),
           let names = try? FileManager.default.contentsOfDirectory(
            atPath: external.root.url.path) {
            for name in names where PrewarmIntegrityChecker.isValidBundleKey(name) {
                keys.insert(name)
            }
        }
        var removed = 0
        var failed = 0
        for key in keys.sorted() {
            if remove(bundleKey: key) {
                removed += 1
            } else {
                failed += 1
            }
        }
        return (removed: removed, failed: failed)
    }

    // MARK: - R11.31.10（D-04）一键安全迁移

    private enum MigrationVerification {
        case ready(diskBytes: Int64)
        case failed(String)
    }

    private nonisolated static func verifyMigrationSource(
        record: PrewarmBundleRecord,
        bundleURL: URL
    ) -> MigrationVerification {
        guard let manifest = PrewarmIntegrityChecker.loadManifest(
            from: bundleURL) else {
            return .failed("缺少缓存清单，已拒绝迁移")
        }
        guard manifest.schemaVersion
                == PrewarmIntegrityChecker.manifestSchemaVersion,
              manifest.bundleKey == record.bundleKey,
              manifest.sourceIPSPSize == record.ipswSize,
              manifest.sourceIPSWSHA256 == record.ipswSHA256,
              manifest.buildManifestSHA256 == record.buildManifestSHA256 else {
            return .failed("缓存清单与记录不一致，已拒绝迁移")
        }
        guard PrewarmIntegrityChecker.verifyQuick(
            bundleURL: bundleURL,
            record: record).isValid else {
            return .failed("缓存完整性校验未通过，已拒绝迁移")
        }
        let version = PrewarmCompatibility.productVersion(
            fromIPSWFileName: record.ipswName)
        let validation = PrewarmDirectoryRestoreValidator.validate(
            bundleURL: bundleURL, productVersion: version)
        guard validation.isValid else {
            return .failed(
                "缓存目录恢复结构校验未通过（"
                + (validation.rejectionCode ?? "VALIDATION_FAILED")
                + "），已拒绝迁移")
        }
        let bytes = (try? PrewarmIntegrityChecker.allocatedBytesOfBundle(
            at: bundleURL)) ?? record.diskBytes
        return .ready(diskBytes: bytes)
    }

    /// 把内置预热包事务化迁移到外置受管根：
    /// ① 忙碌/恢复中拒绝 → ② 校验在线 APFS/HFS+ 卷与可用空间 → ③ 同卷
    /// `.tmp-migrate-*` 复制 → ④ manifest + verifyQuick + 结构校验 → ⑤ 原子
    /// rename 发布并提交外置便携索引 → ⑥ 全部成功后才安全释放内置源包。
    /// 任一失败都保留全部内置可用副本，可重复点击重试。
    @discardableResult
    func migrateInternalBundlesToExternal(
        bundleKeys: [String]
    ) async -> PrewarmMigrationOutcome {
        var outcome = PrewarmMigrationOutcome()
        guard !isBusy, !isMigratingPrewarmBundles else {
            outcome.messages = ["预热/校验/迁移任务进行中，已拒绝迁移；内置副本未改动。"]
            return outcome
        }
        guard !environment.operationBusy() else {
            outcome.messages = ["检测到正在进行的刷机/恢复任务，已拒绝迁移；内置副本未改动。"]
            return outcome
        }
        let externalState = environment.externalRootStateProvider()
        let externalRoot: ExternalPrewarmRoot
        let descriptor: PrewarmManagedRootDescriptor
        switch externalState {
        case .active(let root, let activeDescriptor):
            externalRoot = root
            descriptor = activeDescriptor
        case .notConfigured:
            outcome.messages = ["未启用外置预热盘，已拒绝迁移；内置副本未改动。"]
            return outcome
        case .unavailable(let reason):
            outcome.messages = [
                "外置预热盘离线或不可用（\(reason)），已拒绝迁移；内置副本未改动。",
            ]
            return outcome
        }
        guard PrewarmPaths.isRealDirectory(externalRoot.url) else {
            outcome.messages = ["外置受管根目录不可用，已拒绝迁移；内置副本未改动。"]
            return outcome
        }
        guard PrewarmUsageRegistry.shared.beginDelete() else {
            outcome.messages = ["预热缓存正在被刷机使用，已拒绝迁移；内置副本未改动。"]
            return outcome
        }
        isBusy = true
        isMigratingPrewarmBundles = true
        migrationFraction = 0
        migrationMessage = "正在准备迁移…"
        var internalLock: PrewarmFileLockHandle?
        var externalLock: PrewarmFileLockHandle?
        defer {
            isMigratingPrewarmBundles = false
            isBusy = false
            PrewarmUsageRegistry.shared.endDelete()
            externalLock?.release()
            internalLock?.release()
        }
        do {
            internalLock = try PrewarmFileLock.acquire(
                at: PrewarmLockFiles.storeLockURL(rootURL: environment.rootURL),
                mode: .exclusive)
            externalLock = try PrewarmFileLock.acquire(
                at: PrewarmLockFiles.storeLockURL(rootURL: externalRoot.url),
                mode: .exclusive)
        } catch {
            outcome.messages = ["预热缓存正被另一任务清理，已拒绝迁移；内置副本未改动。"]
            return outcome
        }

        // R11.31.12：先清理上次中断遗留的非活跃 .tmp-migrate-*，再算空间。
        cleanupStaleMigrationTemps(at: externalRoot.url)
        let onDisk: [PrewarmBundleRecord]
        do {
            onDisk = try loadIndex()
        } catch {
            outcome.messages = ["无法读取预热索引，已拒绝迁移；内置副本未改动。"]
            return outcome
        }
        let requestedKeys = Array(Set(bundleKeys)).sorted()
        let internalRecords = onDisk.filter {
            $0.effectiveStorageLocationKind == .internalCache
        }
        var sources: [PrewarmBundleRecord] = []
        for key in requestedKeys {
            guard let record = internalRecords.first(where: {
                $0.bundleKey == key
            }) else {
                outcome.skippedCount += 1
                outcome.messages.append("未找到内置预热包，已跳过：\(key)")
                continue
            }
            sources.append(record)
        }
        guard !sources.isEmpty else {
            if outcome.skippedCount == 0 {
                outcome.messages.append("没有可迁移的内置预热包。")
            }
            return outcome
        }

        // ② 空间门禁：全部迁移所需空间必须一次性满足。
        let requiredBytes = sources.reduce(Int64(0)) {
            $0 + max(0, $1.diskBytes)
        }
        migrationProgressReporter.begin(
            totalBytes: requiredBytes,
            totalBundles: sources.count)
        migrationCopiedBytes = 0
        migrationTotalBytes = requiredBytes
        migrationBytesPerSecond = 0
        migrationCurrentBundleName = ""
        migrationCompletedBundleCount = 0
        migrationTotalBundleCount = sources.count
        guard let available = environment.availableBytes(externalRoot.url) else {
            outcome.messages = ["无法确认外置盘可用空间，已拒绝迁移；内置副本未改动。"]
            return outcome
        }
        guard available >= requiredBytes else {
            outcome.messages = [
                "外置盘可用空间不足：需要 "
                + PrewarmDiskGuard.formatBytes(requiredBytes)
                + "，当前可用 "
                + PrewarmDiskGuard.formatBytes(available)
                + "；内置副本未改动。",
            ]
            return outcome
        }

        var published: [(source: PrewarmBundleRecord, external: PrewarmBundleRecord)] = []
        var failures: [String] = []
        var externalIndexRecords: [PrewarmBundleRecord] = []
        var discoveryScratch = ExternalDiscovery()
        if let index = loadExternalIndex(
            root: externalRoot.url,
            descriptor: descriptor,
            discoveryInout: &discoveryScratch) {
            externalIndexRecords = index.records
        }

        for (index, source) in sources.enumerated() {
            migrationCurrentBundleName = source.ipswName
            migrationProgressReporter.setCurrentBundle(source.ipswName)
            migrationMessage = "正在迁移：\(source.ipswName)"
            let internalURL = environment.rootURL.appendingPathComponent(
                source.bundleKey, isDirectory: true)
            let destination = externalRoot.url.appendingPathComponent(
                source.bundleKey, isDirectory: true)
            let internalInfo = lstatPresent(at: internalURL)
            if internalInfo == nil,
               PrewarmPaths.isRealDirectory(destination) {
                // 崩溃恢复：内置源已在上一轮释放，但索引未写回；外置副本有效时
                // 直接补登记，绝不因丢失源目录而阻断可恢复的迁移。
                let currentUID = environment.currentUID()
                let recoveredExternal = await Task.detached(priority: .utility) {
                    Self.externallyValidatedRecord(
                        at: destination,
                        bundleKey: source.bundleKey,
                        descriptor: descriptor,
                        uid: currentUID)
                }.value
                if let recoveredExternal,
                   recoveredExternal.ipswSHA256 == source.ipswSHA256,
                   recoveredExternal.buildManifestSHA256
                    == source.buildManifestSHA256 {
                    externalIndexRecords.removeAll {
                        $0.bundleKey == recoveredExternal.bundleKey
                    }
                    externalIndexRecords.append(recoveredExternal)
                    published.append((source: source, external: recoveredExternal))
                    migrationProgressReporter.add(max(0, source.diskBytes))
                    migrationCompletedBundleCount += 1
                    continue
                }
            }
            guard let info = internalInfo,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == environment.currentUID() else {
                failures.append("\(source.bundleKey)：内置源目录不可用，已保留")
                continue
            }
            let verification = await Task.detached(priority: .utility) {
                Self.verifyMigrationSource(
                    record: source, bundleURL: internalURL)
            }.value
            switch verification {
            case .failed(let reason):
                failures.append("\(source.bundleKey)：\(reason)")
                continue
            case .ready:
                break
            }

            var destinationExists = false
            if PrewarmPaths.isRealDirectory(destination) {
                destinationExists = true
            } else if lstatPresent(at: destination) != nil {
                failures.append("\(source.bundleKey)：目标路径被非目录占用，已拒绝覆盖")
                continue
            }
            let externalRecord: PrewarmBundleRecord
            if destinationExists {
                let currentUID = environment.currentUID()
                let existing = await Task.detached(priority: .utility) {
                    Self.externallyValidatedRecord(
                        at: destination,
                        bundleKey: source.bundleKey,
                        descriptor: descriptor,
                        uid: currentUID)
                }.value
                guard let existing,
                      existing.ipswSHA256 == source.ipswSHA256,
                      existing.buildManifestSHA256 == source.buildManifestSHA256 else {
                    failures.append("\(source.bundleKey)：目标已存在无法校验的同名缓存，已拒绝覆盖")
                    continue
                }
                externalRecord = existing
                migrationProgressReporter.add(max(0, source.diskBytes))
            } else {
                let tempRoot = externalRoot.url.appendingPathComponent(
                    ".tmp-migrate-\(UUID().uuidString)",
                    isDirectory: true)
                PrewarmTempRegistry.shared.markActive(
                    tempRoot.lastPathComponent)
                defer {
                    PrewarmTempRegistry.shared.markInactive(
                        tempRoot.lastPathComponent)
                }
                do {
                    try FileManager.default.createDirectory(
                        at: tempRoot, withIntermediateDirectories: false)
                    let tempBundle = tempRoot.appendingPathComponent(
                        source.bundleKey, isDirectory: true)
                    let copyEnvironment = self.environment
                    let currentUID = environment.currentUID()
                    let reporter = self.migrationProgressReporter
                    let sourceBytes = source.diskBytes
                    if let injectedCopy = copyEnvironment.copyBundleTree {
                        try await Task.detached(priority: .utility) {
                            try injectedCopy(internalURL, tempBundle)
                            reporter.add(sourceBytes)
                        }.value
                    } else {
                        try await Task.detached(priority: .userInitiated) {
                            try PrewarmBundleMigrationCopier.copyAndVerify(
                                source: internalURL,
                                destination: tempBundle,
                                totalBytes: sourceBytes,
                                progress: { delta in reporter.add(delta) })
                        }.value
                    }
                    let copied = await Task.detached(priority: .utility) {
                        Self.externallyValidatedRecord(
                            at: tempBundle,
                            bundleKey: source.bundleKey,
                            descriptor: descriptor,
                            uid: currentUID)
                    }.value
                    guard let copied,
                          copied.ipswSHA256 == source.ipswSHA256,
                          copied.buildManifestSHA256 == source.buildManifestSHA256 else {
                        failures.append("\(source.bundleKey)：迁移副本校验未通过，已保留内置源包")
                        try? FileManager.default.removeItem(at: tempRoot)
                        continue
                    }
                    let renameResult = tempBundle.path.withCString {
                        sourcePointer in
                        destination.path.withCString { destinationPointer in
                            rename(sourcePointer, destinationPointer)
                        }
                    }
                    guard renameResult == 0 else {
                        failures.append(
                            "\(source.bundleKey)：原子发布失败（errno \(errno)），已保留内置源包")
                        try? FileManager.default.removeItem(at: tempRoot)
                        continue
                    }
                    try? FileManager.default.removeItem(at: tempRoot)
                    let publishedRecord = copied
                    externalRecord = publishedRecord
                } catch {
                    failures.append(
                        "\(source.bundleKey)：复制失败（\(error.localizedDescription)），已保留内置源包")
                    try? FileManager.default.removeItem(at: tempRoot)
                    continue
                }
            }
            externalIndexRecords.removeAll {
                $0.bundleKey == externalRecord.bundleKey
            }
            externalIndexRecords.append(externalRecord)
            published.append((source: source, external: externalRecord))
            migrationCompletedBundleCount += 1
        }

        migrationFraction = 1
        migrationCopiedBytes = migrationProgressReporter.copiedBytes
        migrationBytesPerSecond = migrationProgressReporter.bytesPerSecond
        if !failures.isEmpty {
            outcome.failedCount = failures.count
            outcome.migratedCount = 0
            outcome.reclaimedInternalBytes = 0
            outcome.messages.append(contentsOf: failures)
            outcome.messages.append("任一失败时内置副本全部保留，可重复点击重试。")
            migrationMessage = "迁移未完成：\(failures.count) 项失败，内置副本已保留。"
            return outcome
        }

        // ⑤ 先提交外置便携索引（卷 UUID + 相对路径），再释放内置源包。
        do {
            try writeExternalIndex(
                Self.sortedRecords(externalIndexRecords),
                root: externalRoot.url,
                descriptor: descriptor)
        } catch {
            outcome.failedCount = published.count
            outcome.messages.append(
                "外置索引写入失败（\(error.localizedDescription)）；内置副本全部保留，可重试。")
            return outcome
        }

        // ⑥ 先把外置化记录原子写回内置索引并回读核验，再删内置源包。
        var externalizedRecords: [PrewarmBundleRecord] = published.map { item in
            var externalized = item.source
            externalized.storageLocationKind = .externalVolume
            externalized.managedRoot = descriptor
            externalized.directoryRestoreVerified =
                item.external.directoryRestoreVerified
            externalized.directoryRestoreRejectionReason =
                item.external.directoryRestoreRejectionReason
            externalized.diskBytes = item.external.diskBytes
            return externalized
        }
        let externalKeys = Set(published.map { $0.source.bundleKey })
        var updatedIndex = onDisk.filter {
            !externalKeys.contains($0.bundleKey)
        }
        updatedIndex.append(contentsOf: externalizedRecords)
        do {
            try writeIndex(Self.sortedRecords(updatedIndex))
            let readBack = try loadIndex()
            let persisted = Set(readBack.filter {
                externalKeys.contains($0.bundleKey)
                    && $0.effectiveStorageLocationKind == .externalVolume
            }.map(\.bundleKey))
            guard persisted == externalKeys else {
                throw PrewarmBundleError.indexReadFailed(
                    "迁移记录回读未全部落盘为外置")
            }
        } catch {
            outcome.failedCount = published.count
            outcome.messages.append(
                "内置索引写回/回读失败（\(error.localizedDescription)）；"
                    + "未删除任何内置源包，可重试。")
            return outcome
        }

        // 索引已持久化后，才逐个释放内置源包；个别失败不回滚外置索引。
        var reclaimed: Int64 = 0
        var releaseFailures: [String] = []
        for item in published {
            let internalURL = environment.rootURL.appendingPathComponent(
                item.source.bundleKey, isDirectory: true)
            guard let info = lstatPresent(at: internalURL) else { continue }
            do {
                reclaimed += try environment.removeTree(
                    internalURL,
                    UInt64(info.st_dev),
                    UInt64(info.st_ino))
            } catch {
                releaseFailures.append(
                    "\(item.source.bundleKey)：外置副本与索引已生效，"
                        + "内置残留释放失败（\(error.localizedDescription)），可稍后手动清理或重试")
            }
        }

        outcome.migratedCount = published.count
        outcome.reclaimedInternalBytes = reclaimed
        outcome.failedCount = releaseFailures.count
        outcome.messages.append(contentsOf: releaseFailures)
        if releaseFailures.isEmpty {
            outcome.messages.append(
                "已迁移 \(published.count) 个内置预热包到外置盘，并释放内置空间。")
        }

        externalDiscovery = ExternalDiscovery(
            rootPath: externalRoot.url.path,
            volumeUUID: descriptor.volumeUUID,
            records: Self.sortedRecords(externalIndexRecords),
            issues: discoveryScratch.issues,
            isAvailable: true)
        applyRecords(Self.sortedRecords(updatedIndex))
        migrationMessage = outcome.messages.last ?? ""
        return outcome
    }

    /// 一键迁移当前全部内置预热包（保留外置与已在迁移中的状态）。
    @discardableResult
    private func cleanupStaleMigrationTemps(at root: URL) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        let uid = environment.currentUID()
        for name in names where name.hasPrefix(".tmp-migrate-") {
            guard !PrewarmTempRegistry.shared.isActive(name) else { continue }
            let url = root.appendingPathComponent(name, isDirectory: true)
            var info = stat()
            guard lstat(url.path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == uid else { continue }
            try? fm.removeItem(at: url)
        }
    }

    fileprivate func applyMigrationProgress(
        copiedBytes: Int64,
        totalBytes: Int64,
        bytesPerSecond: Double,
        currentBundle: String
    ) {
        migrationCopiedBytes = copiedBytes
        migrationTotalBytes = totalBytes
        migrationBytesPerSecond = bytesPerSecond
        if !currentBundle.isEmpty {
            migrationCurrentBundleName = currentBundle
        }
        migrationFraction = totalBytes > 0
            ? min(1, max(0, Double(copiedBytes) / Double(totalBytes)))
            : 0
    }

    func migrateAllInternalBundlesToExternal() async -> PrewarmMigrationOutcome {
        let keys = entries.filter {
            $0.effectiveStorageLocationKind == .internalCache
        }.map(\.bundleKey)
        return await migrateInternalBundlesToExternal(bundleKeys: keys)
    }

    private func lstatPresent(at url: URL) -> stat? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return info
    }

    // MARK: 索引读写

    private func loadIndex() throws -> [PrewarmBundleRecord] {
        try Self.loadIndexRecords(environment: environment)
    }

    private func writeIndex(_ records: [PrewarmBundleRecord]) throws {
        do {
            try PrewarmPaths.ensureRootDirectory(environment.rootURL)
        } catch let error as PrewarmBundleError {
            throw error
        } catch {
            throw PrewarmBundleError.indexWriteFailed(
                error.localizedDescription)
        }
        let file = IndexFile(
            schemaVersion: Self.indexSchemaVersion,
            records: records)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(file)
        } catch {
            throw PrewarmBundleError.indexWriteFailed("JSON 编码失败")
        }
        let indexURL = environment.rootURL.appendingPathComponent(
            environment.indexFileName)
        do {
            try data.write(to: indexURL, options: .atomic)
        } catch {
            throw PrewarmBundleError.indexWriteFailed(
                error.localizedDescription)
        }
    }

    @discardableResult
    private func commit(_ product: PrewarmProduct, destination: PrewarmWriteDestination) throws -> PrewarmBundleRecord {
        var record = product.record
        let rootURL = destination.rootURL
        let finalURL = rootURL.appendingPathComponent(
            record.bundleKey, isDirectory: true)
        if let descriptor = destination.descriptor {
            record.storageLocationKind = .externalVolume
            record.managedRoot = descriptor
        }
        // R11.31.7（A2-1）：发布后立刻做 5 项客观结构校验并写入记录；
        // 未通过时目录恢复一律被路由拒绝（缓存本身仍可保留）。
        let version = PrewarmCompatibility.productVersion(
            fromIPSWFileName: record.ipswName)
        let validation = PrewarmDirectoryRestoreValidator.validate(
            bundleURL: finalURL, productVersion: version)
        record.directoryRestoreVerified = validation.isValid
        record.directoryRestoreRejectionReason = validation.rejectionCode
        var sortedRecords: [PrewarmBundleRecord] = []
        try withStoreLock(mode: .exclusive) {
            // 索引读-改-原子写：在 EX 锁内重新读取，避免覆盖其他进程的提交。
            let onDisk = (try? loadIndex()) ?? []
            var records = onDisk.filter {
                $0.bundleKey != record.bundleKey
            }
            records.append(record)
            let sorted = Self.sortedRecords(records)
            try writeIndex(sorted)
            applyRecords(sorted)
            sortedRecords = sorted
        }
        if case .externalVolume(let externalRoot, let descriptor) = destination {
            do {
                let lock = try PrewarmFileLock.acquire(
                    at: PrewarmLockFiles.storeLockURL(
                        rootURL: externalRoot.url),
                    mode: .exclusive)
                defer { lock.release() }
                try updateExternalIndex(
                    root: externalRoot.url,
                    descriptor: descriptor,
                    upsert: record)
                if externalDiscovery.isAvailable,
                   externalDiscovery.volumeUUID == descriptor.volumeUUID {
                    externalDiscovery.records.removeAll {
                        $0.bundleKey == record.bundleKey
                    }
                    externalDiscovery.records.append(record)
                    applyRecords(sortedRecords)
                }
            } catch {
                lastError = "外置索引写入失败（预热包已保存，稍后自动重建）："
                    + error.localizedDescription
            }
        }
        return record
    }

    /// R11.31.7：命中旧记录但尚未完成结构校验时，按需补做客观结构校验并
    /// 在 EX 锁下原子回写索引（不重新解包）。
    private func healCachedRecord(
        _ record: PrewarmBundleRecord
    ) -> PrewarmBundleRecord {
        guard let bundle = bundleURL(forBundleKey: record.bundleKey) else {
            return record
        }
        let version = PrewarmCompatibility.productVersion(
            fromIPSWFileName: record.ipswName)
        let validation = PrewarmDirectoryRestoreValidator.validate(
            bundleURL: bundle, productVersion: version)
        let verified = validation.isValid
        let rejection = validation.rejectionCode
        guard record.directoryRestoreVerified != verified
                || record.directoryRestoreRejectionReason != rejection else {
            return record
        }
        var updated = record
        updated.directoryRestoreVerified = verified
        updated.directoryRestoreRejectionReason = rejection
        do {
            try withStoreLock(mode: .exclusive) {
                let onDisk = (try? loadIndex()) ?? entries
                var records = onDisk.filter {
                    $0.bundleKey != record.bundleKey
                }
                records.append(updated)
                let sorted = Self.sortedRecords(records)
                try writeIndex(sorted)
                applyRecords(sorted)
            }
            return updated
        } catch {
            lastError = "预热缓存结构校验结果写入失败：\(busyOrUnavailableMessage(for: error))"
            return record
        }
    }

    // MARK: 缓存命中

    private func cachedRecord(
        for identity: PrewarmSourceIdentity
    ) -> PrewarmBundleRecord? {
        let target = Self.canonicalPath(identity.recordPath)
        for record in entries {
            guard PrewarmIntegrityChecker.isValidBundleKey(record.bundleKey),
                  record.ipswSize == identity.size,
                  Self.canonicalPath(record.ipswPath) == target else {
                continue
            }
            guard let bundleURL = bundleURL(forBundleKey: record.bundleKey),
                  let manifest = PrewarmIntegrityChecker.loadManifest(
                    from: bundleURL) else {
                continue
            }
            guard manifest.schemaVersion == PrewarmIntegrityChecker.manifestSchemaVersion,
                  manifest.bundleKey == record.bundleKey,
                  manifest.sourceIPSWSHA256 == record.ipswSHA256,
                  manifest.sourceIPSPSize == identity.size,
                  manifest.sourceIPSWSampleDigest == identity.sampleDigest,
                  manifest.buildManifestSHA256 == record.buildManifestSHA256 else {
                continue
            }
            return record
        }
        return nil
    }

    // MARK: 辅助

    private func reportProgress(
        _ value: Double,
        taskPath: String,
        runID: UUID
    ) {
        guard isBusy,
              activePrewarmPath == taskPath,
              activePrewarmRunID == runID else { return }
        let clamped = min(1, max(0, value))
        if clamped > progress { progress = clamped }
        if clamped > activePrewarmFraction {
            activePrewarmFraction = clamped
        }
    }

    private static func sourceIdentity(
        for ipswURL: URL
    ) -> PrewarmSourceIdentity? {
        let recordURL = ipswURL.standardizedFileURL
        let readURL = ipswURL.resolvingSymlinksInPath().standardizedFileURL
        var info = stat()
        guard readURL.path.withCString({ stat($0, &info) }) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0 else {
            return nil
        }
        guard let sampleDigest = IPSWSampleDigest.digest(of: readURL) else {
            return nil
        }
        return PrewarmSourceIdentity(
            readURL: readURL,
            recordPath: recordURL.path,
            size: Int64(info.st_size),
            sampleDigest: sampleDigest)
    }

    private static func sortedRecords(
        _ records: [PrewarmBundleRecord]
    ) -> [PrewarmBundleRecord] {
        records.sorted { left, right in
            if left.createdAt != right.createdAt {
                return left.createdAt > right.createdAt
            }
            return left.bundleKey < right.bundleKey
        }
    }

    private static func totalBytes(
        of records: [PrewarmBundleRecord]
    ) -> Int64 {
        records.reduce(0) { total, record in
            total + max(0, record.diskBytes)
        }
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private static func message(
        for eligibility: PrewarmEligibility
    ) -> String {
        switch eligibility {
        case .eligible:
            return ""
        case .missing:
            return "找不到 IPSW 文件，或该路径不可访问。"
        case .notRegularFile:
            return "IPSW 不是有效的普通文件。"
        case .notUniversalMacIPSW:
            return "只支持 Apple 芯片（M 系列）的 UniversalMac_*.ipsw 固件；该文件不是 M 系列 IPSW。"
        case .configuredRestoreBundle:
            return "拒绝使用 Apple Configurator 的 restore_bundle_* 临时目录作为预热来源。"
        case .versionUnsupported:
            return "该固件版本为 macOS 27+ 或版本未知，预热通道暂不可用；将使用官方 cfgutil。"
        }
    }

    private nonisolated static func recursiveFileBytes(at root: URL) -> Int64 {
        var total: Int64 = 0
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys) else { return 0 }
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }
}

// MARK: - R11.31.7（P1-1/P1-3）跨进程读写锁
//
// 单一锁文件 `<prewarmRoot>/.prewarm-store.lock`：解包 / 校验 / helper 读占用
// 取共享锁（LOCK_SH|LOCK_NB），索引读-改-写 / 删除 / 启动巡检删除取排他锁
// （LOCK_EX|LOCK_NB）。锁文件绝不允许位于 `pm-*` 缓存目录内。

enum PrewarmLockMode: Equatable, Sendable {
    case shared
    case exclusive

    var flag: Int32 {
        switch self {
        case .shared: return LOCK_SH | LOCK_NB
        case .exclusive: return LOCK_EX | LOCK_NB
        }
    }
}

enum PrewarmLockError: Error, Equatable, LocalizedError {
    /// EWOULDBLOCK / EAGAIN：另一任务持锁。调用方必须立即中止，绝不无锁继续。
    case busy(String)
    /// O_NOFOLLOW 命中符号链接：fail-closed。
    case symbolicLink(String)
    /// ENOLCK / ENOTSUP：本卷不支持锁。写/删路径必须 fail-closed。
    case unsupported(String)
    /// R11.32A5（Track 1）：EACCES / EPERM / EROFS：权限不足。
    ///
    /// 与「真实争用」严格分开：权限问题重试多少次都不会成功，提示必须指向
    /// 属主/权限修复，绝不误报成「另一任务清理」。
    case permissionDenied(String, Int32)
    case unavailable(String, Int32)

    var isBusy: Bool {
        if case .busy = self { return true }
        return false
    }

    var isPermissionDenied: Bool {
        if case .permissionDenied = self { return true }
        return false
    }

    var isUnsupported: Bool {
        if case .unsupported = self { return true }
        return false
    }

    /// 底层 errno（无 errno 的语义错误返回 nil）。
    var posixCode: Int32? {
        switch self {
        case .busy: return EWOULDBLOCK
        case .permissionDenied(_, let code): return code
        case .unavailable(_, let code): return code
        case .symbolicLink: return ELOOP
        case .unsupported: return nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .busy(let path):
            return "预热缓存正被另一任务清理（锁占用：\(path)），已安全中止。"
        case .symbolicLink(let path):
            return "预热锁文件是符号链接，已拒绝：\(path)"
        case .unsupported(let path):
            return "当前卷不支持文件锁，已拒绝写/删：\(path)"
        case .permissionDenied(let path, let code):
            return "无权创建或写入预热锁文件（errno \(code)）：\(path)"
        case .unavailable(let path, let code):
            return "无法取得预热锁（errno \(code)）：\(path)"
        }
    }
}

/// 已持有的文件锁句柄。释放后不可复用。
final class PrewarmFileLockHandle: @unchecked Sendable {
    let url: URL
    private let lock = NSLock()
    private var descriptor: Int32

    init(url: URL, descriptor: Int32) {
        self.url = url
        self.descriptor = descriptor
    }

    func release() {
        lock.lock()
        defer { lock.unlock() }
        guard descriptor >= 0 else { return }
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit { release() }
}

enum PrewarmLockFiles {
    static let storeLockName = ".prewarm-store.lock"
    static let tempLockName = ".prewarm-temp.lock"

    static func storeLockURL(rootURL: URL) -> URL {
        rootURL.appendingPathComponent(storeLockName)
    }

    static func tempLockURL(
        tempRoot: URL = PrewarmTempPaths.tempRootURL()
    ) -> URL {
        tempRoot.appendingPathComponent(tempLockName)
    }
}

enum PrewarmFileLock {
    /// `open(O_CREAT|O_RDWR|O_CLOEXEC|O_NOFOLLOW)` + `flock(mode|LOCK_NB)`。
    /// 符号链接（ELOOP）、ENOLCK/ENOTSUP、EWOULDBLOCK 全部 fail-closed。
    static func acquire(
        at url: URL,
        mode: PrewarmLockMode
    ) throws -> PrewarmFileLockHandle {
        func openDescriptor() -> Int32 {
            url.path.withCString { pointer in
                open(pointer, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            }
        }
        var descriptor = openDescriptor()
        if descriptor < 0, errno == ENOENT {
            // 根目录尚未创建时（首次预热或测试注入的全新根），先建父目录再重试
            // 一次；只创建缺失目录，不放松 O_NOFOLLOW / flock 的任何一条门禁。
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            descriptor = openDescriptor()
        }
        guard descriptor >= 0 else {
            let code = errno
            switch code {
            case ELOOP:
                throw PrewarmLockError.symbolicLink(url.path)
            case ENOLCK, ENOTSUP:
                throw PrewarmLockError.unsupported(url.path)
            case EACCES, EPERM, EROFS:
                // R11.32A5：权限/只读卷必须与「真实争用」区分。
                throw PrewarmLockError.permissionDenied(url.path, code)
            default:
                throw PrewarmLockError.unavailable(url.path, code)
            }
        }
        if flock(descriptor, mode.flag) != 0 {
            let code = errno
            close(descriptor)
            switch code {
            case EWOULDBLOCK, EAGAIN:
                throw PrewarmLockError.busy(url.path)
            case ENOLCK, ENOTSUP:
                throw PrewarmLockError.unsupported(url.path)
            case EACCES, EPERM, EROFS:
                throw PrewarmLockError.permissionDenied(url.path, code)
            default:
                throw PrewarmLockError.unavailable(url.path, code)
            }
        }
        return PrewarmFileLockHandle(url: url, descriptor: descriptor)
    }
}

/// 一次「缓存只读占用」：进程内 reader 计数 + 跨进程共享锁。
/// 任一失败都返回 nil，调用方必须改用官方通道，绝不无锁读缓存。
final class PrewarmCacheReadGuard: @unchecked Sendable {
    private let fileLock: PrewarmFileLockHandle
    private let lock = NSLock()
    private var ended = false

    private init(fileLock: PrewarmFileLockHandle) {
        self.fileLock = fileLock
    }

    /// 既有可选锁接口：任何失败都返回 nil（调用方必须改用官方通道，绝不无锁读缓存）。
    ///
    /// R11.32A5（Track 1）：`nil` 本身不是错误来源；需要区分「锁不支持 / 真实争用 /
    /// 权限不足」的调用方必须用 `beginResult`，禁止再从 nil 猜原因。
    static func begin(rootURL: URL) -> PrewarmCacheReadGuard? {
        switch beginResult(rootURL: rootURL) {
        case .success(let guardHandle): return guardHandle
        case .failure: return nil
        }
    }

    /// R11.32A5（Track 1）：结构化锁结果——根治「锁错误被压成 nil →
    /// 一律误报另一任务清理」的根因。
    static func beginResult(
        rootURL: URL
    ) -> Result<PrewarmCacheReadGuard, PrewarmLockError> {
        let handle: PrewarmFileLockHandle
        do {
            handle = try PrewarmFileLock.acquire(
                at: PrewarmLockFiles.storeLockURL(rootURL: rootURL),
                mode: .shared)
        } catch let error as PrewarmLockError {
            return .failure(error)
        } catch {
            return .failure(.unavailable(
                PrewarmLockFiles.storeLockURL(rootURL: rootURL).path, EIO))
        }
        guard PrewarmUsageRegistry.shared.beginReader() else {
            handle.release()
            // 进程内删除独占在进行：这是真实争用，不是权限问题。
            return .failure(.busy(
                PrewarmLockFiles.storeLockURL(rootURL: rootURL).path))
        }
        return .success(PrewarmCacheReadGuard(fileLock: handle))
    }

    func end() {
        lock.lock()
        defer { lock.unlock() }
        guard !ended else { return }
        ended = true
        PrewarmUsageRegistry.shared.endReader()
        fileLock.release()
    }

    deinit { end() }
}

// MARK: - R11.31.7（A4-3）pending-prewarm.json 原子对账日志

struct PrewarmPendingEntry: Codable, Equatable, Sendable {
    var path: String
    var sourceSize: Int64
    var sampleDigest: String
    var generation: String
    var state: String
    var autoAttempts: Int
    var userCancelled: Bool
}

struct PrewarmPendingLoadResult: Equatable, Sendable {
    var entries: [PrewarmPendingEntry]
    var corruptBackupPath: String?
    var issues: [String]
}

/// `schemaVersion = 1` 的 pending 日志。字段名固定：
/// `{path, sourceSize, sampleDigest, generation, state, autoAttempts, userCancelled}`。
struct PrewarmPendingJournal: Sendable {
    static let schemaVersion = 1
    static let maximumAutoAttempts = 1

    let rootURL: URL
    let fsyncObserver: (@Sendable (String) -> Void)?

    init(
        rootURL: URL,
        fsyncObserver: (@Sendable (String) -> Void)? = nil
    ) {
        self.rootURL = rootURL
        self.fsyncObserver = fsyncObserver
    }

    var fileURL: URL {
        rootURL.appendingPathComponent("pending-prewarm.json")
    }

    var corruptBackupURL: URL {
        rootURL.appendingPathComponent("pending-prewarm.json.corrupt")
    }

    private struct FileBody: Codable {
        var schemaVersion: Int
        var entries: [PrewarmPendingEntry]
    }

    /// 读取并对账。损坏 JSON 原样保留为 `.corrupt` 并报告，绝不静默丢弃。
    func load() -> PrewarmPendingLoadResult {
        var result = PrewarmPendingLoadResult(
            entries: [], corruptBackupPath: nil, issues: [])
        var info = stat()
        guard lstat(fileURL.path, &info) == 0 else {
            if errno != ENOENT {
                result.issues.append("无法访问 pending-prewarm.json（errno \(errno)）")
            }
            return result
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            result.issues.append("pending-prewarm.json 不是普通文件，已忽略")
            return result
        }
        guard Int64(info.st_size) <= 64 * 1024 * 1024 else {
            result.issues.append("pending-prewarm.json 体积异常，已忽略")
            return result
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            result.issues.append(
                "pending-prewarm.json 暂时无法读取：\(error.localizedDescription)")
            return result
        }
        let body: FileBody
        do {
            body = try JSONDecoder().decode(FileBody.self, from: data)
        } catch {
            result.issues.append("pending-prewarm.json 损坏，已保留为 .corrupt")
            result.corruptBackupPath = quarantineCorruptFile()
            return result
        }
        guard body.schemaVersion == Self.schemaVersion else {
            result.issues.append(
                "pending-prewarm.json schemaVersion 不受支持：\(body.schemaVersion)，已保留为 .corrupt")
            result.corruptBackupPath = quarantineCorruptFile()
            return result
        }
        result.entries = body.entries.filter {
            !$0.path.isEmpty && $0.sourceSize >= 0
        }
        return result
    }

    private func quarantineCorruptFile() -> String? {
        let fm = FileManager.default
        try? fm.removeItem(at: corruptBackupURL)
        do {
            try fm.moveItem(at: fileURL, to: corruptBackupURL)
            return corruptBackupURL.path
        } catch {
            return nil
        }
    }

    /// 原子写 + fsync 文件与父目录。
    func save(_ entries: [PrewarmPendingEntry]) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: rootURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = FileBody(
            schemaVersion: Self.schemaVersion,
            entries: entries)
        let data: Data
        do {
            data = try encoder.encode(body)
        } catch {
            throw PrewarmBundleError.indexWriteFailed("pending JSON 编码失败")
        }
        let tempURL = rootURL.appendingPathComponent(
            "pending-prewarm.json.tmp-\(UUID().uuidString)")
        let descriptor = tempURL.path.withCString { pointer in
            open(pointer,
                 O_CREAT | O_WRONLY | O_TRUNC | O_CLOEXEC | O_NOFOLLOW,
                 0o600)
        }
        guard descriptor >= 0 else {
            throw PrewarmBundleError.indexWriteFailed(
                "无法创建 pending 临时文件（errno \(errno)）")
        }
        var closed = false
        defer {
            if !closed { close(descriptor) }
            try? fm.removeItem(at: tempURL)
        }
        let written: Bool = data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = write(
                    descriptor,
                    raw.baseAddress!.advanced(by: offset),
                    raw.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += count
            }
            return true
        }
        guard written, fsync(descriptor) == 0 else {
            throw PrewarmBundleError.indexWriteFailed("pending 写入/fsync 失败")
        }
        close(descriptor)
        closed = true
        fsyncObserver?("file")
        guard tempURL.path.withCString({ sourcePointer in
            fileURL.path.withCString { destinationPointer in
                rename(sourcePointer, destinationPointer)
            }
        }) == 0 else {
            throw PrewarmBundleError.indexWriteFailed(
                "pending 原子 rename 失败（errno \(errno)）")
        }
        let directoryDescriptor = rootURL.path.withCString { pointer in
            open(pointer, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        if directoryDescriptor >= 0 {
            _ = fsync(directoryDescriptor)
            close(directoryDescriptor)
        }
        fsyncObserver?("parent")
    }

    func upsert(_ entry: PrewarmPendingEntry) throws {
        var entries = load().entries
        entries.removeAll { $0.path == entry.path }
        entries.append(entry)
        try save(entries)
    }

    func remove(path: String) throws {
        var entries = load().entries
        entries.removeAll { $0.path == path }
        try save(entries)
    }

    /// 取消必须持久化；同一 generation 的旧代次会被忽略。
    func markUserCancelled(path: String) throws {
        var entries = load().entries
        guard let index = entries.firstIndex(where: { $0.path == path }) else {
            return
        }
        entries[index].userCancelled = true
        entries[index].state = "cancelled"
        try save(entries)
    }

    /// 自动重试前**先持久化**占用额度；已用尽 / 已取消 / 代次不符返回 false。
    func consumeAutoAttempt(path: String, generation: String) -> Bool {
        var entries = load().entries
        guard let index = entries.firstIndex(where: {
            $0.path == path && $0.generation == generation
        }) else { return false }
        guard !entries[index].userCancelled,
              entries[index].autoAttempts < Self.maximumAutoAttempts else {
            return false
        }
        entries[index].autoAttempts += 1
        entries[index].state = "retrying"
        do {
            try save(entries)
            return true
        } catch {
            return false
        }
    }
}

enum PrewarmStartupAuditStep: String, Equatable, Sendable, CaseIterable {
    case restoreOrphans
    case cleanup
    /// R11.31.8（D5）：旧 schema 记录的真实重新验证。严格位于 cleanup 之后、
    /// pending 之前，确保历史缓存有可达的自愈入口。
    case legacyVerification
    case pending
}

struct PrewarmStartupAuditReport: Equatable, Sendable {
    var order: [PrewarmStartupAuditStep] = []
    var restoredOrphanBundleKeys: [String] = []
    var removedBundleKeys: [String] = []
    var removedTempDirectoryNames: [String] = []
    var cleanupSkippedReason: String? = nil
    var pendingCorruptBackupPath: String? = nil
    var pendingDeferredPaths: [String] = []
    var pendingRetriedPaths: [String] = []
    var pendingCompletedPaths: [String] = []
    /// R11.31.8（D5）：旧记录后台重新验证的结果（按 bundleKey 逐项记录）。
    var legacyVerifiedBundleKeys: [String] = []
    var legacyRejectedBundleKeys: [String] = []
    var legacyDeferredBundleKeys: [String] = []
    var issues: [String] = []
}

/// R11.31.12：迁移字节进度节流器（后台块回调 → ≤200ms 主线程发布）。
final class MigrationProgressReporter: @unchecked Sendable {
    private weak var manager: PrewarmBundleManager?
    private let lock = NSLock()
    private var copied: Int64 = 0
    private var total: Int64 = 0
    private var lastEmit = Date.distantPast
    private var lastCopied: Int64 = 0
    private var lastTime = Date()
    private var speed: Double = 0
    private var currentBundle = ""
    private var totalBundles = 0

    init(manager: PrewarmBundleManager) { self.manager = manager }

    var copiedBytes: Int64 { lock.lock(); defer { lock.unlock() }; return copied }
    var bytesPerSecond: Double { lock.lock(); defer { lock.unlock() }; return speed }

    func begin(totalBytes: Int64, totalBundles bundleCount: Int) {
        lock.lock()
        total = max(0, totalBytes)
        copied = 0
        totalBundles = bundleCount
        lastCopied = 0
        lastTime = Date()
        lastEmit = .distantPast
        speed = 0
        currentBundle = ""
        lock.unlock()
    }

    func setCurrentBundle(_ name: String) {
        lock.lock(); currentBundle = name; lock.unlock()
        emit(force: true)
    }

    func add(_ deltaBytes: Int64) {
        guard deltaBytes > 0 else { return }
        lock.lock()
        copied += deltaBytes
        let now = Date()
        let elapsed = now.timeIntervalSince(lastTime)
        if elapsed >= 0.15 {
            let instant = Double(copied - lastCopied) / elapsed
            speed = speed == 0 ? instant : speed * 0.7 + instant * 0.3
            lastCopied = copied
            lastTime = now
        }
        lock.unlock()
        emit(force: copied >= total)
    }

    private func emit(force: Bool) {
        lock.lock()
        let now = Date()
        guard force || now.timeIntervalSince(lastEmit) >= 0.2 else {
            lock.unlock(); return
        }
        lastEmit = now
        let copied = copied
        let total = total
        let speed = speed
        let name = currentBundle
        let manager = manager
        lock.unlock()
        Task { @MainActor [weak manager] in
            manager?.applyMigrationProgress(
                copiedBytes: copied,
                totalBytes: total,
                bytesPerSecond: speed,
                currentBundle: name)
        }
    }
}
