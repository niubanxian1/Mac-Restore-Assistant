import Combine
import Foundation
import RestoreLogEngine
import XCTest
@testable import DeviceCapturePrototype

/// R11.32A8（Track 1）：同机重连草稿代际防死锁 + `2006` / `0xe00002ed`
/// 硬件卡点纯解析引擎。
///
/// 覆盖合同 §二.4 全部必过行为：
/// - P0 死锁回归：同口同 ECID 代际 1 → 2 后 `freezeRestoreConfirmation`
///   返回 true 且 `frozenStartConfirmationContent` 非 nil；
/// - 同口换机隔离：旧机草稿自动丢弃，绝不给新机串台；
/// - 稳态心跳零抖动：代际未变时草稿不被改写、模型零 `@Published` 重发；
/// - A2442 真实 `2006` 日志回放：`Ap,RestoreDCP2` / `2 of 12` / 显示协处理器 /
///   Recovery 重连 / 内屏排线动作提示；
/// - `ANS` / `ISP` / `AOP` / `SEP` / `GFX` 映射与官方 `cfgutil` 无组件名兜底；
/// - 非 `2006` 正常日志返回 nil；
/// - `RestoreDiagnosticLocalizer` 的 `2006` / `0xe00002ed` 中文摘要。
///
/// 全部用例真实调用被测函数（禁止源码字符串假测试），不含任何跳过用例。
/// 本阶段只落盘、不构建不运行：测试状态 UNVERIFIED。
@MainActor
final class R11_32A8Track1DraftSyncAnd2006DiagnosticTests: XCTestCase {

    private static let reconnectECID = "5555666677778888"
    private static let reconnectPort = "01200000"

    // MARK: - §二.1 P0 死锁回归

    /// P0 必测：同口同 ECID 在 `connectionGeneration = 1` 准备草稿 → 设备
    /// 闪断重连变为代际 2 → 心跳先同步草稿代际 → 冻结确认必须成功且确认
    /// 内容非 nil（不再永久「目标已变化，确认已撤销」）。
    func testSameDeviceReconnectFreezesConfirmationAcrossGenerationBump()
        async throws {
        let context = try makeWorkspaceContext()
        let ipsw = try makeIPSW(in: context.root, named: "same-device.ipsw")
        context.publish([device(
            hex: Self.reconnectECID,
            location: Self.reconnectPort)])
        let firstTarget = try await waitForTarget(
            context, hex: Self.reconnectECID)
        XCTAssertEqual(firstTarget.connectionGeneration, 1)

        let prepared = await context.model.prepareFirmwareDraft(
            for: firstTarget, url: ipsw)
        XCTAssertTrue(prepared)
        XCTAssertEqual(
            context.model.firmwareDraft(for: firstTarget)?.connectionGeneration,
            1)

        // 闪断重连：同 ECID、同物理端口键，USB 重新枚举（registryID 变化）
        // → 连接代际自增为 2。
        context.publish([device(
            hex: Self.reconnectECID,
            location: Self.reconnectPort,
            registryID: "registry-2")])
        let secondTarget = try await waitForTarget(
            context, hex: Self.reconnectECID)
        XCTAssertEqual(secondTarget.connectionGeneration, 2)
        XCTAssertEqual(
            context.model.firmwareDraft(for: secondTarget)?.connectionGeneration,
            2,
            "心跳必须把同机草稿代际同步为 2，否则确认内容会恒失效")

        let frozen = context.model.freezeRestoreConfirmation(
            targetID: secondTarget.id)
        XCTAssertTrue(frozen)
        XCTAssertEqual(
            context.model.frozenRestoreConfirmation?.connectionGeneration, 2)
        let content = try XCTUnwrap(
            context.model.frozenStartConfirmationContent(
                targetID: secondTarget.id),
            "同机重连后确认内容不得为 nil（P0 死锁回归）")
        XCTAssertEqual(content.canonicalECID, secondTarget.canonicalHex)
        XCTAssertEqual(content.firmwareFileName, ipsw.lastPathComponent)
        XCTAssertEqual(content.targetID, secondTarget.id)
    }

