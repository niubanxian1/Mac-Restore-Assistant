import Darwin
import Foundation
import XCTest

@testable import DeviceCapturePrototype

/// R11.31.10 Track B：Apple Configurator 清理加固。
///
/// 覆盖三条需求：
/// 1. D-02：活跃进程完整名单（含 `mra-deep-restore-helper`）、进程扫描失败
///    fail-closed、跨进程租约/在制事务/UNKNOWN 门禁、删除期间排斥新 Restore、
///    绝不触碰 MRA 在制任务目录与原始日志归档；
/// 2. `DeviceService/Data/tmp/TemporaryItems` 的精确安全纳入（只删可识别残留、
///    未知条目保留并提示、绝不清空整个 `Data/tmp`）；
/// 3. D-03：后台递归统计真实逻辑/已分配字节，替换目录 `st_size`。
///
/// 所有用例只使用临时目录夹具，绝不接触真实 Configurator 容器、真实租约路径
/// 或任何设备。临时目录夹具中的 `TemporaryItems` 用注入的同规则替代名：
/// macOS 对名为 `TemporaryItems` 的目录本身有 TCC 保护（未授予完全磁盘访问时
/// `opendir` 直接 EPERM），生产路径恒为精确的 `.../Data/tmp/TemporaryItems`。
@MainActor
final class R11_31_10ConfiguratorCleanerTests: XCTestCase {
    // MARK: - 源码定位（仅用于 UI 装配契约的源码检查）

