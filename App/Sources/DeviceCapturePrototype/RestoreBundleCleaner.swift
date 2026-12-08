import Darwin
import Foundation

// MARK: - 白名单父目录
//
// Module 4：Apple Configurator 恢复临时目录清理。
//
// 只允许三个**精确**的父目录，且只处理它们的**直接子项**：
//   1. `~/Library/Containers/com.apple.configurator.xpc.DeviceService/Data/tmp`
//   2. `/private/tmp`
//   3. `FileManager.default.temporaryDirectory`（即 $TMPDIR）
//
// R11.31.10（Track B）：在父目录 1 下**单列**精确子目录
// `Data/tmp/TemporaryItems`，只处理其中**可识别**的恢复残留
// （`PersonalizedBundleRestore` 与 UUID 临时目录）；未知条目保留并提示，
// 绝不清空整个 `Data/tmp`，也不触碰同级的其它 Configurator 数据。
//
// 不向上递归（绝不枚举 `~/Library/Containers`、`/private/var` 等上层目录），也
// 不触碰 IPSW、Blueprints、备份或任何客户数据；`restore_bundle_*` 候选名必须
// 匹配 `^restore_bundle_[A-Za-z0-9._-]+$`。
enum RestoreBundleParentID: String, CaseIterable, Equatable, Sendable {
    case configuratorDeviceServiceTmp
    case privateTmp
    case userTemporaryDirectory

    var displayName: String {
        switch self {
        case .configuratorDeviceServiceTmp:
            return "Apple Configurator 设备服务临时目录"
        case .privateTmp:
            return "/private/tmp"
        case .userTemporaryDirectory:
            return "用户临时目录（$TMPDIR）"
        }
    }
}

struct RestoreBundleParent: Equatable, Sendable {
    let id: RestoreBundleParentID
    let url: URL

    /// 三个精确白名单父目录；顺序稳定，供 UI/证据引用。
    static func productionParents() -> [RestoreBundleParent] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let configurator = home.appendingPathComponent(
            "Library/Containers/com.apple.configurator.xpc.DeviceService/Data/tmp",
            isDirectory: true)
        let privateTmp = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        let userTmp = FileManager.default.temporaryDirectory
        return [
            RestoreBundleParent(id: .configuratorDeviceServiceTmp, url: configurator),
            RestoreBundleParent(id: .privateTmp, url: privateTmp),
            RestoreBundleParent(id: .userTemporaryDirectory, url: userTmp),
        ]
    }
}

// MARK: - TemporaryItems（精确单列子目录，不新增白名单父目录）
//
// `TemporaryItems` 是 `DeviceService/Data/tmp` 下的**精确**子目录，复用
// `.configuratorDeviceServiceTmp` 的父目录身份（`productionParents()` 与
// `allCases` 仍是三个精确父目录），只额外扫描这一个子目录的直接子项，
// 绝不清空整个 `Data/tmp`。
enum RestoreBundleTemporaryItems {
    static let directoryName = "TemporaryItems"

    static func url(under parent: URL) -> URL {
        parent.appendingPathComponent(directoryName, isDirectory: true)
    }
}

/// `TemporaryItems` 内**可识别**的恢复残留名称规则：
/// - 精确 `PersonalizedBundleRestore`（可带 `-`/`_` + UUID 后缀）；
/// - 纯 UUID 临时目录（大小写十六进制均可）。
///
/// 其它任何条目都是未知内容：必须保留并显式提示，绝不当成候选删除。
enum RestoreBundleTemporaryItemsResidual {
    static let personalizedBundleName = "PersonalizedBundleRestore"

    static func isKnownResidualName(_ raw: String) -> Bool {
        guard RestoreBundleBundleName.isDirectChildName(raw),
              raw.count <= RestoreBundleBundleName.maximumLength else {
            return false
        }
        if raw == personalizedBundleName { return true }
        for separator in ["-", "_"] {
            let prefix = personalizedBundleName + separator
            if raw.hasPrefix(prefix) {
                return isUUID(raw.dropFirst(prefix.count))
            }
        }
        return isUUID(raw[raw.startIndex...])
    }

    private static func isUUID(_ raw: Substring) -> Bool {
        let candidate = String(raw)
        guard candidate.count == 36 else { return false }
        let parts = candidate.split(
            separator: "-",
            omittingEmptySubsequences: false)
        guard parts.count == 5,
              parts.map(\.count) == [8, 4, 4, 4, 12] else {
            return false
        }
        return parts.allSatisfy { part in
            part.allSatisfy { $0.isHexDigit }
        }
    }
}

/// 绝不顺带触碰的 MRA 自身目录（在制任务目录 / 原始日志归档 / 预热包等）。
///
/// 清理器只扫描四个精确容器的直接子项，本规则是额外的纵深防御：即使候选名
/// 罕见地撞上 MRA 目录名或路径落在 MRA 根目录内，也一律拒绝。
enum RestoreBundleProtectedMRAArtifact {
    static let directoryNames: Set<String> = [
        "RestoreStaging",
        "RestoreRawArchives",
        "PrewarmBundles",
        "Sessions",
        "MRA_DeviceCapture_Prototype",
    ]

    static let namePrefixes = [
        "MRA-Prewarm-",
        "MRA-Restore-",
        "MRA_DeviceCapture_Prototype",
    ]

    static func isProtectedName(_ name: String) -> Bool {
        if directoryNames.contains(name) { return true }
        return namePrefixes.contains { name.hasPrefix($0) }
    }

    /// 生产环境的 MRA 根目录：原始日志归档（RestoreRawArchives）、在制任务
    /// 目录（RestoreStaging / Sessions）与预热包都不在其中被删除。
    static func productionRoots(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        [
            AppSupportLocations.directory(),
            home.appendingPathComponent(
                "Library/Application Support/MRA", isDirectory: true),
            home.appendingPathComponent(
                "Library/Caches/com.mra.devicecontrol", isDirectory: true),
        ]
    }

    static func isInsideProtectedRoot(_ url: URL, roots: [URL]) -> Bool {
        guard !roots.isEmpty else { return false }
        let path = url.standardizedFileURL.path
        for root in roots {
            let rootPath = root.standardizedFileURL.path
            if rootPath.isEmpty { continue }
            if path == rootPath { return true }
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            if path.hasPrefix(prefix) { return true }
        }
        return false
    }
}


/// 候选目录名规则：`^restore_bundle_[A-Za-z0-9._-]+$`。
enum RestoreBundleBundleName {
    static let prefix = "restore_bundle_"
    static let pattern = "^restore_bundle_[A-Za-z0-9._-]+$"
    static let maximumLength = 255

    static func isValid(_ raw: String) -> Bool {
        guard raw.hasPrefix(prefix),
              raw.count <= maximumLength,
              raw.count > prefix.count else { return false }
        return raw.dropFirst(prefix.count).utf8.allSatisfy { byte in
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F, 0x2D, 0x2E:
                return true
            default:
                return false
            }
        }
    }

    /// 父目录的直接子项名必须等于候选目录名（防御路径拼接）。
    static func isDirectChildName(_ name: String) -> Bool {
        !name.isEmpty
            && name != "."
            && name != ".."
            && !name.contains("/")
            && !name.contains("\0")
    }
}

// MARK: - 扫描模型
struct RestoreBundleCandidate: Equatable, Sendable {
    let parentID: RestoreBundleParentID
    /// 目标类别：`restore_bundle_*` 或 `TemporaryItems` 内可识别残留。
    var kind: ConfiguratorCleanupTargetKind
    let name: String
    let url: URL
    /// 直接包含该候选的精确目录（白名单父目录或 `TemporaryItems`）。
    var containerURL: URL
    /// 容器在扫描时的 `dev` / `inode`：删除前复核容器没有被替换。
    let containerDeviceID: UInt64
    let containerFileID: UInt64
    /// D-03：后台递归统计的真实体积。`sizeMeasured == false` 表示尚未统计
    /// （旧逻辑用目录自身 `st_size`，已被真实统计替换）。
    var sizeEstimate: ConfiguratorDirectorySizeEstimate
    var sizeMeasured: Bool
    let modifiedAt: Date
    let deviceID: UInt64
    let fileID: UInt64

    /// 兼容旧调用：逻辑体积以真实统计为准（不再取目录自身 `st_size`）。
    var logicalBytes: Int64 { sizeEstimate.logicalBytes }
}

enum RestoreBundleRejectionReason: Equatable, Sendable {
    case nameMismatch
    case notDirectChild
    case symbolicLink
    case notDirectory
    case foreignOwner(uid: UInt32, expected: UInt32)
    case cooling(remainingSeconds: Int)
    case modificationTimeUnknown
    case permissionDenied
    case unreadable(code: Int32)
    /// R11.31.10：候选名或路径命中 MRA 自身目录（在制任务/原始日志归档等）。
    case protectedMRAArtifact
}

struct RestoreBundleRejection: Equatable, Sendable {
    let parentID: RestoreBundleParentID
    let name: String
    let reason: RestoreBundleRejectionReason
}

enum RestoreBundleParentScanStatus: Equatable, Sendable {
    case scanned
    case missing
    case permissionDenied
    case symbolicLink
    case notDirectory
    case failed(String)
}

enum RestoreBundleParentAccess: Equatable, Sendable {
    case directory
    case missing
    case permissionDenied
    case symbolicLink
    case notDirectory
    case failed(code: Int32)
}

/// `TemporaryItems` 内**无法识别**的条目：只展示、永不删除。
struct RestoreBundleProtectedEntry: Equatable, Sendable {
    let name: String
    let isDirectory: Bool
}

/// 单列的 `TemporaryItems` 观察结果（仅在 `.configuratorDeviceServiceTmp` 下）。
struct RestoreBundleTemporaryItemsObservation: Equatable, Sendable {
    let url: URL
    let status: RestoreBundleParentScanStatus
    var candidates: [RestoreBundleCandidate]
    let rejections: [RestoreBundleRejection]
    /// 未知条目：必须保留，UI 明确提示「不删除」。
    let protectedEntries: [RestoreBundleProtectedEntry]
}

struct RestoreBundleParentObservation: Equatable, Sendable {
    let parent: RestoreBundleParent
    let status: RestoreBundleParentScanStatus
    var candidates: [RestoreBundleCandidate]
    let rejections: [RestoreBundleRejection]
    /// R11.31.10：仅 `.configuratorDeviceServiceTmp` 有值。
    var temporaryItems: RestoreBundleTemporaryItemsObservation? = nil

    /// 父目录直接子项 + 单列 `TemporaryItems` 的候选。
    var allCandidates: [RestoreBundleCandidate] {
        candidates + (temporaryItems?.candidates ?? [])
    }

    var allRejections: [RestoreBundleRejection] {
        rejections + (temporaryItems?.rejections ?? [])
    }
}

// MARK: - 进程/操作/FDA 门禁模型
//
// 删除前必须确认没有正在使用这些临时目录的进程；进程列表未知时按最保守处理
// （fail-closed，拒绝删除），而不是猜测。
enum RestoreBundleProcessGate: Equatable, Sendable {
    case clear
    case active(names: [String])
    case unknown

    var isClear: Bool { self == .clear }
}

enum RestoreBundleOperationGate: Equatable, Sendable {
    case idle
    case busy(operation: String)
}

/// R11.31.10（D-02）：跨进程恢复状态门禁。
///
/// 活跃租约 / 在制事务 / 未决 `UNKNOWN` / 状态无法确定 ⇒ 一律拒绝删除。
enum RestoreBundleRestoreGate: Equatable, Sendable {
    case clear
    case leaseActive(reason: String)
    case transactionInProgress(reason: String)
    case unknownTransaction(reason: String)
    case inspectionFailed(reason: String)

    var isClear: Bool { self == .clear }

    var blockingReason: String? {
        switch self {
        case .clear: return nil
        case .leaseActive(let reason): return reason
        case .transactionInProgress(let reason): return reason
        case .unknownTransaction(let reason): return reason
        case .inspectionFailed(let reason): return reason
        }
    }
}

/// R11.31.10（D-02）：删除执行期间的独占结果。
///
/// `.acquired` 表示已持有权威 Restore 租约：既确认当前没有 Restore 在跑，
/// 也在删除结束前排斥新的 MRA Restore 启动。
enum RestoreBundleDeletionExclusion: Equatable, Sendable {
    case acquired
    case failed(reason: String)

    var isAcquired: Bool { self == .acquired }

    var failureReason: String? {
        if case .failed(let reason) = self { return reason }
        return nil
    }
}

enum RestoreBundleFullDiskAccessState: Equatable, Sendable {
    case notRequired
    case granted
    case denied(parentID: RestoreBundleParentID?)
    case unknown
}

/// FDA 指引状态模型。按钮/重启语义由 UI 负责；本模型只声明事实与安全含义：
/// 授予完全磁盘访问权限后，正在运行的 App 可能仍持有旧的 TCC 决策，因此需要
/// 重新启动 App（`requiresRelaunchAfterGrant`）。
struct RestoreBundleCleanerGuidance: Equatable, Sendable {
    let fullDiskAccess: RestoreBundleFullDiskAccessState
    let title: String
    let detail: String
    let offersOpenFullDiskAccessSettings: Bool
    let requiresRelaunchAfterGrant: Bool
}

// MARK: - 清理结果
struct RestoreBundleScanResult: Equatable, Sendable {
    let scannedAt: Date
    var parents: [RestoreBundleParentObservation]
    let processGate: RestoreBundleProcessGate
    let operationGate: RestoreBundleOperationGate
    /// D-02：跨进程恢复状态（租约/在制事务/UNKNOWN）。
    let restoreGate: RestoreBundleRestoreGate
    let guidance: RestoreBundleCleanerGuidance

    var candidates: [RestoreBundleCandidate] {
        parents.flatMap(\.allCandidates)
    }

    var rejections: [RestoreBundleRejection] {
        parents.flatMap(\.allRejections)
    }

    /// 单列的 `TemporaryItems` 观察结果（父目录 1 下）。
    var temporaryItemsObservation: RestoreBundleTemporaryItemsObservation? {
        parents.first { $0.parent.id == .configuratorDeviceServiceTmp }?
            .temporaryItems
    }

    /// `TemporaryItems` 内必须保留、只提示不删除的未知条目。
    var protectedTemporaryItems: [RestoreBundleProtectedEntry] {
        temporaryItemsObservation?.protectedEntries ?? []
    }

    var totalLogicalBytes: Int64 {
        candidates.reduce(0) { $0 + $1.sizeEstimate.logicalBytes }
    }

    var totalAllocatedBytes: Int64 {
        candidates.reduce(0) { $0 + $1.sizeEstimate.allocatedBytes }
    }

    var unreadableEntryCount: Int {
        candidates.reduce(0) { $0 + $1.sizeEstimate.unreadableEntryCount }
    }

    /// 仍有候选未完成后台体积统计。
    var hasUnmeasuredSizes: Bool {
        candidates.contains { !$0.sizeMeasured }
    }

    /// 体积标注为估算：统计不完整或尚未统计。
    var isSizeEstimate: Bool {
        hasUnmeasuredSizes
            || candidates.contains { $0.sizeEstimate.isEstimate }
    }

