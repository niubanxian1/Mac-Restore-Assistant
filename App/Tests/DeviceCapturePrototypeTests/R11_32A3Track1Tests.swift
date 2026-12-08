import AppKit
import Foundation
import XCTest
@testable import DeviceCapturePrototype
import RestoreLogEngine

/// R11.32A3 Track 1（Core 守卫 / 历史口径 / 冷却门禁 / 终止器 / 确认令牌）
/// 行为回归测试。全部离线：不枚举真机、不启动真实 cfgutil/helper。
final class R11_32A3Track1Tests: XCTestCase {
    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            ActiveOperationCoordinator.shared.resetForTesting()
        }
    }

    private let wallOrigin = Date(timeIntervalSince1970: 1_810_000_000)

    // MARK: - 1. RSD 守卫定档 15s

    func testRSDGuardProductionGraceDefaultIsFifteenSeconds() {
        XCTAssertEqual(
            RSDDeadWaitGuard.Configuration.productionGraceRange, 15...20)
        XCTAssertEqual(
            RSDDeadWaitGuard.Configuration().graceSeconds, 15)
        XCTAssertEqual(
            RSDDeadWaitGuard.Configuration.fromEnvironment([:]).graceSeconds,
            15)
        XCTAssertEqual(
            RSDDeadWaitGuard.Configuration.fromEnvironment(
                ["MRA_RSD_GUARD_GRACE_SECONDS": "not-a-number"]).graceSeconds,
            15,
            "环境变量回退默认值也必须是 15s")
        XCTAssertEqual(
            RSDDeadWaitGuard.Configuration.fromEnvironment(
                ["MRA_RSD_GUARD_GRACE_SECONDS": "100"]).graceSeconds,
            20,
            "生产上限 20s 不变")
        XCTAssertEqual(
            RSDDeadWaitGuard.Configuration.fromEnvironment(
                ["MRA_RSD_GUARD_GRACE_SECONDS": "1"]).graceSeconds,
            15,
            "生产下限 15s 不变")
        XCTAssertEqual(
            RSDDeadWaitGuard.Configuration(graceSeconds: 0.2).graceSeconds,
            0.2,
            "单测注入短窗口不受生产边界影响")
    }

    // MARK: - 2. 历史结构化确认来源与统计隔离

    func testHistoryMissingConfirmationSourceDecodesAsUnrecordedLegacy() throws {
        let record = makeHistoryRecord(
            outcome: .success,
            durationSeconds: 10,
            confirmationSource: nil)
        let data = try JSONEncoder().encode(record)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("confirmationSource"))
        let decoded = try JSONDecoder().decode(
            RestoreHistoryRecord.self, from: data)
        XCTAssertNil(decoded.confirmationSource)
        XCTAssertEqual(
            decoded.effectiveConfirmationSource, .unrecordedLegacy)
        XCTAssertEqual(decoded.outcome, .success)
        XCTAssertFalse(
            decoded.isConfirmedSuccess,
            "旧记录绝不能被批量当作 helper 已确认成功")
    }

    func testHistoryRsdGuardInferredExcludedFromSuccessAndTrustedDurations()
        async throws {
        let store = RestoreHistoryStore(fileURL: temporaryHistoryURL())
        try await store.upsert(makeHistoryRecord(
            outcome: .success, durationSeconds: 10,
            confirmationSource: .helperConfirmed))
        try await store.upsert(makeHistoryRecord(
            outcome: .success, durationSeconds: 90,
            confirmationSource: .rsdGuardInferred))
        try await store.upsert(makeHistoryRecord(
            outcome: .success, durationSeconds: 20,
            confirmationSource: nil))
        try await store.upsert(makeHistoryRecord(
            outcome: .failure, durationSeconds: nil,
            confirmationSource: .helperConfirmed))

        let stats = try await store.statistics(
            modelFamilyKey: ModelFamilyKey(rawValue: "Mac14,2"),
            productBuild: "23A344")
        XCTAssertEqual(stats.totalRestoreCount, 4)
        XCTAssertEqual(
            stats.successCount, 2,
            "守卫推定完成不得计入已确认 successCount")
        XCTAssertEqual(stats.rsdGuardInferredCount, 1)
        XCTAssertEqual(
            stats.trustedRuntimeSampleCount, 2,
            "守卫推定完成不得计入可信耗时")
        XCTAssertEqual(stats.averageDurationSeconds ?? -1, 15, accuracy: 0.000_001)
        XCTAssertEqual(stats.medianDurationSeconds, 15)

        let usages = try await store.firmwareUsageRecords()
        XCTAssertEqual(
            usages.count, 2,
            "守卫推定完成不得进入成功用法/推荐基线")
    }

    func testHistoryUnifiedDisclosureCopyForInferredOnly() {
        let inferred = makeHistoryRecord(
            outcome: .success, durationSeconds: 10,
            confirmationSource: .rsdGuardInferred)
        XCTAssertEqual(
            inferred.confirmationDisclosure,
            "RestoreOS 阶段成功；已结束主机等待，设备终态待确认")
        XCTAssertFalse(inferred.isConfirmedSuccess)

        for source in [
            RestoreConfirmationSource.helperConfirmed,
            .unrecordedLegacy,
        ] {
            let record = makeHistoryRecord(
                outcome: .success, durationSeconds: 10,
                confirmationSource: source)
            XCTAssertNil(record.confirmationDisclosure)
        }
        XCTAssertEqual(
            RestoreConfirmationSource.rsdGuardInferred.maintenanceDisclosure,
            "RestoreOS 阶段成功；已结束主机等待，设备终态待确认")
    }

    @MainActor
    func testPrewarmConfirmationSourceMappingNeverInfersWithoutGuard() {
        XCTAssertEqual(
            PrewarmEngineRouting.confirmationSource(
                resolved: true,
                authoritative: true,
                terminalStatus: nil),
            .rsdGuardInferred)
        XCTAssertEqual(
            PrewarmEngineRouting.confirmationSource(
                resolved: true,
                authoritative: true,
                terminalStatus: "Successful"),
            .helperConfirmed,
            "helper 明确成功 → 已确认成功")
        XCTAssertEqual(
            PrewarmEngineRouting.confirmationSource(
                resolved: true,
                authoritative: false,
                terminalStatus: "Failed"),
            .helperConfirmed,
            "明确失败也是 helper 已确认终态")
        XCTAssertEqual(
            PrewarmEngineRouting.confirmationSource(
                resolved: false,
                authoritative: false,
                terminalStatus: nil),
            .unrecordedLegacy,
            "无终态且未触发守卫 → 来源未记录，绝不推断成功")
    }

    // MARK: - 3. 冻结目标确认内容（多机防串目标）

    @MainActor
    func testFrozenConfirmationContentUsesTargetDraftNotGlobalSelection()
        async throws {
        let context = try makeWorkspaceContext()
        let a = workspaceDevice(hex: "1111222233334444", location: "01100000")
        let b = workspaceDevice(hex: "5555666677778888", location: "01200000")
        context.publish([a, b])
        let targetA = try await waitForWorkspaceTarget(context, hex: "1111222233334444")
        let targetB = try await waitForWorkspaceTarget(context, hex: "5555666677778888")

        // 主目标 A：全局固件 = A.ipsw，并选中 A。
        let ipswA = try makeIPSW(named: "A-GLOBAL.ipsw")
        context.model.selectTarget(id: targetA.id)
        await context.model.loadFirmware(url: ipswA)
        // 第二目标 B：独立草稿 = B-DRAFT.ipsw。
        let ipswB = try makeIPSW(named: "B-DRAFT.ipsw")
        let preparedB = await context.model.prepareFirmwareDraft(
            for: targetB, url: ipswB)
        XCTAssertTrue(preparedB)

        XCTAssertTrue(context.model.freezeRestoreConfirmation(
            targetID: targetB.id, operation: .restore))
        let content = try XCTUnwrap(
            context.model.frozenStartConfirmationContent(targetID: targetB.id))

        XCTAssertEqual(content.targetID, targetB.id)
        XCTAssertEqual(content.operation, .restore)
        XCTAssertTrue(content.firmwareFileName.hasSuffix("B-DRAFT.ipsw"),
                      "frozen draft must be B's, got \(content.firmwareFileName)")
        XCTAssertEqual(
            content.firmwareURL.standardizedFileURL,
            ipswB.standardizedFileURL)
        XCTAssertEqual(content.canonicalECID, targetB.canonicalHex)
        XCTAssertEqual(content.chipIDText, "0x8132")
        XCTAssertEqual(content.boardIDText, "0x24")
        XCTAssertTrue(content.message.contains(targetB.canonicalHex))
        XCTAssertTrue(content.message.contains("B-DRAFT.ipsw"))
        XCTAssertFalse(content.message.contains("A-GLOBAL.ipsw"))
        XCTAssertEqual(context.model.selectedTarget?.id, targetA.id)
        XCTAssertEqual(
            context.model.firmwareURL?.standardizedFileURL,
            ipswA.standardizedFileURL,
            "确认内容绝不能改写/依赖全局固件选择")
        XCTAssertNil(
            context.model.frozenStartConfirmationContent(targetID: targetA.id),
            "A 没有被冻结 → 不得借用 B 的确认内容")
        XCTAssertNotNil(context.model.frozenRestoreConfirmation)
    }

    @MainActor
    func testFrozenConfirmationInvalidatedWhenTargetDisappearsSamePortSwitch()
        async throws {
        let context = try makeWorkspaceContext()
        let b = workspaceDevice(
            hex: "5555666677778888", location: "01200000", generation: 1)
        context.publish([b])
        let targetB = try await waitForWorkspaceTarget(context, hex: "5555666677778888")
        let prepared = await context.model.prepareFirmwareDraft(
            for: targetB, url: try makeIPSW(named: "B.ipsw"))
        XCTAssertTrue(prepared)
        XCTAssertTrue(context.model.freezeRestoreConfirmation(
            targetID: targetB.id))
        XCTAssertNotNil(context.model.frozenStartConfirmationContent(
            targetID: targetB.id))

        // 同口换机：同一 location 新 ECID/新连接代次。
        let c = workspaceDevice(
            hex: "9999000011112222", location: "01200000", generation: 2)
        context.publish([c])
        context.model.refreshTargets()
        _ = try await waitForWorkspaceTarget(context, hex: "9999000011112222")

        XCTAssertNil(
            context.model.frozenStartConfirmationContent(targetID: targetB.id),
            "目标消失必须立即撤销确认内容")
        // 界面在内容失效时撤销确认态（Track 2 已在 onChange 接线）。
        context.model.invalidateRestoreConfirmation()
        XCTAssertNil(
            context.model.frozenRestoreConfirmation,
            "目标消失必须撤销确认态")
        let started = await context.model
            .beginRestoreOnlyAfterConfirmation(targetID: targetB.id)
        XCTAssertFalse(started)
        XCTAssertTrue(context.engine.requests.isEmpty)
    }

    @MainActor
    func testFrozenConfirmationInvalidatedWhenTargetIPSWDraftChanges()
        async throws {
        let context = try makeWorkspaceContext()
        let b = workspaceDevice(hex: "5555666677778888", location: "01200000")
        context.publish([b])
        let targetB = try await waitForWorkspaceTarget(context, hex: "5555666677778888")
        let preparedV1 = await context.model.prepareFirmwareDraft(
            for: targetB, url: try makeIPSW(named: "B-v1.ipsw"))
        XCTAssertTrue(preparedV1)
        XCTAssertTrue(context.model.freezeRestoreConfirmation(
            targetID: targetB.id))
        XCTAssertNotNil(context.model.frozenStartConfirmationContent(
            targetID: targetB.id))

        // 换 IPSW：该目标草稿被新文件替换。
        let preparedV2 = await context.model.prepareFirmwareDraft(
            for: targetB, url: try makeIPSW(named: "B-v2.ipsw"))
        XCTAssertTrue(preparedV2)
        XCTAssertNil(
            context.model.frozenStartConfirmationContent(targetID: targetB.id),
            "冻结后换 IPSW 必须使确认内容失效")
        context.model.invalidateRestoreConfirmation()
        XCTAssertNil(context.model.frozenRestoreConfirmation)
    }

    @MainActor
    func testFrozenConfirmationInvalidatedWhenCompatibilityBecomesIncompatible()
        async throws {
        let context = try makeWorkspaceContext()
        let b = workspaceDevice(hex: "5555666677778888", location: "01200000")
        context.publish([b])
        let targetB = try await waitForWorkspaceTarget(context, hex: "5555666677778888")
        let preparedOK = await context.model.prepareFirmwareDraft(
            for: targetB, url: try makeIPSW(named: "B-ok.ipsw"))
        XCTAssertTrue(preparedOK)
        XCTAssertTrue(context.model.freezeRestoreConfirmation(
            targetID: targetB.id))
        XCTAssertEqual(
            context.model.frozenStartConfirmationContent(
                targetID: targetB.id)?.compatibility.status,
            .compatible)

        // 确认中途固件元数据变成明确不兼容（不同 BuildIdentity）。
        context.readerBox.makeIncompatible = true
        let preparedBad = await context.model.prepareFirmwareDraft(
            for: targetB, url: try makeIPSW(named: "B-bad.ipsw"))
        XCTAssertTrue(preparedBad)
        XCTAssertNil(
            context.model.frozenStartConfirmationContent(targetID: targetB.id),
            ".incompatible 在确认期间出现必须使确认失效")
        let started = await context.model
            .beginRestoreOnlyAfterConfirmation(targetID: targetB.id)
        XCTAssertFalse(started)
        XCTAssertTrue(context.engine.requests.isEmpty)
    }

    @MainActor
    func testFrozenConfirmationIncludesWarningEcidsAndFirmwareForUnverified()
        async throws {
        let context = try makeWorkspaceContext()
        let b = workspaceDevice(hex: "5555666677778888", location: "01200000")
        context.publish([b])
        let targetB = try await waitForWorkspaceTarget(context, hex: "5555666677778888")
        context.readerBox.returnsNoBuildIdentities = true
        let prepared = await context.model.prepareFirmwareDraft(
            for: targetB, url: try makeIPSW(named: "B-unverified.ipsw"))
        XCTAssertTrue(prepared)
        XCTAssertTrue(context.model.freezeRestoreConfirmation(
            targetID: targetB.id))
        let content = try XCTUnwrap(
            context.model.frozenStartConfirmationContent(targetID: targetB.id))
        XCTAssertEqual(content.compatibility.status, .unverified)
        XCTAssertTrue(content.confirmationWarning.contains("ECID"))
        XCTAssertTrue(content.confirmationWarning.contains("CPID"))
        XCTAssertTrue(content.confirmationWarning.contains("BDID"))
        XCTAssertTrue(content.confirmationWarning.contains("已核对实机型号"))
        XCTAssertTrue(content.message.contains("B-unverified.ipsw"))
        XCTAssertEqual(content.canonicalECID, targetB.canonicalHex)
    }

    // MARK: - 4. FakeEngine 端到端：唯一请求目标/操作/固件

    @MainActor
    func testE2EPrimaryRunningThenConfirmSecondTargetRequestsExactTarget()
        async throws {
        let context = try makeWorkspaceContext()
        let a = workspaceDevice(hex: "1111222233334444", location: "01100000")
        let b = workspaceDevice(hex: "5555666677778888", location: "01200000")
        context.publish([a, b])
        let targetA = try await waitForWorkspaceTarget(context, hex: "1111222233334444")
        let targetB = try await waitForWorkspaceTarget(context, hex: "5555666677778888")

        let ipswA = try makeIPSW(named: "A.ipsw")
        context.model.selectTarget(id: targetA.id)
        await context.model.loadFirmware(url: ipswA)
        let ipswB = try makeIPSW(named: "B.ipsw")
        let preparedB = await context.model.prepareFirmwareDraft(
            for: targetB, url: ipswB)
        XCTAssertTrue(preparedB)

        let runA = Task { @MainActor in
            await context.model.testStartPrimaryThroughConfirmation()
        }
        try await waitUntil { context.engine.requests.count == 1 }
        let first = try XCTUnwrap(context.engine.requests.first)
        XCTAssertEqual(first.canonicalECID, targetA.canonicalHex)
        XCTAssertEqual(first.targetECID, targetA.ecid)
        XCTAssertEqual(first.operation, .restore)
        XCTAssertEqual(
            first.ipswURL?.standardizedFileURL, ipswA.standardizedFileURL)

        // A 运行中，确认 B：必须精确请求 B + B 的冻结固件。
        // 重新发布心跳，保证第二台的启动前新鲜度检查通过（目标身份未变）。
        context.publish([a, b])
        let startedB = await context.model
            .testStartSecondaryThroughConfirmation(targetID: targetB.id)
        XCTAssertTrue(startedB)
        try await waitUntil { context.engine.requests.count == 2 }
        let second = try XCTUnwrap(context.engine.requests.last)
        XCTAssertEqual(second.canonicalECID, targetB.canonicalHex)
        XCTAssertEqual(second.targetECID, targetB.ecid)
        XCTAssertEqual(second.operation, .restore)
        XCTAssertEqual(
            second.ipswURL?.standardizedFileURL, ipswB.standardizedFileURL)
        XCTAssertNotEqual(second.targetECID, first.targetECID)
        XCTAssertEqual(context.engine.requests.count, 2)

        // 双击重入：同一目标再次确认不得产生第三个请求。
        _ = await context.model
            .testStartSecondaryThroughConfirmation(targetID: targetB.id)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(
            context.engine.requests.count, 2,
            "双击重入不得重复启动")

        context.engine.completeNext(outcome: .success)
        context.engine.completeNext(outcome: .success)
        _ = await runA.value
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(
            context.engine.requests.count, 2,
            "补发完成事件不得产生新请求")
    }

    @MainActor
    func testE2EReviveOperationIsFrozenAndRequested() async throws {
        let context = try makeWorkspaceContext()
        let b = workspaceDevice(hex: "5555666677778888", location: "01200000")
        context.publish([b])
        let targetB = try await waitForWorkspaceTarget(context, hex: "5555666677778888")
        let ipswB = try makeIPSW(named: "B-revive.ipsw")
        let preparedB = await context.model.prepareFirmwareDraft(
            for: targetB, url: ipswB)
        XCTAssertTrue(preparedB)
        XCTAssertTrue(context.model.freezeRestoreConfirmation(
            targetID: targetB.id, operation: .revive))
        XCTAssertEqual(
            context.model.frozenStartConfirmationContent(
                targetID: targetB.id)?.operation, .revive)
        context.publish([b])
        let run = Task { @MainActor in
            await context.model.beginReviveAfterConfirmation(targetID: targetB.id)
        }
        try await waitUntil { context.engine.requests.count == 1 }
        let request = try XCTUnwrap(context.engine.requests.first)
        XCTAssertEqual(request.operation, .revive)
        XCTAssertEqual(request.canonicalECID, targetB.canonicalHex)
        XCTAssertEqual(
            request.ipswURL?.standardizedFileURL, ipswB.standardizedFileURL)
        context.engine.completeNext(outcome: .success)
        let started = await run.value
        XCTAssertTrue(started)
        try await Task.sleep(nanoseconds: 200_000_000)
    }

    // MARK: - 5. 额外缓存 600s 冷却门禁

    func testExtraCacheCoolingVerdictRejects599Point9Seconds() {
        let now = wallOrigin
        XCTAssertEqual(
            RestoreBundleCleaner.coolingVerdict(
                latest: .known(now.addingTimeInterval(-599.9)), now: now),
            .refused(
                "缓存仍在 600 秒冷却期内（剩余 0.1 秒），已拒绝删除。"))
    }

    func testExtraCacheCoolingVerdictAllowsExactly600Seconds() {
        let now = wallOrigin
        XCTAssertEqual(
            RestoreBundleCleaner.coolingVerdict(
                latest: .known(now.addingTimeInterval(-600)), now: now),
            .allowed)
        XCTAssertEqual(
            RestoreBundleCleaner.coolingVerdict(
                latest: .known(now.addingTimeInterval(-601)), now: now),
            .allowed)
    }

    func testExtraCacheCoolingVerdictRejectsFutureAndUnknown() {
        let now = wallOrigin
        XCTAssertEqual(
            RestoreBundleCleaner.coolingVerdict(
                latest: .known(now.addingTimeInterval(5)), now: now),
            .refused("缓存子树存在未来修改时间，状态不可信，已拒绝删除。"))
        guard case .refused(let reason) = RestoreBundleCleaner.coolingVerdict(
            latest: .unknown, now: now) else {
            return XCTFail("unknown mtime must be refused")
        }
        XCTAssertTrue(reason.contains("无法判定"))
    }

    @MainActor
    func testScanInBackgroundFreezesMainActorBoundOperationClosure() async {
        // 生产 Environment.operation 使用 MainActor.assumeIsolated；若被带进
        // 后台线程会直接 trap。这里用同一形态的闭包验证快照在主线程完成。
        let environment = RestoreBundleCleaner.Environment(
            parents: [],
            now: { Date() },
            currentUID: { UInt32(getuid()) },
            processNames: { [] },
            operation: {
                MainActor.assumeIsolated {
                    ActiveOperationCoordinator.shared.snapshot?.kind.rawValue
                }
            },
            parentAccess: { _ in .directory },
            fullDiskAccess: { .notRequired },
            removeTree: { _, _, _ in 0 },
            protectedRoots: [])
        let cleaner = RestoreBundleCleaner(environment: environment)
        let background = await cleaner.scanInBackground()
        let synchronous = cleaner.scan()
        XCTAssertEqual(background.processGate, synchronous.processGate)
        XCTAssertEqual(background.operationGate, synchronous.operationGate)
        XCTAssertEqual(background.restoreGate, synchronous.restoreGate)
        XCTAssertEqual(background.parents.count, synchronous.parents.count)
    }

    @MainActor
    func testExtraCacheDeleteRefusesNewWriteAfterConfirmation() async throws {
        let fixture = try makeExtraCacheFixture()
        defer { fixture.cleanup() }
        let scan = await fixture.cleaner.scanExtraCaches()
        let item = try XCTUnwrap(
            scan.items(for: .configuratorFirmware).first)
        XCTAssertEqual(item.url.standardizedFileURL.path,
                       fixture.firmware.standardizedFileURL.path)
        // 扫描后、删除前出现新写入。
        try Data(repeating: 0x09, count: 2048)
            .write(to: fixture.firmware.appendingPathComponent("late.ipsw"))
        let report = await fixture.cleaner.deleteExtraCachesAsync([item])
        XCTAssertEqual(report.deletedCount, 0)
        XCTAssertTrue(report.failures.contains {
            $0.contains("600 秒冷却") || $0.contains("未来修改时间")
                || $0.contains("状态不可信")
        }, "must refuse new write, got \(report.failures)")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: fixture.firmware.path))
    }

    @MainActor
    func testExtraCacheDeleteHonorsCoolingBoundary600() async throws {
        let fixture = try makeExtraCacheFixture()
        defer { fixture.cleanup() }
        let scan = await fixture.cleaner.scanExtraCaches()
        let item = try XCTUnwrap(
            scan.items(for: .configuratorFirmware).first)
        let old = fixture.now.addingTimeInterval(-601)
        try fixture.backdate(fixture.firmware, to: old)
        let report = await fixture.cleaner.deleteExtraCachesAsync([item])
        XCTAssertEqual(
            report.deletedCount, 1,
            "子树全部超过 600s 冷却后应放行")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.firmware.path))
    }

    @MainActor
    func testExtraCacheDeleteRefusesCoolingInside600() async throws {
        let fixture = try makeExtraCacheFixture()
        defer { fixture.cleanup() }
        let scan = await fixture.cleaner.scanExtraCaches()
        let item = try XCTUnwrap(
            scan.items(for: .configuratorFirmware).first)
        try fixture.backdate(
            fixture.firmware,
            to: fixture.now.addingTimeInterval(-599.9))
        let report = await fixture.cleaner.deleteExtraCachesAsync([item])
        XCTAssertEqual(report.deletedCount, 0)
        XCTAssertTrue(report.failures.contains {
            $0.contains("600 秒冷却") || $0.contains("未来修改时间")
                || $0.contains("状态不可信")
        }, "must refuse new write, got \(report.failures)")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: fixture.firmware.path))
    }

    @MainActor
    func testExtraCachePreflightRejectsUnreadableSubtree() async throws {
        let fixture = try makeExtraCacheFixture()
        defer { fixture.cleanup() }
        let scan = await fixture.cleaner.scanExtraCaches()
        let item = try XCTUnwrap(
            scan.items(for: .configuratorFirmware).first)
        try fixture.backdate(
            fixture.firmware,
            to: fixture.now.addingTimeInterval(-1_000))
        let locked = fixture.firmware.appendingPathComponent(
            "locked", isDirectory: true)
        try FileManager.default.createDirectory(
            at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: locked.path)
        }
        let decision = RestoreBundleCleaner.extraCacheDeletePreflight(
            item: item,
            now: fixture.now,
            currentUID: UInt32(getuid()))
        guard case .refused(let reason) = decision else {
            return XCTFail("unreadable subtree must be refused")
        }
        XCTAssertTrue(reason.contains("无法判定"))
    }

    @MainActor
    func testExtraCachePreflightRejectsExhaustedTraversalBudget() async throws {
        let fixture = try makeExtraCacheFixture()
        defer { fixture.cleanup() }
        let scan = await fixture.cleaner.scanExtraCaches()
        let item = try XCTUnwrap(
            scan.items(for: .configuratorFirmware).first)
        let decision = RestoreBundleCleaner.extraCacheDeletePreflight(
            item: item,
            now: fixture.now,
            currentUID: UInt32(getuid()),
            budget: 1)
        guard case .refused(let reason) = decision else {
            return XCTFail("exhausted traversal budget must be refused")
        }
        XCTAssertTrue(reason.contains("无法判定"))
    }

    @MainActor
    func testExtraCachePreflightRejectsReplacedDirectory() async throws {
        let fixture = try makeExtraCacheFixture()
        defer { fixture.cleanup() }
        let scan = await fixture.cleaner.scanExtraCaches()
        let item = try XCTUnwrap(
            scan.items(for: .configuratorFirmware).first)
        try FileManager.default.removeItem(at: fixture.firmware)
        try FileManager.default.createDirectory(
            at: fixture.firmware, withIntermediateDirectories: true)
        let decision = RestoreBundleCleaner.extraCacheDeletePreflight(
            item: item,
            now: fixture.now,
            currentUID: UInt32(getuid()))
        guard case .refused(let reason) = decision else {
            return XCTFail("replaced directory must be refused")
        }
        XCTAssertTrue(reason.contains("已被替换"))
    }

    // MARK: - 6. Configurator 终止器加固

    @MainActor
    func testTerminatorReportsUnconfirmedOnProcessEnumerationFailure() async {
        var signals: [pid_t] = []
        let report = await ConfiguratorOccupancyTerminator
            .terminateWhitelistedProcesses(
                appLister: { _ in [] },
                termSender: { pid in signals.append(pid); return true },
                processObservation: {
                    .unconfirmed("pgrep timeout")
                })
        XCTAssertTrue(report.occupancyUnconfirmed)
        XCTAssertFalse(report.succeeded)
        XCTAssertTrue(report.failures.contains { $0.contains("无法确认相关进程状态") })
        XCTAssertTrue(signals.isEmpty, "无法确认时绝不发信号")
    }

    @MainActor
    func testTerminatorRejectsProcessIdentityMismatch() async {
        var signals: [pid_t] = []
        let deadIdentity = ProcessStartIdentity(
            pid: 999_999,
            startSeconds: 1,
            startMicroseconds: 0,
            executablePath:
                "/Applications/Apple Configurator.app/Contents/MacOS/DeviceService",
            uid: UInt32(getuid()))
        let report = await ConfiguratorOccupancyTerminator
            .terminateWhitelistedProcesses(
                appLister: { _ in [] },
                processLister: {
                    [ConfiguratorOccupancyProcess(
                        pid: 4242,
                        executableName: "deviceservice",
                        displayName: "DeviceService",
                        executablePath:
                            "/Applications/Apple Configurator.app/Contents/MacOS/DeviceService",
                        startIdentity: deadIdentity)]
                },
                termSender: { pid in signals.append(pid); return true })
        XCTAssertTrue(signals.isEmpty, "身份不一致绝不允许发 TERM")
        XCTAssertTrue(report.terminatedXPC.isEmpty)
        XCTAssertTrue(report.skipped.contains { $0.contains("进程身份已变化") })
    }

    @MainActor
    func testTerminatorRescanMustConfirmOccupancyGone() async {
        let service = ConfiguratorOccupancyProcess(
            pid: 4242,
            executableName: "deviceservice",
            displayName: "DeviceService",
            executablePath:
                "/Applications/Apple Configurator.app/Contents/MacOS/DeviceService")
        let stillOccupied = await ConfiguratorOccupancyTerminator
            .terminateWhitelistedProcesses(
                appLister: { _ in [] },
                processLister: { [service] },
                termSender: { _ in true },
                rescanLister: { [service] })
        XCTAssertEqual(stillOccupied.terminatedXPC, ["DeviceService"])
        XCTAssertFalse(stillOccupied.succeeded)
        XCTAssertTrue(stillOccupied.failures.contains { $0.contains("占用未消失") })

        let cleared = await ConfiguratorOccupancyTerminator
            .terminateWhitelistedProcesses(
                appLister: { _ in [] },
                processLister: { [service] },
                termSender: { _ in true },
                rescanLister: { [] })
        XCTAssertEqual(cleared.terminatedXPC, ["DeviceService"])
        XCTAssertTrue(cleared.failures.isEmpty)
        XCTAssertTrue(cleared.succeeded)
    }

    @MainActor
    func testTerminatorRescanUnconfirmedNeverAllowsCleanup() async {
        let report = await ConfiguratorOccupancyTerminator
            .terminateWhitelistedProcesses(
                appLister: { _ in [] },
                processLister: { [] },
                termSender: { _ in true },
                rescanObservation: {
                    .unconfirmed("pgrep post-term timeout")
                })
        XCTAssertTrue(report.occupancyUnconfirmed)
        XCTAssertFalse(report.succeeded)
        XCTAssertTrue(report.failures.contains {
            $0.contains("终止后无法确认")
        })
    }

    func testTerminatorServiceBasenameAndApplicationPathVerification() {
        XCTAssertTrue(ConfiguratorOccupancyTerminator
            .serviceBasenameMatchesTarget(
                "deviceservice",
                path: "/Applications/Apple Configurator.app/Contents/MacOS/DeviceService"))
        XCTAssertFalse(ConfiguratorOccupancyTerminator
            .serviceBasenameMatchesTarget(
                "deviceservice",
                path: "/Applications/Apple Configurator.app/Contents/MacOS/SmartHubService"))
        XCTAssertTrue(ConfiguratorOccupancyTerminator
            .isApprovedApplicationInstance(
                bundleURL: URL(
                    fileURLWithPath: "/Applications/Apple Configurator.app"),
                bundleIdentifier: "com.apple.configurator.ui"))
        XCTAssertFalse(ConfiguratorOccupancyTerminator
            .isApprovedApplicationInstance(
                bundleURL: URL(fileURLWithPath: "/tmp/Apple Configurator.app"),
                bundleIdentifier: "com.apple.configurator.ui"))
        XCTAssertFalse(ConfiguratorOccupancyTerminator
            .isApprovedApplicationInstance(
                bundleURL: URL(
                    fileURLWithPath: "/Applications/Apple Configurator.app"),
                bundleIdentifier: "com.example.evil"))
    }

    func testTerminatorSignalRequiresMatchingIdentity() throws {
        var signals: [pid_t] = []
        let dead = ProcessStartIdentity(
            pid: 999_999,
            startSeconds: 1,
            startMicroseconds: 0,
            executablePath: "/bin/sleep",
            uid: UInt32(getuid()))
        XCTAssertFalse(ConfiguratorOccupancyTerminator.signalTermination(
            pid: 999_999,
            identity: dead,
            termSender: { pid in signals.append(pid); return true }))
        XCTAssertTrue(signals.isEmpty)
        XCTAssertTrue(ConfiguratorOccupancyTerminator.signalTermination(
            pid: 4242,
            identity: nil,
            termSender: { pid in signals.append(pid); return true }))
        XCTAssertEqual(signals, [4242])

        // 真实子进程：启动身份匹配时允许 TERM（只作用于本测试自己启动的进程）。
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
        }
        let identity = try XCTUnwrap(
            ProcessStartIdentity.current(pid: process.processIdentifier))
        XCTAssertTrue(ConfiguratorOccupancyTerminator.signalTermination(
            pid: process.processIdentifier,
            identity: identity,
            termSender: nil))
        process.waitUntilExit()
        XCTAssertFalse(process.isRunning)
    }

    // MARK: - 7. DeepRestoreSession 延迟 SIGKILL 同代绑定 / 终止来源

    func testGuardedKillDecisionBindsAttemptGenerationAndIdentity() throws {
        let attempt = UUID()
        let otherAttempt = UUID()
        let identity = try XCTUnwrap(ProcessStartIdentity.current())
        XCTAssertTrue(DeepRestoreGuardedKillDecision.maySignal(
            scheduledAttemptID: attempt,
            currentAttemptID: attempt,
            scheduledGeneration: 3,
            currentGeneration: 3,
            phaseIsBusy: true,
            identity: identity))

        XCTAssertFalse(DeepRestoreGuardedKillDecision.maySignal(
            scheduledAttemptID: attempt,
            currentAttemptID: otherAttempt,
            scheduledGeneration: 3,
            currentGeneration: 3,
            phaseIsBusy: true,
            identity: identity),
            "换 attempt 后绝不允许补刀")
        XCTAssertFalse(DeepRestoreGuardedKillDecision.maySignal(
            scheduledAttemptID: attempt,
            currentAttemptID: attempt,
            scheduledGeneration: 2,
            currentGeneration: 3,
            phaseIsBusy: true,
            identity: identity),
            "换代次后绝不允许补刀")
        XCTAssertFalse(DeepRestoreGuardedKillDecision.maySignal(
            scheduledAttemptID: attempt,
            currentAttemptID: attempt,
            scheduledGeneration: 3,
            currentGeneration: 3,
            phaseIsBusy: false,
            identity: identity),
            "会话已收尾时绝不补刀")
        XCTAssertFalse(DeepRestoreGuardedKillDecision.maySignal(
            scheduledAttemptID: attempt,
            currentAttemptID: attempt,
            scheduledGeneration: 3,
            currentGeneration: 3,
            phaseIsBusy: true,
            identity: nil),
            "没有启动身份时绝不发 SIGKILL")

        let dead = ProcessStartIdentity(
            pid: 999_999,
            startSeconds: 1,
            startMicroseconds: 0,
            executablePath: "/bin/sleep",
            uid: UInt32(getuid()))
        XCTAssertFalse(DeepRestoreGuardedKillDecision.maySignal(
            scheduledAttemptID: attempt,
            currentAttemptID: attempt,
            scheduledGeneration: 3,
            currentGeneration: 3,
            phaseIsBusy: true,
            identity: dead),
            "子进程已退出 / PID 被复用时绝不补刀")
    }

    @MainActor
    func testDeepSessionRecordsUserCancelReasonAndStaysUnconfirmed()
        async throws {
        let fixture = try makeDeepFixture()
        defer { fixture.cleanup() }
        fixture.runner.waitsForTermination = true
        fixture.runner.emitsRestoreSubmitting = false
        fixture.runner.emitsRestoreStarted = false

        fixture.model.start()
        try await waitUntil { fixture.runner.runCount == 1 }
        try await waitUntil { fixture.model.phase == .running }
        fixture.model.stop()
        try await waitUntil { fixture.model.phase == .finished }

        let json = try deepResultJSON(fixture.model)
        XCTAssertEqual(json["childTermination"] as? String, "USER_CANCEL")
        XCTAssertEqual(
            json["deviceResult"] as? String, "unknown",
            "没有终态时必须保持未确认")
        XCTAssertEqual(fixture.model.deviceResult, .unknown)
        XCTAssertTrue(fixture.model
            .statusText.contains("设备结果未知")
            || fixture.model.statusText.contains("已中断"))
    }

    @MainActor
    func testDeepSessionExplicitFailureOutranksUserCancel() async throws {
        let fixture = try makeDeepFixture()
        defer { fixture.cleanup() }
        fixture.runner.waitsForTermination = true
        fixture.runner.emitsRestoreSubmitting = false
        fixture.runner.emitsRestoreStarted = false
        fixture.runner.script = { _, onEvent in
            onEvent(.terminal(sequence: 1, status: "Failed"))
        }

        fixture.model.start()
        try await waitUntil { fixture.runner.runCount == 1 }
        try await waitUntil { fixture.model.terminalLatched }
        fixture.model.stop()
        try await waitUntil { fixture.model.phase == .finished }

        let json = try deepResultJSON(fixture.model)
        XCTAssertEqual(
            json["deviceResult"] as? String, "failure",
            "明确失败优先于用户取消")
        XCTAssertEqual(fixture.model.deviceResult, .failure)
    }

    @MainActor
    func testDeepSessionRecordsUserForceKillReason() async throws {
        let fixture = try makeDeepFixture()
        defer { fixture.cleanup() }
        fixture.runner.waitsForTermination = true
        fixture.model.forcedAbortKillDelay = 0.01

        fixture.model.start()
        try await waitUntil { fixture.runner.runCount == 1 }
        try await waitUntil { fixture.model.phase == .running }
        fixture.model.forceAbortAfterUserConfirmation()
        try await waitUntil { fixture.model.phase == .finished }

        let json = try deepResultJSON(fixture.model)
        XCTAssertEqual(json["childTermination"] as? String, "USER_FORCE_KILL")
        XCTAssertTrue(fixture.model.forcedAbortUnknownLatched)
    }

    // MARK: - 历史记录夹具

    private func makeHistoryRecord(
        outcome: RestoreOutcome,
        durationSeconds: Double?,
        confirmationSource: RestoreConfirmationSource?
    ) -> RestoreHistoryRecord {
        let launchNanoseconds: UInt64 = 1_000_000_000
        let launched = durationSeconds.map {
            point(ns: launchNanoseconds, wallDelta: Double($0))
        }
        let exited = durationSeconds.map {
            point(
                ns: launchNanoseconds + UInt64($0 * 1_000_000_000),
                wallDelta: Double($0))
        }
        let lifecycle = RestoreLifecycleTimes(
            userConfirmed: point(ns: 500),
            processLaunched: launched,
            firstRestoreActivity: launched,
            processExited: exited,
            bothStreamsEOF: exited,
            outcomeConfirmed: exited,
            rlmFinalized: nil)
        let taskID = UUID()
        return RestoreHistoryRecord(
            taskID: taskID,
            attemptID: taskID,
            operationType: .restore,
            deviceDisplayName: "Synthetic Mac",
            modelFamilyKey: ModelFamilyKey(rawValue: "Mac14,2"),
            hardwareBindingKey: HardwareBindingKey(
                productType: "Mac14,2",
                deviceClass: "j413ap",
                boardID: 0x24,
                chipID: 0x8132),
            stablePortKey: "synthetic-host|port-A",
            firmwareLibraryEntryID: UUID(),
            firmwareFileName: "Synthetic.ipsw",
            ipswIdentity: nil,
            productVersion: "14.0",
            productBuild: "23A344",
            lifecycle: lifecycle,
            outcome: outcome,
            errorClassification:
                outcome == .failure ? .explicitFailure : .none,
            exitCode: outcome == .success ? 0 : nil,
            terminationReason: .unknown,
            cancellationRequested: outcome == .canceled,
            sentSignals: [],
            rawPersistencePolicy: RestoreRawPersistencePolicy(
                autoSaveDefault: false,
                saveThisRun: false,
                destinationDirectory: "/tmp/logs",
                autoMonitorEnabled: false,
                spaceWarningThresholdBytes: nil,
                retentionPolicy: "manual"),
            rawEvidenceStatus: .pendingBatch4,
            rlmStatus: .notRequested,
            rlmOwnership: .notRequested,
            rlmFinalizedAt: nil,
            rlmDrainDurationSeconds: nil,
            recordSource: .nativeV1703Verified,
            verificationComplete:
                outcome == .success && durationSeconds != nil,
            confirmationSource: confirmationSource)
    }

    private func point(
        ns: UInt64,
        wallDelta: TimeInterval = 0
    ) -> RestoreLifecycleTimePoint {
        RestoreLifecycleTimePoint(
            wallTime: wallOrigin.addingTimeInterval(wallDelta),
            monotonicNanoseconds: ns)
    }

    private func temporaryHistoryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R1132A3History-\(UUID().uuidString)",
                isDirectory: true)
            .appendingPathComponent("history-v1.json")
    }

    // MARK: - 工作区（RestoreWorkspaceModel）夹具

    @MainActor
    private final class Track1WorkspaceContext {
        let model: RestoreWorkspaceModel
        let engine: Track1FakeEngine
        let control: DeviceControlModel
        let readerBox: Track1MetadataReaderBox
        let root: URL

        init(
            model: RestoreWorkspaceModel,
            engine: Track1FakeEngine,
            control: DeviceControlModel,
            readerBox: Track1MetadataReaderBox,
            root: URL
        ) {
            self.model = model
            self.engine = engine
            self.control = control
            self.readerBox = readerBox
            self.root = root
        }

        func publish(_ devices: [ObservedDevice]) {
            control.applyObservationResult(.success(devices), now: Date())
        }
    }

    @MainActor
    private func makeWorkspaceContext() throws -> Track1WorkspaceContext {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R1132A3Workspace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        let readerBox = Track1MetadataReaderBox()
        let reader: (URL) throws -> IPSWMetadataReadResult = {
            try readerBox.read($0)
        }
        let library = FirmwareLibraryStore(
            indexURL: root.appendingPathComponent("firmware-library.json"),
            metadataLoader: reader)
        let store = CalibrationStore(
            testingDocument: CalibrationDocument(
                models: [], ports: [], selectedPort: ""),
            hostModel: "MacTest,1",
            builtInLayout: nil)
        let control = DeviceControlModel(
            calibration: store,
            livePorts: [],
            helperAvailable: false,
            persistPortSelection: false,
            startLiveWork: false)
        let engine = Track1FakeEngine()
        let model = RestoreWorkspaceModel(
            capture: Track1FakeCapture(),
            engine: engine,
            outputRoot: root,
            // R11.32A4 门禁稳定：无观察循环的合成夹具使用宽松新鲜窗口，
            // 避免慢机下启动/收尾链路耗时超过窗口导致合法拒绝。
            maximumSnapshotAge: 15,
            heartbeatPollInterval: 0.005,
            cancellationGraceDelay: 0.01,
            observationHeartbeat: control.observationHeartbeat,
            portKeyResolver: { $0.locationID },
            portDisplayNameResolver: { "端口-\($0)" },
            metadataReader: reader,
            cfgutilURL: URL(fileURLWithPath: "/usr/bin/true"),
            rlmCoordinator: Track1RLMCoordinator(),
            firmwareLibrary: library,
            historyStore: RestoreHistoryStore(
                fileURL: root.appendingPathComponent("history.json")),
            stablePortKeyProvider: { target in
                "host|\(target.portKey ?? "none")"
            },
            processLease: RestoreProcessLease(
                lockURL: root.appendingPathComponent("lease.lock"),
                checkOrphanCfgutil: false),
            secondaryEngineFactory: { engine })
        return Track1WorkspaceContext(
            model: model,
            engine: engine,
            control: control,
            readerBox: readerBox,
            root: root)
    }

    @MainActor
    private func workspaceDevice(
        hex: String,
        location: String,
        generation: UInt64 = 1
    ) -> ObservedDevice {
        ObservedDevice(
            id: "ecid:\(hex)",
            ecid: hex,
            mode: .dfu,
            locationID: location,
            product: "Apple Mobile Device (DFU Mode)",
            serial: "ECID:\(hex)",
            modelIdentifier: "Mac14,2",
            chipID: 0x8132,
            boardID: 0x24,
            hardwareCode: "j413ap",
            connectionGeneration: generation,
            productType: "Mac14,2")
    }

    @MainActor
    private func waitForWorkspaceTarget(
        _ context: Track1WorkspaceContext,
        hex: String
    ) async throws -> RestoreTarget {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            context.model.refreshTargets()
            if let target = context.model.availableTargets.first(where: {
                $0.canonicalHex.caseInsensitiveCompare(hex) == .orderedSame
            }) {
                return target
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("target \(hex) not observed")
        throw CocoaError(.fileNoSuchFile)
    }

    private func makeIPSW(named name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R1132A3-\(UUID().uuidString)-\(name)")
        try Data("fixture-\(name)".utf8).write(to: url)
        return url
    }

    // MARK: - 额外缓存夹具

    @MainActor
    private final class Track1ExtraCacheFixture {
        let root: URL
        let tmpRoot: URL
        let firmware: URL
        let now: Date
        let cleaner: RestoreBundleCleaner

        init() throws {
            let fixedNow = Date()
            now = fixedNow
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "R1132A3Cache-\(UUID().uuidString)", isDirectory: true)
            tmpRoot = root.appendingPathComponent("tmp", isDirectory: true)
            firmware = root.appendingPathComponent(
                "Library/Caches/Firmware", isDirectory: true)
            try FileManager.default.createDirectory(
                at: firmware, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: tmpRoot, withIntermediateDirectories: true)
            try Data(repeating: 0x01, count: 4096)
                .write(to: firmware.appendingPathComponent("fw.ipsw"))
            let environment = RestoreBundleCleaner.Environment(
                parents: [],
                now: { fixedNow },
                currentUID: { UInt32(getuid()) },
                processNames: { [] },
                operation: { nil },
                parentAccess: { _ in .directory },
                fullDiskAccess: { .notRequired },
                removeTree: { url, device, inode in
                    try RestoreBundleTreeRemoval.remove(
                        at: url,
                        expectedDevice: device,
                        expectedInode: inode)
                },
                protectedRoots: [],
                temporaryItemsURL: {
                    $0.appendingPathComponent("Nothing")
                },
                restoreGate: { .clear },
                beginDeletionExclusion: { .acquired },
                endDeletionExclusion: {},
                measureDirectory: {
                    RestoreBundlePOSIX.estimateDirectorySize(at: $0)
                },
                configuratorFirmwareCacheURL: firmware,
                personalizedBundleRoot: tmpRoot)
            cleaner = RestoreBundleCleaner(environment: environment)
        }

        func backdate(_ url: URL, to date: Date) throws {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: url.path, isDirectory: &isDirectory) else { return }
            try FileManager.default.setAttributes(
                [.modificationDate: date], ofItemAtPath: url.path)
            guard isDirectory.boolValue else { return }
            let children = try FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: nil)
            for child in children {
                try backdate(child, to: date)
            }
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    @MainActor
    private func makeExtraCacheFixture() throws -> Track1ExtraCacheFixture {
        try Track1ExtraCacheFixture()
    }

    // MARK: - DeepRestoreSession 夹具

    @MainActor
    private final class Track1DeepFixture {
        let root: URL
        let model: DeepRestoreSessionModel
        let runner: FakeDeepRestoreHelper

        init(root: URL, model: DeepRestoreSessionModel, runner: FakeDeepRestoreHelper) {
            self.root = root
            self.model = model
            self.runner = runner
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    @MainActor
    private func makeDeepFixture() throws -> Track1DeepFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R1132A3Deep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        let board = DeepRestoreDeviceIdentity(
            ecidCanonicalHex: "0011223344556677",
            cpid: 0x6001,
            bdid: 0x000A,
            mode: .dfu)
        let runner = FakeDeepRestoreHelper(attachedDevice: board)
        let lease = RestoreProcessLease(
            lockURL: root.appendingPathComponent("slot.lease"),
            requiresProtectedParent: false,
            launchGrace: 0,
            checkOrphanCfgutil: false)
        let environment = FakeDeepRestoreEnvironment(
            helperURL: root.appendingPathComponent("mra-deep-restore-helper"),
            sessionRoot: root.appendingPathComponent("sessions", isDirectory: true),
            runner: runner,
            lease: lease,
            devices: [board])
        let model = DeepRestoreSessionModel(environment: environment)
        let firmware = root.appendingPathComponent(
            "UniversalMac_15.6.1_24G90_Restore.ipsw")
        try Data("fake-ipsw".utf8).write(to: firmware)
        model.firmwareURL = firmware
        model.eraseConfirmed = true
        model.refreshPreflight()
        XCTAssertTrue(model.armSecondConfirmation())
        return Track1DeepFixture(root: root, model: model, runner: runner)
    }

    @MainActor
    private func deepResultJSON(
        _ model: DeepRestoreSessionModel
    ) throws -> [String: Any] {
        let url = try XCTUnwrap(model.evidence?.result)
        let data = try Data(contentsOf: url)
        let object = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(object as? [String: Any])
    }

    // MARK: - 等待

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 60,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for condition", file: file, line: line)
    }
}

