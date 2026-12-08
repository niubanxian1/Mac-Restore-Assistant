import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.31.10 Track A：外置预热盘真实落盘 / 一键迁移 / 跨机便携发现 + D-01
/// `remove` / `removeAsync` 统一 ENOENT 语义与索引写失败回退。
///
/// 全部离线、确定性：临时根目录 + 注入的外置受管根状态；不挂载真实外置卷、
/// 不接触真机、不启动 GUI、不触碰生产缓存目录。
@MainActor
final class R11_31_10ExternalPrewarmAndReleaseTests: XCTestCase {
    private var sandbox: URL!
    private var fixtureManifestData: Data!
    private var ipswURL: URL!

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "r11-31-10-track-a-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: sandbox,
            withIntermediateDirectories: true)
        fixtureManifestData = Data(
            """
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict><key>ProductVersion</key><string>27.0</string><key>BuildIdentities</key><array><dict><key>Manifest</key><dict><key>CoreDMG</key><dict><key>Info</key><dict><key>Path</key><string>Payload/Core.dmg</string></dict></dict></dict></dict></array></dict></plist>
            """.utf8)
        ipswURL = try makeFixtureIPSW(
            named: "UniversalMac_26.0_26A428_Restore.ipsw")
    }

    override func tearDownWithError() throws {
        if let sandbox {
            try? FileManager.default.removeItem(at: sandbox)
        }
    }

    // MARK: - 契约 / 偏好

    func testManagedRootDescriptorUsesVolumeUUIDAndRelativePathOnly() throws {
        let descriptor = PrewarmManagedRootDescriptor(
            volumeUUID: "EXTERNAL-UUID-R113110",
            relativePath: "MRA-Prewarm",
            displayName: "MRA 外置预热盘")
        XCTAssertFalse(descriptor.relativePath.hasPrefix("/"),
                       "便携描述符绝不能保存宿主绝对路径")
        let decoded = try JSONDecoder().decode(
            PrewarmManagedRootDescriptor.self,
            from: JSONEncoder().encode(descriptor))
        XCTAssertEqual(decoded, descriptor)

        let root = try makeSandbox("resolver-root")
        let marker = ExternalPrewarmMarker(
            createdAt: Date(timeIntervalSince1970: 1),
            filesystem: .apfs)
        let volumeRoot = ExternalPrewarmRoot(
            url: root,
            filesystem: .apfs,
            mountPoint: root.deletingLastPathComponent().path,
            marker: marker,
            markerPath: ExternalPrewarmStore.markerURL(root).path)
        let resolved = ExternalPrewarmManagedRootResolver.descriptor(
            for: volumeRoot,
            volumeUUID: "VOLUME-UUID")
        XCTAssertEqual(resolved.volumeUUID, "VOLUME-UUID")
        XCTAssertFalse(resolved.relativePath.hasPrefix("/"))
        XCTAssertEqual(resolved.relativePath, root.lastPathComponent)
        XCTAssertEqual(resolved.schemaVersion, 1)
    }

    func testExternalWritePolicyPreferencesRoundTrip() throws {
        let suiteName = "r11-31-10-prefs-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertEqual(
            ExternalPrewarmPreferences.loadWritePolicy(from: defaults),
            .internalDefault,
            "未显式启用时新增预热必须仍走内置根")
        ExternalPrewarmPreferences.saveWritePolicy(
            .externalNewOnly, to: defaults)
        XCTAssertEqual(
            ExternalPrewarmPreferences.loadWritePolicy(from: defaults),
            .externalNewOnly)
        ExternalPrewarmPreferences.saveExpectedVolumeUUID(
            "UUID-A", to: defaults)
        XCTAssertEqual(
            ExternalPrewarmPreferences.loadExpectedVolumeUUID(from: defaults),
            "UUID-A")
    }

    // MARK: - D-04 新增预热真实落外置

    func testNewPrewarmLandsOnExternalManagedRootWhenPolicyExternalNewOnly()
        async throws {
        let internalRoot = try makeSandbox("ext-write-internal")
        let externalRoot = try makeSandbox("ext-write-external")
        let harness = try ExternalHarness(root: externalRoot)
        harness.policy = .externalNewOnly
        let manager = makeManager(root: internalRoot, harness: harness)

        let prewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        XCTAssertEqual(record.effectiveStorageLocationKind, .externalVolume)
        XCTAssertEqual(record.managedRoot?.volumeUUID, harness.volumeUUID)
        XCTAssertEqual(record.managedRoot?.relativePath, harness.relativePath)
        XCTAssertTrue(
            record.managedRoot?.relativePath.hasPrefix("/") != true,
            "记录只能保存卷 UUID + 相对路径")

        let externalBundle = externalRoot.appendingPathComponent(
            record.bundleKey, isDirectory: true)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: externalBundle.path),
            "新增预热的 pm-* 必须真实落在外置受管根")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: externalBundle.appendingPathComponent(
                PrewarmIntegrityChecker.manifestFileName).path))
        let internalNames = try FileManager.default.contentsOfDirectory(
            atPath: internalRoot.path)
        XCTAssertFalse(internalNames.contains(record.bundleKey),
                       "外置策略下不得再占用内置 SSD：\(internalNames)")
        XCTAssertEqual(manager.storageRootURL.standardizedFileURL.path,
                       internalRoot.standardizedFileURL.path,
                       "内置存储根 API 语义保持不变")
        XCTAssertEqual(manager.entries.count, 1)
        XCTAssertEqual(manager.totalBytes, record.diskBytes)
        XCTAssertEqual(manager.externalPrewarmCount, 1)
        XCTAssertEqual(manager.externalPrewarmBytes, record.diskBytes)
        XCTAssertEqual(manager.internalPrewarmCount, 0)
        XCTAssertEqual(
            manager.bundleURL(forBundleKey: record.bundleKey)?.path,
            externalBundle.path)
        XCTAssertEqual(
            manager.bundlePath(forIPSWAt: ipswURL),
            externalBundle.path)

        // 内置索引必须记录这条外置元数据（拔盘后不丢记录）。
        let indexRecords = try readIndexRecords(root: internalRoot)
        XCTAssertEqual(indexRecords.count, 1)
        XCTAssertEqual(indexRecords.first?.bundleKey, record.bundleKey)
        XCTAssertEqual(
            indexRecords.first?.effectiveStorageLocationKind,
            .externalVolume)

        // 外置受管根索引必须是便携格式：卷 UUID + 相对路径，不含宿主绝对路径。
        let externalIndex = try readRawExternalIndex(root: externalRoot)
        XCTAssertEqual(externalIndex.volumeUUID, harness.volumeUUID)
        XCTAssertFalse(externalIndex.relativePath.hasPrefix("/"))
        XCTAssertEqual(externalIndex.bundleKeys, [record.bundleKey])
    }

    func testInternalDefaultStillWritesInternalRootOnly() async throws {
        let internalRoot = try makeSandbox("default-internal")
        let externalRoot = try makeSandbox("default-external")
        let harness = try ExternalHarness(root: externalRoot)
        harness.policy = .internalDefault
        let manager = makeManager(root: internalRoot, harness: harness)

        let prewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        XCTAssertEqual(record.effectiveStorageLocationKind, .internalCache)
        XCTAssertNil(record.managedRoot)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: internalRoot.appendingPathComponent(record.bundleKey).path))
        let externalNames = try FileManager.default.contentsOfDirectory(
            atPath: externalRoot.path)
        XCTAssertFalse(externalNames.contains(record.bundleKey),
                       "默认策略下外置根不得出现预热包")
    }

    func testExternalNewOnlyRefusesWhenVolumeUnavailable() async throws {
        let internalRoot = try makeSandbox("offline-write-internal")
        let externalRoot = try makeSandbox("offline-write-external")
        let harness = try ExternalHarness(root: externalRoot)
        harness.policy = .externalNewOnly
        harness.online = false
        let manager = makeManager(root: internalRoot, harness: harness)

        let record = await manager.prewarm(ipswURL: ipswURL)
        XCTAssertNil(record)
        XCTAssertTrue(
            (manager.lastError ?? "").contains("外置"),
            "外置策略但卷离线必须 fail-closed 并说明原因：\(manager.lastError ?? "nil")")
        let internalNames = (try? FileManager.default.contentsOfDirectory(
            atPath: internalRoot.path)) ?? []
        XCTAssertFalse(internalNames.contains { $0.hasPrefix("pm-") })
        XCTAssertTrue(manager.entries.isEmpty)
    }

    // MARK: - D-04 双根读取 / 跨机便携发现

    func testRefreshDiscoversExternalBundleAndPrefersExternalRead()
        async throws {
        let internalRoot = try makeSandbox("dual-internal")
        let manager = makeManager(root: internalRoot)
        let prewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        let internalBundle = internalRoot.appendingPathComponent(
            record.bundleKey, isDirectory: true)

        let externalRoot = try makeSandbox("dual-external")
        let harness = try ExternalHarness(root: externalRoot)
        let externalBundle = externalRoot.appendingPathComponent(
            record.bundleKey, isDirectory: true)
        try FileManager.default.copyItem(
            at: internalBundle, to: externalBundle)

        let reader = makeManager(root: internalRoot, harness: harness)
        XCTAssertEqual(reader.externalPrewarmCount, 1)
        XCTAssertEqual(reader.externalPrewarmBytes, record.diskBytes)
        XCTAssertEqual(reader.internalPrewarmCount, 1)
        XCTAssertEqual(
            reader.bundleURL(forBundleKey: record.bundleKey)?.path,
            externalBundle.path,
            "双根读取必须外置优先")
        XCTAssertEqual(reader.bundlePath(forIPSWAt: ipswURL), externalBundle.path)
        XCTAssertEqual(reader.entries.count, 1, "同一 bundleKey 不得重复登记")
    }

    func testCrossMachineDiscoveryRevalidatesManifestWithoutTrustingIndex()
        async throws {
        let sourceRoot = try makeSandbox("portable-source")
        let source = makeManager(root: sourceRoot)
        let prewarmResult = await source.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        let sourceBundle = sourceRoot.appendingPathComponent(
            record.bundleKey, isDirectory: true)

        let externalRoot = try makeSandbox("portable-external")
        let harness = try ExternalHarness(root: externalRoot)
        let externalBundle = externalRoot.appendingPathComponent(
            record.bundleKey, isDirectory: true)
        try FileManager.default.copyItem(at: sourceBundle, to: externalBundle)
        // 模拟另一台主机 M1 Max 写下的绝对源路径：发现必须只采信 manifest 内容。
        let foreignPath = "/Volumes/M1MaxHost/Firmware/UniversalMac_26.0_26A428_Restore.ipsw"
        try rewriteManifestSourcePath(
            bundle: externalBundle, sourcePath: foreignPath)

        // 陌生 index.json：引用不存在的包 + 错误的卷 UUID，必须一律忽略。
        let bogusKey = "pm-" + String(repeating: "f", count: 64)
        try writeRawExternalIndex(
            root: externalRoot,
            volumeUUID: "STALE-OTHER-VOLUME",
            relativePath: "StaleRoot",
            recordKeys: [bogusKey])

        let emptyInternal = try makeSandbox("portable-empty-internal")
        let reader = makeManager(root: emptyInternal, harness: harness)
        XCTAssertFalse(
            reader.entries.contains { $0.bundleKey == bogusKey },
            "陌生 index.json 中引用不存在目录的记录绝不能被采信")
        XCTAssertEqual(reader.entries.count, 1,
                       "只允许采信浅扫 + manifest 真实校验通过的外置包")
        XCTAssertEqual(reader.externalPrewarmCount, 1,
                       "浅扫并校验 manifest 后必须发现外置包")
        let discovered = try XCTUnwrap(reader.externalPrewarmRecords.first)
        XCTAssertEqual(discovered.bundleKey, record.bundleKey)
        XCTAssertEqual(discovered.effectiveStorageLocationKind,
                       .externalVolume)
        XCTAssertEqual(discovered.managedRoot?.volumeUUID, harness.volumeUUID)
        XCTAssertEqual(discovered.ipswPath, foreignPath,
                       "manifest 原样保留，但不用于绑定存储根")
        XCTAssertEqual(
            reader.bundleURL(forBundleKey: record.bundleKey)?.path,
            externalBundle.path)

        // 本机另一路径上的同一份固件必须按内容身份匹配（跨机即插即用）。
        let localDirectory = try makeSandbox("portable-local-ipsw")
        let localIPSW = localDirectory.appendingPathComponent(
            ipswURL.lastPathComponent)
        try FileManager.default.copyItem(at: ipswURL, to: localIPSW)
        XCTAssertEqual(
            reader.verificationState(forIPSWAt: localIPSW), .verified)
        XCTAssertEqual(
            reader.verifiedRecord(forIPSWAt: localIPSW)?.bundleKey,
            record.bundleKey)
        XCTAssertEqual(
            reader.record(forIPSWAt: localIPSW)?.bundleKey,
            record.bundleKey)
        XCTAssertEqual(
            reader.indexedRecord(forIPSWAt: localIPSW)?.bundleKey,
            record.bundleKey,
            "内容命中后必须在内存索引中绑定别名，后续路由零磁盘探测")
    }

    func testExternalDiscoveryRejectsCorruptBundle() async throws {
        let sourceRoot = try makeSandbox("corrupt-source")
        let source = makeManager(root: sourceRoot)
        let prewarmResult = await source.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        let sourceBundle = sourceRoot.appendingPathComponent(
            record.bundleKey, isDirectory: true)

        let externalRoot = try makeSandbox("corrupt-external")
        let harness = try ExternalHarness(root: externalRoot)
        let externalBundle = externalRoot.appendingPathComponent(
            record.bundleKey, isDirectory: true)
        try FileManager.default.copyItem(at: sourceBundle, to: externalBundle)
        try Data("tampered".utf8).write(
            to: externalBundle.appendingPathComponent("BuildManifest.plist"))

        let emptyInternal = try makeSandbox("corrupt-empty-internal")
        let reader = makeManager(root: emptyInternal, harness: harness)
        XCTAssertTrue(reader.externalPrewarmRecords.isEmpty)
        XCTAssertTrue(reader.entries.isEmpty)
        XCTAssertNil(reader.bundleURL(forBundleKey: record.bundleKey))
    }

    func testSameNameVolumeWithDifferentUUIDIsRejected() throws {
        let root = try makeSandbox("same-name-volume")
        let marker = ExternalPrewarmMarker(
            createdAt: Date(timeIntervalSince1970: 1),
            filesystem: .apfs)
        let volumeRoot = ExternalPrewarmRoot(
            url: root,
            filesystem: .apfs,
            mountPoint: root.deletingLastPathComponent().path,
            marker: marker,
            markerPath: ExternalPrewarmStore.markerURL(root).path)
        var environment = ExternalPrewarmEnvironment.production()
        environment.volumeFacts = { _ in
            ExternalPrewarmVolumeFacts(
                filesystemTypeName: "apfs",
                mountPoint: "/Volumes/MRA-Prewarm",
                isReadOnly: false,
                isLocal: true)
        }
        let prepared = ExternalPrewarmStore.prepare(
            configuration: ExternalPrewarmConfiguration(
                enabled: true, rootPath: root.path),
            environment: environment)
        XCTAssertTrue(prepared.isActive, "\(prepared)")
        _ = volumeRoot

        let mismatched = ExternalPrewarmManagedRootResolver.resolve(
            configuration: ExternalPrewarmConfiguration(
                enabled: true, rootPath: root.path),
            expectedVolumeUUID: "EXPECTED-DISK-UUID",
            environment: environment,
            volumeUUID: { _ in "DIFFERENT-DISK-UUID" })
        guard case .unavailable(let reason) = mismatched else {
            return XCTFail("同名卷（不同 UUID）必须拒绝：\(mismatched)")
        }
        XCTAssertTrue(reason.contains("同名卷") || reason.contains("身份"),
                      reason)

        let matched = ExternalPrewarmManagedRootResolver.resolve(
            configuration: ExternalPrewarmConfiguration(
                enabled: true, rootPath: root.path),
            expectedVolumeUUID: "EXPECTED-DISK-UUID",
            environment: environment,
            volumeUUID: { _ in "EXPECTED-DISK-UUID" })
        guard case .active(_, let descriptor) = matched else {
            return XCTFail("卷 UUID 一致时必须可用：\(matched)")
        }
        XCTAssertEqual(descriptor.volumeUUID, "EXPECTED-DISK-UUID")
        XCTAssertFalse(descriptor.relativePath.hasPrefix("/"))
    }

    func testOfflineExternalVolumeFallsBackToInternalBundleOnly()
        async throws {
        let internalRoot = try makeSandbox("fallback-internal")
        let manager = makeManager(root: internalRoot)
        let prewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        let internalBundle = internalRoot.appendingPathComponent(
            record.bundleKey, isDirectory: true)
        let externalRoot = try makeSandbox("fallback-external")
        let harness = try ExternalHarness(root: externalRoot)
        let externalBundle = externalRoot.appendingPathComponent(
            record.bundleKey, isDirectory: true)
        try FileManager.default.copyItem(
            at: internalBundle, to: externalBundle)

        let reader = makeManager(root: internalRoot, harness: harness)
        XCTAssertEqual(
            reader.bundleURL(forBundleKey: record.bundleKey)?.path,
            externalBundle.path)
        harness.online = false
        reader.refresh()
        XCTAssertTrue(reader.externalAvailabilityText.contains("离线"),
                      reader.externalAvailabilityText)
        XCTAssertEqual(
            reader.bundleURL(forBundleKey: record.bundleKey)?.path,
            internalBundle.path,
            "外置离线必须无缝退回内置可用包")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: externalBundle.path),
            "拔盘/离线绝不删除外置记录与目录")
        XCTAssertEqual(reader.entries.count, 1)
    }

    // MARK: - D-01 删除语义

    func testRemoveNormalReleaseDeletesBundleAndUpdatesIndex() async throws {
        let root = try makeSandbox("remove-normal")
        let manager = makeManager(root: root)
        let prewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        let bundle = root.appendingPathComponent(record.bundleKey)

        let outcome = manager.removeWithOutcome(bundleKey: record.bundleKey)
        guard case .removed(let reclaimed) = outcome else {
            return XCTFail("正常释放必须 .removed：\(outcome)")
        }
        XCTAssertGreaterThan(reclaimed, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.path))
        XCTAssertTrue(manager.entries.isEmpty)
        XCTAssertTrue(manager.indexedIPSWPaths.isEmpty)
        XCTAssertNil(manager.lastError)
        XCTAssertTrue(try readIndexRecords(root: root).isEmpty)

        // 重复释放：无记录且无目录 ⇒ 明确拒绝，绝不假成功。
        let repeated = await manager.removeAsyncWithOutcome(
            bundleKey: record.bundleKey)
        guard case .rejected(let reason) = repeated else {
            return XCTFail("重复释放必须 .rejected：\(repeated)")
        }
        XCTAssertFalse(reason.isEmpty)
        let repeatedBool = await manager.removeAsync(bundleKey: record.bundleKey)
        XCTAssertFalse(repeatedBool)
    }

    func testRemoveAsyncPrunesRecordAfterExternalDeletion() async throws {
        let root = try makeSandbox("remove-prune")
        let manager = makeManager(root: root)
        let prewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        let bundle = root.appendingPathComponent(record.bundleKey)
        try FileManager.default.removeItem(at: bundle)

        let outcome = await manager.removeAsyncWithOutcome(
            bundleKey: record.bundleKey)
        guard case .prunedMissingRecord = outcome else {
            return XCTFail("真实 ENOENT 必须摘除索引：\(outcome)")
        }
        XCTAssertTrue(manager.entries.isEmpty)
        XCTAssertFalse(
            manager.indexedIPSWPaths.contains(
                PrewarmRecordLookupIndex.canonicalPath(for: ipswURL)))
        XCTAssertTrue(try readIndexRecords(root: root).isEmpty)
        let secondRemoval = await manager.removeAsync(bundleKey: record.bundleKey)
        XCTAssertFalse(secondRemoval)
    }

    func testRemovePermissionErrorKeepsRecordInsteadOfPruning() async throws {
        let root = try makeSandbox("remove-eacces")
        let prewarmManager = makeManager(root: root)
        let prewarmResult = await prewarmManager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        environment.removeTree = { url, _, _ in
            throw PrewarmDeleteError.permissionDenied(url.path, EACCES)
        }
        let manager = PrewarmBundleManager(environment: environment)
        let bundle = root.appendingPathComponent(record.bundleKey)

        let outcome = manager.removeWithOutcome(bundleKey: record.bundleKey)
        guard case .rejected(let reason) = outcome else {
            return XCTFail("EACCES 必须拒绝且保留记录：\(outcome)")
        }
        XCTAssertTrue(reason.contains("权限") || reason.contains("删除"),
                      reason)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
        XCTAssertEqual(manager.entries.count, 1)
        XCTAssertEqual(try readIndexRecords(root: root).count, 1)
        XCTAssertNotNil(manager.record(forIPSWAt: ipswURL))
    }

    func testRemoveIndexWriteFailureReturnsRetryableFailureAndKeepsMemory()
        async throws {
        let root = try makeSandbox("remove-index-fail")
        let manager = makeManager(root: root)
        let prewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        let bundle = root.appendingPathComponent(record.bundleKey)
        let indexURL = root.appendingPathComponent("index.json")
        XCTAssertEqual(setImmutable(indexURL, true), 0,
                       "测试必须能把索引锁成不可写")

        let outcome = manager.removeWithOutcome(bundleKey: record.bundleKey)
        guard case .partialIndexWriteFailed(let reason) = outcome else {
            setImmutable(indexURL, false)
            return XCTFail("目录已删但索引写失败必须返回可重试失败：\(outcome)")
        }
        XCTAssertTrue(reason.contains("索引"), reason)
        XCTAssertTrue((manager.lastError ?? "").contains("索引"),
                      manager.lastError ?? "nil")
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.path))
        XCTAssertEqual(
            manager.entries.count, 1,
            "索引写失败时绝不能先改内存再假装成功")
        XCTAssertTrue(
            manager.indexedIPSWPaths.contains(
                PrewarmRecordLookupIndex.canonicalPath(for: ipswURL)))
        XCTAssertEqual(try readIndexRecords(root: root).count, 1,
                       "目录已删但索引未写回：记录必须保留在磁盘索引中")
        XCTAssertFalse(
            manager.remove(bundleKey: record.bundleKey),
            "D-01：同步 remove 在索引写失败时同样必须返回 false")

        // 可重试：恢复写权限后再次释放会走 ENOENT 摘除索引。
        XCTAssertEqual(setImmutable(indexURL, false), 0)
        let retried = await manager.removeAsyncWithOutcome(
            bundleKey: record.bundleKey)
        guard case .prunedMissingRecord = retried else {
            return XCTFail("恢复索引可写后重试必须成功摘除：\(retried)")
        }
        XCTAssertTrue(manager.entries.isEmpty)
        XCTAssertTrue(try readIndexRecords(root: root).isEmpty)
    }

    func testRemoveExternalRecordWhileOfflineRejectsAndKeepsRecord()
        async throws {
        let internalRoot = try makeSandbox("offline-remove-internal")
        let externalRoot = try makeSandbox("offline-remove-external")
        let harness = try ExternalHarness(root: externalRoot)
        harness.policy = .externalNewOnly
        let manager = makeManager(root: internalRoot, harness: harness)
        let prewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        XCTAssertEqual(record.effectiveStorageLocationKind, .externalVolume)
        let externalBundle = externalRoot.appendingPathComponent(
            record.bundleKey)
        harness.online = false

        let outcome = await manager.removeAsyncWithOutcome(
            bundleKey: record.bundleKey)
        guard case .rejected(let reason) = outcome else {
            return XCTFail("卷离线绝不能误判 ENOENT：\(outcome)")
        }
        XCTAssertTrue(reason.contains("离线") || reason.contains("未挂载"),
                      reason)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: externalBundle.path))
        XCTAssertEqual(manager.entries.count, 1)
        XCTAssertEqual(try readIndexRecords(root: internalRoot).count, 1,
                       "离线时绝不删除外置记录")
    }

    func testRemoveInternalRecordNeverTouchesSameKeyExternalCopy()
        async throws {
        let internalRoot = try makeSandbox("isolate-internal")
        let manager = makeManager(root: internalRoot)
        let prewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        let internalBundle = internalRoot.appendingPathComponent(
            record.bundleKey)
        let externalRoot = try makeSandbox("isolate-external")
        let harness = try ExternalHarness(root: externalRoot)
        let externalBundle = externalRoot.appendingPathComponent(
            record.bundleKey)
        try FileManager.default.copyItem(
            at: internalBundle, to: externalBundle)
        let reader = makeManager(root: internalRoot, harness: harness)

        let outcome = reader.removeWithOutcome(bundleKey: record.bundleKey)
        guard case .removed = outcome else {
            return XCTFail("内置记录正常释放：\(outcome)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: internalBundle.path))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: externalBundle.path),
            "异盘同名（同内容）缓存必须隔离，绝不连带删除")
        XCTAssertEqual(reader.entries.count, 1)
        XCTAssertEqual(
            reader.entries.first?.effectiveStorageLocationKind,
            .externalVolume,
            "内存索引必须立即切换到仍存在的同键外置副本")
        XCTAssertEqual(
            reader.bundleURL(forBundleKey: record.bundleKey)?.path,
            externalBundle.path)
    }

    func testRemoveRejectedWhileRestoreSessionActive() async throws {
        let root = try makeSandbox("remove-busy")
        var busy = true
        let manager = makeManager(
            root: root, operationBusy: { busy })
        let prewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        let bundle = root.appendingPathComponent(record.bundleKey)
        let outcome = manager.removeWithOutcome(bundleKey: record.bundleKey)
        guard case .rejected(let reason) = outcome else {
            return XCTFail("活动恢复中必须拒绝删除：\(outcome)")
        }
        XCTAssertTrue(reason.contains("恢复") || reason.contains("进行中"),
                      reason)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
        busy = false
        XCTAssertTrue(manager.remove(bundleKey: record.bundleKey))
    }

    func testRemoveExternalBundleOnlineDeletesAndCleansPortableIndex()
        async throws {
        let internalRoot = try makeSandbox("ext-remove-internal")
        let externalRoot = try makeSandbox("ext-remove-external")
        let harness = try ExternalHarness(root: externalRoot)
        harness.policy = .externalNewOnly
        let manager = makeManager(root: internalRoot, harness: harness)
        let prewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        XCTAssertEqual(record.effectiveStorageLocationKind, .externalVolume)
        let externalBundle = externalRoot.appendingPathComponent(
            record.bundleKey)
        XCTAssertTrue(FileManager.default.fileExists(atPath: externalBundle.path))

        let outcome = await manager.removeAsyncWithOutcome(
            bundleKey: record.bundleKey)
        guard case .removed(let reclaimed) = outcome else {
            return XCTFail("外置在线正常释放：\(outcome)")
        }
        XCTAssertGreaterThan(reclaimed, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: externalBundle.path))
        XCTAssertTrue(manager.entries.isEmpty)
        XCTAssertTrue(try readIndexRecords(root: internalRoot).isEmpty)
        XCTAssertTrue(try readRawExternalIndex(root: externalRoot).bundleKeys.isEmpty)
        XCTAssertNil(manager.bundleURL(forBundleKey: record.bundleKey))
    }

    func testRemoveExternalRecordPrunesAfterExternalDeletion() async throws {
        let internalRoot = try makeSandbox("ext-prune-internal")
        let externalRoot = try makeSandbox("ext-prune-external")
        let harness = try ExternalHarness(root: externalRoot)
        harness.policy = .externalNewOnly
        let manager = makeManager(root: internalRoot, harness: harness)
        let prewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        try FileManager.default.removeItem(
            at: externalRoot.appendingPathComponent(record.bundleKey))

        let outcome = await manager.removeAsyncWithOutcome(
            bundleKey: record.bundleKey)
        guard case .prunedMissingRecord = outcome else {
            return XCTFail("外置目录真实 ENOENT 必须摘除索引：\(outcome)")
        }
        XCTAssertTrue(manager.entries.isEmpty)
        XCTAssertTrue(try readIndexRecords(root: internalRoot).isEmpty)
        XCTAssertTrue(try readRawExternalIndex(root: externalRoot).bundleKeys.isEmpty)
    }

    // MARK: - D-04 一键迁移事务

    func testMigrationMovesAllInternalBundlesAndReclaimsInternal()
        async throws {
        let internalRoot = try makeSandbox("migrate-internal")
        let secondIPSW = try makeFixtureIPSW(
            named: "UniversalMac_26.1_26B100_Restore.ipsw",
            marker: "secondary")
        let manager = makeManager(root: internalRoot)
        let firstPrewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let first = try XCTUnwrap(firstPrewarmResult)
        let secondPrewarmResult = await manager.prewarm(ipswURL: secondIPSW)
        let second = try XCTUnwrap(secondPrewarmResult)
        let externalRoot = try makeSandbox("migrate-external")
        let harness = try ExternalHarness(root: externalRoot)

        let migrated = makeManager(root: internalRoot, harness: harness)
        let outcome = await migrated.migrateInternalBundlesToExternal(
            bundleKeys: [first.bundleKey, second.bundleKey])
        XCTAssertEqual(outcome.failedCount, 0, "\(outcome.messages)")
        XCTAssertEqual(outcome.migratedCount, 2)
        XCTAssertGreaterThan(outcome.reclaimedInternalBytes, 0)

        for key in [first.bundleKey, second.bundleKey] {
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: internalRoot.appendingPathComponent(key).path),
                "全部成功后才释放内置源包：\(key)")
            XCTAssertTrue(
                FileManager.default.fileExists(
                    atPath: externalRoot.appendingPathComponent(key).path))
        }
        migrated.refresh()
        XCTAssertEqual(migrated.internalPrewarmCount, 0)
        XCTAssertEqual(migrated.externalPrewarmCount, 2)
        XCTAssertEqual(migrated.internalPrewarmBytes, 0)
        let records = try readIndexRecords(root: internalRoot)
        XCTAssertEqual(records.count, 2)
        XCTAssertTrue(records.allSatisfy {
            $0.effectiveStorageLocationKind == .externalVolume
        })
        let externalIndex = try readRawExternalIndex(root: externalRoot)
        XCTAssertEqual(externalIndex.volumeUUID, harness.volumeUUID)
        XCTAssertEqual(Set(externalIndex.bundleKeys),
                       Set([first.bundleKey, second.bundleKey]))
        XCTAssertFalse(externalIndex.relativePath.hasPrefix("/"))
    }

    func testMigrationRefusesWhileRestoreBusyAndKeepsAllInternal()
        async throws {
        let internalRoot = try makeSandbox("migrate-busy-internal")
        var busy = false
        let manager = makeManager(
            root: internalRoot, operationBusy: { busy })
        let prewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        let externalRoot = try makeSandbox("migrate-busy-external")
        let harness = try ExternalHarness(root: externalRoot)
        harness.online = true
        busy = true
        let migrating = makeManager(
            root: internalRoot,
            harness: harness,
            operationBusy: { busy })
        let outcome = await migrating.migrateInternalBundlesToExternal(
            bundleKeys: [record.bundleKey])
        XCTAssertTrue(
            outcome.messages.joined().contains("拒绝")
                || outcome.messages.joined().contains("进行中"),
            "\(outcome.messages)")
        XCTAssertEqual(outcome.migratedCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: internalRoot.appendingPathComponent(
                record.bundleKey).path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: externalRoot.appendingPathComponent(
                record.bundleKey).path))
    }

    func testMigrationKeepsAllInternalCopiesWhenOneItemFailsThenRetries()
        async throws {
        let internalRoot = try makeSandbox("migrate-retry-internal")
        let secondIPSW = try makeFixtureIPSW(
            named: "UniversalMac_26.1_26B100_Restore.ipsw",
            marker: "secondary")
        let manager = makeManager(root: internalRoot)
        let firstPrewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let first = try XCTUnwrap(firstPrewarmResult)
        let secondPrewarmResult = await manager.prewarm(ipswURL: secondIPSW)
        let second = try XCTUnwrap(secondPrewarmResult)
        let externalRoot = try makeSandbox("migrate-retry-external")
        let harness = try ExternalHarness(root: externalRoot)
        let failBox = FailureBox(failingBundleKey: first.bundleKey)

        var environment = PrewarmBundleEnvironment(rootURL: internalRoot)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        environment.externalRootStateProvider = { harness.state() }
        environment.externalWritePolicy = { harness.policy }
        environment.copyBundleTree = { source, destination in
            if source.lastPathComponent == failBox.failingBundleKey {
                throw PrewarmBundleError.publishFailed("injected migration copy failure")
            }
            try FileManager.default.copyItem(at: source, to: destination)
        }
        let migrating = PrewarmBundleManager(environment: environment)

        let failed = await migrating.migrateInternalBundlesToExternal(
            bundleKeys: [first.bundleKey, second.bundleKey])
        XCTAssertGreaterThan(failed.failedCount, 0, "\(failed.messages)")
        XCTAssertEqual(failed.reclaimedInternalBytes, 0)
        for key in [first.bundleKey, second.bundleKey] {
            XCTAssertTrue(
                FileManager.default.fileExists(
                    atPath: internalRoot.appendingPathComponent(key).path),
                "任一失败都必须保留全部内置可用副本：\(key)")
        }

        // 失败可重试：第二次全部成功后释放内置源包。
        failBox.failingBundleKey = nil
        let retried = await migrating.migrateInternalBundlesToExternal(
            bundleKeys: [first.bundleKey, second.bundleKey])
        XCTAssertEqual(retried.failedCount, 0, "\(retried.messages)")
        XCTAssertEqual(retried.migratedCount, 2)
        XCTAssertGreaterThan(retried.reclaimedInternalBytes, 0)
        for key in [first.bundleKey, second.bundleKey] {
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: internalRoot.appendingPathComponent(key).path))
        }
    }

    func testMigrationRefusesInsufficientExternalSpace() async throws {
        let internalRoot = try makeSandbox("migrate-space-internal")
        let manager = makeManager(root: internalRoot)
        let prewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        let externalRoot = try makeSandbox("migrate-space-external")
        let harness = try ExternalHarness(root: externalRoot)
        harness.availableBytes = 1024
        let migrating = makeManager(root: internalRoot, harness: harness)
        let outcome = await migrating.migrateInternalBundlesToExternal(
            bundleKeys: [record.bundleKey])
        XCTAssertTrue(
            outcome.messages.joined().contains("空间")
                || outcome.messages.joined().contains("不足"),
            "\(outcome.messages)")
        XCTAssertEqual(outcome.migratedCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: internalRoot.appendingPathComponent(record.bundleKey).path))
    }

    func testMigrationRefusesOfflineVolume() async throws {
        let internalRoot = try makeSandbox("migrate-offline-internal")
        let manager = makeManager(root: internalRoot)
        let prewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        let externalRoot = try makeSandbox("migrate-offline-external")
        let harness = try ExternalHarness(root: externalRoot)
        harness.online = false
        let migrating = makeManager(root: internalRoot, harness: harness)
        let outcome = await migrating.migrateInternalBundlesToExternal(
            bundleKeys: [record.bundleKey])
        XCTAssertTrue(
            outcome.messages.joined().contains("离线")
                || outcome.messages.joined().contains("不可用"),
            "\(outcome.messages)")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: internalRoot.appendingPathComponent(record.bundleKey).path))
    }

    func testMigrationRefusesCorruptDestinationConflict() async throws {
        let internalRoot = try makeSandbox("migrate-conflict-internal")
        let manager = makeManager(root: internalRoot)
        let prewarmResult = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmResult)
        let externalRoot = try makeSandbox("migrate-conflict-external")
        let harness = try ExternalHarness(root: externalRoot)
        let conflict = externalRoot.appendingPathComponent(record.bundleKey)
        try FileManager.default.createDirectory(
            at: conflict, withIntermediateDirectories: true)
        try Data("junk".utf8).write(
            to: conflict.appendingPathComponent("junk.bin"))
        let migrating = makeManager(root: internalRoot, harness: harness)
        let outcome = await migrating.migrateInternalBundlesToExternal(
            bundleKeys: [record.bundleKey])
        XCTAssertGreaterThan(outcome.failedCount, 0, "\(outcome.messages)")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: internalRoot.appendingPathComponent(record.bundleKey).path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: conflict.appendingPathComponent("junk.bin").path),
            "冲突目标绝不覆盖/删除")
    }

    // MARK: - 设置页 UI 契约

    func testExternalPrewarmSettingsRemovesPlaceholderAndExposesRealActions()
        throws {
        let view = try source(
            "Sources/DeviceCapturePrototype/R11ExternalPrewarmSettingsView.swift")
        let structRange = try XCTUnwrap(
            view.range(of: "struct R11ExternalPrewarmSettingsView"))
        let viewBody = String(view[structRange.lowerBound...])
        for placeholder in [
            "仅资格/标记", "不落外置盘", "只登记资格/标记",
            "外置盘只登记资格",
        ] {
            XCTAssertFalse(
                viewBody.contains(placeholder),
                "外置预热设置页不得再展示占位文案：\(placeholder)")
        }
        XCTAssertTrue(viewBody.contains("一键迁移内置预热包到外置盘"))
        XCTAssertTrue(viewBody.contains("仅后续新增存外置盘"))
        XCTAssertTrue(viewBody.contains("migrateAllInternalBundlesToExternal")
                      || viewBody.contains("migrateInternalBundlesToExternal"))
        XCTAssertTrue(viewBody.contains("confirmationDialog"))
        XCTAssertTrue(viewBody.contains("migrationFraction")
                      || viewBody.contains("isMigratingPrewarmBundles"))
        XCTAssertTrue(viewBody.contains("internalPrewarmCount"))
        XCTAssertTrue(viewBody.contains("externalPrewarmCount"))
        XCTAssertTrue(viewBody.contains("外置离线")
                      || viewBody.contains("externalAvailabilityText"))
        // 既有稳定 identifier 必须保留。
        for identifier in [
            "r11-external-prewarm-toggle",
            "r11-external-prewarm-validate",
            "r11-external-prewarm-storage",
            "r11-external-prewarm-status",
            "r11-external-prewarm-feedback",
        ] {
            XCTAssertTrue(view.contains(identifier), identifier)
        }
    }

    func testPrewarmEngineSettingsShowsSplitStorageCounts() throws {
        let view = try source(
            "Sources/DeviceCapturePrototype/PrewarmEngineSettingsView.swift")
        for marker in [
            "internalPrewarmCount", "externalPrewarmCount",
            "internalPrewarmBytes", "externalPrewarmBytes",
            "外置", "内置",
        ] {
            XCTAssertTrue(view.contains(marker),
                          "预热引擎设置必须分别展示内置/外置数量与体积：\(marker)")
        }
        XCTAssertTrue(
            view.contains("removeAsyncWithOutcome")
                || view.contains("removeAsync"),
            "释放入口必须走统一删除语义")
    }

    // MARK: - 夹具 / 工具

    private func makeManager(
        root: URL,
        harness: ExternalHarness? = nil,
        operationBusy: (() -> Bool)? = nil
    ) -> PrewarmBundleManager {
        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.availableBytes = { url in
            if let harness,
               url.standardizedFileURL.path.hasPrefix(harness.root.path) {
                return harness.availableBytes
            }
            return 200 * 1024 * 1024 * 1024
        }
        environment.operationBusy = operationBusy ?? { false }
        environment.volumeIsOnline = { _ in true }
        if let harness {
            environment.externalRootStateProvider = { harness.state() }
            environment.externalWritePolicy = { harness.policy }
        }
        return PrewarmBundleManager(environment: environment)
    }

    private func makeSandbox(_ label: String) throws -> URL {
        let url = sandbox.appendingPathComponent(
            "\(label)-\(UUID().uuidString)",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true)
        return url
    }

    private func makeFixtureIPSW(
        named name: String,
        marker: String = "primary"
    ) throws -> URL {
        let sourceDirectory = sandbox.appendingPathComponent(
            "fixture-src-\(UUID().uuidString)",
            isDirectory: true)
        let payloadDirectory = sourceDirectory.appendingPathComponent(
            "Payload", isDirectory: true)
        let firmwareDirectory = sourceDirectory.appendingPathComponent(
            "Firmware", isDirectory: true)
        try FileManager.default.createDirectory(
            at: payloadDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: firmwareDirectory, withIntermediateDirectories: true)
        try fixtureManifestData.write(
            to: sourceDirectory.appendingPathComponent("BuildManifest.plist"))
        try Data(repeating: 0xA5, count: 64 * 1024).write(
            to: payloadDirectory.appendingPathComponent("Core.dmg"))
        try Data("iboot".utf8).write(
            to: firmwareDirectory.appendingPathComponent("iBoot"))
        try Data(marker.utf8).write(
            to: firmwareDirectory.appendingPathComponent("Marker.txt"))
        let bootability = sourceDirectory.appendingPathComponent(
            "BootabilityBundle/Restore", isDirectory: true)
        try FileManager.default.createDirectory(
            at: bootability.appendingPathComponent(
                "Bootability/BootabilityBrain.framework", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>RestoreBehavior</key><string>Erase</string></dict></plist>
        """.utf8).write(
            to: bootability.appendingPathComponent("Restore.plist"))
        let archive = sandbox.appendingPathComponent(name)
        try Self.runDitto(["-c", "-k", sourceDirectory.path, archive.path])
        return archive
    }

    private static func runDitto(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        let errorPipe = Pipe()
        process.standardError = errorPipe
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "ditto",
                code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: String(
                        decoding: data, as: UTF8.self),
                ])
        }
    }

    private func readIndexRecords(
        root: URL
    ) throws -> [PrewarmBundleRecord] {
        let indexURL = root.appendingPathComponent("index.json")
        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            return []
        }
        let data = try Data(contentsOf: indexURL)
        let object = try JSONSerialization.jsonObject(with: data)
        let recordsObject = try XCTUnwrap(
            (object as? [String: Any])?["records"])
        let recordsData = try JSONSerialization.data(withJSONObject: recordsObject)
        return try JSONDecoder().decode(
            [PrewarmBundleRecord].self, from: recordsData)
    }

    private struct RawExternalIndex {
        let volumeUUID: String
        let relativePath: String
        let bundleKeys: [String]
    }

    private func readRawExternalIndex(root: URL) throws -> RawExternalIndex {
        let indexURL = root.appendingPathComponent("index.json")
        let data = try Data(contentsOf: indexURL)
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let volumeUUID = try XCTUnwrap(object["volumeUUID"] as? String)
        let relativePath = try XCTUnwrap(
            object["managedRootRelativePath"] as? String)
        let recordsObject = try XCTUnwrap(object["records"] as? [[String: Any]])
        let keys = recordsObject.compactMap { $0["bundleKey"] as? String }
        return RawExternalIndex(
            volumeUUID: volumeUUID,
            relativePath: relativePath,
            bundleKeys: keys)
    }

    private func writeRawExternalIndex(
        root: URL,
        volumeUUID: String,
        relativePath: String,
        recordKeys: [String]
    ) throws {
        let records: [[String: Any]] = recordKeys.map { key in
            [
                "bundleKey": key,
                "ipswPath": "/Volumes/OtherHost/\(key).ipsw",
                "ipswSize": 123,
                "ipswSHA256": String(repeating: "a", count: 64),
                "createdAt": 0.0,
                "unpackDuration": 0.0,
                "diskBytes": 123,
                "buildManifestSHA256": String(repeating: "b", count: 64),
            ]
        }
        let object: [String: Any] = [
            "schemaVersion": 1,
            "volumeUUID": volumeUUID,
            "managedRootRelativePath": relativePath,
            "records": records,
        ]
        let data = try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys])
        try data.write(
            to: root.appendingPathComponent("index.json"), options: .atomic)
    }

    private func rewriteManifestSourcePath(
        bundle: URL,
        sourcePath: String
    ) throws {
        let original = try PrewarmIntegrityChecker.readManifest(from: bundle)
        let rewritten = PrewarmManifest(
            schemaVersion: original.schemaVersion,
            bundleKey: original.bundleKey,
            sourceIPSWPath: sourcePath,
            sourceIPSPSize: original.sourceIPSPSize,
            sourceIPSWSHA256: original.sourceIPSWSHA256,
            sourceIPSWSampleDigest: original.sourceIPSWSampleDigest,
            unpackDuration: original.unpackDuration,
            diskBytes: original.diskBytes,
            createdAt: original.createdAt,
            buildManifestSHA256: original.buildManifestSHA256,
            coreImageBaseline: original.coreImageBaseline,
            entries: original.entries)
        try PrewarmIntegrityChecker.writeManifest(rewritten, to: bundle)
    }

    private func setImmutable(_ url: URL, _ immutable: Bool) -> Int32 {
        url.path.withCString { pointer in
            chflags(pointer, immutable ? UInt32(UF_IMMUTABLE) : 0)
        }
    }

    private func source(_ relative: String) throws -> String {
        let appRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(
            contentsOf: appRoot.appendingPathComponent(relative),
            encoding: .utf8)
    }
}

// MARK: - 外置受管根测试夹具

private final class ExternalHarness: @unchecked Sendable {
    let root: URL
    var volumeUUID: String
    var relativePath: String
    var online: Bool
    var expectedVolumeUUID: String?
    var policy: PrewarmExternalWritePolicy = .internalDefault
    var availableBytes: Int64? = 200 * 1024 * 1024 * 1024

    init(
        root: URL,
        volumeUUID: String = "EXTERNAL-UUID-R113110",
        online: Bool = true
    ) throws {
        self.root = root
        self.volumeUUID = volumeUUID
        self.relativePath = root.lastPathComponent
        self.online = online
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
    }

    var descriptor: PrewarmManagedRootDescriptor {
        PrewarmManagedRootDescriptor(
            volumeUUID: volumeUUID,
            relativePath: relativePath,
            displayName: "MRA 外置预热盘")
    }

    var rootObject: ExternalPrewarmRoot {
        ExternalPrewarmRoot(
            url: root,
            filesystem: .apfs,
            mountPoint: root.deletingLastPathComponent().path,
            marker: ExternalPrewarmMarker(
                createdAt: Date(timeIntervalSince1970: 1),
                filesystem: .apfs),
            markerPath: ExternalPrewarmStore.markerURL(root).path)
    }

    func state() -> ExternalPrewarmManagedRootState {
        guard online else {
            return .unavailable(reason: "外置盘离线或未挂载，记录保留。")
        }
        if let expectedVolumeUUID, expectedVolumeUUID != volumeUUID {
            return .unavailable(
                reason: "外置卷身份与已保存配置不一致（同名卷已拒绝）。")
        }
        return .active(root: rootObject, descriptor: descriptor)
    }
}

private final class FailureBox: @unchecked Sendable {
    var failingBundleKey: String?
    init(failingBundleKey: String?) {
        self.failingBundleKey = failingBundleKey
    }
}
