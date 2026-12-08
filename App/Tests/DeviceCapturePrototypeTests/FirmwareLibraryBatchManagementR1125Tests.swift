import Foundation
import RestoreLogEngine
import XCTest
@testable import DeviceCapturePrototype

/// R11.25-2：固件库展示增强（纯投影）与多选批量管理（串行预热 / 只删缓存释放 /
/// 系统废纸篓）。
///
/// 全部离线执行：临时目录 + 注入的预热服务/废纸篓原语；不接触真机、不触发任何
/// Reboot/DFU/Restore 指令、不写用户真实预热缓存与废纸篓。
@MainActor
final class FirmwareLibraryBatchManagementR1125Tests: XCTestCase {
    private var sandbox: URL!

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "r1125-firmware-batch-\(UUID().uuidString)",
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

    // MARK: - 行投影

    func testRowPresentationProjectsSizeDirectoryPrewarmAndLocationBadges() {
        let model = makeEmptyModel()
        let service = FirmwareBatchFakePrewarmService()
        model.firmwareBatchPrewarmService = service

        let sizeBytes: Int64 = 15_400_000_000
        let available = makeEntry(sizeBytes: sizeBytes)
        let presentation = model.firmwareLibraryRowPresentation(
            for: available)
        XCTAssertEqual(presentation.entryID, available.id)
        XCTAssertTrue(
            presentation.title.contains(available.url.lastPathComponent))
        XCTAssertTrue(presentation.title.contains("macOS 15.4"))
        XCTAssertTrue(presentation.title.contains("24E248"))
        XCTAssertEqual(presentation.ipswSizeText, "15.4 GB")
        XCTAssertEqual(
            presentation.directoryPath,
            available.url.deletingLastPathComponent().path)
        XCTAssertEqual(presentation.prewarmStatusText, "未预热")
        XCTAssertEqual(presentation.locationBadge, "可用")

        // 已预热 · 缓存体积
        let prewarmed = makeEntry(
            name: "UniversalMac_15.4_24E248_Prewarmed.ipsw")
        service.recordsByPath[prewarmed.url.path] = makePrewarmRecord(
            ipswURL: prewarmed.url,
            diskBytes: 19_800_000_000)
        let prewarmedPresentation = model.firmwareLibraryRowPresentation(
            for: prewarmed)
        XCTAssertEqual(
            prewarmedPresentation.prewarmStatusText,
            "已预热 · 19.8 GB")

        // 预热中 42%
        let active = makeEntry(
            name: "UniversalMac_15.4_24E248_Active.ipsw")
        service.activePrewarmPath = active.url.path
        service.activePrewarmFraction = 0.42
        XCTAssertEqual(
            model.firmwareLibraryRowPresentation(for: active)
                .prewarmStatusText,
            "预热中 42%")
        service.activePrewarmPath = nil

        // 排队中
        let queued = makeEntry(
            name: "UniversalMac_15.4_24E248_Queued.ipsw")
        service.queuedPrewarmPaths = [queued.url.path]
        XCTAssertEqual(
            model.firmwareLibraryRowPresentation(for: queued)
                .prewarmStatusText,
            "排队中")
        service.queuedPrewarmPaths = []

        // 位置徽章
        let missing = makeEntry(
            name: "UniversalMac_15.4_24E248_Missing.ipsw",
            state: .missing)
        XCTAssertEqual(
            model.firmwareLibraryRowPresentation(for: missing)
                .locationBadge,
            "离线·已移动")
        let ambiguous = makeEntry(
            name: "UniversalMac_15.4_24E248_Ambiguous.ipsw",
            state: .ambiguous)
        XCTAssertEqual(
            model.firmwareLibraryRowPresentation(for: ambiguous)
                .locationBadge,
            "待确认多副本")
        let cloud = makeEntry(
            name: "UniversalMac_15.4_24E248_Cloud.ipsw",
            accessState: .cloudNotDownloaded)
        XCTAssertEqual(
            model.firmwareLibraryRowPresentation(for: cloud)
                .locationBadge,
            "iCloud 未下载")
        let unreadable = makeEntry(
            name: "UniversalMac_15.4_24E248_Unreadable.ipsw",
            accessState: .unreadable)
        XCTAssertEqual(
            model.firmwareLibraryRowPresentation(for: unreadable)
                .locationBadge,
            "不可读")
    }

