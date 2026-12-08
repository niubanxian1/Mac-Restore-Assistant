import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.32A5 Track 2（UI 层：预热失败横幅 / 清理页透明化 / 高速通道灯）
/// 行为回归。
///
/// 覆盖合同第三节 1–4 条：
/// 1. 列表层预热失败横幅：夹具三种模式映射、按固件隔离、一键复制文本含
///    底层错误码与字节数、不把全局 `lastError` 套给另一固件、既有 132×30pt
///    行契约与按钮标识不变；
/// 2. 清理页：受限目录不提供勾选清理、冷却期摘要可见且倒计时归零仅重新核验、
///    无 `restore_bundle_*` 但额外缓存占用引导、额外缓存删除门禁 fail-closed、
///    「重启 MRA」改为如实「退出后手动重新打开」；
/// 3. 高速通道灯：普通 480M / 已验证机型当前 480M（并列）/ 实测 10G /
///    未知 / A/B 并行五态，准备态仅命中基准时亮「可用高速通道」；
/// 4. 双机同总线/电池供电轻提示文案合并；视图层铁律（不写历史、不晋级机型、
///    不建第二监听器、不做 IOKit 查询）。
///
/// 只读源码/纯函数，不启动界面、不连接设备、不执行刷机、不触发真实删除。
final class R11_32A5Track2UITransparencyTests: XCTestCase {

    // MARK: - 源码读取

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

    private func slice(
        _ text: String,
        from start: String,
        to end: String
    ) throws -> String {
        let startRange = try XCTUnwrap(
            text.range(of: start),
            "切片起点缺失：\(start)")
        let endRange = try XCTUnwrap(
            text.range(of: end, range: startRange.upperBound..<text.endIndex),
            "切片终点缺失：\(end)")
        return String(text[startRange.lowerBound..<endRange.lowerBound])
    }

    // MARK: - 夹具构造

    private func makePrewarmFailure(
        kind: PrewarmFailurePresentation.Kind = .verifyFailed,
        stage: PrewarmFailurePresentation.Stage = .verify,
        path: String = "/tmp/MRA_A5_TESTS/A.ipsw",
        name: String = "A.ipsw",
        summary: String = "预热失败：缓存完整性复验失败",
        suggestion: String? = "释放该预热缓存后重新预热",
        copy: String = "copy text",
        required: Int64? = nil,
        available: Int64? = nil,
        code: Int32? = nil,
        domain: String? = nil,
        reasonCode: String = "verifyFailed",
        fresh: Bool = true
    ) -> PrewarmFailurePresentation {
        PrewarmFailurePresentation(
            kind: kind,
            stage: stage,
            ipswPath: path,
            ipswName: name,
            requestID: UUID(),
            summaryText: summary,
            suggestionText: suggestion,
            copyText: copy,
            requiredBytes: required,
            availableBytes: available,
            underlyingErrorCode: code,
            underlyingErrorDomain: domain,
            reasonCode: reasonCode,
            isFresh: fresh)
    }

    private func makeExtraItem(
        kind: RestoreBundleExtraCacheKind = .personalizedBundle,
        name: String = "PersonalizedBundle_TEST",
        bytes: Int64 = 1_000_000,
        coolingDeadline: Date? = nil,
        incomplete: Bool = false
    ) -> RestoreBundleExtraCacheItem {
        RestoreBundleExtraCacheItem(
            kind: kind,
            name: name,
            url: URL(
                fileURLWithPath: "/tmp/MRA_A5_TESTS/\(name)",
                isDirectory: true),
            deviceID: 1,
            fileID: 2,
            ownerUID: 501,
            modifiedAt: Date(timeIntervalSince1970: 0),
            sizeEstimate: ConfiguratorDirectorySizeEstimate(
                logicalBytes: bytes,
                allocatedBytes: bytes,
                unreadableEntryCount: incomplete ? 1 : 0,
                isEstimate: incomplete),
            sizeMeasured: !incomplete,
            measurementIncomplete: incomplete,
            coolingDeadline: coolingDeadline)
    }

    private func makeExtraScan(
        items: [RestoreBundleExtraCacheItem] = [],
        issues: [String] = [],
        permissionDeniedKinds: Set<RestoreBundleExtraCacheKind> = [],
        permissionDeniedReason: String? = nil,
        incompleteKinds: Set<RestoreBundleExtraCacheKind> = [],
        unknownKinds: Set<RestoreBundleExtraCacheKind> = [],
        scannedAt: Date? = nil
    ) -> RestoreBundleExtraCacheScanResult {
        RestoreBundleExtraCacheScanResult(
            items: items,
            issues: issues,
            permissionDeniedKinds: permissionDeniedKinds,
            permissionDeniedReason: permissionDeniedReason,
            incompleteKinds: incompleteKinds,
            unknownKinds: unknownKinds,
            scannedAt: scannedAt)
    }

    private func makeScan(
        now: Date,
        processGate: RestoreBundleProcessGate = .clear,
        operationGate: RestoreBundleOperationGate = .idle,
        restoreGate: RestoreBundleRestoreGate = .clear,
        rejections: [RestoreBundleRejection] = []
    ) -> RestoreBundleScanResult {
        let parent = RestoreBundleParent(
            id: .userTemporaryDirectory,
            url: URL(
                fileURLWithPath: "/tmp/MRA_A5_TESTS/tmp",
                isDirectory: true))
        return RestoreBundleScanResult(
            scannedAt: now,
            parents: [RestoreBundleParentObservation(
                parent: parent,
                status: .scanned,
                candidates: [],
                rejections: rejections)],
            processGate: processGate,
            operationGate: operationGate,
            restoreGate: restoreGate,
            guidance: RestoreBundleCleanerGuidance(
                fullDiskAccess: .notRequired,
                title: "",
                detail: "",
                offersOpenFullDiskAccessSettings: false,
                requiresRelaunchAfterGrant: false))
    }

