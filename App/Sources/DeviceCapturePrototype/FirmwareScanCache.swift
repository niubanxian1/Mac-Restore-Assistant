import Foundation

// MARK: - R11.31B 外置卷资源值 / 安全过滤

/// 外置卷资源值快照。生产实现读取 `URLResourceValues`；单元测试可注入伪造卷，
/// 从而覆盖网络卷 / 只读卷 / Time Machine 卷等分支而不真的挂载磁盘。
struct FirmwareVolumeResourceValues: Equatable, Sendable {
    var isLocal: Bool?
    var isReadOnly: Bool?
    var isBrowsable: Bool?
    var volumeUUID: String?
    var volumeName: String?
    var totalCapacity: Int64?

    init(
        isLocal: Bool? = nil,
        isReadOnly: Bool? = nil,
        isBrowsable: Bool? = nil,
        volumeUUID: String? = nil,
        volumeName: String? = nil,
        totalCapacity: Int64? = nil
    ) {
        self.isLocal = isLocal
        self.isReadOnly = isReadOnly
        self.isBrowsable = isBrowsable
        self.volumeUUID = volumeUUID
        self.volumeName = volumeName
        self.totalCapacity = totalCapacity
    }

    static func read(from url: URL) throws -> FirmwareVolumeResourceValues {
        let values = try url.resourceValues(forKeys: resourceKeys)
        return FirmwareVolumeResourceValues(
            isLocal: values.volumeIsLocal,
            isReadOnly: values.volumeIsReadOnly,
            isBrowsable: values.volumeIsBrowsable,
            volumeUUID: values.volumeUUIDString,
            volumeName: values.volumeName,
            totalCapacity: values.volumeTotalCapacity.map(Int64.init))
    }

    private static let resourceKeys: Set<URLResourceKey> = [
        .volumeIsLocalKey,
        .volumeIsReadOnlyKey,
        .volumeIsBrowsableKey,
        .volumeUUIDStringKey,
        .volumeNameKey,
        .volumeTotalCapacityKey,
    ]
}

/// 外置卷安全策略（纯函数，全部可注入）：
/// - 只处理本地卷（`.volumeIsLocalKey == true`），网络卷直接跳过；
/// - 跳过只读卷（DMG / 只读镜像）；
/// - 跳过 Time Machine 备份卷（卷名或卷根标记）；
/// - 跳过隐藏 / 系统目录名；
/// - 浅扫时跳过 Spotlight / 废纸篓 / fsevents 等系统目录。
enum ExternalVolumeScanPolicy {
    /// 浅扫时永不进入的目录名（R11.31B P1-6）。
    static let skippedDirectoryNames: Set<String> = [
        ".Spotlight-V100", ".Trashes", ".fseventsd", "System", "Library",
    ]

    /// Time Machine 备份卷根标记（任一存在即判定为备份卷）。
    static let timeMachineMarkerNames: [String] = [
        "Backups.backupdb", ".com.apple.TimeMachine.MachineID.plist",
    ]

    /// 卷名中包含即判定为 Time Machine（大小写不敏感）。
    static let timeMachineNameFragments: [String] = [
        "time machine", "timemachine",
    ]

    /// 卷的展示名：优先 `volumeName`，否则用挂载点最后一段。
    static func displayName(
        for volume: URL,
        values: FirmwareVolumeResourceValues
    ) -> String {
        let name = values.volumeName?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !name.isEmpty { return name }
        return volume.lastPathComponent
    }

