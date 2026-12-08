import AppKit
import Darwin
import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.32A5 Track 1（预热错因全链路 / Configurator 清理分层 / IOKit 协商速率探针 /
/// 实测高速机型基准库 / 历史与深诊落盘）行为回归测试。
///
/// 纪律：
/// - 全部离线：不枚举真机、不启动真实 cfgutil/helper、不依赖外置盘；
/// - 不用源码字符串 grep 冒充验收：每个断言都触达真实生产函数/真实代码路径；
/// - 不 `XCTSkip`；异步用例用轮询等不变量（不用固定 sleep 断言时序）。
final class R11_32A5Track1DiagnosticsTransparencyTests: XCTestCase {
    // 固定 ECID（16 位十六进制，非零）。
    static let ecidA = "001D39003660801E"
    static let ecidB = "001D39003660801F"

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            ActiveOperationCoordinator.shared.resetForTesting()
            RestoreLiveChineseTimeline.shared.reset()
        }
    }

    override func tearDown() {
        RestoreLiveChineseTimeline.shared.reset()
        cleanupScratch()
        super.tearDown()
    }

    // MARK: - 夹具

    private var scratchRoots: [URL] = []

    private func makeTempDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "mra-a5-t1-\(label)-\(UUID().uuidString)",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        scratchRoots.append(url)
        return url
    }

    private func cleanupScratch() {
        for url in scratchRoots {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: url)
        }
        scratchRoots.removeAll()
    }

    /// 构造一个「合格名称」的假 IPSW（只用于资格/空间门禁路径，不解包）。
    private func makeFakeUniversalIPSW(
        in directory: URL,
        name: String = "UniversalMac_15.0_24A335_Restore.ipsw"
    ) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(repeating: 0x5A, count: 4_096).write(to: url)
        return url
    }

    private func makeRawSample(
        ecid: String?,
        pid: UInt32 = 0x12AC,
        locationID: UInt32?,
        bps: UInt64? = nil,
        deviceSpeed: UInt32? = nil,
        serialOverride: String? = nil,
        vendor: UInt32 = 0x05AC,
        ancestors: [USBLinkAncestor] = []
    ) -> USBLinkSpeedRawSample {
        let serial: String?
        if let serialOverride {
            serial = serialOverride
        } else if let ecid {
            serial = "ECID:\(ecid)"
        } else {
            serial = nil
        }
        return USBLinkSpeedRawSample(
            locationID: locationID,
            usbLinkSpeedBps: bps,
            deviceSpeedEnum: deviceSpeed,
            serialNumber: serial,
            idVendor: vendor,
            idProduct: pid,
            productName: "Apple Device",
            ancestors: ancestors,
            registryEntryID: locationID.map { UInt64($0) })
    }

    /// 经外接 Hub：设备祖先链先出现 hub 节点，再到 XHCI 端口。
    private func hubAncestors(
        name: String = "Anker USB 3.1 Hub"
    ) -> [USBLinkAncestor] {
        [
            USBLinkAncestor(className: "IOUSBHostDevice", productName: name),
            USBLinkAncestor(
                className: "AppleUSB30XHCIPort", productName: nil),
        ]
    }

    private func directAncestors() -> [USBLinkAncestor] {
        [USBLinkAncestor(
            className: "AppleUSB30XHCIPort", productName: nil)]
    }

    // MARK: - 1. 预热失败结构化投影（锁不支持 / 争用 / 权限 / 空间）

    func testLockUnsupportedIsClassifiedAndNotReportedAsAnotherTaskCleanup() {
        let url = URL(fileURLWithPath: "/tmp/a5/A.ipsw")
        let presentation = PrewarmFailureProjection.make(
            from: PrewarmLockError.unsupported("/tmp/a5/.prewarm-store.lock"),
            ipswURL: url,
            requestID: UUID())
        XCTAssertEqual(presentation.kind, .lockUnsupported)
        XCTAssertEqual(presentation.stage, .lockAcquire)
        XCTAssertEqual(presentation.reasonCode, "lockUnsupported")
        XCTAssertFalse(
            presentation.summaryText.contains("另一任务清理"),
            "锁不支持绝不能误报成「另一任务清理」：\(presentation.summaryText)")
        XCTAssertTrue(presentation.summaryText.contains("不支持文件锁"))
        XCTAssertNotNil(presentation.suggestionText)
        XCTAssertTrue(presentation.copyText.contains("失败阶段：lockAcquire"))
        XCTAssertTrue(presentation.copyText.contains("reasonCode：lockUnsupported"))
        XCTAssertEqual(presentation.ipswName, "A.ipsw")
    }

    func testLockBusyIsRealContentionAndPermissionDeniedKeepsErrno() {
        let url = URL(fileURLWithPath: "/tmp/a5/B.ipsw")
        let busy = PrewarmFailureProjection.make(
            from: PrewarmLockError.busy("/tmp/a5/.prewarm-store.lock"),
            ipswURL: url,
            requestID: UUID())
        XCTAssertEqual(busy.kind, .lockBusy)
        XCTAssertEqual(busy.reasonCode, "lockBusy")
        XCTAssertTrue(
            busy.copyText.contains(
                "底层错误码：PrewarmLockError \(EWOULDBLOCK)"),
            "真实争用必须保留 EWOULDBLOCK：\(busy.copyText)")
        XCTAssertTrue(busy.copyText.contains("失败阶段：lockAcquire"))

        let denied = PrewarmFailureProjection.make(
            from: PrewarmLockError.permissionDenied(
                "/tmp/a5/.prewarm-store.lock", EACCES),
            ipswURL: url,
            requestID: UUID())
        XCTAssertEqual(denied.kind, .lockPermissionDenied)
        XCTAssertEqual(denied.underlyingErrorCode, EACCES)
        XCTAssertTrue(denied.summaryText.contains("无权"))
        XCTAssertTrue(
            denied.copyText.contains(
                "底层错误码：PrewarmLockError \(EACCES)"))
        XCTAssertEqual(
            PrewarmFailureProjection.lockReasonCode(
                .permissionDenied("x", EPERM)),
            "lockPermissionDenied")
    }

    func testFreeSpaceInsufficientCopyTextKeepsRawRequiredAvailableBytes() {
        let url = URL(fileURLWithPath: "/tmp/a5/C.ipsw")
        let presentation = PrewarmFailureProjection.make(
            from: PrewarmBundleError.freeSpaceInsufficient(
                requiredBytes: 123_456_789, availableBytes: 1_024),
            stage: .unpack,
            ipswURL: url,
            requestID: UUID())
        XCTAssertEqual(presentation.kind, .freeSpaceInsufficient)
        XCTAssertEqual(presentation.stage, .unpack)
        XCTAssertEqual(presentation.requiredBytes, 123_456_789)
        XCTAssertEqual(presentation.availableBytes, 1_024)
        XCTAssertTrue(
            presentation.copyText.contains("requiredBytes：123456789"))
        XCTAssertTrue(presentation.copyText.contains("availableBytes：1024"))
        // 可执行建议：清理空间 / 外置 APFS / 官方 cfgutil。
        let suggestion = presentation.suggestionText ?? ""
        XCTAssertTrue(suggestion.contains("清理"))
        XCTAssertTrue(suggestion.contains("APFS"))
        XCTAssertTrue(suggestion.contains("cfgutil"))
    }

    func testFreeSpaceUnknownIsClassifiedWithoutPretendingZeroBytes() {
        let url = URL(fileURLWithPath: "/tmp/a5/D.ipsw")
        let presentation = PrewarmFailureProjection.make(
            from: PrewarmBundleError.freeSpaceUnknown,
            stage: .unpack,
            ipswURL: url,
            requestID: UUID())
        XCTAssertEqual(presentation.kind, .freeSpaceUnknown)
        XCTAssertNil(presentation.requiredBytes)
        XCTAssertNil(presentation.availableBytes)
        XCTAssertTrue(presentation.summaryText.contains("无法确认"))
    }

    func testPublishFailureAndVerifyFailureUseDistinctKindsAndStages() {
        let url = URL(fileURLWithPath: "/tmp/a5/E.ipsw")
        let publish = PrewarmFailureProjection.make(
            from: PrewarmBundleError.manifestWriteFailed("manifest 不可写"),
            stage: .unpack,
            ipswURL: url,
            requestID: UUID())
        XCTAssertEqual(publish.kind, .publishFailed)
        XCTAssertEqual(publish.stage, .publish)

        let verify = PrewarmBundleManager
            .PrewarmIntegrityVerificationOutcome.failed("清单条目不一致")
            .failurePresentation(ipswURL: url, requestID: UUID())
        XCTAssertEqual(verify.kind, .verifyFailed)
        XCTAssertEqual(verify.stage, .verify)
        XCTAssertTrue(verify.summaryText.contains("清单条目不一致"))
        XCTAssertTrue(verify.copyText.contains("reasonCode：verifyFailed"))
    }

    func testEligibilityKindDistinguishesUnreadableInput() {
        XCTAssertEqual(
            PrewarmFailureProjection.eligibilityKind(for: .missing),
            .sourceUnreadable)
        XCTAssertEqual(
            PrewarmFailureProjection.eligibilityKind(for: .notRegularFile),
            .sourceUnreadable)
        XCTAssertEqual(
            PrewarmFailureProjection.eligibilityKind(for: .notUniversalMacIPSW),
            .other)
    }

    // MARK: - 2. 预热管理器全链路（真实 prewarm 路径）

    @MainActor
    private func makePrewarmManager(
        root: URL,
        availableBytes: Int64?
    ) -> PrewarmBundleManager {
        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.availableBytes = { _ in availableBytes }
        environment.operationBusy = { false }
        environment.externalWritePolicy = { .internalDefault }
        environment.externalRootStateProvider = { .notConfigured }
        return PrewarmBundleManager(environment: environment)
    }

    @MainActor
    func testPrewarmFreeSpaceUnknownPublishesStructuredFailure() async throws {
        let root = try makeTempDirectory("prewarm-unknown")
        let ipsw = try makeFakeUniversalIPSW(in: root)
        let manager = makePrewarmManager(root: root, availableBytes: nil)
        let record = await manager.prewarm(ipswURL: ipsw)
        XCTAssertNil(record)
        let presentation = try XCTUnwrap(
            manager.prewarmFailurePresentation(forIPSWPath: ipsw.path))
        XCTAssertEqual(presentation.kind, .freeSpaceUnknown)
        XCTAssertEqual(presentation.stage, .unpack)
        XCTAssertTrue(presentation.isFresh)
        // 兼容旧文本表同步更新（Track 2 老 UI 仍可读）。
        XCTAssertEqual(manager.prewarmErrors[ipsw.path],
                       presentation.summaryText)
        cleanupScratch()
    }

    @MainActor
    func testPrewarmInsufficientSpaceKeepsRawBytesInFailureTable() async throws {
        let root = try makeTempDirectory("prewarm-lowspace")
        let ipsw = try makeFakeUniversalIPSW(in: root)
        let manager = makePrewarmManager(root: root, availableBytes: 1_024)
        let record = await manager.prewarm(ipswURL: ipsw)
        XCTAssertNil(record)
        let presentation = try XCTUnwrap(
            manager.prewarmFailurePresentation(forIPSWPath: ipsw.path))
        XCTAssertEqual(presentation.kind, .freeSpaceInsufficient)
        // 原始字节数必须保留（不是格式化字符串）。
        let required = try XCTUnwrap(presentation.requiredBytes)
        XCTAssertGreaterThan(required, 1_024)
        XCTAssertEqual(presentation.availableBytes, 1_024)
        XCTAssertTrue(
            presentation.copyText.contains("requiredBytes：\(required)"))
        XCTAssertTrue(presentation.copyText.contains("availableBytes：1024"))
        cleanupScratch()
    }

    @MainActor
    func testEligibilityFailureIsStructuredAndSourceUnreadable() async throws {
        let root = try makeTempDirectory("prewarm-missing")
        let manager = makePrewarmManager(root: root, availableBytes: nil)
        let missing = root.appendingPathComponent(
            "UniversalMac_15.0_24A335_Restore.ipsw")
        let decision = manager.enqueuePrewarm(ipswURL: missing)
        guard case .skipped = decision else {
            return XCTFail("缺失文件必须 skipped，实际 \(decision)")
        }
        let presentation = try XCTUnwrap(
            manager.prewarmFailurePresentation(forIPSWPath: missing.path))
        XCTAssertEqual(presentation.kind, .sourceUnreadable)
        XCTAssertEqual(presentation.stage, .eligibility)
        XCTAssertEqual(manager.prewarmTaskState(for: missing), .failed)
        cleanupScratch()
    }

    @MainActor
    func testNewRequestInvalidatesStaleFailureAndStaleReturnIsDropped() throws {
        let root = try makeTempDirectory("prewarm-request")
        let ipsw = try makeFakeUniversalIPSW(in: root)
        let manager = makePrewarmManager(root: root, availableBytes: nil)
        let oldRequest = manager.beginPrewarmRequest(forIPSWPath: ipsw.path)
        let oldPresentation = PrewarmFailureProjection.genericFailure(
            kind: .unpackFailed,
            stage: .unpack,
            summaryText: "旧请求失败",
            ipswURL: ipsw,
            requestID: oldRequest)
        manager.publishPrewarmFailure(
            oldPresentation, forIPSWPath: ipsw.path)
        XCTAssertTrue(manager.isCurrentPrewarmRequest(
            oldRequest, forIPSWPath: ipsw.path))

        let newRequest = manager.beginPrewarmRequest(forIPSWPath: ipsw.path)
        XCTAssertFalse(manager.isCurrentPrewarmRequest(
            oldRequest, forIPSWPath: ipsw.path))
        XCTAssertEqual(
            manager.prewarmFailurePresentation(forIPSWPath: ipsw.path)?
                .isFresh,
            false)

        // 旧请求延迟返回：绝不覆盖新请求（也不重新点亮失败）。
        manager.publishPrewarmFailure(
            oldPresentation, forIPSWPath: ipsw.path)
        XCTAssertEqual(
            manager.prewarmFailurePresentation(forIPSWPath: ipsw.path)?
                .requestID,
            oldRequest)
        XCTAssertEqual(
            manager.prewarmFailurePresentation(forIPSWPath: ipsw.path)?
                .isFresh,
            false)

        let newPresentation = PrewarmFailureProjection.genericFailure(
            kind: .indexFailed,
            stage: .index,
            summaryText: "新请求失败",
            ipswURL: ipsw,
            requestID: newRequest)
        manager.publishPrewarmFailure(
            newPresentation, forIPSWPath: ipsw.path)
        let fresh = try XCTUnwrap(
            manager.prewarmFailurePresentation(forIPSWPath: ipsw.path))
        XCTAssertEqual(fresh.requestID, newRequest)
        XCTAssertTrue(fresh.isFresh)
        XCTAssertEqual(fresh.kind, .indexFailed)
        cleanupScratch()
    }

    @MainActor
    func testSucceedingFirmwareBNeverErasesFailedFirmwareA() throws {
        let root = try makeTempDirectory("prewarm-ab")
        let a = try makeFakeUniversalIPSW(
            in: root, name: "UniversalMac_15.0_24A335_A.ipsw")
        let b = try makeFakeUniversalIPSW(
            in: root, name: "UniversalMac_15.0_24A335_B.ipsw")
        let manager = makePrewarmManager(root: root, availableBytes: nil)
        let requestA = manager.beginPrewarmRequest(forIPSWPath: a.path)
        manager.publishPrewarmFailure(
            PrewarmFailureProjection.make(
                from: PrewarmBundleError.unpackFailed("A 解包失败"),
                stage: .unpack,
                ipswURL: a,
                requestID: requestA),
            forIPSWPath: a.path)
        let requestB = manager.beginPrewarmRequest(forIPSWPath: b.path)
        manager.setPrewarmTaskState(
            .cacheHit(bundleKey: "pm-b"), forIPSWPath: b.path,
            requestID: requestB)
        manager.clearPrewarmFailure(
            forIPSWPath: b.path, requestID: requestB)

        XCTAssertEqual(
            manager.prewarmFailurePresentation(forIPSWPath: a.path)?.kind,
            .unpackFailed,
            "B 成功/命中缓存绝不能抹掉 A 的失败记录")
        XCTAssertNil(manager.prewarmFailurePresentation(forIPSWPath: b.path))
        XCTAssertEqual(manager.prewarmTaskState(for: b), .cacheHit(bundleKey: "pm-b"))
        cleanupScratch()
    }

    @MainActor
    func testBusyWaitingAndCancelledAreSeparateFromFailures() throws {
        let root = try makeTempDirectory("prewarm-states")
        let ipsw = try makeFakeUniversalIPSW(in: root)
        let manager = makePrewarmManager(root: root, availableBytes: nil)
        let request = manager.beginPrewarmRequest(forIPSWPath: ipsw.path)
        manager.setPrewarmTaskState(
            .busyWaiting(reason: "恢复/诊断任务进行中，预热排队等待中"),
            forIPSWPath: ipsw.path,
            requestID: request)
        XCTAssertEqual(
            manager.prewarmTaskState(for: ipsw),
            .busyWaiting(reason: "恢复/诊断任务进行中，预热排队等待中"))
        XCTAssertNil(manager.prewarmFailurePresentation(forIPSWPath: ipsw.path),
                     "忙等待不是失败")

        manager.cancelQueuedPrewarm(ipswURL: ipsw)
        XCTAssertEqual(manager.prewarmTaskState(for: ipsw), .cancelled)
        XCTAssertNil(manager.prewarmFailurePresentation(forIPSWPath: ipsw.path),
                     "取消不是失败")
        cleanupScratch()
    }

    // MARK: - 3. Configurator 清理分层判定

    @MainActor
    private func makeCleaner(
        firmware: URL?,
        personalizedRoot: URL?,
        measure: ((URL) -> ConfiguratorDirectorySizeEstimate)? = nil
    ) -> RestoreBundleCleaner {
        var environment = RestoreBundleCleaner.Environment(
            parents: [],
            now: { Date() },
            currentUID: { UInt32(getuid()) },
            processNames: { [] },
            operation: { nil },
            parentAccess: { _ in .directory },
            fullDiskAccess: { .notRequired },
            removeTree: { url, device, inode in
                try RestoreBundleTreeRemoval.remove(
                    at: url, expectedDevice: device, expectedInode: inode)
            },
            protectedRoots: [],
            temporaryItemsURL: { $0.appendingPathComponent("Nothing") },
            restoreGate: { .clear },
            beginDeletionExclusion: { .acquired },
            endDeletionExclusion: {})
        environment.configuratorFirmwareCacheURL = firmware
        environment.personalizedBundleRoot = personalizedRoot
        if let measure {
            environment.measureDirectory = measure
        }
        return RestoreBundleCleaner(environment: environment)
    }

    @MainActor
    func testExtraCacheOldResultInitializerStillCompatible() {
        let legacy = RestoreBundleExtraCacheScanResult(
            items: [], issues: ["legacy"])
        XCTAssertEqual(legacy.issues, ["legacy"])
        XCTAssertFalse(legacy.hasPermissionDenial)
        XCTAssertTrue(legacy.permissionDeniedKinds.isEmpty)
        XCTAssertNil(legacy.permissionDeniedReason)
        XCTAssertTrue(legacy.incompleteKinds.isEmpty)
        XCTAssertTrue(legacy.unknownKinds.isEmpty)
        XCTAssertNil(legacy.scannedAt)
    }

    @MainActor
    func testExtraCacheMissingRootIsENOENTNotPermissionDenied() async throws {
        let root = try makeTempDirectory("cleaner-missing")
        let missing = root.appendingPathComponent("Firmware", isDirectory: true)
        let cleaner = makeCleaner(
            firmware: missing, personalizedRoot: nil)
        let scan = await cleaner.scanExtraCaches()
        XCTAssertTrue(scan.items.isEmpty)
        XCTAssertFalse(scan.hasPermissionDenial, "明确 ENOENT 不是权限问题")
        XCTAssertFalse(scan.permissionDeniedKinds.contains(.configuratorFirmware))
        XCTAssertFalse(scan.unknownKinds.contains(.configuratorFirmware))
        cleanupScratch()
    }

    @MainActor
    func testExtraCachePermissionDeniedIsRecordedWithGuidance() async throws {
        let root = try makeTempDirectory("cleaner-perm")
        let blocked = root.appendingPathComponent("blocked", isDirectory: true)
        try FileManager.default.createDirectory(
            at: blocked, withIntermediateDirectories: true)
        let firmware = blocked.appendingPathComponent(
            "Firmware", isDirectory: true)
        try FileManager.default.createDirectory(
            at: firmware, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: blocked.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: blocked.path)
        }
        let cleaner = makeCleaner(firmware: firmware, personalizedRoot: nil)
        let scan = await cleaner.scanExtraCaches()
        XCTAssertTrue(scan.hasPermissionDenial)
        XCTAssertTrue(
            scan.permissionDeniedKinds.contains(.configuratorFirmware))
        let reason = scan.permissionDeniedReason ?? ""
        XCTAssertTrue(reason.contains("访问受限"))
        XCTAssertTrue(reason.contains("授权"))
        // 不武断宣称必然缺 FDA。
        XCTAssertTrue(reason.contains("不必然等于缺少完全磁盘访问权限"))
        XCTAssertTrue(scan.items.isEmpty, "受限目录绝不能伪报为可清理")
        cleanupScratch()
    }

    @MainActor
    func testExtraCacheEnumerationFailureIsUnknownNotMissing() async throws {
        let root = try makeTempDirectory("cleaner-enum")
        let notADirectory = root.appendingPathComponent("not-a-dir.txt")
        try Data("x".utf8).write(to: notADirectory)
        let cleaner = makeCleaner(
            firmware: nil, personalizedRoot: notADirectory)
        let scan = await cleaner.scanExtraCaches()
        XCTAssertTrue(scan.unknownKinds.contains(.personalizedBundle),
                      "ENOTDIR 必须标未知，不能当作不存在")
        XCTAssertFalse(scan.hasPermissionDenial)
        cleanupScratch()
    }

    @MainActor
    func testExtraCachePartialMeasurementIsIncompleteAndNotDeletable() async throws {
        let root = try makeTempDirectory("cleaner-partial")
        let firmware = root.appendingPathComponent(
            "Firmware", isDirectory: true)
        try FileManager.default.createDirectory(
            at: firmware, withIntermediateDirectories: true)
        try Data(repeating: 0x11, count: 2_048)
            .write(to: firmware.appendingPathComponent("fw.ipsw"))
        let old = Date().addingTimeInterval(-3_600)
        try? FileManager.default.setAttributes(
            [.modificationDate: old], ofItemAtPath: firmware.path)
        let cleaner = makeCleaner(
            firmware: firmware,
            personalizedRoot: nil,
            measure: { _ in
                ConfiguratorDirectorySizeEstimate(
                    logicalBytes: 512,
                    allocatedBytes: 1_024,
                    unreadableEntryCount: 2,
                    isEstimate: true)
            })
        let scan = await cleaner.scanExtraCaches()
        let item = try XCTUnwrap(
            scan.items(for: .configuratorFirmware).first)
        XCTAssertTrue(item.measurementIncomplete)
        XCTAssertFalse(item.sizeMeasured)
        XCTAssertTrue(scan.incompleteKinds.contains(.configuratorFirmware))
        // 倒计时归零也只能重新核验，绝不能删除。
        let decision = RestoreBundleCleaner.postCountdownDecision(
            item: item, now: Date(), currentUID: UInt32(getuid()))
        guard case .refused(let reason) = decision else {
            return XCTFail("测量不完整必须拒绝删除")
        }
        XCTAssertTrue(reason.contains("测量不完整"))
        let report = await cleaner.deleteExtraCachesAsync([item])
        XCTAssertEqual(report.deletedCount, 0)
        XCTAssertTrue(
            report.failures.contains { $0.contains("测量不完整") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: firmware.path))
        cleanupScratch()
    }

    @MainActor
    func testExtraCacheSymlinkItemIsUnknownAndNeverCandidate() async throws {
        let root = try makeTempDirectory("cleaner-symlink")
        let target = root.appendingPathComponent(
            "real", isDirectory: true)
        try FileManager.default.createDirectory(
            at: target, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("PersonalizedBundle_LINK")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: target)
        let cleaner = makeCleaner(firmware: nil, personalizedRoot: root)
        let scan = await cleaner.scanExtraCaches()
        XCTAssertTrue(scan.items.isEmpty)
        XCTAssertTrue(
            scan.unknownKinds.contains(.personalizedBundle),
            "符号链接绝不能成为可清理候选")
        // O_NOFOLLOW：以符号链接作为枚举根必须失败而不是跟随。
        let enumeration = RestoreBundleCleaner.enumerateDirectChildNames(at: link)
        switch enumeration {
        case .success:
            XCTFail("枚举必须拒绝跟随符号链接（O_NOFOLLOW）")
        case .failure(let failure):
            if case .missing = failure {
                XCTFail("符号链接不能被误判为 ENOENT")
            }
        }
        cleanupScratch()
    }

    func testExtraCacheCoolingStatusNeverUnlocksOnZeroOrUnknown() {
        let now = Date(timeIntervalSince1970: 1_810_000_000)
        let url = URL(fileURLWithPath: "/tmp/mra/a5/item")
        let base = RestoreBundleExtraCacheItem(
            kind: .personalizedBundle,
            name: "PersonalizedBundle_X",
            url: url,
            deviceID: 1,
            fileID: 2,
            ownerUID: 501,
            modifiedAt: now,
            sizeEstimate: ConfiguratorDirectorySizeEstimate(),
            sizeMeasured: true)
        var cooling = base
        cooling.coolingDeadline = now.addingTimeInterval(120)
        let coolingStatus = RestoreBundleCleaner.extraCacheCoolingStatus(
            item: cooling, now: now)
        XCTAssertTrue(coolingStatus.isCooling)
        XCTAssertFalse(coolingStatus.requiresRecheck)
        XCTAssertTrue(coolingStatus.displayText.contains("冷却中"))

        var expired = base
        expired.coolingDeadline = now.addingTimeInterval(-1)
        let expiredStatus = RestoreBundleCleaner.extraCacheCoolingStatus(
            item: expired, now: now)
        XCTAssertFalse(expiredStatus.isCooling)
        XCTAssertTrue(expiredStatus.requiresRecheck,
                      "倒计时归零只触发重新核验")
        XCTAssertTrue(expiredStatus.displayText.contains("重新核验"))

        var unknown = base
        unknown.coolingDeadline = nil
        let unknownStatus = RestoreBundleCleaner.extraCacheCoolingStatus(
            item: unknown, now: now)
        XCTAssertTrue(unknownStatus.requiresRecheck)
        XCTAssertTrue(unknownStatus.displayText.contains("未知"))
    }

    func testExtraCachePostCountdownRejectsUnknownTimeAndReplacedObject() throws {
        let root = try FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "mra-a5-post-countdown-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        var info = stat()
        _ = lstat(root.path, &info)
        let item = RestoreBundleExtraCacheItem(
            kind: .personalizedBundle,
            name: "PersonalizedBundle_X",
            url: root,
            deviceID: UInt64(info.st_dev),
            fileID: UInt64(info.st_ino),
            ownerUID: UInt32(getuid()),
            modifiedAt: Date(),
            sizeEstimate: ConfiguratorDirectorySizeEstimate(),
            sizeMeasured: true,
            measurementIncomplete: false,
            coolingDeadline: nil)
        // 时间未知（目录不可读 ⇒ 有界遍历返回 .unknown）：倒计时归零也不解锁。
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: root.path)
        let decision = RestoreBundleCleaner.postCountdownDecision(
            item: item, now: Date(), currentUID: UInt32(getuid()))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: root.path)
        guard case .refused(let reason) = decision else {
            return XCTFail("未知冷却时间必须拒绝")
        }
        XCTAssertTrue(reason.contains("无法判定"))

        // 对象被替换（dev/ino 不符）同样拒绝，绝不因倒计时归零放行。
        let replaced = RestoreBundleExtraCacheItem(
            kind: item.kind,
            name: item.name,
            url: item.url,
            deviceID: item.deviceID,
            fileID: item.fileID &+ 1,
            ownerUID: item.ownerUID,
            modifiedAt: item.modifiedAt,
            sizeEstimate: item.sizeEstimate,
            sizeMeasured: item.sizeMeasured,
            measurementIncomplete: item.measurementIncomplete,
            coolingDeadline: item.coolingDeadline)
        let replacedDecision = RestoreBundleCleaner.postCountdownDecision(
            item: replaced, now: Date(), currentUID: UInt32(getuid()))
        guard case .refused(let replacementReason) = replacedDecision else {
            return XCTFail("被替换对象必须拒绝")
        }
        XCTAssertTrue(replacementReason.contains("已被替换"))
    }

    // MARK: - 4. 身份语法与速率解析（纯函数）

    func testUSBIdentityRequiresStrictSerialSyntax() {
        // 合法：ECID: 形式，大小写与前导零归一化。
        let labeled = ECIDIdentity.usbSerialSyntax(
            "ecid:001d39003660801e")
        XCTAssertEqual(labeled?.identity.canonicalHex, Self.ecidA)
        XCTAssertNil(labeled?.cpid)

        // 合法：<CPID>-<ECID> 形式
        let cpidForm = ECIDIdentity.usbSerialSyntax(
            "00008103-001D39003660801E")
        XCTAssertEqual(cpidForm?.identity.canonicalHex, Self.ecidA)
        XCTAssertEqual(cpidForm?.cpid, 0x8103)

        // 截断：少于 8 位十六进制。
        XCTAssertNil(ECIDIdentity.usbSerialSyntax("ECID:001D39"))
        // 溢出：超过 16 位。
        XCTAssertNil(ECIDIdentity.usbSerialSyntax("ECID:001D39003660801E0"))
        // 非十六进制 / 空 / 零值。
        XCTAssertNil(ECIDIdentity.usbSerialSyntax("ECID:ZZZZZZZZ"))
        XCTAssertNil(ECIDIdentity.usbSerialSyntax("ECID:0000000000000000"))
        XCTAssertNil(ECIDIdentity.usbSerialSyntax(""))
        // 控制字符/换行注入：拒绝。
        XCTAssertNil(ECIDIdentity.usbSerialSyntax(
            "ECID:001D39003660801E\n伪造"))
        // 两种语法同时出现：冲突，拒绝。
        XCTAssertNil(ECIDIdentity.usbSerialSyntax(
            "00008103-001D39003660801E ECID:001D39003660801E"))

        // Apple VID 才允许确认身份。
        XCTAssertNotNil(ECIDIdentity.usbIdentity(
            serial: "ECID:\(Self.ecidA)", idVendor: 0x05AC))
        XCTAssertNil(ECIDIdentity.usbIdentity(
            serial: "ECID:\(Self.ecidA)", idVendor: 0x1234))
        XCTAssertNil(ECIDIdentity.usbIdentity(
            serial: nil, idVendor: 0x05AC))
    }

    func testUSBSpeedParsingPrefers64BitAndRejectsConflictsAndUSBSpeed() {
        // 优先 64 位 UsbLinkSpeed。
        XCTAssertEqual(
            USBLinkSampleParser.resolveLinkSpeed(
                usbLinkSpeedBps: 10_000_000_000, deviceSpeedEnum: nil),
            10_000_000_000)
        // 缺失才回退 Device Speed 枚举（2 → 480M）。
        XCTAssertEqual(
            USBLinkSampleParser.resolveLinkSpeed(
                usbLinkSpeedBps: nil, deviceSpeedEnum: 2),
            480_000_000)
        // 未知枚举不猜。
        XCTAssertNil(
            USBLinkSampleParser.resolveLinkSpeed(
                usbLinkSpeedBps: nil, deviceSpeedEnum: 9))
        // 属性冲突（10G vs 枚举 2=480M）不晋级。
        XCTAssertTrue(USBLinkSampleParser.hasConflict(
            usbLinkSpeedBps: 10_000_000_000, deviceSpeedEnum: 2))
        XCTAssertNil(
            USBLinkSampleParser.resolveLinkSpeed(
                usbLinkSpeedBps: 10_000_000_000, deviceSpeedEnum: 2))
        // 属性键白名单显式排除语义不同的 USBSpeed。
        XCTAssertFalse(
            USBLinkSpeedContract.readPropertyKeys.contains("USBSpeed"))
        XCTAssertEqual(
            USBLinkSpeedContract.readPropertyKeys,
            ["UsbLinkSpeed", "Device Speed"])
        // 枚举映射与 USB.h 对齐。
        XCTAssertEqual(
            USBLinkSpeedFormatter.bps(forDeviceSpeedEnum: 0), 1_500_000)
        XCTAssertEqual(
            USBLinkSpeedFormatter.bps(forDeviceSpeedEnum: 1), 12_000_000)
        XCTAssertEqual(
            USBLinkSpeedFormatter.bps(forDeviceSpeedEnum: 5), 20_000_000_000)
    }

    func testSpeedTextFormattingAndHighSpeedThreshold() {
        XCTAssertEqual(
            USBLinkSpeedFormatter.speedText(bps: 480_000_000), "480 Mb/s")
        XCTAssertEqual(
            USBLinkSpeedFormatter.speedText(bps: 5_000_000_000), "5 Gb/s")
        XCTAssertEqual(
            USBLinkSpeedFormatter.speedText(bps: 10_000_000_000), "10 Gb/s")
        XCTAssertEqual(
            USBLinkSpeedFormatter.speedText(bps: 20_000_000_000), "20 Gb/s")
        XCTAssertTrue(USBLinkSpeedFormatter.isHighSpeed(bps: 5_000_000_000))
        XCTAssertFalse(USBLinkSpeedFormatter.isHighSpeed(bps: 480_000_000))
        XCTAssertEqual(
            USBLinkSpeedFormatter.displayText(
                speedText: "10 Gb/s",
                usedHighSpeedChannel: true,
                verifiedModelText: nil),
            "高速通道 · 10 Gb/s")
        XCTAssertEqual(
            USBLinkSpeedFormatter.displayText(
                speedText: "480 Mb/s",
                usedHighSpeedChannel: false,
                verifiedModelText: nil),
            "正常刷机 · 480 Mb/s")
        XCTAssertEqual(
            USBLinkSpeedFormatter.displayText(
                speedText: "480 Mb/s",
                usedHighSpeedChannel: false,
                verifiedModelText: "本机型曾实测 10 Gb/s"),
            "正常刷机 · 480 Mb/s · 本机型曾实测 10 Gb/s")
    }

    func testTopologyClassifierUsesAncestorChainOnly() {
        XCTAssertEqual(
            USBLinkTopologyClassifier.classify(ancestors: directAncestors()),
            .directHost)
        XCTAssertEqual(
            USBLinkTopologyClassifier.classify(
                ancestors: hubAncestors(name: "Anker Hub")),
            .hub(name: "Anker Hub"))
        XCTAssertEqual(
            USBLinkTopologyClassifier.classify(ancestors: []),
            .unknown)
        XCTAssertEqual(
            USBLinkTopologyClassifier.classify(ancestors: [
                USBLinkAncestor(className: "IOResources", productName: nil),
            ]),
            .unknown,
            "拓扑不完整必须保留未知，绝不猜")
        // 名称缺失仍能判定经过 Hub。
        let anonymousHub = USBLinkTopologyClassifier.classify(ancestors: [
            USBLinkAncestor(className: "IOUSBHostDevice", productName: nil),
            USBLinkAncestor(className: "AppleUSB30XHCIPort", productName: nil),
        ])
        XCTAssertEqual(anonymousHub, .hub(name: nil))
        XCTAssertEqual(anonymousHub.text, "经外接 Hub")
    }

    // MARK: - 5. 归属：并行隔离 / 互换 / 换机 / 换支路 / 仅 location

    private func binding(
        attemptID: UUID,
        ecid: String
    ) -> USBLinkSpeedBinding {
        USBLinkSpeedBinding(
            attemptID: attemptID, canonicalECID: ecid, token: UUID())
    }

    func testAttributionIsolatesParallelAttemptsByFrozenECID() {
        let attemptA = UUID()
        let attemptB = UUID()
        let result = USBLinkSpeedAttribution.attribute(
            samples: [
                makeRawSample(
                    ecid: Self.ecidA, pid: 0x12AC, locationID: 0x0123_0000,
                    bps: 10_000_000_000, ancestors: hubAncestors()),
                makeRawSample(
                    ecid: Self.ecidB, pid: 0x12AC, locationID: 0x0113_0000,
                    bps: 480_000_000, ancestors: directAncestors()),
            ],
            bindings: [
                attemptA: binding(attemptID: attemptA, ecid: Self.ecidA),
                attemptB: binding(attemptID: attemptB, ecid: Self.ecidB),
            ],
            generation: 1)
        XCTAssertEqual(result.observations.count, 2)
        let byAttempt = Dictionary(
            uniqueKeysWithValues: result.observations.map {
                ($0.attemptID, $0)
            })
        XCTAssertEqual(byAttempt[attemptA]?.usedHighSpeedChannel, true)
        XCTAssertEqual(byAttempt[attemptA]?.locationID, 0x0123_0000)
        XCTAssertEqual(
            byAttempt[attemptA]?.topologyText,
            "经外接 Hub（Anker USB 3.1 Hub）")
        XCTAssertEqual(byAttempt[attemptB]?.usedHighSpeedChannel, false)
        XCTAssertEqual(byAttempt[attemptB]?.locationID, 0x0113_0000)
        XCTAssertEqual(byAttempt[attemptB]?.topologyText, "直连主机")
    }

    func testAttributionFollowsECIDAcrossSwapAndSamePortDifferentDevice() {
        let attemptA = UUID()
        let attemptB = UUID()
        // 两台互换端口：归属仍按 ECID，不按位置。
        let swapped = USBLinkSpeedAttribution.attribute(
            samples: [
                makeRawSample(
                    ecid: Self.ecidA, pid: 0x12AC, locationID: 0x0113_0000,
                    bps: 480_000_000, ancestors: directAncestors()),
                makeRawSample(
                    ecid: Self.ecidB, pid: 0x12AC, locationID: 0x0123_0000,
                    bps: 10_000_000_000, ancestors: hubAncestors()),
            ],
            bindings: [
                attemptA: binding(attemptID: attemptA, ecid: Self.ecidA),
                attemptB: binding(attemptID: attemptB, ecid: Self.ecidB),
            ],
            generation: 2)
        let swappedByAttempt = Dictionary(
            uniqueKeysWithValues: swapped.observations.map {
                ($0.attemptID, $0)
            })
        XCTAssertEqual(swappedByAttempt[attemptA]?.locationID, 0x0113_0000)
        XCTAssertEqual(swappedByAttempt[attemptB]?.locationID, 0x0123_0000)
        XCTAssertEqual(
            swappedByAttempt[attemptA]?.usedHighSpeedChannel, false)
        XCTAssertEqual(
            swappedByAttempt[attemptB]?.usedHighSpeedChannel, true)

        // 同一端口换机：不同 ECID 各自归属，绝不串台。
        let samePort = USBLinkSpeedAttribution.attribute(
            samples: [
                makeRawSample(
                    ecid: Self.ecidA, pid: 0x12AC, locationID: 0x0113_0000,
                    bps: 480_000_000, ancestors: directAncestors()),
                makeRawSample(
                    ecid: Self.ecidB, pid: 0x12AC, locationID: 0x0113_0000,
                    bps: 480_000_000, ancestors: directAncestors()),
            ],
            bindings: [
                attemptA: binding(attemptID: attemptA, ecid: Self.ecidA),
                attemptB: binding(attemptID: attemptB, ecid: Self.ecidB),
            ],
            generation: 3)
        XCTAssertEqual(samePort.observations.count, 2)
        XCTAssertTrue(samePort.ambiguousECIDs.isEmpty)
    }

    func testLocationOnlyObservationNeverLightsHighSpeedOrAttributes() {
        let attemptA = UUID()
        let result = USBLinkSpeedAttribution.attribute(
            samples: [
                makeRawSample(
                    ecid: nil, pid: 0x12AC, locationID: 0x0123_0000,
                    bps: 10_000_000_000, ancestors: hubAncestors()),
            ],
            bindings: [
                attemptA: binding(attemptID: attemptA, ecid: Self.ecidA),
            ],
            generation: 1)
        XCTAssertTrue(result.observations.isEmpty)
        XCTAssertEqual(result.unconfirmedPorts.count, 1)
        // 未确认端口信息最多展示端口，不产生 attempt 归属。
        XCTAssertEqual(result.unconfirmedPorts.first?.locationID, 0x0123_0000)
    }

    func testAmbiguousDuplicateNodesAreNotAttributed() {
        let attemptA = UUID()
        let result = USBLinkSpeedAttribution.attribute(
            samples: [
                makeRawSample(
                    ecid: Self.ecidA, pid: 0x12AC, locationID: 0x0113_0000,
                    bps: 480_000_000),
                makeRawSample(
                    ecid: Self.ecidA, pid: 0x12AC, locationID: 0x0123_0000,
                    bps: 10_000_000_000),
            ],
            bindings: [
                attemptA: binding(attemptID: attemptA, ecid: Self.ecidA),
            ],
            generation: 1)
        XCTAssertTrue(result.observations.isEmpty,
                      "重复节点/属性冲突绝不随机挑一个归属")
        XCTAssertTrue(result.ambiguousECIDs.contains(Self.ecidA))
    }

    // MARK: - 6. 引擎：防抖 / 单飞 / 代次 / 空闲零定时器

    private final class StaticProbe: USBLinkSpeedProbing {
        var samples: [USBLinkSpeedRawSample]
        private let lock = NSLock()
        private(set) var callCount = 0
        private(set) var executedOnMainThread = false

        init(samples: [USBLinkSpeedRawSample]) {
            self.samples = samples
        }

        func probe() throws -> [USBLinkSpeedRawSample] {
            lock.lock()
            callCount += 1
            executedOnMainThread = Thread.isMainThread
            let snapshot = samples
            lock.unlock()
            return snapshot
        }
    }

    private final class SlowProbe: USBLinkSpeedProbing {
        let delay: TimeInterval
        let samples: [USBLinkSpeedRawSample]
        private let lock = NSLock()
        private var _callCount = 0
        private var _onMain = false
        init(delay: TimeInterval, samples: [USBLinkSpeedRawSample]) {
            self.delay = delay
            self.samples = samples
        }
        var callCount: Int {
            lock.lock(); defer { lock.unlock() }
            return _callCount
        }
        var executedOnMainThread: Bool {
            lock.lock(); defer { lock.unlock() }
            return _onMain
        }
        func probe() throws -> [USBLinkSpeedRawSample] {
            lock.lock()
            _callCount += 1
            _onMain = Thread.isMainThread
            lock.unlock()
            Thread.sleep(forTimeInterval: delay)
            return samples
        }
    }

    private final class PendingQueryCapture {
        var actions: [() -> Void] = []
    }

    @MainActor
    func testEngineDiscardsLateResultAfterStop() {
        let capture = PendingQueryCapture()
        let scheduler = ManualUSBLinkSpeedScheduler()
        let probe = StaticProbe(samples: [
            makeRawSample(
                ecid: Self.ecidA, pid: 0x12AC, locationID: 0x0123_0000,
                bps: 10_000_000_000)
        ])
        let engine = USBLinkSpeedTrackingEngine(
            probe: probe,
            scheduler: scheduler,
            executor: { work, completion in
                capture.actions.append { completion(work()) }
            })
        let attempt = UUID()
        engine.startTracking(
            attemptID: attempt, canonicalECID: Self.ecidA)
        XCTAssertTrue(scheduler.fireScheduled(interval: 0.15))
        XCTAssertEqual(capture.actions.count, 1)
        engine.stopTracking(attemptID: attempt)
        // 迟到的旧结果必须按代次丢弃。
        capture.actions[0]()
        XCTAssertTrue(engine.observationsByAttempt.isEmpty)
        XCTAssertEqual(scheduler.liveTokenCount, 0)
    }

    @MainActor
    func testEngineSingleFlightSetsPendingRescan() {
        let capture = PendingQueryCapture()
        let scheduler = ManualUSBLinkSpeedScheduler()
        let probe = StaticProbe(samples: [
            makeRawSample(
                ecid: Self.ecidA, pid: 0x12AC, locationID: 0x0123_0000,
                bps: 10_000_000_000)
        ])
        let engine = USBLinkSpeedTrackingEngine(
            probe: probe,
            scheduler: scheduler,
            executor: { work, completion in
                capture.actions.append { completion(work()) }
            })
        let attempt = UUID()
        engine.startTracking(
            attemptID: attempt, canonicalECID: Self.ecidA)
        XCTAssertTrue(scheduler.fireScheduled(interval: 0.15))
        XCTAssertEqual(engine.queryCount, 1)
        XCTAssertEqual(capture.actions.count, 1)

        // 在飞期间再来事件：只置 pendingRescan，绝不并发第二次查询。
        engine.handleHotplugSignal()
        XCTAssertTrue(scheduler.fireScheduled(interval: 0.15))
        XCTAssertEqual(engine.queryCount, 1)
        XCTAssertEqual(capture.actions.count, 1)

        capture.actions[0]()
        XCTAssertEqual(engine.queryCount, 1,
                       "完成在飞查询后才允许补扫")
        XCTAssertTrue(scheduler.fireScheduled(interval: 0.15))
        XCTAssertEqual(engine.queryCount, 2)
        XCTAssertEqual(capture.actions.count, 2)
    }

    @MainActor
    func testEngineIdleHasZeroTimersAndZeroQueries() {
        let scheduler = ManualUSBLinkSpeedScheduler()
        let probe = StaticProbe(samples: [])
        let engine = USBLinkSpeedTrackingEngine(
            probe: probe,
            scheduler: scheduler,
            executor: USBLinkSpeedQueryExecutors.synchronousForTesting)
        let attempt = UUID()
        engine.startTracking(
            attemptID: attempt, canonicalECID: Self.ecidA)
        // 活动任务期间恰好一个 5s 兜底 + 一个 150ms 防抖。
        XCTAssertEqual(scheduler.liveTokenCount, 2)
        XCTAssertTrue(scheduler.fireScheduled(interval: 0.15))
        XCTAssertEqual(engine.queryCount, 1)
        engine.stopTracking(attemptID: attempt)
        XCTAssertEqual(scheduler.liveTokenCount, 0,
                       "最后一个任务结束后必须立即停表")
        XCTAssertEqual(engine.scheduledTimerCount, 0)
        let queries = engine.queryCount
        engine.handleHotplugSignal()
        XCTAssertEqual(engine.queryCount, queries,
                       "空闲期 0 查询")
        XCTAssertEqual(scheduler.liveTokenCount, 0)
    }

    @MainActor
    func testSlowProbeRunsOffMainThreadWithoutBlockingMainActor() async throws {
        let scheduler = ManualUSBLinkSpeedScheduler()
        let probe = SlowProbe(
            delay: 0.25,
            samples: [
                makeRawSample(
                    ecid: Self.ecidA, pid: 0x12AC,
                    locationID: 0x0123_0000, bps: 10_000_000_000)
            ])
        let store = try makeVerifiedStore("slow-probe")
        let center = USBLinkSpeedCenter(
            probe: probe,
            scheduler: scheduler,
            executor: USBLinkSpeedQueryExecutors.production,
            hotplugMonitor: USBHotplugMonitor(),
            store: store,
            startsHotplugMonitor: false)
        let attempt = UUID()
        let start = Date()
        center.startTracking(
            attemptID: attempt, canonicalECID: Self.ecidA)
        // 绑定即刻返回：防抖期内不阻塞主线程。
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2)
        XCTAssertEqual(probe.callCount, 0)
        XCTAssertTrue(scheduler.fireScheduled(interval: 0.15))
        // 后台慢查询期间主线程必须继续可运行。
        for _ in 0..<20 {
            await Task.yield()
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline,
              center.testingEngine.observationsByAttempt.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(
            center.testingEngine.observationsByAttempt.isEmpty,
            "后台慢探针最终必须发布结果")
        XCTAssertFalse(probe.executedOnMainThread,
                       "探针绝不允许在主线程执行")
        center.stopTracking(attemptID: attempt)
    }

    // MARK: - 7. 中心：展示口径 / 夹具 / 双机提示 / 晋级

    private func makeVerifiedStore(
        _ label: String
    ) throws -> VerifiedHighSpeedModelStore {
        let dir = try makeTempDirectory(label)
        return VerifiedHighSpeedModelStore(
            fileURL: dir.appendingPathComponent("verified-high-speed.json"))
    }

    @MainActor
    private func makeCenter(
        samples: [USBLinkSpeedRawSample],
        store: VerifiedHighSpeedModelStore
    ) -> (USBLinkSpeedCenter, ManualUSBLinkSpeedScheduler, StaticProbe) {
        let scheduler = ManualUSBLinkSpeedScheduler()
        let probe = StaticProbe(samples: samples)
        let center = USBLinkSpeedCenter(
            probe: probe,
            scheduler: scheduler,
            executor: USBLinkSpeedQueryExecutors.synchronousForTesting,
            hotplugMonitor: USBHotplugMonitor(),
            store: store,
            startsHotplugMonitor: false)
        return (center, scheduler, probe)
    }

    @MainActor
    func testCenterDisplaysHighSpeedAndNormalWithoutWarning() throws {
        let store = try makeVerifiedStore("center-display")
        let (center, scheduler, probe) = makeCenter(
            samples: [
                makeRawSample(
                    ecid: Self.ecidA, pid: 0x12AC,
                    locationID: 0x0123_0000, bps: 10_000_000_000,
                    ancestors: hubAncestors())
            ],
            store: store)
        defer { cleanupScratch() }
        let attempt = UUID()
        center.startTracking(
            attemptID: attempt, canonicalECID: Self.ecidA)
        XCTAssertTrue(scheduler.fireScheduled(interval: 0.15))
        let high = center.displaySnapshot(
            attemptID: attempt, canonicalECID: nil, modelIdentifier: nil)
        XCTAssertEqual(high.speedText, "10 Gb/s")
        XCTAssertEqual(high.linkSpeedBps, 10_000_000_000)
        XCTAssertEqual(high.usedHighSpeedChannel, true)
        XCTAssertEqual(high.displayText, "高速通道 · 10 Gb/s")
        XCTAssertEqual(high.topologyText, "经外接 Hub（Anker USB 3.1 Hub）")
        XCTAssertFalse(high.isWarning)

        probe.samples = [
            makeRawSample(
                ecid: Self.ecidA, pid: 0x12AC,
                locationID: 0x0113_0000, bps: 480_000_000,
                ancestors: directAncestors())
        ]
        center.testingEngine.handleHotplugSignal()
        XCTAssertTrue(scheduler.fireScheduled(interval: 0.15))
        let normal = center.displaySnapshot(
            attemptID: attempt, canonicalECID: nil, modelIdentifier: nil)
        XCTAssertEqual(normal.speedText, "480 Mb/s")
        XCTAssertEqual(normal.usedHighSpeedChannel, false)
        XCTAssertEqual(normal.displayText, "正常刷机 · 480 Mb/s")
        XCTAssertFalse(normal.isWarning, "480M 是中性正常态，不标告警")
        center.stopTracking(attemptID: attempt)
    }

    @MainActor
    func testCenterRevisionOnlyBumpsOnRealDisplayFieldChange() throws {
        let store = try makeVerifiedStore("center-revision")
        defer { cleanupScratch() }
        let (center, scheduler, probe) = makeCenter(
            samples: [
                makeRawSample(
                    ecid: Self.ecidA, pid: 0x12AC,
                    locationID: 0x0123_0000, bps: 10_000_000_000)
            ],
            store: store)
        let attempt = UUID()
        center.startTracking(
            attemptID: attempt, canonicalECID: Self.ecidA)
        XCTAssertTrue(scheduler.fireScheduled(interval: 0.15))
        let afterFirst = center.revision
        XCTAssertGreaterThan(afterFirst, 0)
        // 同样的展示字段（无时间戳参与比较）再次查询：不得重复发布。
        center.testingEngine.handleHotplugSignal()
        XCTAssertTrue(scheduler.fireScheduled(interval: 0.15))
        XCTAssertEqual(center.revision, afterFirst,
                       "展示字段没变就不应递增 revision")
        // 真实变化（速率）才发布。
        probe.samples = [
            makeRawSample(
                ecid: Self.ecidA, pid: 0x12AC,
                locationID: 0x0113_0000, bps: 480_000_000)
        ]
        center.testingEngine.handleHotplugSignal()
        XCTAssertTrue(scheduler.fireScheduled(interval: 0.15))
        XCTAssertGreaterThan(center.revision, afterFirst)
        center.stopTracking(attemptID: attempt)
    }

    @MainActor
    func testCenterVerified480ShowsParallelVerifiedText() throws {
        let store = try makeVerifiedStore("center-verified")
        store.seedForTesting(Self.verifiedRecord(
            modelIdentifier: "MacBookPro18,3"))
        let (center, scheduler, _) = makeCenter(
            samples: [
                makeRawSample(
                    ecid: Self.ecidA, pid: 0x12AC,
                    locationID: 0x0113_0000, bps: 480_000_000)
            ],
            store: store)
        defer { cleanupScratch() }
        let attempt = UUID()
        center.startTracking(
            attemptID: attempt, canonicalECID: Self.ecidA)
        XCTAssertTrue(scheduler.fireScheduled(interval: 0.15))
        let snapshot = center.displaySnapshot(
            attemptID: attempt,
            canonicalECID: nil,
            modelIdentifier: "MacBookPro18,3")
        XCTAssertEqual(snapshot.usedHighSpeedChannel, false)
        XCTAssertEqual(snapshot.isAvailableHighSpeedModel, true)
        XCTAssertEqual(snapshot.verifiedModelText, "本机型曾实测 10 Gb/s")
        XCTAssertEqual(
            snapshot.displayText,
            "正常刷机 · 480 Mb/s · 本机型曾实测 10 Gb/s")
        center.stopTracking(attemptID: attempt)
    }

    @MainActor
    func testCenterAvailabilitySnapshotOnlyForVerifiedModels() throws {
        let store = try makeVerifiedStore("center-availability")
        store.seedForTesting(Self.verifiedRecord(
            modelIdentifier: "MacBookPro18,3"))
        defer { cleanupScratch() }
        let (center, _, _) = makeCenter(samples: [], store: store)
        let verified = center.availabilitySnapshot(
            modelIdentifier: "MacBookPro18,3")
        XCTAssertEqual(verified.isAvailableHighSpeedModel, true)
        XCTAssertEqual(
            verified.displayText,
            "可用高速通道（本机型曾实测 10 Gb/s）")
        let unknown = center.availabilitySnapshot(
            modelIdentifier: "MacBookPro14,1")
        XCTAssertNil(unknown.isAvailableHighSpeedModel,
                     "未命中基准绝不亮「可用高速通道」")
        XCTAssertEqual(unknown.displayText, "USB 通道未知")
    }

    func testCenterFixtureSnapshotMapping() {
        // 夹具只在 UIFixture.isActive 时生效；这里直接断言纯映射。
        let high = USBLinkSpeedFixtures.displaySnapshot(
            fixture: .high10g,
            attemptID: nil,
            canonicalECID: nil,
            availabilityOnly: false)
        XCTAssertEqual(high.speedText, "10 Gb/s")
        XCTAssertEqual(high.usedHighSpeedChannel, true)
        XCTAssertEqual(high.isAvailableHighSpeedModel, true)
        XCTAssertEqual(high.verifiedModelText, "本机型曾实测 10 Gb/s")
        XCTAssertEqual(high.displayText, "高速通道 · 10 Gb/s")
        XCTAssertFalse(high.isWarning)

        let normal = USBLinkSpeedFixtures.displaySnapshot(
            fixture: .normal480,
            attemptID: nil,
            canonicalECID: nil,
            availabilityOnly: false)
        XCTAssertEqual(normal.speedText, "480 Mb/s")
        XCTAssertEqual(normal.usedHighSpeedChannel, false)
        XCTAssertNil(normal.isAvailableHighSpeedModel)
        XCTAssertEqual(normal.displayText, "正常刷机 · 480 Mb/s")

        let verified480 = USBLinkSpeedFixtures.displaySnapshot(
            fixture: .verified480,
            attemptID: nil,
            canonicalECID: nil,
            availabilityOnly: false)
        XCTAssertEqual(verified480.usedHighSpeedChannel, false)
        XCTAssertEqual(verified480.isAvailableHighSpeedModel, true)
        XCTAssertNotNil(verified480.verifiedModelText)
        XCTAssertEqual(
            verified480.displayText,
            "正常刷机 · 480 Mb/s · 本机型曾实测 10 Gb/s")

        let unknown = USBLinkSpeedFixtures.displaySnapshot(
            fixture: .unknown,
            attemptID: nil,
            canonicalECID: nil,
            availabilityOnly: false)
        XCTAssertNil(unknown.speedText)
        XCTAssertNil(unknown.usedHighSpeedChannel)
        XCTAssertEqual(unknown.displayText, "USB 通道未知")

        // A/B：ECID 末位偶数=A 高速，奇数=B 普通。
        let a = USBLinkSpeedFixtures.displaySnapshot(
            fixture: .ab,
            attemptID: nil,
            canonicalECID: Self.ecidA,
            availabilityOnly: false)
        let b = USBLinkSpeedFixtures.displaySnapshot(
            fixture: .ab,
            attemptID: nil,
            canonicalECID: Self.ecidB,
            availabilityOnly: false)
        XCTAssertEqual(a.usedHighSpeedChannel, true)
        XCTAssertEqual(b.usedHighSpeedChannel, false)
        XCTAssertTrue(USBLinkSpeedFixtures.isSecondFixtureDevice(
            attemptID: nil, canonicalECID: Self.ecidB))
        XCTAssertFalse(USBLinkSpeedFixtures.isSecondFixtureDevice(
            attemptID: nil, canonicalECID: Self.ecidA))

        let availability = USBLinkSpeedFixtures.displaySnapshot(
            fixture: .high10g,
            attemptID: nil,
            canonicalECID: nil,
            availabilityOnly: true)
        XCTAssertEqual(availability.isAvailableHighSpeedModel, true)
        XCTAssertEqual(
            availability.displayText,
            "可用高速通道（本机型曾实测 10 Gb/s）")

        // 非夹具（runtime 未设置环境变量）时纯映射返回未知，绝不伪造高速。
        let fixtureActive = ProcessInfo.processInfo.environment[
            "MRA_UI_FIXTURE"]?.trimmingCharacters(
            in: .whitespacesAndNewlines).isEmpty == false
        if !fixtureActive {
            let runtime = USBLinkSpeedFixtures.displaySnapshot(
                attemptID: UUID(),
                canonicalECID: Self.ecidA,
                availabilityOnly: false)
            XCTAssertNil(runtime.speedText)
            XCTAssertEqual(runtime.displayText, "USB 通道未知")
        }
    }

    func testCenterDualDeviceHintFixtureMapping() {
        let sameBus = USBLinkSpeedFixtures.dualDeviceHint(raw: "same_bus")
        XCTAssertNotNil(sameBus?.sameBusText)
        XCTAssertNil(sameBus?.powerText)
        let battery = USBLinkSpeedFixtures.dualDeviceHint(raw: "battery")
        XCTAssertNotNil(battery?.powerText)
        XCTAssertNil(battery?.sameBusText)
        XCTAssertNil(USBLinkSpeedFixtures.dualDeviceHint(raw: "none"))
        XCTAssertNil(USBLinkSpeedFixtures.dualDeviceHint(raw: nil))
    }

    @MainActor
    func testCenterHistoryFieldsSanitizeUSBNames() throws {
        let store = try makeVerifiedStore("center-sanitize")
        let dirtyHubName =
            "Anker Hub SN:ABC123456789 ECID:\(Self.ecidA)"
        let (center, scheduler, _) = makeCenter(
            samples: [
                makeRawSample(
                    ecid: Self.ecidA, pid: 0x12AC,
                    locationID: 0x0123_0000, bps: 10_000_000_000,
                    ancestors: hubAncestors(name: dirtyHubName))
            ],
            store: store)
        defer { cleanupScratch() }
        let attempt = UUID()
        center.startTracking(
            attemptID: attempt, canonicalECID: Self.ecidA)
        XCTAssertTrue(scheduler.fireScheduled(interval: 0.15))
        let fields = center.historyFields(attemptID: attempt)
        XCTAssertEqual(fields.usbLinkSpeedText, "10 Gb/s")
        XCTAssertEqual(fields.usedHighSpeedChannel, true)
        let topology = try XCTUnwrap(fields.usbTopologyText)
        XCTAssertFalse(topology.contains(Self.ecidA))
        XCTAssertFalse(topology.contains("ABC123456789"))
        XCTAssertFalse(topology.contains("\n"))
        XCTAssertTrue(topology.contains("Anker"))
        center.stopTracking(attemptID: attempt)
    }

    @MainActor
    func testCenterPromotionRequiresBoundRestoreOSHighSpeedSample() throws {
        let store = try makeVerifiedStore("center-promotion")
        let (center, scheduler, _) = makeCenter(
            samples: [
                // 仅 locationID、无身份：绝不晋级。
                makeRawSample(
                    ecid: nil, pid: 0x12AC,
                    locationID: 0x0123_0000, bps: 10_000_000_000)
            ],
            store: store)
        defer { cleanupScratch() }
        let attemptMissing = UUID()
        center.startTracking(
            attemptID: attemptMissing, canonicalECID: Self.ecidA)
        XCTAssertTrue(scheduler.fireScheduled(interval: 0.15))
        XCTAssertFalse(
            center.considerRestoreHistoryPromotion(
                attemptID: attemptMissing,
                isRevive: false,
                outcome: .success,
                confirmationSource: .helperConfirmed,
                modelIdentifier: "MacBookPro18,3",
                cpid: nil,
                bdid: nil,
                productVersion: "15.0",
                productBuild: "24A335",
                durationSeconds: 100),
            "无唯一 ECID 的观察绝不晋级")
        XCTAssertNil(store.verifiedRecord(modelIdentifier: "MacBookPro18,3"))
        center.stopTracking(attemptID: attemptMissing)

        let attemptBound = UUID()
        let (boundCenter, boundScheduler, _) = makeCenter(
            samples: [
                makeRawSample(
                    ecid: Self.ecidB, pid: 0x12AC,
                    locationID: 0x0123_0000, bps: 10_000_000_000)
            ],
            store: store)
        boundCenter.startTracking(
            attemptID: attemptBound, canonicalECID: Self.ecidB)
        XCTAssertTrue(boundScheduler.fireScheduled(interval: 0.15))
        XCTAssertTrue(
            boundCenter.considerRestoreHistoryPromotion(
                attemptID: attemptBound,
                isRevive: false,
                outcome: .success,
                confirmationSource: .helperConfirmed,
                modelIdentifier: "MacBookPro18,3",
                cpid: 0x6001,
                bdid: 0x0000,
                productVersion: "15.0",
                productBuild: "24A335",
                durationSeconds: 100))
        store.flushForTesting()
        store.preloadForTesting()
        let record = try XCTUnwrap(
            store.verifiedRecord(modelIdentifier: "MacBookPro18,3"))
        XCTAssertEqual(record.peakLinkSpeedBps, 10_000_000_000)
        XCTAssertEqual(record.peakSpeedText, "10 Gb/s")
        boundCenter.stopTracking(attemptID: attemptBound)
    }

    // MARK: - 8. 实测高速机型基准库

    private static func verifiedRecord(
        modelIdentifier: String,
        peak: UInt64 = 10_000_000_000
    ) -> VerifiedHighSpeedModelRecord {
        VerifiedHighSpeedModelRecord(
            modelKey: modelIdentifier.uppercased(),
            modelIdentifier: modelIdentifier,
            cpid: 0x6001,
            bdid: 0x0000,
            peakLinkSpeedBps: peak,
            peakSpeedText: USBLinkSpeedFormatter.speedText(bps: peak)
                ?? "10 Gb/s",
            peakTopologyText: "经外接 Hub（Anker Hub）",
            firstVerifiedAt: Date(timeIntervalSince1970: 1_810_000_000),
            lastVerifiedAt: Date(timeIntervalSince1970: 1_810_000_000),
            verificationCount: 1,
            peakFirmwareVersion: "15.0",
            peakFirmwareBuild: "24A335",
            peakDurationSeconds: 100,
            promotedAttemptIDs: ["legacy"])
    }

    private func makeEvidence(
        attemptID: UUID = UUID(),
        operation: USBHighSpeedOperationType = .eraseRestore,
        terminal: USBHighSpeedTerminalOutcome = .deviceSuccessConfirmed,
        modelIdentifier: String? = "MacBookPro18,3",
        cpid: UInt32? = nil,
        bdid: UInt32? = nil,
        peak: UInt64? = 10_000_000_000,
        boundSample: Bool = true,
        identityConflict: Bool = false,
        firmwareVersion: String? = "15.0",
        firmwareBuild: String? = "24A335",
        duration: TimeInterval? = 100
    ) -> USBHighSpeedPromotionEvidence {
        USBHighSpeedPromotionEvidence(
            attemptID: attemptID,
            operationType: operation,
            terminalOutcome: terminal,
            modelIdentifier: modelIdentifier,
            cpid: cpid,
            bdid: bdid,
            identityHasConflict: identityConflict,
            peakLinkSpeedBps: peak,
            topologyText: "经外接 Hub（Anker Hub）",
            boundAttemptSampleFromRestoreStage: boundSample,
            firmwareVersion: firmwareVersion,
            firmwareBuild: firmwareBuild,
            durationSeconds: duration)
    }

    func testVerifiedStoreEligibilityMatrix() {
        XCTAssertTrue(VerifiedHighSpeedModelStore.isEligible(makeEvidence()))
        XCTAssertTrue(VerifiedHighSpeedModelStore.isEligible(
            makeEvidence(
                operation: .eraseRestore,
                terminal: .deepDiagnosticsDeviceSuccess)))
        // RSD 守卫推定完成拒绝。
        XCTAssertFalse(VerifiedHighSpeedModelStore.isEligible(
            makeEvidence(terminal: .rsdGuardInferred)))
        // 仅退出码 0 / 来源未记录拒绝。
        XCTAssertFalse(VerifiedHighSpeedModelStore.isEligible(
            makeEvidence(terminal: .unrecordedSuccess)))
        // 取消 / 未知拒绝。
        XCTAssertFalse(VerifiedHighSpeedModelStore.isEligible(
            makeEvidence(terminal: .cancelled)))
        XCTAssertFalse(VerifiedHighSpeedModelStore.isEligible(
            makeEvidence(terminal: .unknown)))
        // Revive 绝不写抹盘基准。
        XCTAssertFalse(VerifiedHighSpeedModelStore.isEligible(
            makeEvidence(operation: .revive, terminal: .revive)))
        // 未绑定本 attempt 的 RestoreOS 样本拒绝。
        XCTAssertFalse(VerifiedHighSpeedModelStore.isEligible(
            makeEvidence(boundSample: false)))
        // 低于 5G 拒绝。
        XCTAssertFalse(VerifiedHighSpeedModelStore.isEligible(
            makeEvidence(peak: 4_800_000_000)))
        // 身份冲突拒绝。
        XCTAssertFalse(VerifiedHighSpeedModelStore.isEligible(
            makeEvidence(identityConflict: true)))
        // 无身份（无 resolvedModel 且无完整 CPID+BDID）拒绝。
        XCTAssertFalse(VerifiedHighSpeedModelStore.isEligible(
            makeEvidence(modelIdentifier: nil)))
        // 回退：完整 CPID+BDID 允许。
        XCTAssertTrue(VerifiedHighSpeedModelStore.isEligible(
            makeEvidence(modelIdentifier: nil, cpid: 0x8103, bdid: 0x0000)))
        // 模型键：机型优先，回退 CPID/BDID。
        XCTAssertEqual(
            VerifiedHighSpeedModelStore.modelKey(for: makeEvidence()),
            "MACBOOKPRO18,3")
        XCTAssertEqual(
            VerifiedHighSpeedModelStore.modelKey(
                for: makeEvidence(
                    modelIdentifier: nil, cpid: 0x8103, bdid: 0x0000)),
            "CPID-0x8103/BDID-0x0000")
    }

    func testVerifiedStorePersistsPeakFromSameTaskAndKeepsFirstVerification() throws {
        let store = try makeVerifiedStore("store-persist")
        defer { cleanupScratch() }
        let first = makeEvidence(
            peak: 10_000_000_000, firmwareVersion: "15.0",
            firmwareBuild: "24A335", duration: 100)
        XCTAssertTrue(store.considerPromotion(first))
        store.flushForTesting()
        store.preloadForTesting()
        var record = try XCTUnwrap(
            store.verifiedRecord(modelIdentifier: "MacBookPro18,3"))
        XCTAssertEqual(record.peakLinkSpeedBps, 10_000_000_000)
        XCTAssertEqual(record.peakFirmwareVersion, "15.0")
        XCTAssertEqual(record.peakDurationSeconds, 100)
        XCTAssertEqual(record.verificationCount, 1)
        XCTAssertEqual(record.firstVerifiedAt, record.lastVerifiedAt)

        // 更高峰值：峰值与「同一次任务」的固件/耗时一起替换。
        let higher = makeEvidence(
            peak: 20_000_000_000, firmwareVersion: "26.0",
            firmwareBuild: "25A100", duration: 80)
        XCTAssertTrue(store.considerPromotion(higher))
        store.flushForTesting()
        store.preloadForTesting()
        record = try XCTUnwrap(
            store.verifiedRecord(modelIdentifier: "MacBookPro18,3"))
        XCTAssertEqual(record.peakLinkSpeedBps, 20_000_000_000)
        XCTAssertEqual(record.peakSpeedText, "20 Gb/s")
        XCTAssertEqual(record.peakFirmwareVersion, "26.0")
        XCTAssertEqual(record.peakDurationSeconds, 80)
        XCTAssertEqual(record.verificationCount, 2)

        // 更低峰值：峰值与同任务字段保持不变。
        let lower = makeEvidence(
            peak: 5_000_000_000, firmwareVersion: "27.0",
            firmwareBuild: "26A1", duration: 999)
        XCTAssertTrue(store.considerPromotion(lower))
        store.flushForTesting()
        store.preloadForTesting()
        record = try XCTUnwrap(
            store.verifiedRecord(modelIdentifier: "MacBookPro18,3"))
        XCTAssertEqual(record.peakLinkSpeedBps, 20_000_000_000)
        XCTAssertEqual(record.peakFirmwareVersion, "26.0")
        XCTAssertEqual(record.peakDurationSeconds, 80)
        XCTAssertEqual(record.verificationCount, 3)
    }

    func testVerifiedStorePromotionIsIdempotentByAttemptID() throws {
        let store = try makeVerifiedStore("store-idempotent")
        defer { cleanupScratch() }
        let attempt = UUID()
        let evidence = makeEvidence(attemptID: attempt)
        XCTAssertTrue(store.considerPromotion(evidence))
        XCTAssertTrue(store.considerPromotion(evidence),
                      "重复晋级幂等返回 true")
        store.flushForTesting()
        store.preloadForTesting()
        let record = try XCTUnwrap(
            store.verifiedRecord(modelIdentifier: "MacBookPro18,3"))
        XCTAssertEqual(record.verificationCount, 1,
                       "同一 attemptID 不得重复计数")
    }

    func testVerifiedStoreConcurrentABDoesNotLoseRecords() throws {
        let store = try makeVerifiedStore("store-concurrent")
        defer { cleanupScratch() }
        let modelA = "MacBookPro18,3"
        let modelB = "MacBookAir10,1"
        let evidenceA = makeEvidence(
            attemptID: UUID(), modelIdentifier: modelA)
        let evidenceB = makeEvidence(
            attemptID: UUID(), modelIdentifier: modelB)
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            _ = store.considerPromotion(index == 0 ? evidenceA : evidenceB)
        }
        store.flushForTesting()
        store.preloadForTesting()
        XCTAssertNotNil(store.verifiedRecord(modelIdentifier: modelA))
        XCTAssertNotNil(store.verifiedRecord(modelIdentifier: modelB))
    }

    func testReviveNeverWritesEraseRestoreBaseline() throws {
        let store = try makeVerifiedStore("store-revive")
        defer { cleanupScratch() }
        let revive = makeEvidence(
            operation: .revive, terminal: .revive,
            modelIdentifier: "MacBookPro18,3")
        XCTAssertFalse(store.considerPromotion(revive))
        store.flushForTesting()
        store.preloadForTesting()
        XCTAssertNil(store.verifiedRecord(modelIdentifier: "MacBookPro18,3"))
    }

    func testTerminalOutcomeMappingRejectsRSDInference() {
        XCTAssertEqual(
            USBLinkSpeedCenter.promotionTerminalOutcome(
                isRevive: false, outcome: .success,
                confirmationSource: .helperConfirmed),
            .deviceSuccessConfirmed)
        XCTAssertEqual(
            USBLinkSpeedCenter.promotionTerminalOutcome(
                isRevive: false, outcome: .success,
                confirmationSource: .rsdGuardInferred),
            .rsdGuardInferred)
        XCTAssertEqual(
            USBLinkSpeedCenter.promotionTerminalOutcome(
                isRevive: false, outcome: .success,
                confirmationSource: .unrecordedLegacy),
            .unrecordedSuccess)
        XCTAssertEqual(
            USBLinkSpeedCenter.promotionTerminalOutcome(
                isRevive: false, outcome: .canceled,
                confirmationSource: .helperConfirmed),
            .unknown)
        XCTAssertEqual(
            USBLinkSpeedCenter.promotionTerminalOutcome(
                isRevive: true, outcome: .success,
                confirmationSource: .helperConfirmed),
            .revive)
    }

    // MARK: - 9. 历史 / 深诊 / 证据包 / timeline

    private func makeHistoryRecord(
        attemptID: UUID = UUID(),
        taskID: UUID = UUID(),
        usb: USBLinkHistoryFields = .empty
    ) -> RestoreHistoryRecord {
        RestoreHistoryRecord(
            taskID: taskID,
            attemptID: attemptID,
            operationType: .restore,
            deviceDisplayName: "MacBook Pro",
            modelFamilyKey: ModelFamilyKey(rawValue: "MacBookPro18,3"),
            hardwareBindingKey: HardwareBindingKey(
                productType: "MacBookPro18,3",
                deviceClass: nil,
                boardID: 0,
                chipID: 0x6001),
            stablePortKey: "port-1",
            firmwareLibraryEntryID: nil,
            firmwareFileName: "UniversalMac_15.0.ipsw",
            ipswIdentity: nil,
            productVersion: "15.0",
            productBuild: "24A335",
            deviceECID: Self.ecidA,
            lifecycle: RestoreLifecycleTimes(
                userConfirmed: RestoreLifecycleClock.now()),
            outcome: .success,
            errorClassification: .none,
            exitCode: 0,
            terminationReason: .exit,
            cancellationRequested: false,
            sentSignals: [],
            failureSummary: "",
            rawPersistencePolicy:
                RestoreRawPersistenceDefaults.standard.policy(
                    saveThisRun: false),
            rawEvidenceStatus: .notSavedByChoice,
            rawArchive: nil,
            successBaselineID: nil,
            rlmSessionID: nil,
            rlmStatus: .notRequested,
            rlmOwnership: .notRequested,
            rlmFinalizedAt: nil,
            rlmDrainDurationSeconds: nil,
            recordSource: .nativeV1703Verified,
            verificationComplete: true,
            confirmationSource: .helperConfirmed,
            usbLinkSpeedText: usb.usbLinkSpeedText,
            usbTopologyText: usb.usbTopologyText,
            usedHighSpeedChannel: usb.usedHighSpeedChannel)
    }

    func testOldFormatHistoryJSONDecodesWithoutUSBFields() async throws {
        let dir = try makeTempDirectory("history-old")
        defer { cleanupScratch() }
        let fileURL = dir.appendingPathComponent("history-v1.json")
        let record = makeHistoryRecord()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let recordData = try encoder.encode(record)
        let recordObject = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: recordData)
                as? [String: Any])
        // 旧格式：完全没有三个 USB 字段。
        XCTAssertNil(recordObject["usbLinkSpeedText"])
        XCTAssertNil(recordObject["usbTopologyText"])
        XCTAssertNil(recordObject["usedHighSpeedChannel"])
        let document: [String: Any] = [
            "schemaVersion": 2,
            "records": [recordObject],
        ]
        try JSONSerialization.data(withJSONObject: document)
            .write(to: fileURL)
        let store = RestoreHistoryStore(fileURL: fileURL)
        let records = try await store.records()
        XCTAssertEqual(records.count, 1)
        XCTAssertNil(records[0].usbLinkSpeedText)
        XCTAssertNil(records[0].usbTopologyText)
        XCTAssertNil(records[0].usedHighSpeedChannel)
    }

    func testRepeatedUpsertAndRLMFinalizationNeverNilKnownUSBFields() async throws {
        let dir = try makeTempDirectory("history-merge")
        defer { cleanupScratch() }
        let fileURL = dir.appendingPathComponent("history-v1.json")
        let store = RestoreHistoryStore(fileURL: fileURL)
        let taskID = UUID()
        let attemptID = UUID()
        try await store.upsert(makeHistoryRecord(
            attemptID: attemptID,
            taskID: taskID,
            usb: USBLinkHistoryFields(
                usbLinkSpeedText: "10 Gb/s",
                usbTopologyText: "经外接 Hub（Anker Hub）",
                usedHighSpeedChannel: true)))
        // 重复 upsert（nil 字段不得覆盖已知值）。
        try await store.upsert(makeHistoryRecord(
            attemptID: attemptID, taskID: taskID))
        try await store.updateRLMFinalization(
            attemptID: attemptID,
            finalizedAt: RestoreLifecycleClock.now(),
            drainDurationSeconds: 1.5)
        let records = try await store.records()
        let stored = try XCTUnwrap(records.first)
        XCTAssertEqual(stored.usbLinkSpeedText, "10 Gb/s")
        XCTAssertEqual(stored.usbTopologyText, "经外接 Hub（Anker Hub）")
        XCTAssertEqual(stored.usedHighSpeedChannel, true)
    }

    func testDeepSessionRecordDecodesOldAndNewResultJSON() throws {
        let root = try makeTempDirectory("deep-history")
        defer { cleanupScratch() }
        func writeSession(
            name: String,
            includeUSBFields: Bool
        ) throws {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
            let session: [String: Any] = [
                "schemaVersion": 1,
                "startedAt": "2026-12-07T10:00:00Z",
                "ipswName": "UniversalMac_15.0.ipsw",
                "fingerprint": "ABCDEF",
                "cpid": "0x6001",
                "bdid": "0x0000",
                "boardPseudonym": "P1",
            ]
            try JSONSerialization.data(withJSONObject: session)
                .write(to: dir.appendingPathComponent("session.json"))
            var result: [String: Any] = [
                "schemaVersion": 1,
                "deviceResult": "SUCCESS",
                "helperExit": 0,
                "rawLogBytes": 10,
                "finishedAt": "2026-12-07T10:05:00Z",
            ]
            if includeUSBFields {
                result["usbLinkSpeedText"] = "10 Gb/s"
                result["usbTopologyText"] = "直连主机"
                result["usedHighSpeedChannel"] = true
            }
            try JSONSerialization.data(withJSONObject: result)
                .write(to: dir.appendingPathComponent(
                    "session-result.json"))
        }
        try writeSession(name: "old-session", includeUSBFields: false)
        try writeSession(name: "new-session", includeUSBFields: true)
        let scan = DeepRestoreHistoryStore.scan(root: root)
        XCTAssertEqual(scan.records.count, 2, "旧/新目录都必须零错解码")
        let byID = Dictionary(
            uniqueKeysWithValues: scan.records.map { ($0.id, $0) })
        XCTAssertNil(byID["old-session"]?.usbLinkSpeedText)
        XCTAssertNil(byID["old-session"]?.usedHighSpeedChannel)
        XCTAssertEqual(byID["new-session"]?.usbLinkSpeedText, "10 Gb/s")
        XCTAssertEqual(byID["new-session"]?.usbTopologyText, "直连主机")
        XCTAssertEqual(byID["new-session"]?.usedHighSpeedChannel, true)
    }

    func testShareableExportSanitizesUSBFieldsAndKeepsOriginal() throws {
        let session = try makeTempDirectory("export-session")
        let output = try makeTempDirectory("export-out")
        defer { cleanupScratch() }
        let dirtyTopology =
            "经外接 Hub（Anker SN:ABC123456789 ECID:\(Self.ecidA)）\n注入行"
        let sessionJSON: [String: Any] = [
            "schemaVersion": 1,
            "ipswName": "UniversalMac_15.0.ipsw",
        ]
        let resultJSON: [String: Any] = [
            "schemaVersion": 1,
            "deviceResult": "SUCCESS",
            "helperExit": 0,
            "usbLinkSpeedText": "10 Gb/s",
            "usbTopologyText": dirtyTopology,
            "usedHighSpeedChannel": true,
        ]
        try JSONSerialization.data(withJSONObject: sessionJSON)
            .write(to: session.appendingPathComponent("session.json"))
        try JSONSerialization.data(withJSONObject: resultJSON)
            .write(to: session.appendingPathComponent("session-result.json"))
        let exported = try DeepRestoreEvidenceExporter.exportShareableSummary(
            session: session, to: output)
        let exportedData = try Data(contentsOf: exported.appendingPathComponent(
            "session-result.json"))
        let exportedObject = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: exportedData)
                as? [String: Any])
        let exportedTopology = try XCTUnwrap(
            exportedObject["usbTopologyText"] as? String)
        XCTAssertFalse(exportedTopology.contains(Self.ecidA))
        XCTAssertFalse(exportedTopology.contains("ABC123456789"))
        XCTAssertFalse(exportedTopology.contains("\n"))
        XCTAssertTrue(exportedTopology.contains("Anker"))
        XCTAssertEqual(
            exportedObject["usbLinkSpeedText"] as? String, "10 Gb/s")

        // 原始会话目录绝不被改写。
        let originalData = try Data(contentsOf: session.appendingPathComponent(
            "session-result.json"))
        let originalObject = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: originalData)
                as? [String: Any])
        let originalTopology = try XCTUnwrap(
            originalObject["usbTopologyText"] as? String)
        XCTAssertTrue(originalTopology.contains(Self.ecidA))
        XCTAssertTrue(originalTopology.contains("\n"))
    }

    func testTimelineEmitsExactlyOneChineseInfoEventPerAttempt() {
        let timeline = RestoreLiveChineseTimeline.shared
        let attempt = UUID()
        XCTAssertTrue(timeline.recordUSBChannelIfFirst(
            attemptID: attempt,
            speedText: "10 Gb/s",
            topologyText: "经外接 Hub（Anker Hub）"))
        XCTAssertFalse(timeline.recordUSBChannelIfFirst(
            attemptID: attempt,
            speedText: "480 Mb/s",
            topologyText: nil),
            "同一 attempt 只发一条")
        let records = timeline.records(for: attempt)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].kind, .info)
        XCTAssertNil(records[0].rawOriginalLine,
                     "绝不注入 helper 原始流")
        XCTAssertEqual(
            records[0].chineseText,
            "[USB 通道] 高速通道 · 10 Gb/s 协商速率（Anker Hub）")
        // 速率未知不写事件。
        XCTAssertFalse(timeline.recordUSBChannelIfFirst(
            attemptID: UUID(), speedText: nil, topologyText: "直连主机"))
        // 普通通道文案（480M 是正常态，不冒充高速）。
        let normalAttempt = UUID()
        XCTAssertTrue(timeline.recordUSBChannelIfFirst(
            attemptID: normalAttempt,
            speedText: "480 Mb/s",
            topologyText: "直连主机"))
        let normalRecords = timeline.records(for: normalAttempt)
        XCTAssertEqual(
            normalRecords.first?.chineseText,
            "[USB 通道] 普通通道 · 480 Mb/s 协商速率（直连主机）")
    }

    @MainActor
    func testBranchSwitchFromUSB2ToUSB31KeepsTrackingSameECID() throws {
        let store = try makeVerifiedStore("branch-switch")
        defer { cleanupScratch() }
        let (center, scheduler, probe) = makeCenter(
            samples: [
                // DFU 阶段走 USB 2.0 支路（0x01130000，480M）。
                makeRawSample(
                    ecid: Self.ecidA, pid: 0x1227,
                    locationID: 0x0113_0000, bps: 480_000_000,
                    ancestors: directAncestors())
            ],
            store: store)
        let attempt = UUID()
        center.startTracking(
            attemptID: attempt, canonicalECID: Self.ecidA)
        XCTAssertTrue(scheduler.fireScheduled(interval: 0.15))
        let dfu = center.displaySnapshot(
            attemptID: attempt, canonicalECID: nil, modelIdentifier: nil)
        XCTAssertEqual(dfu.usedHighSpeedChannel, false)
        XCTAssertEqual(dfu.linkSpeedBps, 480_000_000)

        // DFU → RestoreOS（0x12ac）并合法切换至 USB 3.1 支路（0x01230000）。
        probe.samples = [
            makeRawSample(
                ecid: Self.ecidA, pid: 0x12AC,
                locationID: 0x0123_0000, bps: 10_000_000_000,
                ancestors: hubAncestors())
        ]
        center.testingEngine.handleHotplugSignal()
        XCTAssertTrue(scheduler.fireScheduled(interval: 0.15))
        let restoreOS = center.displaySnapshot(
            attemptID: attempt, canonicalECID: nil, modelIdentifier: nil)
        XCTAssertEqual(restoreOS.linkSpeedBps, 10_000_000_000)
        XCTAssertEqual(restoreOS.usedHighSpeedChannel, true)
        XCTAssertEqual(restoreOS.locationID, 0x0123_0000)
        XCTAssertEqual(restoreOS.canonicalECID, Self.ecidA)
        XCTAssertEqual(restoreOS.displayText, "高速通道 · 10 Gb/s")
        // RestoreOS 首个有效速率 → timeline 恰好一条中文 info 事件。
        let timelineRecords = RestoreLiveChineseTimeline.shared.records(
            for: attempt)
        XCTAssertEqual(timelineRecords.count, 1)
        XCTAssertEqual(timelineRecords.first?.kind, .info)
        center.stopTracking(attemptID: attempt)
    }

    @MainActor
    func testTwoActiveAttemptsShareSingleFallbackTimer() throws {
        let scheduler = ManualUSBLinkSpeedScheduler()
        let probe = StaticProbe(samples: [])
        let engine = USBLinkSpeedTrackingEngine(
            probe: probe,
            scheduler: scheduler,
            executor: USBLinkSpeedQueryExecutors.synchronousForTesting)
        engine.startTracking(
            attemptID: UUID(), canonicalECID: Self.ecidA)
        engine.startTracking(
            attemptID: UUID(), canonicalECID: Self.ecidB)
        // 每台各一个防抖 + 全应用唯一一个 5s 兜底。
        let fallbackCount = scheduler.tokens.filter {
            !$0.isCancelled
                && abs($0.interval - USBLinkSpeedContract.fallbackInterval) < 0.001
        }.count
        XCTAssertEqual(fallbackCount, 1,
                       "全应用只允许唯一一个 5s 兜底定时器")
        XCTAssertEqual(
            USBLinkSpeedContract.trailingDebounceInterval, 0.15)
        XCTAssertEqual(
            USBLinkSpeedContract.fallbackInterval, 5.0)
        let debounceCount = scheduler.tokens.filter {
            !$0.isCancelled
                && abs($0.interval
                    - USBLinkSpeedContract.trailingDebounceInterval) < 0.001
        }.count
        XCTAssertEqual(
            debounceCount, 1,
            "全应用唯一尾沿合并：第二次绑定复用同一防抖，不叠加定时器")
        engine.stopAll()
        XCTAssertEqual(scheduler.liveTokenCount, 0)
    }

    // MARK: - 10. 同根控制器只读工具

    func testSameRootUSBControllerComparesHighByteOnly() {
        XCTAssertEqual(
            USBLinkTopologyAssist.sameRootUSBController(
                locationA: "01130000", locationB: "01230000"),
            true)
        XCTAssertEqual(
            USBLinkTopologyAssist.sameRootUSBController(
                locationA: "01130000", locationB: "02130000"),
            false)
        XCTAssertNil(USBLinkTopologyAssist.sameRootUSBController(
            locationA: nil, locationB: "01130000"),
            "缺失 locationID 必须返回 nil，绝不猜")
        XCTAssertNil(USBLinkTopologyAssist.sameRootUSBController(
            locationA: "not-a-location", locationB: "01130000"))
        XCTAssertEqual(
            USBLinkTopologyAssist.parseLocationID("0x01130000"), 0x0113_0000)
        XCTAssertEqual(
            USBLinkTopologyAssist.parseLocationID("17825792"), 0x0110_0000)
    }

    // __PART2__
}

