import Foundation

// R11.31.2A Track A：固件库纯投影 / 生产体积门禁 / 清理与重扫结果类型。
//
// 这些类型全部是可在主线程之外单测的纯逻辑或模型层事实，不读磁盘、
// 不持有任何状态：
// - 生产固件列表默认使用 `FirmwareLibraryProjection.visibleEntries`，
//   彻底不展示「离线·已移动」僵尸条目；
// - 生产扫描使用 `FirmwareIPSWSizeGate.productionMinimumByteSize`（10 MB），
//   忽略空壳 / 假测试 `.ipsw`，低层扫描函数默认 0 以保持既有单测兼容；
// - 清理只针对固件库索引 JSON，绝不删除磁盘文件，也不触碰外置盘指纹缓存。

/// R11.31.2A：固件库展示纯投影。
enum FirmwareLibraryProjection {
    /// 生产列表默认可见条目：排除已确认离线 / 已移动的索引记录。
    static func visibleEntries(
        _ entries: [FirmwareLibraryEntry]
    ) -> [FirmwareLibraryEntry] {
        entries.filter(isVisible)
    }

    /// 严格「在线可用」条目（`.available`），用于完成反馈 / 批量管理统计。
    static func availableEntries(
        _ entries: [FirmwareLibraryEntry]
    ) -> [FirmwareLibraryEntry] {
        entries.filter { $0.state == .available }
    }

    static func isVisible(_ entry: FirmwareLibraryEntry) -> Bool {
        entry.state != .missing
    }
}

/// R11.31.2A：生产扫描的 IPSW 最小体积门禁。
enum FirmwareIPSWSizeGate {
    /// 生产默认阈值：小于 10 MB 的 `.ipsw` 视为空壳 / 假夹具并跳过。
    static let productionMinimumByteSize: UInt64 = 10 * 1024 * 1024

    /// 阈值 0 表示不启用门禁；大小未知时保守放行，避免误杀真实固件。
    static func shouldInclude(
        sizeBytes: UInt64?,
        minimumByteSize: UInt64
    ) -> Bool {
        guard minimumByteSize > 0 else { return true }
        guard let sizeBytes else { return true }
        return sizeBytes >= minimumByteSize
    }

    /// 从文件属性读取大小（不做内容读取；调用方需保证不在渲染期同步调用）。
    static func fileSize(
        of url: URL,
        fileManager: FileManager = .default
    ) -> UInt64? {
        guard let attributes = try? fileManager.attributesOfItem(
            atPath: url.path),
              let number = attributes[.size] as? NSNumber else {
            return nil
        }
        return number.uint64Value
    }

    /// 纯尺寸过滤投影（mdfind 发现结果同一门禁，可注入 `fileSize` 单测）。
    static func filtering(
        _ urls: [URL],
        minimumByteSize: UInt64,
        fileSize: (URL) -> UInt64?
    ) -> [URL] {
        guard minimumByteSize > 0 else { return urls }
        return urls.filter {
            shouldInclude(
                sizeBytes: fileSize($0),
                minimumByteSize: minimumByteSize)
        }
    }
}

/// R11.31.2A：固件库索引清理结果（只反映索引记录变化，绝不涉及磁盘文件）。
struct FirmwareLibraryCleanupResult: Equatable, Sendable {
    let removedEntryIDs: [UUID]
    let remainingEntryCount: Int

    var removedCount: Int { removedEntryIDs.count }

    static let none = FirmwareLibraryCleanupResult(
        removedEntryIDs: [],
        remainingEntryCount: 0)
}

/// R11.31.2A：清理时的存在性判定（生产走 FileManager，测试可注入）。
enum FirmwareLibraryFileExistence {
    /// 路径不存在即视为已确认失效；但父目录存在却不可读时无法确认，
    /// 保留记录，避免权限瞬间问题误删索引。
    static func existsOrUnconfirmable(
        _ url: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        if fileManager.fileExists(atPath: url.path) { return true }
        let parent = url.deletingLastPathComponent()
        if fileManager.fileExists(atPath: parent.path),
           !fileManager.isReadableFile(atPath: parent.path) {
            return true
        }
        return false
    }
}

/// R11.31.2A：一次「重新扫描」的真实结果（供视图与测试断言）。
struct FirmwareRescanOutcome: Equatable, Sendable {
    let availableCount: Int
    let cleanedMissingCount: Int
    let discoveredCandidateCount: Int
    let mountedVolumeCandidateCount: Int
    let summary: String?
    let skippedForRestore: Bool

    static func skippedForActiveRestore(
        availableCount: Int,
        summary: String
    ) -> FirmwareRescanOutcome {
        FirmwareRescanOutcome(
            availableCount: availableCount,
            cleanedMissingCount: 0,
            discoveredCandidateCount: 0,
            mountedVolumeCandidateCount: 0,
            summary: summary,
            skippedForRestore: true)
    }
}