    /// 冻结入口自身的代际同步兜底：心跳因 IPSW 暂时不在原路径而无法安全
    /// 同步时，冻结入口在文件恢复后必须完成同步（安全门禁不放松）。
    func testFreezeConfirmationSyncsStaleDraftGenerationAtEntry() async throws {
        let context = try makeWorkspaceContext()
        let ipsw = try makeIPSW(in: context.root, named: "entry-sync.ipsw")
        context.publish([device(
            hex: Self.reconnectECID,
            location: Self.reconnectPort)])
        let firstTarget = try await waitForTarget(
            context, hex: Self.reconnectECID)
        let prepared = await context.model.prepareFirmwareDraft(
            for: firstTarget, url: ipsw)
        XCTAssertTrue(prepared)

        // 让心跳的安全同步必然失败：IPSW 暂时不在磁盘原路径上，
        // `fileUnchangedOnDisk()` 必须拒绝同步（门禁不放松）。
        let parked = context.root.appendingPathComponent(
            "parked-\(UUID().uuidString).ipsw")
        try FileManager.default.moveItem(at: ipsw, to: parked)

        context.publish([device(
            hex: Self.reconnectECID,
            location: Self.reconnectPort,
            registryID: "registry-2")])
        let secondTarget = try await waitForTarget(
            context, hex: Self.reconnectECID)
        XCTAssertEqual(secondTarget.connectionGeneration, 2)
        XCTAssertEqual(
            context.model.firmwareDraft(for: secondTarget)?.connectionGeneration,
            1,
            "文件不可读时代际不得被同步（安全门禁不放松）")

        // 文件回到原路径（inode / size / mtime 不变）→ 冻结入口完成同步。
        try FileManager.default.moveItem(at: parked, to: ipsw)
        let frozen = context.model.freezeRestoreConfirmation(
            targetID: secondTarget.id)
        XCTAssertTrue(frozen)
        XCTAssertEqual(
            context.model.firmwareDraft(for: secondTarget)?.connectionGeneration,
            2)
        let content = try XCTUnwrap(
            context.model.frozenStartConfirmationContent(
                targetID: secondTarget.id),
            "冻结入口必须在入口处同步代际，否则同机重连仍会恒撤销")
        XCTAssertEqual(content.firmwareFileName, ipsw.lastPathComponent)
    }

    /// 换机隔离回归：同口换入不同 ECID 后旧机草稿必须被丢弃，
    /// 冻结入口不得拿旧机草稿给新机串台。
    func testSamePortDifferentECIDDiscardsOldDraftNeverCrossContaminates()
        async throws {
        let context = try makeWorkspaceContext()
        let ipsw = try makeIPSW(in: context.root, named: "old-device.ipsw")
        context.publish([device(hex: "AAAA000011112222", location: "01200000")])
        let oldTarget = try await waitForTarget(
            context, hex: "AAAA000011112222")
        let prepared = await context.model.prepareFirmwareDraft(
            for: oldTarget, url: ipsw)
        XCTAssertTrue(prepared)
        let oldDraftID = try XCTUnwrap(
            context.model.firmwareDraft(for: oldTarget)?.id)

        // 同口换机：同 locationID，不同 ECID。
        context.publish([device(hex: "BBBB000033334444", location: "01200000")])
        let newTarget = try await waitForTarget(
            context, hex: "BBBB000033334444")

        XCTAssertNil(
            context.model.firmwareDraft(for: newTarget),
            "同口换机后旧机草稿必须被丢弃，绝不串台")
        let newKey = try XCTUnwrap(
            context.model.firmwareDraftKeyForTesting(newTarget))
        XCTAssertNil(context.model.firmwareDrafts[newKey])
        XCTAssertFalse(
            context.model.firmwareDrafts.values.contains { $0.id == oldDraftID },
            "旧机草稿不得残留在任何端口键下")

        let frozen = context.model.freezeRestoreConfirmation(
            targetID: newTarget.id)
        XCTAssertFalse(
            frozen,
            "新机没有自己的已校验草稿（也无全局固件）时不得冻结确认")
        XCTAssertNil(
            context.model.frozenStartConfirmationContent(targetID: newTarget.id))
    }