    func testNoDeviceLibraryIsFullyManageableWithoutSelection() async throws {
        let libraryRoot = try makeLibraryRoot()
        _ = try makeIPSWFile(
            named: "UniversalMac_15.4_24E248_Restore.ipsw",
            in: libraryRoot)
        _ = try makeIPSWFile(
            named: "UniversalMac_15.5_24F74_Restore.ipsw",
            in: libraryRoot)
        let store = makeLibraryStore()
        _ = try await store.addDirectory(libraryRoot)
        let model = makeModel(store: store, engine: FirmwareBatchFakeEngine())

        await model.refreshFirmwareLibrary()

        XCTAssertNil(model.selectedTarget)
        XCTAssertTrue(model.availableTargets.isEmpty)
        XCTAssertEqual(model.firmwareLibraryEntries.count, 2)
        XCTAssertTrue(model.isFirmwareBatchMutationAllowed)
        for entry in model.firmwareLibraryEntries {
            let presentation = model.firmwareLibraryRowPresentation(for: entry)
            XCTAssertEqual(presentation.locationBadge, "可用")
            XCTAssertFalse(presentation.ipswSizeText.isEmpty)
            XCTAssertFalse(presentation.directoryPath.isEmpty)
        }
    }

    // MARK: - 批量预热（串行）

    func testBatchPrewarmEnqueuesSeriallyAndSkipsUnsuitableEntries() async throws {
        let previousForceOfficial = UserDefaults.standard.object(
            forKey: "ui.forceOfficialCfgutilOnly")
        UserDefaults.standard.set(false, forKey: "ui.forceOfficialCfgutilOnly")
        defer {
            if let previousForceOfficial {
                UserDefaults.standard.set(
                    previousForceOfficial,
                    forKey: "ui.forceOfficialCfgutilOnly")
            } else {
                UserDefaults.standard.removeObject(
                    forKey: "ui.forceOfficialCfgutilOnly")
            }
        }

        let libraryRoot = try makeLibraryRoot()
        let first = try makeIPSWFile(
            named: "UniversalMac_15.4_24E248_Restore.ipsw",
            in: libraryRoot)
        let ineligible = try makeIPSWFile(
            named: "UniversalMac_15.5_24F74_Restore.ipsw",
            in: libraryRoot)
        let third = try makeIPSWFile(
            named: "UniversalMac_15.6_24G84_Restore.ipsw",
            in: libraryRoot)
        let store = makeLibraryStore()
        _ = try await store.addDirectory(libraryRoot)
        let model = makeModel(store: store, engine: FirmwareBatchFakeEngine())
        await model.refreshFirmwareLibrary()

        let service = FirmwareBatchFakePrewarmService()
        service.ineligiblePaths = [ineligible.standardizedFileURL.path]
        model.firmwareBatchPrewarmService = service

        let entryByPath = Dictionary(
            uniqueKeysWithValues: model.firmwareLibraryEntries.map {
                ($0.url.standardizedFileURL.path, $0)
            })
        let orderedIDs = [
            try XCTUnwrap(entryByPath[third.standardizedFileURL.path]).id,
            try XCTUnwrap(entryByPath[first.standardizedFileURL.path]).id,
            try XCTUnwrap(entryByPath[ineligible.standardizedFileURL.path]).id,
            UUID(),
        ]

        let result = await model.batchEnqueuePrewarm(entryIDs: orderedIDs)

        XCTAssertEqual(result.queued, 2)
        XCTAssertEqual(result.skipped, 2)
        // 串行：按传入顺序逐个入队，绝不并发。
        XCTAssertEqual(
            service.enqueuedURLs.map { $0.standardizedFileURL.path },
            [third.standardizedFileURL.path, first.standardizedFileURL.path])
        XCTAssertTrue(service.queuedPrewarmPaths.count == 2)
    }