    private func makeUSBLinkSnapshot(
        speedText: String? = nil,
        topologyText: String? = nil,
        usedHighSpeedChannel: Bool? = nil,
        isAvailableHighSpeedModel: Bool? = nil,
        verifiedModelText: String? = nil,
        attemptID: UUID? = nil,
        canonicalECID: String? = nil,
        displayText: String = "USB 通道未知"
    ) -> USBLinkSpeedDisplaySnapshot {
        USBLinkSpeedDisplaySnapshot(
            attemptID: attemptID,
            canonicalECID: canonicalECID,
            speedText: speedText,
            topologyText: topologyText,
            usedHighSpeedChannel: usedHighSpeedChannel,
            isAvailableHighSpeedModel: isAvailableHighSpeedModel,
            verifiedModelText: verifiedModelText,
            displayText: displayText)
    }

    // MARK: - 1. 列表层预热失败横幅

    func testPrewarmBannerFixtureResolvesOnlyWhenFixtureActive() {
        let multi = ["MRA_UI_PREWARM_BANNER_FIXTURE": "multi"]
        XCTAssertNil(Track2PrewarmBannerFixtureMode.resolve(
            environment: multi, isFixtureActive: false),
            "非夹具进程绝不受截图夹具影响")
        XCTAssertEqual(Track2PrewarmBannerFixtureMode.resolve(
            environment: multi, isFixtureActive: true), .multi)
        XCTAssertEqual(Track2PrewarmBannerFixtureMode.resolve(
            environment: ["MRA_UI_PREWARM_BANNER_FIXTURE": "single"],
            isFixtureActive: true), .single)
        XCTAssertEqual(Track2PrewarmBannerFixtureMode.resolve(
            environment: ["MRA_UI_PREWARM_BANNER_FIXTURE": "off"],
            isFixtureActive: true), .off)
        XCTAssertNil(Track2PrewarmBannerFixtureMode.resolve(
            environment: ["MRA_UI_PREWARM_BANNER_FIXTURE": "bogus"],
            isFixtureActive: true), "未知夹具值必须忽略（生产展示路径不猜）")
        XCTAssertNil(Track2PrewarmBannerFixtureMode.resolve(
            environment: [:], isFixtureActive: true))
    }

    func testPrewarmBannerFixtureMultiHasTwoDistinctFirmwareFailures() {
        let items = Track2PrewarmBannerFixtureMode.items(for: .multi)
        XCTAssertEqual(items.count, 2)
        XCTAssertNotEqual(items[0].id, items[1].id)
        XCTAssertNotEqual(items[0].fileName, items[1].fileName)
        // 空间不足项：含 required/available 字节与底层 errno。
        XCTAssertTrue(items[0].copyText.contains("requiredBytes=23000000000"))
        XCTAssertTrue(items[0].copyText.contains("availableBytes=1200000000"))
        XCTAssertTrue(items[0].copyText.contains("28"))
        XCTAssertTrue(items[0].copyText.contains("unpack"))
        // 复验失败项：含失败阶段与错误码/字节数。
        XCTAssertTrue(items[1].copyText.contains("verify"))
        XCTAssertTrue(items[1].copyText.contains("code 7"))
        XCTAssertTrue(items[1].copyText.contains("cachedBytes=18640000000"))
        XCTAssertTrue(items[1].copyText.contains("expectedBytes=18640001024"))
    }

    func testPrewarmBannerCopyTextIsIsolatedPerFirmware() {
        let items = Track2PrewarmBannerFixtureMode.items(for: .multi)
        // 一键复制只读「当前展开项」自己的文本：A 的字节数/错误码不得出现在 B。
        XCTAssertFalse(items[0].copyText.contains("UniversalMac_26.1"))
        XCTAssertFalse(items[0].copyText.contains("code 7"))
        XCTAssertFalse(items[1].copyText.contains("23000000000"))
        XCTAssertFalse(items[1].copyText.contains("1200000000"))
        XCTAssertFalse(items[1].copyText.contains("UniversalMac_15.6.1"))
        XCTAssertTrue(items[0].reasonText.contains("空间不足"))
        XCTAssertTrue(items[1].reasonText.contains("复验失败"))
        XCTAssertNotNil(items[0].suggestionText)
        XCTAssertNotNil(items[1].suggestionText)
    }

    func testPrewarmBannerSingleAndOffModes() {
        XCTAssertEqual(
            Track2PrewarmBannerFixtureMode.items(for: .single).count, 1)
        XCTAssertTrue(Track2PrewarmBannerFixtureMode.items(for: .off).isEmpty)
        XCTAssertTrue(Track2PrewarmBannerFixtureMode.items(for: nil).isEmpty)
    }

    func testPrewarmFailurePresentationMapsToBannerItem() {
        let failure = makePrewarmFailure(
            kind: .freeSpaceInsufficient,
            stage: .unpack,
            path: "/Volumes/Ext/UniversalMac_15.6.1_Restore.ipsw",
            name: "UniversalMac_15.6.1_Restore.ipsw",
            summary: "预热失败：磁盘空间不足",
            suggestion: "清理磁盘空间",
            copy: "requiredBytes=23000000000 availableBytes=1200000000 POSIX 28",
            required: 23_000_000_000,
            available: 1_200_000_000,
            code: 28,
            domain: "POSIX",
            reasonCode: "freeSpaceInsufficient")
        let item = Track2PrewarmFailureBannerItem.make(failure)
        XCTAssertEqual(item.id, failure.ipswPath,
                       "横幅项必须按标准化 IPSW 路径隔离")
        XCTAssertEqual(item.fileName, failure.ipswName)
        XCTAssertEqual(item.reasonText, failure.summaryText)
        XCTAssertEqual(item.suggestionText, failure.suggestionText)
        XCTAssertEqual(item.stageText, "解包")
        XCTAssertEqual(item.errorCodeText, "POSIX code 28")
        XCTAssertEqual(item.copyText, failure.copyText)
    }