    /// 稳态心跳零抖动：代际未变时重复心跳/刷新不得改写草稿，也不得产生
    /// 任何 `@Published` 重发（1Hz 热路径红线）。
    func testSteadyGenerationHeartbeatNeverMutatesDraftOrPublishes()
        async throws {
        let context = try makeWorkspaceContext()
        let ipsw = try makeIPSW(in: context.root, named: "steady.ipsw")
        let sample = device(
            hex: Self.reconnectECID,
            location: Self.reconnectPort)
        context.publish([sample])
        let target = try await waitForTarget(context, hex: Self.reconnectECID)
        let prepared = await context.model.prepareFirmwareDraft(
            for: target, url: ipsw)
        XCTAssertTrue(prepared)

        let draftsBefore = context.model.firmwareDrafts
        let draftBefore = try XCTUnwrap(context.model.firmwareDraft(for: target))
        let targetsBefore = context.model.availableTargets

        var publishes = 0
        let cancellable = context.model.objectWillChange.sink { _ in
            publishes += 1
        }
        context.publish([sample])
        context.publish([sample])
        context.model.refreshTargets()
        cancellable.cancel()

        XCTAssertEqual(
            publishes, 0,
            "代际未变的心跳不得触发任何模型 @Published 重发")
        XCTAssertEqual(
            context.model.firmwareDrafts, draftsBefore,
            "代际未变时不得改写草稿（含 updatedAt）")
        XCTAssertEqual(
            context.model.firmwareDraft(for: target)?.updatedAt,
            draftBefore.updatedAt)
        XCTAssertEqual(
            context.model.firmwareDraft(for: target)?.connectionGeneration, 1)
        XCTAssertEqual(context.model.availableTargets, targetsBefore)
    }

    // MARK: - §二.2 / §二.4 A2442 真实 2006 日志回放

    func testA2442Real2006LogReplayProducesDisplayCoprocessorDiagnosis() throws {
        let lines = [
            "[15:31:02.1010] Sending firmware (1 of 12) Ap,RestoreDCP1_t600xdcp_restore.img4",
            "[15:31:03.2200] Sending firmware (2 of 12) Ap,RestoreDCP2_t600xdcp_restore.img4",
            "[15:31:04.5300] command device request for 'firmware' failed: 2006",
            "[15:31:04.5310] libusbrestore error:2006",
            "[15:31:04.5320] AMRestoreErrorDomain error 2006",
            "[15:31:04.5330] 0xe00002ed (kIOReturnNotResponding): device did not respond",
            "[15:31:07.9000] Recovery mode device connected",
        ]
        let diagnosis = try XCTUnwrap(
            RestoreFailureHardwareDiagnosis.analyze(
                logLines: lines,
                failureText: ""))

        XCTAssertEqual(diagnosis.subsystem, .displayCoprocessor)
        XCTAssertEqual(diagnosis.subsystemTitle, "显示协处理器 (DCP)")
        XCTAssertEqual(diagnosis.lastSentComponentRaw, "Ap,RestoreDCP2")
        XCTAssertEqual(diagnosis.lastSentStepText, "2 of 12")
        XCTAssertEqual(
            diagnosis.lastSentFileName,
            "Ap,RestoreDCP2_t600xdcp_restore.img4")
        XCTAssertTrue(diagnosis.reconnectedToRecovery)
        XCTAssertEqual(diagnosis.errorCodeText, "0xe00002ed · 2006")
        XCTAssertEqual(
            diagnosis.quickHeadline,
            "卡在显示协处理器 (Ap,RestoreDCP2) · 错误 2006")
        XCTAssertTrue(
            diagnosis.quickActionHint.contains("拔掉内屏排线复测"),
            "DCP 卡点必须直给内屏排线动作，实际：\(diagnosis.quickActionHint)")
        XCTAssertEqual(diagnosis.deepTroubleshootingSteps.count, 3)
        XCTAssertEqual(
            diagnosis.confidenceBoundaryNote,
            "按断连前最后下发组件推断，非 100% 实测定位；若换线后仍精确死在同一组件，硬件故障概率极高。")
        XCTAssertTrue(
            diagnosis.busBehaviorSummary.contains("0xe00002ed (设备无响应)"))
        XCTAssertTrue(
            diagnosis.busBehaviorSummary.contains("libusbrestore error:2006"))
    }