    var reclaimableSizeEstimate: ConfiguratorDirectorySizeEstimate {
        ConfiguratorDirectorySizeEstimate(
            logicalBytes: totalLogicalBytes,
            allocatedBytes: totalAllocatedBytes,
            unreadableEntryCount: unreadableEntryCount,
            isEstimate: isSizeEstimate)
    }

    /// 只有进程门禁、操作门禁与跨进程恢复门禁都明确放行时才允许删除。
    var allowsDeletion: Bool {
        processGate.isClear
            && operationGate == .idle
            && restoreGate.isClear
    }
}

enum RestoreBundleDeleteRefusal: Equatable, Sendable {
    case parentUnavailable(RestoreBundleParentID)
    case unsafeCandidate
    case symbolicLink
    case notDirectory
    case foreignOwner
    case stillCooling(remainingSeconds: Int)
    case coolingUnknown
    case candidateChanged
    case processActive(names: [String])
    case processStateUnknown
    case operationBusy(String)
    /// D-02：跨进程租约/在制事务/UNKNOWN 阻断。
    case restoreBlocked(RestoreBundleRestoreGate)
    /// D-02：无法取得删除期独占租约（无法排斥新 Restore 启动）。
    case deletionExclusionUnavailable(reason: String)
    /// 候选名/路径命中 MRA 自身目录，绝不触碰。
    case protectedMRAArtifact
    /// R11.31.11：同一清理器的异步删除正在进行，并发二次触发被防重入拒绝。
    case cleanupInProgress
}

enum RestoreBundleCleanOutcome: Equatable, Sendable {
    case deleted(reclaimedBytes: Int64)
    case refused(RestoreBundleDeleteRefusal)
    case failed(RestoreBundleDeleteError)
}

struct RestoreBundleCleanItemResult: Equatable, Sendable {
    let candidate: RestoreBundleCandidate
    let outcome: RestoreBundleCleanOutcome
}

struct RestoreBundleCleanReport: Equatable, Sendable {
    let items: [RestoreBundleCleanItemResult]
    let guidance: RestoreBundleCleanerGuidance

    var deletedItems: [RestoreBundleCleanItemResult] {
        items.filter {
            if case .deleted = $0.outcome { return true }
            return false
        }
    }

    var refusedItems: [RestoreBundleCleanItemResult] {
        items.filter {
            if case .refused = $0.outcome { return true }
            return false
        }
    }

    var failedItems: [RestoreBundleCleanItemResult] {
        items.filter {
            if case .failed = $0.outcome { return true }
            return false
        }
    }

    var reclaimedBytes: Int64 {
        deletedItems.reduce(0) { total, item in
            if case .deleted(let bytes) = item.outcome { return total + bytes }
            return total
        }
    }

    /// D-02：被跨进程恢复门禁阻断（而非候选本身不安全）。
    var restoreBlockedItems: [RestoreBundleCleanItemResult] {
        items.filter {
            if case .refused(.restoreBlocked) = $0.outcome { return true }
            return false
        }
    }

    var summaryText: String {
        if items.isEmpty { return "没有可清理的 restore_bundle 临时目录。" }
        var parts: [String] = []
        if !deletedItems.isEmpty {
            parts.append(
                "已清理 \(deletedItems.count) 个临时目录，回收 \(reclaimedBytes) 字节")
        }
        if !refusedItems.isEmpty {
            parts.append("跳过 \(refusedItems.count) 个（规则/冷却/进程保护）")
        }
        if !failedItems.isEmpty {
            parts.append("失败 \(failedItems.count) 个")
        }
        if parts.isEmpty { return "没有可清理的 restore_bundle 临时目录。" }
        return parts.joined(separator: "；") + "。"
    }

    /// 逐项反馈：每个候选项的实际释放结果（含拒绝/失败原因）。
    var detailedSummaryText: String {
        guard !items.isEmpty else { return summaryText }
        var lines = [summaryText]
        for item in items {
            lines.append(
                "• " + item.candidate.name + "：" + Self.outcomeText(item.outcome))
        }
        return lines.joined(separator: "\n")
    }

    static func outcomeText(_ outcome: RestoreBundleCleanOutcome) -> String {
        switch outcome {
        case .deleted(let bytes):
            return "已永久删除，回收 " + "\(bytes)" + " 字节"
        case .refused(let reason):
            return "已跳过：" + refusalText(reason)
        case .failed(let error):
            return "失败：" + failureText(error)
        }
    }

    static func refusalText(_ refusal: RestoreBundleDeleteRefusal) -> String {
        switch refusal {
        case .parentUnavailable(let parentID):
            return "白名单父目录不可用（\(parentID.displayName)）"
        case .unsafeCandidate: return "候选路径/名称不在白名单"
        case .symbolicLink: return "符号链接（拒绝跟随）"
        case .notDirectory: return "不是目录"
        case .foreignOwner: return "属主不是当前用户"
        case .stillCooling(let remainingSeconds):
            return "冷却中（剩余 \(max(0, remainingSeconds)) 秒）"
        case .coolingUnknown: return "冷却状态未知"
        case .candidateChanged: return "候选已被替换（dev/inode 变化）"
        case .processActive(let names):
            return "仍有相关进程在运行：" + names.joined(separator: "、")
        case .processStateUnknown: return "进程状态未知（保守拒绝）"
        case .operationBusy(let operation):
            return "App 有操作占用：" + operation
        case .restoreBlocked(let gate):
            return "恢复门禁阻断：" + (gate.blockingReason ?? "状态未知")
        case .deletionExclusionUnavailable(let reason):
            return "无法取得删除期独占：" + reason
        case .protectedMRAArtifact:
            return "命中 MRA 自身目录（在制任务/原始日志归档），绝不触碰"
        case .cleanupInProgress:
            return "清理正在执行中，已忽略重复触发"
        }
    }

    static func failureText(_ error: RestoreBundleDeleteError) -> String {
        switch error {
        case .permissionDenied(let path, let code):
            return "权限不足（errno \(code)）：" + path
        case .notFound(let path): return "目标已消失：" + path
        case .symbolicLink(let path): return "符号链接：" + path
        case .notDirectory(let path): return "不是目录：" + path
        case .unsafePath(let path): return "不安全路径：" + path
        case .unexpected(let path, let code):
            return "未预期错误（errno \(code)）：" + path
        }
    }
}

// MARK: - 删除错误（EPERM/EACCES 与 ENOENT 必须可区分）
enum RestoreBundleDeleteError: Error, Equatable, Sendable {
    /// EPERM / EACCES：权限不足。`code` 保留原始 errno，便于诊断是哪一种。
    case permissionDenied(path: String, code: Int32)
    /// ENOENT：目标在扫描后消失（竞态）。
    case notFound(path: String)
    case symbolicLink(path: String)
    case notDirectory(path: String)
    case unsafePath(path: String)
    case unexpected(path: String, code: Int32)

    var isPermissionDenied: Bool {
        if case .permissionDenied = self { return true }
        return false
    }

    var isNotFound: Bool {
        if case .notFound = self { return true }
        return false
    }

    static func classify(errno code: Int32, path: String) -> RestoreBundleDeleteError {
        switch code {
        case ENOENT:
            return .notFound(path: path)
        case EPERM, EACCES:
            return .permissionDenied(path: path, code: code)
        case ELOOP:
            return .symbolicLink(path: path)
        case ENOTDIR:
            return .notDirectory(path: path)
        default:
            return .unexpected(path: path, code: code)
        }
    }
}

// MARK: - POSIX 辅助
enum RestoreBundlePOSIX {
    static let coolingSeconds: TimeInterval = 10 * 60

