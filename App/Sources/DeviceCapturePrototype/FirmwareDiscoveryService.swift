import AppKit
import Combine
import Darwin
import Foundation

/// Lightweight discovery policy shared by the model and tests. The actual
/// scan is serialized by `FirmwareDiscoveryService`; this only decides whether
/// a request may start, must be coalesced, or must be deferred during restore.
enum FirmwareDiscoveryAction: Equatable {
    case start
    case coalesce
    case deferForRestore
}

enum FirmwareDiscoveryPolicy {
    static func action(
        isRestoreActive: Bool,
        isScanning: Bool
    ) -> FirmwareDiscoveryAction {
        if isRestoreActive { return .deferForRestore }
        if isScanning { return .coalesce }
        return .start
    }
}

/// Read-only Spotlight discovery. It never traverses `/`: each query is scoped
/// with `mdfind -onlyin <allowed root>`, and roots are capped.
struct FirmwareLocalScanResult: Sendable, Equatable {
    let urls: [URL]
    let permissionDeniedRoots: [String]
}

actor FirmwareDiscoveryService {
    static let maximumRoots = 16
    static let localFallbackMaximumDepth = 4
    static let maximumLocalFallbackRoots = 8

    /// R11.31.4 热修：直接文件系统兜底/权限提示的最近一次结果，供模型层拼接
    /// 到 `firmwareDiscoveryMessage`。nil 表示无需额外提示。
    private(set) var lastScanNotice: String?

    /// 测试注入：覆盖 Spotlight 结果；nil 使用真实 `/usr/bin/mdfind`。
    private var spotlightResultsProvider: ((URL) async -> [URL])?
    /// 测试注入：覆盖直接扫描；nil 使用真实 FileManager 只读递归扫描。
    private var localScanProvider: (([URL], UInt64) -> FirmwareLocalScanResult)?

    func installDiscoveryTestProviders(
        spotlight: ((URL) async -> [URL])? = nil,
        localScan: (([URL], UInt64) -> FirmwareLocalScanResult)? = nil
    ) {
        spotlightResultsProvider = spotlight
        localScanProvider = localScan
    }

    /// R11.31B：周期 Spotlight / `mdfind` 发现的作用域**不再包含外置卷**。
    /// 外置卷只由 `NSWorkspace.didMountNotification` 触发一次性浅扫，避免
    /// 周期扫描反复访问正在被用户推出的磁盘。`mountedVolumes` 参数保留仅为
    /// 兼容既有调用方与测试签名，语义上被忽略。
    nonisolated static func expandedRoots(
        _ roots: [URL],
        home: URL,
        mountedVolumes: [URL]
    ) -> [URL] {
        // R11.31B：一次性 `mdfind -onlyin` 不持有任何长期 fd，因此外置卷仍可
        // 作为**本次**发现范围（Spotlight 作用域语义保持不变，既有单测兼容）；
        // 真正禁止的是把它们交给 DispatchSource 递归监听（见 fallbackWatcherRoots）。
        var result: [URL] = []
        var seen = Set<String>()
        let candidates = [home] + roots
            + [URL(fileURLWithPath: "/Users/Shared", isDirectory: true)]
            + mountedVolumes
        for candidate in candidates {
            let url = candidate.resolvingSymlinksInPath().standardizedFileURL
            guard !isForbiddenFirmwareDiscoveryRoot(url),
                  seen.insert(url.path).inserted,
                  result.count < maximumRoots else { continue }
            result.append(url)
        }
        return result
    }

    /// R11.31B：`/Volumes` 枚举只返回**可安全浅扫的数据卷**。
    ///
    /// 过滤规则：本地卷（跳过网络卷）、非只读卷（跳过 DMG）、非 Time Machine
    /// 备份卷、非隐藏 / 系统目录。生产读取真实 `URLResourceValues`，测试可注入
    /// `valuesReader` / `rootContains` 伪造各类卷，无需真实挂载。
    nonisolated static func mountedVolumeRoots(
        fileManager: FileManager = .default,
        volumesDirectory: URL = URL(
            fileURLWithPath: "/Volumes", isDirectory: true),
        valuesReader: @escaping (URL) throws -> FirmwareVolumeResourceValues = {
            try FirmwareVolumeResourceValues.read(from: $0)
        },
        rootContains: @escaping (URL, String) -> Bool = { url, name in
            FileManager.default.fileExists(
                atPath: url.appendingPathComponent(name).path)
        }
    ) -> [URL] {
        guard let children = try? fileManager.contentsOfDirectory(
            at: volumesDirectory,
            includingPropertiesForKeys: [.volumeIsBrowsableKey],
            options: [.skipsHiddenFiles]) else { return [] }
        return eligibleMountedVolumeRoots(
            candidates: children,
            valuesReader: valuesReader,
            rootContains: rootContains)
    }

    /// 纯函数版本的挂载卷过滤，便于在不触碰真实 `/Volumes` 的测试中复现
    /// 网络卷 / 只读卷 / Time Machine 卷 / 隐藏目录等场景。
    nonisolated static func eligibleMountedVolumeRoots(
        candidates: [URL],
        valuesReader: @escaping (URL) throws -> FirmwareVolumeResourceValues = {
            try FirmwareVolumeResourceValues.read(from: $0)
        },
        rootContains: @escaping (URL, String) -> Bool = { url, name in
            FileManager.default.fileExists(
                atPath: url.appendingPathComponent(name).path)
        }
    ) -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()
        for candidate in candidates {
            let url = candidate.resolvingSymlinksInPath()
                .standardizedFileURL
            guard !url.path.isEmpty,
                  url.path != "/",
                  seen.insert(url.path).inserted,
                  !isForbiddenFirmwareDiscoveryRoot(url),
                  let values = try? valuesReader(url),
                  ExternalVolumeScanPolicy.isEligibleVolume(
                    url,
                    values: values,
                    rootContains: rootContains) else {
                continue
            }
            result.append(url)
        }
        return result.sorted {
            $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
    }
    static let maximumResults = 1_024

    private var activeProcess: Process?
    private var cancelled = false

    /// Cancels the current mdfind process; safe to call from the main actor.
    func cancel() {
        cancelled = true
        activeProcess?.terminate()
        activeProcess = nil
    }

    func discoverIPSWURLs(
        roots: [URL],
        home: URL,
        minimumByteSize: UInt64 = 0
    ) async -> [URL] {
        let allowed = Self.expandedRoots(
            roots, home: home, mountedVolumes: [])
        cancelled = false
        lastScanNotice = nil
        var result: [URL] = []
        var seen = Set<String>()

        func append(_ urls: [URL]) {
            for url in urls {
                if Task.isCancelled || cancelled { return }
                let standardized = url.standardizedFileURL
                guard !isForbiddenFirmwareDiscoveryPath(standardized),
                      isIPSWCandidateName(standardized.lastPathComponent),
                      !isICloudPlaceholderName(standardized.lastPathComponent),
                      FirmwareIPSWSizeGate.shouldInclude(
                          sizeBytes: minimumByteSize > 0
                              ? FirmwareIPSWSizeGate.fileSize(of: standardized)
                              : nil,
                          minimumByteSize: minimumByteSize),
                      seen.insert(standardized.path).inserted else { continue }
                result.append(standardized)
                if result.count >= Self.maximumResults { return }
            }
        }

        for root in allowed {
            if Task.isCancelled || cancelled { break }
            if let provider = spotlightResultsProvider {
                append(await provider(root))
            } else {
                append(await mdfind(root: root))
            }
            if result.count >= Self.maximumResults { break }
        }

        // R11.31.4 热修：摆脱纯 Spotlight 依赖——额外对「桌面/下载/文稿 +
        // 用户已添加的本地目录」做只读递归兜底（深度 ≤4、跳过隐藏目录/包/
        // .Trash/所有外置卷，统一过生产 10 MiB 门禁），按路径去重合并。
        if !cancelled, result.count < Self.maximumResults {
            // R11.31.5 P1-1：传入用户显式添加的 roots，绝不把包含整个
            // home 的 `allowed` 作为兜底根，避免递归扫描 ~/ 与 ~/Library。
            let localRoots = Self.localFallbackRoots(
                home: home, userRoots: roots)
            let local: FirmwareLocalScanResult
            if let provider = localScanProvider {
                local = provider(localRoots, minimumByteSize)
            } else {
                local = Self.scanLocalRootsDirectly(
                    roots: localRoots, minimumByteSize: minimumByteSize)
            }
            append(local.urls)
            if !local.permissionDeniedRoots.isEmpty {
                let names = local.permissionDeniedRoots
                    .joined(separator: "、")
                lastScanNotice =
                    "部分目录因系统权限无法读取（\(names)）。请在「系统设置 → 隐私与安全性 → 文件与文件夹」中允许授权后重试，或手动把固件所在文件夹加入固件库。"
            }
        }
        return result
    }

    /// R11.31.4：本地兜底根目录——桌面/下载/文稿 + 用户添加的本地目录。
    /// 外置卷（含其子目录）一律排除，绝不注册监听或持有句柄。
    nonisolated static func localFallbackRoots(
        home: URL, userRoots: [URL]
    ) -> [URL] {
        let homeRoot = home.resolvingSymlinksInPath().standardizedFileURL
        let candidates = [
            homeRoot.appendingPathComponent("Desktop", isDirectory: true),
            homeRoot.appendingPathComponent("Downloads", isDirectory: true),
            homeRoot.appendingPathComponent("Documents", isDirectory: true),
        ] + userRoots
        var seen = Set<String>()
        var result: [URL] = []
        for candidate in candidates {
            let url = candidate.resolvingSymlinksInPath().standardizedFileURL
            let path = url.path
            guard !path.isEmpty,
                  !path.hasPrefix("/Volumes/"),
                  path != "/Volumes",
                  !isForbiddenFirmwareDiscoveryPath(url),
                  seen.insert(path).inserted,
                  result.count < maximumLocalFallbackRoots else { continue }
            result.append(url)
        }
        return result
    }

    /// R11.31.4：直接文件系统只读递归扫描（最大深度 4），用于 Spotlight
    /// 未索引的桌面二级/三级文件夹。跳过隐藏目录、`.app` 等包、`.Trash`。
    nonisolated static func scanLocalRootsDirectly(
        roots: [URL],
        minimumByteSize: UInt64,
        maximumEntries: Int = 20_000,
        fileManager: FileManager = .default
    ) -> FirmwareLocalScanResult {
        var found: [URL] = []
        var denied: [String] = []
        var seen = Set<String>()
        var seenDirectories = Set<String>()
        var visitedEntries = 0
        let entryCap = max(1, maximumEntries)
        // 高噪音/系统目录：即使位于 Desktop/Documents 内也不递归。
        let skipNames: Set<String> = [
            ".Trash", ".Trashes", ".Spotlight-V100",
            "Library", "node_modules", ".git", "DerivedData",
        ]

        func noteDenied(_ directory: URL) {
            let name = directory.lastPathComponent.isEmpty
                ? directory.path : directory.lastPathComponent
            if !denied.contains(name) { denied.append(name) }
        }

        func walk(_ directory: URL, depth: Int) {
            if Task.isCancelled || found.count >= Self.maximumResults
                || visitedEntries >= entryCap { return }
            let resolved = directory.resolvingSymlinksInPath()
                .standardizedFileURL
            guard seenDirectories.insert(resolved.path).inserted,
                  depth <= localFallbackMaximumDepth else { return }
            let contents: [URL]
            do {
                contents = try fileManager.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: [
                        .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey,
                    ],
                    options: [])
            } catch {
                let nsError = error as NSError
                let deniedCodes = [
                    Int(EACCES), Int(EPERM),
                    NSFileReadNoPermissionError,
                ]
                if deniedCodes.contains(nsError.code)
                    || nsError.domain == NSCocoaErrorDomain
                        && nsError.code == NSFileReadNoPermissionError {
                    noteDenied(directory)
                }
                return
            }
            for item in contents {
                if Task.isCancelled || found.count >= Self.maximumResults
                    || visitedEntries >= entryCap { return }
                visitedEntries += 1
                let name = item.lastPathComponent
                if name.hasPrefix(".") { continue }
                if skipNames.contains(name) { continue }
                let values = try? item.resourceValues(forKeys: [
                    .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey,
                ])
                if values?.isSymbolicLink == true { continue }
                if values?.isDirectory == true {
                    if values?.isPackage == true
                        || item.pathExtension.lowercased() == "app" {
                        continue
                    }
                    walk(item, depth: depth + 1)
                } else {
                    guard isIPSWCandidateName(name),
                          !isICloudPlaceholderName(name) else { continue }
                    guard FirmwareIPSWSizeGate.shouldInclude(
                        sizeBytes: FirmwareIPSWSizeGate.fileSize(of: item),
                        minimumByteSize: minimumByteSize) else { continue }
                    let standardized = item.standardizedFileURL
                    if seen.insert(standardized.path).inserted {
                        found.append(standardized)
                    }
                }
            }
        }

        for root in roots {
            if found.count >= Self.maximumResults
                || visitedEntries >= entryCap { break }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(
                atPath: root.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }
            walk(root, depth: 1)
        }
        return FirmwareLocalScanResult(
            urls: found, permissionDeniedRoots: denied)
    }

    private func mdfind(root: URL) async -> [URL] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        process.arguments = [
            "-onlyin", root.path,
            "kMDItemFSName == '*.ipsw'c"
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return []
        }
        activeProcess = process
        let data = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: data)
            }
        }
        activeProcess = nil
        guard !cancelled, process.terminationStatus == 0 else { return [] }
        let text = String(data: data, encoding: .utf8) ?? ""
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let path = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path, isDirectory: false)
        }
    }
}

