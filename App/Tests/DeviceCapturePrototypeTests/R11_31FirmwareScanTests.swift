import AppKit
import Foundation
import XCTest

@testable import DeviceCapturePrototype

/// R11.31 工单 B：固件磁盘指纹缓存、外置卷零句柄安全浅扫、渐进秒显与刷机避让。
///
/// 所有真实副作用均可注入：卷资源值 / 挂载点探测 / metadata reader 全部使用
/// 桩对象或临时目录，绝不真的 unzip 大文件、绝不真的挂载磁盘。
@MainActor
final class R11_31FirmwareScanTests: XCTestCase {
    // MARK: - 1. 指纹缓存命中：零 metadata / unzip 调用

    func testFingerprintCacheHitAvoidsAnyMetadataRead() throws {
        let base = try temporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let ipsw = base.appendingPathComponent("UniversalMac.ipsw")
        try Data("ipsw-bytes".utf8).write(to: ipsw)
        let cacheDirectory = base.appendingPathComponent(
            "cache", isDirectory: true)
        let spy = R1131MetadataReadSpy(metadata: makeMetadata())
        let cache = IPSWIndexCache(directory: cacheDirectory)
        let loader = IPSWIndexCacheMetadataLoader(
            cache: cache,
            fallback: spy.read)

        let first = try loader.load(url: ipsw)
        XCTAssertEqual(first.validity, .valid)
        XCTAssertEqual(first.metadata, makeMetadata())
        XCTAssertEqual(spy.callCount, 1, "首次未命中才允许读取一次 metadata")

        // 模拟重新插入 / 进程重启：磁盘 JSON 重新加载后仍命中。
        let reloadedCache = IPSWIndexCache(directory: cacheDirectory)
        XCTAssertEqual(reloadedCache.entryCount, 1)
        let reloadedLoader = IPSWIndexCacheMetadataLoader(
            cache: reloadedCache,
            fallback: spy.read)
        let second = try reloadedLoader.load(url: ipsw)
        XCTAssertEqual(second.metadata, first.metadata)
        XCTAssertEqual(
            spy.callCount, 1,
            "指纹命中时 unzip / metadata 读取次数必须为 0 次增量")

        // 内容或 mtime 变化 → 缓存失效并重新读取。
        try Data("ipsw-bytes-changed-and-longer".utf8).write(to: ipsw)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(30)],
            ofItemAtPath: ipsw.path)
        _ = try reloadedLoader.load(url: ipsw)
        XCTAssertEqual(spy.callCount, 2, "文件指纹变化必须重新读取 metadata")
    }

    // MARK: - 2. exFAT 无 UUID：st_dev 漂移下稳定降级键

    func testExFATFallbackKeyIsStableWhenReinsertedWithDifferentDevice()
        throws {
        let volumeRoot = URL(
            fileURLWithPath: "/Volumes/EXFAT_FIRMWARE", isDirectory: true)
        let fileURL = volumeRoot.appendingPathComponent(
            "Firmware/UniversalMac.ipsw")
        let values = FirmwareVolumeResourceValues(
            isLocal: true,
            isReadOnly: false,
            volumeUUID: nil,
            volumeName: "EXFAT_FIRMWARE",
            totalCapacity: 128_000_000_000)

        func makeKey(dev: UInt64, ino: UInt64) -> IPSWIndexCacheKey {
            let builder = IPSWIndexCacheKeyBuilder(
                volumeValuesReader: { _ in values },
                fileStatReader: { _ in
                    IPSWFileStatFingerprint(
                        sizeBytes: 8_000_000_000,
                        mtimeNs: 1_700_000_000_000_000_000,
                        dev: dev,
                        ino: ino)
                })
            return builder.key(for: fileURL, volumeRoot: volumeRoot)!
        }

        let firstInsert = makeKey(dev: 16_777_216, ino: 99)
        // 重新插入后同一份文件得到新的 st_dev / st_ino。
        let reinserted = makeKey(dev: 16_779_999, ino: 42)
        XCTAssertEqual(
            firstInsert, reinserted,
            "无 volumeUUID 的 exFAT 卷必须使用 name+capacity 降级键，重插后仍稳定")
        XCTAssertFalse(firstInsert.usesVolumeUUID)
        XCTAssertTrue(firstInsert.stableString.contains("fallback:EXFAT_FIRMWARE"))
        XCTAssertFalse(firstInsert.stableString.contains("dev:"))

        // 文件大小 / mtime 变化必须产生不同键（缓存不能掩盖内容变化）。
        let changedSize = IPSWIndexCacheKeyBuilder(
            volumeValuesReader: { _ in values },
            fileStatReader: { _ in
                IPSWFileStatFingerprint(
                    sizeBytes: 8_000_000_001,
                    mtimeNs: 1_700_000_000_000_000_000,
                    dev: 16_777_216,
                    ino: 99)
            }).key(for: fileURL, volumeRoot: volumeRoot)!
        XCTAssertNotEqual(firstInsert, changedSize)

        // 有 volumeUUID 的卷使用 UUID 键；UUID 变化视为不同卷。
        let uuidValues = FirmwareVolumeResourceValues(
            isLocal: true,
            isReadOnly: false,
            volumeUUID: "AAAA-1111",
            volumeName: "APFS",
            totalCapacity: 512_000_000_000)
        let uuidBuilder = IPSWIndexCacheKeyBuilder(
            volumeValuesReader: { _ in uuidValues },
            fileStatReader: { _ in
                IPSWFileStatFingerprint(
                    sizeBytes: 100,
                    mtimeNs: 200,
                    dev: 1,
                    ino: 2)
            })
        let uuidKey = uuidBuilder.key(
            for: fileURL, volumeRoot: volumeRoot)!
        XCTAssertTrue(uuidKey.usesVolumeUUID)
        XCTAssertTrue(uuidKey.stableString.contains("uuid:AAAA-1111"))
    }

    // MARK: - 3. 兜底监听绝不含外置卷（零 O_EVTONLY 句柄）

    func testFallbackWatcherRootsNeverIncludeExternalVolumes() throws {
        let base = try temporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let explicitRoot = base.appendingPathComponent(
            "Firmware", isDirectory: true)
        let home = base.appendingPathComponent("Home", isDirectory: true)
        let externalVolume = base.appendingPathComponent(
            "Volumes/ExternalUSB", isDirectory: true)
        for directory in [explicitRoot, home, externalVolume] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
        }

        let roots = FirmwareRealtimeMonitor.fallbackWatcherRoots(
            explicitRoots: [explicitRoot],
            home: home,
            mountedVolumes: [externalVolume])
        let externalPath = externalVolume.standardizedFileURL.path
        XCTAssertFalse(
            roots.recursive.contains {
                $0.standardizedFileURL.path == externalPath
            },
            "外置卷绝不能进入递归 DispatchSource 监听（长期 O_EVTONLY）")
        XCTAssertFalse(
            roots.flat.contains {
                $0.standardizedFileURL.path == externalPath
            })
        XCTAssertTrue(roots.recursive.contains {
            $0.standardizedFileURL.path
                == explicitRoot.standardizedFileURL.path
        })
        XCTAssertTrue(roots.flat.contains {
            $0.standardizedFileURL.path == home.standardizedFileURL.path
        })

        // 一次性 `mdfind -onlyin` 不持有 fd，允许把外置卷作为本次发现范围
        // （Spotlight 作用域契约保持）；零 O_EVTONLY 的红线只针对长期监听。
        let scopes = FirmwareDiscoveryService.expandedRoots(
            [explicitRoot],
            home: home,
            mountedVolumes: [externalVolume])
        XCTAssertTrue(scopes.contains {
            $0.standardizedFileURL.path == externalPath
        }, "one-shot mdfind may scope the external volume (no persistent fd)")
        XCTAssertTrue(scopes.contains {
            $0.standardizedFileURL.path == home.standardizedFileURL.path
        })
    }

    // MARK: - 4. 挂载一次性浅扫 / 卸载立即释放

    func testMountAndUnmountScanOnceAndReleaseVolumeResults() async throws {
        let base = try temporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let volume = base.appendingPathComponent(
            "Volumes/FirmwareUSB", isDirectory: true)
        let home = base.appendingPathComponent("Home", isDirectory: true)
        try FileManager.default.createDirectory(
            at: volume, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: home, withIntermediateDirectories: true)
        let discovered = [
            volume.appendingPathComponent("A/UniversalMac.ipsw"),
            volume.appendingPathComponent("B/UniversalMac2.ipsw"),
        ]

        let stub = R1131SpotlightStub()
        let center = NotificationCenter()
        let monitor = FirmwareRealtimeMonitor(
            debounceInterval: 0.05,
            home: home,
            workspaceCenter: center)
        monitor.metadataObserverFactory = { stub }
        monitor.mountedVolumeRootsProvider = { [volume] }
        monitor.spotlightIndexDisabledProvider = { _ in nil }
        monitor.externalVolumeEligibilityProvider = { _ in true }
        monitor.externalVolumeScanner = { volumeRoot in
            ExternalVolumeShallowScanResult(
                volumeRoot: volumeRoot,
                ipswURLs: discovered,
                visitedEntryCount: discovered.count,
                truncated: false)
        }
        defer { monitor.stop() }

        var reasons: [String] = []
        var scannedBatches: [[URL]] = []
        let mounted = expectation(description: "mount refresh")
        let scanned = expectation(description: "mount shallow scan")
        monitor.onRefreshNeeded = { [weak monitor] in
            let reason = monitor?.lastRefreshReason ?? ""
            reasons.append(reason)
            if reason == "mount" { mounted.fulfill() }
        }
        monitor.onExternalVolumeScanned = { _, urls in
            scannedBatches.append(urls)
            if !urls.isEmpty { scanned.fulfill() }
        }
        monitor.start(roots: [])
        center.post(
            name: NSWorkspace.didMountNotification,
            object: nil,
            userInfo: [NSWorkspace.volumeURLUserInfoKey: volume])
        await fulfillment(of: [mounted, scanned], timeout: 3)

        XCTAssertEqual(monitor.lastRefreshReason, "mount")
        XCTAssertEqual(reasons.filter { $0 == "mount" }.count, 1)
        XCTAssertEqual(
            monitor.externalVolumeScanResult(for: volume)?.map(\.path),
            discovered.map(\.path),
            "挂载时必须把一次浅扫结果交给扫描回调")
        XCTAssertTrue(
            stub.updatedScopes.last?.contains {
                $0.standardizedFileURL.path == volume.standardizedFileURL.path
            } == true)

        // 卸载：立即释放扫描结果并通知调用方清理该卷视图项。
        monitor.mountedVolumeRootsProvider = { [] }
        let unmounted = expectation(description: "unmount refresh")
        let released = expectation(description: "unmount release")
        monitor.onRefreshNeeded = { [weak monitor] in
            let reason = monitor?.lastRefreshReason ?? ""
            reasons.append(reason)
            if reason == "unmount" { unmounted.fulfill() }
        }
        monitor.onExternalVolumeScanned = { _, urls in
            scannedBatches.append(urls)
            if urls.isEmpty { released.fulfill() }
        }
        center.post(
            name: NSWorkspace.didUnmountNotification,
            object: nil,
            userInfo: [NSWorkspace.volumeURLUserInfoKey: volume])
        await fulfillment(of: [unmounted, released], timeout: 3)

        XCTAssertEqual(monitor.lastRefreshReason, "unmount")
        XCTAssertNil(
            monitor.externalVolumeScanResult(for: volume),
            "卸载后必须立刻移除该卷扫描结果")
        XCTAssertEqual(scannedBatches.last, [])
        XCTAssertFalse(
            stub.updatedScopes.last?.contains {
                $0.standardizedFileURL.path == volume.standardizedFileURL.path
            } == true)
    }

    // MARK: - 5. 网络卷 / 只读卷 / Time Machine / 隐藏目录过滤

    func testExternalVolumeFiltersRejectUnsafeVolumes() throws {
        let base = try temporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let volumesDirectory = base.appendingPathComponent(
            "Volumes", isDirectory: true)
        try FileManager.default.createDirectory(
            at: volumesDirectory, withIntermediateDirectories: true)
        for name in [
            "Data", "NetworkShare", "ReadOnlyDMG", "TimeMachine",
            "Time Machine Backup", ".HiddenVolume", "System",
        ] {
            try FileManager.default.createDirectory(
                at: volumesDirectory.appendingPathComponent(name),
                withIntermediateDirectories: true)
        }

        let valuesByVolume: [String: FirmwareVolumeResourceValues] = [
            "Data": FirmwareVolumeResourceValues(
                isLocal: true, isReadOnly: false,
                volumeName: "Data", totalCapacity: 256_000_000_000),
            "NetworkShare": FirmwareVolumeResourceValues(
                isLocal: false, isReadOnly: false,
                volumeName: "NetworkShare", totalCapacity: 0),
            "ReadOnlyDMG": FirmwareVolumeResourceValues(
                isLocal: true, isReadOnly: true,
                volumeName: "ReadOnlyDMG", totalCapacity: 0),
            "TimeMachine": FirmwareVolumeResourceValues(
                isLocal: true, isReadOnly: false,
                volumeName: "Backups", totalCapacity: 0),
            "Time Machine Backup": FirmwareVolumeResourceValues(
                isLocal: true, isReadOnly: false,
                volumeName: "Time Machine Backup", totalCapacity: 0),
            ".HiddenVolume": FirmwareVolumeResourceValues(
                isLocal: true, isReadOnly: false,
                volumeName: ".HiddenVolume", totalCapacity: 0),
            "System": FirmwareVolumeResourceValues(
                isLocal: true, isReadOnly: false,
                volumeName: "System", totalCapacity: 0),
        ]
        func values(for url: URL) throws -> FirmwareVolumeResourceValues {
            guard let values = valuesByVolume[url.lastPathComponent] else {
                throw CocoaError(.fileNoSuchFile)
            }
            return values
        }
        let rootContains: (URL, String) -> Bool = { url, marker in
            url.lastPathComponent == "TimeMachine"
                && marker == "Backups.backupdb"
        }

        let eligible = FirmwareDiscoveryService.mountedVolumeRoots(
            volumesDirectory: volumesDirectory,
            valuesReader: values(for:),
            rootContains: rootContains)
        XCTAssertEqual(
            eligible.map(\.lastPathComponent), ["Data"],
            "只允许本地、可写、非 Time Machine、非隐藏/系统卷参与浅扫")

        // 逐项断言，防止过滤规则被弱化。
        let normal = volumesDirectory.appendingPathComponent("Data")
        XCTAssertTrue(ExternalVolumeScanPolicy.isEligibleVolume(
            normal,
            values: valuesByVolume["Data"]!,
            rootContains: { _, _ in false }))
        XCTAssertFalse(ExternalVolumeScanPolicy.isEligibleVolume(
            volumesDirectory.appendingPathComponent("NetworkShare"),
            values: valuesByVolume["NetworkShare"]!,
            rootContains: { _, _ in false }),
            "网络卷必须跳过")
        XCTAssertFalse(ExternalVolumeScanPolicy.isEligibleVolume(
            volumesDirectory.appendingPathComponent("ReadOnlyDMG"),
            values: valuesByVolume["ReadOnlyDMG"]!,
            rootContains: { _, _ in false }),
            "只读 DMG 卷必须跳过")
        XCTAssertFalse(ExternalVolumeScanPolicy.isEligibleVolume(
            volumesDirectory.appendingPathComponent("TimeMachine"),
            values: valuesByVolume["TimeMachine"]!,
            rootContains: rootContains),
            "卷根存在 Backups.backupdb 时必须跳过")
        XCTAssertFalse(ExternalVolumeScanPolicy.isEligibleVolume(
            volumesDirectory.appendingPathComponent("Time Machine Backup"),
            values: valuesByVolume["Time Machine Backup"]!,
            rootContains: { _, _ in false }),
            "卷名含 Time Machine 时必须跳过")
        XCTAssertFalse(ExternalVolumeScanPolicy.isEligibleVolume(
            volumesDirectory.appendingPathComponent(".HiddenVolume"),
            values: valuesByVolume[".HiddenVolume"]!,
            rootContains: { _, _ in false }),
            "隐藏卷必须跳过")
        XCTAssertFalse(ExternalVolumeScanPolicy.isEligibleVolume(
            volumesDirectory.appendingPathComponent("System"),
            values: valuesByVolume["System"]!,
            rootContains: { _, _ in false }),
            "系统目录卷必须跳过")
        XCTAssertEqual(
            ExternalVolumeScanPolicy.timeMachineMarkerNames,
            ["Backups.backupdb", ".com.apple.TimeMachine.MachineID.plist"])
    }

    // MARK: - 6. 浅扫深度 ≤ 2、条目硬上限

    func testShallowScanCapsDepthAndEntryCount() throws {
        let base = try temporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let volume = base.appendingPathComponent(
            "Volume", isDirectory: true)
        let deepTwo = volume.appendingPathComponent(
            "A/B", isDirectory: true)
        let deepThree = volume.appendingPathComponent(
            "A/B/C", isDirectory: true)
        let systemDir = volume.appendingPathComponent(
            "System", isDirectory: true)
        let libraryDir = volume.appendingPathComponent(
            "Library", isDirectory: true)
        let trashes = volume.appendingPathComponent(
            ".Trashes", isDirectory: true)
        let spotlight = volume.appendingPathComponent(
            ".Spotlight-V100", isDirectory: true)
        for directory in [
            deepTwo, deepThree, systemDir, libraryDir, trashes, spotlight,
        ] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
        }
        let rootIPSW = volume.appendingPathComponent("Root.ipsw")
        let shallowIPSW = deepTwo.appendingPathComponent("Shallow.ipsw")
        let tooDeepIPSW = deepThree.appendingPathComponent("TooDeep.ipsw")
        for url in [
            rootIPSW, shallowIPSW, tooDeepIPSW,
            systemDir.appendingPathComponent("System.ipsw"),
            libraryDir.appendingPathComponent("Library.ipsw"),
            trashes.appendingPathComponent("Trash.ipsw"),
            spotlight.appendingPathComponent("Spotlight.ipsw"),
        ] {
            try Data("ipsw".utf8).write(to: url)
        }

        // 测试目录位于系统临时目录：生产策略会跳过临时根，这里注入放行，
        // 只验证深度 / 条目上限 / 系统目录过滤。
        let result = ExternalVolumeShallowScanner.scan(
            volumeRoot: volume,
            forbiddenPath: { _ in false })
        let names = Set(result.ipswURLs.map(\.lastPathComponent))
        // R11.31.5 P2-2：浅扫深度从 2 提到 3（覆盖「固件/机型/芯片/xxx.ipsw」
        // 三层结构），系统/隐藏目录仍必须跳过。
        XCTAssertEqual(names, ["Root.ipsw", "Shallow.ipsw", "TooDeep.ipsw"],
                       "允许根目录 + 最多 3 层子目录，系统/隐藏目录必须跳过")
        XCTAssertFalse(result.truncated)

        // R11.31.5：深度 3 的 IPSW 现在可见；系统/隐藏目录仍必须过滤。
        XCTAssertFalse(names.contains("System.ipsw"))
        XCTAssertFalse(names.contains("Library.ipsw"))
        XCTAssertFalse(names.contains("Trash.ipsw"))
        XCTAssertFalse(names.contains("Spotlight.ipsw"))

        // 单卷条目硬上限：达到上限立刻截断。
        let capped = ExternalVolumeShallowScanner.scan(
            volumeRoot: volume,
            limits: ExternalVolumeShallowScanLimits(
                maximumDepth: 2,
                maximumEntries: 3,
                maximumIPSWs: 1_024),
            forbiddenPath: { _ in false })
        XCTAssertEqual(capped.visitedEntryCount, 3)
        XCTAssertTrue(capped.truncated, "超过条目硬上限必须标记截断")
        XCTAssertLessThanOrEqual(capped.ipswURLs.count, 3)
    }

    // MARK: - 7. 直扫 + Spotlight 事件串行合并：同一路径只解压一次

    func testHydrationQueueCoalescesSamePathIntoSingleRead() async throws {
        let base = try temporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let ipsw = base.appendingPathComponent("UniversalMac.ipsw")
        try Data("ipsw-bytes".utf8).write(to: ipsw)
        let spy = R1131MetadataReadSpy(metadata: makeMetadata())
        let cache = IPSWIndexCache(
            directory: base.appendingPathComponent("cache"))
        let service = FirmwareIndexMetadataService(
            cache: cache,
            metadataReader: spy.read)
        let hydrated = expectation(description: "hydrated once")
        service.onMetadataHydrated = { _ in hydrated.fulfill() }

        // 挂载浅扫 + Spotlight 事件几乎同时到达同一路径。
        let firstPreview = service.previewItem(
            for: ipsw, volumeRoot: base)
        let secondPreview = service.previewItem(
            for: ipsw, volumeRoot: base)
        XCTAssertTrue(firstPreview.isPreview)
        XCTAssertNil(firstPreview.metadata)
        XCTAssertTrue(secondPreview.isPreview)
        XCTAssertEqual(service.pendingPathCount, 1,
                       "同一路径必须去重进入同一个补读任务")

        await fulfillment(of: [hydrated], timeout: 3)
        await service.waitForIdle()
        XCTAssertEqual(spy.callCount, 1,
                       "同一路径直扫 + Spotlight 事件只允许解压一次")
        XCTAssertEqual(service.hydratedCount, 1)
        XCTAssertEqual(cache.entryCount, 1)

        // 补读完成后立即变成缓存命中，零额外读取。
        let cachedPreview = service.previewItem(for: ipsw, volumeRoot: base)
        XCTAssertFalse(cachedPreview.isPreview)
        XCTAssertEqual(cachedPreview.cacheHit, true)
        XCTAssertEqual(cachedPreview.metadata, makeMetadata())
        XCTAssertEqual(spy.callCount, 1)
    }

    // MARK: - 8. 标准 / 深度刷机期间避让延后

    func testMetadataHydrationDefersWhileRestoreBusyAndResumesAfter()
        async throws {
        let base = try temporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let ipsw = base.appendingPathComponent("UniversalMac.ipsw")
        try Data("ipsw-bytes".utf8).write(to: ipsw)
        let spy = R1131MetadataReadSpy(metadata: makeMetadata())
        let cache = IPSWIndexCache(
            directory: base.appendingPathComponent("cache"))
        var restoreBusy = true
        let service = FirmwareIndexMetadataService(
            cache: cache,
            metadataReader: spy.read,
            isRestoreBusyProvider: { restoreBusy })
        let hydrated = expectation(description: "hydrated after restore")
        service.onMetadataHydrated = { _ in hydrated.fulfill() }

        let preview = service.previewItem(for: ipsw, volumeRoot: base)
        XCTAssertTrue(preview.isPreview)
        XCTAssertNil(preview.metadata)

        // 刷机 / 深度诊断进行中：补读必须延后，绝不争抢带宽。
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(spy.callCount, 0, "busy 期间不得执行任何 metadata 解压")
        XCTAssertEqual(service.activeMetadataReadCount, 0)
        XCTAssertEqual(service.pendingPathCount, 1)

        // 刷机结束：恢复补读一次并写完缓存。
        restoreBusy = false
        service.pumpIfAllowed()
        await fulfillment(of: [hydrated], timeout: 3)
        await service.waitForIdle()
        XCTAssertEqual(spy.callCount, 1)
        XCTAssertEqual(cache.entryCount, 1)
        XCTAssertTrue(service.isIdle)
    }

    // MARK: - Helpers

    private func temporaryBase() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R1131FirmwareScan-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: true)
        return base
    }

    private func makeMetadata(
        version: String = "27.0",
        build: String = "26A428"
    ) -> IPSWMetadata {
        IPSWMetadata(
            productTypes: ["Mac14,2"],
            identities: [
                IPSWBuildIdentity(
                    deviceClass: "j413ap",
                    boardID: 0x24,
                    chipID: 0x8132)
            ],
            productVersion: version,
            productBuild: build)
    }
}

// MARK: - Test doubles

private final class R1131MetadataReadSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let metadata: IPSWMetadata?

    init(metadata: IPSWMetadata?) {
        self.metadata = metadata
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func read(_ url: URL) throws -> IPSWMetadataReadResult {
        lock.lock()
        count += 1
        lock.unlock()
        guard let metadata else {
            return IPSWMetadataReadResult(
                validity: .invalid,
                metadata: nil,
                error: "fixture invalid")
        }
        let identity = try? IPSWMetadataReader.fileIdentity(
            url: url,
            buildManifestSHA256: "fixture-manifest")
        return IPSWMetadataReadResult(
            validity: .valid,
            metadata: metadata,
            error: nil,
            fileIdentity: identity,
            buildManifestSHA256: "fixture-manifest")
    }
}

@MainActor
private final class R1131SpotlightStub: FirmwareRealtimeMetadataObserving {
    var onChange: (() -> Void)?
    private(set) var startedScopes: [[URL]] = []
    private(set) var updatedScopes: [[URL]] = []

    func start(scopes: [URL]) {
        startedScopes.append(scopes)
    }

    func updateScopes(_ scopes: [URL]) {
        updatedScopes.append(scopes)
    }

    func stop() {}
}