// MARK: - 测试替身

/// 线程安全的固件元数据注入盒（prepareFirmwareDraft 可能在其后台任务里调用）。
final class Track1MetadataReaderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var incompatible = false
    private var noBuildIdentities = false

    var makeIncompatible: Bool {
        get { lock.lock(); defer { lock.unlock() }; return incompatible }
        set { lock.lock(); incompatible = newValue; lock.unlock() }
    }

    var returnsNoBuildIdentities: Bool {
        get { lock.lock(); defer { lock.unlock() }; return noBuildIdentities }
        set { lock.lock(); noBuildIdentities = newValue; lock.unlock() }
    }

    func read(_ url: URL) throws -> IPSWMetadataReadResult {
        lock.lock()
        let incompatible = self.incompatible
        let noIdentities = self.noBuildIdentities
        lock.unlock()
        let metadata: IPSWMetadata
        if incompatible {
            metadata = IPSWMetadata(
                productTypes: ["Other,1"],
                identities: [
                    IPSWBuildIdentity(
                        deviceClass: "j999ap",
                        boardID: 0x99,
                        chipID: 0x9999)
                ],
                productVersion: "99.0",
                productBuild: "99A1")
        } else if noIdentities {
            metadata = IPSWMetadata(
                productTypes: ["Mac14,2"],
                identities: [],
                productVersion: "14.0",
                productBuild: "23A344")
        } else {
            metadata = IPSWMetadata(
                productTypes: ["Mac14,2"],
                identities: [
                    IPSWBuildIdentity(
                        deviceClass: "j413ap",
                        boardID: 0x24,
                        chipID: 0x8132)
                ],
                productVersion: "14.0",
                productBuild: "23A344")
        }
        let manifest = "manifest-fixture"
        let identity = try? IPSWMetadataReader.fileIdentity(
            url: url, buildManifestSHA256: manifest)
        return IPSWMetadataReadResult(
            validity: .valid,
            metadata: metadata,
            error: nil,
            fileIdentity: identity,
            buildManifestSHA256: manifest)
    }
}