// MARK: - R11.25 固件库全局实时追踪

/// 可注入的 Spotlight 事件源。生产实现是常驻 `NSMetadataQuery`；
/// 测试注入桩对象即可验证防抖 / 暂停语义，不依赖真实 Spotlight 索引。
@MainActor
protocol FirmwareRealtimeMetadataObserving: AnyObject {
    /// 文件集合可能变化时回调（已做批次合并，仍需上层统一防抖）。
    var onChange: (() -> Void)? { get set }
    func start(scopes: [URL])
    func updateScopes(_ scopes: [URL])
    func stop()
}

/// 常驻 Spotlight 查询。只订阅 `kMDItemFSName == '*.ipsw'` 的集合变化，
/// 不读取 IPSW 内容；初始 gather 视为启动基线，不额外触发重扫。
@MainActor
final class FirmwareSpotlightObserver: FirmwareRealtimeMetadataObserving {
    var onChange: (() -> Void)?

    private var query: NSMetadataQuery?
    private var observers: [NSObjectProtocol] = []
    private var didReceiveInitialGathering = false

    func start(scopes: [URL]) {
        stop()
        didReceiveInitialGathering = false
        let safeScopes = scopes.filter { !isForbiddenFirmwareDiscoveryRoot($0) }
        guard !safeScopes.isEmpty else { return }
        let query = NSMetadataQuery()
        query.predicate = NSPredicate(format: "kMDItemFSName LIKE[c] '*.ipsw'")
        query.searchScopes = safeScopes.map { $0 as NSURL }
        query.notificationBatchingInterval = 0.5
        let center = NotificationCenter.default
        for name in [
            NSNotification.Name.NSMetadataQueryDidFinishGathering,
            NSNotification.Name.NSMetadataQueryDidUpdate,
        ] {
            observers.append(center.addObserver(
                forName: name,
                object: query,
                queue: .main
            ) { [weak self] notification in
                Task { @MainActor [weak self] in
                    self?.handleQueryNotification(notification.name)
                }
            })
        }
        query.start()
        query.enableUpdates()
        self.query = query
    }