    func testPrewarmBannerKeepsLegacyRowContractAndNoGlobalLastError() throws {
        let view = try source("FirmwareRestoreWorkspaceView.swift")
        let listRegion = try slice(
            view,
            from: "private struct UI2FirmwareLibraryList: View",
            to: "private var header: some View")
        XCTAssertTrue(listRegion.contains("ui2-prep-prewarm-failure-banner"),
                      "横幅必须有独立 accessibilityIdentifier")
        XCTAssertTrue(listRegion.contains("ui2-prep-prewarm-failure-copy"))
        XCTAssertTrue(listRegion.contains("expandedPrewarmFailureID"),
                      "一键复制必须读取当前展开项")
        XCTAssertTrue(listRegion.contains("item.copyText"))
        XCTAssertTrue(listRegion.contains("prewarmFailureBannerItems"))
        XCTAssertFalse(listRegion.contains(".lastError"),
                       "横幅绝不能读取/复用全局 lastError")
        XCTAssertFalse(listRegion.contains("PrewarmBundleManager.shared.lastError"),
                       "横幅必须只消费按固件路径隔离的 prewarmFailures")
        XCTAssertTrue(listRegion.contains("prewarmFailures(forIPSWPaths:"),
                      "失败项必须来自按固件路径隔离的结构化失败表")
        // 行内 132×30pt 单元格与既有标识保持 100% 不变。
        let rowRegion = try slice(
            view,
            from: "private func row(_ entry: FirmwareLibraryEntry)",
            to: "private func rowLabel(")
        XCTAssertTrue(rowRegion.contains(".frame(width: 132"),
                      "预热单元格宽度必须保持 132pt")
        XCTAssertTrue(rowRegion.contains(".frame(height: 30)"),
                      "固件行高度必须保持 30pt")
        XCTAssertTrue(rowRegion.contains("ui2-prep-library-row-"))
        XCTAssertFalse(rowRegion.contains("prewarm-failure"),
                       "失败横幅不得侵入行内单元格")
    }

    // MARK: - 2. 清理页透明化

    func testCleanupTransparencyFixtureResolvesOnlyInFixtureMode() {
        let env = ["MRA_UI_CLEANUP_TRANSPARENCY_FIXTURE": "permission"]
        XCTAssertNil(Track2CleanupTransparencyFixture.resolve(
            environment: env, isFixtureActive: false))
        XCTAssertEqual(Track2CleanupTransparencyFixture.resolve(
            environment: env, isFixtureActive: true), .permission)
        for raw in ["cooling", "extraOnly", "partial"] {
            XCTAssertEqual(Track2CleanupTransparencyFixture.resolve(
                environment: ["MRA_UI_CLEANUP_TRANSPARENCY_FIXTURE": raw],
                isFixtureActive: true)?.rawValue, raw)
        }
        XCTAssertNil(Track2CleanupTransparencyFixture.resolve(
            environment: ["MRA_UI_CLEANUP_TRANSPARENCY_FIXTURE": "bogus"],
            isFixtureActive: true))
    }

    func testCleanupFixtureNonActiveIsNoOp() {
        let now = Date()
        let base = makeScan(now: now)
        XCTAssertEqual(
            Track2CleanupTransparencyFixture.applying(
                base, fixture: nil, now: now),
            base)
        let extra = RestoreBundleExtraCacheScanResult(items: [], issues: [])
        XCTAssertEqual(
            Track2CleanupTransparencyFixture.applyingExtra(
                extra, fixture: nil, now: now),
            extra)
    }

    func testCleanupFixtureCoolingInjectsVisibleCountdown() {
        let now = Date()
        let base = makeScan(now: now)
        let applied = Track2CleanupTransparencyFixture.applying(
            base, fixture: .cooling, now: now)
        XCTAssertTrue(applied.rejections.contains {
            if case .cooling(let remaining) = $0.reason {
                return remaining == 240
            }
            return false
        }, "cooling 夹具必须注入冷却期拒绝项（剩余 >0）")
        let summary = Track2CleanupCoolingCountdown.make(
            rejections: applied.rejections,
            scannedAt: applied.scannedAt,
            now: now)
        XCTAssertEqual(summary.entries.count, 1)
        XCTAssertEqual(summary.earliestRemainingSeconds, 240)
        XCTAssertFalse(summary.hasExpired)
    }

    func testCleanupFixtureExtraOnlySuppressesRestoreBundleCandidates() {
        let now = Date()
        let base = makeScan(now: now)
        let applied = Track2CleanupTransparencyFixture.applying(
            base, fixture: .extraOnly, now: now)
        XCTAssertTrue(applied.candidates.isEmpty)
        let extra = Track2CleanupTransparencyFixture.applyingExtra(
            RestoreBundleExtraCacheScanResult(items: [], issues: []),
            fixture: .extraOnly,
            now: now)
        XCTAssertEqual(extra.items.count, 2)
        XCTAssertTrue(Track2CleanupExtraOnlyGuidance.shouldShow(
            hasRestoreBundleCandidates: !applied.candidates.isEmpty,
            hasExtraCacheItems: !extra.items.isEmpty),
            "extraOnly 夹具必须走到「无 restore_bundle_* 但额外缓存占用」引导")
    }

    func testCleanupFixturePermissionMapsToRestrictedPresentation() {
        let now = Date()
        let empty = RestoreBundleExtraCacheScanResult(items: [], issues: [])
        let extra = Track2CleanupTransparencyFixture.applyingExtra(
            empty, fixture: .permission, now: now)
        XCTAssertTrue(extra.hasPermissionDenial)
        XCTAssertEqual(extra.permissionDeniedKinds, [.configuratorFirmware])
        XCTAssertTrue(extra.permissionDeniedReason?
            .contains("完全磁盘访问") == true,
            "受限提示必须带授权指引")
        let state = Track2CleanupExtraCachePresentation.state(
            for: .configuratorFirmware, result: extra)
        XCTAssertEqual(state, .permissionDenied)
        XCTAssertFalse(Track2CleanupExtraCachePresentation.allowsSelection(
            for: .configuratorFirmware,
            items: [],
            now: now,
            permissionDeniedKinds: extra.permissionDeniedKinds,
            incompleteKinds: extra.incompleteKinds,
            unknownKinds: extra.unknownKinds))
        let line = Track2CleanupExtraCachePresentation.statusLine(
            state: state,
            itemCount: 0,
            bytesText: "—",
            coolingRemainingSeconds: nil)
        XCTAssertTrue(line.contains("访问受限"))
        XCTAssertFalse(line.contains("0 B"),
                       "受限目录绝不伪报 0 B / 可清理")
        XCTAssertFalse(line.contains("可清理"))
    }

