import Foundation
import XCTest
@testable import DeviceCapturePrototype
import RestoreLogEngine

/// R11.31.2 Track B：性能回归测试。
///
/// 覆盖三块确定性契约：
/// 1. 切 Tab 重复读盘幂等（`loadRestoreHistory` / `loadFirmwareLibrary`）；
/// 2. 列表懒加载与渲染期零同步系统调用（`LazyVStack` / 内存投影）；
/// 3. 主页空闲零定时器唤醒，日志预览只在「运行中 + 展开」时刷新。
@MainActor
final class R11_31_2PerformanceTests: XCTestCase {
    // MARK: - B1：首次加载 / 二次零重读

    func testLoadRestoreHistorySecondCallReusesInMemoryState() async {
        let history = CountingRestoreHistoryStore()
        let model = makeModel(historyStore: history)

        await model.loadRestoreHistory()
        let first = await history.recordReadCount
        XCTAssertEqual(first, 1, "首次加载必须读一次历史库")

        await model.loadRestoreHistory()
        let second = await history.recordReadCount
        XCTAssertEqual(
            second, 1,
            "切回 Tab 再次触发 loadRestoreHistory() 时必须复用内存态，零磁盘重读")
    }

    func testLoadRestoreHistoryFailureClearsLoadedStateForRetry() async {
        let history = CountingRestoreHistoryStore()
        await history.failNextReads(1)
        let model = makeModel(historyStore: history)

        await model.loadRestoreHistory()
        let afterFailure = await history.recordReadCount
        XCTAssertEqual(afterFailure, 1)

        await model.loadRestoreHistory()
        let afterRetry = await history.recordReadCount
        XCTAssertEqual(
            afterRetry, 2,
            "首次加载失败必须清除已加载标记，下一次 .task 仍要重试读盘")

        await model.loadRestoreHistory()
        let afterSuccess = await history.recordReadCount
        XCTAssertEqual(
            afterSuccess, 2,
            "重试成功后再次触发必须复用内存态，零重读")
    }

    func testLoadFirmwareLibraryHasIdempotentGuardAndForceParameter() throws {
        let source = try readSource(
            "Sources/DeviceCapturePrototype/RestoreWorkspaceModel.swift")
        let region = try typeRegion(
            source, startingAt: "func loadFirmwareLibrary(")
        XCTAssertTrue(
            region.contains("force"),
            "loadFirmwareLibrary 必须提供 force 参数（用户主动刷新用 force）")
        XCTAssertTrue(
            region.contains("hasLoadedFirmwareLibrary"),
            "loadFirmwareLibrary 必须有已加载幂等守卫，默认切 Tab 零重读")
    }

    func testLoadRestoreHistoryHasIdempotentGuardAndForceParameter() throws {
        let source = try readSource(
            "Sources/DeviceCapturePrototype/RestoreWorkspaceModel.swift")
        let region = try typeRegion(
            source, startingAt: "func loadRestoreHistory(")
        XCTAssertTrue(region.contains("force"))
        XCTAssertTrue(region.contains("hasLoadedRestoreHistory"))
    }

    func testFirmwareRealtimeTrackingStartIsIdempotent() throws {
        let source = try readSource(
            "Sources/DeviceCapturePrototype/RestoreWorkspaceModel.swift")
        let region = try typeRegion(
            source, startingAt: "func startFirmwareRealtimeTracking(")
        XCTAssertTrue(
            region.contains("guard !isFirmwareRealtimeTrackingActive else"),
            "重复 startFirmwareRealtimeTracking() 不得重置已有监听")
    }

    // MARK: - B2：列表懒加载与渲染期零同步系统调用