    /// 合同冻结的总线错误链示例（`0xe00002ed` + `libusbrestore error:2006`）。
    func testBusBehaviorSummaryMatchesFrozenChainExample() throws {
        let diagnosis = try XCTUnwrap(
            RestoreFailureHardwareDiagnosis.analyze(
                logLines: ["libusbrestore error:2006", "0xe00002ed"],
                failureText: ""))
        XCTAssertEqual(
            diagnosis.busBehaviorSummary,
            "0xe00002ed (设备无响应) → libusbrestore error:2006")
        XCTAssertEqual(diagnosis.errorCodeText, "0xe00002ed · 2006")
    }

    // MARK: - §二.2 子系统映射（ANS / ISP / AOP / SEP / GFX）

    func testANSComponentMapsToStorageControllerAction() throws {
        let diagnosis = try XCTUnwrap(
            RestoreFailureHardwareDiagnosis.analyze(
                logLines: [
                    "Sending firmware (3 of 12) Ap,RestoreANS_t600x_restore.img4",
                    "libusbrestore error:2006",
                ],
                failureText: ""))
        XCTAssertEqual(diagnosis.subsystem, .storageController)
        XCTAssertEqual(diagnosis.subsystemTitle, "存储控制器 (ANS)")
        XCTAssertEqual(diagnosis.lastSentComponentRaw, "Ap,RestoreANS")
        XCTAssertEqual(
            diagnosis.quickActionHint,
            "优先查硬盘供电（NAND/PPBUS 轨）与存储芯片虚焊/短路")
        XCTAssertEqual(
            diagnosis.quickHeadline,
            "卡在存储控制器 (Ap,RestoreANS) · 错误 2006")
        XCTAssertFalse(diagnosis.reconnectedToRecovery)
    }

    func testISPComponentMapsToCameraAction() throws {
        let diagnosis = try XCTUnwrap(
            RestoreFailureHardwareDiagnosis.analyze(
                logLines: [
                    "Sending firmware (4 of 12) Ap,RestoreISP_restore.img4",
                    "error:2006",
                ],
                failureText: ""))
        XCTAssertEqual(diagnosis.subsystem, .cameraISP)
        XCTAssertEqual(diagnosis.subsystemTitle, "摄像头 (ISP)")
        XCTAssertEqual(
            diagnosis.quickActionHint,
            "优先拔掉前摄/屏幕排线复测，排查摄像头供电与 I2C")
    }

    func testAOPComponentMapsToAlwaysOnProcessorAction() throws {
        let diagnosis = try XCTUnwrap(
            RestoreFailureHardwareDiagnosis.analyze(
                logLines: [
                    "Sending firmware (5 of 12) Ap,RestoreAOP_restore.img4",
                    "AMRestoreErrorDomain error 2006",
                ],
                failureText: ""))
        XCTAssertEqual(diagnosis.subsystem, .alwaysOnProcessor)
        XCTAssertEqual(diagnosis.subsystemTitle, "常开处理器 (AOP)")
        XCTAssertEqual(
            diagnosis.quickActionHint,
            "优先拔掉音频/传感器/触控 ID 外设排线复测")
    }

    func testSEPComponentMapsToSecureEnclaveAction() throws {
        let diagnosis = try XCTUnwrap(
            RestoreFailureHardwareDiagnosis.analyze(
                logLines: [
                    "Sending firmware (6 of 12) Ap,RestoreSEP_restore.img4",
                    "libusbrestore error:2006",
                ],
                failureText: ""))
        XCTAssertEqual(diagnosis.subsystem, .secureEnclave)
        XCTAssertEqual(diagnosis.subsystemTitle, "安全隔区 (SEP)")
        XCTAssertEqual(
            diagnosis.quickActionHint,
            "偏向主板安全隔区（SEP）供电或核心轨异常，建议换线后查主板")
    }

