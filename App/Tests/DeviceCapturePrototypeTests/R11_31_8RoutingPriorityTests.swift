import CryptoKit
import Foundation
import XCTest
@testable import DeviceCapturePrototype

// R11.31.8 Track 3：外置门禁优先级（D6）+ P3 同步读取消除。
//
// 契约（冻结）：
// * 内部缓存已 `.verified` 时，外置预热根的任何异常（未挂载 / 只读 / ExFAT /
//   marker 损坏 / prepare 失败）只作为独立 `diagnostics` 出现，绝不否决预热；
//   并且路由绝不再读取 IPSW 的 BuildManifest（旧实现 spawn `/usr/bin/unzip -p`）。
// * 内部缓存 `.pendingVerification` / `.rejected` / `.notCached` 一律走官方
//   cfgutil，未验证记录不得放行；pending 只触发后台验证，本 attempt 不使用缓存。
// * `diagnostics` 不得替代 `preStartFallbackReason`：外置异常不是缓存损坏。
//
// 夹具全部位于每例独立的临时沙盒；不访问生产预热缓存、不接触真实设备、
// 不执行任何真实 Restore。外置根的只读 / ExFAT 状态通过注入
// `ExternalPrewarmEnvironment.volumeFacts` 模拟，不挂载真实卷。
// UserDefaults 中的 `ui.externalPrewarm.*` 与引擎开关在用例结束时恢复原值。

private let suiteRoot: URL = {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "mra-r11318-track3-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)",
            isDirectory: true)
    try? FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true)
    return url
}()

@MainActor
final class R11_31_8RoutingPriorityTests: XCTestCase {
    private var savedDefaultValues: [String: Any] = [:]
    private var savedAbsentDefaultKeys: Set<String> = []

    override class func tearDown() {
        try? FileManager.default.removeItem(at: suiteRoot)
        super.tearDown()
    }

    override func tearDown() {
        restoreSavedDefaults()
        super.tearDown()
    }

    // MARK: - 1. 内部 verified × 外置正常/未挂载/只读/ExFAT/marker 损坏/prepare 失败

    func testVerifiedInternalCacheSurvivesEveryExternalRootState() async throws {
        configurePrewarm()
        for mode in ExternalRootMode.allCases {
            let fixture = try makeVerifiedFixture(label: "external-\(mode.rawValue)")
            let environment = try configureExternalRoot(mode)
            let decision = await route(fixture: fixture, environment: environment)

            XCTAssertTrue(
                decision.usesPrewarm,
                "内部 verified 缓存必须无视外置状态 \(mode.rawValue)，实际 \(decision.cause)")
            XCTAssertEqual(decision.cause, .prewarmReady, "\(mode.rawValue)")
            XCTAssertEqual(
                decision.bundleURL?.standardizedFileURL.path,
                fixture.bundleURL.standardizedFileURL.path,
                "\(mode.rawValue)：必须命中内部缓存目录")
            XCTAssertNil(
                decision.preStartFallbackReason,
                "\(mode.rawValue)：外置异常不是缓存回退原因")

            if let expected = mode.expectedDiagnosticSubstring {
                XCTAssertEqual(
                    decision.diagnostics.count, 1,
                    "\(mode.rawValue)：外置异常必须恰好生成一条独立诊断")
                let text = decision.diagnostics.joined(separator: " | ")
                XCTAssertTrue(
                    text.contains("外部预热根不可用："),
                    "\(mode.rawValue)：诊断文案必须以「外部预热根不可用：」开头，实际 \(text)")
                XCTAssertTrue(
                    text.contains(expected),
                    "\(mode.rawValue)：诊断必须带具体原因 \(expected)，实际 \(text)")
            } else {
                XCTAssertEqual(
                    decision.diagnostics, [],
                    "\(mode.rawValue)：外置根可用时不得制造异常诊断")
            }
        }
    }

    // MARK: - 2. P3：内部 verified 时不再为外置门禁读取 IPSW（不得 spawn unzip）

