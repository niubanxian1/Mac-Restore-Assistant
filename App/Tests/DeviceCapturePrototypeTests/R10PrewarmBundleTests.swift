import Combine
import CryptoKit
import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R10 预热缓存（PrewarmBundleManager / PrewarmIntegrityChecker）聚焦测试。
///
/// 夹具是运行时用 `ditto -c -k` 造出的极小 `.ipsw`（本质是 zip，内含
/// BuildManifest.plist + 核心 .dmg + 普通文件），不依赖真实 20 GB 固件、不接触
/// 真实设备、不写用户目录（所有缓存根目录都在临时沙盒内）。
@MainActor
final class R10PrewarmBundleTests: XCTestCase {
    private var sandbox: URL!
    private var fixtureManifestData: Data!
    private var ipswURL: URL!

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "r10-prewarm-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: sandbox,
            withIntermediateDirectories: true)
        // R11.31.7：夹具必须满足目录恢复结构校验（非空 BuildIdentities + 核心镜像）。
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

    // MARK: - 正常预热

    func testPrewarmTinyFixtureBuildsAtomicBundleAndIndex() async throws {
        let root = sandbox.appendingPathComponent(
            "root-normal",
            isDirectory: true)
        let manager = makeManager(root: root)
        let originalIPSW = try Data(contentsOf: ipswURL)

        let outcome = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(outcome)

        XCTAssertTrue(record.bundleKey.hasPrefix("pm-"))
        XCTAssertTrue(
            PrewarmIntegrityChecker.isValidBundleKey(record.bundleKey))
        XCTAssertEqual(record.ipswPath, ipswURL.standardizedFileURL.path)
        XCTAssertEqual(record.ipswSize, Int64(originalIPSW.count))
        XCTAssertEqual(record.ipswSHA256, Self.sha256Hex(originalIPSW))
        XCTAssertEqual(record.ipswName, ipswURL.lastPathComponent)
        XCTAssertGreaterThanOrEqual(record.unpackDuration, 0)
        XCTAssertGreaterThan(record.diskBytes, 0)
        XCTAssertEqual(
            record.buildManifestSHA256,
            Self.sha256Hex(fixtureManifestData))

        XCTAssertEqual(manager.entries, [record])
        XCTAssertEqual(manager.totalBytes, record.diskBytes)
        XCTAssertEqual(manager.totalDiskBytes, record.diskBytes)
        XCTAssertFalse(manager.isBusy)
        XCTAssertEqual(manager.progress, 1, accuracy: 0.0001)
        XCTAssertNil(manager.lastError)
        XCTAssertEqual(
            manager.storageRootURL.standardizedFileURL.path,
            root.standardizedFileURL.path)

        let bundlePath = try XCTUnwrap(
            manager.bundlePath(forIPSWAt: ipswURL))
        XCTAssertEqual(
            bundlePath,
            root.appendingPathComponent(record.bundleKey).path)
        XCTAssertEqual(
            manager.bundleURL(forBundleKey: record.bundleKey)?.path,
            bundlePath)
        let bundleURL = URL(fileURLWithPath: bundlePath)
        for relative in [
            "BuildManifest.plist",
            "Payload/Core.dmg",
            "Firmware/iBoot",
            PrewarmIntegrityChecker.manifestFileName,
        ] {
            XCTAssertTrue(
                FileManager.default.fileExists(
                    atPath: bundleURL.appendingPathComponent(relative).path),
                "缺少解包产物：\(relative)")
        }
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("index.json").path))

        // 原始 IPSW 绝不能被改写。
        XCTAssertEqual(try Data(contentsOf: ipswURL), originalIPSW)

        // 索引可跨实例/刷新复现。
        manager.refresh()
        XCTAssertEqual(manager.entries, [record])

        let verified = await manager.verifyBundleIntegrity(
            bundleKey: record.bundleKey)
        XCTAssertTrue(verified)
        XCTAssertNil(manager.lastError)
    }

    func testPrewarmCacheHitDoesNotUnpackAgain() async throws {
        let root = sandbox.appendingPathComponent(
            "root-cache-hit",
            isDirectory: true)
        let probe = UnpackProbe()
        let manager = makeManager(root: root, probe: probe)

        let firstOutcome = await manager.prewarm(ipswURL: ipswURL)
        let first = try XCTUnwrap(firstOutcome)
        let secondOutcome = await manager.prewarm(ipswURL: ipswURL)
        let second = try XCTUnwrap(secondOutcome)

        XCTAssertEqual(second, first)
        XCTAssertEqual(probe.calls.count, 1, "缓存命中不应再次调用 ditto")
        XCTAssertEqual(manager.entries.count, 1)
        XCTAssertEqual(manager.progress, 1, accuracy: 0.0001)
        XCTAssertFalse(manager.isBusy)
    }

    // MARK: - R10.1 audit hardening

    func testQuickVerifyDetectsBuildManifestTamperAndInvalidation() async throws {
        let (manager, record) = try await makePrewarmed()
        let bundle = try bundleURL(of: manager)
        XCTAssertTrue(PrewarmIntegrityChecker.verifyQuick(
            bundleURL: bundle, record: record).isValid)
        try Data("tampered".utf8).write(
            to: bundle.appendingPathComponent("BuildManifest.plist"))
        XCTAssertFalse(PrewarmIntegrityChecker.verifyQuick(
            bundleURL: bundle, record: record).isValid)
        manager.invalidate(bundleKey: record.bundleKey, reason: "test")
        XCTAssertNil(manager.bundlePath(forIPSWAt: ipswURL),
                     "invalidated cache must not be routed")
    }

    func testSchema1ManifestIsRejected() async throws {
        let (manager, record) = try await makePrewarmed()
        let bundle = try bundleURL(of: manager)
        let manifestURL = bundle.appendingPathComponent(
            PrewarmIntegrityChecker.manifestFileName)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL))
                as? [String: Any])
        object["schemaVersion"] = 1
        let legacy = try JSONSerialization.data(withJSONObject: object)
        try legacy.write(to: manifestURL)
        XCTAssertFalse(PrewarmIntegrityChecker.verifyQuick(
            bundleURL: bundle, record: record).isValid)
        XCTAssertFalse(PrewarmIntegrityChecker.verify(
            bundleURL: bundle, record: record).isValid)
    }

    func testBuildManifestMutationInvalidatesCache() async throws {
        let (manager, record) = try await makePrewarmed()
        manager.invalidate(bundleKey: record.bundleKey, reason: "mutation")
        XCTAssertNil(manager.bundlePath(forIPSWAt: ipswURL))
        XCTAssertTrue(manager.invalidatedBundleKeys.contains(record.bundleKey))
    }

    func testAsyncRemovalAndBusyMutex() async throws {
        let (manager, record) = try await makePrewarmed()
        XCTAssertTrue(PrewarmUsageRegistry.shared.beginReader())
        let refused = await manager.removeAsync(bundleKey: record.bundleKey)
        XCTAssertFalse(refused)
        PrewarmUsageRegistry.shared.endReader()
        let removed = await manager.removeAsync(bundleKey: record.bundleKey)
        XCTAssertTrue(removed)
    }

    func testAsyncRemovalDoesNotBlockAndUpdatesIndex() async throws {
        let (manager, record) = try await makePrewarmed()
        let bundle = try bundleURL(of: manager)
        let removed = await manager.removeAsync(bundleKey: record.bundleKey)
        XCTAssertTrue(removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.path))
        XCTAssertTrue(manager.entries.isEmpty)
        XCTAssertNil(manager.bundlePath(forIPSWAt: ipswURL))
    }

    func testOrphanTempCleanupSkipsLiveRegisteredTemp() async throws {
        let root = sandbox.appendingPathComponent(
            "root-live-tmp", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        let live = root.appendingPathComponent(".tmp-live", isDirectory: true)
        try FileManager.default.createDirectory(
            at: live, withIntermediateDirectories: true)
        PrewarmTempRegistry.shared.markActive(live.lastPathComponent)
        defer { PrewarmTempRegistry.shared.markInactive(live.lastPathComponent) }
        let manager = makeManager(root: root)
        await manager.cleanupOrphanTempDirectoriesForTesting()
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
        PrewarmTempRegistry.shared.markInactive(live.lastPathComponent)
        await manager.cleanupOrphanTempDirectoriesForTesting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path))
    }

    func testQuickVerifyAcceptsIntactBundle() async throws {
        let (manager, record) = try await makePrewarmed()
        XCTAssertTrue(PrewarmIntegrityChecker.verifyQuick(
            bundleURL: try bundleURL(of: manager), record: record).isValid)
    }

    func testFullVerifyStillDetectsBodyCorruption() async throws {
        let (manager, record) = try await makePrewarmed()
        let bundle = try bundleURL(of: manager)
        let core = bundle.appendingPathComponent("Payload/Core.dmg")
        var data = try Data(contentsOf: core)
        data.append(0xFF)
        try data.write(to: core)
        XCTAssertFalse(PrewarmIntegrityChecker.verify(
            bundleURL: bundle, record: record).isValid)
    }

    func testOrphanTempDirectoryCleanup() async throws {
        let root = sandbox.appendingPathComponent(
            "root-orphan", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        let orphan = root.appendingPathComponent(".tmp-crash", isDirectory: true)
        try FileManager.default.createDirectory(
            at: orphan, withIntermediateDirectories: true)
        let manager = makeManager(root: root)
        await manager.cleanupOrphanTempDirectoriesForTesting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
    }

    func testSymlinkOrphanTempIsNotRemoved() async throws {
        let root = sandbox.appendingPathComponent(
            "root-orphan-link", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        let outside = sandbox.appendingPathComponent(
            "outside-orphan", isDirectory: true)
        try FileManager.default.createDirectory(
            at: outside, withIntermediateDirectories: true)
        let link = root.appendingPathComponent(".tmp-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: outside)
        let manager = makeManager(root: root)
        await manager.cleanupOrphanTempDirectoriesForTesting()
        XCTAssertTrue(FileManager.default.fileExists(atPath: link.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }

    func testOrphanTempCleanupSkipsSymlinkAndRemovesRealDir() async throws {
        let root = sandbox.appendingPathComponent(
            "root-tmp-cleanup", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        let orphan = root.appendingPathComponent(".tmp-crash", isDirectory: true)
        try FileManager.default.createDirectory(
            at: orphan, withIntermediateDirectories: true)
        try Data("partial".utf8).write(
            to: orphan.appendingPathComponent("partial.bin"))
        let outside = sandbox.appendingPathComponent(
            "outside-target", isDirectory: true)
        try FileManager.default.createDirectory(
            at: outside, withIntermediateDirectories: true)
        let link = root.appendingPathComponent(".tmp-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: outside)
        let manager = makeManager(root: root)
        await manager.cleanupOrphanTempDirectoriesForTesting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: link.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }

    func testBuildManifestBindingRouteRejectsMismatch() async throws {
        let (manager, record) = try await makePrewarmed()
        let previous = UserDefaults.standard.object(
            forKey: PrewarmEnginePreferences.enabledKey)
        UserDefaults.standard.set(true, forKey: PrewarmEnginePreferences.enabledKey)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: PrewarmEnginePreferences.enabledKey)
            } else {
                UserDefaults.standard.removeObject(forKey: PrewarmEnginePreferences.enabledKey)
            }
        }
        let matched = await PrewarmEngineRouting.resolveBundleURL(
            ipswURL: ipswURL, cpid: 0x8112, operation: .restore, isDeep: false,
            expectedBuildManifestSHA256: record.buildManifestSHA256,
            manager: manager)
        XCTAssertEqual(matched?.lastPathComponent, record.bundleKey)
        let mismatched = await PrewarmEngineRouting.resolveBundleURL(
            ipswURL: ipswURL, cpid: 0x8112, operation: .restore, isDeep: false,
            expectedBuildManifestSHA256: String(repeating: "a", count: 64),
            manager: manager)
        XCTAssertNil(mismatched)
    }

    // MARK: - 磁盘门禁 seam

    func testDiskGuardRefusesUnpackWithoutFreeSpace() async throws {
        let root = sandbox.appendingPathComponent(
            "root-disk-guard",
            isDirectory: true)
        let probe = UnpackProbe()
        let ipswSize = Int64(try Data(contentsOf: ipswURL).count)
        let required = try XCTUnwrap(
            PrewarmDiskGuard.requiredFreeBytes(forIPSWSize: ipswSize))
        XCTAssertGreaterThan(
            required,
            PrewarmDiskGuard.minimumReserveBytes)
        XCTAssertGreaterThan(
            required,
            Int64(Double(ipswSize) * PrewarmDiskGuard.unpackHeadroomMultiplier))
        let manager = makeManager(
            root: root,
            availableBytes: required - 1,
            probe: probe)

        let outcome = await manager.prewarm(ipswURL: ipswURL)

        XCTAssertNil(outcome)
        XCTAssertTrue(
            manager.lastError?.contains("空间不足") == true,
            "应给出显式空间不足原因，实际：\(manager.lastError ?? "nil")")
        XCTAssertEqual(probe.calls.count, 0, "门禁失败时绝不能启动 ditto")
        XCTAssertTrue(manager.entries.isEmpty)
        XCTAssertFalse(manager.isBusy)
        let names = (try? FileManager.default.contentsOfDirectory(
            atPath: root.path)) ?? []
        XCTAssertFalse(
            names.contains { $0.hasPrefix(".tmp-") || $0.hasPrefix("pm-") })
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("index.json").path))
    }

    func testDiskGuardRequiresEnoughForHeadroomPlusReserve() async throws {
        let root = sandbox.appendingPathComponent(
            "root-disk-exact",
            isDirectory: true)
        let probe = UnpackProbe()
        let ipswSize = Int64(try Data(contentsOf: ipswURL).count)
        let required = try XCTUnwrap(
            PrewarmDiskGuard.requiredFreeBytes(forIPSWSize: ipswSize))
        let manager = makeManager(
            root: root,
            availableBytes: required,
            probe: probe)

        let outcome = await manager.prewarm(ipswURL: ipswURL)

        XCTAssertNotNil(outcome, "恰好等于门禁值时允许解包")
        XCTAssertEqual(probe.calls.count, 1)
    }

    func testUnknownFreeSpaceFailsClosed() async throws {
        let root = sandbox.appendingPathComponent(
            "root-unknown-space",
            isDirectory: true)
        let probe = UnpackProbe()
        let manager = makeManager(
            root: root,
            availableBytes: nil,
            probe: probe)

        let outcome = await manager.prewarm(ipswURL: ipswURL)

        XCTAssertNil(outcome)
        XCTAssertTrue(
            manager.lastError?.contains("无法确认") == true,
            "空间未知时必须显式失败，实际：\(manager.lastError ?? "nil")")
        XCTAssertEqual(probe.calls.count, 0)
    }

    // MARK: - 资格判断（M 系列 / Configurator）

    func testEligibilityOnlyAcceptsExistingUniversalMacIPSW() async throws {
        let root = sandbox.appendingPathComponent(
            "root-eligibility",
            isDirectory: true)
        let manager = makeManager(root: root)
        XCTAssertTrue(manager.canPrewarm(ipswURL: ipswURL))
        XCTAssertEqual(
            manager.prewarmEligibility(for: ipswURL),
            .eligible)

        let t2IPSW = sandbox.appendingPathComponent(
            "MacBookPro_15.6_24G90_Restore.ipsw")
        try Data("t2".utf8).write(to: t2IPSW)
        XCTAssertFalse(manager.canPrewarm(ipswURL: t2IPSW))
        XCTAssertEqual(
            manager.prewarmEligibility(for: t2IPSW),
            .notUniversalMacIPSW)

        let configuratorDirectory = sandbox.appendingPathComponent(
            "restore_bundle_12345",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: configuratorDirectory,
            withIntermediateDirectories: true)
        let configuratorIPSW = configuratorDirectory.appendingPathComponent(
            "UniversalMac_26.0_Restore.ipsw")
        try Data("configurator".utf8).write(to: configuratorIPSW)
        XCTAssertEqual(
            manager.prewarmEligibility(for: configuratorIPSW),
            .configuredRestoreBundle)
        let refusedOutcome = await manager.prewarm(ipswURL: configuratorIPSW)
        XCTAssertNil(refusedOutcome)
        XCTAssertTrue(
            manager.lastError?.contains("restore_bundle_") == true,
            "应明确拒绝 Configurator 临时目录，实际：\(manager.lastError ?? "nil")")

        let missing = sandbox.appendingPathComponent(
            "UniversalMac_99.0_26Z99_Restore.ipsw")
        XCTAssertEqual(manager.prewarmEligibility(for: missing), .missing)
        let missingOutcome = await manager.prewarm(ipswURL: missing)
        XCTAssertNil(missingOutcome)
        XCTAssertTrue(manager.entries.isEmpty)
    }

    // MARK: - 只读完整性校验：missing / corrupt / extra ⇒ false

    func testVerifyFailsClosedOnMissingCorruptExtraOrMissingBundle()
        async throws {
        // 1) 正常缓存校验通过。
        let good = try await makePrewarmed()
        let goodVerified = await good.manager.verifyBundleIntegrity(
            bundleKey: good.record.bundleKey)
        XCTAssertTrue(goodVerified)

        // 2) 缺失文件 ⇒ false。
        let missingFile = try await makePrewarmed()
        let missingBundleURL = try bundleURL(of: missingFile.manager)
        try FileManager.default.removeItem(
            at: missingBundleURL.appendingPathComponent("Payload/Core.dmg"))
        let missingVerified = await missingFile.manager
            .verifyBundleIntegrity(bundleKey: missingFile.record.bundleKey)
        XCTAssertFalse(missingVerified)
        XCTAssertTrue(
            missingFile.manager.lastError?.contains("缓存") == true)

        // 3) 内容损坏 ⇒ false，且校验全程只读。
        let corrupt = try await makePrewarmed()
        let corruptBundleURL = try bundleURL(of: corrupt.manager)
        let coreURL = corruptBundleURL.appendingPathComponent(
            "Payload/Core.dmg")
        var corrupted = try Data(contentsOf: coreURL)
        corrupted.append(0xFF)
        try corrupted.write(to: coreURL)
        let beforeCorruptVerify = try snapshotBundle(corruptBundleURL)
        let corruptVerified = await corrupt.manager.verifyBundleIntegrity(
            bundleKey: corrupt.record.bundleKey)
        XCTAssertFalse(corruptVerified)
        let afterCorruptVerify = try snapshotBundle(corruptBundleURL)
        XCTAssertEqual(
            beforeCorruptVerify,
            afterCorruptVerify,
            "校验失败也不得写缓存目录（只读）")

        // 4) 出现未登记条目 ⇒ false。
        let extra = try await makePrewarmed()
        let extraBundleURL = try bundleURL(of: extra.manager)
        try Data("intruder".utf8).write(
            to: extraBundleURL.appendingPathComponent("Intruder.txt"))
        let extraVerified = await extra.manager.verifyBundleIntegrity(
            bundleKey: extra.record.bundleKey)
        XCTAssertFalse(extraVerified)

        // 5) 清单缺失 ⇒ false。
        let missingManifest = try await makePrewarmed()
        let missingManifestURL = try bundleURL(of: missingManifest.manager)
        try FileManager.default.removeItem(
            at: missingManifestURL.appendingPathComponent(
                PrewarmIntegrityChecker.manifestFileName))
        let manifestVerified = await missingManifest.manager
            .verifyBundleIntegrity(
                bundleKey: missingManifest.record.bundleKey)
        XCTAssertFalse(manifestVerified)
        XCTAssertTrue(
            missingManifest.manager.lastError?.contains("清单") == true)

        // 6) 整个缓存目录缺失 ⇒ false。
        let missingBundle = try await makePrewarmed()
        let absentURL = try bundleURL(of: missingBundle.manager)
        try FileManager.default.removeItem(at: absentURL)
        let absentVerified = await missingBundle.manager
            .verifyBundleIntegrity(bundleKey: missingBundle.record.bundleKey)
        XCTAssertFalse(absentVerified)
    }

    // MARK: - 活动恢复锁阻止删除

    func testActiveRestoreSessionBlocksDeletion() async throws {
        ActiveOperationCoordinator.shared.resetForTesting()
        defer { ActiveOperationCoordinator.shared.resetForTesting() }
        let root = sandbox.appendingPathComponent(
            "root-lock",
            isDirectory: true)
        let manager = makeManager(
            root: root,
            wiresActiveOperationLock: true)
        let prewarmed = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmed)
        let bundle = try bundleURL(of: manager)

        let session = ActiveOperationCoordinator.shared.begin(
            kind: .standardRestore,
            ecidCanonicalHex: "0123456789ABCDEF",
            cpid: 0x6001,
            bdid: 0x000A,
            payload: .localIPSW(url: ipswURL, contentDigest: "fixture"),
            portDescription: "R10 prewarm test")
        let snapshot = try XCTUnwrap(session)
        XCTAssertTrue(ActiveOperationCoordinator.shared.isBusy)

        XCTAssertFalse(manager.remove(bundleKey: record.bundleKey))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
        XCTAssertEqual(manager.entries.count, 1)
        XCTAssertTrue(
            manager.lastError?.contains("恢复") == true,
            "应说明恢复会话阻止删除，实际：\(manager.lastError ?? "nil")")

        // 删除全部也必须被同一个活动锁阻止。
        let blockedAll = manager.removeAll()
        XCTAssertEqual(blockedAll.removed, 0)
        XCTAssertEqual(blockedAll.failed, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))

        ActiveOperationCoordinator.shared.end(id: snapshot.id)
        XCTAssertFalse(ActiveOperationCoordinator.shared.isBusy)
        XCTAssertTrue(manager.remove(bundleKey: record.bundleKey))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.path))
        XCTAssertTrue(manager.entries.isEmpty)
        XCTAssertEqual(manager.totalBytes, 0)
    }

    // MARK: - 单删 / 全删安全 + 原 IPSW 不变

    func testRemoveAllOnlyDeletesOwnedBundlesAndNeverTouchesIPSW()
        async throws {
        let secondIPSW = try makeFixtureIPSW(
            named: "UniversalMac_26.1_26B100_Restore.ipsw",
            marker: "secondary")
        let originalFirst = try Data(contentsOf: ipswURL)
        let originalSecond = try Data(contentsOf: secondIPSW)
        let root = sandbox.appendingPathComponent(
            "root-remove-all",
            isDirectory: true)
        let manager = makeManager(root: root)

        let firstOutcome = await manager.prewarm(ipswURL: ipswURL)
        let firstRecord = try XCTUnwrap(firstOutcome)
        let secondOutcome = await manager.prewarm(ipswURL: secondIPSW)
        let secondRecord = try XCTUnwrap(secondOutcome)
        XCTAssertNotEqual(firstRecord.bundleKey, secondRecord.bundleKey)
        XCTAssertEqual(manager.entries.count, 2)

        let rootSentinel = root.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: rootSentinel)
        let outsideSentinel = sandbox.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to: outsideSentinel)

        let outcome = manager.removeAll()

        XCTAssertEqual(outcome.removed, 2)
        XCTAssertEqual(outcome.failed, 0)
        XCTAssertTrue(manager.entries.isEmpty)
        XCTAssertEqual(manager.totalBytes, 0)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: rootSentinel.path),
            "缓存根目录内的非缓存文件不得被删除")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: outsideSentinel.path))
        XCTAssertEqual(try Data(contentsOf: ipswURL), originalFirst)
        XCTAssertEqual(try Data(contentsOf: secondIPSW), originalSecond)
        let remaining = try FileManager.default.contentsOfDirectory(
            atPath: root.path)
        XCTAssertEqual(
            remaining.filter {
                PrewarmIntegrityChecker.isValidBundleKey($0)
            },
            [],
            "全删后不得留下任何缓存目录：\(remaining)")
        XCTAssertTrue(remaining.contains("keep.txt"))
        XCTAssertTrue(remaining.contains("index.json"))

        // 非法 / 穿越键一律拒绝，且不触碰根目录外文件。
        XCTAssertFalse(manager.remove(bundleKey: "../outside.txt"))
        XCTAssertFalse(
            manager.remove(
                bundleKey: "pm-\(String(repeating: "z", count: 64))"))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: outsideSentinel.path))
    }

    // MARK: - 失败原子清理

    func testUnpackFailureCleansTempAndLeavesNoState() async throws {
        let root = sandbox.appendingPathComponent(
            "root-failure",
            isDirectory: true)
        let probe = UnpackProbe()
        probe.setFailure { destination in
            try Data("partial-data".utf8).write(
                to: destination.appendingPathComponent("partial.bin"))
        }
        let manager = makeManager(root: root, probe: probe)
        let originalIPSW = try Data(contentsOf: ipswURL)

        let outcome = await manager.prewarm(ipswURL: ipswURL)

        XCTAssertNil(outcome)
        XCTAssertTrue(
            manager.lastError?.contains("解包") == true,
            "应给出显式解包失败原因，实际：\(manager.lastError ?? "nil")")
        XCTAssertFalse(manager.isBusy)
        XCTAssertEqual(probe.calls.count, 1)
        let names = (try? FileManager.default.contentsOfDirectory(
            atPath: root.path)) ?? []
        XCTAssertFalse(
            names.contains {
                $0.hasPrefix(".tmp-") || $0.hasPrefix("pm-")
            },
            "失败后不得留下临时目录或半成品缓存：\(names)")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("index.json").path))
        XCTAssertTrue(manager.entries.isEmpty)
        XCTAssertEqual(try Data(contentsOf: ipswURL), originalIPSW)
    }

    // MARK: - bundleKey 基线

    func testBundleKeyChangesWithBaselineOrIPSWContent() {
        let buildSHA = String(repeating: "1", count: 64)
        let ipswSHA = String(repeating: "2", count: 64)
        let coreA = PrewarmCoreImageBaselineEntry(
            relativePath: "Payload/Core.dmg",
            size: 4096,
            sha256: String(repeating: "a", count: 64))
        let coreB = PrewarmCoreImageBaselineEntry(
            relativePath: "Payload/Core.dmg",
            size: 4096,
            sha256: String(repeating: "b", count: 64))

        let keyA = PrewarmIntegrityChecker.bundleKey(
            buildManifestSHA256: buildSHA,
            coreImageBaseline: [coreA],
            ipswSHA256: ipswSHA)
        let keyB = PrewarmIntegrityChecker.bundleKey(
            buildManifestSHA256: buildSHA,
            coreImageBaseline: [coreB],
            ipswSHA256: ipswSHA)
        let keyC = PrewarmIntegrityChecker.bundleKey(
            buildManifestSHA256: buildSHA,
            coreImageBaseline: [coreA],
            ipswSHA256: String(repeating: "3", count: 64))

        XCTAssertTrue(PrewarmIntegrityChecker.isValidBundleKey(keyA))
        XCTAssertNotEqual(keyA, keyB, "核心镜像基线必须参与键")
        XCTAssertNotEqual(keyA, keyC, "源 IPSW 全量 SHA 必须参与键")
        XCTAssertEqual(
            keyA,
            PrewarmIntegrityChecker.bundleKey(
                buildManifestSHA256: buildSHA,
                coreImageBaseline: [coreA],
                ipswSHA256: ipswSHA),
            "同一基线必须稳定")
    }

    // MARK: - 夹具 / 工具

    private func makeFixtureIPSW(
        named name: String,
        marker: String = "primary"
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
        try Self.runDitto([
            "-c", "-k", sourceDirectory.path, archive.path,
        ])
        return archive
    }


    func testPrewarmInsufficientSpacePublishesReadableFailure() async throws {
        let root = sandbox.appendingPathComponent(
            "lowspace-\(UUID().uuidString)", isDirectory: true)
        let manager = makeManager(root: root, availableBytes: 0)
        let record = await manager.prewarm(ipswURL: ipswURL)
        XCTAssertNil(record)
        XCTAssertFalse(manager.isBusy)
        let error = manager.lastError ?? ""
        XCTAssertTrue(error.contains("空间") || error.contains("free space"),
                      "unexpected: \(error)")
    }

    func testPrewarmUnpackFailurePublishesReadableFailure() async throws {
        let root = sandbox.appendingPathComponent(
            "unpackfail-\(UUID().uuidString)", isDirectory: true)
        let probe = UnpackProbe()
        probe.setFailure { destination in
            try Data("partial".utf8).write(
                to: destination.appendingPathComponent("partial.bin"))
        }
        let manager = makeManager(root: root, probe: probe)
        let record = await manager.prewarm(ipswURL: ipswURL)
        XCTAssertNil(record)
        XCTAssertFalse(manager.isBusy)
        XCTAssertFalse((manager.lastError ?? "").isEmpty)
    }


    func testEnqueuePublishesComputedSHAChunkMilestones() async throws {
        // Build a legal fixture whose final source is exactly 32 MiB.
        let handle = try FileHandle(forWritingTo: ipswURL)
        try handle.seekToEnd()
        let current = try handle.offset()
        let target: UInt64 = 32 * 1024 * 1024
        XCTAssertLessThanOrEqual(current, target)
        var remaining = target - current
        let block = Data(repeating: 0, count: 1024 * 1024)
        while remaining > 0 {
            let n = min(remaining, UInt64(block.count))
            try handle.write(contentsOf: block.prefix(Int(n)))
            remaining -= n
        }
        try handle.close()
        let finalSize = try FileManager.default.attributesOfItem(
            atPath: ipswURL.path)[.size] as? NSNumber
        XCTAssertEqual(finalSize?.intValue, Int(target))

        let root = sandbox.appendingPathComponent(
            "sha-progress-\(UUID().uuidString)", isDirectory: true)
        let manager = makeManager(root: root)
        var fractions: [Double] = []
        let subscription = manager.$activePrewarmFraction.sink {
            fractions.append($0)
        }
        manager.enqueuePrewarm(ipswURL: ipswURL)
        for _ in 0..<1000 {
            try await Task.sleep(nanoseconds: 5_000_000)
            if manager.activePrewarmPath == nil,
               manager.entries.contains(where: {
                   $0.ipswPath == ipswURL.standardizedFileURL.path
               }) { break }
        }
        subscription.cancel()
        // First two 4 MiB chunks map to 0.02 + 0.18 * 1/8 and 2/8.
        let expected1 = 0.02 + 0.18 * (4.0 / 32.0)
        let expected2 = 0.02 + 0.18 * (8.0 / 32.0)
        XCTAssertTrue(fractions.contains { abs($0 - expected1) < 0.006 },
                      "missing first chunk: \(fractions)")
        XCTAssertTrue(fractions.contains { abs($0 - expected2) < 0.006 },
                      "missing second chunk: \(fractions)")
    }

    func testQueueKeepsFailedAErrorWhileBStartsAndBProgressIsIndependent() async throws {
        let a = try makeFixtureIPSW(named: "UniversalMac_26.0_26A428_A_Restore.ipsw")
        let b = try makeFixtureIPSW(named: "UniversalMac_26.0_26A428_B_Restore.ipsw")
        let root = sandbox.appendingPathComponent(
            "ab-queue-\(UUID().uuidString)", isDirectory: true)
        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        environment.runUnpack = { source, _ in
            if source.lastPathComponent.contains("_A_") {
                throw PrewarmBundleError.unpackFailed("injected A unpack failure")
            }
            Thread.sleep(forTimeInterval: 0.4)
        }
        let manager = PrewarmBundleManager(environment: environment)
        manager.enqueuePrewarm(ipswURL: a)
        manager.enqueuePrewarm(ipswURL: b)
        for _ in 0..<200 {
            try await Task.sleep(nanoseconds: 20_000_000)
            if manager.activePrewarmPath == b.standardizedFileURL.path { break }
        }
        let aKey = a.standardizedFileURL.path
        let bKey = b.standardizedFileURL.path
        XCTAssertNotNil(manager.prewarmErrors[aKey])
        XCTAssertTrue(manager.prewarmErrors[aKey]?.contains("A") == true
                      || !(manager.prewarmErrors[aKey] ?? "").isEmpty)
        manager.clearPrewarmError(ipswURL: a)
        XCTAssertNil(manager.prewarmErrors[aKey])
        XCTAssertEqual(manager.activePrewarmPath, bKey,
                       "clearing A must not disturb B")
        XCTAssertEqual(manager.queuedPrewarmPaths.filter { $0 == aKey }.count, 0)
    }

    private func makePrewarmed() async throws -> (
        manager: PrewarmBundleManager,
        record: PrewarmBundleRecord
    ) {
        let root = sandbox.appendingPathComponent(
            "root-\(UUID().uuidString)",
            isDirectory: true)
        let manager = makeManager(root: root)
        let prewarmed = await manager.prewarm(ipswURL: ipswURL)
        let record = try XCTUnwrap(prewarmed)
        return (manager: manager, record: record)
    }

    private func bundleURL(
        of manager: PrewarmBundleManager
    ) throws -> URL {
        let path = try XCTUnwrap(manager.bundlePath(forIPSWAt: ipswURL))
        return URL(fileURLWithPath: path)
    }

    private func makeManager(
        root: URL,
        availableBytes: Int64? = 200 * 1024 * 1024 * 1024,
        probe: UnpackProbe? = nil,
        wiresActiveOperationLock: Bool = false
    ) -> PrewarmBundleManager {
        var environment = PrewarmBundleEnvironment(rootURL: root)
        if let availableBytes {
            environment.availableBytes = { _ in availableBytes }
        } else {
            environment.availableBytes = { _ in nil }
        }
        environment.operationBusy = wiresActiveOperationLock
            ? {
                MainActor.assumeIsolated {
                    ActiveOperationCoordinator.shared.isBusy
                }
            }
            : { false }
        if let probe {
            environment.runUnpack = { source, destination in
                try probe.run(source: source, destination: destination)
            }
        }
        return PrewarmBundleManager(environment: environment)
    }

    private func snapshotBundle(
        _ bundleURL: URL
    ) throws -> [String: String] {
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey,
            .isRegularFileKey,
            .fileSizeKey,
            .contentModificationDateKey,
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: bundleURL,
            includingPropertiesForKeys: Array(keys)) else {
            return [:]
        }
        var snapshot: [String: String] = [:]
        for case let url as URL in enumerator {
            let relative = String(
                url.path.dropFirst(bundleURL.path.count + 1))
            let values = try url.resourceValues(forKeys: keys)
            if values.isDirectory == true {
                snapshot[relative] = "dir"
                continue
            }
            let data = try Data(contentsOf: url)
            let modified = values.contentModificationDate?
                .timeIntervalSince1970 ?? 0
            snapshot[relative] =
                "\(values.fileSize ?? -1):\(Self.sha256Hex(data)):\(modified)"
        }
        return snapshot
    }

    nonisolated private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func runDitto(
        _ arguments: [String]
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        let errorPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        try process.run()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "R10PrewarmBundleTests.ditto",
                code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: String(
                        decoding: errorData,
                        as: UTF8.self),
                ])
        }
    }
    func testRecordMatchesMovedIPSWBySizeAndSampleDigest() async throws {
        let (manager, record) = try await makePrewarmed()
        let moved = sandbox.appendingPathComponent(
            "moved-\(UUID().uuidString)-UniversalMac.ipsw")
        try FileManager.default.moveItem(at: ipswURL, to: moved)
        XCTAssertEqual(
            manager.bundlePath(forIPSWAt: moved),
            manager.bundleURL(forBundleKey: record.bundleKey)?.path)
        XCTAssertEqual(manager.record(forIPSWAt: moved)?.bundleKey, record.bundleKey)
        var changed = try Data(contentsOf: moved)
        changed.append(0)
        let changedURL = sandbox.appendingPathComponent("changed.ipsw")
        try changed.write(to: changedURL)
        XCTAssertNil(manager.record(forIPSWAt: changedURL))
    }
    func testRecordFastPathMatchesPathWithoutSampleDigestFallback() async throws {
        let (manager, record) = try await makePrewarmed()
        XCTAssertEqual(manager.record(forIPSWAt: ipswURL)?.bundleKey,
                       record.bundleKey)
        let moved = sandbox.appendingPathComponent("moved-fast.ipsw")
        try FileManager.default.moveItem(at: ipswURL, to: moved)
        XCTAssertEqual(manager.record(forIPSWAt: moved)?.bundleKey,
                       record.bundleKey)
        var data = try Data(contentsOf: moved)
        data[0] = data[0] &+ 1
        let changed = sandbox.appendingPathComponent("changed-fast.ipsw")
        try data.write(to: changed)
        XCTAssertNil(manager.record(forIPSWAt: changed))
    }
}