    func testCleanupFixturePartialNeverShowsZeroOrDeletable() {
        let now = Date()
        let empty = RestoreBundleExtraCacheScanResult(items: [], issues: [])
        let extra = Track2CleanupTransparencyFixture.applyingExtra(
            empty, fixture: .partial, now: now)
        XCTAssertEqual(extra.incompleteKinds, [.personalizedBundle])
        XCTAssertTrue(extra.items.first?.measurementIncomplete == true)
        XCTAssertTrue(extra.items.first?.sizeMeasured == false)
        let state = Track2CleanupExtraCachePresentation.state(
            for: .personalizedBundle, result: extra)
        XCTAssertEqual(state, .incomplete)
        XCTAssertFalse(Track2CleanupExtraCachePresentation.allowsSelection(
            for: .personalizedBundle,
            items: extra.items,
            now: now,
            permissionDeniedKinds: extra.permissionDeniedKinds,
            incompleteKinds: extra.incompleteKinds,
            unknownKinds: extra.unknownKinds))
        let line = Track2CleanupExtraCachePresentation.statusLine(
            state: state,
            itemCount: extra.items.count,
            bytesText: "—",
            coolingRemainingSeconds: nil)
        XCTAssertTrue(line.contains("不完整"))
        XCTAssertFalse(line.contains("0 B"))
        XCTAssertFalse(line.contains("可清理"),
                       "不完整项不得出现任何「可清理」措辞")
    }

    func testCleanupExtraCacheCoolingBlocksSelectionUntilRevalidated() {
        let now = Date()
        let item = makeExtraItem(
            coolingDeadline: now.addingTimeInterval(120))
        let state = Track2CleanupExtraCachePresentation.state(
            for: .personalizedBundle,
            permissionDeniedKinds: [],
            incompleteKinds: [],
            unknownKinds: [])
        XCTAssertEqual(state, .normal)
        let remaining = Track2CleanupExtraCachePresentation
            .coolingRemainingSeconds(items: [item], now: now)
        XCTAssertEqual(remaining, 120)
        XCTAssertFalse(Track2CleanupExtraCachePresentation.allowsSelection(
            for: .personalizedBundle,
            items: [item],
            now: now,
            permissionDeniedKinds: [],
            incompleteKinds: [],
            unknownKinds: []),
            "冷却中的类别不得被勾选清理")
        let line = Track2CleanupExtraCachePresentation.statusLine(
            state: state, itemCount: 1, bytesText: "1 MB",
            coolingRemainingSeconds: remaining)
        XCTAssertTrue(line.contains("冷却中"))
        XCTAssertTrue(line.contains("120"))
        // Track 1 的唯一冷却口径：到期后必须重新核验，绝不自动解锁。
        let coolingText = Track2CleanupExtraCachePresentation.coolingDisplayText(
            items: [item], now: now)
        XCTAssertTrue(coolingText?.contains("到期后需重新核验") == true)
        let status = RestoreBundleCleaner.extraCacheCoolingStatus(
            item: item, now: now)
        XCTAssertTrue(status.isCooling)
        XCTAssertFalse(status.requiresRecheck)
        let expiredItem = makeExtraItem(
            coolingDeadline: now.addingTimeInterval(-30))
        let expired = RestoreBundleCleaner.extraCacheCoolingStatus(
            item: expiredItem, now: now)
        XCTAssertFalse(expired.isCooling)
        XCTAssertTrue(expired.requiresRecheck,
                      "归零只允许重新核验，不得据此解锁删除")
        let unknown = RestoreBundleCleaner.extraCacheCoolingStatus(
            item: makeExtraItem(), now: now)
        XCTAssertTrue(unknown.requiresRecheck,
                      "冷却未知必须 fail-closed 重新核验")
        let incomplete = RestoreBundleCleaner.extraCacheCoolingStatus(
            item: makeExtraItem(
                coolingDeadline: now.addingTimeInterval(120),
                incomplete: true),
            now: now)
        XCTAssertFalse(incomplete.isCooling)
        XCTAssertTrue(incomplete.requiresRecheck,
                      "测量不完整时冷却基准不可信")
    }

    func testCleanupCoolingCountdownOnlyRevalidatesAtZero() {
        let now = Date()
        let rejections = [
            RestoreBundleRejection(
                parentID: .privateTmp,
                name: "restore_bundle_a",
                reason: .cooling(remainingSeconds: 240)),
            RestoreBundleRejection(
                parentID: .privateTmp,
                name: "restore_bundle_b",
                reason: .cooling(remainingSeconds: 120)),
            RestoreBundleRejection(
                parentID: .privateTmp,
                name: "restore_bundle_nm",
                reason: .nameMismatch),
        ]
        let live = Track2CleanupCoolingCountdown.make(
            rejections: rejections,
            scannedAt: now.addingTimeInterval(-60),
            now: now)
        XCTAssertEqual(live.entries.count, 2, "非冷却拒绝项不得进入冷却摘要")
        XCTAssertEqual(live.earliestRemainingSeconds, 60)
        XCTAssertFalse(live.hasExpired)
        XCTAssertFalse(Track2CleanupCoolingCountdown.revalidationRequired(
            summary: live, isScanning: false, isDeleting: false))

        let expired = Track2CleanupCoolingCountdown.make(
            rejections: rejections,
            scannedAt: now.addingTimeInterval(-300),
            now: now)
        XCTAssertEqual(expired.earliestRemainingSeconds, 0)
        XCTAssertTrue(expired.hasExpired)
        XCTAssertTrue(Track2CleanupCoolingCountdown.revalidationRequired(
            summary: expired, isScanning: false, isDeleting: false),
            "归零只触发重新核验")
        XCTAssertFalse(Track2CleanupCoolingCountdown.revalidationRequired(
            summary: expired, isScanning: true, isDeleting: false))
        XCTAssertFalse(Track2CleanupCoolingCountdown.revalidationRequired(
            summary: expired, isScanning: false, isDeleting: true))
    }

