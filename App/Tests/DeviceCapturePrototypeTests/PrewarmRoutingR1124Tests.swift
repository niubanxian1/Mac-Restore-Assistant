import CryptoKit
import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.24 Task B：预热路由「跨路径」回归 + 回退原因可观测性。
///
/// 全部夹具都建在每例独立的临时沙盒里，用 `ditto` 造极小 `.ipsw`（zip），
/// 不依赖真实 20 GB 固件、不接触真实设备、不写用户预热缓存根目录。
/// 只覆盖路由决策与文案/原因分类，不启动任何真实 Restore。
@MainActor
final class PrewarmRoutingR1124Tests: XCTestCase {
    private var sandbox: URL!
    private var manifestData: Data!
    private var ipswURL: URL!

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "r1124-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: sandbox,
            withIntermediateDirectories: true)
        manifestData = Self.buildManifestData(
            productVersion: "27.0", marker: "AAAA")
        ipswURL = try makeFixtureIPSW(
            named: "UniversalMac_27.0_26A100_Restore.ipsw")
    }

    override func tearDownWithError() throws {
        restoreSavedDefaults()
        if let sandbox {
            try? FileManager.default.removeItem(at: sandbox)
        }
    }

    // MARK: - R11.31.7 契约：直点恢复不再采信三段弱采样

    /// 旧契约（R11.24）：IPSW 换路径后，路由凭「大小 + 采样摘要」直接复用缓存。
    /// 新契约（R11.31.7 P0-B/P1-7）：直点恢复只认**已绑定且通过结构校验**的记录；
    /// 未绑定别名一律 fail-closed 回退官方 cfgutil，绝不采信弱采样。
    func testMovedIPSWWithoutAliasBindingFallsBackToOfficial() async throws {
        let (manager, record) = try await makePrewarmed()
        let moved = try moveKeepingIPSWBasename()

        // 前置事实：记录层的跨路径查询仍支持「大小 + 采样」匹配（仅用于后台别名
        // 绑定与 UI 提示，不参与直点恢复资格）。
        XCTAssertEqual(
            manager.record(forIPSWAt: moved)?.bundleKey,
            record.bundleKey,
            "前置事实：移动后的 IPSW 仍应匹配到同一条预热记录")

        setDefault(PrewarmEnginePreferences.enabledKey, true)
        setDefault("ui.forceOfficialCfgutilOnly", false)
        setDefault("ui.externalPrewarm.enabled", false)
        let decision = await routingDecision(
            manager: manager,
            ipsw: moved,
            expectedManifest: record.buildManifestSHA256)

        XCTAssertFalse(
            decision.usesPrewarm,
            "直点恢复不得采信 legacyMovedMatch 三段弱采样")
        XCTAssertNil(decision.bundleURL)
        XCTAssertEqual(decision.cause, .cacheMissing)
        XCTAssertNil(
            decision.preStartFallbackReason,
            "尚未绑定别名属于正常官方通道，不是预热失败")

        let legacy = await PrewarmEngineRouting.resolveBundleURL(
            ipswURL: moved,
            cpid: 0x8112,
            operation: .restore,
            isDeep: false,
            expectedBuildManifestSHA256: record.buildManifestSHA256,
            manager: manager)
        XCTAssertNil(legacy)
    }

    /// 新契约：移动/复制后的同内容 IPSW 必须经后台整包 SHA-256 核验并绑定别名
    /// （0 次 `ditto`）后，才允许直点恢复命中同一缓存目录。
    func testAliasBindingUnlocksDirectRestoreForMovedIPSW() async throws {
        let (manager, record) = try await makePrewarmed()
        let moved = try moveKeepingIPSWBasename()

        let enqueueDecision = manager.enqueuePrewarm(ipswURL: moved)
        guard case .queuedForAliasVerification(let candidateKey) =
                enqueueDecision else {
            return XCTFail("期望 queuedForAliasVerification，实际 \(enqueueDecision)")
        }
        XCTAssertEqual(candidateKey, record.bundleKey)

        // 后台整包 SHA-256 核验 + EX 锁下写 linkedIPSWPaths。
        var bound = false
        for _ in 0..<400 {
            try await Task.sleep(nanoseconds: 25_000_000)
            if manager.record(forIPSWAt: moved) != nil,
               manager.indexedIPSWPaths.contains(
                   PrewarmRecordLookupIndex.canonicalPath(for: moved)) {
                bound = true
                break
            }
        }
        XCTAssertTrue(bound, "别名绑定必须在后台完成并刷新内存索引")

        setDefault(PrewarmEnginePreferences.enabledKey, true)
        setDefault("ui.forceOfficialCfgutilOnly", false)
        setDefault("ui.externalPrewarm.enabled", false)
        let decision = await routingDecision(
            manager: manager,
            ipsw: moved,
            expectedManifest: record.buildManifestSHA256)
        XCTAssertTrue(decision.usesPrewarm)
        XCTAssertEqual(decision.cause, .prewarmReady)
        XCTAssertNil(decision.preStartFallbackReason)
        let bundleURL = try XCTUnwrap(decision.bundleURL)
        XCTAssertEqual(bundleURL.lastPathComponent, record.bundleKey)
        XCTAssertEqual(
            bundleURL.standardizedFileURL.path,
            manager.bundleURL(forBundleKey: record.bundleKey)?
                .standardizedFileURL.path,
            "必须直接从同一条记录推导 bundleURL，不能二次路径全等查找")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: bundleURL.path),
            "选中的预热目录必须真实存在")
    }

    // MARK: - 同名/不同内容不得复用

    func testSameNameDifferentContentIPSWIsNotReused() async throws {
        let (manager, record) = try await makePrewarmed()
        let otherDirectory = sandbox.appendingPathComponent(
            "other-location", isDirectory: true)
        try FileManager.default.createDirectory(
            at: otherDirectory, withIntermediateDirectories: true)
        let different = try makeFixtureIPSW(
            named: "UniversalMac_27.0_26A999_Restore.ipsw",
            manifest: Self.buildManifestData(
                productVersion: "27.1", marker: "BBBB"))
        let sameNameDifferentContent = otherDirectory.appendingPathComponent(
            ipswURL.lastPathComponent)
        try FileManager.default.moveItem(
            at: different, to: sameNameDifferentContent)
        setDefault(PrewarmEnginePreferences.enabledKey, true)

        XCTAssertNil(
            manager.record(forIPSWAt: sameNameDifferentContent),
            "同名但内容不同的 IPSW 不得匹配旧缓存记录")

        let decision = await routingDecision(
            manager: manager,
            ipsw: sameNameDifferentContent,
            expectedManifest: record.buildManifestSHA256)
        XCTAssertFalse(decision.usesPrewarm)
        XCTAssertNil(decision.bundleURL)
        XCTAssertEqual(decision.cause, .cacheMissing)
        XCTAssertNil(
            decision.preStartFallbackReason,
            "尚未预热属于正常官方通道，不是失败")

        let legacy = await PrewarmEngineRouting.resolveBundleURL(
            ipswURL: sameNameDifferentContent,
            cpid: 0x8112,
            operation: .restore,
            isDeep: false,
            expectedBuildManifestSHA256: record.buildManifestSHA256,
            manager: manager)
        XCTAssertNil(legacy)
    }

    /// 大小/采样只负责选候选；BuildManifest 绑定校验不能被绕过。
    func testSizeMatchedRecordStillRequiresBuildManifestBinding() async throws {
        let (manager, record) = try await makePrewarmed()
        setDefault(PrewarmEnginePreferences.enabledKey, true)
        let otherManifest = Self.buildManifestData(
            productVersion: "27.1", marker: "BBBB")
        let expectedOther = Self.sha256Hex(otherManifest)

        // 路径 + 大小命中同一条记录，但期望的 BuildManifest 来自另一份固件。
        XCTAssertEqual(
            manager.record(forIPSWAt: ipswURL)?.bundleKey, record.bundleKey)
        let decision = await routingDecision(
            manager: manager,
            expectedManifest: expectedOther)
        XCTAssertFalse(decision.usesPrewarm)
        XCTAssertNil(decision.bundleURL)
        XCTAssertEqual(decision.cause, .buildManifestMismatch)
        let reason = try XCTUnwrap(decision.preStartFallbackReason)
        XCTAssertTrue(reason.contains("BuildManifest"), reason)
        XCTAssertTrue(reason.contains("启动前预热校验失败"), reason)

        let legacy = await PrewarmEngineRouting.resolveBundleURL(
            ipswURL: ipswURL,
            cpid: 0x8112,
            operation: .restore,
            isDeep: false,
            expectedBuildManifestSHA256: expectedOther,
            manager: manager)
        XCTAssertNil(legacy)
    }

    // MARK: - 启动前校验失败的具体原因

    /// R11.31.8 契约（D6）：外置预热根不是缓存数据源，异常不得否决
    /// 内部已通过验证的缓存；只保留独立诊断。
    func testVerifiedInternalCacheSurvivesUnavailableExternalPrewarmRoot() async throws {
        let (manager, record) = try await makePrewarmed()
        setDefault(PrewarmEnginePreferences.enabledKey, true)
        // 外部预热根配置成一个普通文件：确定性得到 rootIsNotDirectory，
        // 不会创建目录、不会写 marker、不再读取真实卷信息。
        let notADirectory = sandbox.appendingPathComponent(
            "external-root-not-a-directory")
        try Data("not a directory".utf8).write(to: notADirectory)
        setDefault("ui.externalPrewarm.enabled", true)
        setDefault("ui.externalPrewarm.rootPath", notADirectory.path)

        XCTAssertNotNil(
            manager.bundlePath(forIPSWAt: ipswURL),
            "前置事实：本机确实有可用的预热缓存")

        let decision = await routingDecision(
            manager: manager,
            expectedManifest: record.buildManifestSHA256)
        XCTAssertTrue(
            decision.usesPrewarm,
            "外置根异常只作诊断，不得否决内部 verified 缓存")
        XCTAssertEqual(decision.bundleURL?.lastPathComponent, record.bundleKey)
        XCTAssertNil(
            decision.preStartFallbackReason,
            "内部缓存可用时外置异常不是预热失败")
        XCTAssertTrue(
            decision.diagnostics.contains(where: {
                $0.contains("外部预热根不可用")
            }),
            "\(decision.diagnostics)")
    }

    func testMissingBootabilityBundleYieldsReason() async throws {
        let root = sandbox.appendingPathComponent(
            "root-no-bootability", isDirectory: true)
        let manager = makeManager(root: root)
        let noBootability = try makeFixtureIPSW(
            named: "UniversalMac_27.0_26A101_Restore.ipsw",
            includeBootabilityBundle: false)
        let prewarmed = await manager.prewarm(ipswURL: noBootability)
        let record = try XCTUnwrap(
            prewarmed,
            "夹具预热失败：\(manager.lastError ?? "nil")")
        setDefault(PrewarmEnginePreferences.enabledKey, true)

        let decision = await routingDecision(
            manager: manager,
            ipsw: noBootability,
            expectedManifest: record.buildManifestSHA256)
        XCTAssertFalse(decision.usesPrewarm)
        let reason = try XCTUnwrap(decision.preStartFallbackReason)
        // R11.31.7：缺 BootabilityBrain 现在由客观结构校验在提交时拦下，
        // 路由把拒绝码/明细透出，不再进入旧的 hasBootabilityBundle 分支。
        XCTAssertTrue(
            reason.contains("Bootability") || reason.contains("结构校验"),
            reason)
        XCTAssertTrue(reason.contains("启动前预热校验失败"), reason)
    }

    func testQuickVerifyFailureYieldsReason() async throws {
        let (manager, record) = try await makePrewarmed()
        let bundleURL = try XCTUnwrap(
            manager.bundleURL(forBundleKey: record.bundleKey))
        let coreImage = bundleURL.appendingPathComponent("Payload/Core.dmg")
        var tampered = try Data(contentsOf: coreImage)
        tampered.append(0x00)
        try tampered.write(to: coreImage)
        setDefault(PrewarmEnginePreferences.enabledKey, true)

        let decision = await routingDecision(
            manager: manager,
            expectedManifest: record.buildManifestSHA256)
        XCTAssertFalse(decision.usesPrewarm)
        let reason = try XCTUnwrap(decision.preStartFallbackReason)
        XCTAssertTrue(reason.contains("启动前预热校验失败"), reason)
        XCTAssertTrue(
            reason.contains("校验") || reason.contains("缓存"), reason)
    }

    // MARK: - 正常官方通道不得标注为失败

    func testForcedOfficialIsNormalChannel() async throws {
        let (manager, record) = try await makePrewarmed()
        setDefault(PrewarmEnginePreferences.enabledKey, true)
        setDefault("ui.forceOfficialCfgutilOnly", true)

        let decision = await routingDecision(
            manager: manager,
            expectedManifest: record.buildManifestSHA256)
        XCTAssertFalse(decision.usesPrewarm)
        XCTAssertEqual(decision.cause, .forcedOfficial)
        XCTAssertNil(
            decision.preStartFallbackReason,
            "强制官方是正常通道，绝不能标注为预热失败")
    }

    func testDisabledEngineIsNormalChannel() async throws {
        let (manager, record) = try await makePrewarmed()
        setDefault(PrewarmEnginePreferences.enabledKey, false)
        setDefault("ui.forceOfficialCfgutilOnly", false)

        let decision = await routingDecision(
            manager: manager,
            expectedManifest: record.buildManifestSHA256)
        XCTAssertFalse(decision.usesPrewarm)
        XCTAssertEqual(decision.cause, .featureDisabled)
        XCTAssertNil(decision.preStartFallbackReason)
    }

    func testUnsupportedVersionIsNormalChannel() async throws {
        let (manager, record) = try await makePrewarmed()
        setDefault(PrewarmEnginePreferences.enabledKey, true)
        setDefault("ui.forceOfficialCfgutilOnly", false)

        let decision = await routingDecision(
            manager: manager,
            expectedManifest: record.buildManifestSHA256,
            productVersion: "28.0")
        XCTAssertFalse(decision.usesPrewarm)
        guard case .versionNotApplicable(let reason) = decision.cause else {
            return XCTFail("期望 versionNotApplicable，实际 \(decision.cause)")
        }
        XCTAssertFalse(reason.isEmpty)
        XCTAssertNil(
            decision.preStartFallbackReason,
            "版本不支持是正常通道，不是预热失败")
    }

    // MARK: - 预计通道文案必须基于真实缓存记录

    func testExpectedChannelTextWithoutCacheDoesNotPromisePrewarm() {
        let text = PrewarmChannelPresentation.expectedChannelText(
            forceOfficial: false,
            engineEnabled: true,
            isAppleSilicon: true,
            compatibility: .supported,
            cache: .init(
                recordFound: false,
                buildManifestMatchesSelectedIPSW: false))
        XCTAssertTrue(text.contains("官方 cfgutil"), text)
        XCTAssertTrue(text.contains("未找到"), text)
        XCTAssertFalse(text.contains("预热加速"), text)
        XCTAssertFalse(text.contains("已找到预热缓存"), text)
    }

    func testExpectedChannelTextWithMatchingCacheSaysFoundAndVerifiedAtStart() {
        let text = PrewarmChannelPresentation.expectedChannelText(
            forceOfficial: false,
            engineEnabled: true,
            isAppleSilicon: true,
            compatibility: .supported,
            cache: .init(
                recordFound: true,
                buildManifestMatchesSelectedIPSW: true))
        XCTAssertTrue(text.contains("已找到预热缓存，启动时校验"), text)
        XCTAssertTrue(text.contains("预热加速"), text)
    }

    func testExpectedChannelTextFlagsManifestMismatch() {
        let text = PrewarmChannelPresentation.expectedChannelText(
            forceOfficial: false,
            engineEnabled: true,
            isAppleSilicon: true,
            compatibility: .supported,
            cache: .init(
                recordFound: true,
                buildManifestMatchesSelectedIPSW: false))
        XCTAssertTrue(text.contains("官方 cfgutil"), text)
        XCTAssertTrue(text.contains("不一致"), text)
        XCTAssertFalse(text.contains("预热加速"), text)
    }

    func testExpectedChannelTextForcedOfficialIsExplicit() {
        let text = PrewarmChannelPresentation.expectedChannelText(
            forceOfficial: true,
            engineEnabled: true,
            isAppleSilicon: true,
            compatibility: .supported,
            cache: .init(
                recordFound: true,
                buildManifestMatchesSelectedIPSW: true))
        XCTAssertTrue(text.contains("强制官方 cfgutil"), text)
        XCTAssertFalse(text.contains("预热加速"), text)
    }

    // MARK: - 新任务不得继承旧回退原因

    func testNewAttemptClearsInheritedPrewarmFallbackReason() {
        var snapshot = makeTaskSnapshot(
            prewarmFallbackReason: "上一任务的旧原因")

        // 正常官方通道：应用本次路由结果时必须清空旧原因。
        snapshot.applyPrewarmRouting(.official(.forcedOfficial))
        XCTAssertNil(snapshot.prewarmFallbackReason)

        snapshot.prewarmFallbackReason = "上一任务的旧原因"
        snapshot.applyPrewarmRouting(.official(.cacheMissing))
        XCTAssertNil(snapshot.prewarmFallbackReason)

        // 启动前校验失败：只允许本次的具体原因。
        snapshot.applyPrewarmRouting(.official(
            .quickVerifyFailed("缓存校验失败：BuildManifest.plist 哈希不一致。")))
        let reason = snapshot.prewarmFallbackReason ?? ""
        XCTAssertTrue(reason.contains("启动前预热校验失败"), reason)
        XCTAssertTrue(reason.contains("校验失败"), reason)

        // 本次成功路由：不得保留任何失败标注。
        snapshot.applyPrewarmRouting(.prewarm(
            URL(fileURLWithPath: "/tmp/r1124-bundle", isDirectory: true)))
        XCTAssertNil(snapshot.prewarmFallbackReason)
    }

    // MARK: - 夹具 / 工具

    /// R11.31.7：夹具必须满足 `PrewarmDirectoryRestoreValidator` 的客观结构契约
    /// （非空 `BuildIdentities` + 引用 `Payload/Core.dmg`），否则记录会被
    /// 正确判为「未通过结构校验」，路由用例就无法覆盖真正的路由分支。
    private static func buildManifestData(
        productVersion: String,
        marker: String
    ) -> Data {
        Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>ProductVersion</key><string>\(productVersion)</string><key>Marker</key><string>\(marker)</string><key>BuildIdentities</key><array><dict><key>Manifest</key><dict><key>CoreDMG</key><dict><key>Info</key><dict><key>Path</key><string>Payload/Core.dmg</string></dict></dict></dict></dict></array></dict></plist>
        """.utf8)
    }

    private func makeFixtureIPSW(
        named name: String,
        manifest: Data? = nil,
        includeBootabilityBundle: Bool = true
    ) throws -> URL {
        let source = sandbox.appendingPathComponent(
            "fixture-src-\(UUID().uuidString)",
            isDirectory: true)
        let payload = source.appendingPathComponent("Payload", isDirectory: true)
        let firmware = source.appendingPathComponent(
            "Firmware",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: payload,
            withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: firmware,
            withIntermediateDirectories: true)
        try (manifest ?? manifestData).write(
            to: source.appendingPathComponent("BuildManifest.plist"))
        try Data(repeating: 0xA5, count: 64 * 1024).write(
            to: payload.appendingPathComponent("Core.dmg"))
        try Data("iboot".utf8).write(
            to: firmware.appendingPathComponent("iBoot"))
        if includeBootabilityBundle {
            let bootability = source.appendingPathComponent(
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
        }
        let archive = sandbox.appendingPathComponent(name)
        try Self.runDitto(["-c", "-k", source.path, archive.path])
        return archive
    }

    /// 换目录但保留 UniversalMac_*.ipsw 文件名：版本解析仍应成功，
    /// 只留下「路径不同、内容相同」这一根因变量。
    private func moveKeepingIPSWBasename() throws -> URL {
        let destinationDirectory = sandbox.appendingPathComponent(
            "moved-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: destinationDirectory, withIntermediateDirectories: true)
        let destination = destinationDirectory.appendingPathComponent(
            ipswURL.lastPathComponent)
        try FileManager.default.moveItem(at: ipswURL, to: destination)
        return destination
    }

    private func makeManager(root: URL) -> PrewarmBundleManager {
        var environment = PrewarmBundleEnvironment(rootURL: root)
        environment.availableBytes = { _ in 200 * 1024 * 1024 * 1024 }
        environment.operationBusy = { false }
        return PrewarmBundleManager(environment: environment)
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
        let record = try XCTUnwrap(
            prewarmed,
            "夹具预热失败：\(manager.lastError ?? "nil")")
        return (manager, record)
    }

    private func routingDecision(
        manager: PrewarmBundleManager,
        ipsw: URL? = nil,
        expectedManifest: String,
        productVersion: String? = nil
    ) async -> PrewarmRoutingDecision {
        await PrewarmEngineRouting.resolveRouting(
            ipswURL: ipsw ?? ipswURL,
            cpid: 0x8112,
            operation: .restore,
            isDeep: false,
            expectedBuildManifestSHA256: expectedManifest,
            productVersion: productVersion,
            manager: manager)
    }

    private func makeTaskSnapshot(
        prewarmFallbackReason: String?
    ) -> RestoreTaskSnapshot {
        let now = Date()
        let target = RestoreTarget(
            ecid: 0x12345670,
            canonicalHex: "0123456789ABCDEF",
            productType: "Mac14,2",
            deviceClass: "j413ap",
            boardID: 0x24,
            chipID: 0x8132,
            locationID: "01100000",
            connectionGeneration: 1,
            portKey: "left",
            portDisplayName: "左侧",
            mode: .dfu,
            displayName: "MacBookPro18,2",
            machineIdentifier: "Mac14,2")
        var snapshot = RestoreTaskSnapshot(
            id: UUID(),
            attemptID: UUID(),
            target: target,
            ipswURL: URL(fileURLWithPath: "/tmp/r1124.ipsw"),
            ipswIdentity: nil,
            firmwareLibraryEntryID: nil,
            buildManifestSHA256: "",
            wholeFileSHA256: nil,
            rawOutputDirectory: nil,
            metadata: nil,
            compatibility: HardwareCompatibility(
                status: .unverified, message: ""),
            rlmStatus: .notRequested,
            rlmOwnership: .notRequested,
            rlmFinalizedAt: nil,
            rlmDrainDurationSeconds: nil,
            rlmRawLogURL: nil,
            rawPersistencePolicy: RestoreRawPersistencePolicy(
                autoSaveDefault: false,
                saveThisRun: false,
                destinationDirectory: "",
                autoMonitorEnabled: false,
                spaceWarningThresholdBytes: nil,
                retentionPolicy: "none"),
            rawEvidenceStatus: .notRequested,
            lifecycle: RestoreLifecycleTimes(
                userConfirmed: RestoreLifecycleClock.now()),
            attemptStage: .waitingForFreshHeartbeat,
            userConfirmedAt: now,
            phase: .userConfirmed,
            outcome: nil)
        snapshot.prewarmFallbackReason = prewarmFallbackReason
        return snapshot
    }

    // MARK: - UserDefaults 隔离

    private var savedDefaultValues: [String: Any] = [:]
    private var savedAbsentDefaultKeys: Set<String> = []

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

    nonisolated private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    // MARK: - ditto

    nonisolated private static func runDitto(_ arguments: [String]) throws {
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
                domain: "PrewarmRoutingR1124Tests.ditto",
                code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: String(
                        decoding: errorData,
                        as: UTF8.self),
                ])
        }
    }
}