@MainActor
final class Track1RLMCoordinator: RestoreRLMPreparing {
    func prepare(
        taskID: UUID,
        canonicalECID: String
    ) async -> RestoreRLMBinding {
        RestoreRLMBinding(
            taskID: taskID,
            canonicalECID: canonicalECID,
            status: .notRequested,
            rawLogURL: nil,
            startAt: Date(),
            endAt: Date(),
            reason: "R11.32A3 track-1 fixture coordinator",
            ownership: .notRequested)
    }

    func finish(taskID: UUID, outcome: RestoreOutcome) async {}
}

@MainActor
final class Track1FakeEngine: RestoreEngineRunning {
    private(set) var requests: [CfgutilRestoreRequest] = []
    var cancellationGraceExpired = false
    var isRunning = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var outcomes: [RestoreOutcome] = []

    func run(
        request: CfgutilRestoreRequest,
        launchPermitted: @escaping @MainActor () -> Bool,
        onUpdate: (@MainActor (RestoreOutputSnapshot) -> Void)?
    ) async -> CfgutilRestoreRunResult {
        requests.append(request)
        guard launchPermitted() else {
            return makeResult(request: request, outcome: .canceled)
        }
        isRunning = true
        var snapshot = RestoreOutputSnapshot()
        snapshot.restoreActivityObserved = true
        snapshot.stepText = "RestoreOS"
        onUpdate?(snapshot)
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
        isRunning = false
        return makeResult(
            request: request,
            outcome: outcomes.isEmpty ? .success : outcomes.removeFirst())
    }