    func testCleanupExtraCacheDeletionGateIsFailClosed() {
        let now = Date()
        let main = makeScan(now: now)
        let extra = makeExtraScan(
            items: [makeExtraItem()],
            scannedAt: now)

        func decide(
            extra extraValue: RestoreBundleExtraCacheScanResult? = extra,
            main mainValue: RestoreBundleScanResult? = main,
            scanning: Bool = false,
            deleting: Bool = false,
            terminating: Bool = false,
            restoreActive: Bool = false,
            operationBusy: Bool = false
        ) -> RestoreCacheCleanupDangerGate.Block? {
            Track2CleanupExtraCacheGate.decision(
                extraCache: extraValue,
                mainScanResult: mainValue,
                isScanning: scanning,
                isDeleting: deleting,
                isTerminating: terminating,
                restoreActive: restoreActive,
                operationBusy: operationBusy,
                now: now)
        }

        XCTAssertEqual(decide(extra: nil), .snapshotMissing)
        XCTAssertEqual(
            decide(main: nil), .snapshotMissing,
            "缺失主安全快照时必须阻断")
        XCTAssertEqual(
            decide(extra: makeExtraScan(scannedAt: nil)),
            .snapshotMissing)
        XCTAssertEqual(
            decide(extra: makeExtraScan(
                scannedAt: now.addingTimeInterval(-300))),
            .snapshotExpired,
            "过期快照必须阻断")
        XCTAssertEqual(decide(scanning: true), .scanning)
        XCTAssertEqual(decide(deleting: true), .deleting)
        XCTAssertEqual(decide(terminating: true), .terminating)
        XCTAssertEqual(
            decide(restoreActive: true),
            .restoreBlocked(.leaseActive(
                reason: "当前有恢复任务在执行，已拒绝清理额外缓存。")))
        XCTAssertEqual(decide(operationBusy: true), .operationBusy)
        XCTAssertEqual(
            decide(main: makeScan(
                now: now,
                processGate: .active(names: ["DeviceService"]))),
            .processBlocked(.active(names: ["DeviceService"])))
        XCTAssertEqual(
            decide(main: makeScan(
                now: now,
                operationGate: .busy(operation: "Restore"))),
            .operationBusy)
        XCTAssertEqual(
            decide(main: makeScan(
                now: now,
                restoreGate: .leaseActive(reason: "Restore 租约活跃"))),
            .restoreBlocked(.leaseActive(reason: "Restore 租约活跃")))
        XCTAssertNil(decide(), "全部门禁放行时才允许进入二次确认")
    }

    func testCleanupExtraCacheStatePriorityAndSelection() {
        let now = Date()
        XCTAssertEqual(
            Track2CleanupExtraCachePresentation.state(
                for: .configuratorFirmware,
                permissionDeniedKinds: [.configuratorFirmware],
                incompleteKinds: [.configuratorFirmware],
                unknownKinds: [.configuratorFirmware]),
            .permissionDenied,
            "受限优先于未知/不完整，绝不能因其他状态被误判为可清理")
        XCTAssertEqual(
            Track2CleanupExtraCachePresentation.state(
                for: .configuratorFirmware,
                permissionDeniedKinds: [],
                incompleteKinds: [],
                unknownKinds: [.configuratorFirmware]),
            .unknown)
        XCTAssertEqual(
            Track2CleanupExtraCachePresentation.state(
                for: .configuratorFirmware,
                permissionDeniedKinds: [],
                incompleteKinds: [.configuratorFirmware],
                unknownKinds: []),
            .incomplete)
        XCTAssertEqual(
            Track2CleanupExtraCachePresentation.state(
                for: .configuratorFirmware,
                permissionDeniedKinds: [],
                incompleteKinds: [],
                unknownKinds: []),
            .normal)
        let item = makeExtraItem(kind: .configuratorFirmware, name: "Firmware")
        XCTAssertTrue(Track2CleanupExtraCachePresentation.allowsSelection(
            for: .configuratorFirmware,
            items: [item],
            now: now,
            permissionDeniedKinds: [],
            incompleteKinds: [],
            unknownKinds: []))
        XCTAssertFalse(Track2CleanupExtraCachePresentation.allowsSelection(
            for: .configuratorFirmware,
            items: [],
            now: now,
            permissionDeniedKinds: [],
            incompleteKinds: [],
            unknownKinds: []),
            "没有任何条目的类别不得勾选")
        let line = Track2CleanupExtraCachePresentation.statusLine(
            state: .normal,
            itemCount: 2,
            bytesText: "1 MB",
            coolingRemainingSeconds: nil)
        XCTAssertTrue(line.contains("2 项"))
        XCTAssertTrue(line.contains("1 MB"))
    }

    func testCleanupExtraOnlyGuidanceMessage() {
        XCTAssertTrue(Track2CleanupExtraOnlyGuidance.shouldShow(
            hasRestoreBundleCandidates: false,
            hasExtraCacheItems: true))
        XCTAssertFalse(Track2CleanupExtraOnlyGuidance.shouldShow(
            hasRestoreBundleCandidates: true,
            hasExtraCacheItems: true))
        XCTAssertFalse(Track2CleanupExtraOnlyGuidance.shouldShow(
            hasRestoreBundleCandidates: false,
            hasExtraCacheItems: false))
        let message = Track2CleanupExtraOnlyGuidance.message(
            extraBytesText: "16.8 GB")
        XCTAssertTrue(message.contains("restore_bundle_*"))
        XCTAssertTrue(message.contains("16.8 GB"))
        XCTAssertTrue(message.contains("人工勾选"))
    }