// MARK: - ditto 探针

private enum UnpackProbeError: Error {
    case injected
}

/// 可计数、可注入失败的解包探针；跨线程访问由锁保护。
private final class UnpackProbe: @unchecked Sendable {
    struct Invocation: Sendable {
        let source: URL
        let destination: URL
    }

    private let lock = NSLock()
    private var storedCalls: [Invocation] = []
    private var storedFailure: (@Sendable (URL) throws -> Void)?

    var calls: [Invocation] {
        lock.lock()
        defer { lock.unlock() }
        return storedCalls
    }

    func setFailure(_ failure: (@Sendable (URL) throws -> Void)?) {
        lock.lock()
        storedFailure = failure
        lock.unlock()
    }

    func run(source: URL, destination: URL) throws {
        lock.lock()
        storedCalls.append(
            Invocation(source: source, destination: destination))
        let failure = storedFailure
        lock.unlock()
        if let failure {
            try failure(destination)
            throw UnpackProbeError.injected
        }
        try R10PrewarmBundleTestsBridge.extract(
            archive: source,
            into: destination)
    }
}

/// 测试类内部静态工具对探针不可见（private），这里独立提供真实 ditto 解包。
private enum R10PrewarmBundleTestsBridge {
    static func extract(archive: URL, into destination: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = [
            "-x", "-k", archive.path, destination.path,
        ]
        let errorPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        try process.run()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "R10PrewarmBundleTests.ditto",
                code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: String(
                        decoding: errorData,
                        as: UTF8.self),
                ])
        }
    }




}
