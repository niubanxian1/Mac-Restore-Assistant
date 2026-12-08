import XCTest
@testable import DeviceCapturePrototype
import Foundation

/// R11.31.3B 固件安全回归：
/// - P1-1 外置目录监听泄漏 O_EVTONLY（手动添加 + 重启恢复两条入口）
/// - P1-2 生产装配入口启用 10 MiB 门禁与指纹缓存 loader
/// - P1-3 UNKNOWN 事务目录读取失败 fail-closed
@MainActor
final class R11_31_3FirmwareSafetyTests: XCTestCase {

    // MARK: - Helpers

    /// `/Users/Shared` 下的独立临时目录：系统临时目录（/var/folders）被
    /// `isForbiddenFirmwareDiscoveryPath` 视为禁扫根，无法用于发现路径测试。
    private func makeBase() throws -> URL {
        let parent = URL(
            fileURLWithPath: "/Users/Shared/MRA_R11313_3_TEST_SCRATCH",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: parent, withIntermediateDirectories: true)
        let base = parent.appendingPathComponent(
            "R11313-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: true)
        return base
    }

    private func remove(_ base: URL) {
        try? FileManager.default.removeItem(at: base)
        let parent = base.deletingLastPathComponent()
        if let remaining = try? FileManager.default.contentsOfDirectory(
            atPath: parent.path), remaining.isEmpty {
            try? FileManager.default.removeItem(at: parent)
        }
    }

    private func writeIPSW(
        _ url: URL,
        byteCount: Int
    ) throws {
        let data = Data(repeating: 0x41, count: byteCount)
        try data.write(to: url)
    }

    nonisolated private static func fakeMetadataResult(
        for url: URL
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
                productVersion: "15.0",
                productBuild: "T11313"),
            error: nil,
            fileIdentity: try IPSWMetadataReader.fileIdentity(
                url: url,
                buildManifestSHA256: "r11313-test"),
            buildManifestSHA256: "r11313-test")
    }

    /// 注入卷身份：`externalMarker` 前缀（真实临时目录）伪装成外置卷，其余
    /// 路径使用根卷身份。既覆盖「注入属性」又保证本地目录不被误杀。
    nonisolated private static func injectedVolumeIdentity(
        externalMarker: String
    ) -> FirmwareWatchVolumePolicy.IdentityProvider {
        let marker = URL(fileURLWithPath: externalMarker)
            .resolvingSymlinksInPath().standardizedFileURL.path
        return { url in
            let path = url.resolvingSymlinksInPath()
                .standardizedFileURL.path
            if path == marker || path.hasPrefix(marker + "/") {
                return FirmwareWatchVolumeIdentity(
                    isRootFileSystem: false,
                    isRemovable: true,
                    isInternal: false,
                    isEjectable: true,
                    mountPoint: URL(
                        fileURLWithPath: "/Volumes/ExternalDisk",
                        isDirectory: true))
            }
            return FirmwareWatchVolumeIdentity(
                isRootFileSystem: true,
                isRemovable: false,
                isInternal: true,
                isEjectable: false,
                mountPoint: URL(fileURLWithPath: "/", isDirectory: true))
        }
    }

    // MARK: - P1-1 手动添加外置目录泄漏 O_EVTONLY

    func testManualExternalSubdirectoryRegistersNoWatcherOrDescriptor() throws {
        let base = try makeBase()
        defer { remove(base) }
        let externalRoot = base.appendingPathComponent(
            "ExternalDisk", isDirectory: true)
        let externalSubdirectory = externalRoot.appendingPathComponent(
            "Firmware/Sub", isDirectory: true)
        let localRoot = base.appendingPathComponent(
            "LocalFirmware", isDirectory: true)
        try FileManager.default.createDirectory(
            at: externalSubdirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: localRoot, withIntermediateDirectories: true)

        let watcher = FirmwareDirectoryWatcher(
            volumeIdentityProvider: Self.injectedVolumeIdentity(
                externalMarker: externalRoot.path))
        defer { watcher.stop() }

        // 手动添加外置目录的子目录：绝不注册 O_EVTONLY。
        watcher.update(roots: [externalSubdirectory])
        XCTAssertEqual(
            watcher.watchedDirectories.count, 0,
            "手动添加的外置子目录不得进入 DispatchSource 监听")
        XCTAssertEqual(
            watcher.liveDescriptorCount, 0,
            "外置路径不得持有任何 O_EVTONLY 描述符")

        // 外置根目录本身同样被排除。
        watcher.update(roots: [externalRoot])
        XCTAssertEqual(watcher.watchedDirectories.count, 0)
        XCTAssertEqual(watcher.liveDescriptorCount, 0)
    }

    func testLocalDirectoryIsNotKilledByExternalVolumeFilter() throws {
        let base = try makeBase()
        defer { remove(base) }
        let localRoot = base.appendingPathComponent(
            "LocalFirmware", isDirectory: true)
        try FileManager.default.createDirectory(
            at: localRoot, withIntermediateDirectories: true)

        let watcher = FirmwareDirectoryWatcher(
            volumeIdentityProvider: Self.injectedVolumeIdentity(
                externalMarker: base.appendingPathComponent(
                    "NowhereExternal").path))
        defer { watcher.stop() }

        watcher.update(roots: [localRoot])
        let expected = localRoot.resolvingSymlinksInPath()
            .standardizedFileURL.path
        XCTAssertEqual(watcher.watchedDirectories.map(\.path), [expected])
        XCTAssertEqual(watcher.liveDescriptorCount, 1)

        // `/Users/Shared` 这类本地目录（生产根卷）绝不能被卷身份过滤误杀。
        XCTAssertFalse(FirmwareWatchVolumePolicy.isExternalVolumePath(
            URL(fileURLWithPath: "/Users/Shared", isDirectory: true),
            identityProvider: FirmwareWatchVolumePolicy
                .productionIdentityProvider))
    }

    func testRestartRestoredExternalIndexRootsAreNeverWatched() throws {
        let base = try makeBase()
        defer { remove(base) }
        let externalRoot = base.appendingPathComponent(
            "ExternalDisk", isDirectory: true)
        let externalSubdirectory = externalRoot.appendingPathComponent(
            "Firmware", isDirectory: true)
        let localRoot = base.appendingPathComponent(
            "LocalFirmware", isDirectory: true)
        try FileManager.default.createDirectory(
            at: externalSubdirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: localRoot, withIntermediateDirectories: true)

        // 重启恢复：索引里的外置根再次进入 fallback watcher 计算。
        let roots = FirmwareRealtimeMonitor.fallbackWatcherRoots(
            explicitRoots: [externalSubdirectory, localRoot],
            home: base.appendingPathComponent("Home", isDirectory: true),
            mountedVolumes: [externalRoot],
            volumeIdentityProvider: Self.injectedVolumeIdentity(
                externalMarker: externalRoot.path))
        let externalPath = externalSubdirectory
            .resolvingSymlinksInPath().standardizedFileURL.path
        XCTAssertFalse(
            roots.recursive.contains {
                let path = $0.resolvingSymlinksInPath()
                    .standardizedFileURL.path
                return path == externalPath || path.hasPrefix(externalPath + "/")
            },
            "重启恢复的已有外置索引不得进入递归 DispatchSource 监听")
        XCTAssertTrue(
            roots.recursive.contains {
                $0.resolvingSymlinksInPath()
                    .standardizedFileURL.path == localRoot
                    .resolvingSymlinksInPath().standardizedFileURL.path
            },
            "本地固件目录必须保留监听")

        // 生产策略：`/Volumes` 挂载点及其子路径一律拒绝，`/Users/Shared` 保留。
        let productionRoots = FirmwareRealtimeMonitor.fallbackWatcherRoots(
            explicitRoots: [
                URL(
                    fileURLWithPath: "/Volumes/MRA_R11313_EXTERNAL/Firmware",
                    isDirectory: true)
            ],
            home: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
            mountedVolumes: [])
        XCTAssertFalse(productionRoots.recursive.contains {
            $0.standardizedFileURL.path.hasPrefix("/Volumes/")
        })
        XCTAssertTrue(productionRoots.recursive.contains {
            $0.standardizedFileURL.path == "/Users/Shared"
        })
    }

    // MARK: - P1-2 生产装配入口 10 MiB 门禁 + 指纹缓存 loader

    func testProductionAssemblyPinsTenMiBAndCacheLoader() {
        XCTAssertEqual(
            FirmwareProductionAssembly.minimumIPSWByteSize,
            10 * 1024 * 1024)
        XCTAssertEqual(
            FirmwareProductionAssembly.minimumIPSWByteSize,
            FirmwareIPSWSizeGate.productionMinimumByteSize)
    }

    func testProductionAssemblyBlocksFakeIPSWOnAllThreeDiscoveryPaths() async throws {
        let base = try makeBase()
        defer { remove(base) }
        let scanRoot = base.appendingPathComponent(
            "Firmware", isDirectory: true)
        let stateRoot = base.appendingPathComponent(
            "State", isDirectory: true)
        try FileManager.default.createDirectory(
            at: scanRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: stateRoot, withIntermediateDirectories: true)
        let fake = scanRoot.appendingPathComponent("Fake-Shell.ipsw")
        let real = scanRoot.appendingPathComponent("Real-Firmware.ipsw")
        try writeIPSW(fake, byteCount: 1_024)
        try writeIPSW(real, byteCount: 10 * 1024 * 1024 + 4_096)

        let store = FirmwareProductionAssembly.makeFirmwareLibrary(
            indexURL: stateRoot.appendingPathComponent("library-v1.json"),
            indexCacheDirectory: stateRoot.appendingPathComponent(
                "FirmwareScanCache", isDirectory: true),
            metadataReader: { url in try Self.fakeMetadataResult(for: url) })

        // 路径 1：目录扫描。
        let directoryResult = try await store.addDirectory(scanRoot)
        let directoryPaths = Set(directoryResult.entries.map {
            $0.url.standardizedFileURL.path
        })
        XCTAssertTrue(
            directoryPaths.contains(real.standardizedFileURL.path),
            "生产装配的目录扫描必须放行 ≥10 MiB 合规 IPSW")
        XCTAssertFalse(
            directoryPaths.contains(fake.standardizedFileURL.path),
            "生产装配的目录扫描必须拦截 <10 MiB 假 ipsw")

        // 路径 2：Spotlight / mdfind 发现结果。
        let discoveredResult = try await store.refresh(
            discoveredURLs: [fake, real])
        let discoveredPaths = Set(discoveredResult.entries.map {
            $0.url.standardizedFileURL.path
        })
        XCTAssertTrue(
            discoveredPaths.contains(real.standardizedFileURL.path),
            "生产装配的 Spotlight 发现路径必须放行 ≥10 MiB 合规 IPSW")
        XCTAssertFalse(
            discoveredPaths.contains(fake.standardizedFileURL.path),
            "生产装配的 Spotlight 发现路径必须拦截 <10 MiB 假 ipsw")

        // 路径 3：外置卷一次性浅扫。
        let shallow = FirmwareProductionAssembly.scanExternalVolumeOnce(
            volumeRoot: scanRoot)
        let shallowPaths = Set(shallow.ipswURLs.map {
            $0.standardizedFileURL.path
        })
        XCTAssertEqual(
            shallowPaths, Set([real.standardizedFileURL.path]),
            "生产装配的外置浅扫必须只返回 ≥10 MiB 合规 IPSW")
    }

    func testLowLevelStoreDefaultStillAllowsZeroThresholdForTests() async throws {
        let base = try makeBase()
        defer { remove(base) }
        let scanRoot = base.appendingPathComponent(
            "Firmware", isDirectory: true)
        let stateRoot = base.appendingPathComponent(
            "State", isDirectory: true)
        try FileManager.default.createDirectory(
            at: scanRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: stateRoot, withIntermediateDirectories: true)
        let fake = scanRoot.appendingPathComponent("Fake-Shell.ipsw")
        try writeIPSW(fake, byteCount: 1_024)

        // 测试 / 夹具自行构造 store 未显式注入门禁 → 默认 0，保持既有语义。
        let store = FirmwareLibraryStore(
            indexURL: stateRoot.appendingPathComponent("library-v1.json"),
            metadataLoader: { url in try Self.fakeMetadataResult(for: url) })
        let result = try await store.addDirectory(scanRoot)
        XCTAssertTrue(
            result.entries.contains {
                $0.url.standardizedFileURL.path
                    == fake.standardizedFileURL.path
            },
            "默认构造（测试/夹具）必须保持 0 阈值兼容")
    }

    // MARK: - P1-3 UNKNOWN 事务目录读取失败 fail-closed

    func testTransactionInspectionDistinguishesAbsentEmptyPresentAndUnreadable() throws {
        let base = try makeBase()
        defer { remove(base) }
        let lockURL = base.appendingPathComponent("MRA-Restore-Slot.lease")
        let transactions = RestoreTransactionStore.transactionsDirectory(
            for: lockURL)

        // 目录不存在 → absent。
        XCTAssertEqual(
            RestoreTransactionStore.inspectTransactionDirectory(for: lockURL),
            .absent)

        // 确认空目录 → empty。
        try FileManager.default.createDirectory(
            at: transactions, withIntermediateDirectories: true)
        XCTAssertEqual(
            RestoreTransactionStore.inspectTransactionDirectory(for: lockURL),
            .empty)

        // 有事务记录 → present。
        let recordURL = transactions.appendingPathComponent(
            "\(UUID().uuidString).json")
        try Data("{}".utf8).write(to: recordURL)
        XCTAssertEqual(
            RestoreTransactionStore.inspectTransactionDirectory(for: lockURL),
            .present([recordURL]))

        // 枚举抛 ENOENT → absent（真正的目录不存在）。
        let enoent = NSError(
            domain: NSPOSIXErrorDomain, code: Int(ENOENT))
        XCTAssertEqual(
            RestoreTransactionStore.inspectTransactionDirectory(
                for: lockURL,
                directoryLister: { _ in throw enoent },
                fileExists: { _ in false }),
            .absent)

        // 枚举抛权限错误 → unreadable（fail-closed，绝不折叠为空）。
        let denied = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileReadNoPermissionError)
        let deniedInspection = RestoreTransactionStore
            .inspectTransactionDirectory(
                for: lockURL,
                directoryLister: { _ in throw denied },
                fileExists: { _ in false })
        XCTAssertEqual(
            deniedInspection,
            .unreadable(
                RestoreTransactionStore.unreadableTransactionsDirectoryMessage))
        XCTAssertTrue(deniedInspection.isBlocking)
        XCTAssertTrue(
            RestoreTransactionStore.unreadableTransactionsDirectoryMessage
                .contains("事务目录存在但无法读取"))
    }

    func testUnreadableTransactionDirectoryBlocksNewRestoreAndRecovers() throws {
        let base = try makeBase()
        defer { remove(base) }
        let lockURL = base.appendingPathComponent("MRA-Restore-Slot.lease")
        let transactions = RestoreTransactionStore.transactionsDirectory(
            for: lockURL)
        try FileManager.default.createDirectory(
            at: transactions, withIntermediateDirectories: true)

        var directoryUnreadable = true
        let lease = RestoreProcessLease(
            lockURL: lockURL,
            requiresProtectedParent: false,
            launchGrace: 0,
            checkOrphanCfgutil: false,
            transactionDirectoryInspector: { inspectedLockURL in
                guard directoryUnreadable else {
                    return RestoreTransactionStore.inspectTransactionDirectory(
                        for: inspectedLockURL)
                }
                return .unreadable(
                    RestoreTransactionStore
                        .unreadableTransactionsDirectoryMessage)
            })
        defer { lease.release() }

        // 目录存在但读取失败：fail-closed。
        XCTAssertTrue(lease.hasUnknownTransaction())
        guard case .unavailable(let reason) = lease.acquire() else {
            XCTFail("事务目录读取失败时必须阻断新刷机")
            return
        }
        XCTAssertTrue(
            reason.contains("事务目录存在但无法读取"),
            "阻断原因必须是清晰中文：\(reason)")
        XCTAssertFalse(
            lease.acknowledgeUnknownTransaction(),
            "无法读取时不得伪造人工确认成功")

        // 恢复可读（确认空目录）→ 放行。
        directoryUnreadable = false
        XCTAssertFalse(lease.hasUnknownTransaction())
        XCTAssertEqual(lease.acquire(), .acquired)
        lease.release()
    }

    func testAbsentAndConfirmedEmptyTransactionDirectoriesAllowNewRestore() throws {
        let base = try makeBase()
        defer { remove(base) }

        // 目录不存在 → 允许。
        let absentLease = RestoreProcessLease(
            lockURL: base.appendingPathComponent("Absent.lease"),
            requiresProtectedParent: false,
            checkOrphanCfgutil: false)
        XCTAssertFalse(absentLease.hasUnknownTransaction())
        XCTAssertEqual(absentLease.acquire(), .acquired)
        absentLease.release()

        // 确认空目录 → 允许。
        let emptyLockURL = base.appendingPathComponent("Empty.lease")
        try FileManager.default.createDirectory(
            at: RestoreTransactionStore.transactionsDirectory(
                for: emptyLockURL),
            withIntermediateDirectories: true)
        let emptyLease = RestoreProcessLease(
            lockURL: emptyLockURL,
            requiresProtectedParent: false,
            checkOrphanCfgutil: false)
        XCTAssertFalse(emptyLease.hasUnknownTransaction())
        XCTAssertEqual(emptyLease.acquire(), .acquired)
        emptyLease.release()

        // 有未决事务 → 阻断。
        let presentLockURL = base.appendingPathComponent("Present.lease")
        let presentTransactions = RestoreTransactionStore
            .transactionsDirectory(for: presentLockURL)
        try FileManager.default.createDirectory(
            at: presentTransactions, withIntermediateDirectories: true)
        try Data("{}".utf8).write(
            to: presentTransactions.appendingPathComponent(
                "\(UUID().uuidString).json"))
        let presentLease = RestoreProcessLease(
            lockURL: presentLockURL,
            requiresProtectedParent: false,
            checkOrphanCfgutil: false)
        XCTAssertTrue(presentLease.hasUnknownTransaction())
        guard case .unavailable = presentLease.acquire() else {
            XCTFail("存在未决事务时必须阻断新刷机")
            return
        }
        presentLease.release()
    }
}