    /// 判断 `/Volumes` 下的一个挂载点是否允许参与外置盘浅扫。
    ///
    /// - `rootContains` 用于探测卷根标记（默认 `FileManager.fileExists`），
    ///   测试可注入闭包伪造 Time Machine 卷。
    static func isEligibleVolume(
        _ volume: URL,
        values: FirmwareVolumeResourceValues,
        rootContains: (URL, String) -> Bool = { url, name in
            FileManager.default.fileExists(
                atPath: url.appendingPathComponent(name).path)
        }
    ) -> Bool {
        // 网络卷 / 未知卷：`.volumeIsLocalKey != true` 一律跳过。
        guard values.isLocal == true else { return false }
        // 只读 DMG 镜像不扫描。
        guard values.isReadOnly != true else { return false }
        guard !isForbiddenFirmwareDiscoveryRoot(volume) else { return false }

        let mountName = volume.lastPathComponent
        guard !mountName.hasPrefix(".") else { return false }
        guard !skippedDirectoryNames.contains(mountName) else { return false }

        let name = displayName(for: volume, values: values)
        let lowercasedName = name.lowercased()
        if timeMachineNameFragments.contains(where: {
            lowercasedName.contains($0)
        }) {
            return false
        }
        if timeMachineMarkerNames.contains(where: {
            rootContains(volume, $0)
        }) {
            return false
        }

        // 隐藏 / 系统目录挂载点不参与。
        if skippedDirectoryNames.contains(name) { return false }
        if (try? volume.resourceValues(forKeys: [.isDirectoryKey]))?
            .isDirectory == false {
            return false
        }
        return true
    }

    /// 浅扫时是否跳过某个条目。
    static func shouldSkipScannedEntry(
        name: String,
        isHidden: Bool,
        isPackage: Bool
    ) -> Bool {
        if isHidden && !isICloudPlaceholderName(name) { return true }
        if isPackage { return true }
        if skippedDirectoryNames.contains(name) { return true }
        return false
    }
}

/// 外置卷浅扫硬上限：根目录 + 最多 2 层子目录，单卷最多访问 20_000 个条目。
/// 绝不深扫素材盘，绝不做内容读取或哈希。
struct ExternalVolumeShallowScanLimits: Equatable, Sendable {
    let maximumDepth: Int
    let maximumEntries: Int
    let maximumIPSWs: Int

    init(
        maximumDepth: Int = 3,
        maximumEntries: Int = 20_000,
        maximumIPSWs: Int = 1_024
    ) {
        self.maximumDepth = max(0, maximumDepth)
        self.maximumEntries = max(1, maximumEntries)
        self.maximumIPSWs = max(1, maximumIPSWs)
    }

    static let standard = ExternalVolumeShallowScanLimits()
}

struct ExternalVolumeShallowScanResult: Equatable, Sendable {
    let volumeRoot: URL
    let ipswURLs: [URL]
    let visitedEntryCount: Int
    let truncated: Bool

    static func empty(volumeRoot: URL) -> ExternalVolumeShallowScanResult {
        ExternalVolumeShallowScanResult(
            volumeRoot: volumeRoot,
            ipswURLs: [],
            visitedEntryCount: 0,
            truncated: false)
    }
}