    static func canonicalPath(of url: URL) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let resolved = url.path.withCString { realpath($0, &buffer) }
        guard resolved != nil else { return nil }
        return String(cString: buffer)
    }

    static func modificationDate(_ info: stat) -> Date {
        Date(timeIntervalSince1970:
            TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
    }

    enum ModificationTimeScan: Equatable, Sendable {
        case known(Date)
        /// 深度上限、条目预算或任意子树读取失败 ⇒ 冷却状态未知，必须 fail-closed。
        case unknown

        var date: Date? {
            if case .known(let date) = self { return date }
            return nil
        }
    }

    /// 候选目录及其子文件的最新 mtime。只在候选目录内部做有界遍历，
    /// 不跟随符号链接；父目录绝不递归。任何深度/预算/读取失败均返回 unknown，
    /// 调用方必须拒删，绝不能回退为目录自身 mtime。
    static func latestModificationDate(
        in root: URL,
        maxDepth: Int = 12,
        budget: Int = 20_000
    ) -> ModificationTimeScan {
        guard maxDepth >= 0, budget > 0 else { return .unknown }
        var remaining = budget

        func visit(_ url: URL, depth: Int) -> ModificationTimeScan {
            guard remaining > 0 else { return .unknown }
            remaining -= 1
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return .unknown }
            let type = info.st_mode & S_IFMT
            // Internal symlinks are not followed and do not make the scan
            // unknown; the O_NOFOLLOW deletion primitive will unlink them.
            if type == S_IFLNK {
                return .known(Date(timeIntervalSince1970: 0))
            }
            let selfTime = modificationDate(info)
            guard type == S_IFDIR else { return .known(selfTime) }
            // A directory at the depth ceiling may still contain children we
            // cannot inspect; fail closed instead of treating its own mtime as
            // the newest.
            guard depth < maxDepth else { return .unknown }
            guard let names = try? FileManager.default.contentsOfDirectory(
                atPath: url.path) else { return .unknown }
            var latest = selfTime
            for (index, name) in names.enumerated() {
                guard !name.contains("/"), name != ".", name != ".." else { continue }
                if remaining <= 0 {
                    // More entries remain unvisited.
                    if index < names.count { return .unknown }
                    break
                }
                switch visit(url.appendingPathComponent(name), depth: depth + 1) {
                case .unknown:
                    return .unknown
                case .known(let child):
                    if child > latest { latest = child }
                }
            }
            return .known(latest)
        }
        return visit(root, depth: 0)
    }

    /// 只 lstat 最终组件；符号链接单独分类（绝不跟随）。
    static func liveParentAccess(_ url: URL) -> RestoreBundleParentAccess {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            switch errno {
            case ENOENT: return .missing
            case EPERM, EACCES: return .permissionDenied
            default: return .failed(code: errno)
            }
        }
        let type = info.st_mode & S_IFMT
        if type == S_IFLNK { return .symbolicLink }
        guard type == S_IFDIR else { return .notDirectory }
        return .directory
    }

    /// 父目录的直接子项名（不递归、不跟随符号链接）。
    static func listDirectChildNames(of parent: URL) throws -> [String] {
        let descriptor = open(
            parent.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw RestoreBundleDeleteError.classify(
                errno: errno,
                path: parent.path)
        }
        guard let directory = fdopendir(descriptor) else {
            let code = errno
            close(descriptor)
            throw RestoreBundleDeleteError.classify(errno: code, path: parent.path)
        }
        defer { closedir(directory) }

        var names: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(
                    to: CChar.self,
                    capacity: Int(MAXNAMLEN) + 1
                ) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            if !RestoreBundleBundleName.isDirectChildName(name) { continue }
            names.append(name)
        }
        return names
    }

    /// 恢复相关进程名（绝对路径形态）。返回 nil 表示无法确定（fail-closed）。
    /// 只读取进程名，不接触设备、不发送信号。
    static func liveProcessNames() -> [String]? {
        // R11.32A2（Fix 2.2）：与 ConfiguratorStorageScanner 统一口径 ——
        // `ps` 只用于枚举 PID，真实身份一律由 `proc_pidpath` 复核。
        ConfiguratorProcessIdentity.processPaths()
    }

    /// R11.31.10（D-02）：清理门禁的进程名来源。
    ///
    /// 1. `ps -axo comm=` 快照：覆盖 Apple Configurator / cfgutil /
    ///    MobileDeviceUpdater / DeviceService / AMRestore；
    /// 2. 内核 `proc_pidpath` 完整路径扫描：补齐 `ps comm` 可能截断的长进程名
    ///    （如 `mra-deep-restore-helper`）。
    ///
    /// 任一来源无法确定 ⇒ nil（fail-closed，调用方必须拒绝删除）。内核扫描
    /// 只看排他执行器（cfgutil / AMRestore / helper），不把 launchd 常驻的
    /// DeviceService 当成永久占用。
    static func liveRestoreRelevantProcessNames() -> [String]? {
        guard let snapshot = liveProcessNames() else { return nil }
        guard let exclusive = RestoreProcessLease.runningRestoreProcessNames(
            includePersistentSystemServices: false) else {
            return nil
        }
        var merged = snapshot
        for name in exclusive where !merged.contains(name) {
            merged.append(name)
        }
        return merged
    }

    // MARK: R11.31.10（D-02）跨进程租约探测

    /// 探测权威 Restore 租约是否被**其它**进程持有。
    ///
    /// 只做一次非阻塞 `flock` 探测：能取到锁 ⇒ 当前没有 Restore，立即释放；
    /// `EWOULDBLOCK` ⇒ 有进程持有。锁文件不存在 ⇒ 尚未创建，视为无人持有。
    /// 优先用读写描述符 + 独占锁；失败时退回只读描述符 + 共享锁（仍可识别
    /// 独占持有者），任何无法确定都返回 nil（fail-closed）。
    static func leaseHeldIndicator(lockURL: URL) -> Bool? {
        if let held = probeLeaseHeld(
            lockURL: lockURL,
            access: O_RDWR,
            lockMode: LOCK_EX) {
            return held
        }
        return probeLeaseHeld(
            lockURL: lockURL,
            access: O_RDONLY,
            lockMode: LOCK_SH)
    }

    private static func probeLeaseHeld(
        lockURL: URL,
        access: Int32,
        lockMode: Int32
    ) -> Bool? {
        var descriptor: Int32 = -1
        repeat {
            descriptor = open(lockURL.path, access | O_CLOEXEC | O_NOFOLLOW)
        } while descriptor < 0 && errno == EINTR
        if descriptor < 0 {
            return errno == ENOENT ? false : nil
        }
        defer { close(descriptor) }

        var fileInfo = stat()
        guard fstat(descriptor, &fileInfo) == 0,
              (fileInfo.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        var lockResult: Int32 = -1
        repeat {
            lockResult = flock(descriptor, lockMode | LOCK_NB)
        } while lockResult != 0 && errno == EINTR
        if lockResult == 0 {
            _ = flock(descriptor, LOCK_UN)
            return false
        }
        if errno == EWOULDBLOCK || errno == EAGAIN { return true }
        return nil
    }

    // MARK: R11.31.10（D-03）目录树真实体积统计

    /// 递归统计目录树的**逻辑字节**（常规文件 `st_size` 之和）与**已分配磁盘
    /// 字节**（全部条目的 `st_blocks * 512`，含目录与符号链接自身的块）。
    ///
    /// - 绝不跟随符号链接（`lstat` + `fstatat(AT_SYMLINK_NOFOLLOW)`）；
    /// - 任何 `lstat` / 目录读取失败都计入 `unreadableEntryCount` 并把结果标为
    ///   估算（`isEstimate == true`），绝不静默当作 0；
    /// - 达到深度上限或条目预算同样标为估算，并在 UI 明确提示；
    /// - 该函数是纯函数，可在后台线程执行（`isEstimate == false` 表示完整遍历）。
    static func estimateDirectorySize(
        at root: URL,
        maxDepth: Int = 64,
        budget: Int = 500_000
    ) -> ConfiguratorDirectorySizeEstimate {
        guard maxDepth >= 0, budget > 0 else {
            return ConfiguratorDirectorySizeEstimate(
                logicalBytes: 0,
                allocatedBytes: 0,
                unreadableEntryCount: 1,
                isEstimate: true)
        }

        var logicalBytes: Int64 = 0
        var allocatedBytes: Int64 = 0
        var unreadableEntryCount = 0
        var isEstimate = false
        var remaining = budget

        func visitDirectory(descriptor: Int32, depth: Int) {
            guard let directory = fdopendir(descriptor) else {
                close(descriptor)
                unreadableEntryCount += 1
                isEstimate = true
                return
            }
            defer { closedir(directory) }
            let directoryDescriptor = dirfd(directory)

            while let entry = readdir(directory) {
                if remaining <= 0 {
                    isEstimate = true
                    return
                }
                remaining -= 1
                let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                    pointer.withMemoryRebound(
                        to: CChar.self,
                        capacity: Int(MAXNAMLEN) + 1
                    ) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                var info = stat()
                guard fstatat(
                    directoryDescriptor,
                    name,
                    &info,
                    AT_SYMLINK_NOFOLLOW) == 0 else {
                    unreadableEntryCount += 1
                    isEstimate = true
                    continue
                }
                allocatedBytes += Int64(max(0, info.st_blocks)) * 512
                let type = info.st_mode & S_IFMT
                if type == S_IFDIR {
                    guard depth < maxDepth else {
                        isEstimate = true
                        continue
                    }
                    let childDescriptor = openat(
                        directoryDescriptor,
                        name,
                        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW,
                        0)
                    guard childDescriptor >= 0 else {
                        unreadableEntryCount += 1
                        isEstimate = true
                        continue
                    }
                    visitDirectory(
                        descriptor: childDescriptor,
                        depth: depth + 1)
                } else if type == S_IFREG {
                    logicalBytes += Int64(max(0, info.st_size))
                }
                // 符号链接/设备/管道等：只计入已分配块，绝不跟随内容。
            }
        }

        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0 else {
            return ConfiguratorDirectorySizeEstimate(
                logicalBytes: 0,
                allocatedBytes: 0,
                unreadableEntryCount: 1,
                isEstimate: true)
        }
        let rootType = rootInfo.st_mode & S_IFMT
        if rootType == S_IFLNK {
            return ConfiguratorDirectorySizeEstimate(
                logicalBytes: 0,
                allocatedBytes: Int64(max(0, rootInfo.st_blocks)) * 512,
                unreadableEntryCount: 0,
                isEstimate: false)
        }
        guard rootType == S_IFDIR else {
            return ConfiguratorDirectorySizeEstimate(
                logicalBytes: Int64(max(0, rootInfo.st_size)),
                allocatedBytes: Int64(max(0, rootInfo.st_blocks)) * 512,
                unreadableEntryCount: 0,
                isEstimate: false)
        }
        allocatedBytes += Int64(max(0, rootInfo.st_blocks)) * 512
        let rootDescriptor = open(
            root.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard rootDescriptor >= 0 else {
            return ConfiguratorDirectorySizeEstimate(
                logicalBytes: 0,
                allocatedBytes: Int64(max(0, rootInfo.st_blocks)) * 512,
                unreadableEntryCount: 1,
                isEstimate: true)
        }
        visitDirectory(descriptor: rootDescriptor, depth: 0)
        return ConfiguratorDirectorySizeEstimate(
            logicalBytes: logicalBytes,
            allocatedBytes: allocatedBytes,
            unreadableEntryCount: unreadableEntryCount,
            isEstimate: isEstimate)
    }

    /// 受 TCC 保护位置的探测：能 lstat 到说明具备完全磁盘访问权限；EPERM/EACCES
    /// 说明未授权。该状态只用于指引展示，不作为删除授权依据。
    static func liveFullDiskAccessState() -> RestoreBundleFullDiskAccessState {
        let protected = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Application Support/com.apple.TCC/TCC.db")
        var info = stat()
        if lstat(protected.path, &info) == 0 {
            return .granted
        }
        switch errno {
        case EPERM, EACCES:
            return .denied(parentID: nil)
        default:
            return .unknown
        }
    }
}

// MARK: - 递归 O_NOFOLLOW 删除原语
//
// 删除只用 fd 相对的 unlinkat/rmdir 语义，且每一层目录都以
// `O_DIRECTORY | O_NOFOLLOW` 打开：
// - 目录内的符号链接只会被 unlink，绝不打开/跟随；
// - 竞态把目录换成符号链接时 openat 返回 ELOOP，改为按条目 unlink；
// - 不经过废纸篓、不使用 root/helper，也不触碰白名单父目录之外的任何路径。
enum RestoreBundleTreeRemoval {
    static let maximumDepth = 64

    /// 删除 `url` 指向的直接子目录并返回回收的逻辑字节数。
    /// `expectedDevice`/`expectedInode` 来自扫描时的 lstat，用于删除前 TOCTOU 校验。
    static func remove(
        at url: URL,
        expectedDevice: UInt64,
        expectedInode: UInt64
    ) throws -> Int64 {
        let parent = url.deletingLastPathComponent()
        guard RestoreBundleBundleName.isDirectChildName(url.lastPathComponent) else {
            throw RestoreBundleDeleteError.unsafePath(path: url.path)
        }
        let parentDescriptor = open(
            parent.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard parentDescriptor >= 0 else {
            throw RestoreBundleDeleteError.classify(
                errno: errno,
                path: parent.path)
        }
        defer { close(parentDescriptor) }

        var parentInfo = stat()
        guard fstat(parentDescriptor, &parentInfo) == 0 else {
            throw RestoreBundleDeleteError.classify(errno: errno, path: parent.path)
        }
        guard (parentInfo.st_mode & S_IFMT) == S_IFDIR else {
            throw RestoreBundleDeleteError.notDirectory(path: parent.path)
        }
        // 父目录身份仍由调用方的白名单 + 直接子项校验保证；这里只需确认
        // 打开到的是目录（上面的 fstat），不跟随任何最终组件符号链接。

        let name = url.lastPathComponent
        var childInfo = stat()
        guard fstatat(
            parentDescriptor,
            name,
            &childInfo,
            AT_SYMLINK_NOFOLLOW) == 0 else {
            throw RestoreBundleDeleteError.classify(errno: errno, path: url.path)
        }
        let childType = childInfo.st_mode & S_IFMT
        if childType == S_IFLNK {
            throw RestoreBundleDeleteError.symbolicLink(path: url.path)
        }
        guard childType == S_IFDIR else {
            throw RestoreBundleDeleteError.notDirectory(path: url.path)
        }
        guard UInt64(childInfo.st_dev) == expectedDevice,
              UInt64(childInfo.st_ino) == expectedInode else {
            throw RestoreBundleDeleteError.unsafePath(path: url.path)
        }

        let childDescriptor = openat(
            parentDescriptor,
            name,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW,
            0)
        guard childDescriptor >= 0 else {
            throw RestoreBundleDeleteError.classify(errno: errno, path: url.path)
        }
        var openedInfo = stat()
        guard fstat(childDescriptor, &openedInfo) == 0,
              UInt64(openedInfo.st_dev) == expectedDevice,
              UInt64(openedInfo.st_ino) == expectedInode else {
            close(childDescriptor)
            throw RestoreBundleDeleteError.unsafePath(path: url.path)
        }

        let reclaimed = try removeContents(
            directoryDescriptor: childDescriptor,
            path: url.path,
            depth: 1)
        guard unlinkat(parentDescriptor, name, AT_REMOVEDIR) == 0 else {
            throw RestoreBundleDeleteError.classify(errno: errno, path: url.path)
        }
        return reclaimed
    }

    /// 递归清空并删除一个目录；接管并关闭 `directoryDescriptor`。
    private static func removeContents(
        directoryDescriptor: Int32,
        path: String,
        depth: Int
    ) throws -> Int64 {
        guard depth <= maximumDepth else {
            close(directoryDescriptor)
            throw RestoreBundleDeleteError.unsafePath(
                path: "\(path)（目录层级超过 \(maximumDepth) 层）")
        }
        guard let directory = fdopendir(directoryDescriptor) else {
            let code = errno
            close(directoryDescriptor)
            throw RestoreBundleDeleteError.classify(errno: code, path: path)
        }
        defer { closedir(directory) }

        var reclaimed: Int64 = 0
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(
                    to: CChar.self,
                    capacity: Int(MAXNAMLEN) + 1
                ) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            if !RestoreBundleBundleName.isDirectChildName(name) {
                // readdir 返回的名字理论上是单组件；异常名字直接拒绝。
                throw RestoreBundleDeleteError.unsafePath(path: "\(path)/\(name)")
            }
            let entryPath = "\(path)/\(name)"
            var info = stat()
            guard fstatat(
                dirfd(directory),
                name,
                &info,
                AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                throw RestoreBundleDeleteError.classify(errno: errno, path: entryPath)
            }
            let type = info.st_mode & S_IFMT
            if type == S_IFDIR {
                let childDescriptor = openat(
                    dirfd(directory),
                    name,
                    O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW,
                    0)
                if childDescriptor < 0 {
                    switch errno {
                    case ENOENT:
                        continue
                    case ELOOP, ENOTDIR:
                        // 竞态：目录被换成符号链接/其它文件。按条目 unlink，
                        // 绝不跟随。
                        guard unlinkat(dirfd(directory), name, 0) == 0
                            || errno == ENOENT else {
                            throw RestoreBundleDeleteError.classify(
                                errno: errno,
                                path: entryPath)
                        }
                        continue
                    default:
                        throw RestoreBundleDeleteError.classify(
                            errno: errno,
                            path: entryPath)
                    }
                }
                reclaimed += try removeContents(
                    directoryDescriptor: childDescriptor,
                    path: entryPath,
                    depth: depth + 1)
                guard unlinkat(dirfd(directory), name, AT_REMOVEDIR) == 0
                    || errno == ENOENT else {
                    throw RestoreBundleDeleteError.classify(
                        errno: errno,
                        path: entryPath)
                }
            } else {
                if type == S_IFREG {
                    reclaimed += Int64(max(0, info.st_size))
                }
                guard unlinkat(dirfd(directory), name, 0) == 0
                    || errno == ENOENT else {
                    throw RestoreBundleDeleteError.classify(
                        errno: errno,
                        path: entryPath)
                }
            }
        }
        return reclaimed
    }
}

// MARK: - R11.31.10（D-02）跨进程恢复门禁与删除期独占
//
// 清理删除临时目录前，必须确认本机没有正在执行的 Restore：
// - 权威 Restore 租约（`RestoreProcessLease`）被本进程或其它进程持有；
// - 存在在制任务标记（`.inprogress`）；
// - 存在未决事务记录（`UNKNOWN`，崩溃/强退后必须人工核实）。
//
// 任一成立或状态无法确定 ⇒ fail-closed 拒绝删除。
enum RestoreBundleRestoreGateEvaluator {
    /// 生产入口：读取权威租约状态并探测其它进程是否持有。
    static func live(
        lease: RestoreProcessLease = .shared
    ) -> RestoreBundleRestoreGate {
        evaluate(
            lease: lease,
            leaseHeldByAnotherProcess: RestoreBundlePOSIX.leaseHeldIndicator(
                lockURL: lease.lockURL))
    }

    /// 可注入租约/探测结果的纯判定（单测使用临时锁路径，绝不触碰真实租约）。
    static func evaluate(
        lease: RestoreProcessLease,
        leaseHeldByAnotherProcess: Bool?
    ) -> RestoreBundleRestoreGate {
        if lease.isHeld {
            return .leaseActive(
                reason: "本进程已持有 Restore 独占租约（刷机中），禁止清理。")
        }
        switch leaseHeldByAnotherProcess {
        case .none:
            return .inspectionFailed(
                reason: "无法确认跨进程 Restore 租约状态，已按保守策略拒绝清理。")
        case .some(true):
            return .leaseActive(
                reason: "其它 MRA 实例正在执行 Restore，禁止清理临时目录。")
        case .some(false):
            break
        }
        switch lease.inProgressState() {
        case .absent:
            break
        case .unreadable:
            return .transactionInProgress(
                reason: "存在无法读取的刷机在制标记，状态未知，已拒绝清理。")
        case .present:
            return .transactionInProgress(
                reason: "存在刷机在制标记，禁止清理临时目录。")
        }
        switch lease.inspectUnknownTransactions() {
        case .absent, .empty:
            return .clear
        case .present(let files):
            return .unknownTransaction(
                reason: "存在 \(files.count) 个未决刷机事务（UNKNOWN），请先人工核实设备状态后再清理。")
        case .unreadable(let reason):
            return .inspectionFailed(reason: reason)
        }
    }
}

/// R11.31.10（D-02）：删除执行期间持有权威 Restore 租约。
///
/// 删除开始前取得 `flock`：既确认当前没有 Restore 在跑，也让本进程/其它
/// MRA 实例在这段时间内的新 Restore 启动返回 busy，直到删除结束释放。
enum RestoreBundleDeletionLease {
    static func begin() -> RestoreBundleDeletionExclusion {
        let lease = RestoreProcessLease.shared
        if lease.isHeld {
            return .failed(
                reason: "本进程已持有 Restore 独占租约（刷机中），禁止清理。")
        }
        switch lease.acquire() {
        case .acquired:
            return .acquired
        case .busy:
            return .failed(
                reason: "其它刷机任务正在运行，无法取得 Restore 独占租约，已拒绝清理。")
        case .unavailable(let reason):
            return .failed(
                reason: "无法取得 Restore 独占租约（\(reason)），已拒绝清理。")
        }
    }

    static func end() {
        RestoreProcessLease.shared.release()
    }
}

/// 让注入的体积统计闭包跨到后台线程执行（Swift 5 模式下显式声明 Sendable）。
struct RestoreBundleSizeMeasureBox: @unchecked Sendable {
    let measure: (URL) -> ConfiguratorDirectorySizeEstimate
}

// MARK: - R11.31.11 异步清理（重型递归删除移出主线程）
//
// R11.31.10 留下的「Configurator 删除仍为主线程同步」在真机上会直接触发
// 彩虹球：`DeviceService/Data/tmp` 动辄有 5 个 25 GB（合计 131 GB）的
// `restore_bundle_*`，主线程递归 unlink 数分钟即被系统标记为无响应。
//
// 异步入口只在主线程做「门禁 + 白名单预检 + 值快照」，递归删除原语在
// `Task.detached(priority: .userInitiated)` 执行；同步接口原样保留。

/// 让注入的删除原语跨到后台线程执行（Swift 5 模式下显式声明 Sendable）。
///
/// 生产实现是纯 POSIX `RestoreBundleTreeRemoval`（无共享可变状态）；
/// 单测注入的记录闭包由调用方自行保证线程安全。
struct RestoreBundleTreeRemovalBox: @unchecked Sendable {
    let remove: (URL, UInt64, UInt64) throws -> Int64
}

/// 候选白名单预检结果：同步 `cleanOne` 与异步后台作业共用同一套规则。
enum RestoreBundleCandidatePreflight: Sendable {
    case ready(container: URL)
    case refused(RestoreBundleDeleteRefusal)
}

/// R11.32A4（Track 3 / GPT #10）：后台进程门禁探测盒。
///
/// 生产闭包内部执行 `/bin/ps`（`ObservedDeviceReader.runProcessWithHardTimeout`
/// 2.5s 硬超时）与内核 `proc_pidpath` 复核；**只允许在后台线程调用**，
/// 主线程绝不 waitUntilExit/等待 ps。
struct RestoreBundleProcessProbeBox: @unchecked Sendable {
    let probe: () -> [String]?
}

/// 异步删除中单个候选的后台作业。
///
/// 只持有值快照（候选、容器路径、时钟、UID、删除原语），不持有 `@MainActor`
/// 清理器及其非 Sendable 的环境闭包，因此可以安全地在后台任务中执行重型
/// 递归 `O_NOFOLLOW` 删除。
///
/// R11.32A4（Track 3）：临动作再查（进程门禁 + 操作占用）也归入本后台作业，
/// 删除期间主线程不做任何 `ps`/lstat 同步探测。
struct RestoreBundleAsyncRemovalJob: Sendable {
    let candidate: RestoreBundleCandidate
    let expectedContainer: URL
    let now: Date
    let currentUID: UInt32
    let removeTree: RestoreBundleTreeRemovalBox
    /// 临动作再查：进程门禁（后台执行，含 /bin/ps 2.5s 硬超时）。
    let processNames: RestoreBundleProcessProbeBox
    /// 临动作再查：冻结的操作占用（主 actor 内存状态，nil = 空闲）。
    let operationBusy: String?

    func perform() -> RestoreBundleCleanOutcome {
        switch RestoreBundleCleaner.evaluateProcessGate(processNames.probe()) {
        case .active(let names):
            return .refused(.processActive(names: names))
        case .unknown:
            return .refused(.processStateUnknown)
        case .clear:
            break
        }
        if let operationBusy {
            return .refused(.operationBusy(operationBusy))
        }
        return RestoreBundleCleaner.performVerifiedRemoval(
            candidate: candidate,
            expectedContainer: expectedContainer,
            now: now,
            currentUID: currentUID,
            removeTree: removeTree.remove)
    }
}

extension RestoreBundleScanResult {
    /// D-03：把后台统计得到的真实体积写回扫描结果（不改变候选身份）。
    func applyingSizeEstimates(
        _ estimates: [String: ConfiguratorDirectorySizeEstimate]
    ) -> RestoreBundleScanResult {
        func measured(
            _ candidate: RestoreBundleCandidate
        ) -> RestoreBundleCandidate {
            guard let estimate = estimates[candidate.url.path] else {
                return candidate
            }
            var updated = candidate
            updated.sizeEstimate = estimate
            updated.sizeMeasured = true
            return updated
        }
        var result = self
        result.parents = parents.map { observation in
            var updated = observation
            updated.candidates = observation.candidates.map(measured)
            if let temporaryItems = observation.temporaryItems {
                var updatedTemporaryItems = temporaryItems
                updatedTemporaryItems.candidates =
                    temporaryItems.candidates.map(measured)
                updated.temporaryItems = updatedTemporaryItems
            }
            return updated
        }
        return result
    }
}

// MARK: - R11.32A2（Fix 3）Configurator 固件缓存 / 临时解包目录
//
// 与 `restore_bundle_*` 临时残留严格分离：
// - 只扫描两个精确位置：Group Container 的 `Library/Caches/Firmware` 与
//   `$TMPDIR/PersonalizedBundle_*` 直接子项；
// - 绝不触碰 Blueprints、证书、配置或 MRA 保护目录；
// - 清理项默认不勾选，必须人工勾选 + 二次确认；
// - 删除复用既有 `openat + O_NOFOLLOW` 递归删除与 dev/ino/属主复核。
enum RestoreBundleExtraCacheKind: String, CaseIterable, Equatable, Sendable {
    case configuratorFirmware
    case personalizedBundle

    var displayName: String {
        switch self {
        case .configuratorFirmware: return "Apple Configurator 已下载固件缓存"
        case .personalizedBundle: return "刷机临时解包目录"
        }
    }

    var locationHint: String {
        switch self {
        case .configuratorFirmware:
            return "~/Library/Group Containers/K36BKF7T3D.group.com.apple.configurator/Library/Caches/Firmware"
        case .personalizedBundle:
            return "$TMPDIR/PersonalizedBundle_*"
        }
    }
}

struct RestoreBundleExtraCacheItem: Equatable, Sendable {
    let kind: RestoreBundleExtraCacheKind
    let name: String
    let url: URL
    let deviceID: UInt64
    let fileID: UInt64
    let ownerUID: UInt32
    let modifiedAt: Date
    var sizeEstimate: ConfiguratorDirectorySizeEstimate
    var sizeMeasured: Bool
    /// R11.32A5（Track 1）：体积测量不完整 / 扫描后被替换 / 子树读取失败。
    ///
    /// 为 true 时 UI **禁止**显示「0 B」或「可勾选清理」；倒计时归零也只允许
    /// 重新核验，不得据此解锁删除。
    var measurementIncomplete: Bool = false
    /// R11.32A5（Track 1）：600s 冷却到期时刻（子树最新 mtime + 600s）。
    /// `nil` = 无法判定（未知），绝不解锁。
    var coolingDeadline: Date? = nil

    var logicalBytes: Int64 { sizeEstimate.logicalBytes }
    var allocatedBytes: Int64 { sizeEstimate.allocatedBytes }

    /// 当前是否仍处于冷却期；`nil` = 未知。
    func coolingRemainingSeconds(now: Date) -> TimeInterval? {
        guard let coolingDeadline else { return nil }
        return max(0, coolingDeadline.timeIntervalSince(now))
    }
}

struct RestoreBundleExtraCacheScanResult: Equatable, Sendable {
    var items: [RestoreBundleExtraCacheItem]
    var issues: [String]
    /// R11.32A5（Track 1）：受限（EPERM/EACCES）来源集合。
    var permissionDeniedKinds: Set<RestoreBundleExtraCacheKind> = []
    /// 访问受限的中文说明 + 授权指引（**不**武断宣称必然缺 FDA）。
    var permissionDeniedReason: String? = nil
    /// 体积测量不完整 / 对象被替换 / 子树不可读（禁止伪报 0 B / 可删除）。
    var incompleteKinds: Set<RestoreBundleExtraCacheKind> = []
    /// 根目录检查/枚举出现非 ENOENT 异常（未知，禁止当作「不存在」）。
    var unknownKinds: Set<RestoreBundleExtraCacheKind> = []
    /// 本次盘点时间（冷却倒计时基准）。
    var scannedAt: Date? = nil

    /// 从受限集合推导（供 Track 2 UI 直接消费）。
    var hasPermissionDenial: Bool { !permissionDeniedKinds.isEmpty }

    /// 兼容既有 `items:issues:` 初始化器（旧调用方/冻结单测保持可用）。
    init(items: [RestoreBundleExtraCacheItem], issues: [String]) {
        self.items = items
        self.issues = issues
        self.permissionDeniedKinds = []
        self.permissionDeniedReason = nil
        self.incompleteKinds = []
        self.unknownKinds = []
        self.scannedAt = nil
    }

    init(
        items: [RestoreBundleExtraCacheItem],
        issues: [String],
        permissionDeniedKinds: Set<RestoreBundleExtraCacheKind> = [],
        permissionDeniedReason: String? = nil,
        incompleteKinds: Set<RestoreBundleExtraCacheKind> = [],
        unknownKinds: Set<RestoreBundleExtraCacheKind> = [],
        scannedAt: Date? = nil
    ) {
        self.items = items
        self.issues = issues
        self.permissionDeniedKinds = permissionDeniedKinds
        self.permissionDeniedReason = permissionDeniedReason
        self.incompleteKinds = incompleteKinds
        self.unknownKinds = unknownKinds
        self.scannedAt = scannedAt
    }

    func items(for kind: RestoreBundleExtraCacheKind) -> [RestoreBundleExtraCacheItem] {
        items.filter { $0.kind == kind }
    }

    func totalBytes(for kind: RestoreBundleExtraCacheKind) -> Int64 {
        items(for: kind).reduce(0) { $0 + $1.sizeEstimate.allocatedBytes }
    }
}

/// R11.32A5（Track 1）：单个路径的 POSIX 探测结果——只有明确 ENOENT 才算不存在。
enum RestoreBundlePathProbe: Equatable, Sendable {
    case exists
    case missing
    case permissionDenied(code: Int32)
    case failed(code: Int32)

    var isMissing: Bool { self == .missing }
    var isPermissionDenied: Bool {
        if case .permissionDenied = self { return true }
        return false
    }
}

/// R11.32A5（Track 1）：额外缓存的冷却展示态。
///
/// 倒计时归零只触发**重新核验**（`requiresRecheck == true`），绝不据此解锁。
struct RestoreBundleExtraCacheCoolingStatus: Equatable, Sendable {
    /// 剩余冷却秒数；`nil` = 无法判定（未知）。
    let remainingSeconds: TimeInterval?
    var isCooling: Bool {
        guard let remainingSeconds else { return false }
        return remainingSeconds > 0
    }
    /// 倒计时归零或时间未知：只允许重新核验，不得删除。
    var requiresRecheck: Bool {
        guard let remainingSeconds else { return true }
        return remainingSeconds <= 0
    }
    var displayText: String {
        guard let remainingSeconds else {
            return "无法判定冷却时间（未知）；需重新核验后才能删除"
        }
        if remainingSeconds > 0 {
            return "冷却中，剩余 "
                + String(format: "%.1f", remainingSeconds)
                + " 秒；到期后需重新核验"
        }
        return "冷却已到期；请点击重新核验后再删除"
    }
}

enum RestoreBundleExtraCacheDeleteOutcome: Equatable, Sendable {
    case deleted(reclaimedBytes: Int64)
    case refused(String)
    case failed(String)
}

/// R11.32A3（P1-4）：额外缓存删除前的 600s 冷却判定。
enum RestoreBundleExtraCacheCoolingDecision: Equatable, Sendable {
    case allowed
    case refused(String)
}

struct RestoreBundleExtraCacheDeleteResult: Equatable, Sendable {
    let item: RestoreBundleExtraCacheItem
    let outcome: RestoreBundleExtraCacheDeleteOutcome
}

struct RestoreBundleExtraCacheCleanReport: Equatable, Sendable {
    var results: [RestoreBundleExtraCacheDeleteResult] = []
    var refusedReason: String? = nil

    var deletedCount: Int {
        results.filter {
            if case .deleted = $0.outcome { return true }
            return false
        }.count
    }

    var reclaimedBytes: Int64 {
        results.reduce(0) { partial, result in
            if case .deleted(let bytes) = result.outcome {
                return partial + bytes
            }
            return partial
        }
    }

    var failures: [String] {
        results.compactMap {
            switch $0.outcome {
            case .failed(let reason): return reason
            case .refused(let reason): return reason
            case .deleted: return nil
            }
        }
    }

    var summary: String {
        if let refusedReason { return refusedReason }
        var text = "已清理 \(deletedCount) 项，释放 \(ByteCountFormatter.string(fromByteCount: reclaimedBytes, countStyle: .file))"
        if !failures.isEmpty {
            text += "；失败/拒绝 " + failures.joined(separator: "；")
        }
        return text
    }
}

/// R11.32A3（P1-6 UI）：把清理器环境快照带进后台结构扫描。
/// 生产闭包无共享可变状态；单测注入闭包由调用方保证串行使用。
private struct RestoreBundleScanEnvironmentBox: @unchecked Sendable {
    let environment: RestoreBundleCleaner.Environment
}

// MARK: - 清理器
@MainActor
final class RestoreBundleCleaner {
    /// 全部可注入依赖：测试用临时父目录、注入时钟/进程表/UID/FDA/删除原语，
    /// 生产用真实 POSIX 实现。
    struct Environment {
        var parents: [RestoreBundleParent]
        var now: () -> Date
        var currentUID: () -> UInt32
        var processNames: () -> [String]?
        var operation: () -> String?
        var parentAccess: (URL) -> RestoreBundleParentAccess
        var fullDiskAccess: () -> RestoreBundleFullDiskAccessState
        var removeTree: (URL, UInt64, UInt64) throws -> Int64
        /// R11.31.10：绝不触碰的 MRA 自身根目录（在制任务/原始日志归档/预热包）。
        var protectedRoots: [URL] = []
        /// R11.31.10：单列的 TemporaryItems 精确路径决策点。
        ///
        /// 生产环境固定为 `DeviceService/Data/tmp/TemporaryItems`；单测注入
        /// 同规则替代名，因为 macOS TCC 对名为 `TemporaryItems` 的目录本身
        /// 有额外保护（未授予完全磁盘访问时连 opendir 都是 EPERM）。
        var temporaryItemsURL: (URL) -> URL = {
            RestoreBundleTemporaryItems.url(under: $0)
        }
        /// R11.31.10（D-02）：跨进程租约/在制事务/UNKNOWN 门禁。
        var restoreGate: () -> RestoreBundleRestoreGate = { .clear }
        /// R11.31.10（D-02）：删除执行期间取得独占（排斥新 MRA Restore 启动）。
        var beginDeletionExclusion: () -> RestoreBundleDeletionExclusion = {
            .acquired
        }
        var endDeletionExclusion: () -> Void = {}
        /// R11.31.10（D-03）：目录树真实体积统计（生产在后台线程执行）。
        var measureDirectory: (URL) -> ConfiguratorDirectorySizeEstimate = {
            RestoreBundlePOSIX.estimateDirectorySize(at: $0)
        }
        /// R11.32A2（Fix 3）：精确固件缓存目录（仅此一个目录，绝不扩展到 Caches 根）。
        var configuratorFirmwareCacheURL: URL? = nil
        /// R11.32A2（Fix 3）：`$TMPDIR` 根，只匹配 `PersonalizedBundle_*` 直接子项。
        var personalizedBundleRoot: URL? = nil

        static func production() -> Environment {
            Environment(
                parents: RestoreBundleParent.productionParents(),
                now: { Date() },
                currentUID: { UInt32(getuid()) },
                // R11.31.10（D-02）：`ps comm` + 内核 `proc_pidpath` 双来源，
                // 补齐长进程名（`mra-deep-restore-helper`）；任一来源失败返回
                // nil，门禁按 fail-closed 拒绝删除。
                processNames: {
                    RestoreBundlePOSIX.liveRestoreRelevantProcessNames()
                },
                operation: {
                    MainActor.assumeIsolated {
                        ActiveOperationCoordinator.shared.snapshot?.kind.rawValue
                    }
                },
                parentAccess: { RestoreBundlePOSIX.liveParentAccess($0) },
                // 白名单目录通常无需完全磁盘访问权限；真正的授权问题由父目录
                // 读取状态（EPERM/EACCES）推导，避免无端提示用户授权。
                fullDiskAccess: { .notRequired },
                removeTree: { url, device, inode in
                    try RestoreBundleTreeRemoval.remove(
                        at: url,
                        expectedDevice: device,
                        expectedInode: inode)
                },
                protectedRoots: RestoreBundleProtectedMRAArtifact.productionRoots(),
                temporaryItemsURL: {
                    RestoreBundleTemporaryItems.url(under: $0)
                },
                restoreGate: { RestoreBundleRestoreGateEvaluator.live() },
                beginDeletionExclusion: {
                    RestoreBundleDeletionLease.begin()
                },
                endDeletionExclusion: {
                    RestoreBundleDeletionLease.end()
                },
                measureDirectory: {
                    RestoreBundlePOSIX.estimateDirectorySize(at: $0)
                },
                configuratorFirmwareCacheURL: FileManager.default
                    .homeDirectoryForCurrentUser
                    .appendingPathComponent(
                        "Library/Group Containers/K36BKF7T3D.group.com.apple.configurator/Library/Caches/Firmware",
                        isDirectory: true),
                personalizedBundleRoot: FileManager.default.temporaryDirectory)
        }
    }

    /// 进程门禁：Apple Configurator / cfgutil / Configurator XPC
    /// DeviceService / SmartHubService / AMRestore / `mra-deep-restore-helper`。
    ///
    /// R11.32A2（Fix 2.1）：系统常驻 `MobileDeviceUpdater` **不在**此集合；
    /// Configurator 用户态服务还必须通过 `proc_pidpath` 的
    /// `/Applications/Apple Configurator.app/Contents/...` 前缀校验。
    static let monitoredProcessBaseNames: Set<String> = [
        "cfgutil",
        "com.apple.configurator.xpc.deviceservice",
        "deviceservice",
        "smarthubservice",
        "com.apple.configurator.xpc.smarthubservice",
        "amrestore",
        "mra-deep-restore-helper",
    ]

    /// 需要 `proc_pidpath` 前缀校验的 Configurator 用户态服务 basename。
    static let configuratorServiceBaseNames: Set<String> = [
        "apple configurator",
        "com.apple.configurator.xpc.deviceservice",
        "deviceservice",
        "smarthubservice",
        "com.apple.configurator.xpc.smarthubservice",
    ]

    static let monitoredProcessNamePrefix = "com.apple.configurator"
    static let legacyMonitoredProcessNamePrefix = "apple configurator"

    let environment: Environment

    /// R11.31.11：异步删除防重入。`@MainActor` 状态机保证同一清理器同时只允许
    /// 一个删除流程；并发二次触发返回 `.cleanupInProgress`。
    private var asyncDeletionInProgress = false

    init(environment: Environment) {
        self.environment = environment
    }

    convenience init() {
        self.init(environment: .production())
    }

    // MARK: 扫描

    /// 同步结构扫描（既有调用方/单测保留）。
    func scan() -> RestoreBundleScanResult {
        Self.structuralScan(environment: environment)
    }

    /// R11.32A3（P1-6 UI）：结构扫描整体移到后台线程。
    ///
    /// R11.32A4（Track 3 / GPT #10）：`backgroundScanSnapshot()` 拆成两段——
    /// 1. 主线程只冻结内存/主 actor 状态（时钟、UID、操作占用、FDA、父目录）；
    /// 2. 后台线程执行 `/bin/ps`（2.5s 硬超时）与租约/事务目录内核探测。
    ///
    /// 关键约束：生产 `Environment.operation` 使用 `MainActor.assumeIsolated`，
    /// 任何环境闭包都只允许在主线程求值；后台只读值快照，绝不带原闭包过去。
    func scanInBackground() async -> RestoreBundleScanResult {
        let memorySnapshot = environment.mainThreadScanSnapshot()
        let box = RestoreBundleScanEnvironmentBox(
            environment: memorySnapshot)
        return await Task.detached(priority: .userInitiated) {
            let probe = RestoreBundleCleaner.Environment.probeGates(
                environment: box.environment)
            let frozen = box.environment.applying(probe)
            return RestoreBundleCleaner.structuralScan(environment: frozen)
        }.value
    }

    /// nonisolated 纯函数：不触碰 @MainActor 状态，只读环境快照。
    nonisolated static func structuralScan(
        environment: Environment
    ) -> RestoreBundleScanResult {
        let now = environment.now()
        var observations: [RestoreBundleParentObservation] = []
        for parent in environment.parents {
            observations.append(Self.scan(
                environment: environment, parent: parent, now: now))
        }
        let processGate = Self.evaluateProcessGate(environment.processNames())
        let operationGate = Self.evaluateOperationGate(environment.operation())
        // R11.31.10（D-02）：活跃租约/在制事务/UNKNOWN 一律拒绝删除。
        let restoreGate = environment.restoreGate()
        let fullDiskAccess = Self.evaluateFullDiskAccess(
            observations: observations,
            probe: environment.fullDiskAccess())
        return RestoreBundleScanResult(
            scannedAt: now,
            parents: observations,
            processGate: processGate,
            operationGate: operationGate,
            restoreGate: restoreGate,
            guidance: Self.guidance(for: fullDiskAccess))
    }

    /// D-03：结构扫描（只做 lstat/冷却判定）后，在后台线程递归统计全部候选
    /// 目录树的真实体积。结构扫描与体积统计都不在主线程执行。
    func scanWithMeasuredSizes() async -> RestoreBundleScanResult {
        let base = await scanInBackground()
        return await measuredScan(base)
    }

    /// 把现有扫描结果的候选体积在后台线程补齐（供 UI 在结构扫描后调用，
    /// 避免重复结构扫描）。
    func measuredScan(
        _ base: RestoreBundleScanResult
    ) async -> RestoreBundleScanResult {
        let candidates = base.candidates
        guard !candidates.isEmpty else { return base }
        let box = RestoreBundleSizeMeasureBox(
            measure: environment.measureDirectory)
        let estimates = await Task.detached(priority: .utility) {
            candidates.map { candidate in
                (candidate.url.path, box.measure(candidate.url))
            }
        }.value
        var table: [String: ConfiguratorDirectorySizeEstimate] = [:]
        table.reserveCapacity(estimates.count)
        for (path, estimate) in estimates {
            table[path] = estimate
        }
        return base.applyingSizeEstimates(table)
    }

    // MARK: - R11.32A2（Fix 3）固件缓存 / PersonalizedBundle_* 盘点与清理

    struct ExtraCacheCandidate {
        let kind: RestoreBundleExtraCacheKind
        let url: URL
    }

    /// 单个目录的 lstat 分层判定（不是路径存在性猜测）。
    enum ExtraCacheDirectoryProbe: Equatable {
        case safe
        case missing
        case permissionDenied(Int32)
        case unsafe(String)
        case failed(Int32)
    }

    /// 只读盘点：结构扫描 + 后台真实体积统计。
    ///
    /// R11.32A5（Track 1）分层错误判定：
    /// - 根目录检查、目录枚举、子项核验、大小测量四层**分别**处理错误；
    /// - 仅当对应路径明确返回 `ENOENT` 时视为不存在；
    /// - `EPERM` / `EACCES` 按来源记入 `permissionDeniedKinds` / Reason；
    /// - 其它错误、部分测量、对象被替换 → 未知/不完整，**禁止**伪报 `0 B`
    ///   或「可删除」；
    /// - 全部磁盘操作在后台线程执行，主线程只接收值快照。
    func scanExtraCaches() async -> RestoreBundleExtraCacheScanResult {
        let box = RestoreBundleScanEnvironmentBox(environment: environment)
        return await Task.detached(priority: .utility) {
            Self.scanExtraCachesInBackground(environment: box.environment)
        }.value
    }

    nonisolated static func scanExtraCachesInBackground(
        environment: Environment
    ) -> RestoreBundleExtraCacheScanResult {
        let uid = environment.currentUID()
        let now = environment.now()
        var candidates: [ExtraCacheCandidate] = []
        var issues: [String] = []
        var permissionDeniedKinds: Set<RestoreBundleExtraCacheKind> = []
        var incompleteKinds: Set<RestoreBundleExtraCacheKind> = []
        var unknownKinds: Set<RestoreBundleExtraCacheKind> = []
        var deniedPaths: [String] = []

        func recordPermissionDenied(
            kind: RestoreBundleExtraCacheKind,
            path: String,
            code: Int32
        ) {
            permissionDeniedKinds.insert(kind)
            deniedPaths.append("\(path)（errno \(code)）")
            issues.append("访问受限（errno \(code)），未纳入可清理项：\(path)")
        }

        func recordUnknown(
            kind: RestoreBundleExtraCacheKind,
            path: String,
            code: Int32
        ) {
            unknownKinds.insert(kind)
            issues.append("状态未知（errno \(code)），禁止当作不存在：\(path)")
        }

        // 第 1 层：固件缓存根目录检查（lstat 精确 errno，不用 fileExists）。
        if let firmware = environment.configuratorFirmwareCacheURL {
            let url = firmware.standardizedFileURL
            switch probeExtraCacheDirectory(url: url, uid: uid) {
            case .safe:
                candidates.append(ExtraCacheCandidate(
                    kind: .configuratorFirmware, url: url))
            case .missing:
                break // 明确 ENOENT：真的没有该目录。
            case .permissionDenied(let code):
                recordPermissionDenied(
                    kind: .configuratorFirmware, path: url.path, code: code)
            case .failed(let code):
                recordUnknown(
                    kind: .configuratorFirmware, path: url.path, code: code)
            case .unsafe(let reason):
                unknownKinds.insert(.configuratorFirmware)
                issues.append("固件缓存目录存在但不可安全读取（\(reason)），禁止当作不存在或可删除。")
            }
        }

        // 第 2 层：`$TMPDIR` 目录枚举（opendir/readdir 精确 errno）。
        if let root = environment.personalizedBundleRoot {
            let standardizedRoot = root.standardizedFileURL
            switch enumerateDirectChildNames(at: standardizedRoot) {
            case .failure(let failure):
                switch failure {
                case .missing:
                    break // 明确 ENOENT。
                case .permissionDenied(let code):
                    recordPermissionDenied(
                        kind: .personalizedBundle,
                        path: standardizedRoot.path,
                        code: code)
                case .failed(let code):
                    recordUnknown(
                        kind: .personalizedBundle,
                        path: standardizedRoot.path,
                        code: code)
                }
            case .success(let names):
                for name in names {
                    guard RestoreBundleBundleName.isDirectChildName(name),
                          name.hasPrefix("PersonalizedBundle_") else { continue }
                    let url = standardizedRoot.appendingPathComponent(name)
                    // 第 3 层：子项核验（lstat 精确 errno）。
                    switch probeExtraCacheDirectory(url: url, uid: uid) {
                    case .safe:
                        candidates.append(ExtraCacheCandidate(
                            kind: .personalizedBundle, url: url))
                    case .missing:
                        // 枚举后被删除：不采信为「可删除」，也不静默归零。
                        incompleteKinds.insert(.personalizedBundle)
                        issues.append("条目在盘点过程中消失，已排除：\(name)")
                    case .permissionDenied(let code):
                        recordPermissionDenied(
                            kind: .personalizedBundle, path: url.path, code: code)
                    case .failed(let code):
                        recordUnknown(
                            kind: .personalizedBundle, path: url.path, code: code)
                    case .unsafe(let reason):
                        unknownKinds.insert(.personalizedBundle)
                        issues.append("跳过不安全的 PersonalizedBundle 条目：\(name)（\(reason)）")
                    }
                }
            }
        }

        let permissionDeniedReason: String? = permissionDeniedKinds.isEmpty
            ? nil
            : "部分 Configurator 缓存目录当前不可读取（访问受限，"
                + (deniedPaths.isEmpty ? "" : deniedPaths.joined(separator: "、") + "；")
                + "这不必然等于缺少完全磁盘访问权限）。请先在「系统设置 → 隐私与安全性」检查 MRA 的访问授权，或在 Finder 中确认目录属主/权限后重试；"
                + "在授权前本页不会把这些目录当作「不存在」或「可清理」。"

        guard !candidates.isEmpty else {
            return RestoreBundleExtraCacheScanResult(
                items: [],
                issues: issues,
                permissionDeniedKinds: permissionDeniedKinds,
                permissionDeniedReason: permissionDeniedReason,
                incompleteKinds: incompleteKinds,
                unknownKinds: unknownKinds,
                scannedAt: now)
        }

        // 第 4 层：后台真实体积统计 + 替换检测（测量前后 dev/ino 必须一致）。
        let box = RestoreBundleSizeMeasureBox(measure: environment.measureDirectory)
        var items: [RestoreBundleExtraCacheItem] = []
        for candidate in candidates {
            var before = stat()
            let beforeOK = lstat(candidate.url.path, &before) == 0
            let estimate = box.measure(candidate.url)
            var after = stat()
            let afterOK = lstat(candidate.url.path, &after) == 0
            let replaced = !beforeOK || !afterOK
                || before.st_dev != after.st_dev
                || before.st_ino != after.st_ino
            let partialMeasurement = estimate.unreadableEntryCount > 0
            let measurementIncomplete = replaced || partialMeasurement
            if measurementIncomplete {
                incompleteKinds.insert(candidate.kind)
                if replaced {
                    issues.append("目录在测量期间被替换/消失，体积未知：\(candidate.url.path)")
                } else {
                    issues.append(
                        "有 \(estimate.unreadableEntryCount) 个条目不可读，体积不完整：\(candidate.url.path)")
                }
            }
            let attrs = try? FileManager.default.attributesOfItem(
                atPath: candidate.url.path)
            // 冷却到期时刻：子树最新 mtime + 600s；未知 → nil（绝不解锁）。
            let latest = RestoreBundlePOSIX.latestModificationDate(
                in: candidate.url)
            var coolingDeadline: Date?
            switch latest {
            case .known(let date):
                coolingDeadline = date.addingTimeInterval(
                    RestoreBundlePOSIX.coolingSeconds)
            case .unknown:
                incompleteKinds.insert(candidate.kind)
                issues.append("无法判定缓存子树最新写入时间（未知）：\(candidate.url.path)")
                coolingDeadline = nil
            }
            let info = afterOK ? after : before
            items.append(RestoreBundleExtraCacheItem(
                kind: candidate.kind,
                name: candidate.url.lastPathComponent,
                url: candidate.url,
                deviceID: UInt64(info.st_dev),
                fileID: UInt64(info.st_ino),
                ownerUID: UInt32(info.st_uid),
                modifiedAt: (attrs?[.modificationDate] as? Date) ?? now,
                sizeEstimate: estimate,
                sizeMeasured: !measurementIncomplete,
                measurementIncomplete: measurementIncomplete,
                coolingDeadline: coolingDeadline))
        }
        return RestoreBundleExtraCacheScanResult(
            items: items,
            issues: issues,
            permissionDeniedKinds: permissionDeniedKinds,
            permissionDeniedReason: permissionDeniedReason,
            incompleteKinds: incompleteKinds,
            unknownKinds: unknownKinds,
            scannedAt: now)
    }

    /// 目录枚举失败分类（只区分 ENOENT / 权限 / 其它）。
    enum ExtraCacheEnumerationFailure: Error, Equatable {
        case missing
        case permissionDenied(Int32)
        case failed(Int32)
    }

    /// `opendir/readdir` 枚举直接子项名；每个错误都保留 errno。
    nonisolated static func enumerateDirectChildNames(
        at directory: URL
    ) -> Result<[String], ExtraCacheEnumerationFailure> {
        let descriptor = open(
            directory.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            let code = errno
            switch code {
            case ENOENT:
                return .failure(.missing)
            case EACCES, EPERM:
                return .failure(.permissionDenied(code))
            default:
                return .failure(.failed(code))
            }
        }
        guard let handle = fdopendir(descriptor) else {
            let code = errno
            close(descriptor)
            switch code {
            case ENOENT: return .failure(.missing)
            case EACCES, EPERM: return .failure(.permissionDenied(code))
            default: return .failure(.failed(code))
            }
        }
        defer { closedir(handle) }
        var names: [String] = []
        errno = 0
        while let entry = readdir(handle) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(
                    to: CChar.self,
                    capacity: Int(MAXNAMLEN) + 1
                ) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            if name.hasPrefix(".") { continue } // 与既有 .skipsHiddenFiles 对齐
            names.append(name)
            errno = 0
        }
        let finalErrno = errno
        if finalErrno != 0 {
            switch finalErrno {
            case ENOENT: return .failure(.missing)
            case EACCES, EPERM: return .failure(.permissionDenied(finalErrno))
            default: return .failure(.failed(finalErrno))
            }
        }
        return .success(names.sorted())
    }

    /// 子项核验（第 3 层）：lstat 分层，绝不把「读不到」当成「不存在」。
    nonisolated static func probeExtraCacheDirectory(
        url: URL,
        uid: UInt32
    ) -> ExtraCacheDirectoryProbe {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            let code = errno
            switch code {
            case ENOENT: return .missing
            case EACCES, EPERM: return .permissionDenied(code)
            default: return .failed(code)
            }
        }
        let type = info.st_mode & S_IFMT
        if type == S_IFLNK { return .unsafe("符号链接") }
        guard type == S_IFDIR else { return .unsafe("不是目录") }
        guard info.st_uid == uid else {
            return .unsafe("属主不是当前用户（uid \(info.st_uid)）")
        }
        return .safe
    }

    nonisolated static func isSafeExtraCacheDirectory(
        url: URL,
        uid: UInt32
    ) -> Bool {
        probeExtraCacheDirectory(url: url, uid: uid) == .safe
    }

    /// R11.32A3（P1-4）：纯函数冷却判定（子树最新 mtime vs 现在）。
    ///
    /// - `.unknown`（不可读 / 遍历预算耗尽 / 深度超限）→ 拒绝；
    /// - 未来 mtime → 拒绝；
    /// - 距今严格不足 `coolingSeconds`（含 599.9s）→ 拒绝；
    /// - 恰好 600s 及以上 → 放行。
    nonisolated static func coolingVerdict(
        latest: RestoreBundlePOSIX.ModificationTimeScan,
        now: Date,
        coolingSeconds: TimeInterval = RestoreBundlePOSIX.coolingSeconds
    ) -> RestoreBundleExtraCacheCoolingDecision {
        let latestDate: Date
        switch latest {
        case .unknown:
            return .refused(
                "无法判定缓存子树的最新写入时间（不可读或遍历预算耗尽），已拒绝删除。")
        case .known(let date):
            latestDate = date
        }
        let age = now.timeIntervalSince(latestDate)
        if age < 0 {
            return .refused("缓存子树存在未来修改时间，状态不可信，已拒绝删除。")
        }
        if age < coolingSeconds {
            let remaining = max(0, coolingSeconds - age)
            return .refused(
                "缓存仍在 600 秒冷却期内（剩余 "
                    + String(format: "%.1f", remaining)
                    + " 秒），已拒绝删除。")
        }
        return .allowed
    }

    /// R11.32A3（P1-4）：每个目标删除前的完整复核。
    ///
    /// MRA 的删除期独占租约只能排斥本软件自己的新 Restore，
    /// **不能约束外部 Apple Configurator / 其它进程**，因此这里只承诺
    /// 「删除瞬间的根身份 + 子树最新 mtime + 进程占用一致」，不承诺绝对无竞态。
    nonisolated static func extraCacheDeletePreflight(
        item: RestoreBundleExtraCacheItem,
        now: Date,
        currentUID: UInt32,
        maxDepth: Int = 12,
        budget: Int = 20_000
    ) -> RestoreBundleExtraCacheCoolingDecision {
        // 1) 根目录身份：类型 / 属主 / dev+ino 必须与扫描时一致（禁止替换）。
        var info = stat()
        guard lstat(item.url.path, &info) == 0 else {
            return .refused("缓存目录已消失或不可读取，已拒绝删除。")
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            return .refused("缓存目录类型已变化，已拒绝删除。")
        }
        guard info.st_uid == currentUID else {
            return .refused("缓存目录属主已变化，已拒绝删除。")
        }
        guard UInt64(info.st_dev) == item.deviceID,
              UInt64(info.st_ino) == item.fileID else {
            return .refused("缓存目录已被替换（dev/ino 不符），已拒绝删除。")
        }
        // 2) 有界遍历重算子树最新 mtime（复用既有 O_NOFOLLOW 遍历原语）。
        let latest = RestoreBundlePOSIX.latestModificationDate(
            in: item.url,
            maxDepth: maxDepth,
            budget: budget)
        return coolingVerdict(latest: latest, now: now)
    }

    /// R11.32A5（Track 1）：冷却状态展示（供 Track 2 UI 直接消费）。
    ///
    /// 倒计时归零只触发「重新核验」；未知时间绝不显示成「可清理」。
    nonisolated static func extraCacheCoolingStatus(
        item: RestoreBundleExtraCacheItem,
        now: Date
    ) -> RestoreBundleExtraCacheCoolingStatus {
        if item.measurementIncomplete {
            // 测量不完整时冷却基准不可信 → 归入未知。
            return RestoreBundleExtraCacheCoolingStatus(
                remainingSeconds: nil)
        }
        guard let deadline = item.coolingDeadline else {
            return RestoreBundleExtraCacheCoolingStatus(remainingSeconds: nil)
        }
        return RestoreBundleExtraCacheCoolingStatus(
            remainingSeconds: max(0, deadline.timeIntervalSince(now)))
    }

    /// R11.32A5（Track 1）：倒计时归零后的唯一合法动作是**重新核验**。
    ///
    /// 绝不因为「倒计时到 0」就解锁删除：
    /// - 扫描时测量不完整 / 对象被替换 → 只允许重扫，拒绝删除；
    /// - 重算冷却：未知时间 / 预算耗尽 / 未来 mtime / 仍在 600s 内 → 拒绝；
    /// - 只有重核验后 ≥600s 且身份一致才 `.allowed`。
    nonisolated static func postCountdownDecision(
        item: RestoreBundleExtraCacheItem,
        now: Date,
        currentUID: UInt32,
        maxDepth: Int = 12,
        budget: Int = 20_000
    ) -> RestoreBundleExtraCacheCoolingDecision {
        guard !item.measurementIncomplete else {
            return .refused(
                "上次盘点体积测量不完整或对象被替换；倒计时归零只能重新核验，已拒绝删除。")
        }
        return extraCacheDeletePreflight(
            item: item,
            now: now,
            currentUID: currentUID,
            maxDepth: maxDepth,
            budget: budget)
    }

    /// 清理勾选的固件缓存/临时解包目录。门禁与 `restore_bundle_*` 完全一致：
    /// 跨进程租约 → 删除期独占 → 进程 → 操作 → 每个条目的 600s 冷却 /
    /// 子树最新 mtime / dev·ino·属主·类型复核 → `O_NOFOLLOW` 递归删除。
    ///
    /// 注意：MRA 删除期独占只排斥本软件新 Restore，无法约束外部 Configurator；
    /// 本入口不承诺绝对无竞态，只保证删除瞬间的冷却与身份复核。
    func deleteExtraCachesAsync(
        _ items: [RestoreBundleExtraCacheItem]
    ) async -> RestoreBundleExtraCacheCleanReport {
        var report = RestoreBundleExtraCacheCleanReport()
        guard !items.isEmpty else { return report }
        // R11.32A4（Track 3 / GPT #10）：主线程只冻结内存状态；/bin/ps 与
        // 租约/事务探测放到后台，绝不在主线程同步探测。
        let memorySnapshot = environment.mainThreadScanSnapshot()
        let probeBox = RestoreBundleScanEnvironmentBox(
            environment: memorySnapshot)
        let gateProbe = await Task.detached(priority: .userInitiated) {
            RestoreBundleCleaner.Environment.probeGates(
                environment: probeBox.environment)
        }.value
        let gate = gateProbe.restoreGate
        guard gate.isClear else {
            report.refusedReason = gate.blockingReason ?? "恢复门禁阻断"
            return report
        }
        switch Self.evaluateProcessGate(gateProbe.processNames) {
        case .active(let names):
            report.refusedReason = "请先退出 Apple Configurator / 相关进程："
                + names.joined(separator: "、")
            return report
        case .unknown:
            report.refusedReason = "无法确认 Configurator 进程状态，已拒绝清理。"
            return report
        case .clear:
            break
        }
        if let operation = memorySnapshot.operation() {
            report.refusedReason = "当前有刷机/诊断操作占用：" + operation
            return report
        }
        let exclusion = memorySnapshot.beginDeletionExclusion()
        if case .failed(let reason) = exclusion {
            report.refusedReason = "无法取得删除期独占：" + reason
            return report
        }
        defer { memorySnapshot.endDeletionExclusion() }

        // R11.32A3 Wave3（P1 返工）：删除前复核包含有界遍历 + ps/租约探测，
        // 全部放后台；主线程只负责冻结环境值与删除期独占租约。
        let snapshot = memorySnapshot.applying(gateProbe)
        let context = ExtraCacheDeleteContext(
            environment: snapshot,
            uid: snapshot.currentUID(),
            removeTree: RestoreBundleTreeRemovalBox(
                remove: snapshot.removeTree))
        for item in items {
            let result = await Task.detached(priority: .userInitiated) {
                Self.removeExtraCacheItem(item, context: context)
            }.value
            report.results.append(result)
        }
        return report
    }

    private struct ExtraCacheDeleteContext: @unchecked Sendable {
        let environment: Environment
        let uid: UInt32
        let removeTree: RestoreBundleTreeRemovalBox
    }

    /// 单项删除的完整后台复核 + 删除原语（不在主线程执行）。
    nonisolated private static func removeExtraCacheItem(
        _ item: RestoreBundleExtraCacheItem,
        context: ExtraCacheDeleteContext
    ) -> RestoreBundleExtraCacheDeleteResult {
        let environment = context.environment
        let uid = context.uid
        guard isAllowedExtraCacheItem(item, environment: environment)
        else {
            return RestoreBundleExtraCacheDeleteResult(
                item: item, outcome: .refused("不在精确白名单位置"))
        }
        // R11.32A5（Track 1）：测量不完整/对象被替换的条目绝不允许直接删除；
        // 必须先重新盘点（fail-closed，防止伪报 0 B 后被误勾选清理）。
        guard !item.measurementIncomplete else {
            return RestoreBundleExtraCacheDeleteResult(
                item: item,
                outcome: .refused(
                    "该目录体积测量不完整或扫描后被替换，请重新盘点并重新确认后再删除。"))
        }
        var info = stat()
        guard lstat(item.url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == uid,
              UInt64(info.st_dev) == item.deviceID,
              UInt64(info.st_ino) == item.fileID else {
            return RestoreBundleExtraCacheDeleteResult(
                item: item, outcome: .refused("目录已被替换或属主不符"))
        }
        let cooling = extraCacheDeletePreflight(
            item: item, now: environment.now(), currentUID: uid)
        if case .refused(let reason) = cooling {
            return RestoreBundleExtraCacheDeleteResult(
                item: item, outcome: .refused(reason))
        }
        switch evaluateProcessGate(environment.processNames()) {
        case .active(let names):
            return RestoreBundleExtraCacheDeleteResult(
                item: item,
                outcome: .refused(
                    "删除前复核发现相关进程占用："
                        + names.joined(separator: "、")))
        case .unknown:
            return RestoreBundleExtraCacheDeleteResult(
                item: item, outcome: .refused("删除前无法确认相关进程状态，已拒绝删除。"))
        case .clear:
            break
        }
        if let operation = environment.operation() {
            return RestoreBundleExtraCacheDeleteResult(
                item: item,
                outcome: .refused("删除前发现有刷机/诊断操作占用：" + operation))
        }
        do {
            let reclaimed = try context.removeTree.remove(
                item.url, item.deviceID, item.fileID)
            return RestoreBundleExtraCacheDeleteResult(
                item: item, outcome: .deleted(reclaimedBytes: reclaimed))
        } catch {
            return RestoreBundleExtraCacheDeleteResult(
                item: item, outcome: .failed(
                    "\(item.url.lastPathComponent)：\(error.localizedDescription)"))
        }
    }

    nonisolated private static func isAllowedExtraCacheItem(
        _ item: RestoreBundleExtraCacheItem,
        environment: Environment
    ) -> Bool {
        let path = item.url.standardizedFileURL.path
        switch item.kind {
        case .configuratorFirmware:
            guard let expected = environment.configuratorFirmwareCacheURL?
                .standardizedFileURL.path else { return false }
            return path == expected
        case .personalizedBundle:
            guard let root = environment.personalizedBundleRoot?
                .standardizedFileURL.path else { return false }
            let parent = item.url.deletingLastPathComponent()
                .standardizedFileURL.path
            return parent == root
                && item.name.hasPrefix("PersonalizedBundle_")
                && RestoreBundleBundleName.isDirectChildName(item.name)
                && !RestoreBundleProtectedMRAArtifact.isProtectedName(item.name)
        }
    }

    // MARK: 清理

    /// 全选清理：先扫描，再逐个执行 TOCTOU 复核与删除。
    func cleanAll() -> RestoreBundleCleanReport {
        let scanResult = scan()
        return clean(
            scanResult.candidates,
            guidance: scanResult.guidance,
            now: scanResult.scannedAt)
    }

    /// 指定候选清理：每个候选都重新走完整门禁（进程/操作/冷却/身份）。
    func clean(_ candidates: [RestoreBundleCandidate]) -> RestoreBundleCleanReport {
        let now = environment.now()
        let fullDiskAccess = environment.fullDiskAccess()
        return clean(
            candidates,
            guidance: Self.guidance(for: fullDiskAccess),
            now: now)
    }

    private func clean(
        _ candidates: [RestoreBundleCandidate],
        guidance: RestoreBundleCleanerGuidance,
        now: Date
    ) -> RestoreBundleCleanReport {
        guard !candidates.isEmpty else {
            return RestoreBundleCleanReport(items: [], guidance: guidance)
        }

        // R11.31.10（D-02）：删除前统一复核跨进程恢复状态。
        // 活跃租约 / 在制事务 / UNKNOWN / 无法确定 ⇒ 全部拒绝。
        let restoreGate = environment.restoreGate()
        if !restoreGate.isClear {
            let items = candidates.map { candidate in
                RestoreBundleCleanItemResult(
                    candidate: candidate,
                    outcome: .refused(.restoreBlocked(restoreGate)))
            }
            return RestoreBundleCleanReport(items: items, guidance: guidance)
        }

        // R11.31.10（D-02）：取得删除期独占（权威 Restore 租约），
        // 在删除结束前排斥新的 MRA Restore 启动。
        let exclusion = environment.beginDeletionExclusion()
        if case .failed(let reason) = exclusion {
            let items = candidates.map { candidate in
                RestoreBundleCleanItemResult(
                    candidate: candidate,
                    outcome: .refused(
                        .deletionExclusionUnavailable(reason: reason)))
            }
            return RestoreBundleCleanReport(items: items, guidance: guidance)
        }
        defer { environment.endDeletionExclusion() }

        let items = candidates.map { candidate in
            RestoreBundleCleanItemResult(
                candidate: candidate,
                outcome: cleanOne(candidate, now: now))
        }
        return RestoreBundleCleanReport(items: items, guidance: guidance)
    }

    private func cleanOne(
        _ candidate: RestoreBundleCandidate,
        now: Date
    ) -> RestoreBundleCleanOutcome {
        // 1) 白名单父目录/容器预检（与异步后台作业共用同一套规则）。
        let expectedContainer: URL
        switch Self.preflight(
            candidate,
            parents: environment.parents,
            temporaryItemsURL: environment.temporaryItemsURL,
            protectedRoots: environment.protectedRoots) {
        case .refused(let refusal):
            return .refused(refusal)
        case .ready(let container):
            expectedContainer = container
        }

        // 2) 紧接删除之前的进程/操作门禁（fail-closed：未知即拒绝）。
        //    跨进程恢复门禁已在 clean() 入口复核；此处不再探测租约，避免把
        //    本函数外部持有的「删除期独占」误判为活跃 Restore。
        switch Self.evaluateProcessGate(environment.processNames()) {
        case .active(let names):
            return .refused(.processActive(names: names))
        case .unknown:
            return .refused(.processStateUnknown)
        case .clear:
            break
        }
        if let operation = environment.operation() {
            return .refused(.operationBusy(operation))
        }

        // 3)+4) TOCTOU 复核与递归 O_NOFOLLOW 删除（与异步后台作业共用）。
        return Self.performVerifiedRemoval(
            candidate: candidate,
            expectedContainer: expectedContainer,
            now: now,
            currentUID: environment.currentUID(),
            removeTree: environment.removeTree)
    }

    // MARK: - R11.31.11 异步清理入口（重型递归删除离开主线程）

    /// 异步批量清理：门禁/白名单/进程与操作锁仍在主线程逐候选求值，重型
    /// 递归删除在 `Task.detached(priority: .userInitiated)` 执行。
    ///
    /// 安全语义与同步 `clean(_:)` 完全一致：跨进程恢复门禁（租约/在制事务/
    /// UNKNOWN）、删除期独占租约、活跃进程（含 `mra-deep-restore-helper`）、
    /// 操作锁、`TemporaryItems` 未知项保留、`O_NOFOLLOW` 与 dev/ino TOCTOU
    /// 复核一个都不少。
    func deleteAsync(
        candidates: [RestoreBundleCandidate]
    ) async -> RestoreBundleCleanReport {
        let now = environment.now()
        let fullDiskAccess = environment.fullDiskAccess()
        return await deleteAsync(
            candidates,
            guidance: Self.guidance(for: fullDiskAccess),
            now: now)
    }

    /// 异步单删入口：与批量入口共用完全相同的门禁与后台删除原语。
    func deleteSingleAsync(
        _ candidate: RestoreBundleCandidate
    ) async -> RestoreBundleCleanItemResult {
        let now = environment.now()
        let fullDiskAccess = environment.fullDiskAccess()
        let report = await deleteAsync(
            [candidate],
            guidance: Self.guidance(for: fullDiskAccess),
            now: now)
        return report.items.first
            ?? RestoreBundleCleanItemResult(
                candidate: candidate,
                outcome: .refused(.unsafeCandidate))
    }

    /// 既有调用点的异步等价入口：与同步 `clean(_:)` 同签名，`await` 时走后台
    /// 删除；同步调用方（既有单测/入口）仍然解析到同步重载，行为完全不变。
    func clean(
        _ candidates: [RestoreBundleCandidate]
    ) async -> RestoreBundleCleanReport {
        await deleteAsync(candidates: candidates)
    }

    private func deleteAsync(
        _ candidates: [RestoreBundleCandidate],
        guidance: RestoreBundleCleanerGuidance,
        now: Date
    ) async -> RestoreBundleCleanReport {
        guard !candidates.isEmpty else {
            return RestoreBundleCleanReport(items: [], guidance: guidance)
        }

        // R11.31.11：并发二次触发直接拒绝（视图层另有 isDeleting 互斥）。
        guard !asyncDeletionInProgress else {
            let items = candidates.map {
                RestoreBundleCleanItemResult(
                    candidate: $0,
                    outcome: .refused(.cleanupInProgress))
            }
            return RestoreBundleCleanReport(items: items, guidance: guidance)
        }
        asyncDeletionInProgress = true
        defer { asyncDeletionInProgress = false }

        // R11.32A4（Track 3 / GPT #10）：主线程只冻结内存/主 actor 状态。
        let memorySnapshot = environment.mainThreadScanSnapshot()
        let probeBox = RestoreBundleScanEnvironmentBox(
            environment: memorySnapshot)
        // 临动作再查（后台）：/bin/ps（2.5s 硬超时）+ 租约/在制事务/UNKNOWN。
        let gateProbe = await Task.detached(priority: .userInitiated) {
            RestoreBundleCleaner.Environment.probeGates(
                environment: probeBox.environment)
        }.value
        // R11.31.10（D-02）：删除前统一复核跨进程恢复状态。
        // 活跃租约 / 在制事务 / UNKNOWN / 无法确定 ⇒ 全部拒绝。
        let restoreGate = gateProbe.restoreGate
        if !restoreGate.isClear {
            let items = candidates.map {
                RestoreBundleCleanItemResult(
                    candidate: $0,
                    outcome: .refused(.restoreBlocked(restoreGate)))
            }
            return RestoreBundleCleanReport(items: items, guidance: guidance)
        }

        // R11.31.10（D-02）：取得删除期独占（权威 Restore 租约），
        // 在删除结束前排斥新的 MRA Restore 启动。
        let exclusion = memorySnapshot.beginDeletionExclusion()
        if case .failed(let reason) = exclusion {
            let items = candidates.map {
                RestoreBundleCleanItemResult(
                    candidate: $0,
                    outcome: .refused(
                        .deletionExclusionUnavailable(reason: reason)))
            }
            return RestoreBundleCleanReport(items: items, guidance: guidance)
        }
        defer { memorySnapshot.endDeletionExclusion() }

        // 值快照：后台作业不持有 @MainActor 清理器或非 Sendable 环境闭包。
        let parents = memorySnapshot.parents
        let currentUID = memorySnapshot.currentUID()
        let protectedRoots = memorySnapshot.protectedRoots
        let temporaryItemsURL = memorySnapshot.temporaryItemsURL
        let removeTree = RestoreBundleTreeRemovalBox(
            remove: memorySnapshot.removeTree)
        let operationBusy = memorySnapshot.operation()
        let processNamesProbe = RestoreBundleProcessProbeBox(
            probe: memorySnapshot.processNames)

        var items: [RestoreBundleCleanItemResult] = []
        items.reserveCapacity(candidates.count)
        for candidate in candidates {
            // 1) 白名单预检（与同步路径共用同一套规则）。
            let expectedContainer: URL
            switch Self.preflight(
                candidate,
                parents: parents,
                temporaryItemsURL: temporaryItemsURL,
                protectedRoots: protectedRoots) {
            case .refused(let refusal):
                items.append(
                    RestoreBundleCleanItemResult(
                        candidate: candidate,
                        outcome: .refused(refusal)))
                continue
            case .ready(let container):
                expectedContainer = container
            }

            // 2)+3) 后台线程：临动作再查（进程/操作门禁）+ TOCTOU 复核 +
            // 递归 O_NOFOLLOW 删除；主线程绝不在此执行 ps/lstat 同步探测。
            let job = RestoreBundleAsyncRemovalJob(
                candidate: candidate,
                expectedContainer: expectedContainer,
                now: now,
                currentUID: currentUID,
                removeTree: removeTree,
                processNames: processNamesProbe,
                operationBusy: operationBusy)
            let outcome = await Task.detached(priority: .userInitiated) {
                job.perform()
            }.value
            items.append(
                RestoreBundleCleanItemResult(
                    candidate: candidate,
                    outcome: outcome))
        }
        return RestoreBundleCleanReport(items: items, guidance: guidance)
    }

    // MARK: R11.31.11 同步/异步共用的删除原语

    /// 白名单父目录/容器预检：只做名称与路径规则判断，不触进程、不删文件。
    ///
    /// 与 R11.31.10 的同步删除规则逐条一致（父目录存在 → 候选名规则 →
    /// 精确容器 → 直接子项 → MRA 受保护目录）。异步入口在后台删除前复用本
    /// 函数，确保两条路径的门禁不会漂移。
    nonisolated static func preflight(
        _ candidate: RestoreBundleCandidate,
        parents: [RestoreBundleParent],
        temporaryItemsURL: (URL) -> URL,
        protectedRoots: [URL]
    ) -> RestoreBundleCandidatePreflight {
        // 白名单父目录必须仍然存在（不递归、不跟随）。
        guard let parent = parents.first(where: {
            $0.id == candidate.parentID
        }) else {
            return .refused(.parentUnavailable(candidate.parentID))
        }
        let expectedContainer: URL
        switch candidate.kind {
        case .restoreBundle:
            guard RestoreBundleBundleName.isValid(candidate.name),
                  candidate.name.hasPrefix(
                    RestoreBundleBundleName.prefix) else {
                return .refused(.unsafeCandidate)
            }
            expectedContainer = parent.url
        case .temporaryItemsKnownResidual:
            guard candidate.parentID == .configuratorDeviceServiceTmp,
                  RestoreBundleTemporaryItemsResidual.isKnownResidualName(
                    candidate.name) else {
                return .refused(.unsafeCandidate)
            }
            expectedContainer = temporaryItemsURL(parent.url)
        case .temporaryItemsUnknownProtected:
            // 未知条目永远不是候选；即使被手工构造也绝不删除。
            return .refused(.unsafeCandidate)
        }
        guard RestoreBundleBundleName.isDirectChildName(candidate.name),
              !RestoreBundleProtectedMRAArtifact.isProtectedName(
                candidate.name),
              candidate.url.lastPathComponent == candidate.name,
              candidate.containerURL.standardizedFileURL.path
                == expectedContainer.standardizedFileURL.path,
              candidate.url.deletingLastPathComponent().standardizedFileURL.path
                == expectedContainer.standardizedFileURL.path,
              !RestoreBundleProtectedMRAArtifact.isInsideProtectedRoot(
                candidate.url,
                roots: protectedRoots) else {
            return .refused(.unsafeCandidate)
        }
        return .ready(container: expectedContainer)
    }

    /// TOCTOU 复核 + 递归 `O_NOFOLLOW` 删除：同步与后台异步作业共用。
    ///
    /// 只读取值快照（容器路径、时钟、UID）并调用删除原语，不接触任何
    /// `@MainActor` 状态，因此可以在后台线程安全执行。
    nonisolated static func performVerifiedRemoval(
        candidate: RestoreBundleCandidate,
        expectedContainer: URL,
        now: Date,
        currentUID: UInt32,
        removeTree: (URL, UInt64, UInt64) throws -> Int64
    ) -> RestoreBundleCleanOutcome {
        // 紧接删除之前的 TOCTOU 复核：容器与候选的类型/所有者/inode/
        // 冷却期全部重验。
        var containerInfo = stat()
        guard lstat(expectedContainer.path, &containerInfo) == 0 else {
            return .failed(
                RestoreBundleDeleteError.classify(
                    errno: errno,
                    path: expectedContainer.path))
        }
        let containerType = containerInfo.st_mode & S_IFMT
        if containerType == S_IFLNK { return .refused(.symbolicLink) }
        guard containerType == S_IFDIR else { return .refused(.notDirectory) }
        guard UInt64(containerInfo.st_dev) == candidate.containerDeviceID,
              UInt64(containerInfo.st_ino) == candidate.containerFileID else {
            return .refused(.candidateChanged)
        }

        var info = stat()
        guard lstat(candidate.url.path, &info) == 0 else {
            switch errno {
            case ENOENT:
                return .failed(.notFound(path: candidate.url.path))
            case EPERM, EACCES:
                return .failed(
                    .permissionDenied(path: candidate.url.path, code: errno))
            default:
                return .failed(
                    RestoreBundleDeleteError.classify(
                        errno: errno,
                        path: candidate.url.path))
            }
        }
        let type = info.st_mode & S_IFMT
        if type == S_IFLNK { return .refused(.symbolicLink) }
        guard type == S_IFDIR else { return .refused(.notDirectory) }
        guard info.st_uid == currentUID else {
            return .refused(.foreignOwner)
        }
        guard UInt64(info.st_dev) == candidate.deviceID,
              UInt64(info.st_ino) == candidate.fileID else {
            return .refused(.candidateChanged)
        }
        let scan = RestoreBundlePOSIX.latestModificationDate(in: candidate.url)
        guard case .known(let newest) = scan else {
            return .refused(.coolingUnknown)
        }
        let age = now.timeIntervalSince(newest)
        if age < RestoreBundlePOSIX.coolingSeconds {
            let remaining = Int(
                ceil(RestoreBundlePOSIX.coolingSeconds - age))
            return .refused(.stillCooling(remainingSeconds: max(1, remaining)))
        }

        // 递归 O_NOFOLLOW 删除（原语内部再次校验 inode）。
        do {
            let reclaimed = try removeTree(
                candidate.url,
                candidate.deviceID,
                candidate.fileID)
            return .deleted(reclaimedBytes: reclaimed)
        } catch let error as RestoreBundleDeleteError {
            return .failed(error)
        } catch {
            return .failed(
                .unexpected(path: candidate.url.path, code: 0))
        }
    }

    // MARK: 门禁计算

    nonisolated static func evaluateProcessGate(_ names: [String]?) -> RestoreBundleProcessGate {
        guard let names else { return .unknown }
        let active = names.filter { raw in
            let base = URL(fileURLWithPath: raw)
                .lastPathComponent
                .lowercased()
            // 系统常驻 MobileDeviceUpdater 永不单独锁死清理。
            if base == "mobiledeviceupdater" { return false }
            if configuratorServiceBaseNames.contains(base) {
                // 只认 proc_pidpath 落在 Apple Configurator.app 内的真实占用。
                return ConfiguratorProcessIdentity.isConfiguratorExecutable(raw)
            }
            if base.hasPrefix(monitoredProcessNamePrefix)
                || base.hasPrefix(legacyMonitoredProcessNamePrefix) {
                return ConfiguratorProcessIdentity.isConfiguratorExecutable(raw)
            }
            return monitoredProcessBaseNames.contains(base)
        }
        return active.isEmpty ? .clear : .active(names: active)
    }

    nonisolated static func evaluateOperationGate(_ operation: String?) -> RestoreBundleOperationGate {
        guard let operation else { return .idle }
        return .busy(operation: operation)
    }

    nonisolated static func evaluateFullDiskAccess(
        observations: [RestoreBundleParentObservation],
        probe: @autoclosure () -> RestoreBundleFullDiskAccessState
    ) -> RestoreBundleFullDiskAccessState {
        // 任一白名单父目录/单列的 TemporaryItems 被拒绝 ⇒ 指引用户授权
        // （这比 TCC 探测更直接）。
        if let denied = observations.first(where: {
            $0.status == .permissionDenied
                || $0.temporaryItems?.status == .permissionDenied
        }) {
            return .denied(parentID: denied.parent.id)
        }
        return probe()
    }

    nonisolated static func guidance(
        for state: RestoreBundleFullDiskAccessState
    ) -> RestoreBundleCleanerGuidance {
        switch state {
        case .notRequired:
            return RestoreBundleCleanerGuidance(
                fullDiskAccess: state,
                title: "无需完全磁盘访问权限",
                detail: "三个白名单临时目录均可读；清理只会在这些目录的直接子项内进行。",
                offersOpenFullDiskAccessSettings: false,
                requiresRelaunchAfterGrant: false)
        case .granted:
            return RestoreBundleCleanerGuidance(
                fullDiskAccess: state,
                title: "完全磁盘访问权限已开启",
                detail: "系统已允许读取受保护位置；清理仍只限于白名单目录的直接子项。",
                offersOpenFullDiskAccessSettings: false,
                requiresRelaunchAfterGrant: false)
        case .denied(let parentID):
            let subject = parentID?.displayName ?? "受保护位置"
            return RestoreBundleCleanerGuidance(
                fullDiskAccess: state,
                title: "需要完全磁盘访问权限",
                detail: "读取\(subject)被系统拒绝。请在「系统设置 → 隐私与安全性 → 完全磁盘访问权限」中为 MRA 授权，然后重新启动 App 再继续清理。若列表中未显示本软件，请点左下角「+」号从「应用程序」中选择「牛半仙Mac维修辅助工具」添加（或直接将软件图标拖入列表）。",
                offersOpenFullDiskAccessSettings: true,
                requiresRelaunchAfterGrant: true)
        case .unknown:
            return RestoreBundleCleanerGuidance(
                fullDiskAccess: state,
                title: "无法确认完全磁盘访问权限状态",
                detail: "若系统提示无权限，请在「系统设置 → 隐私与安全性 → 完全磁盘访问权限」中授权并重启 App；清理只会在可读的白名单目录内进行。",
                offersOpenFullDiskAccessSettings: false,
                requiresRelaunchAfterGrant: false)
        }
    }

    // MARK: 单个父目录扫描

    nonisolated private static func scan(
        environment: Environment,
        parent: RestoreBundleParent,
        now: Date
    ) -> RestoreBundleParentObservation {
        let access = environment.parentAccess(parent.url)
        switch access {
        case .missing:
            return Self.observation(parent, status: .missing)
        case .permissionDenied:
            return Self.observation(parent, status: .permissionDenied)
        case .symbolicLink:
            return Self.observation(parent, status: .symbolicLink)
        case .notDirectory:
            return Self.observation(parent, status: .notDirectory)
        case .failed(let code):
            return Self.observation(parent, status: .failed("errno \(code)"))
        case .directory:
            break
        }

        let names: [String]
        do {
            names = try RestoreBundlePOSIX.listDirectChildNames(of: parent.url)
        } catch let error as RestoreBundleDeleteError {
            switch error {
            case .notFound:
                return Self.observation(parent, status: .missing)
            case .permissionDenied:
                return Self.observation(parent, status: .permissionDenied)
            case .symbolicLink:
                return Self.observation(parent, status: .symbolicLink)
            case .notDirectory:
                return Self.observation(parent, status: .notDirectory)
            case .unsafePath, .unexpected:
                return Self.observation(parent, status: .failed("\(error)"))
            }
        } catch {
            return Self.observation(
                parent, status: .failed(error.localizedDescription))
        }

        var candidates: [RestoreBundleCandidate] = []
        var rejections: [RestoreBundleRejection] = []
        for name in names.sorted() {
            // 噪声控制：只有带 restore_bundle_ 前缀的近义项才记录拒绝原因，
            // 其余临时文件不属于本功能，直接忽略。
            guard name.hasPrefix(RestoreBundleBundleName.prefix) else { continue }
            switch Self.inspect(
                environment: environment,
                container: parent.url,
                parentID: parent.id,
                kind: .restoreBundle,
                name: name,
                now: now) {
            case .candidate(let candidate):
                candidates.append(candidate)
            case .rejected(let reason):
                rejections.append(
                    RestoreBundleRejection(
                        parentID: parent.id,
                        name: name,
                        reason: reason))
            case .vanished:
                continue
            }
        }
        let temporaryItems = parent.id == .configuratorDeviceServiceTmp
            ? Self.scanTemporaryItems(
                environment: environment, under: parent, now: now)
            : nil
        return RestoreBundleParentObservation(
            parent: parent,
            status: .scanned,
            candidates: candidates,
            rejections: rejections,
            temporaryItems: temporaryItems)
    }

    /// R11.31.10：单列扫描精确的 `DeviceService/Data/tmp/TemporaryItems`。
    ///
    /// 只把**可识别**的恢复残留当作候选（`PersonalizedBundleRestore` 与 UUID
    /// 临时目录，规则见 `RestoreBundleTemporaryItemsResidual`）；其余未知条目
    /// 全部进入 `protectedEntries`，只展示、永不删除，绝不清空整个目录。
    nonisolated private static func scanTemporaryItems(
        environment: Environment,
        under parent: RestoreBundleParent,
        now: Date
    ) -> RestoreBundleTemporaryItemsObservation {
        let url = environment.temporaryItemsURL(parent.url)
        func unavailable(
            _ status: RestoreBundleParentScanStatus
        ) -> RestoreBundleTemporaryItemsObservation {
            RestoreBundleTemporaryItemsObservation(
                url: url,
                status: status,
                candidates: [],
                rejections: [],
                protectedEntries: [])
        }

        switch environment.parentAccess(url) {
        case .missing:
            return unavailable(.missing)
        case .permissionDenied:
            return unavailable(.permissionDenied)
        case .symbolicLink:
            return unavailable(.symbolicLink)
        case .notDirectory:
            return unavailable(.notDirectory)
        case .failed(let code):
            return unavailable(.failed("errno \(code)"))
        case .directory:
            break
        }

        let names: [String]
        do {
            names = try RestoreBundlePOSIX.listDirectChildNames(of: url)
        } catch let error as RestoreBundleDeleteError {
            switch error {
            case .notFound:
                return unavailable(.missing)
            case .permissionDenied:
                return unavailable(.permissionDenied)
            case .symbolicLink:
                return unavailable(.symbolicLink)
            case .notDirectory:
                return unavailable(.notDirectory)
            case .unsafePath, .unexpected:
                return unavailable(.failed("\(error)"))
            }
        } catch {
            return unavailable(.failed(error.localizedDescription))
        }

        var candidates: [RestoreBundleCandidate] = []
        var rejections: [RestoreBundleRejection] = []
        var protectedEntries: [RestoreBundleProtectedEntry] = []
        for name in names.sorted() {
            guard RestoreBundleBundleName.isDirectChildName(name) else { continue }
            if !RestoreBundleTemporaryItemsResidual.isKnownResidualName(name) {
                // 未知条目：保留 + 显式提示，永不删除。
                let entryURL = url.appendingPathComponent(
                    name,
                    isDirectory: true)
                var info = stat()
                let isDirectory = lstat(entryURL.path, &info) == 0
                    && (info.st_mode & S_IFMT) == S_IFDIR
                protectedEntries.append(
                    RestoreBundleProtectedEntry(
                        name: name,
                        isDirectory: isDirectory))
                continue
            }
            switch Self.inspect(
                environment: environment,
                container: url,
                parentID: parent.id,
                kind: .temporaryItemsKnownResidual,
                name: name,
                now: now) {
            case .candidate(let candidate):
                candidates.append(candidate)
            case .rejected(let reason):
                rejections.append(
                    RestoreBundleRejection(
                        parentID: parent.id,
                        name: name,
                        reason: reason))
            case .vanished:
                continue
            }
        }
        return RestoreBundleTemporaryItemsObservation(
            url: url,
            status: .scanned,
            candidates: candidates,
            rejections: rejections,
            protectedEntries: protectedEntries)
    }

    private enum CandidateInspection {
        case candidate(RestoreBundleCandidate)
        case rejected(RestoreBundleRejectionReason)
        case vanished
    }

    nonisolated private static func inspect(
        environment: Environment,
        container: URL,
        parentID: RestoreBundleParentID,
        kind: ConfiguratorCleanupTargetKind,
        name: String,
        now: Date
    ) -> CandidateInspection {
        switch kind {
        case .restoreBundle:
            guard RestoreBundleBundleName.isValid(name),
                  RestoreBundleBundleName.isDirectChildName(name) else {
                return .rejected(.nameMismatch)
            }
        case .temporaryItemsKnownResidual:
            guard RestoreBundleTemporaryItemsResidual.isKnownResidualName(name),
                  RestoreBundleBundleName.isDirectChildName(name) else {
                return .rejected(.nameMismatch)
            }
        case .temporaryItemsUnknownProtected:
            return .rejected(.nameMismatch)
        }
        // R11.31.10：MRA 自身目录（在制任务/原始日志归档/预热包）绝不触碰。
        guard !RestoreBundleProtectedMRAArtifact.isProtectedName(name) else {
            return .rejected(.protectedMRAArtifact)
        }
        let url = container.appendingPathComponent(name, isDirectory: true)
        guard url.deletingLastPathComponent().standardizedFileURL.path
                == container.standardizedFileURL.path else {
            return .rejected(.notDirectChild)
        }
        guard !RestoreBundleProtectedMRAArtifact.isInsideProtectedRoot(
            url,
            roots: environment.protectedRoots) else {
            return .rejected(.protectedMRAArtifact)
        }
        // 容器 TOCTOU 基线：删除前会再次 lstat 并核对 dev/inode。
        var containerInfo = stat()
        guard lstat(container.path, &containerInfo) == 0 else {
            switch errno {
            case ENOENT: return .vanished
            case EPERM, EACCES: return .rejected(.permissionDenied)
            default: return .rejected(.unreadable(code: errno))
            }
        }
        let containerType = containerInfo.st_mode & S_IFMT
        if containerType == S_IFLNK { return .rejected(.symbolicLink) }
        guard containerType == S_IFDIR else { return .rejected(.notDirectory) }

        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            switch errno {
            case ENOENT: return .vanished
            case EPERM, EACCES: return .rejected(.permissionDenied)
            default: return .rejected(.unreadable(code: errno))
            }
        }
        let type = info.st_mode & S_IFMT
        if type == S_IFLNK { return .rejected(.symbolicLink) }
        guard type == S_IFDIR else { return .rejected(.notDirectory) }
        let currentUID = environment.currentUID()
        guard info.st_uid == currentUID else {
            return .rejected(
                .foreignOwner(uid: info.st_uid, expected: currentUID))
        }
        let modifiedAt: Date
        switch RestoreBundlePOSIX.latestModificationDate(in: url) {
        case .unknown:
            return .rejected(.modificationTimeUnknown)
        case .known(let newest):
            modifiedAt = newest
        }
        let age = now.timeIntervalSince(modifiedAt)
        if age < RestoreBundlePOSIX.coolingSeconds {
            let remaining = Int(ceil(RestoreBundlePOSIX.coolingSeconds - age))
            return .rejected(
                .cooling(remainingSeconds: max(1, remaining)))
        }
        // D-03：先给出未统计占位；真实体积由后台 `measuredScan` 写入。
        return .candidate(
            RestoreBundleCandidate(
                parentID: parentID,
                kind: kind,
                name: name,
                url: url,
                containerURL: container,
                containerDeviceID: UInt64(containerInfo.st_dev),
                containerFileID: UInt64(containerInfo.st_ino),
                sizeEstimate: ConfiguratorDirectorySizeEstimate(),
                sizeMeasured: false,
                modifiedAt: modifiedAt,
                deviceID: UInt64(info.st_dev),
                fileID: UInt64(info.st_ino)))
    }

    nonisolated private static func observation(
        _ parent: RestoreBundleParent,
        status: RestoreBundleParentScanStatus
    ) -> RestoreBundleParentObservation {
        RestoreBundleParentObservation(
            parent: parent,
            status: status,
            candidates: [],
            rejections: [],
            temporaryItems: nil)
    }
}