    func testGraphicsAndMediaComponentsMapToSoCPowerAction() throws {
        for component in ["Ap,RestoreGFX", "Ap,RestoreAVE", "Ap,RestoreANE"] {
            let diagnosis = try XCTUnwrap(
                RestoreFailureHardwareDiagnosis.analyze(
                    logLines: [
                        "Sending firmware (7 of 12) \(component)_restore.img4",
                        "libusbrestore error:2006",
                    ],
                    failureText: ""),
                "\(component) 必须命中图形媒体映射")
            XCTAssertEqual(diagnosis.subsystem, .graphicsAndMedia, component)
            XCTAssertEqual(
                diagnosis.quickActionHint,
                "偏向 SoC 图形/媒体模块供电或主板端故障，建议换线并在深度诊断核对",
                component)
        }
    }

    // MARK: - §二.2 官方 cfgutil 无组件名兜底 / 非 2006 / 兼容兜底

    func testCfgutilOutputWithoutComponentFallsBackToUnknownComponentCopy()
        throws {
        let diagnosis = try XCTUnwrap(
            RestoreFailureHardwareDiagnosis.analyze(
                logLines: ["Restore failed: device did not respond"],
                failureText: "AMRestoreErrorDomain error 2006"))
        XCTAssertEqual(diagnosis.subsystem, .unknownComponent)
        XCTAssertEqual(diagnosis.subsystemTitle, "无法定位的具体组件")
        XCTAssertNil(diagnosis.lastSentComponentRaw)
        XCTAssertEqual(
            diagnosis.quickHeadline,
            "目标在固件下发阶段无响应 · 错误 2006")
        XCTAssertEqual(
            diagnosis.quickActionHint,
            "可先换被动 USB-C 数据线复测，或切「深度诊断」定位具体卡死的硬件组件")
    }

    func testNon2006HealthyLogReturnsNil() {
        XCTAssertNil(
            RestoreFailureHardwareDiagnosis.analyze(
                logLines: [
                    "Sending firmware (12 of 12) Ap,RestoreOS_restore.img4",
                    "Finished RestoreOS Restore Phase: Successful",
                    "Restore completed successfully",
                ],
                failureText: "restore finished with exit 0"),
            "非 2006 / 0xe00002ed 的正常日志不得误报硬件卡点")
        XCTAssertNil(
            RestoreFailureHardwareDiagnosis.analyze(
                logLines: [],
                failureText: ""))
    }

    /// `kIOReturnNotResponding` 等价 0xe00002ed：无 2006 时错误码按总线码呈现。
    func testKRIONotRespondingAloneReportsBusCode() throws {
        let diagnosis = try XCTUnwrap(
            RestoreFailureHardwareDiagnosis.analyze(
                logLines: ["kIOReturnNotResponding while sending firmware"],
                failureText: ""))
        XCTAssertEqual(diagnosis.errorCodeText, "0xe00002ed")
        XCTAssertEqual(diagnosis.subsystem, .unknownComponent)
        XCTAssertEqual(
            diagnosis.quickHeadline,
            "目标在固件下发阶段无响应 · 错误 0xe00002ed")
    }