    func testFirmwareLibraryBatchPanelUsesLazyVStackAndHidesMissing() throws {
        let source = try readSource(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        let region = try typeRegion(
            source, startingAt: "struct FirmwareLibraryBatchPanel: View")
        XCTAssertTrue(
            region.contains("LazyVStack"),
            "批量管理面板列表容器必须是 LazyVStack")
        XCTAssertTrue(
            region.contains(".state != .missing"),
            "生产批量管理面板必须隐藏 .missing 条目")
    }

    func testFirmwareLibraryBatchPanelRenderHasNoSyncFilesystemProbes() throws {
        let source = try readSource(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        let region = try typeRegion(
            source, startingAt: "struct FirmwareLibraryBatchPanel: View")
        assertNoSyncFilesystemProbes(in: region, label: "FirmwareLibraryBatchPanel")
        XCTAssertFalse(
            region.contains("attributesOfItem"),
            "FirmwareLibraryBatchPanel 渲染期不得同步 attributesOfItem")
    }

    func testUI2FirmwareLibraryListRenderHasNoSyncFilesystemProbes() throws {
        let source = try readSource(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        let region = try typeRegion(
            source, startingAt: "struct UI2FirmwareLibraryList: View")
        assertNoSyncFilesystemProbes(in: region, label: "UI2FirmwareLibraryList")
        XCTAssertFalse(
            region.contains("attributesOfItem"),
            "UI2FirmwareLibraryList 渲染期不得同步 attributesOfItem")
    }

    func testPortQuickRestoreCardRenderHasNoSyncProbesOrPrewarmLookup() throws {
        let source = try readSource(
            "Sources/DeviceCapturePrototype/PortQuickRestoreCard.swift")
        let region = try typeRegion(
            source, startingAt: "struct PortQuickRestoreCard: View")
        assertNoSyncFilesystemProbes(in: region, label: "PortQuickRestoreCard")
        XCTAssertFalse(
            region.contains("record(forIPSWAt:"),
            "快捷卡渲染与排序必须改读发布的内存字段，不再调用 record(forIPSWAt:)")
    }

    func testPrewarmRecordLookupHasNoSynchronousFilesystemCalls() throws {
        let source = try readSource(
            "Sources/DeviceCapturePrototype/PrewarmBundleManager.swift")
        let region = try typeRegion(
            source, startingAt: "func record(forIPSWAt ")
        for banned in [
            "lstat(", "fileExists", "attributesOfItem", "Data(contentsOf",
        ] {
            XCTAssertFalse(
                region.contains(banned),
                "record(forIPSWAt:) 必须是 O(1) 纯内存查询，禁止 \(banned)")
        }
    }

    func testLegacyMovedMatchStaysIsolatedFromFastPath() throws {
        let source = try readSource(
            "Sources/DeviceCapturePrototype/PrewarmBundleManager.swift")
        let fastPath = try typeRegion(
            source, startingAt: "func record(forIPSWAt ")
        XCTAssertTrue(
            fastPath.contains("recordLookupIndex.record(forIPSWAt: url)"),
            "主路径必须是纯内存索引命中")
        XCTAssertTrue(
            fastPath.contains("legacyMovedMatch(forIPSWAt: url)"),
            "未命中必须回退到旧跨路径匹配，保持 moved/renamed 行为")
        let fallback = try typeRegion(
            source, startingAt: "func legacyMovedMatch(forIPSWAt ")
        XCTAssertTrue(
            fallback.contains("lstat("),
            "旧回退实现保留 lstat + 采样摘要语义")
        XCTAssertTrue(fallback.contains("sourceIPSWSampleDigest"))
    }

    func testIndexedPathLookupNeverInvokesLegacyFallback() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R11_31_2PrewarmFallback-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        let ipswURL = root.appendingPathComponent("UniversalMac_14.0.ipsw")
        let record = Self.makeRecord(ipswPath: ipswURL.path)
        try Self.writePrewarmIndex(records: [record], root: root)
        let manager = PrewarmBundleManager(
            environment: PrewarmBundleEnvironment(rootURL: root))

        XCTAssertEqual(manager.legacyMovedMatchInvocationCount, 0)
        XCTAssertEqual(manager.record(forIPSWAt: ipswURL), record)
        XCTAssertEqual(
            manager.legacyMovedMatchInvocationCount, 0,
            "已索引路径（渲染热路径）必须纯内存命中，零 lstat / 零回退")

        XCTAssertNil(manager.record(
            forIPSWAt: URL(fileURLWithPath: "/nonexistent/\(UUID()).ipsw")))
        XCTAssertEqual(
            manager.legacyMovedMatchInvocationCount, 1,
            "未命中才允许进入旧跨路径回退")
    }

    // MARK: - B3：主页空闲零定时器

    func testPortQuickRestoreCardRootHasNoUnconditionalTimer() throws {
        let source = try readSource(
            "Sources/DeviceCapturePrototype/PortQuickRestoreCard.swift")
        let region = try typeRegion(
            source, startingAt: "struct PortQuickRestoreCard: View")
        XCTAssertFalse(
            region.contains("Timer.publish"),
            "折叠/空闲状态下卡片根视图不得持有常驻 Timer.publish")
        XCTAssertFalse(
            region.contains(".onReceive(logRefresh)"),
            "日志刷新订阅必须随展开预览子视图一起创建/销毁")
    }

    func testLiveLogRefreshTimerLivesInExpandedPreviewSubview() throws {
        let source = try readSource(
            "Sources/DeviceCapturePrototype/PortQuickRestoreCard.swift")
        XCTAssertTrue(
            source.contains("struct QuickRestoreLiveLogPreview"),
            "实时日志刷新必须收进只在展开时创建的预览子视图")
        let region = try typeRegion(
            source, startingAt: "struct QuickRestoreLiveLogPreview")
        XCTAssertTrue(
            region.contains("Timer.publish"),
            "预览子视图内部才允许创建 0.8s 刷新定时器")
    }

    // MARK: - B1：force 重读与失败重试

    func testLoadRestoreHistoryForceReloadsThenReusesAgain() async {
        let history = CountingRestoreHistoryStore()
        let model = makeModel(historyStore: history)

        await model.loadRestoreHistory()
        await model.loadRestoreHistory()
        let reused = await history.recordReadCount
        XCTAssertEqual(reused, 1, "默认路径必须复用内存态")

        await model.loadRestoreHistory(force: true)
        let forced = await history.recordReadCount
        XCTAssertEqual(forced, 2, "force: true 必须真正重读历史库")

        await model.loadRestoreHistory()
        let reusedAgain = await history.recordReadCount
        XCTAssertEqual(reusedAgain, 2, "force 重读后默认路径仍复用内存态")
    }

    func testLoadFirmwareLibraryDefaultReusesMemoryAndForceRescansDisk() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R11_31_2FirmwareLibrary-\(UUID().uuidString)",
                isDirectory: true)
        let scanRoot = root.appendingPathComponent("Firmware", isDirectory: true)
        try FileManager.default.createDirectory(
            at: scanRoot, withIntermediateDirectories: true)
        let indexURL = root.appendingPathComponent("library-v1.json")
        let document: [String: Any] = [
            "schemaVersion": 1,
            "searchRoots": [scanRoot.path],
            "entries": [],
        ]
        try JSONSerialization.data(withJSONObject: document)
            .write(to: indexURL)
        try Data("ipsw-a".utf8).write(
            to: scanRoot.appendingPathComponent(
                "UniversalMac_14.0_23A344_Restore.ipsw"))

        let metadataReader: (URL) throws -> IPSWMetadataReadResult = { url in
            Self.validMetadata(for: url)
        }
        let store = FirmwareLibraryStore(
            indexURL: indexURL,
            metadataLoader: metadataReader)
        let model = makeModel(
            historyStore: CountingRestoreHistoryStore(),
            firmwareLibrary: store,
            metadataReader: metadataReader)
        model.autoScanFirmwareOnLaunch = false

        await model.loadFirmwareLibrary()
        XCTAssertEqual(model.firmwareLibraryEntries.count, 0)

        // 首次加载后磁盘上新增一份固件；默认路径必须继续复用内存态。
        try Data("ipsw-b".utf8).write(
            to: scanRoot.appendingPathComponent(
                "UniversalMac_14.1_23B100_Restore.ipsw"))
        await model.loadFirmwareLibrary()
        XCTAssertEqual(
            model.firmwareLibraryEntries.count, 0,
            "二次默认加载必须零重读，不得在 render/切 Tab 时重新扫盘")

        await model.loadFirmwareLibrary(force: true)
        XCTAssertEqual(
            model.firmwareLibraryEntries.count, 2,
            "force: true 必须走磁盘重扫并看到新增固件")
    }