    private var appRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // DeviceCapturePrototypeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // App
    }

    private var sourceRoot: URL {
        appRoot.appendingPathComponent("Sources/DeviceCapturePrototype")
    }

    private func source(_ name: String) throws -> String {
        try String(
            contentsOf: sourceRoot.appendingPathComponent(name),
            encoding: .utf8)
    }

    // MARK: - 记录器（注入闭包的可观测副作用）

    private final class Recorder {
        var beginExclusionCount = 0
        var endExclusionCount = 0
        var exclusionSnapshotAtRemoval: (begin: Int, end: Int)?
        var measuredOnMainThread: [Bool] = []
        var measuredPaths: [String] = []
    }

    // MARK: - 夹具

    private func makeTemporaryDirectory(
        _ label: String = "R1131_10"
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "\(label)-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func setModificationTimes(root: URL, age: TimeInterval) {
        let oldDate = Date().addingTimeInterval(-age)
        if let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]) {
            for case let child as URL in enumerator {
                try? FileManager.default.setAttributes(
                    [.modificationDate: oldDate],
                    ofItemAtPath: child.path)
            }
        }
        try? FileManager.default.setAttributes(
            [.modificationDate: oldDate],
            ofItemAtPath: root.path)
    }

    /// 在 `parent` 下创建带内容的直接子目录；默认把整棵树做成超过冷却期的旧目录。
    private func makeResidualDirectory(
        in parent: URL,
        name: String,
        age: TimeInterval = 3600,
        files: [String: Data] = [:]
    ) throws -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        for (relativePath, data) in files {
            let file = url.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try data.write(to: file)
        }
        setModificationTimes(root: url, age: age)
        return url
    }

    private func parent(
        _ id: RestoreBundleParentID,
        _ url: URL
    ) -> RestoreBundleParent {
        RestoreBundleParent(id: id, url: url)
    }

    private func makeEnvironment(
        parents: [RestoreBundleParent],
        now: @escaping () -> Date = { Date() },
        currentUID: @escaping () -> UInt32 = { UInt32(getuid()) },
        processNames: @escaping () -> [String]? = { [] },
        operation: @escaping () -> String? = { nil },
        parentAccess: @escaping (URL) -> RestoreBundleParentAccess = {
            RestoreBundlePOSIX.liveParentAccess($0)
        },
        fullDiskAccess: @escaping () -> RestoreBundleFullDiskAccessState = {
            .notRequired
        },
        removeTree: @escaping (URL, UInt64, UInt64) throws -> Int64 = {
            url, device, inode in
            try RestoreBundleTreeRemoval.remove(
                at: url,
                expectedDevice: device,
                expectedInode: inode)
        },
        protectedRoots: [URL] = [],
        temporaryItemsURL: @escaping (URL) -> URL = {
            $0.appendingPathComponent(
                "TemporaryItemsUnderTest",
                isDirectory: true)
        },
        restoreGate: @escaping () -> RestoreBundleRestoreGate = { .clear },
        beginDeletionExclusion: @escaping () -> RestoreBundleDeletionExclusion = {
            .acquired
        },
        endDeletionExclusion: @escaping () -> Void = {},
        measureDirectory: @escaping (URL) -> ConfiguratorDirectorySizeEstimate = {
            RestoreBundlePOSIX.estimateDirectorySize(at: $0)
        }
    ) -> RestoreBundleCleaner.Environment {
        RestoreBundleCleaner.Environment(
            parents: parents,
            now: now,
            currentUID: currentUID,
            processNames: processNames,
            operation: operation,
            parentAccess: parentAccess,
            fullDiskAccess: fullDiskAccess,
            removeTree: removeTree,
            protectedRoots: protectedRoots,
            temporaryItemsURL: temporaryItemsURL,
            restoreGate: restoreGate,
            beginDeletionExclusion: beginDeletionExclusion,
            endDeletionExclusion: endDeletionExclusion,
            measureDirectory: measureDirectory)
    }

    private static func isForeignOwner(
        _ reason: RestoreBundleRejectionReason
    ) -> Bool {
        if case .foreignOwner = reason { return true }
        return false
    }

    // MARK: - D-02 活跃进程名单（RED→GREEN 阶段 1）

    /// D-02：`mra-deep-restore-helper` 必须与 cfgutil / Apple Configurator /
    /// DeviceService 并列进入活跃进程门禁；命中时一律拒绝删除。
    func testD02DeepRestoreHelperActiveProcessBlocksCleanup() throws {
        let parentURL = try makeTemporaryDirectory("R1131_10Process")
        let bundle = try makeResidualDirectory(
            in: parentURL,
            name: "restore_bundle_helper_guard",
            files: ["payload.bin": Data(repeating: 0x5A, count: 128)])
        let helperPath = "/usr/local/bin/mra-deep-restore-helper"

        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)],
                processNames: { [helperPath] }))
        let scan = cleaner.scan()
        XCTAssertEqual(scan.processGate, .active(names: [helperPath]))
        XCTAssertFalse(scan.allowsDeletion)

        let report = cleaner.cleanAll()
        XCTAssertTrue(report.deletedItems.isEmpty)
        guard case .refused(.processActive(let names))? =
                report.items.first?.outcome else {
            return XCTFail("expected processActive refusal, got \(String(describing: report.items.first?.outcome))")
        }
        XCTAssertEqual(names, [helperPath])
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
    }

    /// 其它既有进程名仍然在名单内（回归）。
    func testD02ExistingProcessNamesStillBlockCleanup() throws {
        for processPath in [
            "/Applications/Apple Configurator.app/Contents/MacOS/Apple Configurator",
            "/usr/local/bin/cfgutil",
            "/usr/libexec/AMRestore",
        ] {
            let parentURL = try makeTemporaryDirectory("R1131_10ProcRegression")
            _ = try makeResidualDirectory(
                in: parentURL,
                name: "restore_bundle_regression",
                files: ["x.bin": Data("x".utf8)])
            let cleaner = RestoreBundleCleaner(
                environment: makeEnvironment(
                    parents: [parent(.userTemporaryDirectory, parentURL)],
                    processNames: { [processPath] }))
            XCTAssertEqual(
                cleaner.scan().processGate,
                .active(names: [processPath]),
                "process must stay monitored: \(processPath)")
            XCTAssertTrue(cleaner.cleanAll().deletedItems.isEmpty)
        }
    }

    /// 进程扫描失败（nil）必须 fail-closed：未知即拒绝删除。
    func testD02ProcessScanFailureFailsClosed() throws {
        let parentURL = try makeTemporaryDirectory("R1131_10ProcUnknown")
        let bundle = try makeResidualDirectory(
            in: parentURL,
            name: "restore_bundle_process_unknown",
            files: ["x.bin": Data("x".utf8)])
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)],
                processNames: { nil }))
        let scan = cleaner.scan()
        XCTAssertEqual(scan.processGate, .unknown)
        XCTAssertFalse(scan.allowsDeletion)
        let report = cleaner.cleanAll()
        XCTAssertTrue(report.deletedItems.isEmpty)
        XCTAssertEqual(
            report.items.first?.outcome,
            .refused(.processStateUnknown))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
    }

    // MARK: - D-02 跨进程恢复门禁 / 删除期独占

    /// 活跃租约、在制事务、UNKNOWN、状态无法确定：全部拒绝删除。
    func testD02RestoreGateBlocksDeletionForEveryUnsafeState() throws {
        let gates: [RestoreBundleRestoreGate] = [
            .leaseActive(reason: "lease"),
            .transactionInProgress(reason: "marker"),
            .unknownTransaction(reason: "unknown"),
            .inspectionFailed(reason: "unreadable"),
        ]
        for gate in gates {
            let parentURL = try makeTemporaryDirectory("R1131_10RestoreGate")
            let bundle = try makeResidualDirectory(
                in: parentURL,
                name: "restore_bundle_restore_gate",
                files: ["x.bin": Data("x".utf8)])
            let cleaner = RestoreBundleCleaner(
                environment: makeEnvironment(
                    parents: [parent(.userTemporaryDirectory, parentURL)],
                    restoreGate: { gate }))
            let scan = cleaner.scan()
            XCTAssertEqual(scan.restoreGate, gate)
            XCTAssertFalse(scan.allowsDeletion)
            let report = cleaner.cleanAll()
            XCTAssertTrue(report.deletedItems.isEmpty)
            XCTAssertEqual(
                report.items.first?.outcome,
                .refused(.restoreBlocked(gate)))
            XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
        }
    }

    /// 删除执行期间必须取得独占；无法取得时全部拒绝且不调用删除原语。
    func testD02DeletionExclusionFailureRefusesAllDeletion() throws {
        let parentURL = try makeTemporaryDirectory("R1131_10ExclusionFail")
        let bundle = try makeResidualDirectory(
            in: parentURL,
            name: "restore_bundle_exclusion",
            files: ["x.bin": Data("x".utf8)])
        let recorder = Recorder()
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)],
                removeTree: { _, _, _ in
                    XCTFail("removeTree must not run when exclusion failed")
                    return 0
                },
                beginDeletionExclusion: {
                    .failed(reason: "restore running")
                },
                endDeletionExclusion: { recorder.endExclusionCount += 1 }))
        let report = cleaner.cleanAll()
        XCTAssertTrue(report.deletedItems.isEmpty)
        XCTAssertEqual(
            report.items.first?.outcome,
            .refused(
                .deletionExclusionUnavailable(reason: "restore running")))
        XCTAssertEqual(recorder.endExclusionCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
    }

    /// 批量删除只取得一次独占，删除期间保持持有，结束后释放。
    func testD02DeletionHoldsExclusionAroundEveryRemovalAndReleases() throws {
        let parentURL = try makeTemporaryDirectory("R1131_10ExclusionHold")
        for name in ["restore_bundle_exclusion_a", "restore_bundle_exclusion_b"] {
            _ = try makeResidualDirectory(
                in: parentURL,
                name: name,
                files: ["x.bin": Data("x".utf8)])
        }
        let recorder = Recorder()
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)],
                removeTree: { url, device, inode in
                    if recorder.exclusionSnapshotAtRemoval == nil {
                        recorder.exclusionSnapshotAtRemoval = (
                            recorder.beginExclusionCount,
                            recorder.endExclusionCount)
                    }
                    return try RestoreBundleTreeRemoval.remove(
                        at: url,
                        expectedDevice: device,
                        expectedInode: inode)
                },
                beginDeletionExclusion: {
                    recorder.beginExclusionCount += 1
                    return .acquired
                },
                endDeletionExclusion: {
                    recorder.endExclusionCount += 1
                }))
        let report = cleaner.cleanAll()
        XCTAssertEqual(report.deletedItems.count, 2)
        XCTAssertEqual(recorder.beginExclusionCount, 1)
        XCTAssertEqual(recorder.endExclusionCount, 1)
        XCTAssertEqual(recorder.exclusionSnapshotAtRemoval?.begin, 1)
        XCTAssertEqual(recorder.exclusionSnapshotAtRemoval?.end, 0)
    }

    /// 生产门禁判定器与真实租约/事务目录（临时锁路径）的集成：
    /// 空闲 ⇒ clear；他人持有租约 ⇒ leaseActive；在制标记 ⇒ transactionInProgress；
    /// 未决事务 ⇒ unknownTransaction；事务目录不可读 ⇒ fail-closed。
    func testD02RestoreGateEvaluatorUsesLeaseMarkersAndTransactions() throws {
        let root = try makeTemporaryDirectory("R1131_10Lease")
        let lockURL = root.appendingPathComponent("MRA-Restore-Slot.lease")
        let observer = RestoreProcessLease(
            lockURL: lockURL,
            requiresProtectedParent: false,
            launchGrace: 0,
            checkOrphanCfgutil: false)
        let holder = RestoreProcessLease(
            lockURL: lockURL,
            requiresProtectedParent: false,
            launchGrace: 0,
            checkOrphanCfgutil: false)

        // 空闲：无锁持有、无标记、无事务。
        XCTAssertEqual(RestoreBundlePOSIX.leaseHeldIndicator(lockURL: lockURL), false)
        XCTAssertEqual(
            RestoreBundleRestoreGateEvaluator.evaluate(
                lease: observer,
                leaseHeldByAnotherProcess: false),
            .clear)
        // 探测失败必须 fail-closed。
        if case .inspectionFailed = RestoreBundleRestoreGateEvaluator.evaluate(
            lease: observer,
            leaseHeldByAnotherProcess: nil) {
        } else {
            XCTFail("unknown lease probe must fail closed")
        }

        // 其它实例持有权威租约。
        XCTAssertEqual(holder.acquire(), .acquired)
        XCTAssertEqual(RestoreBundlePOSIX.leaseHeldIndicator(lockURL: lockURL), true)
        guard case .leaseActive = RestoreBundleRestoreGateEvaluator.evaluate(
            lease: observer,
            leaseHeldByAnotherProcess: true) else {
            holder.release()
            return XCTFail("held lease must block cleanup")
        }
        // 本进程持有租约同样阻断。
        guard case .leaseActive = RestoreBundleRestoreGateEvaluator.evaluate(
            lease: holder,
            leaseHeldByAnotherProcess: false) else {
            holder.release()
            return XCTFail("own held lease must block cleanup")
        }
        holder.release()
        XCTAssertEqual(RestoreBundlePOSIX.leaseHeldIndicator(lockURL: lockURL), false)

        // 在制标记。
        let markerURL = URL(fileURLWithPath: lockURL.path + ".inprogress")
        try Data(
            "{\"v\":1,\"appPid\":4242,\"createdAt\":\"2026-12-03T10:00:00Z\"}".utf8
        ).write(to: markerURL)
        guard case .transactionInProgress = RestoreBundleRestoreGateEvaluator.evaluate(
            lease: observer,
            leaseHeldByAnotherProcess: false) else {
            return XCTFail("in-progress marker must block cleanup")
        }
        // 损坏的在制标记（不可读）同样必须阻断。
        try Data("not-json".utf8).write(to: markerURL)
        guard case .transactionInProgress = RestoreBundleRestoreGateEvaluator.evaluate(
            lease: observer,
            leaseHeldByAnotherProcess: false) else {
            return XCTFail("unreadable marker must block cleanup")
        }
        try FileManager.default.removeItem(at: markerURL)

        // 未决事务记录（UNKNOWN）。
        let transactionsURL = URL(
            fileURLWithPath: lockURL.path + ".transactions",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: transactionsURL,
            withIntermediateDirectories: true)
        try Data("{}".utf8).write(
            to: transactionsURL.appendingPathComponent("AAAA.json"))
        guard case .unknownTransaction = RestoreBundleRestoreGateEvaluator.evaluate(
            lease: observer,
            leaseHeldByAnotherProcess: false) else {
            return XCTFail("unresolved transaction must block cleanup")
        }

        // 事务目录存在但无法枚举 ⇒ fail-closed。
        try FileManager.default.removeItem(at: transactionsURL)
        try Data("not-a-directory".utf8).write(to: transactionsURL)
        let unreadableGate = RestoreBundleRestoreGateEvaluator.evaluate(
            lease: observer,
            leaseHeldByAnotherProcess: false)
        XCTAssertNotEqual(unreadableGate, .clear)
        switch unreadableGate {
        case .inspectionFailed:
            break
        case .unknownTransaction, .transactionInProgress, .leaseActive:
            break
        case .clear:
            XCTFail("unreadable transaction directory must fail closed")
        }
    }

    /// 绝不触碰 MRA 自身目录：命中受保护根/目录名时只拒绝、不删除。
    func testD02MRAProtectedArtifactsAreNeverDeleted() throws {
        let mraRoot = try makeTemporaryDirectory("R1131_10MRA")
        let staging = try makeResidualDirectory(
            in: mraRoot,
            name: "restore_bundle_inside_mra_root",
            files: ["session.json": Data("{}".utf8)])
        let prewarmTemp = try makeResidualDirectory(
            in: mraRoot,
            name: "MRA-Prewarm-\(UUID().uuidString)",
            files: ["staging.bin": Data("x".utf8)])
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.userTemporaryDirectory, mraRoot)],
                protectedRoots: [mraRoot]))
        let scan = cleaner.scan()
        XCTAssertTrue(scan.candidates.isEmpty)
        XCTAssertTrue(
            scan.rejections.contains {
                $0.name == staging.lastPathComponent
                    && $0.reason == .protectedMRAArtifact
            },
            "candidate inside MRA root must be rejected")
        let report = cleaner.cleanAll()
        XCTAssertTrue(report.deletedItems.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: prewarmTemp.path))

        // 目录/前缀规则本身。
        XCTAssertTrue(
            RestoreBundleProtectedMRAArtifact.isProtectedName("RestoreStaging"))
        XCTAssertTrue(
            RestoreBundleProtectedMRAArtifact.isProtectedName(
                "RestoreRawArchives"))
        XCTAssertTrue(
            RestoreBundleProtectedMRAArtifact.isProtectedName(
                "MRA-Prewarm-ABC"))
        XCTAssertFalse(
            RestoreBundleProtectedMRAArtifact.isProtectedName(
                "restore_bundle_abc"))
        XCTAssertFalse(
            RestoreBundleProtectedMRAArtifact.isInsideProtectedRoot(
                URL(fileURLWithPath: "/private/tmp/restore_bundle_x"),
                roots: [mraRoot]))
    }

    // MARK: - TemporaryItems 安全纳入（RED→GREEN 阶段 2）

    /// `TemporaryItems` 中可识别残留（`PersonalizedBundleRestore` 与 UUID 临时
    /// 目录）必须被单列扫描并安全删除；未知条目必须保留。
    func testTemporaryItemsKnownResidualsAreScannedAndDeletable() throws {
        let dataTmp = try makeTemporaryDirectory("R1131_10DataTmp")
        let restoreBundle = try makeResidualDirectory(
            in: dataTmp,
            name: "restore_bundle_known_old",
            files: ["blob.bin": Data(repeating: 0x01, count: 64)])
        let temporaryItems = dataTmp.appendingPathComponent(
            "TemporaryItemsUnderTest",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporaryItems,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let personalized = try makeResidualDirectory(
            in: temporaryItems,
            name: "PersonalizedBundleRestore",
            files: ["payload.bin": Data(repeating: 0xAB, count: 512)])
        let uuidName = UUID().uuidString
        let uuidResidual = try makeResidualDirectory(
            in: temporaryItems,
            name: uuidName,
            files: ["restore.obj": Data(repeating: 0xCD, count: 256)])
        // 未知条目：既不是 restore_bundle_ 也不是可识别残留，必须原样保留。
        let unknown = try makeResidualDirectory(
            in: temporaryItems,
            name: "OwnerNotes",
            files: ["note.txt": Data("keep me".utf8)])
        let sibling = try makeResidualDirectory(
            in: dataTmp,
            name: "NotMine",
            files: ["x": Data("x".utf8)])

        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.configuratorDeviceServiceTmp, dataTmp)]))
        let scan = cleaner.scan()
        XCTAssertEqual(
            Set(scan.candidates.map(\.name)),
            Set(["restore_bundle_known_old", "PersonalizedBundleRestore", uuidName]),
            "TemporaryItems 可识别残留必须与 restore_bundle_* 一并成为候选")
        XCTAssertEqual(
            scan.candidates.map(\.kind.rawValue).sorted(),
            [
                ConfiguratorCleanupTargetKind.restoreBundle.rawValue,
                ConfiguratorCleanupTargetKind.temporaryItemsKnownResidual.rawValue,
                ConfiguratorCleanupTargetKind.temporaryItemsKnownResidual.rawValue,
            ].sorted())
        XCTAssertEqual(
            scan.temporaryItemsObservation?.status,
            .scanned)
        XCTAssertTrue(
            scan.protectedTemporaryItems.contains {
                $0.name == unknown.lastPathComponent
            })

        let report = cleaner.cleanAll()
        XCTAssertEqual(report.deletedItems.count, 3)
        for url in [restoreBundle, personalized, uuidResidual] {
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: url.path),
                "known residual must be removed: \(url.path)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: unknown.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sibling.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: temporaryItems.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dataTmp.path))
    }

    /// 未知条目只提示、不删除；`Data/tmp` 与 `TemporaryItems` 本身永不清空。
    func testTemporaryItemsUnknownEntriesAreProtectedAndReported() throws {
        let dataTmp = try makeTemporaryDirectory("R1131_10TempUnknown")
        let temporaryItems = dataTmp.appendingPathComponent(
            "TemporaryItemsUnderTest",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporaryItems,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let unknownDirectory = try makeResidualDirectory(
            in: temporaryItems,
            name: "UnknownFolder",
            files: ["a": Data("a".utf8)])
        let unknownFile = temporaryItems.appendingPathComponent("loose.tmp")
        try Data("loose".utf8).write(to: unknownFile)
        let restoreNamed = try makeResidualDirectory(
            in: temporaryItems,
            name: "restore_bundle_not_in_temporary_items",
            files: ["b": Data("b".utf8)])
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.configuratorDeviceServiceTmp, dataTmp)]))
        let scan = cleaner.scan()
        XCTAssertTrue(scan.candidates.isEmpty)
        XCTAssertEqual(
            Set(scan.protectedTemporaryItems.map(\.name)),
            Set([
                "UnknownFolder",
                "loose.tmp",
                "restore_bundle_not_in_temporary_items",
            ]))
        XCTAssertTrue(
            scan.protectedTemporaryItems.first {
                $0.name == "UnknownFolder"
            }?.isDirectory == true)
        XCTAssertTrue(
            scan.protectedTemporaryItems.first {
                $0.name == "loose.tmp"
            }?.isDirectory == false)
        let report = cleaner.cleanAll()
        XCTAssertTrue(report.deletedItems.isEmpty)
        for url in [unknownDirectory, unknownFile, restoreNamed, temporaryItems, dataTmp] {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: url.path),
                "must be retained: \(url.path)")
        }
    }

    /// `TemporaryItems` 缺失不算错误；是符号链接时拒绝扫描且不触碰链接目标。
    func testTemporaryItemsMissingOrSymlinkIsNeverFollowed() throws {
        // 缺失。
        let missingTmp = try makeTemporaryDirectory("R1131_10TempMissing")
        let missingCleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.configuratorDeviceServiceTmp, missingTmp)]))
        let missingScan = missingCleaner.scan()
        XCTAssertEqual(
            missingScan.temporaryItemsObservation?.status,
            .missing)
        XCTAssertTrue(missingScan.candidates.isEmpty)

        // 符号链接：指向外部目录，外部内容保持不变。
        let dataTmp = try makeTemporaryDirectory("R1131_10TempSymlink")
        let outside = try makeTemporaryDirectory("R1131_10TempSymlinkTarget")
        let victim = try makeResidualDirectory(
            in: outside,
            name: UUID().uuidString,
            files: ["victim.bin": Data("victim".utf8)])
        let temporaryItems = dataTmp.appendingPathComponent(
            "TemporaryItemsUnderTest",
            isDirectory: true)
        try FileManager.default.createSymbolicLink(
            at: temporaryItems,
            withDestinationURL: outside)
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.configuratorDeviceServiceTmp, dataTmp)]))
        let scan = cleaner.scan()
        XCTAssertEqual(
            scan.temporaryItemsObservation?.status,
            .symbolicLink)
        XCTAssertTrue(scan.candidates.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.path))
        XCTAssertTrue(cleaner.cleanAll().deletedItems.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.path))
    }

    /// 可识别残留仍保留所有者、冷却、dev/inode TOCTOU 与符号链接防护。
    func testTemporaryItemsResidualsKeepOwnerCoolingAndTOCTOUProtection() throws {
        // 异属主。
        let foreignTmp = try makeTemporaryDirectory("R1131_10TempOwner")
        let foreignItems = foreignTmp.appendingPathComponent(
            "TemporaryItemsUnderTest",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: foreignItems,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let foreignResidual = try makeResidualDirectory(
            in: foreignItems,
            name: UUID().uuidString,
            files: ["x": Data("x".utf8)])
        let foreignCleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.configuratorDeviceServiceTmp, foreignTmp)],
                currentUID: { UInt32(getuid()) &+ 1 }))
        let foreignScan = foreignCleaner.scan()
        XCTAssertTrue(foreignScan.candidates.isEmpty)
        XCTAssertTrue(
            foreignScan.rejections.contains { rejection in
                rejection.name == foreignResidual.lastPathComponent
                    && Self.isForeignOwner(rejection.reason)
            })

        // 冷却期：刚创建 ⇒ 拒绝。
        let hotTmp = try makeTemporaryDirectory("R1131_10TempHot")
        let hotItems = hotTmp.appendingPathComponent(
            "TemporaryItemsUnderTest",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: hotItems,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        _ = try makeResidualDirectory(
            in: hotItems,
            name: UUID().uuidString,
            age: 0,
            files: ["x": Data("x".utf8)])
        let hotCleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.configuratorDeviceServiceTmp, hotTmp)]))
        let hotScan = hotCleaner.scan()
        XCTAssertTrue(hotScan.candidates.isEmpty)
        XCTAssertTrue(
            hotScan.rejections.contains {
                if case .cooling = $0.reason { return true }
                return false
            })

        // dev/inode TOCTOU：扫描后替换同名目录 ⇒ 拒删。
        let changedTmp = try makeTemporaryDirectory("R1131_10TempChanged")
        let changedItems = changedTmp.appendingPathComponent(
            "TemporaryItemsUnderTest",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: changedItems,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let uuidName = UUID().uuidString
        let changedResidual = try makeResidualDirectory(
            in: changedItems,
            name: uuidName,
            files: ["x": Data("x".utf8)])
        let changedCleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.configuratorDeviceServiceTmp, changedTmp)]))
        let candidate = try XCTUnwrap(
            changedCleaner.scan().candidates.first {
                $0.name == uuidName
            })
        try FileManager.default.removeItem(at: changedResidual)
        let replacement = changedItems.appendingPathComponent(
            uuidName,
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: replacement,
            withIntermediateDirectories: false)
        setModificationTimes(root: replacement, age: 3600)
        XCTAssertEqual(
            changedCleaner.clean([candidate]).items.first?.outcome,
            .refused(.candidateChanged))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: replacement.path))

        // 符号链接同名可识别残留 ⇒ 拒绝跟随。
        let linkName = UUID().uuidString
        try FileManager.default.createSymbolicLink(
            at: changedItems.appendingPathComponent(linkName),
            withDestinationURL: replacement)
        let linkScan = changedCleaner.scan()
        XCTAssertTrue(
            linkScan.rejections.contains {
                $0.name == linkName
                    && $0.reason == .symbolicLink
            })
    }

    /// 名称规则：只认 `PersonalizedBundleRestore` 与 UUID 临时目录。
    func testTemporaryItemsResidualNameRule() {
        XCTAssertTrue(
            RestoreBundleTemporaryItemsResidual.isKnownResidualName(
                "PersonalizedBundleRestore"))
        XCTAssertTrue(
            RestoreBundleTemporaryItemsResidual.isKnownResidualName(
                UUID().uuidString))
        XCTAssertTrue(
            RestoreBundleTemporaryItemsResidual.isKnownResidualName(
                UUID().uuidString.lowercased()))
        XCTAssertTrue(
            RestoreBundleTemporaryItemsResidual.isKnownResidualName(
                "PersonalizedBundleRestore-\(UUID().uuidString)"))
        XCTAssertFalse(
            RestoreBundleTemporaryItemsResidual.isKnownResidualName(
                "PersonalizedBundleRestore-not-a-uuid"))
        XCTAssertFalse(
            RestoreBundleTemporaryItemsResidual.isKnownResidualName(
                "OwnerNotes"))
        XCTAssertFalse(
            RestoreBundleTemporaryItemsResidual.isKnownResidualName(
                "restore_bundle_abc"))
        XCTAssertFalse(
            RestoreBundleTemporaryItemsResidual.isKnownResidualName(
                "../escape"))
        XCTAssertFalse(
            RestoreBundleTemporaryItemsResidual.isKnownResidualName(""))
    }

    /// 手工构造的越权候选（未知条目/错误容器）绝不能被删除。
    func testTemporaryItemsHandcraftedUnsafeCandidatesAreRejected() throws {
        let dataTmp = try makeTemporaryDirectory("R1131_10TempHandcrafted")
        let temporaryItems = dataTmp.appendingPathComponent(
            "TemporaryItemsUnderTest",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporaryItems,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let known = try makeResidualDirectory(
            in: temporaryItems,
            name: UUID().uuidString,
            files: ["x": Data("x".utf8)])
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.configuratorDeviceServiceTmp, dataTmp)]))
        let scan = cleaner.scan()
        let source = try XCTUnwrap(scan.candidates.first)
        var unknownKind = source
        unknownKind.kind = .temporaryItemsUnknownProtected
        XCTAssertEqual(
            cleaner.clean([unknownKind]).items.first?.outcome,
            .refused(.unsafeCandidate))
        var wrongContainer = source
        wrongContainer.containerURL = dataTmp
        XCTAssertEqual(
            cleaner.clean([wrongContainer]).items.first?.outcome,
            .refused(.unsafeCandidate))
        XCTAssertTrue(FileManager.default.fileExists(atPath: known.path))
    }

    /// 生产路径仍是精确的 `.../Data/tmp/TemporaryItems`；该目录被系统 TCC
    /// 拒绝时（真实 macOS 对名为 TemporaryItems 的目录在未授予完全磁盘访问前
    /// 连 opendir 都返回 EPERM）必须 fail-closed：不崩溃、不误删、给出 FDA 指引。
    func testProductionTemporaryItemsPathIsExactAndPermissionDenialFailsClosed() throws {
        let contractRoot = URL(
            fileURLWithPath: "/Users/test/Library/Containers/com.apple.configurator.xpc.DeviceService/Data/tmp",
            isDirectory: true)
        XCTAssertEqual(
            RestoreBundleTemporaryItems.url(under: contractRoot).path,
            contractRoot.appendingPathComponent(
                "TemporaryItems", isDirectory: true).path)
        XCTAssertEqual(
            RestoreBundleTemporaryItems.directoryName,
            "TemporaryItems")

        let dataTmp = try makeTemporaryDirectory("R1131_10TempTCC")
        let expectedTemporaryItems = dataTmp.appendingPathComponent(
            "TemporaryItems",
            isDirectory: true)
        // 确定性模拟系统拒绝（不创建真实受保护名字的目录）。
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.configuratorDeviceServiceTmp, dataTmp)],
                parentAccess: { url in
                    if url.standardizedFileURL.path
                        == expectedTemporaryItems.standardizedFileURL.path {
                        return .permissionDenied
                    }
                    return RestoreBundlePOSIX.liveParentAccess(url)
                },
                temporaryItemsURL: {
                    RestoreBundleTemporaryItems.url(under: $0)
                }))
        let scan = cleaner.scan()
        let observation = try XCTUnwrap(scan.temporaryItemsObservation)
        XCTAssertEqual(observation.status, .permissionDenied)
        XCTAssertTrue(observation.candidates.isEmpty)
        XCTAssertTrue(observation.rejections.isEmpty)
        // TemporaryItems 权限受限同样触发完全磁盘访问指引。
        XCTAssertEqual(
            scan.guidance.fullDiskAccess,
            .denied(parentID: .configuratorDeviceServiceTmp))
        XCTAssertTrue(scan.guidance.offersOpenFullDiskAccessSettings)
        XCTAssertTrue(cleaner.cleanAll().deletedItems.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dataTmp.path))
    }

    // MARK: - D-03 真实体积（后台递归统计）

    /// 逻辑字节 = 常规文件 `st_size` 之和；已分配字节来自 `st_blocks`；
    /// 符号链接绝不跟随。
    func testDirectorySizeEstimatorCountsLogicalAndAllocatedBytes() throws {
        let root = try makeTemporaryDirectory("R1131_10Size")
        try Data(repeating: 0x11, count: 4096).write(
            to: root.appendingPathComponent("a.bin"))
        try Data(repeating: 0x22, count: 2048).write(
            to: root.appendingPathComponent("b.bin"))
        let nested = root.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(
            at: nested,
            withIntermediateDirectories: false)
        try Data(repeating: 0x33, count: 512).write(
            to: nested.appendingPathComponent("c.bin"))
        let outside = try makeTemporaryDirectory("R1131_10SizeOutside")
        try Data(repeating: 0x44, count: 1_048_576).write(
            to: outside.appendingPathComponent("big.bin"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("link"),
            withDestinationURL: outside.appendingPathComponent("big.bin"))
        setModificationTimes(root: root, age: 3600)

        let estimate = RestoreBundlePOSIX.estimateDirectorySize(at: root)
        XCTAssertEqual(estimate.logicalBytes, 4096 + 2048 + 512)
        XCTAssertGreaterThan(estimate.allocatedBytes, 0)
        XCTAssertGreaterThanOrEqual(
            estimate.allocatedBytes,
            estimate.logicalBytes)
        XCTAssertEqual(estimate.unreadableEntryCount, 0)
        XCTAssertFalse(estimate.isEstimate)
    }

    /// 深度上限 / 条目预算 / 不可读项一律标注估算，绝不静默当作 0。
    func testDirectorySizeEstimatorMarksEstimateOnLimitsAndUnreadable() throws {
        let root = try makeTemporaryDirectory("R1131_10SizeLimits")
        let nested = root.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(
            at: nested,
            withIntermediateDirectories: false)
        for index in 0..<4 {
            try Data("x".utf8).write(
                to: root.appendingPathComponent("f\(index).bin"))
        }
        XCTAssertTrue(
            RestoreBundlePOSIX.estimateDirectorySize(
                at: root, maxDepth: 0).isEstimate,
            "depth ceiling must be flagged as estimate")
        XCTAssertTrue(
            RestoreBundlePOSIX.estimateDirectorySize(
                at: root, budget: 2).isEstimate,
            "entry budget must be flagged as estimate")

        let unreadableRoot = try makeTemporaryDirectory("R1131_10SizeUnreadable")
        let locked = unreadableRoot.appendingPathComponent(
            "locked",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: locked,
            withIntermediateDirectories: false)
        try Data("secret".utf8).write(
            to: locked.appendingPathComponent("x.bin"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000],
            ofItemAtPath: locked.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: locked.path)
        }
        if getuid() != 0 {
            // root 不受 0o000 权限限制，跳过该断言（CI 以普通用户运行）。
            let unreadable = RestoreBundlePOSIX.estimateDirectorySize(
                at: unreadableRoot)
            XCTAssertGreaterThan(unreadable.unreadableEntryCount, 0)
            XCTAssertTrue(unreadable.isEstimate)
        }
    }

    /// 同步结构扫描不做体积统计；后台统计在非主线程执行并写回真实体积，
    /// 不再使用目录自身 `st_size`。
    func testScanWithMeasuredSizesRunsOffMainThreadAndReplacesEntrySize() async throws {
        let parentURL = try makeTemporaryDirectory("R1131_10Measured")
        _ = try makeResidualDirectory(
            in: parentURL,
            name: "restore_bundle_measured",
            files: ["data.bin": Data(repeating: 0x7A, count: 12_345)])
        let recorder = Recorder()
        var environment = makeEnvironment(
            parents: [parent(.userTemporaryDirectory, parentURL)])
        environment.measureDirectory = { url in
            recorder.measuredOnMainThread.append(Thread.isMainThread)
            recorder.measuredPaths.append(url.lastPathComponent)
            return ConfiguratorDirectorySizeEstimate(
                logicalBytes: 12_345,
                allocatedBytes: 16_384,
                unreadableEntryCount: 0,
                isEstimate: false)
        }
        let cleaner = RestoreBundleCleaner(environment: environment)

        // 结构扫描只做 lstat：体积仍待后台统计。
        let base = cleaner.scan()
        let baseCandidate = try XCTUnwrap(base.candidates.first)
        XCTAssertFalse(baseCandidate.sizeMeasured)
        XCTAssertTrue(base.hasUnmeasuredSizes)
        XCTAssertEqual(base.totalLogicalBytes, 0)

        let measured = await cleaner.scanWithMeasuredSizes()
        let candidate = try XCTUnwrap(measured.candidates.first)
        XCTAssertTrue(candidate.sizeMeasured)
        XCTAssertEqual(candidate.sizeEstimate.logicalBytes, 12_345)
        XCTAssertEqual(candidate.sizeEstimate.allocatedBytes, 16_384)
        XCTAssertEqual(candidate.logicalBytes, 12_345)
        XCTAssertEqual(measured.totalLogicalBytes, 12_345)
        XCTAssertEqual(measured.totalAllocatedBytes, 16_384)
        XCTAssertFalse(measured.hasUnmeasuredSizes)
        XCTAssertFalse(measured.isSizeEstimate)
        XCTAssertEqual(recorder.measuredOnMainThread.count, 1)
        XCTAssertFalse(
            recorder.measuredOnMainThread.contains(true),
            "size measurement must never run on the main thread")
        XCTAssertEqual(recorder.measuredPaths, ["restore_bundle_measured"])
    }

    /// 生产体积估算器接入后台统计：真实递归字节必须远大于目录 `st_size`。
    func testMeasuredScanUsesRecursiveRealBytesNotDirectoryEntrySize() async throws {
        let parentURL = try makeTemporaryDirectory("R1131_10RealBytes")
        let bundle = try makeResidualDirectory(
            in: parentURL,
            name: "restore_bundle_real_bytes",
            files: ["payload.bin": Data(repeating: 0x5F, count: 8192)])
        var info = stat()
        XCTAssertEqual(lstat(bundle.path, &info), 0)
        let directoryEntrySize = Int64(max(0, info.st_size))
        let cleaner = RestoreBundleCleaner(
            environment: makeEnvironment(
                parents: [parent(.userTemporaryDirectory, parentURL)]))
        let measured = await cleaner.scanWithMeasuredSizes()
        XCTAssertEqual(measured.totalLogicalBytes, 8192)
        XCTAssertGreaterThan(
            measured.totalLogicalBytes,
            directoryEntrySize,
            "displayed size must be the recursive tree size, not st_size")
        XCTAssertEqual(measured.candidates.first?.sizeMeasured, true)
    }

    // MARK: - 白名单父目录保持精确（不因 TemporaryItems 扩张）

    /// TemporaryItems 不新增白名单父目录：仍是三个精确父目录。
    func testProductionParentsStayExactlyThree() {
        let parents = RestoreBundleParent.productionParents()
        XCTAssertEqual(parents.count, 3)
        XCTAssertEqual(
            parents.map(\.id),
            [
                .configuratorDeviceServiceTmp,
                .privateTmp,
                .userTemporaryDirectory,
            ])
        XCTAssertEqual(RestoreBundleParentID.allCases.count, 3)
        XCTAssertEqual(
            RestoreBundleBundleName.pattern,
            "^restore_bundle_[A-Za-z0-9._-]+$")
    }

    // MARK: - 源码契约（RED→GREEN 阶段 3）

    /// 清理器必须真正接入 `RestoreProcessLease` 门禁、`TemporaryItems` 与
    /// `ConfiguratorDirectorySizeEstimate`；缓存页必须展示真实体积与
    /// TemporaryItems 区块，而不是目录 `st_size`。
    func testCleanerAndViewSourceExposeD02TemporaryItemsAndRealSizes() throws {
        let cleanerSource = try source("RestoreBundleCleaner.swift")
        XCTAssertTrue(
            cleanerSource.contains("mra-deep-restore-helper"),
            "active process list must include mra-deep-restore-helper")
        XCTAssertTrue(
            cleanerSource.contains("RestoreProcessLease"),
            "cleaner must consult the cross-process restore lease")
        XCTAssertTrue(
            cleanerSource.contains("TemporaryItems"),
            "cleaner must cover DeviceService/Data/tmp/TemporaryItems")
        XCTAssertTrue(
            cleanerSource.contains("ConfiguratorDirectorySizeEstimate"),
            "cleaner must carry the frozen size-estimate contract")
        XCTAssertTrue(cleanerSource.contains("O_NOFOLLOW"))
        XCTAssertTrue(cleanerSource.contains("beginDeletionExclusion"))
        XCTAssertTrue(cleanerSource.contains("Task.detached"))

        let viewSource = try source("RestoreCacheCleanupView.swift")
        XCTAssertTrue(viewSource.contains("TemporaryItems"))
        XCTAssertTrue(
            viewSource.contains("sizeEstimate"),
            "list must show the real tree size, not the directory st_size")
        XCTAssertTrue(viewSource.contains("allocatedBytes"))
        XCTAssertTrue(viewSource.contains("r11-cache-temporary-items"))
        XCTAssertTrue(viewSource.contains("candidateSizeSummary"))
        XCTAssertTrue(viewSource.contains("统计中…"))
        XCTAssertTrue(viewSource.contains("已分配磁盘"))
        XCTAssertTrue(viewSource.contains("项不可读"))
        XCTAssertTrue(viewSource.contains("恢复门禁"))
        XCTAssertFalse(
            viewSource.contains("candidate.logicalBytes"),
            "st_size-based display must be replaced by the real estimate")
        // 既有 R10 契约仍在。
        XCTAssertTrue(
            viewSource.contains("Configurator 临时目录残留（restore_bundle_*）"))
        XCTAssertTrue(viewSource.contains("cleaner.clean(candidates)"))
        XCTAssertTrue(viewSource.contains("PrewarmBundleCleanupSection()"))
    }
}