    /// 兜底解析（`SendingPersonalizedImage` / `personalizing`）可用，
    /// 但绝不覆盖真实 `Sending firmware` 行。
    func testFallbackPersonalizingNeverOverridesRealSendingFirmwareLine()
        throws {
        let diagnosis = try XCTUnwrap(
            RestoreFailureHardwareDiagnosis.analyze(
                logLines: [
                    "Sending firmware (5 of 12) Ap,RestoreANS_t600x_restore.img4",
                    "SendingPersonalizedImage Ap,RestoreDCP2",
                    "personalizing \"Ap,DCP2\"",
                    "libusbrestore error:2006",
                ],
                failureText: ""))
        XCTAssertEqual(
            diagnosis.subsystem, .storageController,
            "真实 Sending firmware 行优先，兜底行不得覆盖")
        XCTAssertEqual(diagnosis.lastSentComponentRaw, "Ap,RestoreANS")

        let fallbackOnly = try XCTUnwrap(
            RestoreFailureHardwareDiagnosis.analyze(
                logLines: [
                    "SendingPersonalizedImage Ap,RestoreISP",
                    "error:2006",
                ],
                failureText: ""))
        XCTAssertEqual(fallbackOnly.subsystem, .cameraISP)
        XCTAssertEqual(fallbackOnly.lastSentComponentRaw, "Ap,RestoreISP")
        XCTAssertNil(fallbackOnly.lastSentStepText)
        XCTAssertNil(fallbackOnly.lastSentFileName)

        let personalizingOnly = try XCTUnwrap(
            RestoreFailureHardwareDiagnosis.analyze(
                logLines: ["personalizing \"Ap,DCP2\"", "error:2006"],
                failureText: ""))
        XCTAssertEqual(personalizingOnly.subsystem, .displayCoprocessor)
        XCTAssertEqual(personalizingOnly.lastSentComponentRaw, "Ap,DCP2")
    }

    /// 「断连后自动回 Recovery」只认错误行之后出现的 Recovery 特征行。
    func testRecoveryLineBeforeErrorDoesNotCountAsReconnect() throws {
        let beforeError = try XCTUnwrap(
            RestoreFailureHardwareDiagnosis.analyze(
                logLines: [
                    "Recovery mode device connected",
                    "libusbrestore error:2006",
                ],
                failureText: ""))
        XCTAssertFalse(
            beforeError.reconnectedToRecovery,
            "错误行之前的 Recovery 行不是「断连后重连」")

        let afterError = try XCTUnwrap(
            RestoreFailureHardwareDiagnosis.analyze(
                logLines: [
                    "libusbrestore error:2006",
                    "restore device connected in Recovery",
                ],
                failureText: ""))
        XCTAssertTrue(afterError.reconnectedToRecovery)
    }

    // MARK: - §二.1 diagnosticSummary(for:) 只读投影

    func testDiagnosticSummaryProjectsTaskSnapshotLogsAndFailureText()
        throws {
        let context = try makeWorkspaceContext()
        let failing = try makeTaskSnapshot(
            cfgutilOutputTail: [
                "Sending firmware (2 of 12) Ap,RestoreDCP2_t600xdcp_restore.img4",
                "libusbrestore error:2006",
                "0xe00002ed",
                "Recovery mode device connected",
            ],
            failureText: "AMRestoreErrorDomain error 2006",
            outcome: .failure)
        let summary = try XCTUnwrap(
            context.model.diagnosticSummary(for: failing))
        XCTAssertEqual(summary.subsystem, .displayCoprocessor)
        XCTAssertEqual(summary.lastSentComponentRaw, "Ap,RestoreDCP2")
        XCTAssertEqual(summary.lastSentStepText, "2 of 12")
        XCTAssertTrue(summary.reconnectedToRecovery)

        XCTAssertNil(context.model.diagnosticSummary(for: nil))

        let healthy = try makeTaskSnapshot(
            cfgutilOutputTail: ["Restore phase completed"],
            failureText: "",
            outcome: .success)
        XCTAssertNil(
            context.model.diagnosticSummary(for: healthy),
            "非 2006 的成功任务不得投影硬件卡点")
    }

    // MARK: - §二.3 localizer 中文摘要

