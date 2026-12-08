import Foundation
import RestoreLogEngine
import XCTest
@testable import DeviceCapturePrototype

/// R11.31.2 Track A：
/// - A1 生产固件列表默认不展示「离线·已移动」僵尸条目，且启动 / 重扫时
///   自动剔除**已确认不存在**的索引记录（只删索引，绝不删磁盘文件，
///   外置盘指纹缓存原样保留）；
/// - A2 生产自动发现 / 目录扫描 / 已挂载外置卷浅扫默认忽略 < 10 MB 的
///   空壳 / 假夹具 `.ipsw`，低层函数默认阈值为 0 以保持既有单测兼容；
/// - A3「重新扫描」完整管线（清失效 → 目录发现 → 已挂载卷一次性浅扫 →
///   刷新内存列表 → 中文完成反馈），扫描中防重复。
///
/// 全部离线：临时目录 + 注入的元数据读取器 / 伪发现器；不触碰真实外置盘、
/// 不真实挂载卷、不写用户 Application Support。
@MainActor
final class R11_31_2FirmwareCleanAndPerfTests: XCTestCase {
    private var sandbox: URL!

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "r1131-2-track-a-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: sandbox,
            withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let sandbox {
            try? FileManager.default.removeItem(at: sandbox)
        }
    }

    // MARK: - A1 纯投影：无设备面板默认语义

    func testLibraryProjectionExcludesMissingZombieEntriesByDefault() {
        let available = makeSyntheticEntry(name: "a.ipsw", state: .available)
        let missing = makeSyntheticEntry(name: "b.ipsw", state: .missing)
        let invalid = makeSyntheticEntry(name: "c.ipsw", state: .invalid)
        let ambiguous = makeSyntheticEntry(name: "d.ipsw", state: .ambiguous)
        let entries = [available, missing, invalid, ambiguous]

        let visible = FirmwareLibraryProjection.visibleEntries(entries)
        XCTAssertEqual(visible.map(\.id), [available.id, invalid.id, ambiguous.id])
        XCTAssertFalse(visible.contains { $0.state == .missing })
        XCTAssertFalse(FirmwareLibraryProjection.isVisible(missing))
        XCTAssertTrue(FirmwareLibraryProjection.isVisible(available))

        // 严格「在线可用」投影只保留 .available。
        XCTAssertEqual(
            FirmwareLibraryProjection.availableEntries(entries).map(\.id),
            [available.id])
    }

    // MARK: - A1 清理：只删索引，不删磁盘文件，不碰指纹缓存

    func testPruneRemovesConfirmedMissingIndexEntriesButKeepsDiskFilesAndFingerprintCache() async throws {
        let root = sandbox.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        let keepURL = try makeIPSW(named: "keep.ipsw", in: root)
        let goneURL = try makeIPSW(named: "gone.ipsw", in: root)
        let sentinel = root.appendingPathComponent("keep-me.txt")
        try Data("do-not-delete".utf8).write(to: sentinel)

        // 外置盘指纹缓存（重插零 unzip 的持久化证据）：清理后必须原样保留。
        let cacheDirectory = sandbox.appendingPathComponent(
            "FirmwareScanCache", isDirectory: true)
        let cache = IPSWIndexCache(directory: cacheDirectory)
        let cacheEntry = IPSWIndexCacheEntry(
            key: IPSWIndexCacheKey(
                volumeUUID: "TEST-EXTERNAL-UUID",
                volumeName: "ExtFirmware",
                totalCapacity: 500_000_000_000,
                relativePath: "Firmware/keep.ipsw",
                fileSize: 4_096,
                mtimeNs: 123_456),
            filePath: keepURL.path,
            metadata: IPSWMetadata(
                productTypes: ["Mac14,2"],
                identities: [],
                productVersion: "14.0",
                productBuild: "23A344"),
            buildManifestSHA256: "fixture-manifest",
            cachedAt: Date(timeIntervalSince1970: 1_770_000_000))
        XCTAssertTrue(cache.store(cacheEntry))
        let cacheSnapshotBefore = cache.snapshot()
        let cacheFile = cacheDirectory.appendingPathComponent(
            IPSWIndexCache.defaultFileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFile.path))

        let store = makeLibraryStore(indexName: "library.json")
        _ = try await store.addDirectory(root)
        let seeded = try await store.loadEntries()
        XCTAssertEqual(seeded.count, 2)
        let goneID = try XCTUnwrap(
            seeded.first { $0.url.lastPathComponent == "gone.ipsw" }?.id)

        // 模拟目录被删除 / 外置盘被拔出：文件已不在原路径。
        try FileManager.default.removeItem(at: goneURL)

        let cleanup = try await store.pruneMissingEntries()
        XCTAssertEqual(cleanup.removedCount, 1)
        XCTAssertEqual(cleanup.removedEntryIDs, [goneID])
        XCTAssertEqual(cleanup.remainingEntryCount, 1)

        let survivors = try await store.loadEntries()
        XCTAssertEqual(survivors.map(\.url.lastPathComponent), ["keep.ipsw"])

        // 绝不删除磁盘上任何文件（包括未索引的哨兵文件）。
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))
        // 外置盘指纹缓存必须保留。
        XCTAssertEqual(cache.snapshot(), cacheSnapshotBefore)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFile.path))
        XCTAssertTrue(
            IPSWIndexCache(directory: cacheDirectory)
                .snapshot().contains(cacheEntry))
    }

    func testPruneUsesInjectedExistenceProviderAndNeverDeletesFiles() async throws {
        let root = sandbox.appendingPathComponent("library-2", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        let onDiskURL = try makeIPSW(named: "still-on-disk.ipsw", in: root)
        let store = makeLibraryStore(indexName: "library-2.json")
        _ = try await store.addDirectory(root)
        let seededCount = try await store.loadEntries().count
        XCTAssertEqual(seededCount, 1)

        // 注入「已确认不存在」：即使磁盘文件仍在，也只删索引记录。
        let forced = try await store.pruneMissingEntries(
            fileExistence: { _ in false })
        XCTAssertEqual(forced.removedCount, 1)
        let forcedSurvivors = try await store.loadEntries()
        XCTAssertTrue(forcedSurvivors.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: onDiskURL.path))

        // 默认 provider 对真实存在文件不得误删。
        let root3 = sandbox.appendingPathComponent("library-3", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root3, withIntermediateDirectories: true)
        let keepURL = try makeIPSW(named: "keep-3.ipsw", in: root3)
        let store3 = makeLibraryStore(indexName: "library-3.json")
        _ = try await store3.addDirectory(root3)
        let noop = try await store3.pruneMissingEntries()
        XCTAssertEqual(noop.removedCount, 0)
        let store3Count = try await store3.loadEntries().count
        XCTAssertEqual(store3Count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepURL.path))
    }

    // MARK: - A2 生产 10 MB 防呆阈值

    func testProductionSizeGateSkipsTinyFakeIPSWButAllowsCompliantFile() async throws {
        XCTAssertEqual(
            FirmwareIPSWSizeGate.productionMinimumByteSize,
            10 * 1024 * 1024)

        let root = sandbox.appendingPathComponent("fixtures", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        _ = try makeIPSW(named: "fake-19B.ipsw", in: root, byteCount: 19)
        _ = try makeIPSW(named: "fake-517B.ipsw", in: root, byteCount: 517)
        let realURL = try makeSparseIPSW(
            named: "UniversalMac_15.4_24E248_Restore.ipsw",
            in: root,
            byteCount: 10 * 1024 * 1024 + 1)
        let allNames = Set([
            "fake-19B.ipsw",
            "fake-517B.ipsw",
            "UniversalMac_15.4_24E248_Restore.ipsw",
        ])

        // 低层浅扫函数默认阈值 0：既有 1672 条单测零破坏。
        // 测试目录位于系统临时目录，生产策略会跳过临时根；注入放行，
        // 只验证体积门禁语义（与既有 R11.31 浅扫单测同一模式）。
        let lowLevel = ExternalVolumeShallowScanner.scan(
            volumeRoot: root,
            forbiddenPath: { _ in false })
        XCTAssertEqual(Set(lowLevel.ipswURLs.map(\.lastPathComponent)), allNames)

        // 生产阈值 10 MB：19B / 517B 假夹具全部忽略，合规大文件放行。
        let guarded = ExternalVolumeShallowScanner.scan(
            volumeRoot: root,
            minimumByteSize: FirmwareIPSWSizeGate.productionMinimumByteSize,
            forbiddenPath: { _ in false })
        XCTAssertEqual(
            guarded.ipswURLs.map(\.lastPathComponent),
            [realURL.lastPathComponent])

        // 纯尺寸过滤投影（mdfind 发现结果同一门禁，可单测）。
        let sizes: [String: UInt64] = [
            "fake-19B.ipsw": 19,
            "fake-517B.ipsw": 517,
            "UniversalMac_15.4_24E248_Restore.ipsw": 10 * 1024 * 1024 + 1,
        ]
        let filtered = FirmwareIPSWSizeGate.filtering(
            lowLevel.ipswURLs,
            minimumByteSize: FirmwareIPSWSizeGate.productionMinimumByteSize,
            fileSize: { sizes[$0.lastPathComponent] })
        XCTAssertEqual(
            filtered.map(\.lastPathComponent), [realURL.lastPathComponent])

        // 目录扫描生产阈值：索引里只出现合规大文件。
        let guardedStore = FirmwareLibraryStore(
            indexURL: sandbox.appendingPathComponent("guarded-library.json"),
            metadataLoader: Self.fixtureMetadataReader,
            ignoreSystemTemporaryRoot: false,
            minimumIPSWByteSize: FirmwareIPSWSizeGate.productionMinimumByteSize)
        let guardedResult = try await guardedStore.refresh(
            additionalDirectories: [root])
        XCTAssertEqual(
            guardedResult.entries.map(\.url.lastPathComponent),
            [realURL.lastPathComponent])
        XCTAssertEqual(guardedResult.discoveredCount, 1)

        // 未注入阈值（默认 0）：三个条目全部保留，既有测试行为不变。
        let defaultStore = makeLibraryStore(indexName: "default-library.json")
        let defaultResult = try await defaultStore.refresh(
            additionalDirectories: [root])
        XCTAssertEqual(defaultResult.entries.count, 3)
    }

    // MARK: - A3 重扫完整管线

    func testRescanPipelinePrunesThenDiscoversThenShallowScansAndReportsChineseSummary() async throws {
        let root = sandbox.appendingPathComponent("rescan", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        let keepURL = try makeIPSW(named: "keep.ipsw", in: root)
        let goneURL = try makeIPSW(named: "gone.ipsw", in: root)
        let store = makeLibraryStore(indexName: "rescan-library.json")
        _ = try await store.addDirectory(root)
        let seededCount = try await store.loadEntries().count
        XCTAssertEqual(seededCount, 2)
        try FileManager.default.removeItem(at: goneURL)

        let model = makeModel(store: store)
        let recorder = R1132ACallRecorder()
        model.firmwareRescanDiscoveryProvider = { roots in
            await recorder.append("discovery")
            await recorder.record(indexedCount: try? await store.loadEntries().count)
            await recorder.record(discoveryRootCount: roots.count)
            return []
        }
        model.firmwareRescanMountedVolumeScanProvider = {
            await recorder.append("mountedScan")
            return []
        }

        let outcome = await model.rescanFirmwareLibrary()
        XCTAssertEqual(outcome.cleanedMissingCount, 1)
        XCTAssertEqual(outcome.availableCount, 1)
        XCTAssertEqual(outcome.discoveredCandidateCount, 0)
        XCTAssertEqual(outcome.mountedVolumeCandidateCount, 0)
        let expected = "扫描完成：可用 1 个固件，已清理 1 个失效条目"
        XCTAssertEqual(outcome.summary, expected)
        XCTAssertEqual(model.lastRescanSummary, expected)
        XCTAssertFalse(model.isRescanning)
        XCTAssertEqual(
            model.firmwareLibraryEntries.map(\.url.lastPathComponent),
            ["keep.ipsw"])
        XCTAssertEqual(model.visibleFirmwareLibraryEntries.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepURL.path))

        // 顺序：先清失效（发现时索引只剩 keep），再目录发现，再浅扫。
        let events = await recorder.events()
        XCTAssertEqual(events, ["discovery", "mountedScan"])
        let indexedAtDiscovery = await recorder.indexedCountAtDiscovery()
        XCTAssertEqual(indexedAtDiscovery, 1)
        let discoveryRootCount = await recorder.discoveryRootCount()
        XCTAssertEqual(discoveryRootCount, 1)

        // 再次重扫：无失效可清理，反馈数字来自真实结果。
        let second = await model.rescanFirmwareLibrary()
        XCTAssertEqual(second.cleanedMissingCount, 0)
        XCTAssertEqual(
            second.summary,
            "扫描完成：可用 1 个固件，已清理 0 个失效条目")
        let discoveryCount = await recorder.count(of: "discovery")
        XCTAssertEqual(
            discoveryCount, 2,
            "每次手动重扫都必须真实触发目录发现")
    }

    func testRescanSingleFlightPreventsDuplicateConcurrentRuns() async throws {
        let root = sandbox.appendingPathComponent("single-flight", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        _ = try makeIPSW(named: "one.ipsw", in: root)
        let store = makeLibraryStore(indexName: "single-flight.json")
        _ = try await store.addDirectory(root)

        let model = makeModel(store: store)
        let recorder = R1132ACallRecorder()
        model.firmwareRescanDiscoveryProvider = { _ in
            await recorder.append("discovery")
            try? await Task.sleep(nanoseconds: 150_000_000)
            return []
        }
        model.firmwareRescanMountedVolumeScanProvider = {
            await recorder.append("mountedScan")
            return []
        }

        async let first = model.rescanFirmwareLibrary()
        async let second = model.rescanFirmwareLibrary()
        _ = await first
        _ = await second

        let discoveryCount = await recorder.count(of: "discovery")
        XCTAssertEqual(discoveryCount, 1, "扫描中重复点击必须被单飞守卫拒绝")
        let mountedScanCount = await recorder.count(of: "mountedScan")
        XCTAssertEqual(mountedScanCount, 1)
        XCTAssertFalse(model.isRescanning)
    }

    // MARK: - 夹具

    private static let fixtureMetadataReader:
        (URL) throws -> IPSWMetadataReadResult = { url in
            IPSWMetadataReadResult(
                validity: .valid,
                metadata: IPSWMetadata(
                    productTypes: ["Mac14,2"],
                    identities: [
                        IPSWBuildIdentity(
                            deviceClass: "j413ap",
                            boardID: 0x24,
                            chipID: 0x8132)
                    ],
                    productVersion: "14.0",
                    productBuild: "23A344"),
                error: nil,
                fileIdentity: try? IPSWMetadataReader.fileIdentity(
                    url: url, buildManifestSHA256: "fixture-manifest"),
                buildManifestSHA256: "fixture-manifest")
        }

    private func makeLibraryStore(indexName: String) -> FirmwareLibraryStore {
        FirmwareLibraryStore(
            indexURL: sandbox.appendingPathComponent(indexName),
            metadataLoader: Self.fixtureMetadataReader,
            ignoreSystemTemporaryRoot: false)
    }

    private func makeModel(store: FirmwareLibraryStore) -> RestoreWorkspaceModel {
        let outputRoot = sandbox.appendingPathComponent(
            "output", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: outputRoot, withIntermediateDirectories: true)
        return RestoreWorkspaceModel(
            capture: R1132AFakeCapture(),
            engine: nil,
            outputRoot: outputRoot,
            maximumSnapshotAge: 3,
            heartbeatPollInterval: 0.02,
            observationHeartbeat: nil,
            portKeyResolver: { _ in "test-port" },
            portDisplayNameResolver: { _ in "测试端口" },
            metadataReader: Self.fixtureMetadataReader,
            cfgutilURL: URL(fileURLWithPath: "/usr/bin/true"),
            firmwareLibrary: store,
            processLease: RestoreProcessLease(
                lockURL: sandbox.appendingPathComponent("lease.lock"),
                checkOrphanCfgutil: false))
    }

    private func makeSyntheticEntry(
        name: String,
        state: FirmwareLibraryEntryState
    ) -> FirmwareLibraryEntry {
        FirmwareLibraryEntry(
            id: UUID(),
            url: sandbox.appendingPathComponent(name),
            state: state,
            addedAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastSeenAt: Date(timeIntervalSince1970: 1_700_000_000),
            fileIdentity: nil,
            metadata: nil,
            validity: .unverified,
            errorMessage: nil,
            wholeFileSHA256: nil,
            duplicateEntryIDs: [])
    }

    @discardableResult
    private func makeIPSW(
        named name: String,
        in root: URL,
        byteCount: Int = 4_096
    ) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(repeating: 0x41, count: byteCount).write(to: url)
        return url
    }

    private func makeSparseIPSW(
        named name: String,
        in root: URL,
        byteCount: UInt64
    ) throws -> URL {
        let url = root.appendingPathComponent(name)
        guard FileManager.default.createFile(
            atPath: url.path, contents: nil) else {
            throw NSError(
                domain: "R11_31_2FirmwareCleanAndPerfTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "createFile failed"])
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: byteCount)
        try handle.close()
        return url
    }
}

private final class R1132AFakeCapture: RestoreCaptureLifecycle {
    var state: CaptureState = .idle
    var currentRawLogURL: URL?

    func start(preCaptureContext: String?, automatic: Bool) {
        state = .recording
    }

    func stop() {
        state = .finalizing
    }
}

private actor R1132ACallRecorder {
    private var recorded: [String] = []
    private var discoveryIndexedCount: Int?
    private var discoveryRoots: Int?

    func append(_ event: String) {
        recorded.append(event)
    }

    func events() -> [String] {
        recorded
    }

    func count(of event: String) -> Int {
        recorded.filter { $0 == event }.count
    }

    func record(indexedCount: Int?) {
        discoveryIndexedCount = indexedCount
    }

    func record(discoveryRootCount: Int?) {
        discoveryRoots = discoveryRootCount
    }

    func indexedCountAtDiscovery() -> Int? {
        discoveryIndexedCount
    }

    func discoveryRootCount() -> Int? {
        discoveryRoots
    }
}