    // MARK: - B2：纯内存索引同步

    func testPrewarmLookupIndexHitNeedsNoFilesystemAccess() {
        let record = Self.makeRecord(ipswPath: "/nonexistent/\(UUID()).ipsw")
        var index = PrewarmRecordLookupIndex()
        index.rebuild(records: [record], invalidatedBundleKeys: [])
        XCTAssertEqual(
            index.record(forIPSWAt: URL(fileURLWithPath: record.ipswPath)),
            record,
            "命中必须只靠内存表；源文件不存在也不做 stat/读文件")
        XCTAssertNil(
            index.record(forIPSWAt: URL(fileURLWithPath: "/other/missing.ipsw")),
            "未命中返回 nil")
    }

    func testPrewarmLookupIndexSyncsUpsertRemoveAndInvalidate() {
        let first = Self.makeRecord(ipswPath: "/tmp/\(UUID()).ipsw")
        let second = Self.makeRecord(ipswPath: "/tmp/\(UUID()).ipsw")
        var index = PrewarmRecordLookupIndex()
        index.rebuild(records: [first], invalidatedBundleKeys: [])
        index.upsert(second)
        XCTAssertEqual(
            index.record(forIPSWPath: second.ipswPath), second,
            "commit/refresh 之后新增记录必须即时可查")
        index.remove(bundleKey: first.bundleKey)
        XCTAssertNil(index.record(forIPSWPath: first.ipswPath))
        index.invalidate(bundleKey: second.bundleKey)
        XCTAssertNil(
            index.record(forIPSWPath: second.ipswPath),
            "invalidate 之后必须即时不可见，零系统调用")
        XCTAssertTrue(index.indexedIPSWPaths.isEmpty)
    }