    func cancel() {}
    func forceKill() {}

    func completeNext(outcome: RestoreOutcome = .success) {
        guard !continuations.isEmpty else { return }
        outcomes.append(outcome)
        continuations.removeFirst().resume()
    }

    private func makeResult(
        request: CfgutilRestoreRequest,
        outcome: RestoreOutcome
    ) -> CfgutilRestoreRunResult {
        CfgutilRestoreRunResult(
            outcome: outcome,
            exitCode: outcome == .success ? 0 : nil,
            stdoutURL: request.outputDirectory?
                .appendingPathComponent("stdout.raw"),
            stderrURL: request.outputDirectory?
                .appendingPathComponent("stderr.raw"),
            stdoutSHA256: outcome == .success
                ? String(repeating: "a", count: 64) : "",
            stderrSHA256: outcome == .success
                ? String(repeating: "b", count: 64) : "",
            tailComplete: outcome == .success,
            cancellationRequested: outcome == .canceled,
            forcedKill: false,
            snapshot: RestoreOutputSnapshot())
    }
}

@MainActor
final class Track1FakeCapture: RestoreCaptureLifecycle {
    var state: CaptureState = .idle
    var currentRawLogURL: URL?

    func start(preCaptureContext: String?, automatic: Bool) {
        state = .recording
    }

    func stop() {
        state = .finalizing
    }
}