    func testCleanupRelaunchCopyIsHonestAndNoFakeRestart() throws {
        let copy = Track2CleanupTransparencyCopy.relaunchButtonTitle
        XCTAssertTrue(copy.contains("退出后手动重新打开"),
                      "terminate(nil) 只会退出，文案必须如实")
        XCTAssertFalse(copy.contains("重启"))
        XCTAssertTrue(Track2CleanupTransparencyCopy.relaunchExplanation
            .contains("不会自动重启"))

        let view = try source("RestoreCacheCleanupView.swift")
        XCTAssertTrue(view.contains("Track2CleanupTransparencyCopy.relaunchButtonTitle"))
        XCTAssertFalse(view.contains("L10n.t(\"重启 MRA\")"),
                       "不得再出现「重启 MRA」按钮文案")
        XCTAssertFalse(view.contains("L10n.t(\"重启 MRA 以生效\")"))
        XCTAssertTrue(view.contains("terminate(nil)"))
        // 透明化基础设施必须接线：受限横幅 / 冷却摘要 / 额外缓存门禁 / 引导。
        XCTAssertTrue(view.contains("r1132-extra-cache-permission-banner"))
        XCTAssertTrue(view.contains("r10-cache-cooling-summary"))
        XCTAssertTrue(view.contains("r10-cache-cooling-toggle"))
        XCTAssertTrue(view.contains("r1132-cleanup-extra-only-guidance"))
        XCTAssertTrue(view.contains("Track2CleanupExtraCacheGate.decision"))
        XCTAssertTrue(view.contains("extraCacheDeletionGateDecision"))
        XCTAssertTrue(view.contains("extraCache.hasPermissionDenial"))
    }

    // MARK: - 3. 高速通道灯（五态 + 准备态）

    func testUSBLampNormal480IsNeutralNotWarning() {
        let lamp = Track2USBLampPresentation.running(makeUSBLinkSnapshot(
            speedText: "480 Mb/s",
            usedHighSpeedChannel: false))
        XCTAssertTrue(lamp.isVisible)
        XCTAssertEqual(lamp.text, "正常刷机 · 480 Mb/s")
        XCTAssertEqual(lamp.tone, .normal)
        XCTAssertNil(lamp.secondaryText)
        XCTAssertEqual(lamp.accessibilityIdentifier, "usb-link-lamp-running")
    }

    func testUSBLampVerifiedModelCurrent480ShowsParallelHistory() {
        let lamp = Track2USBLampPresentation.running(makeUSBLinkSnapshot(
            speedText: "480 Mb/s",
            usedHighSpeedChannel: false,
            isAvailableHighSpeedModel: true,
            verifiedModelText: "本机型曾实测 10 Gb/s"))
        XCTAssertEqual(lamp.text, "正常刷机 · 480 Mb/s",
                       "当前实测只能显示当前速率")
        XCTAssertEqual(lamp.secondaryText, "本机型曾实测 10 Gb/s",
                       "历史能力只能并列提示，绝不冒充当前")
        XCTAssertEqual(lamp.tone, .normal)
    }

    func testUSBLampMeasured10GIsGreenHighSpeed() {
        let lamp = Track2USBLampPresentation.running(makeUSBLinkSnapshot(
            speedText: "10 Gb/s",
            topologyText: "直连主机",
            usedHighSpeedChannel: true,
            isAvailableHighSpeedModel: true,
            verifiedModelText: "本机型曾实测 10 Gb/s"))
        XCTAssertEqual(lamp.text, "高速通道 · 10 Gb/s")
        XCTAssertEqual(lamp.tone, .highSpeed)
        XCTAssertEqual(lamp.secondaryText, "直连主机")
    }

    func testUSBLampUnknownNeverInfersHighSpeed() {
        let lamp = Track2USBLampPresentation.running(
            makeUSBLinkSnapshot(displayText: "USB 通道未知"))
        XCTAssertTrue(lamp.isVisible)
        XCTAssertEqual(lamp.text, "USB 通道未知（等待协商速率）")
        XCTAssertEqual(lamp.tone, .neutral)
        XCTAssertEqual(lamp.accessibilityIdentifier, "usb-link-lamp-unknown")
        XCTAssertNil(lamp.secondaryText)
    }

    func testUSBLampSpeedWithoutChannelConfirmationStaysNeutral() {
        let lamp = Track2USBLampPresentation.running(makeUSBLinkSnapshot(
            speedText: "10 Gb/s",
            usedHighSpeedChannel: nil))
        XCTAssertEqual(lamp.tone, .neutral)
        XCTAssertTrue(lamp.text.contains("未确认"))
        XCTAssertFalse(lamp.text.contains("高速通道 ·"))
    }

    func testUSBLampPreparationOnlyWhenVerifiedBenchmarkHit() {
        let hit = Track2USBLampPresentation.preparation(
            makeUSBLinkSnapshot(
                isAvailableHighSpeedModel: true,
                verifiedModelText: "本机型曾实测 10 Gb/s",
                displayText: "可用高速通道（本机型曾实测 10 Gb/s）"))
        XCTAssertTrue(hit.isVisible)
        XCTAssertEqual(hit.text, "可用高速通道（本机型曾实测 10 Gb/s）")
        XCTAssertEqual(hit.tone, .available,
                       "准备态只是「可用」，不得用高速绿冒充当前")
        XCTAssertEqual(hit.accessibilityIdentifier, "usb-link-lamp-available")

        let miss = Track2USBLampPresentation.preparation(
            makeUSBLinkSnapshot(isAvailableHighSpeedModel: false))
        XCTAssertFalse(miss.isVisible, "未命中基准库不亮「可用高速通道」")
        XCTAssertFalse(Track2USBLampPresentation.preparation(
            makeUSBLinkSnapshot()).isVisible)
    }