    func updateScopes(_ scopes: [URL]) {
        start(scopes: scopes)
    }

    func stop() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        query?.disableUpdates()
        query?.stop()
        query = nil
        didReceiveInitialGathering = false
    }

    private func handleQueryNotification(_ name: Notification.Name) {
        if name == NSNotification.Name.NSMetadataQueryDidFinishGathering {
            guard didReceiveInitialGathering else {
                didReceiveInitialGathering = true
                return
            }
        }
        onChange?()
    }
}

/// 一次性（非轮询）Spotlight 索引状态探测，仅在外置卷挂载 / 监控启动时调用。
enum FirmwareSpotlightIndexProbe {
    /// 返回 true 表示该卷的 Spotlight 索引疑似未启用；nil 表示无法判断。
    static func indexingDisabled(volume: URL) async -> Bool? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(
                    returning: indexingDisabledSynchronously(volume: volume))
            }
        }
    }

    nonisolated static func indexingDisabledSynchronously(
        volume: URL
    ) -> Bool? {
        guard FileManager.default.fileExists(atPath: volume.path) else {
            return nil
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdutil")
        process.arguments = ["-s", volume.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let text = (String(data: data, encoding: .utf8) ?? "").lowercased()
        if text.contains("indexing and searching disabled")
            || text.contains("indexing disabled") {
            return true
        }
        if text.contains("indexing enabled") {
            return false
        }
        return nil
    }
}

/// R11.25 固件库全局实时追踪（后端）。
///
/// 事件源全部为订阅式，禁止定时轮询扫盘：
/// - 常驻 `NSMetadataQuery`（`kMDItemFSName == '*.ipsw'`，覆盖 home /
///   已添加目录 / `/Users/Shared`）；
/// - `NSWorkspace` 的 `didMount` / `didUnmount`；
/// - `DispatchSource` 目录兜底（仅显式目录与 `/Users/Shared`）。
///
/// R11.31B（P0-6）：外置卷不再进入 `DispatchSource` 兜底监听，也不在周期
/// `mdfind` 发现内；挂载时只做一次性只读浅扫（`ExternalVolumeShallowScanner`），
/// 零长期 `O_EVTONLY` 句柄，用户可随时安全推出外置硬盘。`NSMetadataQuery`
/// 仍可把挂载卷作为事件作用域（不打开任何 fd），用于挂载后的增量事件。
///
/// 所有事件统一防抖（默认 1.75s，契约区间 1.5–2.0s）后回调
/// `onRefreshNeeded`，由调用方执行真正的重扫；Restore 期间 `pause()`，
/// 结束后 `resume()` 补扫一次并恢复订阅。
@MainActor
final class FirmwareRealtimeMonitor: ObservableObject {
    /// 契约允许的防抖区间。
    static let debounceRange: ClosedRange<TimeInterval> = 1.5...2.0

    /// `lastRefreshReason` 的诊断取值（不含启动占位 `none`）。
    enum RefreshReason {
        static let spotlight = "spotlight"
        static let mount = "mount"
        static let unmount = "unmount"
        static let foreground = "foreground"
        static let root = "root"
    }

    static let initialRefreshReason = "none"

    let debounceInterval: TimeInterval
    private let home: URL
    private let workspaceCenter: NotificationCenter

    /// 防抖结束后回调；调用方负责真正的 rescan。
    var onRefreshNeeded: (() -> Void)?

    /// 最近一次触发原因（spotlight/mount/unmount/foreground/root），仅诊断用。
    @Published private(set) var lastRefreshReason: String
    /// 非空表示存在“疑似未启用 Spotlight 的外置卷”，UI 只做非阻塞提示。
    @Published private(set) var unindexedVolumeNotice: String?
    @Published private(set) var isPaused: Bool

    // MARK: 测试 / 集成注入点（生产默认值即真实事件源）

    /// Spotlight 事件源工厂；测试注入桩即可脱离真实索引。
    var metadataObserverFactory: () -> FirmwareRealtimeMetadataObserving = {
        FirmwareSpotlightObserver()
    }
    /// 已挂载卷枚举；默认读取 `/Volumes`。
    var mountedVolumeRootsProvider: () -> [URL] = {
        FirmwareDiscoveryService.mountedVolumeRoots()
    }
    /// true 表示该卷疑似未启用 Spotlight；nil 表示无法判断（不提示）。
    var spotlightIndexDisabledProvider: (URL) async -> Bool? = { url in
        await FirmwareSpotlightIndexProbe.indexingDisabled(volume: url)
    }
    /// `unindexedVolumeNotice` 变化回调（UI / 测试观察用）。
    var onUnindexedVolumeNoticeUpdated: (() -> Void)?

    // MARK: R11.31B 外置卷一次性浅扫（零长期句柄）

    /// 外置卷浅扫实现；测试可注入桩，绝不触碰真实磁盘。
    var externalVolumeScanner: @Sendable (URL) -> ExternalVolumeShallowScanResult = {
        volumeRoot in
        ExternalVolumeShallowScanner.scan(
            volumeRoot: volumeRoot,
            minimumByteSize:
                FirmwareIPSWSizeGate.productionMinimumByteSize)
    }
    /// 挂载事件卷是否允许浅扫；默认走 `ExternalVolumeScanPolicy`。
    var externalVolumeEligibilityProvider: @Sendable (URL) -> Bool = { volume in
        let values = (try? FirmwareVolumeResourceValues.read(from: volume))
            ?? FirmwareVolumeResourceValues()
        return ExternalVolumeScanPolicy.isEligibleVolume(
            volume, values: values)
    }
    /// 挂载浅扫完成 / 卸载清理回调：`(卷根, 该卷当前 IPSW 列表)`。
    /// 卸载时传入空数组，供调用方立刻移除该卷相关视图项。
    var onExternalVolumeScanned: ((URL, [URL]) -> Void)?

    // MARK: R11.31.1B（B2）启动一次性浅扫

    /// true 表示刷机 / 深度诊断进行中，启动浅扫必须延后到空闲后补跑。
    /// 生产由 `RestoreWorkspaceModel` 注入 `isRestoreTaskActive ||
    /// ActiveOperationCoordinator.shared.isBusy`；测试注入纯布尔即可。
    var startupVolumeScanBusyProvider: () -> Bool = { false }

    /// 每次 `DispatchSource` 兜底监听根更新都会回调。
    /// 测试可注入记录器，断言启动浅扫**绝不注册任何 watcher**
    /// （零 `O_EVTONLY` 句柄）。
    var watcherRootsDidUpdateRecorder: (([URL], Bool) -> Void)?

    // MARK: 内部状态

    private var metadataObserver: FirmwareRealtimeMetadataObserving?
    private var recursiveWatcher: FirmwareDirectoryWatcher?
    private var flatWatcher: FirmwareDirectoryWatcher?
    private var workspaceTokens: [NSObjectProtocol] = []
    private var debounceWork: DispatchWorkItem?
    private var pendingReason: String?
    private var explicitRoots: [URL] = []
    /// 仅诊断 / 测试：当前 DispatchSource 兜底实际监听的目录数量。
    private(set) var fallbackWatchedDirectoryCount = 0
    private var started = false
    private var unindexedVolumeCheckGeneration = 0
    /// R11.31B：外置卷只由挂载事件一次性浅扫，结果按卷根 path 缓存，
    /// 卸载时立即释放（不持久化、不持有文件描述符）。
    private var externalVolumeScanResults: [String: [URL]] = [:]
    private var externalVolumeScanningPaths: Set<String> = []
    private var externalVolumeScanTasks: [String: Task<Void, Never>] = [:]
    /// R11.31.1B（B2）：启动浅扫幂等状态。完成后同一次监控生命周期内
    /// `updateRoots` / 前台切换 / 重复 `start` 都不再触发第二次。
    private var startupExternalVolumeScanCompleted = false
    private var startupExternalVolumeScanDeferred = false
    private var startupExternalVolumeScanPassCount = 0

    // MARK: R11.32A4 通知路径后台化（挂盘/卸盘/返前台）

    /// 卷枚举 / 卷属性读取 / 监听重建专用**串行后台队列**：主线程只发布快照。
    private let subscriptionQueue = DispatchQueue(
        label: "com.mra.firmware.realtime-monitor.subscriptions",
        qos: .utility)
    /// 挂载代次：通知处理与后台卷枚举重叠时，旧代次结果一律丢弃。
    private var subscriptionGeneration: UInt64 = 0
    /// 最近一次已知的已挂载卷快照（内存值，仅由后台卷枚举权威更新；
    /// 挂载/卸载通知用通知携带的卷 URL 做 O(1) 增量修正）。
    private var cachedMountedVolumes: [URL] = []
    /// 已应用给 watcher 的兜底监听根，避免同一快照反复重建（重复监听）。
    private var appliedWatcherRoots: (recursive: [URL], flat: [URL])?

    init(
        debounceInterval: TimeInterval = 1.75,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    ) {
        self.debounceInterval = max(0.01, debounceInterval)
        self.home = home
        self.workspaceCenter = workspaceCenter
        self.lastRefreshReason = Self.initialRefreshReason
        self.unindexedVolumeNotice = nil
        self.isPaused = false
    }

    // MARK: - 生命周期

    func start(roots: [URL]) {
        explicitRoots = Self.standardizedRoots(roots)
        guard !started else {
            rebuildSubscriptions()
            return
        }
        started = true
        isPaused = false
        startupExternalVolumeScanCompleted = false
        startupExternalVolumeScanDeferred = false
        installWorkspaceObservers()
        rebuildSubscriptions()
        refreshUnindexedVolumeNotice()
        // R11.31.1B（B2）：启动前已经插在扩展坞上的外置固件盘不会产生
        // `didMount` 事件，这里补一次一次性零句柄浅扫；刷机中则延后。
        beginStartupExternalVolumeScanIfNeeded()
    }

    func updateRoots(_ roots: [URL]) {
        let standardized = Self.standardizedRoots(roots)
        guard standardized != explicitRoots else { return }
        explicitRoots = standardized
        guard started else { return }
        rebuildSubscriptions(asynchronously: true)
        scheduleRefresh(reason: Self.RefreshReason.root)
    }

    /// Restore 进行中：停止事件订阅并丢弃待触发刷新（不产生任何扫盘）。
    func pause() {
        guard started else {
            isPaused = true
            return
        }
        guard !isPaused else { return }
        isPaused = true
        cancelScheduledRefresh()
        stopEventSubscriptions()
    }

    /// Restore 结束：恢复订阅并补扫一次；挂载期间被暂停而错过的一次性浅扫
    /// 在这里补做（仍然只读、零长期句柄）。
    func resume() {
        guard isPaused else { return }
        isPaused = false
        guard started else { return }
        rebuildSubscriptions(asynchronously: true)
        // R11.31.1B（B2）：启动时因刷机避让而延后的浅扫在空闲后补跑一次。
        beginStartupExternalVolumeScanIfNeeded()
        beginExternalVolumeScans(preferredVolume: nil)
        scheduleRefresh(reason: Self.RefreshReason.foreground)
    }

    func stop() {
        started = false
        isPaused = false
        explicitRoots = []
        cancelScheduledRefresh()
        stopEventSubscriptions()
        removeWorkspaceObservers()
        releaseAllExternalVolumeScans()
        unindexedVolumeCheckGeneration &+= 1
        subscriptionGeneration &+= 1
        cachedMountedVolumes = []
        if unindexedVolumeNotice != nil {
            unindexedVolumeNotice = nil
        }
    }

    // MARK: - R11.31B 外置卷挂载 / 卸载

    /// 某卷最近一次浅扫结果；nil 表示该卷尚未扫描。仅供诊断 / 测试。
    func externalVolumeScanResult(for volume: URL) -> [URL]? {
        let path = volume.resolvingSymlinksInPath().standardizedFileURL.path
        return externalVolumeScanResults[path]
    }

    /// 当前已扫描的外置卷根列表（排序后），供诊断 / 测试。
    var externalVolumeScannedVolumePaths: [String] {
        externalVolumeScanResults.keys.sorted()
    }

    /// 启动浅扫执行次数（幂等 guard 诊断）：同一监控生命周期内最多 1 次。
    var startupExternalVolumeScanCount: Int {
        startupExternalVolumeScanPassCount
    }

    /// 启动浅扫是否因刷机 / 诊断 busy 而延后、等待空闲补跑。
    var hasPendingStartupExternalVolumeScan: Bool {
        startupExternalVolumeScanDeferred
    }

    /// 仍在扫描中的外置卷数量（诊断 / 测试：扫描结束后必须归零）。
    var externalVolumeScanInFlightCount: Int {
        externalVolumeScanningPaths.count
    }

    /// 仍挂着的浅扫任务数量（诊断 / 测试：扫描结束后必须归零）。
    var externalVolumeScanTaskCount: Int {
        externalVolumeScanTasks.count
    }

    // MARK: R11.31.1B（B2）启动已挂载外置盘一次性浅扫

    /// 对**当前已挂载**且通过 R11.31 过滤规则的外置固件盘补一次只读浅扫。
    ///
    /// - 复用挂载事件同一条 `ExternalVolumeShallowScanner` / 结果回调管线；
    /// - 只读、零长期句柄：不注册 `DispatchSource` watcher、不持有 `O_EVTONLY`；
    /// - 幂等：`startupExternalVolumeScanCompleted` 保证一次会话只跑一次；
    /// - 避让：刷机 / 深度诊断进行中（`startupVolumeScanBusyProvider`）只置
    ///   延后标记，空闲后由 `runDeferredStartupExternalVolumeScanIfNeeded()`
    ///   或 `resume()` 补跑一次。
    func beginStartupExternalVolumeScanIfNeeded() {
        guard started, !startupExternalVolumeScanCompleted else { return }
        if isPaused || startupVolumeScanBusyProvider() {
            startupExternalVolumeScanDeferred = true
            return
        }
        startupExternalVolumeScanCompleted = true
        startupExternalVolumeScanDeferred = false
        startupExternalVolumeScanPassCount &+= 1
        // 与挂载事件完全相同的浅扫入口：结果经 `onExternalVolumeScanned`
        // 并入既有固件库刷新路径。R11.32A4：`/Volumes` 枚举与挂载卷资格
        // （卷属性读取）全部在后台串行队列完成，主线程不再同步取卷。
        beginExternalVolumeScansInBackground(preferredVolume: nil)
    }

    /// 刷机 / 深度诊断结束或前台恢复时补跑被延后的启动浅扫；只跑一次。
    func runDeferredStartupExternalVolumeScanIfNeeded() {
        guard startupExternalVolumeScanDeferred else { return }
        beginStartupExternalVolumeScanIfNeeded()
    }

    /// R11.31.2A：手动「重新扫描」时对**当前已挂载**且通过过滤规则的
    /// 外置卷做一次只读浅扫并等待结果。复用挂载事件 / 启动浅扫同一条
    /// `ExternalVolumeShallowScanner`：只读、零长期句柄、不注册任何
    /// watcher，也不改变启动浅扫的幂等状态。
    func scanMountedVolumesOnceForRescan() async -> [URL] {
        let scanner = externalVolumeScanner
        let eligibility = externalVolumeEligibilityProvider
        let volumeRootsProvider = mountedVolumeRootsProvider
        // R11.32A4：`/Volumes` 枚举与挂载卷资格（卷属性读取）在后台完成，
        // 手动「重新扫描」不再占用主线程；结果回主线程合并。
        let volumes = await Task.detached(priority: .utility) {
            volumeRootsProvider().compactMap { volume -> URL? in
                let standardized = volume.resolvingSymlinksInPath()
                    .standardizedFileURL
                guard !isForbiddenFirmwareDiscoveryRoot(standardized),
                      eligibility(standardized) else { return nil }
                return standardized
            }
        }.value
        var results: [URL] = []
        for standardized in volumes {
            let result = await Task.detached(priority: .utility) {
                scanner(standardized)
            }.value
            results.append(contentsOf: result.ipswURLs)
            externalVolumeScanResults[standardized.path] = result.ipswURLs
        }
        return results
    }

    private func beginExternalVolumeScans(preferredVolume: URL?) {
        beginExternalVolumeScansInBackground(preferredVolume: preferredVolume)
    }

    /// R11.32A4：卷枚举 + 挂载卷资格（`ExternalVolumeScanPolicy` 卷属性读取）
    /// 全部在后台串行队列执行，主线程只接收已通过资格判定的标准化卷根。
    private func beginExternalVolumeScansInBackground(preferredVolume: URL?) {
        let provider = mountedVolumeRootsProvider
        let eligibility = externalVolumeEligibilityProvider
        let preferred = preferredVolume
        subscriptionQueue.async { [weak self] in
            let volumes = preferred.map { [$0] } ?? provider()
            var eligible: [URL] = []
            for volume in volumes {
                let standardized = volume.resolvingSymlinksInPath()
                    .standardizedFileURL
                guard !isForbiddenFirmwareDiscoveryRoot(standardized),
                      eligibility(standardized) else { continue }
                eligible.append(standardized)
            }
            Task { @MainActor [weak self] in
                guard let self, self.started, !self.isPaused else { return }
                self.beginExternalVolumeScans(prevalidated: eligible)
            }
        }
    }

    private func beginExternalVolumeScans(prevalidated volumes: [URL]) {
        for volume in volumes {
            beginExternalVolumeScan(prevalidated: volume)
        }
    }

    /// 已由后台完成「标准化 + 禁扫目录 + 卷资格」判定，主线程只做内存去重。
    private func beginExternalVolumeScan(prevalidated standardized: URL) {
        let path = standardized.path
        guard !isForbiddenFirmwareDiscoveryRoot(standardized),
              externalVolumeScanResults[path] == nil,
              !externalVolumeScanningPaths.contains(path) else { return }
        externalVolumeScanningPaths.insert(path)
        let scanner = externalVolumeScanner
        let task = Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .utility) {
                scanner(standardized)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.finishExternalVolumeScan(
                volume: standardized, result: result)
        }
        externalVolumeScanTasks[path] = task
    }

    private func finishExternalVolumeScan(
        volume: URL,
        result: ExternalVolumeShallowScanResult
    ) {
        let path = volume.resolvingSymlinksInPath()
            .standardizedFileURL.path
        // 扫描期间卷已被卸载：结果直接丢弃，绝不复活已移除的视图项。
        guard externalVolumeScanningPaths.remove(path) != nil else { return }
        externalVolumeScanTasks[path] = nil
        guard started else { return }
        externalVolumeScanResults[path] = result.ipswURLs
        onExternalVolumeScanned?(volume, result.ipswURLs)
    }

    private func releaseExternalVolume(_ volume: URL) {
        let standardized = volume.resolvingSymlinksInPath()
            .standardizedFileURL
        let path = standardized.path
        guard path != "/",
              !isForbiddenFirmwareDiscoveryRoot(standardized) else {
            return
        }
        externalVolumeScanTasks[path]?.cancel()
        externalVolumeScanTasks[path] = nil
        externalVolumeScanningPaths.remove(path)
        externalVolumeScanResults[path] = nil
        onExternalVolumeScanned?(standardized, [])
    }

    private func releaseAllExternalVolumeScans() {
        for task in externalVolumeScanTasks.values {
            task.cancel()
        }
        externalVolumeScanTasks.removeAll()
        externalVolumeScanningPaths.removeAll()
        externalVolumeScanResults.removeAll()
    }

    // MARK: - 前台快速自愈

    /// 仅对已索引条目做 stat / 存在性检查（不读取文件内容）。
    /// 返回 true 表示需要重扫；此时已按统一防抖安排一次刷新
    /// （Restore 挂起期间只返回 true，不安排扫盘）。
    @discardableResult
    func quickVerifyIndexedPaths(_ entries: [FirmwareLibraryEntry]) -> Bool {
        var needsRescan = false
        for entry in entries {
            switch entry.state {
            case .available, .ambiguous:
                break
            case .missing, .invalid:
                continue
            }
            var fileStat = stat()
            guard lstat(entry.url.path, &fileStat) == 0 else {
                needsRescan = true
                break
            }
            guard (fileStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
                needsRescan = true
                break
            }
            if let identity = entry.fileIdentity,
               UInt64(fileStat.st_size) != identity.sizeBytes {
                needsRescan = true
                break
            }
        }
        guard needsRescan else { return false }
        scheduleRefresh(reason: Self.RefreshReason.foreground)
        return true
    }

    // MARK: - 订阅管理

    /// R11.32A4：主线程只用**内存快照**发布订阅；
    /// `/Volumes` 枚举、卷属性读取与 watcher 目录枚举/`open(O_EVTONLY)`
    /// 全部在后台串行队列完成（旧代次结果按挂载代次丢弃）。
    private func rebuildSubscriptions(asynchronously: Bool = false) {
        guard started, !isPaused else { return }
        subscriptionGeneration &+= 1
        let generation = subscriptionGeneration
        // 启动阶段同步建立兜底监听（保持冻结单测的「返回即已监听」契约）；
        // 显式根变更 / Restore 结束后的重建走后台串行任务，主线程不做
        // 目录枚举与 `open(O_EVTONLY)`。卷枚举始终在后台复核。
        subscribeSpotlight(scopes: Self.spotlightScopes(
            explicitRoots: explicitRoots,
            home: home,
            mountedVolumes: cachedMountedVolumes))
        let watcherRoots = Self.fallbackWatcherRoots(
            explicitRoots: explicitRoots,
            home: home,
            mountedVolumes: cachedMountedVolumes)
        applyWatcherRoots(
            (recursive: watcherRoots.recursive, flat: watcherRoots.flat),
            asynchronously: asynchronously)
        // 后台阶段：真实卷枚举后校正 Spotlight 作用域（通知路径不在此列）。
        rebuildSubscriptionsInBackground(generation: generation)
    }

    private func rebuildSubscriptionsInBackground(generation: UInt64) {
        let roots = explicitRoots
        let home = self.home
        let provider = mountedVolumeRootsProvider
        let identityProvider = FirmwareWatchVolumePolicy.productionIdentityProvider
        subscriptionQueue.async { [weak self] in
            let mountedVolumes = provider()
            let scopes = Self.spotlightScopes(
                explicitRoots: roots,
                home: home,
                mountedVolumes: mountedVolumes)
            let watcherRoots = Self.fallbackWatcherRoots(
                explicitRoots: roots,
                home: home,
                mountedVolumes: mountedVolumes,
                volumeIdentityProvider: identityProvider)
            Task { @MainActor [weak self] in
                guard let self, self.started, !self.isPaused,
                      self.subscriptionGeneration == generation else { return }
                self.cachedMountedVolumes = mountedVolumes
                self.subscribeSpotlight(scopes: scopes)
                // 真实卷身份过滤后若监听根有变化，才在后台重建（无重复监听）。
                self.applyWatcherRoots(
                    (recursive: watcherRoots.recursive,
                     flat: watcherRoots.flat),
                    asynchronously: true)
            }
        }
    }

    /// 兜底 watcher 根快照去重应用：同一快照绝不重复重建（无重复监听）。
    private func applyWatcherRoots(
        _ roots: (recursive: [URL], flat: [URL]),
        asynchronously: Bool
    ) {
        if recursiveWatcher != nil, flatWatcher != nil,
           let applied = appliedWatcherRoots,
           applied.recursive == roots.recursive,
           applied.flat == roots.flat {
            return
        }
        appliedWatcherRoots = roots
        updateWatcher(
            &recursiveWatcher,
            roots: roots.recursive,
            recursesSubdirectories: true,
            maximumWatchedDirectories: 128,
            asynchronously: asynchronously)
        updateWatcher(
            &flatWatcher,
            roots: roots.flat,
            recursesSubdirectories: false,
            maximumWatchedDirectories: 8,
            asynchronously: asynchronously)
        if asynchronously {
            // 后台重建完成前先发布「请求监听根」数量，完成后由
            // `onDirectorySetApplied` 回填实际数量。
            fallbackWatchedDirectoryCount =
                roots.recursive.count + roots.flat.count
        } else {
            refreshFallbackWatchedDirectoryCount()
        }
    }

    private func refreshFallbackWatchedDirectoryCount() {
        fallbackWatchedDirectoryCount =
            (recursiveWatcher?.watchedDirectories.count ?? 0)
            + (flatWatcher?.watchedDirectories.count ?? 0)
    }

    /// Spotlight 事件作用域：显式目录 + home + `/Users/Shared` + 当前挂载卷。
    /// 挂载卷只用于事件通知，不参与周期 mdfind 发现，也不会打开任何长期句柄。
    nonisolated static func spotlightScopes(
        explicitRoots: [URL],
        home: URL,
        mountedVolumes: [URL]
    ) -> [URL] {
        var scopes = FirmwareDiscoveryService.expandedRoots(
            explicitRoots,
            home: home,
            mountedVolumes: [])
        var seen = Set(scopes.map(\.path))
        for volume in mountedVolumes {
            let standardized = volume.resolvingSymlinksInPath()
                .standardizedFileURL
            guard !isForbiddenFirmwareDiscoveryRoot(standardized),
                  scopes.count < FirmwareDiscoveryService.maximumRoots,
                  seen.insert(standardized.path).inserted else { continue }
            scopes.append(standardized)
        }
        return scopes
    }

    private func subscribeSpotlight(scopes: [URL]) {
        if let observer = metadataObserver {
            observer.updateScopes(scopes)
            return
        }
        let observer = metadataObserverFactory()
        observer.onChange = { [weak self] in
            self?.scheduleRefresh(reason: Self.RefreshReason.spotlight)
        }
        observer.start(scopes: scopes)
        metadataObserver = observer
    }

    private func updateWatcher(
        _ watcher: inout FirmwareDirectoryWatcher?,
        roots: [URL],
        recursesSubdirectories: Bool,
        maximumWatchedDirectories: Int,
        asynchronously: Bool
    ) {
        // 注入记录器：测试用它证明外置卷从未被注册成 watcher（零 O_EVTONLY）。
        watcherRootsDidUpdateRecorder?(roots, recursesSubdirectories)
        if watcher == nil {
            let created = FirmwareDirectoryWatcher(
                debounceInterval: 0.15,
                recursesSubdirectories: recursesSubdirectories,
                maximumWatchedDirectories: maximumWatchedDirectories)
            created.onChange = { [weak self] in
                self?.scheduleRefresh(reason: Self.RefreshReason.root)
            }
            created.onDirectorySetApplied = { [weak self] _ in
                self?.refreshFallbackWatchedDirectoryCount()
            }
            watcher = created
        }
        if asynchronously {
            watcher?.updateInBackground(roots: roots)
        } else {
            watcher?.update(roots: roots)
        }
    }

    private func stopEventSubscriptions() {
        fallbackWatchedDirectoryCount = 0
        appliedWatcherRoots = nil
        metadataObserver?.onChange = nil
        metadataObserver?.stop()
        metadataObserver = nil
        recursiveWatcher?.onChange = nil
        recursiveWatcher?.onDirectorySetApplied = nil
        recursiveWatcher?.stop()
        recursiveWatcher = nil
        flatWatcher?.onChange = nil
        flatWatcher?.onDirectorySetApplied = nil
        flatWatcher?.stop()
        flatWatcher = nil
    }

    private func installWorkspaceObservers() {
        guard workspaceTokens.isEmpty else { return }
        let names: [(NSNotification.Name, String)] = [
            (NSWorkspace.didMountNotification, Self.RefreshReason.mount),
            (NSWorkspace.didUnmountNotification, Self.RefreshReason.unmount),
        ]
        for (name, reason) in names {
            let token = workspaceCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let volumeURL = notification
                    .userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
                Task { @MainActor [weak self] in
                    self?.handleVolumeChange(
                        reason: reason, volumeURL: volumeURL)
                }
            }
            workspaceTokens.append(token)
        }
    }

    private func removeWorkspaceObservers() {
        for token in workspaceTokens {
            workspaceCenter.removeObserver(token)
        }
        workspaceTokens.removeAll()
    }

    private func handleVolumeChange(reason: String, volumeURL: URL?) {
        guard started else { return }
        // 卸载先删除该卷相关扫描结果并通知调用方，保证“立刻释放”。
        if reason == Self.RefreshReason.unmount, let volumeURL {
            releaseExternalVolume(volumeURL)
        }
        // R11.32A4：通知处理主线程只做 O(1) 内存快照发布 ——
        // 用通知携带的卷 URL 增量修正缓存卷列表，立即发布新作用域；
        // 真实的 `/Volumes` 枚举与卷属性读取在后台串行队列复核后校正。
        subscriptionGeneration &+= 1
        let generation = subscriptionGeneration
        updateCachedMountedVolumes(reason: reason, volumeURL: volumeURL)
        if !isPaused {
            subscribeSpotlight(scopes: Self.spotlightScopes(
                explicitRoots: explicitRoots,
                home: home,
                mountedVolumes: cachedMountedVolumes))
            if reason == Self.RefreshReason.mount {
                beginExternalVolumeScansInBackground(
                    preferredVolume: volumeURL)
            }
            scheduleRefresh(reason: reason)
        }
        refreshUnindexedVolumeNotice()
        rebuildVolumeSnapshotInBackground(generation: generation)
    }

    /// 后台权威复核：重新枚举已挂载卷并校正 Spotlight 作用域。
    /// 兜底 watcher 根与挂载卷集合无关（外置卷绝不注册 `O_EVTONLY`），
    /// 因此这里不重建 watcher，避免无意义的句柄 churn。
    private func rebuildVolumeSnapshotInBackground(generation: UInt64) {
        let roots = explicitRoots
        let home = self.home
        let provider = mountedVolumeRootsProvider
        let identityProvider = FirmwareWatchVolumePolicy.productionIdentityProvider
        subscriptionQueue.async { [weak self] in
            let mountedVolumes = provider()
            let scopes = Self.spotlightScopes(
                explicitRoots: roots,
                home: home,
                mountedVolumes: mountedVolumes)
            let watcherRoots = Self.fallbackWatcherRoots(
                explicitRoots: roots,
                home: home,
                mountedVolumes: mountedVolumes,
                volumeIdentityProvider: identityProvider)
            Task { @MainActor [weak self] in
                guard let self, self.started, !self.isPaused,
                      self.subscriptionGeneration == generation else { return }
                self.cachedMountedVolumes = mountedVolumes
                self.subscribeSpotlight(scopes: scopes)
                // 监听重建在后台串行任务内完成（旧代次结果已按代次丢弃）。
                self.applyWatcherRoots(
                    (recursive: watcherRoots.recursive,
                     flat: watcherRoots.flat),
                    asynchronously: true)
            }
        }
    }

    /// 用挂载/卸载通知携带的卷 URL 对内存卷快照做 O(1) 增量修正。
    private func updateCachedMountedVolumes(
        reason: String,
        volumeURL: URL?
    ) {
        guard let volumeURL else { return }
        let path = volumeURL.resolvingSymlinksInPath()
            .standardizedFileURL.path
        if reason == Self.RefreshReason.unmount {
            cachedMountedVolumes.removeAll {
                $0.resolvingSymlinksInPath().standardizedFileURL.path == path
            }
            return
        }
        guard !cachedMountedVolumes.contains(where: {
            $0.resolvingSymlinksInPath().standardizedFileURL.path == path
        }) else { return }
        cachedMountedVolumes.append(volumeURL)
    }

    // MARK: - 统一防抖

    private func scheduleRefresh(reason: String) {
        guard started, !isPaused else { return }
        pendingReason = reason
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.deliverScheduledRefresh()
            }
        }
        debounceWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + debounceInterval,
            execute: work)
    }

    private func deliverScheduledRefresh() {
        debounceWork = nil
        guard started, !isPaused else {
            pendingReason = nil
            return
        }
        let reason = pendingReason ?? Self.RefreshReason.spotlight
        pendingReason = nil
        lastRefreshReason = reason
        onRefreshNeeded?()
    }

    private func cancelScheduledRefresh() {
        debounceWork?.cancel()
        debounceWork = nil
        pendingReason = nil
    }

    // MARK: - 未启用 Spotlight 的外置卷提示

    /// 一次性探测已挂载外置卷的 Spotlight 状态；不轮询、不阻塞主线程。
    /// R11.32A4：`/Volumes` 枚举与卷属性读取（`volumeCandidates`）迁至后台
    /// 串行队列，主线程只发布最终提示快照。
    func refreshUnindexedVolumeNotice() {
        guard started else { return }
        unindexedVolumeCheckGeneration &+= 1
        let generation = unindexedVolumeCheckGeneration
        let volumeRootsProvider = mountedVolumeRootsProvider
        let provider = spotlightIndexDisabledProvider
        subscriptionQueue.async { [weak self] in
            let volumes = Self.volumeCandidates(volumeRootsProvider())
            Task { @MainActor [weak self] in
                guard let self else { return }
                var disabledNames: [String] = []
                for volume in volumes {
                    if await provider(volume) == true {
                        disabledNames.append(volume.lastPathComponent)
                    }
                }
                guard self.started,
                      self.unindexedVolumeCheckGeneration == generation else {
                    return
                }
                let notice = Self.unindexedVolumeNoticeText(disabledNames)
                guard notice != self.unindexedVolumeNotice else { return }
                self.unindexedVolumeNotice = notice
                self.onUnindexedVolumeNoticeUpdated?()
            }
        }
    }

    private nonisolated static func volumeCandidates(
        _ volumes: [URL]
    ) -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()
        for volume in volumes {
            let standardized =
                volume.resolvingSymlinksInPath().standardizedFileURL
            guard standardized.path != "/",
                  !isForbiddenFirmwareDiscoveryRoot(standardized),
                  (try? standardized.resourceValues(
                    forKeys: [.isDirectoryKey]))?.isDirectory == true,
                  seen.insert(standardized.path).inserted else {
                continue
            }
            result.append(standardized)
        }
        return result
    }

    private nonisolated static func unindexedVolumeNoticeText(
        _ names: [String]
    ) -> String? {
        let unique = Array(Set(names)).sorted()
        guard !unique.isEmpty else { return nil }
        let list = unique.map { "“\($0)”" }.joined(separator: "、")
        return "外置卷 \(list) 疑似未启用 Spotlight 索引，其中的 IPSW 可能无法被实时发现；可在固件库中手动添加该目录。"
    }

    // MARK: - 纯策略辅助

    nonisolated static func standardizedRoots(_ roots: [URL]) -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()
        for root in roots {
            let standardized =
                root.resolvingSymlinksInPath().standardizedFileURL
            guard !isForbiddenFirmwareDiscoveryRoot(standardized),
                  seen.insert(standardized.path).inserted else { continue }
            result.append(standardized)
            if result.count >= FirmwareDiscoveryService.maximumRoots { break }
        }
        return result
    }

    /// 兜底 DispatchSource 监听根：显式目录 + `/Users/Shared` 递归监听；
    /// 用户 home 只做浅层监听，避免为整棵 home 打开大量 fd。
    ///
    /// R11.31B（P0-6）：**外置卷绝不交给 `FirmwareDirectoryWatcher`**。
    /// `FirmwareDirectoryWatcher` 会为每个目录打开长期 `O_EVTONLY` 描述符，
    /// 外置盘持有该句柄时用户无法安全推出。`mountedVolumes` 参数保留仅为兼容
    /// 既有调用方 / 测试签名，语义上被忽略；外置卷只由挂载 / 卸载事件一次性
    /// 浅扫，零长期句柄。
    nonisolated static func fallbackWatcherRoots(
        explicitRoots: [URL],
        home: URL,
        mountedVolumes: [URL],
        volumeIdentityProvider: @escaping FirmwareWatchVolumePolicy.IdentityProvider = {
            FirmwareWatchVolumeIdentity.read(from: $0)
        }
    ) -> (recursive: [URL], flat: [URL]) {
        _ = mountedVolumes
        var recursive: [URL] = []
        var recursiveSeen = Set<String>()
        var flat: [URL] = []
        var flatSeen = Set<String>()
        let recursiveCandidates = explicitRoots
            + [URL(fileURLWithPath: "/Users/Shared", isDirectory: true)]
        for candidate in recursiveCandidates {
            let standardized =
                candidate.resolvingSymlinksInPath().standardizedFileURL
            guard !isForbiddenFirmwareDiscoveryRoot(standardized),
                  !FirmwareWatchVolumePolicy.isExternalVolumePath(
                    standardized,
                    identityProvider: volumeIdentityProvider),
                  recursiveSeen.insert(standardized.path).inserted else {
                continue
            }
            recursive.append(standardized)
        }
        let homeRoot = home.resolvingSymlinksInPath().standardizedFileURL
        if !isForbiddenFirmwareDiscoveryRoot(homeRoot),
           !FirmwareWatchVolumePolicy.isExternalVolumePath(
                homeRoot,
                identityProvider: volumeIdentityProvider),
           flatSeen.insert(homeRoot.path).inserted {
            flat.append(homeRoot)
        }
        return (recursive, flat)
    }

}

/// Reject roots that would turn a "library scan" into a system/whole-volume
/// traversal. User home and explicitly added user folders remain allowed.
func isForbiddenFirmwareDiscoveryRoot(_ url: URL) -> Bool {
    let path = url.resolvingSymlinksInPath().standardizedFileURL.path
    if path == "/" { return true }
    let forbidden = [
        "/System",
        "/Library",
        "/private",
        "/System/Volumes"
    ]
    return forbidden.contains { path == $0 || path.hasPrefix($0 + "/") }
}

func isForbiddenFirmwareDiscoveryPath(_ url: URL) -> Bool {
    if isInsideSystemTemporaryRoot(url) { return true }
    let path = url.standardizedFileURL.path
    let forbidden = [
        "/.Trash/",
        "/.DocumentRevisions-V100/",
        "/System/",
        "/Library/",
        "/private/",
        "/System/Volumes/"
    ]
    return forbidden.contains { path.contains($0) }
}