/// 外置卷一次性只读浅扫。纯目录枚举：只调用 `contentsOfDirectory` 读名字，
/// 不打开文件、不读内容、不创建任何长期文件描述符（零 `O_EVTONLY` 句柄）。
enum ExternalVolumeShallowScanner {
    static func scan(
        volumeRoot: URL,
        limits: ExternalVolumeShallowScanLimits = .standard,
        minimumByteSize: UInt64 = 0,
        fileManager: FileManager = .default,
        propertyReader: (URL) throws -> FirmwareLibraryDirectoryEntryProperties =
            inspectFirmwareDirectoryEntryProperties,
        forbiddenPath: (URL) -> Bool = isForbiddenFirmwareDiscoveryPath
    ) -> ExternalVolumeShallowScanResult {
        let root = volumeRoot.resolvingSymlinksInPath().standardizedFileURL
        guard !isForbiddenFirmwareDiscoveryRoot(root),
              (try? root.resourceValues(forKeys: [.isDirectoryKey]))?
                .isDirectory == true else {
            return .empty(volumeRoot: root)
        }

        var ipswURLs: [URL] = []
        var visitedEntryCount = 0
        var truncated = false
        var pendingDirectories: [(url: URL, depth: Int)] = [(root, 0)]
        var pendingIndex = 0
        var seenDirectories = Set<String>([root.path])

        scanLoop: while pendingIndex < pendingDirectories.count {
            let current = pendingDirectories[pendingIndex]
            pendingIndex += 1
            guard !forbiddenPath(current.url) else { continue }
            let children: [URL]
            do {
                children = try fileManager.contentsOfDirectory(
                    at: current.url,
                    includingPropertiesForKeys: [
                        .isDirectoryKey, .isPackageKey, .isRegularFileKey,
                        .isSymbolicLinkKey,
                    ],
                    options: [])
            } catch {
                continue
            }
            let sortedChildren = children.sorted {
                $0.lastPathComponent.localizedStandardCompare(
                    $1.lastPathComponent) == .orderedAscending
            }
            for child in sortedChildren {
                guard visitedEntryCount < limits.maximumEntries else {
                    truncated = true
                    break scanLoop
                }
                visitedEntryCount += 1
                let values = try? propertyReader(child)
                let name = child.lastPathComponent
                if values?.isSymbolicLink == true { continue }
                if values?.isDirectory == true {
                    let isHidden = name.hasPrefix(".")
                    let isPackage = values?.isPackage == true
                    guard current.depth < limits.maximumDepth,
                          !ExternalVolumeScanPolicy.shouldSkipScannedEntry(
                            name: name,
                            isHidden: isHidden,
                            isPackage: isPackage) else {
                        continue
                    }
                    let standardized = child
                        .resolvingSymlinksInPath().standardizedFileURL
                    guard seenDirectories.insert(standardized.path).inserted
                    else { continue }
                    pendingDirectories.append((
                        url: standardized, depth: current.depth + 1))
                    continue
                }
                let isHidden = name.hasPrefix(".")
                guard isIPSWCandidateName(name),
                      !isHidden || isICloudPlaceholderName(name),
                      !forbiddenPath(child) else {
                    continue
                }
                if let values, values.isRegularFile == false { continue }
                // R11.31.2A：生产 10 MB 防呆阈值；低层默认 0 不启用，
                // 保持既有单测语义不变。
                if minimumByteSize > 0 {
                    let sizeBytes = FirmwareIPSWSizeGate.fileSize(
                        of: child, fileManager: fileManager)
                    guard FirmwareIPSWSizeGate.shouldInclude(
                        sizeBytes: sizeBytes,
                        minimumByteSize: minimumByteSize) else { continue }
                }
                guard ipswURLs.count < limits.maximumIPSWs else {
                    truncated = true
                    break scanLoop
                }
                ipswURLs.append(
                    child.resolvingSymlinksInPath().standardizedFileURL)
            }
        }

        return ExternalVolumeShallowScanResult(
            volumeRoot: root,
            ipswURLs: ipswURLs,
            visitedEntryCount: visitedEntryCount,
            truncated: truncated)
    }
}

// MARK: - R11.31B 跨重插稳定指纹缓存

/// 文件 stat 指纹。`dev` / `ino` 只用于诊断与挂载点解析，**不进入缓存键**，
/// 因此外置盘重新插入后 `st_dev` 漂移不会让缓存失效。
struct IPSWFileStatFingerprint: Equatable, Sendable {
    let sizeBytes: UInt64
    let mtimeNs: Int64
    let dev: UInt64
    let ino: UInt64

    static func read(_ url: URL) throws -> IPSWFileStatFingerprint {
        var fileStat = stat()
        let status = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.lstat(path, &fileStat)
        }
        guard status == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return IPSWFileStatFingerprint(
            sizeBytes: UInt64(fileStat.st_size),
            mtimeNs: Int64(fileStat.st_mtimespec.tv_sec) * 1_000_000_000
                + Int64(fileStat.st_mtimespec.tv_nsec),
            dev: UInt64(fileStat.st_dev),
            ino: UInt64(fileStat.st_ino))
    }
}

/// 稳定缓存键：
/// - 有 `volumeUUIDStringKey`：`volumeUUID + relativePath + fileSize + mtime`；
/// - exFAT / FAT32 等无 UUID 卷降级为
///   `volumeName + totalCapacity + relativePath + fileSize + mtime`。
/// 两种键都不包含 `st_dev` / `st_ino`，重插后依然命中。
struct IPSWIndexCacheKey: Codable, Equatable, Hashable, Sendable {
    let volumeUUID: String?
    let volumeName: String
    let totalCapacity: Int64?
    let relativePath: String
    let fileSize: UInt64
    let mtimeNs: Int64

    var usesVolumeUUID: Bool { volumeUUID != nil }