    func testBatchMutationsAreDisabledDuringRestoreTask() async throws {
        let libraryRoot = try makeLibraryRoot()
        let ipsw = try makeIPSWFile(
            named: "UniversalMac_15.4_24E248_Restore.ipsw",
            in: libraryRoot)
        let store = makeLibraryStore()
        _ = try await store.addDirectory(libraryRoot)
        let engine = FirmwareBatchFakeEngine()
        let model = makeModel(store: store, engine: engine)
        await model.refreshFirmwareLibrary()
        let entry = try XCTUnwrap(model.firmwareLibraryEntries.first)
        XCTAssertTrue(model.isFirmwareBatchMutationAllowed)

        engine.isRunning = true
        defer { engine.isRunning = false }
        XCTAssertFalse(model.isFirmwareBatchMutationAllowed)

        let service = FirmwareBatchFakePrewarmService()
        model.firmwareBatchPrewarmService = service
        let prewarm = await model.batchEnqueuePrewarm(entryIDs: [entry.id])
        XCTAssertEqual(prewarm.queued, 0)
        XCTAssertTrue(service.enqueuedURLs.isEmpty)
        let release = await model.batchReleasePrewarm(entryIDs: [entry.id])
        XCTAssertEqual(release.released, 0)
        XCTAssertEqual(release.freedBytes, 0)

        do {
            _ = try await model.batchTrash(entryIDs: [entry.id])
            XCTFail("刷机进行中必须拒绝批量废纸篓")
        } catch {
            XCTAssertEqual(
                error as? FirmwareBatchMutationError,
                .restoreInProgress)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ipsw.path))
    }

    // MARK: - 批量释放（只删预热缓存）

    func testBatchReleaseRemovesOnlyPrewarmCacheAndKeepsOriginalIPSW() async throws {
        let libraryRoot = try makeLibraryRoot()
        let ipswURL = try makeFixtureIPSW(
            named: "UniversalMac_26.0_26A428_Restore.ipsw",
            in: libraryRoot)
        let store = makeLibraryStore()
        _ = try await store.addDirectory(libraryRoot)
        let model = makeModel(store: store, engine: FirmwareBatchFakeEngine())
        await model.refreshFirmwareLibrary()
        let entry = try XCTUnwrap(
            model.firmwareLibraryEntries.first {
                $0.url.standardizedFileURL.path
                    == ipswURL.standardizedFileURL.path
            })

        let prewarmRoot = sandbox.appendingPathComponent(
            "prewarm-root",
            isDirectory: true)
        let manager = makePrewarmManager(root: prewarmRoot)
        let prewarmOutcome = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmOutcome)
        let originalData = try Data(contentsOf: ipswURL)
        model.firmwareBatchPrewarmService = manager
        XCTAssertEqual(
            model.firmwareLibraryRowPresentation(for: entry)
                .prewarmStatusText,
            "已预热 · " + ByteCountFormatter.string(
                fromByteCount: record.diskBytes,
                countStyle: .file))

        let result = await model.batchReleasePrewarm(entryIDs: [entry.id])

        XCTAssertEqual(result.released, 1)
        XCTAssertEqual(result.freedBytes, record.diskBytes)
        XCTAssertNil(manager.record(forIPSWAt: ipswURL))
        XCTAssertTrue(manager.entries.isEmpty)
        // 原 IPSW 必须原样保留。
        XCTAssertTrue(FileManager.default.fileExists(atPath: ipswURL.path))
        XCTAssertEqual(try Data(contentsOf: ipswURL), originalData)
    }

    // MARK: - 批量废纸篓

    func testBatchTrashMovesRealFilesToTrashAndClearsDanglingSelection() async throws {
        let libraryRoot = try makeLibraryRoot()
        let firstURL = try makeIPSWFile(
            named: "UniversalMac_15.4_24E248_Restore.ipsw",
            in: libraryRoot,
            byteCount: 4_096)
        let secondURL = try makeIPSWFile(
            named: "UniversalMac_15.5_24F74_Restore.ipsw",
            in: libraryRoot,
            byteCount: 8_192)
        let store = makeLibraryStore()
        _ = try await store.addDirectory(libraryRoot)
        let model = makeModel(store: store, engine: FirmwareBatchFakeEngine())
        await model.refreshFirmwareLibrary()
        XCTAssertEqual(model.firmwareLibraryEntries.count, 2)

        let firstEntry = try XCTUnwrap(
            model.firmwareLibraryEntries.first {
                $0.url.standardizedFileURL.path
                    == firstURL.standardizedFileURL.path
            })
        model.selectFirmwareFromLibrary(id: firstEntry.id)
        XCTAssertEqual(model.firmwareLibraryEntryID, firstEntry.id)

        let trashDirectory = sandbox.appendingPathComponent(
            "injected-trash",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: trashDirectory,
            withIntermediateDirectories: true)
        model.firmwareBatchTrashOperation = { url in
            try FileManager.default.moveItem(
                at: url,
                to: trashDirectory.appendingPathComponent(
                    url.lastPathComponent))
        }

        let ids = model.firmwareLibraryEntries.map(\.id)
        let result = try await model.batchTrash(entryIDs: ids)

        XCTAssertEqual(result.trashed, 2)
        XCTAssertEqual(result.bytes, 4_096 + 8_192)
        XCTAssertTrue(model.firmwareLibraryEntries.isEmpty)
        // 悬空选中必须清空。
        XCTAssertNil(model.firmwareLibraryEntryID)
        XCTAssertNil(model.firmwareURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondURL.path))
        let trashed = try FileManager.default.contentsOfDirectory(
            atPath: trashDirectory.path)
        XCTAssertEqual(trashed.count, 2)
    }

    func testBatchTrashThrowsWhenRestoreStartsMidFlightGuard() async throws {
        // 仅验证门禁语义：isFirmwareBatchMutationAllowed == !isRestoreTaskActive。
        let libraryRoot = try makeLibraryRoot()
        let ipsw = try makeIPSWFile(
            named: "UniversalMac_15.4_24E248_Restore.ipsw",
            in: libraryRoot)
        let store = makeLibraryStore()
        _ = try await store.addDirectory(libraryRoot)
        let engine = FirmwareBatchFakeEngine()
        let model = makeModel(store: store, engine: engine)
        await model.refreshFirmwareLibrary()
        let entry = try XCTUnwrap(model.firmwareLibraryEntries.first)
        engine.isRunning = true
        defer { engine.isRunning = false }

        do {
            _ = try await model.batchTrash(entryIDs: [entry.id])
            XCTFail("刷机中批量废纸篓必须抛错")
        } catch {
            XCTAssertEqual(
                error as? FirmwareBatchMutationError,
                .restoreInProgress)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ipsw.path))
    }

    // MARK: - 接线结构

    func testRealtimeTrackingAndBatchManagementAreWiredInSource() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sources = repositoryRoot.appendingPathComponent(
            "Sources/DeviceCapturePrototype",
            isDirectory: true)
        let view = try String(
            contentsOf: sources.appendingPathComponent(
                "FirmwareRestoreWorkspaceView.swift"),
            encoding: .utf8)
        let model = try String(
            contentsOf: sources.appendingPathComponent(
                "RestoreWorkspaceModel.swift"),
            encoding: .utf8)

        // 契约 B：4 个类型 + 4 个模型方法逐字存在。
        XCTAssertTrue(model.contains("struct FirmwareLibraryRowPresentation"))
        XCTAssertTrue(model.contains("struct FirmwareBatchPrewarmResult"))
        XCTAssertTrue(model.contains("struct FirmwareBatchReleaseResult"))
        XCTAssertTrue(model.contains("struct FirmwareBatchTrashResult"))
        XCTAssertTrue(model.contains(
            "func firmwareLibraryRowPresentation("))
        XCTAssertTrue(model.contains("func batchEnqueuePrewarm("))
        XCTAssertTrue(model.contains("async -> FirmwareBatchPrewarmResult"))
        XCTAssertTrue(model.contains("func batchReleasePrewarm("))
        XCTAssertTrue(model.contains("async -> FirmwareBatchReleaseResult"))
        XCTAssertTrue(model.contains("func batchTrash(entryIDs: [UUID]) async throws"))
        XCTAssertTrue(model.contains("FirmwareBatchTrashResult"))
        XCTAssertTrue(model.contains(
            "var isFirmwareBatchMutationAllowed: Bool { !isRestoreTaskActive }"))

        // 实时追踪接线：pause/resume + 前台 stat 自愈 + 防抖回调。
        XCTAssertTrue(model.contains("class FirmwareRealtimeMonitor")
            || model.contains("private lazy var firmwareRealtimeMonitor"))
        XCTAssertTrue(model.contains("firmwareRealtimeMonitor.pause()"))
        XCTAssertTrue(model.contains("firmwareRealtimeMonitor.resume()"))
        XCTAssertTrue(model.contains("quickVerifyIndexedPaths("))
        XCTAssertTrue(model.contains(
            "func startFirmwareRealtimeTracking()"))
        XCTAssertTrue(view.contains(
            "restore.startFirmwareRealtimeTracking()"))
        XCTAssertTrue(view.contains(
            "restore.syncFirmwareRealtimeTrackingForTaskState()"))

        // 批量操作硬要求：串行入队、只删缓存、系统废纸篓。
        XCTAssertTrue(model.contains("service.enqueuePrewarm(ipswURL: entry.url)"))
        XCTAssertTrue(model.contains(
            "service.removeAsync(bundleKey: record.bundleKey)"))
        XCTAssertTrue(model.contains("trashItem(at:"))
        XCTAssertTrue(model.contains("syncFirmwareRealtimeTrackingForTaskState()"))

        // 无设备固件库面板：多选工具条 + 二次确认 + 刷机中禁用。
        XCTAssertTrue(view.contains("struct FirmwareLibraryBatchPanel"))
        XCTAssertTrue(view.contains("FirmwareLibraryBatchPanel("))
        XCTAssertTrue(view.contains("r11-25-firmware-batch-prewarm"))
        XCTAssertTrue(view.contains("r11-25-firmware-batch-release"))
        XCTAssertTrue(view.contains("r11-25-firmware-batch-trash"))
        XCTAssertTrue(view.contains("confirmationDialog("))
        XCTAssertTrue(view.contains("isFirmwareBatchMutationAllowed"))
        XCTAssertTrue(view.contains("r11-25-firmware-library-panel"))
    }

    // MARK: - 夹具

    private func makeEmptyModel() -> RestoreWorkspaceModel {
        let engine = FirmwareBatchFakeEngine()
        return makeModel(store: makeLibraryStore(), engine: engine)
    }

    private func makeModel(
        store: FirmwareLibraryStore,
        engine: FirmwareBatchFakeEngine
    ) -> RestoreWorkspaceModel {
        let outputRoot = sandbox.appendingPathComponent(
            "output",
            isDirectory: true)
        try? FileManager.default.createDirectory(
            at: outputRoot,
            withIntermediateDirectories: true)
        return RestoreWorkspaceModel(
            capture: FirmwareBatchFakeCapture(),
            engine: engine,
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

    private func makeLibraryStore() -> FirmwareLibraryStore {
        FirmwareLibraryStore(
            indexURL: sandbox.appendingPathComponent("library.json"),
            metadataLoader: Self.fixtureMetadataReader,
            ignoreSystemTemporaryRoot: false)
    }

    private func makeLibraryRoot() throws -> URL {
        let root = sandbox.appendingPathComponent(
            "library",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true)
        return root
    }

    @discardableResult
    private func makeIPSWFile(
        named name: String,
        in directory: URL,
        byteCount: Int = 2_048
    ) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(repeating: 0xA5, count: byteCount).write(to: url)
        return url
    }

    private func makeEntry(
        name: String = "UniversalMac_15.4_24E248_Restore.ipsw",
        sizeBytes: Int64 = 15_400_000_000,
        state: FirmwareLibraryEntryState = .available,
        accessState: FirmwareLibraryAccessState? = nil,
        version: String? = "15.4",
        build: String? = "24E248",
        validity: IPSWFileValidity = .valid,
        id: UUID = UUID()
    ) -> FirmwareLibraryEntry {
        let url = sandbox.appendingPathComponent(name)
        let identity = IPSWFileIdentity(
            canonicalRealpath: url.path,
            dev: 1,
            ino: 2,
            sizeBytes: UInt64(max(0, sizeBytes)),
            mtimeNs: 0,
            ctimeNs: 0,
            buildManifestSHA256: "fixture-manifest")
        return FirmwareLibraryEntry(
            id: id,
            url: url,
            state: state,
            addedAt: Date(timeIntervalSince1970: 1),
            lastSeenAt: Date(timeIntervalSince1970: 2),
            fileIdentity: identity,
            metadata: IPSWMetadata(
                productTypes: ["Mac14,2"],
                identities: [
                    IPSWBuildIdentity(
                        deviceClass: "j413ap",
                        boardID: 0x24,
                        chipID: 0x8132)
                ],
                productVersion: version,
                productBuild: build),
            validity: validity,
            errorMessage: nil,
            wholeFileSHA256: nil,
            duplicateEntryIDs: [],
            accessState: accessState)
    }

    private func makePrewarmRecord(
        ipswURL: URL,
        bundleKey: String = "pm-r1125fixture000000000000",
        diskBytes: Int64
    ) -> PrewarmBundleRecord {
        PrewarmBundleRecord(
            bundleKey: bundleKey,
            ipswPath: ipswURL.standardizedFileURL.path,
            ipswSize: 15_400_000_000,
            ipswSHA256: String(repeating: "a", count: 64),
            createdAt: Date(timeIntervalSince1970: 1),
            unpackDuration: 1,
            diskBytes: diskBytes,
            buildManifestSHA256: String(repeating: "b", count: 64))
    }

    private func makePrewarmManager(root: URL) -> PrewarmBundleManager {
        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        return PrewarmBundleManager(environment: environment)
    }

    /// 与 R10 预热测试一致的极小 IPSW（zip）夹具：BuildManifest.plist +
    /// 核心镜像基线 + Bootability 结构，足以让真实 `PrewarmBundleManager`
    /// 完成解包、清单与索引，不依赖任何真实固件。
    private func makeFixtureIPSW(
        named name: String,
        in directory: URL
    ) throws -> URL {
        let sourceDirectory = sandbox.appendingPathComponent(
            "fixture-src-\(UUID().uuidString)",
            isDirectory: true)
        let payloadDirectory = sourceDirectory.appendingPathComponent(
            "Payload",
            isDirectory: true)
        let firmwareDirectory = sourceDirectory.appendingPathComponent(
            "Firmware",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: payloadDirectory,
            withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: firmwareDirectory,
            withIntermediateDirectories: true)
        try Data(
            """
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict><key>ProductVersion</key><string>26.0</string><key>BuildIdentities</key><array><dict><key>Manifest</key><dict><key>CoreDMG</key><dict><key>Info</key><dict><key>Path</key><string>Payload/Core.dmg</string></dict></dict></dict></dict></array></dict></plist>
            """.utf8
        ).write(
            to: sourceDirectory.appendingPathComponent(
                "BuildManifest.plist"))
        try Data(repeating: 0xA5, count: 64 * 1024).write(
            to: payloadDirectory.appendingPathComponent("Core.dmg"))
        try Data("iboot".utf8).write(
            to: firmwareDirectory.appendingPathComponent("iBoot"))
        let bootability = sourceDirectory.appendingPathComponent(
            "BootabilityBundle/Restore",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: bootability.appendingPathComponent(
                "Bootability/BootabilityBrain.framework",
                isDirectory: true),
            withIntermediateDirectories: true)
        try Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>RestoreBehavior</key><string>Erase</string></dict></plist>
        """.utf8).write(
            to: bootability.appendingPathComponent("Restore.plist"))
        let archive = directory.appendingPathComponent(name)
        try Self.runDitto([
            "-c", "-k", sourceDirectory.path, archive.path,
        ])
        return archive
    }

    private static func runDitto(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        let errorPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(
                data: errorPipe.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8) ?? ""
            throw NSError(
                domain: "FirmwareLibraryBatchManagementR1125Tests.ditto",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    nonisolated private static func fixtureMetadataReader(
        _ url: URL
    ) throws -> IPSWMetadataReadResult {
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
                productVersion: "15.4",
                productBuild: "24E248"),
            error: nil,
            fileIdentity: try? IPSWMetadataReader.fileIdentity(
                url: url,
                buildManifestSHA256: "fixture-manifest"),
            buildManifestSHA256: "fixture-manifest")
    }
}

// MARK: - 假实现

@MainActor
private final class FirmwareBatchFakePrewarmService:
    FirmwareBatchPrewarmServicing {
    var recordsByPath: [String: PrewarmBundleRecord] = [:]
    var ineligiblePaths: Set<String> = []
    var activePrewarmPath: String?
    var activePrewarmFraction: Double = 0
    var queuedPrewarmPaths: [String] = []
    private(set) var enqueuedURLs: [URL] = []
    private(set) var releasedBundleKeys: [String] = []
    var removeResults: [String: Bool] = [:]

    func prewarmEligibility(
        for ipswURL: URL
    ) -> PrewarmBundleManager.PrewarmEligibility {
        ineligiblePaths.contains(ipswURL.standardizedFileURL.path)
            ? .notUniversalMacIPSW
            : .eligible
    }

    @discardableResult
    func enqueuePrewarm(ipswURL: URL) -> PrewarmEnqueueDecision {
        enqueuedURLs.append(ipswURL)
        queuedPrewarmPaths.append(ipswURL.standardizedFileURL.path)
        return .queued
    }

    func record(forIPSWAt url: URL) -> PrewarmBundleRecord? {
        recordsByPath[url.standardizedFileURL.path]
    }

    func removeAsync(bundleKey: String) async -> Bool {
        releasedBundleKeys.append(bundleKey)
        return removeResults[bundleKey] ?? true
    }
}

@MainActor
private final class FirmwareBatchFakeEngine: RestoreEngineRunning {
    var isRunning = false
    var cancellationGraceExpired = false

    func run(
        request: CfgutilRestoreRequest,
        launchPermitted: @escaping @MainActor () -> Bool,
        onUpdate: (@MainActor (RestoreOutputSnapshot) -> Void)?
    ) async -> CfgutilRestoreRunResult {
        CfgutilRestoreRunResult(
            outcome: .canceled,
            exitCode: nil,
            stdoutURL: nil,
            stderrURL: nil,
            stdoutSHA256: "",
            stderrSHA256: "",
            tailComplete: false,
            cancellationRequested: true,
            forcedKill: false,
            snapshot: RestoreOutputSnapshot())
    }

    func cancel() {}
    func forceKill() {}
}

@MainActor
private final class FirmwareBatchFakeCapture: RestoreCaptureLifecycle {
    var state: CaptureState = .idle
    var currentRawLogURL: URL?

    func start(preCaptureContext: String?, automatic: Bool) {
        state = .recording
    }

    func stop() {
        state = .finalizing
    }
}