    func testLocalizerSummarizes2006AndNotRespondingInChinese() {
        withLanguage("zh-Hans") {
            XCTAssertEqual(
                RestoreDiagnosticLocalizer.failure(
                    "2026-11-06 14:56:59.282 libusbrestore error:2006"),
                "固件下发阶段设备无响应（USB 2006）")
            XCTAssertEqual(
                RestoreDiagnosticLocalizer.failure("0xe00002ed"),
                "固件下发阶段设备无响应（0xe00002ed · kIOReturnNotResponding）")
            XCTAssertEqual(
                RestoreDiagnosticLocalizer.failure(
                    "libusbrestore error:2006 / 0xe00002ed"),
                "固件下发阶段设备无响应（USB 2006 · 0xe00002ed）")
            // 原始英文行不在摘要规则命中时逐字保留（不改写原文）。
            let unaffected = "Restore phase completed at 12 of 12"
            XCTAssertEqual(
                RestoreDiagnosticLocalizer.failure(unaffected), unaffected)
            // 既有 AMRestoreErrorDomain 规则不受 2006 规则影响。
            let existing = RestoreDiagnosticLocalizer.failure(
                "CFError domain:AMRestoreErrorDomain code:-1 description:failed to update device firmware")
            XCTAssertTrue(existing.contains("AMRestoreErrorDomain"))
            XCTAssertNotEqual(
                existing,
                "CFError domain:AMRestoreErrorDomain code:-1 description:failed to update device firmware")
        }
    }

    // MARK: - §一 冻结撤销原因文案（Track 2 消费）

    func testQuickRestoreRevocationReasonFrozenCopy() {
        let flapping = QuickRestoreRevocationReason.flappingReconnect(
            recentChangesPerMinute: 3)
        XCTAssertEqual(flapping.bannerTitle, "该口刚发生闪断重连，确认已撤销")
        XCTAssertEqual(
            flapping.bannerDetail,
            "近 1 分钟连接变化 3 次，请先检查线材或接口接触，再点「刷新目标并重试」。")
        let changed = QuickRestoreRevocationReason.targetChangedOrDisconnected
        XCTAssertEqual(changed.bannerTitle, "目标已变化或已断开，确认已撤销")
        XCTAssertEqual(
            changed.bannerDetail,
            "设备状态已更新或已更换目标，请核对当前设备后点「刷新目标并重试」。")
        XCTAssertNotEqual(flapping, changed)
    }

    // MARK: - 语言夹具