    var stableString: String {
        if let volumeUUID {
            return "uuid:\(volumeUUID)|rel:\(relativePath)"
                + "|size:\(fileSize)|mtime:\(mtimeNs)"
        }
        return "fallback:\(volumeName)"
            + "|cap:\(totalCapacity.map(String.init) ?? "-")"
            + "|rel:\(relativePath)|size:\(fileSize)|mtime:\(mtimeNs)"
    }
}

struct IPSWIndexCacheKeyBuilder {
    var volumeValuesReader: (URL) throws -> FirmwareVolumeResourceValues
    var fileStatReader: (URL) throws -> IPSWFileStatFingerprint
    /// 测试可注入卷根解析；nil 时按 `st_dev` 向上回溯真实挂载点。
    var volumeRootProvider: ((URL) -> URL?)?

    init(
        volumeValuesReader: @escaping (URL) throws ->
            FirmwareVolumeResourceValues = {
                try FirmwareVolumeResourceValues.read(from: $0)
            },
        fileStatReader: @escaping (URL) throws -> IPSWFileStatFingerprint = {
            try IPSWFileStatFingerprint.read($0)
        },
        volumeRootProvider: ((URL) -> URL?)? = nil
    ) {
        self.volumeValuesReader = volumeValuesReader
        self.fileStatReader = fileStatReader
        self.volumeRootProvider = volumeRootProvider
    }

    func volumeRoot(forFileAt url: URL) -> URL {
        if let provided = volumeRootProvider?(url) {
            return provided.standardizedFileURL
        }
        if let resolved = Self.defaultVolumeRoot(
            forFileAt: url,
            fileStatReader: fileStatReader) {
            return resolved
        }
        return url.deletingLastPathComponent().standardizedFileURL
    }

    /// 已知挂载点时直接构造键（挂载事件浅扫使用）。
    func key(for url: URL, volumeRoot: URL) -> IPSWIndexCacheKey? {
        do {
            let stat = try fileStatReader(url)
            let root = volumeRoot.resolvingSymlinksInPath()
                .standardizedFileURL
            let file = url.resolvingSymlinksInPath().standardizedFileURL
            let values = try volumeValuesReader(root)
            return Self.makeKey(
                stat: stat,
                values: values,
                relativePath: Self.relativePath(of: file, under: root))
        } catch {
            return nil
        }
    }

    /// 只有文件 URL 时构造键（固件库同步 metadata loader 使用）。
    func key(forFileAt url: URL) -> IPSWIndexCacheKey? {
        let root = volumeRoot(forFileAt: url)
        return key(for: url, volumeRoot: root)
    }

    static func defaultVolumeRoot(
        forFileAt url: URL,
        fileStatReader: (URL) throws -> IPSWFileStatFingerprint
    ) -> URL? {
        let file = url.resolvingSymlinksInPath().standardizedFileURL
        guard let fileStat = try? fileStatReader(file) else { return nil }
        var current = file.deletingLastPathComponent()
        var root = current
        while current.path != "/" {
            let parent = current.deletingLastPathComponent()
            guard parent.path != current.path,
                  let parentStat = try? fileStatReader(parent),
                  parentStat.dev == fileStat.dev else {
                break
            }
            current = parent
            root = parent
        }
        return root
    }

    static func relativePath(of file: URL, under root: URL) -> String {
        let rootPath = root.path == "/" ? "/" : root.path + "/"
        if file.path == root.path {
            return file.lastPathComponent
        }
        if file.path.hasPrefix(rootPath) {
            return String(file.path.dropFirst(rootPath.count))
        }
        return file.lastPathComponent
    }

    private static func makeKey(
        stat: IPSWFileStatFingerprint,
        values: FirmwareVolumeResourceValues,
        relativePath: String
    ) -> IPSWIndexCacheKey {
        let uuid = values.volumeUUID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedUUID = (uuid?.isEmpty == false) ? uuid : nil
        let name = values.volumeName?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return IPSWIndexCacheKey(
            volumeUUID: normalizedUUID,
            volumeName: name,
            totalCapacity: values.totalCapacity,
            relativePath: relativePath,
            fileSize: stat.sizeBytes,
            mtimeNs: stat.mtimeNs)
    }
}