    func testPrewarmManagerRefreshAndInvalidateKeepPublishedMemoryIndexInSync() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R11_31_2PrewarmRoot-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        let ipswURL = root.appendingPathComponent("UniversalMac_14.0.ipsw")
        let record = Self.makeRecord(ipswPath: ipswURL.path)
        try Self.writePrewarmIndex(records: [record], root: root)
        let manager = PrewarmBundleManager(
            environment: PrewarmBundleEnvironment(rootURL: root))

        XCTAssertEqual(manager.record(forIPSWAt: ipswURL), record)
        XCTAssertTrue(manager.indexedIPSWPaths.contains(
            PrewarmRecordLookupIndex.canonicalPath(for: ipswURL)))

        manager.invalidate(bundleKey: record.bundleKey, reason: "测试")
        XCTAssertNil(
            manager.record(forIPSWAt: ipswURL),
            "invalidate 后查询必须立即返回 nil")
        XCTAssertFalse(manager.indexedIPSWPaths.contains(
            PrewarmRecordLookupIndex.canonicalPath(for: ipswURL)))
    }

    func testPrewarmMutationPathsResyncMemoryIndex() throws {
        let source = try readSource(
            "Sources/DeviceCapturePrototype/PrewarmBundleManager.swift")
        for marker in [
            "func invalidate(", "func commit(", "func removeAsync(",
            "func remove(bundleKey",
        ] {
            let region = try typeRegion(source, startingAt: marker)
            // R11.31.7：变更路径统一收口到 applyRecords(...)，它在同一函数内
            // 同步 entries/totalBytes/recordLookupIndex；仍要求即时同步。
            XCTAssertTrue(
                region.contains("syncRecordLookupIndex")
                    || region.contains("recordLookupIndex.")
                    || region.contains("applyRecords("),
                "\(marker) 必须即时同步纯内存索引")
        }
    }

    // MARK: - 测试夹具数据

    private static func validMetadata(for url: URL) -> IPSWMetadataReadResult {
        IPSWMetadataReadResult(
            validity: .valid,
            metadata: IPSWMetadata(
                productTypes: ["Mac14,2"],
                identities: [],
                productVersion: "14.0",
                productBuild: "23A344"),
            error: nil,
            fileIdentity: try? IPSWMetadataReader.fileIdentity(
                url: url, buildManifestSHA256: "fixture-manifest"),
            buildManifestSHA256: "fixture-manifest")
    }

    private static func makeRecord(ipswPath: String) -> PrewarmBundleRecord {
        PrewarmBundleRecord(
            bundleKey: "pm-" + String(repeating: "a", count: 64),
            ipswPath: ipswPath,
            ipswSize: 128,
            ipswSHA256: String(repeating: "b", count: 64),
            createdAt: Date(timeIntervalSince1970: 1),
            unpackDuration: 1,
            diskBytes: 256,
            buildManifestSHA256: String(repeating: "c", count: 64))
    }

    private static func writePrewarmIndex(
        records: [PrewarmBundleRecord],
        root: URL
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(
            PerfPrewarmIndexFile(schemaVersion: 1, records: records))
        try data.write(to: root.appendingPathComponent("index.json"))
    }

    // MARK: - 夹具

    /// 只读源码契约，防止渲染期同步系统调用/空闲定时器回归。
    private func assertNoSyncFilesystemProbes(
        in region: String,
        label: String
    ) {
        for banned in [
            "FileManager.default.fileExists", "lstat(",
            "attributesOfItem", "record(forIPSWAt:",
        ] {
            XCTAssertFalse(
                region.contains(banned),
                "\(label) 渲染期不得出现同步系统调用 \(banned)")
        }
    }

    private func readSource(_ relativePath: String) throws -> String {
        let appRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(
            contentsOf: appRoot.appendingPathComponent(relativePath),
            encoding: .utf8)
    }

    /// 取一个声明区域：从 marker 起，到下一个行首 `}`（顶层类型/函数的收尾）。
    private func typeRegion(
        _ source: String,
        startingAt marker: String
    ) throws -> String {
        guard let start = source.range(of: marker) else {
            throw RegionError.missing(marker)
        }
        let tail = source[start.lowerBound...]
        // 顶层类型用行首 `}` 收尾；成员函数用 4 空格缩进 `}` 收尾。
        let terminator = marker.hasPrefix("struct ") ? "\n}\n" : "\n    }\n"
        guard let end = tail.range(of: terminator) else {
            return String(tail)
        }
        return String(tail[..<end.upperBound])
    }

    private enum RegionError: Error {
        case missing(String)
    }

    private func makeModel(
        historyStore: any RestoreHistoryStoring,
        firmwareLibrary: FirmwareLibraryStore? = nil,
        metadataReader: ((URL) throws -> IPSWMetadataReadResult)? = nil
    ) -> RestoreWorkspaceModel {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R11_31_2PerformanceTests-\(UUID().uuidString)",
                isDirectory: true)
        try? FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        return RestoreWorkspaceModel(
            capture: PerfFakeCapture(),
            outputRoot: root,
            heartbeatPollInterval: 0.005,
            metadataReader: metadataReader ?? { _ in
                IPSWMetadataReadResult(
                    validity: .invalid,
                    metadata: nil,
                    error: "not needed")
            },
            cfgutilURL: URL(fileURLWithPath: "/usr/bin/true"),
            firmwareLibrary: firmwareLibrary ?? FirmwareLibraryStore(
                indexURL: root.appendingPathComponent("library-v1.json")),
            historyStore: historyStore,
            processLease: RestoreProcessLease(
                lockURL: root.appendingPathComponent("lease.lock"),
                checkOrphanCfgutil: false))
    }
}