    /// 把 UI 语言固定为指定值后执行断言，结束后恢复原值（避免与
    /// `L10nCoverageTests` 等语言用例互相污染）。
    private func withLanguage<T>(
        _ code: String,
        _ body: () throws -> T
    ) rethrows -> T {
        let defaults = UserDefaults.standard
        let key = LanguageStore.storageKey
        let prior = defaults.object(forKey: key)
        defaults.set(code, forKey: key)
        defer {
            if let prior {
                defaults.set(prior, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        return try body()
    }

    // MARK: - 工作区夹具

    private final class Track1FakeCapture: RestoreCaptureLifecycle {
        var state: CaptureState = .idle
        var currentRawLogURL: URL?

        func start(preCaptureContext: String?, automatic: Bool) {
            state = .recording
        }

        func stop() {
            state = .finalizing
        }
    }

    @MainActor
    private final class Track1FakeEngine: RestoreEngineRunning {
        private(set) var isRunning = false
        private(set) var cancellationGraceExpired = false
        private(set) var requestCount = 0

        func run(
            request: CfgutilRestoreRequest,
            launchPermitted: @escaping @MainActor () -> Bool,
            onUpdate: (@MainActor (RestoreOutputSnapshot) -> Void)?
        ) async -> CfgutilRestoreRunResult {
            requestCount += 1
            return CfgutilRestoreRunResult(
                outcome: .canceled,
                exitCode: nil,
                stdoutURL: nil,
                stderrURL: nil,
                stdoutSHA256: "",
                stderrSHA256: "",
                tailComplete: false,
                cancellationRequested: true,
                forcedKill: false,
                snapshot: RestoreOutputSnapshot())
        }

        func cancel() {}
        func forceKill() {}
    }

    @MainActor
    private final class Track1FakeRLMCoordinator: RestoreRLMPreparing {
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
                reason: "R11.32A8 track-1 fixture coordinator",
                ownership: .notRequested)
        }

        func finish(taskID: UUID, outcome: RestoreOutcome) async {}
    }

    @MainActor
    private final class WorkspaceContext {
        let model: RestoreWorkspaceModel
        let control: DeviceControlModel
        let engine: Track1FakeEngine
        let root: URL

        init(
            model: RestoreWorkspaceModel,
            control: DeviceControlModel,
            engine: Track1FakeEngine,
            root: URL
        ) {
            self.model = model
            self.control = control
            self.engine = engine
            self.root = root
        }

        func publish(_ devices: [ObservedDevice]) {
            control.applyObservationResult(.success(devices), now: Date())
        }
    }

    private func makeWorkspaceContext() throws -> WorkspaceContext {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R1132A8Track1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)

        let manifest = "r11-32a8-track1-manifest"
        let reader: (URL) throws -> IPSWMetadataReadResult = { url in
            let identity = try? IPSWMetadataReader.fileIdentity(
                url: url, buildManifestSHA256: manifest)
            return IPSWMetadataReadResult(
                validity: .valid,
                metadata: IPSWMetadata(
                    productTypes: ["Mac14,2"],
                    identities: [
                        IPSWBuildIdentity(
                            deviceClass: "j413ap",
                            boardID: 0x24,
                            chipID: 0x8132)
                    ],
                    productVersion: "14.0",
                    productBuild: "23A344"),
                error: nil,
                fileIdentity: identity,
                buildManifestSHA256: manifest)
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
            maximumSnapshotAge: 15,
            heartbeatPollInterval: 0.005,
            cancellationGraceDelay: 0.01,
            observationHeartbeat: control.observationHeartbeat,
            portKeyResolver: { $0.locationID },
            portDisplayNameResolver: { "端口-\($0)" },
            metadataReader: reader,
            cfgutilURL: URL(fileURLWithPath: "/usr/bin/true"),
            rlmCoordinator: Track1FakeRLMCoordinator(),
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
        return WorkspaceContext(
            model: model,
            control: control,
            engine: engine,
            root: root)
    }

    private func device(
        hex: String,
        location: String,
        registryID: String = "registry-1"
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
            connectionGeneration: 0,
            productType: "Mac14,2",
            registryID: registryID)
    }

    private func waitForTarget(
        _ context: WorkspaceContext,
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

    private func makeIPSW(in root: URL, named name: String) throws -> URL {
        let url = root.appendingPathComponent(
            "\(UUID().uuidString)-\(name)")
        try Data("r11-32a8-track1-fixture-\(name)".utf8).write(to: url)
        return url
    }

    // MARK: - 任务快照夹具（仅 diagnosticSummary 投影用）

    private func makeTaskSnapshot(
        cfgutilOutputTail: [String],
        failureText: String,
        outcome: RestoreOutcome?
    ) throws -> RestoreTaskSnapshot {
        let lifecycle = RestoreLifecycleTimes(
            userConfirmed: RestoreLifecycleClock.now())
        var snapshot = RestoreTaskSnapshot(
            id: UUID(),
            attemptID: UUID(),
            target: makeRestoreTarget(),
            ipswURL: URL(fileURLWithPath: "/tmp/r11-32a8-track1.ipsw"),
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
            lifecycle: lifecycle,
            attemptStage: .completed,
            userConfirmedAt: lifecycle.userConfirmed.wallTime,
            phase: .terminal,
            outcome: outcome)
        snapshot.failureText = failureText
        snapshot.cfgutilOutputTail = cfgutilOutputTail
        return snapshot
    }

    private func makeRestoreTarget() -> RestoreTarget {
        RestoreTarget(
            ecid: 0x5555666677778888,
            canonicalHex: "5555666677778888",
            productType: "Mac14,2",
            deviceClass: "j413ap",
            boardID: 0x24,
            chipID: 0x8132,
            locationID: "01200000",
            connectionGeneration: 1,
            portKey: "01200000",
            portDisplayName: "端口-01200000",
            mode: .dfu,
            displayName: "Mac14,2",
            machineIdentifier: "Mac14,2")
    }
}