/// 持久化的 IPSW 索引缓存条目。只保存 BuildManifest 解析结果，绝不保存文件
/// 内容；命中时无需再调用 `/usr/bin/unzip`。
struct IPSWIndexCacheEntry: Codable, Equatable, Sendable {
    var key: IPSWIndexCacheKey
    var filePath: String
    var productVersion: String?
    var productBuild: String?
    var productTypes: [String]
    var identities: [IPSWBuildIdentity]
    var buildManifestSHA256: String
    var cachedAt: Date

    init(
        key: IPSWIndexCacheKey,
        filePath: String,
        productVersion: String?,
        productBuild: String?,
        productTypes: [String],
        identities: [IPSWBuildIdentity],
        buildManifestSHA256: String,
        cachedAt: Date = Date()
    ) {
        self.key = key
        self.filePath = filePath
        self.productVersion = productVersion
        self.productBuild = productBuild
        self.productTypes = productTypes
        self.identities = identities
        self.buildManifestSHA256 = buildManifestSHA256
        self.cachedAt = cachedAt
    }

    init(
        key: IPSWIndexCacheKey,
        filePath: String,
        metadata: IPSWMetadata,
        buildManifestSHA256: String,
        cachedAt: Date = Date()
    ) {
        self.init(
            key: key,
            filePath: filePath,
            productVersion: metadata.productVersion,
            productBuild: metadata.productBuild,
            productTypes: metadata.productTypes,
            identities: metadata.identities,
            buildManifestSHA256: buildManifestSHA256,
            cachedAt: cachedAt)
    }

    var metadata: IPSWMetadata {
        IPSWMetadata(
            productTypes: productTypes,
            identities: identities,
            productVersion: productVersion,
            productBuild: productBuild)
    }
}

/// JSON 持久化缓存（默认位于 `AppSupportLocations.directory()` 下）。
/// `NSLock` 保护，供固件库同步 metadata loader 与挂载补读服务共享。
///
/// R11.32A4（GPT #5）：内存读与磁盘解码/编码/原子写盘彻底分离。
/// - `entry(for:)` / `snapshot()` / `entryCount` 只在锁内**快速拷贝内存快照**，
///   绝不等待磁盘；
/// - `store` / `removeAll` 在锁内只更新字典并抓一份 COW 快照，释放锁后才在
///   调用线程（生产路径均在后台）编码与原子写盘；
/// - 写盘由独立串行门 + 单调代次保证「最新快照胜出」，读路径不触碰写盘门，
///   因此主线程 `previewItem` 绝不会卡在后台线程的编码/写盘上。
final class IPSWIndexCache: @unchecked Sendable {
    static let defaultFileName = "firmware-ipsw-index-cache.json"

    private let directory: URL
    private let fileURL: URL
    private let fileManager: FileManager
    /// 内存快照锁：只在字典读写与拷贝之间持有，绝不做磁盘 I/O。
    private let lock = NSLock()
    /// 首次磁盘加载门，与 `lock` 分离：加载期间不阻塞其它内存读写。
    private let loadLock = NSLock()
    /// 写盘串行门：保证同一时刻只有一个写盘者；读路径绝不触碰它。
    private let writeLock = NSLock()
    private var entriesByStableKey: [String: IPSWIndexCacheEntry] = [:]
    private var loaded = false
    private var writeGeneration: UInt64 = 0
    private var lastWrittenGeneration: UInt64 = 0

    /// 测试/诊断注入点：在写盘临界区内（内存锁已释放、仍持写盘门）调用。
    /// 生产环境恒为 nil。
    var persistenceBarrier: (() -> Void)?

    init(
        directory: URL,
        fileName: String = IPSWIndexCache.defaultFileName,
        fileManager: FileManager = .default
    ) {
        self.directory = directory
        self.fileURL = directory.appendingPathComponent(
            fileName, isDirectory: false)
        self.fileManager = fileManager
    }

    func entry(for key: IPSWIndexCacheKey) -> IPSWIndexCacheEntry? {
        ensureLoadedFromDiskIfNeeded()
        lock.lock(); defer { lock.unlock() }
        return entriesByStableKey[key.stableString]
    }

