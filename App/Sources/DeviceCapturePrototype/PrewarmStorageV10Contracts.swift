import Foundation

/// R11.31.10 前置契约冻结（只新增类型，不改变既有公开 API）。
/// 供 Track A（外置预热盘）与 Track B（Configurator 清理）在独立 worktree 中引用。

// MARK: - 外置预热存储与迁移契约（Track A）

enum PrewarmStorageLocationKind: String, Codable, Equatable, Sendable {
    case internalCache
    case externalVolume
}

enum PrewarmExternalWritePolicy: String, Codable, Equatable, Sendable {
    /// 保留内置已有包；后续新增包落外置受管根。
    case externalNewOnly
    /// 默认内置根。
    case internalDefault
}

/// 外置受管根描述：以「卷 UUID + 相对路径」绑定，绝不跨机沿用宿主绝对路径。
struct PrewarmManagedRootDescriptor: Codable, Equatable, Sendable {
    var volumeUUID: String
    var relativePath: String
    var displayName: String
    var schemaVersion: Int

    init(
        volumeUUID: String,
        relativePath: String,
        displayName: String,
        schemaVersion: Int = 1
    ) {
        self.volumeUUID = volumeUUID
        self.relativePath = relativePath
        self.displayName = displayName
        self.schemaVersion = schemaVersion
    }
}

enum PrewarmRemovalOutcome: Equatable, Sendable {
    case removed(reclaimedBytes: Int64)
    /// 仅根目录在线且 lstat 返回 ENOENT 时摘除索引。
    case prunedMissingRecord
    /// 目录已删除但索引写失败：绝不返回成功。
    case partialIndexWriteFailed(reason: String)
    case rejected(reason: String)
}

struct PrewarmMigrationOutcome: Equatable, Sendable {
    var migratedCount: Int
    var skippedCount: Int
    var failedCount: Int
    var reclaimedInternalBytes: Int64
    var messages: [String]

    init(
        migratedCount: Int = 0,
        skippedCount: Int = 0,
        failedCount: Int = 0,
        reclaimedInternalBytes: Int64 = 0,
        messages: [String] = []
    ) {
        self.migratedCount = migratedCount
        self.skippedCount = skippedCount
        self.failedCount = failedCount
        self.reclaimedInternalBytes = reclaimedInternalBytes
        self.messages = messages
    }
}

// MARK: - Apple Configurator 清理增强契约（Track B）

enum ConfiguratorCleanupTargetKind: String, Codable, Equatable, Sendable {
    case restoreBundle
    case temporaryItemsKnownResidual
    case temporaryItemsUnknownProtected
}

struct ConfiguratorDirectorySizeEstimate: Equatable, Sendable {
    var logicalBytes: Int64
    var allocatedBytes: Int64
    var unreadableEntryCount: Int
    var isEstimate: Bool

    init(
        logicalBytes: Int64 = 0,
        allocatedBytes: Int64 = 0,
        unreadableEntryCount: Int = 0,
        isEstimate: Bool = true
    ) {
        self.logicalBytes = logicalBytes
        self.allocatedBytes = allocatedBytes
        self.unreadableEntryCount = unreadableEntryCount
        self.isEstimate = isEstimate
    }
}
