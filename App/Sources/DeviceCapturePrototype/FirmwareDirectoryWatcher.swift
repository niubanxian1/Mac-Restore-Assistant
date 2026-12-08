import Foundation

// MARK: - R11.31.3B（P1-1）目录监听卷身份判定

/// 目录所在**真实卷**的身份快照。
///
/// 生产实现读取 `URLResourceValues`；单元测试可注入伪造身份，从而用真实临时
/// 目录模拟外置盘覆盖各分支，不需要真的挂载磁盘。
struct FirmwareWatchVolumeIdentity: Equatable, Sendable {
    /// `nil` = 无法读取卷属性。
    var isRootFileSystem: Bool?
    var isRemovable: Bool?
    var isInternal: Bool?
    var isEjectable: Bool?
    /// 测试注入用挂载点；生产不依赖它。
    var mountPoint: URL?

    init(
        isRootFileSystem: Bool? = nil,
        isRemovable: Bool? = nil,
        isInternal: Bool? = nil,
        isEjectable: Bool? = nil,
        mountPoint: URL? = nil
    ) {
        self.isRootFileSystem = isRootFileSystem
        self.isRemovable = isRemovable
        self.isInternal = isInternal
        self.isEjectable = isEjectable
        self.mountPoint = mountPoint
    }

    /// 生产读取：文件路径所在卷的真实资源属性（不打开任何 fd）。
    static func read(from url: URL) -> FirmwareWatchVolumeIdentity {
        let keys: Set<URLResourceKey> = [
            .volumeIsRootFileSystemKey,
            .volumeIsRemovableKey,
            .volumeIsInternalKey,
            .volumeIsEjectableKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys) else {
            return FirmwareWatchVolumeIdentity()
        }
        return FirmwareWatchVolumeIdentity(
            isRootFileSystem: values.volumeIsRootFileSystem,
            isRemovable: values.volumeIsRemovable,
            isInternal: values.volumeIsInternal,
            isEjectable: values.volumeIsEjectable)
    }

    /// 非根卷 / 外置 / 可移除 / 可推出卷均视为「外置」：绝不持有 O_EVTONLY。
    var isExternalVolume: Bool {
        if isRootFileSystem == true { return false }
        if isRemovable == true || isEjectable == true { return true }
        if isInternal == false { return true }
        // 非根卷（DMG、辅助卷、Recovery 等）同样不能长持句柄。
        return isRootFileSystem == false
    }
}

/// 目录监听卷策略（纯函数 + 可注入身份判定）。
enum FirmwareWatchVolumePolicy {
    typealias IdentityProvider = (URL) -> FirmwareWatchVolumeIdentity

    static let productionIdentityProvider: IdentityProvider = { url in
        FirmwareWatchVolumeIdentity.read(from: url)
    }

    /// 根卷上的 `/Volumes` 目录本身也不可作为监听根（会遍历所有挂载卷）。
    static func isVolumesMountContainer(_ path: String) -> Bool {
        path == "/Volumes" || path.hasPrefix("/Volumes/")
    }

    /// true = 该路径位于外置 / 非根卷（含 `/Volumes` 下的全部子孙），禁止监听。
    ///
    /// 判定顺序：规范化真实路径 → `/Volumes` 挂载点前缀（即使卷属性读取失败也
    /// 保守拒绝）→ 注入/真实卷资源属性。根卷上的普通目录（如 `/Users/Shared`）
    /// 不受影响。
    static func isExternalVolumePath(
        _ url: URL,
        identityProvider: IdentityProvider
    ) -> Bool {
        let standardized = url.resolvingSymlinksInPath().standardizedFileURL
        let path = standardized.path
        guard !path.isEmpty else { return false }
        if isVolumesMountContainer(path) { return true }
        let identity = identityProvider(standardized)
        if let mount = identity.mountPoint?
            .resolvingSymlinksInPath().standardizedFileURL,
           mount.path != "/",
           isVolumesMountContainer(mount.path) {
            return true
        }
        return identity.isExternalVolume
    }
}