    @discardableResult
    func store(_ entry: IPSWIndexCacheEntry) -> Bool {
        ensureLoadedFromDiskIfNeeded()
        lock.lock()
        guard entriesByStableKey[entry.key.stableString] != entry else {
            lock.unlock()
            return false
        }
        entriesByStableKey[entry.key.stableString] = entry
        writeGeneration &+= 1
        let generation = writeGeneration
        let snapshot = entriesByStableKey
        lock.unlock()
        persist(snapshot, generation: generation)
        return true
    }

    func removeAll() {
        ensureLoadedFromDiskIfNeeded()
        lock.lock()
        entriesByStableKey.removeAll()
        writeGeneration &+= 1
        let generation = writeGeneration
        let snapshot = entriesByStableKey
        lock.unlock()
        persist(snapshot, generation: generation)
    }

    func snapshot() -> [IPSWIndexCacheEntry] {
        ensureLoadedFromDiskIfNeeded()
        lock.lock()
        let values = Array(entriesByStableKey.values)
        lock.unlock()
        // 排序在锁外完成，锁内只做 O(n) 内存拷贝。
        return values.sorted {
            $0.key.stableString < $1.key.stableString
        }
    }

    var entryCount: Int {
        ensureLoadedFromDiskIfNeeded()
        lock.lock(); defer { lock.unlock() }
        return entriesByStableKey.count
    }

    // MARK: - 持久化（锁外执行）

    /// 首次访问时从磁盘加载一次；加载期间不持内存锁、不持写盘门，
    /// 因此不会让主线程 `previewItem` 等待别人的编码/写盘。
    private func ensureLoadedFromDiskIfNeeded() {
        lock.lock()
        let alreadyLoaded = loaded
        lock.unlock()
        guard !alreadyLoaded else { return }
        loadLock.lock()
        defer { loadLock.unlock() }
        lock.lock()
        let loadedByPeer = loaded
        lock.unlock()
        guard !loadedByPeer else { return }
        let decoded = readFromDisk()
        lock.lock()
        if !loaded {
            entriesByStableKey = decoded
            loaded = true
        }
        lock.unlock()
    }