// MARK: - 可计数历史库探针

private actor CountingRestoreHistoryStore: RestoreHistoryStoring {
    private(set) var recordReadCount = 0
    private var remainingFailures = 0

    func failNextReads(_ count: Int) {
        remainingFailures = count
    }

    func records() async throws -> [RestoreHistoryRecord] {
        recordReadCount += 1
        if remainingFailures > 0 {
            remainingFailures -= 1
            throw NSError(
                domain: "R11_31_2PerformanceTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "注入的读取失败"])
        }
        return []
    }

    func upsert(_ record: RestoreHistoryRecord) async throws {}

    func updateRLMFinalization(
        attemptID: UUID,
        finalizedAt: RestoreLifecycleTimePoint?,
        drainDurationSeconds: TimeInterval?,
        disposition: RestoreRLMFinalizationDisposition?,
        reason: String?
    ) async throws {}

    func statistics(
        modelFamilyKey: ModelFamilyKey?,
        productBuild: String?
    ) async throws -> RestoreHistoryStatistics {
        .empty
    }

    func firmwareUsageRecords() async throws -> [FirmwareUsageRecord] {
        []
    }
}

private final class PerfFakeCapture: RestoreCaptureLifecycle {
    var state: CaptureState = .idle
    var currentRawLogURL: URL?
    func start(preCaptureContext: String?, automatic: Bool) {}
    func stop() {}
}

private struct PerfPrewarmIndexFile: Codable {
    var schemaVersion: Int
    var records: [PrewarmBundleRecord]
}