    func testP3UnreadableIPSWDoesNotBlockVerifiedInternalCache() async throws {
        configurePrewarm()
        let missingIPSW = URL(
            fileURLWithPath: "/Volumes/__mra_missing_volume__/x.ipsw")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: missingIPSW.path),
            "前提：该 IPSW 路径不可读/不存在")
        let fixture = try makeVerifiedFixture(
            label: "p3-unreadable",
            ipswURL: missingIPSW,
            writeRealIPSW: false)
        let environment = try configureExternalRoot(.active)

        let started = ContinuousClock.now
        let decision = await route(fixture: fixture, environment: environment)
        let elapsed = started.duration(to: .now)

        XCTAssertTrue(
            decision.usesPrewarm,
            "不可读的 IPSW 路径不得否决内部 verified 缓存，实际 \(decision.cause)")
        XCTAssertEqual(decision.cause, .prewarmReady)
        XCTAssertNil(decision.preStartFallbackReason)
        XCTAssertEqual(decision.diagnostics, [], "外置根可用时无异常诊断")
        XCTAssertLessThan(
            elapsed, .seconds(2),
            "P3：verified 决策必须快速返回（<2s），不得同步读取 25GB BuildManifest")
    }

    // MARK: - 3. 内部 verified × 外置 BuildManifest 绑定必然失败

    func testExternalBuildManifestBindingFailureNeverVetoesVerifiedCache() async throws {
        configurePrewarm()
        let fixture = try makeVerifiedFixture(label: "bind-mismatch")
        // 用另一份 BuildManifest 的真实 zip 覆盖 IPSW：旧实现的外置绑定必然 mismatch。
        let otherManifest = try buildManifestData(marker: "BBBB")
        try writeIPSWZip(at: fixture.ipswURL, buildManifest: otherManifest)
        XCTAssertNotEqual(
            sha256Hex(otherManifest),
            fixture.record.buildManifestSHA256,
            "前提：IPSW 的 BuildManifest 与内部记录不一致")
        let environment = try configureExternalRoot(.active)

        let started = ContinuousClock.now
        let decision = await route(fixture: fixture, environment: environment)
        let elapsed = started.duration(to: .now)

        XCTAssertTrue(
            decision.usesPrewarm,
            "不再调用外置 BuildManifest 绑定，verified 缓存必须可用，实际 \(decision.cause)")
        XCTAssertEqual(decision.cause, .prewarmReady)
        XCTAssertNil(decision.preStartFallbackReason)
        XCTAssertEqual(decision.diagnostics, [])
        XCTAssertLessThan(
            elapsed, .seconds(2),
            "绑定失败不得再拖慢/否决路由（<2s）")
    }

    // MARK: - 4. 内部 pendingVerification：本 attempt 绝不放行，只触发后台验证

    func testPendingVerificationNeverUsesCacheAndOnlyAffectsNextAttempt() async throws {
        configurePrewarm()
        let fixture = try makeVerifiedFixture(
            label: "pending",
            directoryRestoreVerified: nil,
            rejectionReason: nil)
        // 外置根处于正常可用状态（prepare 成功写 marker）：marker/开关不能当缓存。
        let environment = try configureExternalRoot(.active)

        let started = ContinuousClock.now
        let decision = await route(fixture: fixture, environment: environment)
        let elapsed = started.duration(to: .now)

        XCTAssertFalse(
            decision.usesPrewarm,
            "pendingVerification 记录绝不能被本次 attempt 当作可用缓存")
        XCTAssertNil(decision.bundleURL)
        guard case .recordNotVerified(let detail) = decision.cause else {
            return XCTFail("期望 .recordNotVerified，实际 \(decision.cause)")
        }
        XCTAssertTrue(
            detail.contains("尚未") || detail.contains("未完成验证"),
            "pending 原因必须说明尚未验证，实际 \(detail)")
        XCTAssertTrue(
            detail.contains("directoryRestoreVerified"),
            "pending 原因必须可追溯到 directoryRestoreVerified，实际 \(detail)")
        let reason = try XCTUnwrap(decision.preStartFallbackReason)
        // R11.31.8（D8）：历史缓存“待验证”不是校验失败，不得用失败文案冒充。
        XCTAssertTrue(
            reason.contains("待重新验证") || reason.contains("尚未完成验证"),
            reason)
        XCTAssertFalse(
            reason.contains("启动前预热校验失败"),
            "待验证不得显示为校验失败：\(reason)")
        XCTAssertEqual(decision.diagnostics, [], "外置根正常时无异常诊断")
        XCTAssertLessThan(
            elapsed, .seconds(2),
            "pending 只允许触发后台验证，不得在路由内阻塞等待验证完成")

        // 模拟 Track 2 后台验证完成：写回 verified 索引后，只影响下一次路由。
        var verifiedRecord = fixture.record
        verifiedRecord.directoryRestoreVerified = true
        verifiedRecord.directoryRestoreRejectionReason = nil
        try writeIndex(root: fixture.root, records: [verifiedRecord])
        fixture.manager.refresh()
        let healed = await route(fixture: fixture, environment: environment)
        XCTAssertTrue(
            healed.usesPrewarm,
            "后台验证完成后的下一次路由必须命中内部 verified 缓存")
        XCTAssertEqual(healed.cause, .prewarmReady)
        XCTAssertNil(healed.preStartFallbackReason)
    }

    func testPendingVerificationWithBrokenExternalRootStillOfficial() async throws {
        configurePrewarm()
        let fixture = try makeVerifiedFixture(
            label: "pending-external-broken",
            directoryRestoreVerified: nil,
            rejectionReason: nil)
        let environment = try configureExternalRoot(.exfat)

        let decision = await route(fixture: fixture, environment: environment)
        XCTAssertFalse(decision.usesPrewarm)
        guard case .recordNotVerified = decision.cause else {
            return XCTFail("期望 .recordNotVerified，实际 \(decision.cause)")
        }
        XCTAssertNil(decision.bundleURL)
        XCTAssertFalse(
            decision.diagnostics.isEmpty,
            "外置异常必须保留为独立诊断")
        XCTAssertTrue(
            decision.diagnostics.joined().contains("外部预热根不可用："),
            decision.diagnostics.joined())
        XCTAssertNotNil(
            decision.preStartFallbackReason,
            "未验证缓存必须给出安全回退原因")
    }

    // MARK: - 5. 内部 rejected：保留客观拒绝原因，绝不自动升级

    func testRejectedRecordRoutesOfficialAndPreservesReason() async throws {
        configurePrewarm()
        let fixture = try makeVerifiedFixture(
            label: "rejected",
            directoryRestoreVerified: false,
            rejectionReason: "BOOTABILITY_BRAIN_INVALID")
        let environment = try configureExternalRoot(.active)

        let decision = await route(fixture: fixture, environment: environment)
        XCTAssertFalse(decision.usesPrewarm)
        XCTAssertNil(decision.bundleURL)
        guard case .recordNotVerified(let detail) = decision.cause else {
            return XCTFail("期望 .recordNotVerified，实际 \(decision.cause)")
        }
        XCTAssertTrue(
            detail.contains("BOOTABILITY_BRAIN_INVALID"),
            "必须透出客观校验拒绝码，实际 \(detail)")
        XCTAssertTrue(
            detail.contains("directoryRestoreVerified"),
            "必须保留既有可追溯前缀，实际 \(detail)")
        let reason = try XCTUnwrap(decision.preStartFallbackReason)
        XCTAssertTrue(reason.contains("BOOTABILITY_BRAIN_INVALID"), reason)
        XCTAssertEqual(decision.diagnostics, [])
    }

    // MARK: - 6. 内部缺失：正常官方通道，不是外置/缓存失败

    func testMissingCacheRoutesCacheMissingNotExternalUnavailable() async throws {
        configurePrewarm()
        for mode in [ExternalRootMode.active, .corruptMarker] {
            let root = try makeSandbox("missing-\(mode.rawValue)")
            let ipsw = root.appendingPathComponent(
                "UniversalMac_27.1_26B131_Restore.ipsw")
            try Data(repeating: 0x33, count: 4096).write(to: ipsw)
            let manager = makeManager(root: root)
            let environment = try configureExternalRoot(mode)

            let decision = await route(
                manager: manager,
                ipswURL: ipsw,
                expectedBuildManifestSHA256: String(repeating: "f", count: 64),
                environment: environment)

            XCTAssertFalse(decision.usesPrewarm)
            XCTAssertNil(decision.bundleURL)
            XCTAssertEqual(
                decision.cause, .cacheMissing,
                "\(mode.rawValue)：未预热必须走正常官方通道，不是 externalRootUnavailable")
            XCTAssertNil(
                decision.preStartFallbackReason,
                "\(mode.rawValue)：未预热不得标记为失败")
            if mode.expectedDiagnosticSubstring != nil {
                XCTAssertFalse(
                    decision.diagnostics.isEmpty,
                    "\(mode.rawValue)：外置异常仍必须保留为独立诊断")
                XCTAssertTrue(
                    decision.diagnostics.joined().contains("外部预热根不可用："),
                    decision.diagnostics.joined())
            } else {
                XCTAssertEqual(decision.diagnostics, [])
            }
        }
    }

    // MARK: - 7. 内部 verified 但内部检查失败：cause 必须指向内部缓存

    func testVerifiedRecordInternalCheckFailuresKeepInternalCauses() async throws {
        configurePrewarm()
        let environment = try configureExternalRoot(.active)

        // 7a. 缓存目录缺失。
        do {
            let fixture = try makeVerifiedFixture(label: "check-bundle-missing")
            try FileManager.default.removeItem(at: fixture.bundleURL)
            let decision = await route(fixture: fixture, environment: environment)
            XCTAssertFalse(decision.usesPrewarm)
            XCTAssertEqual(decision.cause, .bundleDirectoryMissing)
            XCTAssertNotNil(decision.preStartFallbackReason)
            XCTAssertEqual(decision.diagnostics, [])
        }

        // 7b. BuildManifest 与所选固件不一致。
        do {
            let fixture = try makeVerifiedFixture(label: "check-manifest")
            let decision = await route(
                fixture: fixture,
                expectedBuildManifestSHA256: sha256Hex(Data("other-firmware".utf8)),
                environment: environment)
            XCTAssertFalse(decision.usesPrewarm)
            XCTAssertEqual(decision.cause, .buildManifestMismatch)
            let reason = try XCTUnwrap(decision.preStartFallbackReason)
            XCTAssertTrue(reason.contains("BuildManifest"), reason)
        }

        // 7c. 缺 BootabilityBundle。
        do {
            let fixture = try makeVerifiedFixture(
                label: "check-bootability",
                includeBootability: false)
            let decision = await route(fixture: fixture, environment: environment)
            XCTAssertFalse(decision.usesPrewarm)
            XCTAssertEqual(decision.cause, .bootabilityBundleMissing)
            XCTAssertNotNil(decision.preStartFallbackReason)
        }

        // 7d. quickVerify 失败（核心镜像被改写）。
        do {
            let fixture = try makeVerifiedFixture(label: "check-quick")
            let coreImage = fixture.bundleURL.appendingPathComponent(
                "Payload/Core.dmg")
            var tampered = try Data(contentsOf: coreImage)
            XCTAssertFalse(tampered.isEmpty)
            tampered[tampered.startIndex] = 0x7F
            try tampered.write(to: coreImage)
            let decision = await route(fixture: fixture, environment: environment)
            XCTAssertFalse(decision.usesPrewarm)
            guard case .quickVerifyFailed = decision.cause else {
                return XCTFail("期望 .quickVerifyFailed，实际 \(decision.cause)")
            }
            XCTAssertNotNil(decision.preStartFallbackReason)
            XCTAssertEqual(decision.diagnostics, [])
        }

        // 7e. 内部检查失败时外置诊断仍独立保留（不是被替换成缓存损坏）。
        do {
            let fixture = try makeVerifiedFixture(label: "check-diag")
            try FileManager.default.removeItem(at: fixture.bundleURL)
            let brokenEnvironment = try configureExternalRoot(.corruptMarker)
            let decision = await route(
                fixture: fixture, environment: brokenEnvironment)
            XCTAssertEqual(
                decision.cause, .bundleDirectoryMissing,
                "内部 cause 不得被外置异常覆盖")
            XCTAssertFalse(decision.diagnostics.isEmpty)
            let reason = try XCTUnwrap(decision.preStartFallbackReason)
            XCTAssertTrue(
                reason.contains("预热缓存目录不可用"),
                "preStartFallbackReason 必须指向内部缓存，实际 \(reason)")
            XCTAssertFalse(
                reason.contains("外部预热根"),
                "外置诊断绝不能替代安全回退原因，实际 \(reason)")
        }
    }

    // MARK: - 8. 同固件 SHA-256 别名复用（linkedIPSWPaths）

    func testLinkedIPSWAliasReuseStillPrewarms() async throws {
        configurePrewarm()
        let fixture = try makeVerifiedFixture(label: "alias")
        let aliasURL = try makeSandbox("alias-location")
            .appendingPathComponent(
                "UniversalMac_27.1_26B131_Restore.ipsw")
        // 别名在记录索引里由 linkedIPSWPaths 绑定，文件本身是否可读不参与路由。
        try Data(repeating: 0x44, count: 1024).write(to: aliasURL)
        var record = fixture.record
        record.linkedIPSWPaths = [aliasURL.path]
        try writeIndex(root: fixture.root, records: [record])
        fixture.manager.refresh()
        let environment = try configureExternalRoot(.active)

        let decision = await route(
            manager: fixture.manager,
            ipswURL: aliasURL,
            expectedBuildManifestSHA256: record.buildManifestSHA256,
            environment: environment)
        XCTAssertTrue(
            decision.usesPrewarm,
            "SHA-256 别名复用必须继续命中同一条 verified 记录，实际 \(decision.cause)")
        XCTAssertEqual(decision.cause, .prewarmReady)
        XCTAssertEqual(
            decision.bundleURL?.standardizedFileURL.path,
            fixture.bundleURL.standardizedFileURL.path)
        XCTAssertNil(decision.preStartFallbackReason)
    }

    // MARK: - 9. 强制官方开关：正常通道，无缓存回退原因

    func testForcedOfficialHasNoCacheFallbackReason() async throws {
        configurePrewarm(forceOfficial: true)
        let fixture = try makeVerifiedFixture(label: "forced")
        _ = try configureExternalRoot(.corruptMarker)

        let decision = await route(fixture: fixture, environment: .production())
        XCTAssertFalse(decision.usesPrewarm)
        XCTAssertNil(decision.bundleURL)
        XCTAssertEqual(decision.cause, .forcedOfficial)
        XCTAssertNil(
            decision.preStartFallbackReason,
            "强制官方是正常通道，不得标注缓存失败")
    }

    // MARK: - 10. M6 离线框架门禁 / P3 静态保证

    func testM6FrameworkGateIsNotTouchedByRoutingFile() throws {
        let source = try routingSourceText()
        XCTAssertFalse(
            source.contains("--allow-unverified-framework"),
            "路由文件不得引入任何未验证框架绕过开关")
        XCTAssertFalse(
            source.contains("selftest-framework-gate"),
            "helper 侧 selftest 不属于路由文件")
        XCTAssertFalse(
            source.contains("1860.1.5"),
            "路由文件不得改动/复制框架白名单")
        // helper 侧白名单与 selftest 的既有覆盖仍在
        // `R11_31_7PrewarmReliabilityTests.testFrameworkAllowlistUsesExactEqualityOnly`
        // 与 `testProductionHelperNeverEmitsFrameworkVerifiedOrAutoAddsOverride`，
        // 本文件不新增任何绕过或重复实现。
    }

    func testResolveRoutingNeverReadsExternalIPSWBuildManifest() throws {
        let source = try routingSourceText()
        let start = try XCTUnwrap(
            source.range(of: "static func resolveRouting("),
            "找不到 resolveRouting 定义")
        let end = try XCTUnwrap(
            source.range(
                of: "static func hasBootabilityBundle",
                range: start.upperBound..<source.endIndex),
            "resolveRouting 区域边界变化")
        let region = String(source[start.lowerBound..<end.lowerBound])

        for forbidden in [
            "ExternalPrewarmStore.routingDecision(",
            "bindBuildManifest",
            "IPSWMetadataReader",
            "readBuildManifestData",
            "/usr/bin/unzip",
            "Process()",
        ] {
            XCTAssertFalse(
                region.contains(forbidden),
                "P3：resolveRouting 区域不得出现同步 IPSW 读取/外置绑定入口：\(forbidden)")
        }
        for required in [
            "manager.refreshAsync()",
            "verificationState(forIPSWAt:",
            "ExternalPrewarmStore.prepare(",
            "verifyLegacyRecordIfNeeded",
            "diagnostics: diagnostics",
        ] {
            XCTAssertTrue(
                region.contains(required),
                "resolveRouting 区域缺少必需入口：\(required)")
        }
    }

    // MARK: - 11. 路由是纯决策：不改冻结 Attempt/记录，也不写缓存

    func testRoutingDecisionIsPureAndNeverWritesRecords() async throws {
        configurePrewarm()
        let fixture = try makeVerifiedFixture(label: "purity")
        let indexURL = fixture.root.appendingPathComponent("index.json")
        let indexBefore = try Data(contentsOf: indexURL)
        let entriesBefore = fixture.manager.entries
        let recordBefore = fixture.manager.verifiedRecord(
            forIPSWAt: fixture.ipswURL)
        let environment = try configureExternalRoot(.corruptMarker)

        let first = await route(fixture: fixture, environment: environment)
        let second = await route(fixture: fixture, environment: environment)

        XCTAssertEqual(
            first, second,
            "同一输入下路由决策必须是纯函数结果（含 diagnostics）")
        XCTAssertTrue(first.usesPrewarm)
        XCTAssertFalse(first.diagnostics.isEmpty)
        XCTAssertNil(first.preStartFallbackReason)

        XCTAssertEqual(
            try Data(contentsOf: indexURL), indexBefore,
            "路由不得改写 index.json（无 Record 侧写）")
        XCTAssertEqual(
            fixture.manager.entries, entriesBefore,
            "路由不得改写已加载记录")
        XCTAssertEqual(
            fixture.manager.verifiedRecord(forIPSWAt: fixture.ipswURL),
            recordBefore,
            "路由不得改变记录的验证状态")
    }

    // MARK: - 12. 活动 Restore：路由只做下一次决策，不改冻结 Attempt/记录

    func testActiveRestoreOnlyGetsNextDecisionWithoutRecordWrites() async throws {
        configurePrewarm()
        let fixture = try makeVerifiedFixture(label: "active-restore")
        let indexURL = fixture.root.appendingPathComponent("index.json")
        let indexBefore = try Data(contentsOf: indexURL)
        ActiveOperationCoordinator.shared.resetForTesting()
        defer { ActiveOperationCoordinator.shared.resetForTesting() }
        guard let session = ActiveOperationCoordinator.shared.begin(
            kind: .standardRestore,
            ecidCanonicalHex: "0123456789ABCDEF",
            cpid: 0x8112,
            bdid: 0x000A,
            payload: .localIPSW(
                url: fixture.ipswURL, contentDigest: "fixture"),
            portDescription: "R11.31.8 track3 test") else {
            return XCTFail("无法建立活动 Restore 会话夹具（不涉及真实设备）")
        }
        XCTAssertTrue(ActiveOperationCoordinator.shared.isBusy)
        let environment = try configureExternalRoot(.corruptMarker)

        let decision = await route(fixture: fixture, environment: environment)

        XCTAssertTrue(
            decision.usesPrewarm,
            "活动 Restore 只影响下一次决策的可用性，不得改写已验证缓存")
        XCTAssertEqual(decision.cause, .prewarmReady)
        XCTAssertNil(decision.preStartFallbackReason)
        XCTAssertFalse(decision.diagnostics.isEmpty)
        XCTAssertEqual(
            try Data(contentsOf: indexURL), indexBefore,
            "路由不得改写已冻结 Attempt 所依赖的索引/记录")
        ActiveOperationCoordinator.shared.end(id: session.id)
        XCTAssertFalse(ActiveOperationCoordinator.shared.isBusy)
    }

    // MARK: - 夹具 / 工具

    private struct VerifiedFixture {
        let root: URL
        let manager: PrewarmBundleManager
        let record: PrewarmBundleRecord
        let ipswURL: URL
        let bundleURL: URL
    }

    private enum ExternalRootMode: String, CaseIterable {
        case active
        case unmounted
        case readOnly
        case exfat
        case corruptMarker
        case prepareFailure

        var expectedDiagnosticSubstring: String? {
            switch self {
            case .active:
                return nil
            case .unmounted:
                return "外部卷不可用或未挂载"
            case .readOnly:
                return "外部卷为只读"
            case .exfat:
                return "文件系统不受支持"
            case .corruptMarker:
                return "外部预热标记格式无效"
            case .prepareFailure:
                return "无法创建外部预热根目录"
            }
        }
    }

    private func makeSandbox(_ label: String) throws -> URL {
        let url = suiteRoot.appendingPathComponent(
            "\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeManager(root: URL) -> PrewarmBundleManager {
        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        environment.volumeIsOnline = { _ in true }
        return PrewarmBundleManager(environment: environment)
    }

    private func injectVolumeEnvironment(
        filesystemTypeName: String,
        isReadOnly: Bool
    ) -> ExternalPrewarmEnvironment {
        var environment = ExternalPrewarmEnvironment.production()
        environment.volumeFacts = { _ in
            ExternalPrewarmVolumeFacts(
                filesystemTypeName: filesystemTypeName,
                mountPoint: "/mra-track3-injected-volume",
                isReadOnly: isReadOnly,
                isLocal: true)
        }
        return environment
    }

    /// 配置外置根并返回该模式对应的注入环境。只写 UserDefaults（用例结束恢复），
    /// 不写生产预热根；只读/ExFAT 仅替换 statfs 结果，不挂载真实卷。
    private func configureExternalRoot(
        _ mode: ExternalRootMode
    ) throws -> ExternalPrewarmEnvironment {
        switch mode {
        case .active:
            let root = try makeSandbox("external-active")
            setDefault(ExternalPrewarmPreferences.enabledKey, true)
            setDefault(ExternalPrewarmPreferences.rootPathKey, root.path)
            return .production()
        case .unmounted:
            // 根与其父目录都不存在：statfs 失败 → volumeUnavailableOrUnmounted。
            let missingParent = suiteRoot.appendingPathComponent(
                "missing-parent-\(UUID().uuidString)", isDirectory: true)
            let root = missingParent.appendingPathComponent(
                "ExternalPrewarm", isDirectory: true)
            setDefault(ExternalPrewarmPreferences.enabledKey, true)
            setDefault(ExternalPrewarmPreferences.rootPathKey, root.path)
            return .production()
        case .readOnly:
            let root = try makeSandbox("external-readonly")
            setDefault(ExternalPrewarmPreferences.enabledKey, true)
            setDefault(ExternalPrewarmPreferences.rootPathKey, root.path)
            return injectVolumeEnvironment(
                filesystemTypeName: "apfs", isReadOnly: true)
        case .exfat:
            let root = try makeSandbox("external-exfat")
            setDefault(ExternalPrewarmPreferences.enabledKey, true)
            setDefault(ExternalPrewarmPreferences.rootPathKey, root.path)
            return injectVolumeEnvironment(
                filesystemTypeName: "exfat", isReadOnly: false)
        case .corruptMarker:
            let root = try makeSandbox("external-corrupt-marker")
            try Data("<<< not a marker >>>".utf8).write(
                to: root.appendingPathComponent(
                    ExternalPrewarmMarker.fileName))
            setDefault(ExternalPrewarmPreferences.enabledKey, true)
            setDefault(ExternalPrewarmPreferences.rootPathKey, root.path)
            return .production()
        case .prepareFailure:
            // 目录不存在且 mkdir 失败：prepare 走到 rootCreateFailed。
            let root = try makeSandbox("external-prepare-failure")
            setDefault(ExternalPrewarmPreferences.enabledKey, true)
            setDefault(ExternalPrewarmPreferences.rootPathKey, root.path)
            var environment = ExternalPrewarmEnvironment.production()
            let rootPath = root.standardizedFileURL.path
            environment.pathKind = { url in
                if url.standardizedFileURL.path == rootPath {
                    return .missing
                }
                return ExternalPrewarmPosix.pathKind(at: url)
            }
            environment.createDirectory = { _ in
                ExternalPrewarmDirectoryCreate(outcome: .failed)
            }
            return environment
        }
    }

    private func buildManifestData(marker: String) throws -> Data {
        let plist: [String: Any] = [
            "ProductVersion": "27.1",
            "Marker": marker,
            "BuildIdentities": [
                [
                    "Manifest": [
                        "CoreDMG": [
                            "Info": ["Path": "Payload/Core.dmg"],
                        ],
                    ],
                ],
            ],
        ]
        return try PropertyListSerialization.data(
            fromPropertyList: plist, format: .xml, options: 0)
    }

    @discardableResult
    private func writeBundleStructure(
        at bundleURL: URL,
        buildManifest: Data,
        includeBootability: Bool = true
    ) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        try buildManifest.write(
            to: bundleURL.appendingPathComponent("BuildManifest.plist"))
        let core = bundleURL.appendingPathComponent("Payload/Core.dmg")
        try fm.createDirectory(
            at: core.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 8192).write(to: core)
        if includeBootability {
            let brain = bundleURL.appendingPathComponent(
                "BootabilityBundle/Restore/Bootability/BootabilityBrain.framework",
                isDirectory: true)
            try fm.createDirectory(at: brain, withIntermediateDirectories: true)
            let restorePlist: [String: Any] = ["RestoreBehavior": "Erase"]
            try PropertyListSerialization.data(
                fromPropertyList: restorePlist, format: .xml, options: 0)
                .write(to: bundleURL.appendingPathComponent(
                    "BootabilityBundle/Restore/Restore.plist"))
        }
        return bundleURL
    }

    @discardableResult
    private func writePrewarmManifest(
        bundleURL: URL,
        bundleKey: String,
        sourceIPSWPath: String
    ) throws -> PrewarmManifest {
        let scan = try PrewarmIntegrityChecker.scanBundle(at: bundleURL)
        let manifest = PrewarmManifest(
            schemaVersion: PrewarmIntegrityChecker.manifestSchemaVersion,
            bundleKey: bundleKey,
            sourceIPSWPath: sourceIPSWPath,
            sourceIPSPSize: 1024,
            sourceIPSWSHA256: String(repeating: "a", count: 64),
            sourceIPSWSampleDigest: "sample-digest",
            unpackDuration: 0,
            diskBytes: 0,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            buildManifestSHA256: scan.buildManifestSHA256,
            coreImageBaseline: scan.coreImageBaseline,
            entries: scan.entries)
        try PrewarmIntegrityChecker.writeManifest(manifest, to: bundleURL)
        return manifest
    }

    private func makeRecord(
        manifest: PrewarmManifest,
        ipswPath: String,
        linkedIPSWPaths: [String]? = nil,
        verified: Bool?,
        rejectionReason: String? = nil
    ) -> PrewarmBundleRecord {
        PrewarmBundleRecord(
            bundleKey: manifest.bundleKey,
            ipswPath: ipswPath,
            ipswSize: manifest.sourceIPSPSize,
            ipswSHA256: manifest.sourceIPSWSHA256,
            createdAt: manifest.createdAt,
            unpackDuration: manifest.unpackDuration,
            diskBytes: 0,
            buildManifestSHA256: manifest.buildManifestSHA256,
            linkedIPSWPaths: linkedIPSWPaths,
            directoryRestoreVerified: verified,
            directoryRestoreRejectionReason: rejectionReason)
    }

    private func writeIndex(
        root: URL,
        records: [PrewarmBundleRecord]
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(records)
        let recordsObject = try JSONSerialization.jsonObject(with: encoded)
        let file: [String: Any] = [
            "schemaVersion": 1,
            "records": recordsObject,
        ]
        let data = try JSONSerialization.data(
            withJSONObject: file, options: [.sortedKeys])
        try data.write(
            to: root.appendingPathComponent("index.json"), options: .atomic)
    }

    /// 生成真实 zip 形态的 IPSW（根含 BuildManifest.plist），供旧实现的
    /// `/usr/bin/unzip -p` 路径使用；新实现不得再读取它。
    private func writeIPSWZip(at ipswURL: URL, buildManifest: Data) throws {
        let staging = try makeSandbox("ipsw-src")
        let fm = FileManager.default
        try buildManifest.write(
            to: staging.appendingPathComponent("BuildManifest.plist"))
        try fm.createDirectory(
            at: staging.appendingPathComponent("Payload"),
            withIntermediateDirectories: true)
        try Data(repeating: 0x42, count: 4096).write(
            to: staging.appendingPathComponent("Payload/Core.dmg"))
        try runDitto(["-c", "-k", staging.path, ipswURL.path])
    }

    private func runDitto(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        let errorPipe = Pipe()
        process.standardError = errorPipe
        try process.run()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "R11_31_8RoutingPriorityTests",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey:
                    "ditto failed: \(arguments) " +
                    String(decoding: errorData, as: UTF8.self)])
        }
    }

    private func makeVerifiedFixture(
        label: String,
        ipswURL: URL? = nil,
        writeRealIPSW: Bool = true,
        includeBootability: Bool = true,
        buildManifestMarker: String = "AAAA",
        directoryRestoreVerified: Bool? = true,
        rejectionReason: String? = nil
    ) throws -> VerifiedFixture {
        let root = try makeSandbox("root-\(label)")
        let buildManifest = try buildManifestData(marker: buildManifestMarker)
        let effectiveIPSW = ipswURL
            ?? root.appendingPathComponent(
                "UniversalMac_27.1_26B131_Restore.ipsw")
        if writeRealIPSW {
            try writeIPSWZip(at: effectiveIPSW, buildManifest: buildManifest)
        } else if FileManager.default.fileExists(atPath: effectiveIPSW.path) {
            throw NSError(
                domain: "R11_31_8RoutingPriorityTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey:
                    "fixture error: must not write a real IPSW at \(effectiveIPSW.path)"])
        }
        let bundleKey = "pm-" + String(repeating: "b", count: 64)
        let bundleURL = root.appendingPathComponent(
            bundleKey, isDirectory: true)
        try writeBundleStructure(
            at: bundleURL,
            buildManifest: buildManifest,
            includeBootability: includeBootability)
        let prewarmManifest = try writePrewarmManifest(
            bundleURL: bundleURL,
            bundleKey: bundleKey,
            sourceIPSWPath: effectiveIPSW.path)
        let record = makeRecord(
            manifest: prewarmManifest,
            ipswPath: effectiveIPSW.path,
            verified: directoryRestoreVerified,
            rejectionReason: rejectionReason)
        try writeIndex(root: root, records: [record])
        let manager = makeManager(root: root)
        return VerifiedFixture(
            root: root,
            manager: manager,
            record: record,
            ipswURL: effectiveIPSW,
            bundleURL: bundleURL)
    }

    private func route(
        fixture: VerifiedFixture,
        expectedBuildManifestSHA256: String? = nil,
        environment: ExternalPrewarmEnvironment
    ) async -> PrewarmRoutingDecision {
        await route(
            manager: fixture.manager,
            ipswURL: fixture.ipswURL,
            expectedBuildManifestSHA256: expectedBuildManifestSHA256
                ?? fixture.record.buildManifestSHA256,
            environment: environment)
    }

    private func route(
        manager: PrewarmBundleManager,
        ipswURL: URL,
        expectedBuildManifestSHA256: String,
        environment: ExternalPrewarmEnvironment
    ) async -> PrewarmRoutingDecision {
        await PrewarmEngineRouting.resolveRouting(
            ipswURL: ipswURL,
            cpid: 0x8112,
            operation: .restore,
            isDeep: false,
            expectedBuildManifestSHA256: expectedBuildManifestSHA256,
            productVersion: "27.1",
            manager: manager,
            externalEnvironment: environment)
    }

    // MARK: - UserDefaults 隔离

    private func configurePrewarm(forceOfficial: Bool = false) {
        setDefault(PrewarmEnginePreferences.enabledKey, true)
        setDefault("ui.forceOfficialCfgutilOnly", forceOfficial)
        setDefault("ui.autoPrewarmOnRestore", false)
        setDefault(ExternalPrewarmPreferences.enabledKey, false)
        setDefault(ExternalPrewarmPreferences.rootPathKey, nil)
    }

    private func setDefault(_ key: String, _ value: Any?) {
        if savedDefaultValues[key] == nil,
           !savedAbsentDefaultKeys.contains(key) {
            if let existing = UserDefaults.standard.object(forKey: key) {
                savedDefaultValues[key] = existing
            } else {
                savedAbsentDefaultKeys.insert(key)
            }
        }
        if let value {
            UserDefaults.standard.set(value, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func restoreSavedDefaults() {
        for (key, value) in savedDefaultValues {
            UserDefaults.standard.set(value, forKey: key)
        }
        for key in savedAbsentDefaultKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
        savedDefaultValues = [:]
        savedAbsentDefaultKeys = []
    }

    // MARK: - 源码静态保证

    private func routingSourceText() throws -> String {
        let appRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // DeviceCapturePrototypeTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // App
        let sourceURL = appRoot.appendingPathComponent(
            "Sources/DeviceCapturePrototype/PrewarmEngineRouting.swift")
        return try String(contentsOf: sourceURL, encoding: .utf8)
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