/// Event-driven, debounced watcher for user-added firmware folders. It uses
/// DispatchSource only (no polling) and never reads IPSW contents.
///
/// R11.25: 防抖间隔、递归深度与监听目录上限可配置，供
/// `FirmwareRealtimeMonitor` 作为 Spotlight 之外的事件兜底；默认值保持
/// 既有调用方（`RestoreWorkspaceModel`）的 1.5s 防抖语义不变。
///
/// R11.31.3B（P1-1）：公共入口 `update(roots:)` 统一按**解析后的真实卷身份**
/// 排除外置 / 可移除 / 非根卷及其全部子目录，手动添加的外置目录与重启恢复的
/// 已有外置索引都不会注册任何 `O_EVTONLY`。
@MainActor
final class FirmwareDirectoryWatcher {
    private let debounceInterval: TimeInterval
    private let recursesSubdirectories: Bool
    private let maximumWatchedDirectories: Int
    private let volumeIdentityProvider: FirmwareWatchVolumePolicy.IdentityProvider
    private var sources: [DispatchSourceFileSystemObject] = []
    private var descriptors: [Int32] = []
    private var debounceWork: DispatchWorkItem?
    private(set) var watchedDirectories: [URL] = []
    var onChange: (() -> Void)?
    /// 后台监听重建真正落盘（主线程发布的目录快照）后的回调，
    /// 供 `FirmwareRealtimeMonitor` 回填「实际监听目录数量」。
    var onDirectorySetApplied: (([URL]) -> Void)?

    /// R11.32A4：监听重建使用**串行后台队列**（卷属性读取 / 子目录枚举 /
    /// `open(O_EVTONLY)` 全部离开主线程）。
    private let scanQueue = DispatchQueue(
        label: "com.mra.firmware.directory-watcher.scan",
        qos: .utility)
    /// 挂载代次与句柄计数的跨线程状态。
    /// 必须放在 `@unchecked Sendable` 的锁盒里而非 MainActor 存储上，
    /// 后台串行队列才能读取/递增而不违反主 actor 隔离。
    private let backgroundState = FirmwareWatcherBackgroundState()
    /// 是否有后台监听重建在飞（诊断/测试）。
    private(set) var isRefreshingInBackground = false

    init(
        debounceInterval: TimeInterval = 1.5,
        recursesSubdirectories: Bool = true,
        maximumWatchedDirectories: Int = 256,
        volumeIdentityProvider: @escaping FirmwareWatchVolumePolicy.IdentityProvider = {
            FirmwareWatchVolumeIdentity.read(from: $0)
        }
    ) {
        self.debounceInterval = max(0, debounceInterval)
        self.recursesSubdirectories = recursesSubdirectories
        self.maximumWatchedDirectories = max(1, maximumWatchedDirectories)
        self.volumeIdentityProvider = volumeIdentityProvider
    }

    /// 当前仍打开的 `O_EVTONLY` 描述符数量（诊断 / 测试）。
    /// 外置卷路径必须恒为 0。
    var liveDescriptorCount: Int { descriptors.count }

    /// 累计打开过的 `O_EVTONLY` 描述符数量（诊断 / 测试）。
    var openedDescriptorCount: Int {
        backgroundState.lock.lock()
        defer { backgroundState.lock.unlock() }
        return backgroundState.openedDescriptors
    }

    /// 累计关闭的 `O_EVTONLY` 描述符数量（诊断 / 测试）。
    var closedDescriptorCount: Int {
        backgroundState.lock.lock()
        defer { backgroundState.lock.unlock() }
        return backgroundState.closedDescriptors
    }

    /// 后台重建是否已全部落地（诊断 / 测试）。
    var isSettled: Bool { !isRefreshingInBackground }