    func testUSBLampABParallelDoesNotCrossContaminate() {
        let a = Track2USBLampPresentation.running(makeUSBLinkSnapshot(
            speedText: "10 Gb/s",
            usedHighSpeedChannel: true,
            attemptID: UUID()))
        let b = Track2USBLampPresentation.running(makeUSBLinkSnapshot(
            speedText: "480 Mb/s",
            usedHighSpeedChannel: false,
            attemptID: UUID()))
        XCTAssertEqual(a.text, "高速通道 · 10 Gb/s")
        XCTAssertEqual(b.text, "正常刷机 · 480 Mb/s")
        XCTAssertEqual(a.tone, .highSpeed)
        XCTAssertEqual(b.tone, .normal)
        XCTAssertNotEqual(a.text, b.text)
        // A/B 夹具的确定性归属：奇数 ECID 末位判为第二台，绝不共用一盏灯。
        XCTAssertTrue(USBLinkSpeedFixtures.isSecondFixtureDevice(
            attemptID: nil, canonicalECID: "00008103-001D39003660801F"))
        XCTAssertFalse(USBLinkSpeedFixtures.isSecondFixtureDevice(
            attemptID: nil, canonicalECID: "00008103-001D39003660801E"))
    }

    func testUSBFixturePureMappingCoversFiveStates() {
        // Track 1 提供的纯映射入口：不依赖进程环境，直接断言五态夹具文案。
        let high = USBLinkSpeedFixtures.displaySnapshot(
            fixture: .high10g,
            attemptID: nil,
            canonicalECID: nil,
            availabilityOnly: false)
        XCTAssertEqual(high.speedText, "10 Gb/s")
        XCTAssertEqual(high.usedHighSpeedChannel, true)
        XCTAssertEqual(high.displayText, "高速通道 · 10 Gb/s")
        XCTAssertEqual(Track2USBLampPresentation.running(high).tone, .highSpeed)

        let normal = USBLinkSpeedFixtures.displaySnapshot(
            fixture: .normal480,
            attemptID: nil,
            canonicalECID: nil,
            availabilityOnly: false)
        XCTAssertEqual(normal.speedText, "480 Mb/s")
        XCTAssertEqual(normal.usedHighSpeedChannel, false)
        XCTAssertEqual(normal.displayText, "正常刷机 · 480 Mb/s")
        let normalLamp = Track2USBLampPresentation.running(normal)
        XCTAssertEqual(normalLamp.tone, .normal)
        XCTAssertNil(normalLamp.secondaryText)

        let verified = USBLinkSpeedFixtures.displaySnapshot(
            fixture: .verified480,
            attemptID: nil,
            canonicalECID: nil,
            availabilityOnly: false)
        XCTAssertEqual(verified.speedText, "480 Mb/s")
        XCTAssertEqual(verified.usedHighSpeedChannel, false)
        XCTAssertEqual(verified.isAvailableHighSpeedModel, true)
        XCTAssertEqual(verified.verifiedModelText, "本机型曾实测 10 Gb/s")
        let verifiedLamp = Track2USBLampPresentation.running(verified)
        XCTAssertEqual(verifiedLamp.text, "正常刷机 · 480 Mb/s")
        XCTAssertEqual(verifiedLamp.secondaryText, "本机型曾实测 10 Gb/s",
                       "夹具命中基准只能并列，绝不把历史能力当当前")

        let unknown = USBLinkSpeedFixtures.displaySnapshot(
            fixture: .unknown,
            attemptID: nil,
            canonicalECID: nil,
            availabilityOnly: false)
        XCTAssertNil(unknown.speedText)
        XCTAssertNil(unknown.usedHighSpeedChannel)
        XCTAssertEqual(Track2USBLampPresentation.running(unknown).tone, .neutral)
        XCTAssertEqual(Track2USBLampPresentation.running(unknown).text,
                       "USB 通道未知（等待协商速率）")

        let availabilityHigh = USBLinkSpeedFixtures.displaySnapshot(
            fixture: .high10g,
            attemptID: nil,
            canonicalECID: nil,
            availabilityOnly: true)
        XCTAssertEqual(availabilityHigh.isAvailableHighSpeedModel, true)
        XCTAssertEqual(
            Track2USBLampPresentation.preparation(availabilityHigh).text,
            "可用高速通道（本机型曾实测 10 Gb/s）")
        let availabilityNormal = USBLinkSpeedFixtures.displaySnapshot(
            fixture: .normal480,
            attemptID: nil,
            canonicalECID: nil,
            availabilityOnly: true)
        XCTAssertFalse(
            Track2USBLampPresentation.preparation(availabilityNormal).isVisible,
            "未命中实测基准不得亮「可用高速通道」")

        // A/B 夹具：偶数 ECID 末位=第一台（高速），奇数=第二台（普通）。
        let abA = USBLinkSpeedFixtures.displaySnapshot(
            fixture: .ab,
            attemptID: nil,
            canonicalECID: "00008103-001D39003660801E",
            availabilityOnly: false)
        let abB = USBLinkSpeedFixtures.displaySnapshot(
            fixture: .ab,
            attemptID: nil,
            canonicalECID: "00008103-001D39003660801F",
            availabilityOnly: false)
        XCTAssertEqual(abA.usedHighSpeedChannel, true)
        XCTAssertEqual(abB.usedHighSpeedChannel, false)
        XCTAssertEqual(Track2USBLampPresentation.running(abA).text,
                       "高速通道 · 10 Gb/s")
        XCTAssertEqual(Track2USBLampPresentation.running(abB).text,
                       "正常刷机 · 480 Mb/s")
    }

    func testUSBDualDeviceHintTextsMerge() {
        let both = USBDualDeviceHint(
            sameBusText: "两台设备在同一 USB 根总线，分插左右不同侧接口可避免抢带宽",
            powerText: "多机并行刷机建议主机接通电源适配器")
        XCTAssertEqual(
            Track2USBDualHintPresentation.texts(both).count, 2)
        XCTAssertEqual(
            Track2USBDualHintPresentation.texts(
                USBDualDeviceHint(
                    sameBusText: nil,
                    powerText: "多机并行刷机建议主机接通电源适配器")),
            ["多机并行刷机建议主机接通电源适配器"])
        XCTAssertEqual(
            Track2USBDualHintPresentation.texts(
                USBDualDeviceHint(sameBusText: "  ", powerText: nil)),
            [])
        XCTAssertEqual(Track2USBDualHintPresentation.texts(nil), [])
    }