// MARK: - R11.32A4（Track 3 / GPT #10）后台扫描环境快照（两段式）

/// 后台门禁探测结果：只在 `Task.detached` 内产生，以值快照回传主线程。
struct RestoreBundleBackgroundGateProbe: Equatable, Sendable {
    let processNames: [String]?
    let restoreGate: RestoreBundleRestoreGate
}

extension RestoreBundleCleaner.Environment {
    /// 第一段（**主线程**）：只冻结内存 / 主 actor 状态。
    ///
    /// 生产 `operation` 闭包内部是 `MainActor.assumeIsolated`；若把它带进
    /// `Task.detached` 会直接 trap。冻结后后台只读这些值，不再调用原闭包。
    /// **绝不**在此调用 `processNames()`（`/bin/ps`）或 `restoreGate()`（租约/
    /// 事务目录文件探测）——它们属于第二段的后台探测。
    @MainActor
    func mainThreadScanSnapshot() -> RestoreBundleCleaner.Environment {
        let frozenNow = now()
        let frozenUID = currentUID()
        let frozenOperation = operation()
        let frozenFullDiskAccess = fullDiskAccess()
        var snapshot = self
        snapshot.now = { frozenNow }
        snapshot.currentUID = { frozenUID }
        snapshot.operation = { frozenOperation }
        snapshot.fullDiskAccess = { frozenFullDiskAccess }
        return snapshot
    }

    /// 第二段（**后台线程**）：执行 `/bin/ps`（内部 2.5s 硬超时）与租约/
    /// 在制事务/UNKNOWN 目录探测。禁止在主线程调用。
    nonisolated static func probeGates(
        environment: RestoreBundleCleaner.Environment
    ) -> RestoreBundleBackgroundGateProbe {
        RestoreBundleBackgroundGateProbe(
            processNames: environment.processNames(),
            restoreGate: environment.restoreGate())
    }

    /// 把后台探测结果合并回内存快照，供后台结构扫描 / 删除预检只读。
    nonisolated func applying(
        _ probe: RestoreBundleBackgroundGateProbe
    ) -> RestoreBundleCleaner.Environment {
        var environment = self
        environment.processNames = { probe.processNames }
        environment.restoreGate = { probe.restoreGate }
        return environment
    }
}