    /// 兼容入口：**同步**重建监听（仅限启动/显式根变更等非通知路径与冻结单测）。
    /// 挂盘/卸盘/返前台通知路径必须改用 `updateInBackground(roots:)`，
    /// 绝不在主线程枚举 `/Volumes`、读子目录属性或 `open(O_EVTONLY)`。
    func update(roots: [URL]) {
        stop()
        let generation = bumpGeneration()
        let directories = directorySet(roots: roots)
        watchedDirectories = directories
        for directory in directories {
            let fd = open(directory.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            noteOpenedDescriptor()
            let source = makeSource(descriptor: fd)
            source.resume()
            sources.append(source)
            descriptors.append(fd)
        }
        _ = generation
    }

    /// R11.32A4：**后台**重建监听（挂盘/卸盘/返前台通知路径唯一入口）。
    /// 立即返回，主线程不再做任何磁盘枚举/属性读取/`open`；后台串行队列完成
    /// 目录枚举与句柄打开后，带挂载代次校验回主线程发布快照。旧代次结果与
    /// 已打开句柄全部丢弃（句柄经 `cancel` 关闭，无遗留 FD）。
    func updateInBackground(roots: [URL]) {
        stop()
        isRefreshingInBackground = true
        let generation = bumpGeneration()
        let rootsSnapshot = roots
        let recurses = recursesSubdirectories
        let maximum = maximumWatchedDirectories
        let identityProvider = volumeIdentityProvider
        notePendingGeneration(generation)
        scanQueue.async { [weak self] in
            let directories = Self.directorySet(
                roots: rootsSnapshot,
                recursesSubdirectories: recurses,
                maximumWatchedDirectories: maximum,
                identityProvider: identityProvider)
            guard let self else { return }
            guard self.currentGeneration() == generation else { return }
            var opened: [(source: DispatchSourceFileSystemObject, descriptor: Int32)] = []
            var stale = false
            for directory in directories {
                if self.currentGeneration() != generation {
                    stale = true
                    break
                }
                let fd = open(directory.path, O_EVTONLY)
                guard fd >= 0 else { continue }
                self.noteOpenedDescriptor()
                let source = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: fd,
                    eventMask: [.write, .delete, .rename, .attrib],
                    queue: DispatchQueue.global(qos: .utility))
                source.setEventHandler { [weak self] in
                    Task { @MainActor in self?.schedule() }
                }
                source.setCancelHandler { [weak self] in
                    close(fd)
                    self?.noteClosedDescriptor()
                }
                source.resume()
                opened.append((source, fd))
            }
            let appliedDirectories = stale ? [] : directories
            Task { @MainActor [weak self] in
                self?.applyBackgroundUpdate(
                    directories: appliedDirectories,
                    opened: opened,
                    generation: generation,
                    stale: stale)
            }
        }
    }

    func stop() {
        debounceWork?.cancel()
        debounceWork = nil
        sources.forEach { $0.cancel() }
        sources.removeAll()
        descriptors.removeAll()
        watchedDirectories.removeAll()
        // 使全部在飞后台重建失效；后续 apply 只会取消句柄，不再发布快照。
        bumpGeneration()
        notePendingGeneration(0)
        isRefreshingInBackground = false
    }

    // MARK: - 私有

    private func applyBackgroundUpdate(
        directories: [URL],
        opened: [(source: DispatchSourceFileSystemObject, descriptor: Int32)],
        generation: UInt64,
        stale: Bool
    ) {
        // 只有「最新一代」重建完成才可以清除在飞标记；旧代次落地时
        // 仍有更新的一代在后台排队，绝不能提前发布 isSettled。
        if isLatestGeneration(generation) {
            isRefreshingInBackground = false
        }
        guard !stale, currentGeneration() == generation else {
            // 旧代次结果：绝不复用已打开句柄，立即取消（cancel handler 负责 close）。
            opened.forEach { $0.source.cancel() }
            return
        }
        for item in opened {
            sources.append(item.source)
            descriptors.append(item.descriptor)
        }
        watchedDirectories = directories
        onDirectorySetApplied?(directories)
    }