    func testHistoryLampUsesPersistedTriState() {
        let high = Track2USBLampPresentation.history(
            linkSpeedText: "10 Gb/s",
            topologyText: "直连主机",
            usedHighSpeedChannel: true)
        XCTAssertEqual(high.text, "高速通道 · 10 Gb/s")
        XCTAssertEqual(high.secondaryText, "直连主机")
        XCTAssertEqual(high.tone, .highSpeed)
        XCTAssertEqual(high.accessibilityIdentifier, "restore-history-lamp")

        let normal = Track2USBLampPresentation.history(
            linkSpeedText: "480 Mb/s",
            topologyText: nil,
            usedHighSpeedChannel: false)
        XCTAssertEqual(normal.text, "正常刷机 · 480 Mb/s")
        XCTAssertEqual(normal.tone, .normal)
        XCTAssertNil(normal.secondaryText)

        let unknown = Track2USBLampPresentation.history(
            linkSpeedText: nil,
            topologyText: nil,
            usedHighSpeedChannel: nil)
        XCTAssertEqual(unknown.text, "通道类型未记录")
        XCTAssertEqual(unknown.tone, .neutral)

        let highWithoutSpeed = Track2USBLampPresentation.history(
            linkSpeedText: nil,
            topologyText: "经外接 Hub（Anker）",
            usedHighSpeedChannel: true)
        XCTAssertEqual(highWithoutSpeed.text, "高速通道 · 速率未记录")
        XCTAssertEqual(highWithoutSpeed.secondaryText, "经外接 Hub（Anker）")
    }

    func testTaskDetailsTopologySuffixNeverInventsTopology() {
        XCTAssertEqual(
            Track2USBLampPresentation.detailSuffix(topology: nil), "")
        XCTAssertEqual(
            Track2USBLampPresentation.detailSuffix(topology: "  "), "")
        XCTAssertEqual(
            Track2USBLampPresentation.detailSuffix(topology: "直连主机"),
            " · 直连主机")
    }

    // MARK: - 4. 视图接线与铁律

    func testRecoveryDetailConsumesSharedCenterForPrepAndRunning() throws {
        let view = try source("FirmwareRestoreWorkspaceView.swift")
        XCTAssertTrue(view.contains("USBLinkSpeedCenter.shared"),
                      "只消费 Track 1 共享中心")
        XCTAssertTrue(view.contains("availabilitySnapshot("),
                      "准备态必须消费可用高速快照")
        XCTAssertTrue(view.contains("displaySnapshot("),
                      "运行态必须消费实时快照")
        XCTAssertTrue(view.contains("dualDeviceHint("))
        XCTAssertTrue(view.contains("ui3-dual-device-hint"))
        XCTAssertTrue(view.contains("ViewThatFits(in: .horizontal)"),
                      "窄窗主操作按钮必须允许自动重排")
        XCTAssertTrue(view.contains("secondary-start-button"))
        XCTAssertTrue(view.contains("prep-revive-primary"))
        XCTAssertTrue(view.contains("ui3-task-usb-details"),
                      "任务详情折叠区必须展示通道类型/速率/拓扑")
    }

    func testHistoryRowShowsPersistedLinkFields() throws {
        let view = try source("PortRecentTaskSummaryView.swift")
        XCTAssertTrue(view.contains("record.usbLinkSpeedText"))
        XCTAssertTrue(view.contains("record.usbTopologyText"))
        XCTAssertTrue(view.contains("record.usedHighSpeedChannel"))
        XCTAssertTrue(view.contains("restore-history-lamp"))
        XCTAssertTrue(view.contains("restore-history-speed"))
        XCTAssertTrue(view.contains("restore-history-topology"))
        XCTAssertTrue(view.contains("历史任务不可取消"))
    }

    func testDeepSheetShowsIdentityLampsAndAdaptiveActions() throws {
        let view = try source("DeepRestoreSheet.swift")
        XCTAssertTrue(view.contains("model.usbLinkSnapshot"))
        XCTAssertTrue(view.contains("model.usbTrackingAttemptID"))
        XCTAssertTrue(view.contains("availabilitySnapshot("))
        XCTAssertTrue(view.contains("deep-restore-target-lamps"))
        XCTAssertTrue(view.contains("ViewThatFits(in: .horizontal)"))
        XCTAssertTrue(view.contains("deep-restore-start"))
        XCTAssertTrue(view.contains("deep-restore-stop"))
        XCTAssertFalse(view.contains("frame(width: 620"),
                       "窄窗布局不得依赖固定宽度")
    }

    func testViewsNeverWriteHistoryOrCreateSecondListenerOrQueryIOKit() throws {
        let files = [
            "FirmwareRestoreWorkspaceView.swift",
            "PortRecentTaskSummaryView.swift",
            "RestoreCacheCleanupView.swift",
            "DeepRestoreSheet.swift",
        ]
        for file in files {
            let text = try source(file)
            XCTAssertFalse(text.contains("USBHotplugMonitor("),
                           "\(file)：视图不得创建第二个热插拔监听器")
            XCTAssertFalse(text.contains("VerifiedHighSpeedModelStore"),
                           "\(file)：视图不得晋级机型")
            XCTAssertFalse(text.contains("IOServiceGetMatchingServices"),
                           "\(file)：视图路径不得做 IOKit 查询")
            XCTAssertFalse(text.contains("IORegistryEntryCreateCFProperty"),
                           "\(file)：视图路径不得读 IORegistry")
            XCTAssertFalse(text.contains("UsbLinkSpeed"),
                           "\(file)：视图不得直接读取 USB 速率属性")
            XCTAssertFalse(text.contains(".upsert("),
                           "\(file)：视图不得写历史记录")
            XCTAssertFalse(text.contains("RestoreHistoryStore().upsert"),
                           "\(file)：视图不得创建历史存储写入口")
        }
    }
}