    private func readFromDisk() -> [String: IPSWIndexCacheEntry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? decoder.decode(
                [String: IPSWIndexCacheEntry].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func persist(
        _ snapshot: [String: IPSWIndexCacheEntry],
        generation: UInt64
    ) {
        writeLock.lock(); defer { writeLock.unlock() }
        // 单调代次：调度顺序颠倒时，旧快照绝不覆盖新快照。
        guard generation > lastWrittenGeneration else { return }
        persistenceBarrier?()
        do {
            try fileManager.createDirectory(
                at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            try data.write(to: fileURL, options: [.atomic])
            lastWrittenGeneration = generation
        } catch {
            // 缓存写入失败必须完全无副作用：下次扫描会重新读取 metadata。
        }
    }
}

/// 固件库同步 metadata loader 的缓存包装：
/// 指纹命中 → 直接用缓存元数据构造 `IPSWMetadataReadResult`，零 unzip；
/// 未命中 → 走原 reader，并把结果写入缓存供重插后复用。
final class IPSWIndexCacheMetadataLoader: @unchecked Sendable {
    private let cache: IPSWIndexCache
    private let fallback: (URL) throws -> IPSWMetadataReadResult
    private let keyBuilder: IPSWIndexCacheKeyBuilder

    init(
        cache: IPSWIndexCache,
        keyBuilder: IPSWIndexCacheKeyBuilder = IPSWIndexCacheKeyBuilder(),
        fallback: @escaping (URL) throws -> IPSWMetadataReadResult
    ) {
        self.cache = cache
        self.keyBuilder = keyBuilder
        self.fallback = fallback
    }

    func load(url: URL) throws -> IPSWMetadataReadResult {
        if let key = keyBuilder.key(forFileAt: url),
           let entry = cache.entry(for: key),
           let identity = try? IPSWMetadataReader.fileIdentity(
            url: url,
            buildManifestSHA256: entry.buildManifestSHA256) {
            return IPSWMetadataReadResult(
                validity: .valid,
                metadata: entry.metadata,
                error: nil,
                fileIdentity: identity,
                buildManifestSHA256: entry.buildManifestSHA256,
                wholeFileSHA256: nil)
        }
        let result = try fallback(url)
        if result.validity == .valid,
           let metadata = result.metadata,
           let key = keyBuilder.key(forFileAt: url) {
            cache.store(IPSWIndexCacheEntry(
                key: key,
                filePath: url.standardizedFileURL.path,
                metadata: metadata,
                buildManifestSHA256: result.buildManifestSHA256))
        }
        return result
    }
}

// MARK: - R11.31B 渐进秒显 + 串行合并补读队列

struct FirmwareScanPreviewItem: Equatable, Sendable {
    let url: URL
    let volumeRoot: URL
    let metadata: IPSWMetadata?
    let isPreview: Bool
    let cacheHit: Bool
    let stableKey: String?
}

/// 外置卷渐进显示与元数据补读：
/// 1. 同步返回预览条目（缓存命中则直接带 metadata；未命中则 `isPreview == true`）；
/// 2. 未命中项进入**串行合并队列**：同一路径只解压一次，最多 2 路并发，
///    `.utility` 低优先级；
/// 3. Restore / 深度诊断进行中（`isRestoreBusyProvider == true`）时暂停启动
///    新的解压任务，绝不与刷机争抢 USB / 雷雳带宽；
/// 4. 每写完一条缓存通知一次，由调用方合并刷新。
@MainActor
final class FirmwareIndexMetadataService {
    static let maximumConcurrentMetadataReads = 2

    let cache: IPSWIndexCache
    var isRestoreBusyProvider: () -> Bool
    var onMetadataHydrated: ((IPSWIndexCacheEntry) -> Void)?
    var onHydrationDeferred: (() -> Void)?

    private struct PendingHydration {
        let url: URL
        let volumeRoot: URL
    }

    private let metadataReader: (URL) throws -> IPSWMetadataReadResult
    private let keyBuilder: IPSWIndexCacheKeyBuilder
    private var pendingByPath: [String: PendingHydration] = [:]
    private var activePaths: Set<String> = []
    private var completedHydrationCount = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var pumpTask: Task<Void, Never>?
    private var deferralSignalled = false

    init(
        cache: IPSWIndexCache,
        metadataReader: @escaping (URL) throws -> IPSWMetadataReadResult,
        keyBuilder: IPSWIndexCacheKeyBuilder = IPSWIndexCacheKeyBuilder(),
        isRestoreBusyProvider: @escaping () -> Bool = { false }
    ) {
        self.cache = cache
        self.metadataReader = metadataReader
        self.keyBuilder = keyBuilder
        self.isRestoreBusyProvider = isRestoreBusyProvider
    }

    // MARK: 诊断 / 测试只读状态

    var pendingPathCount: Int { pendingByPath.count }
    var activeMetadataReadCount: Int { activePaths.count }
    var hydratedCount: Int { completedHydrationCount }
    var isIdle: Bool { pendingByPath.isEmpty && activePaths.isEmpty }

    // MARK: 同步预览

    /// 同步返回一个预览条目（绝不阻塞、绝不在此调用 unzip）。
    func previewItem(
        for url: URL,
        volumeRoot: URL? = nil
    ) -> FirmwareScanPreviewItem {
        let standardized = url.standardizedFileURL
        let root = (volumeRoot ?? keyBuilder.volumeRoot(forFileAt: standardized))
            .resolvingSymlinksInPath().standardizedFileURL
        let key = volumeRoot.map {
            keyBuilder.key(for: standardized, volumeRoot: $0)
        } ?? keyBuilder.key(forFileAt: standardized)

        if let key, let entry = cache.entry(for: key) {
            return FirmwareScanPreviewItem(
                url: standardized,
                volumeRoot: root,
                metadata: entry.metadata,
                isPreview: false,
                cacheHit: true,
                stableKey: key.stableString)
        }
        if let key {
            enqueueHydration(
                url: standardized,
                volumeRoot: root,
                cacheKey: key)
        }
        return FirmwareScanPreviewItem(
            url: standardized,
            volumeRoot: root,
            metadata: nil,
            isPreview: true,
            cacheHit: false,
            stableKey: key?.stableString)
    }

    /// 只查询缓存，绝不入队（用于判断某路径是否已可交给固件库）。
    func cachedItem(
        for url: URL,
        volumeRoot: URL? = nil
    ) -> FirmwareScanPreviewItem? {
        let standardized = url.standardizedFileURL
        let root = (volumeRoot ?? keyBuilder.volumeRoot(forFileAt: standardized))
            .resolvingSymlinksInPath().standardizedFileURL
        let key = volumeRoot.map {
            keyBuilder.key(for: standardized, volumeRoot: $0)
        } ?? keyBuilder.key(forFileAt: standardized)
        guard let key, let entry = cache.entry(for: key) else { return nil }
        return FirmwareScanPreviewItem(
            url: standardized,
            volumeRoot: root,
            metadata: entry.metadata,
            isPreview: false,
            cacheHit: true,
            stableKey: key.stableString)
    }

    // MARK: 串行合并队列

    func enqueueHydration(
        url: URL,
        volumeRoot: URL? = nil,
        cacheKey: IPSWIndexCacheKey? = nil
    ) {
        let standardized = url.standardizedFileURL
        let path = standardized.path
        guard pendingByPath[path] == nil,
              !activePaths.contains(path) else { return }
        let root = (volumeRoot ?? keyBuilder.volumeRoot(forFileAt: standardized))
            .resolvingSymlinksInPath().standardizedFileURL
        let key = cacheKey ?? keyBuilder.key(
            for: standardized, volumeRoot: root)
        guard let key, cache.entry(for: key) == nil else { return }
        pendingByPath[path] = PendingHydration(
            url: standardized, volumeRoot: root)
        schedulePump()
    }

    /// Restore 结束 / 应用回到前台后允许继续补读（由调用方在状态变化时触发）。
    func pumpIfAllowed() {
        deferralSignalled = false
        schedulePump()
    }

    func waitForIdle() async {
        if isIdle { return }
        await withCheckedContinuation { continuation in
            idleWaiters.append(continuation)
        }
    }

    private func schedulePump() {
        guard pumpTask == nil else { return }
        pumpTask = Task { @MainActor [weak self] in
            self?.pumpTask = nil
            self?.drain()
        }
    }

    private func drain() {
        while activePaths.count < Self.maximumConcurrentMetadataReads,
              !pendingByPath.isEmpty {
            if isRestoreBusyProvider() {
                if !deferralSignalled {
                    deferralSignalled = true
                    onHydrationDeferred?()
                }
                break
            }
            deferralSignalled = false
            let path = pendingByPath.keys.sorted().first ?? ""
            guard let job = pendingByPath.removeValue(forKey: path) else {
                break
            }
            activePaths.insert(path)
            startHydration(job, path: path)
        }
        notifyIdleIfNeeded()
    }

    private func startHydration(
        _ job: PendingHydration,
        path: String
    ) {
        let reader = metadataReader
        let keyBuilder = keyBuilder
        let cache = cache
        Task.detached(priority: .utility) {
            let entry = Self.hydrate(
                job: job,
                reader: reader,
                keyBuilder: keyBuilder,
                cache: cache)
            await MainActor.run { [weak self] in
                self?.finishHydration(path: path, entry: entry)
            }
        }
    }

    private nonisolated static func hydrate(
        job: PendingHydration,
        reader: (URL) throws -> IPSWMetadataReadResult,
        keyBuilder: IPSWIndexCacheKeyBuilder,
        cache: IPSWIndexCache
    ) -> IPSWIndexCacheEntry? {
        guard let result = try? reader(job.url),
              result.validity == .valid,
              let metadata = result.metadata,
              let key = keyBuilder.key(
                for: job.url, volumeRoot: job.volumeRoot) else {
            return nil
        }
        let entry = IPSWIndexCacheEntry(
            key: key,
            filePath: job.url.standardizedFileURL.path,
            metadata: metadata,
            buildManifestSHA256: result.buildManifestSHA256)
        cache.store(entry)
        return entry
    }

    private func finishHydration(
        path: String,
        entry: IPSWIndexCacheEntry?
    ) {
        activePaths.remove(path)
        if let entry {
            completedHydrationCount += 1
            onMetadataHydrated?(entry)
        }
        drain()
    }

    private func notifyIdleIfNeeded() {
        guard isIdle, !idleWaiters.isEmpty else { return }
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}