    private func makeSource(
        descriptor fd: Int32
    ) -> DispatchSourceFileSystemObject {
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .attrib],
            queue: DispatchQueue.global(qos: .utility))
        source.setEventHandler { [weak self] in
            Task { @MainActor in self?.schedule() }
        }
        source.setCancelHandler { [weak self] in
            close(fd)
            self?.noteClosedDescriptor()
        }
        return source
    }

    private nonisolated func bumpGeneration() -> UInt64 {
        backgroundState.lock.lock()
        defer { backgroundState.lock.unlock() }
        backgroundState.generation &+= 1
        return backgroundState.generation
    }

    private nonisolated func currentGeneration() -> UInt64 {
        backgroundState.lock.lock()
        defer { backgroundState.lock.unlock() }
        return backgroundState.generation
    }

    private nonisolated func noteOpenedDescriptor() {
        backgroundState.lock.lock()
        backgroundState.openedDescriptors += 1
        backgroundState.lock.unlock()
    }

    private nonisolated func noteClosedDescriptor() {
        backgroundState.lock.lock()
        backgroundState.closedDescriptors += 1
        backgroundState.lock.unlock()
    }

    private nonisolated func notePendingGeneration(_ generation: UInt64) {
        backgroundState.lock.lock()
        backgroundState.pendingGeneration = generation
        backgroundState.lock.unlock()
    }

    private nonisolated func isLatestGeneration(_ generation: UInt64) -> Bool {
        backgroundState.lock.lock()
        defer { backgroundState.lock.unlock() }
        return backgroundState.pendingGeneration == generation
            && generation != 0
    }

    private func schedule() {
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.onChange?() }
        }
        debounceWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + debounceInterval,
            execute: work)
    }

    /// R11.31.3B（P1-1）：公共监听入口的统一排除规则——系统禁扫目录 +
    /// 外置 / 可移除 / 非根卷及其全部子孙。任何调用方（手动添加、重启恢复、
    /// 实时监控兜底）都无法绕过，外置路径永远不会注册 `O_EVTONLY`。
    private func isWatchForbidden(_ url: URL) -> Bool {
        Self.isWatchForbidden(url, identityProvider: volumeIdentityProvider)
    }

    private nonisolated static func isWatchForbidden(
        _ url: URL,
        identityProvider: FirmwareWatchVolumePolicy.IdentityProvider
    ) -> Bool {
        if isForbiddenFirmwareDiscoveryRoot(url) { return true }
        return FirmwareWatchVolumePolicy.isExternalVolumePath(
            url, identityProvider: identityProvider)
    }

    private func directorySet(roots: [URL]) -> [URL] {
        Self.directorySet(
            roots: roots,
            recursesSubdirectories: recursesSubdirectories,
            maximumWatchedDirectories: maximumWatchedDirectories,
            identityProvider: volumeIdentityProvider)
    }

    /// 纯计算（可离开主线程）：广度优先纳入根目录并逐层扩展，外置卷/禁扫
    /// 目录在**枚举子目录前**就被排除。
    private nonisolated static func directorySet(
        roots: [URL],
        recursesSubdirectories: Bool,
        maximumWatchedDirectories: Int,
        identityProvider: FirmwareWatchVolumePolicy.IdentityProvider
    ) -> [URL] {
        if !recursesSubdirectories {
            return shallowDirectorySet(
                roots: roots,
                maximumWatchedDirectories: maximumWatchedDirectories,
                identityProvider: identityProvider)
        }
        var result: [URL] = []
        var seen = Set<String>()
        var pending = roots.filter {
            !isWatchForbidden($0, identityProvider: identityProvider)
        }
        var pendingIndex = 0
        // 广度优先：先把调用方明确给出的根目录全部纳入监听，再按层扩展，
        // 避免大目录（如 /Users/Shared）的子树在限额内挤掉用户根目录。
        while pendingIndex < pending.count,
              result.count < maximumWatchedDirectories {
            let directory = pending[pendingIndex]
            pendingIndex += 1
            let standardized = directory.resolvingSymlinksInPath().standardizedFileURL
            guard !isWatchForbidden(
                standardized, identityProvider: identityProvider),
                seen.insert(standardized.path).inserted else { continue }
            result.append(standardized)
            guard let children = try? FileManager.default.contentsOfDirectory(
                at: standardized,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]) else { continue }
            for child in children {
                guard let values = try? child.resourceValues(forKeys: [.isDirectoryKey]),
                      values.isDirectory == true else { continue }
                pending.append(child)
            }
        }
        return result
    }

    private nonisolated static func shallowDirectorySet(
        roots: [URL],
        maximumWatchedDirectories: Int,
        identityProvider: FirmwareWatchVolumePolicy.IdentityProvider
    ) -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()
        for root in roots {
            let standardized = root.resolvingSymlinksInPath().standardizedFileURL
            guard !isWatchForbidden(
                standardized, identityProvider: identityProvider),
                (try? standardized.resourceValues(
                    forKeys: [.isDirectoryKey]))?.isDirectory == true,
                seen.insert(standardized.path).inserted else { continue }
            result.append(standardized)
            if result.count >= maximumWatchedDirectories { break }
        }
        return result
    }
}

/// R11.32A4：目录监听后台重建的跨线程状态（代次 + FD 计数）。
/// 不放在 `FirmwareDirectoryWatcher` 的 MainActor 存储上，后台串行队列才能
/// 无锁竞争地读写；所有访问都在 `lock` 内完成。
private final class FirmwareWatcherBackgroundState: @unchecked Sendable {
    let lock = NSLock()
    var generation: UInt64 = 0
    var pendingGeneration: UInt64 = 0
    var openedDescriptors = 0
    var closedDescriptors = 0
}
