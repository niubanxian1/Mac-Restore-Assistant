import XCTest
@testable import DeviceCapturePrototype

/// R11.24 子智能体 1：DFU 实验通道策略层的纯逻辑单元测试。
///
/// 全部输入都是传入值：不使用真机、不调用 Helper、不触发 USB、不读时钟、不访问磁盘。
/// 重点锁定三条契约边界：
/// 1. 「停止发送」与「结束观察」严格分离（第 2 枪发完只停发、不结束观察）。
/// 2. 归属确认必须同时满足「点击前快照 + 本轮新增事件 + 目标端口归属」。
/// 3. 15.0s 共用上限取消一切待发动作，`canDispatchTimingShot` 在 15.0s 之后恒为 false。
final class DFUExperimentPolicyR1124Tests: XCTestCase {
    private let targetPort = "100000813:2"
    private let otherPort = "100000760:3"
    private let targetECID = "0011223344556677"
    private let neighbourECID = "AABBCCDDEEFF0011"
    private let clickedAt: TimeInterval = 100
    private let baselineAt: TimeInterval = 99.5

    private var config: DFUExperimentConfig { .default }

    // MARK: - Fixtures

    private func makeBaseline(
        targetWasAlreadyDFU: Bool = false,
        knownKeys: Set<String> = [],
        ECID: String? = "0011223344556677",
        takenAt: TimeInterval? = nil,
        portKey: String? = nil
    ) -> DFUExperimentBaseline {
        DFUExperimentBaseline(
            takenAt: takenAt ?? baselineAt,
            targetPortKey: portKey ?? targetPort,
            targetWasAlreadyDFU: targetWasAlreadyDFU,
            targetECID: ECID,
            knownDFUIdentityKeys: knownKeys)
    }

    private func makeAttachment(
        portKey: String? = nil,
        ECID: String? = "0011223344556677"
    ) -> DFUExperimentAttachment {
        DFUExperimentAttachment(
            targetPortKey: portKey ?? targetPort,
            targetECID: ECID,
            targetRID: 1)
    }

    private func makeObservation(
        portKey: String? = nil,
        mode: DFUObservationMode = .dfu,
        ECID: String? = "0011223344556677",
        registryID: String? = nil,
        productID: Int? = nil,
        firstReadAt: TimeInterval? = 101,
        readStartedAt: TimeInterval = 101
    ) -> DFUExperimentObservation {
        DFUExperimentObservation(
            portKey: portKey ?? targetPort,
            mode: mode,
            ecid: ECID,
            registryID: registryID,
            productID: productID,
            firstReadAt: firstReadAt,
            readStartedAt: readStartedAt,
            readCompletedAt: readStartedAt + 0.2)
    }

    private func confirmedEvaluation(
        _ attribution: DFUExperimentAttribution = .portTransition
    ) -> DFUExperimentEvaluation {
        DFUExperimentEvaluation(
            attribution: attribution,
            outcome: .confirmed,
            reason: "test fixture: confirmed by policy",
            evidencePortKey: targetPort,
            evidenceAt: 101.2)
    }

    private func undeterminedEvaluation(
        _ attribution: DFUExperimentAttribution
    ) -> DFUExperimentEvaluation {
        DFUExperimentEvaluation(
            attribution: attribution,
            outcome: .undetermined,
            reason: "test fixture: undetermined",
            evidencePortKey: nil,
            evidenceAt: nil)
    }

    private func stopReason(
        arm: DFUExperimentArm = .arm1Timing2300ms,
        phase: DFUExperimentPhase = .timingShots,
        sent: Int,
        now: TimeInterval,
        evaluation: DFUExperimentEvaluation,
        reconnectTimedOut: Bool = false,
        swapSuspected: Bool = false,
        ownershipUnclear: Bool = false
    ) -> DFUExperimentSendStop? {
        DFUExperimentPolicy.shouldStopSending(
            arm: arm,
            config: config,
            phase: phase,
            sentTimingShots: sent,
            clickedAt: clickedAt,
            now: now,
            evaluation: evaluation,
            reconnectTimedOut: reconnectTimedOut,
            deviceSwapSuspected: swapSuspected,
            ownershipUnclear: ownershipUnclear)
    }

    private func endReason(
        arm: DFUExperimentArm = .arm1Timing2300ms,
        sent: Int,
        now: TimeInterval,
        evaluation: DFUExperimentEvaluation,
        reconnectTimedOut: Bool = false,
        swapSuspected: Bool = false,
        ownershipUnclear: Bool = false
    ) -> DFUExperimentObservationEnd? {
        DFUExperimentPolicy.shouldEndObservation(
            arm: arm,
            config: config,
            sentTimingShots: sent,
            clickedAt: clickedAt,
            now: now,
            evaluation: evaluation,
            reconnectTimedOut: reconnectTimedOut,
            deviceSwapSuspected: swapSuspected,
            ownershipUnclear: ownershipUnclear)
    }

    private func canDispatch(
        arm: DFUExperimentArm = .arm1Timing2300ms,
        phase: DFUExperimentPhase = .timingShots,
        sent: Int = 0,
        now: TimeInterval = 100
    ) -> Bool {
        DFUExperimentPolicy.canDispatchTimingShot(
            arm: arm,
            config: config,
            phase: phase,
            sentTimingShots: sent,
            clickedAt: clickedAt,
            now: now)
    }

    // MARK: - 1. 锁定参数表（Arm 0 只做对照，不接管现网行为）

    func testLockedArmParameterTable() {
        XCTAssertEqual(DFUExperimentArm.allCases.count, 3)
        XCTAssertEqual(DFUExperimentArm.arm0Baseline.rawValue, "arm0Baseline")
        XCTAssertEqual(DFUExperimentArm.arm1Timing2300ms.rawValue, "arm1Timing2300ms")
        XCTAssertEqual(DFUExperimentArm.arm2PathARebootThenDFU.rawValue, "arm2PathARebootThenDFU")

        // 菜单标题必须与契约逐字一致（UI 侧再经 L10n.t 翻译）。
        XCTAssertEqual(DFUExperimentArm.arm0Baseline.menuTitle, "Arm 0（基线 1.5s）")
        XCTAssertEqual(DFUExperimentArm.arm1Timing2300ms.menuTitle, "Arm 1（纯时序 2.3s）")
        XCTAssertEqual(
            DFUExperimentArm.arm2PathARebootThenDFU.menuTitle,
            "Arm 2（重启并进入 DFU · 实验）")

        XCTAssertEqual(DFUExperimentArm.arm0Baseline.id, "arm0Baseline")
        XCTAssertEqual(DFUExperimentArm.arm2PathARebootThenDFU.id,
                       DFUExperimentArm.arm2PathARebootThenDFU.rawValue)

        XCTAssertFalse(DFUExperimentArm.arm0Baseline.sendsRebootFirst)
        XCTAssertFalse(DFUExperimentArm.arm1Timing2300ms.sendsRebootFirst)
        XCTAssertTrue(DFUExperimentArm.arm2PathARebootThenDFU.sendsRebootFirst)

        for arm in DFUExperimentArm.allCases {
            XCTAssertEqual(arm.maxTimingShotCount, 2, "三臂固定 2 枪，绝不补第 3 枪")
        }

        XCTAssertEqual(config.arm0InterShotSeconds, 1.5, accuracy: 0.000_001)
        XCTAssertEqual(config.arm1InterShotSeconds, 2.3, accuracy: 0.000_001)
        XCTAssertEqual(config.arm2ReconnectTimeoutSeconds, 8.0, accuracy: 0.000_001)
        XCTAssertEqual(config.sharedObservationCeilingSeconds, 15.0, accuracy: 0.000_001)

        XCTAssertEqual(config.interShotSeconds(for: .arm0Baseline), 1.5, accuracy: 0.000_001)
        XCTAssertEqual(config.interShotSeconds(for: .arm1Timing2300ms), 2.3, accuracy: 0.000_001)
        XCTAssertEqual(
            config.interShotSeconds(for: .arm2PathARebootThenDFU), 2.3, accuracy: 0.000_001,
            "Arm 2 的 0x106 阶段与 Arm 1 同节奏")
    }

    // MARK: - 2. Arm 0：只对照参数，永不请求重启，永不改变两枪上限

    func testArm0NeverRequestsRebootEvenWhenAuthorized() {
        for arm in DFUExperimentArm.allCases where arm != .arm2PathARebootThenDFU {
            XCTAssertFalse(
                DFUExperimentPolicy.canRequestReboot(
                    arm: arm,
                    explicitlyAuthorized: true,
                    sentTimingShots: 0,
                    rebootAlreadyRequested: false),
                "\(arm.rawValue) 不得发送 0x105")
        }
        XCTAssertTrue(
            DFUExperimentPolicy.canRequestReboot(
                arm: .arm2PathARebootThenDFU,
                explicitlyAuthorized: true,
                sentTimingShots: 0,
                rebootAlreadyRequested: false))
    }

    func testArm0DispatchGateIsTwoShotsInsideCeiling() {
        XCTAssertTrue(canDispatch(arm: .arm0Baseline, sent: 0, now: 100))
        XCTAssertTrue(canDispatch(arm: .arm0Baseline, sent: 1, now: 101.5))
        XCTAssertFalse(canDispatch(arm: .arm0Baseline, sent: 2, now: 103),
                       "Arm 0 对照同样只有 2 枪")
        XCTAssertFalse(canDispatch(arm: .arm0Baseline, sent: 0, now: 115))
    }

    // MARK: - 3. Arm 1：2.3s 节奏 + 早停

    func testArm1UsesTwoPointThreeSecondsAndEarlyStopsOnConfirmation() {
        XCTAssertEqual(
            config.interShotSeconds(for: .arm1Timing2300ms), 2.3, accuracy: 0.000_001)
        XCTAssertTrue(canDispatch(arm: .arm1Timing2300ms, sent: 0, now: 100))
        XCTAssertTrue(canDispatch(arm: .arm1Timing2300ms, sent: 1, now: 102.3))

        let evaluation = confirmedEvaluation(.portTransition)
        XCTAssertEqual(
            stopReason(sent: 1, now: 102.3, evaluation: evaluation),
            .earlyStopConfirmed,
            "本轮目标确认进入 DFU 后不得再补第 2 枪")
        XCTAssertEqual(
            endReason(sent: 1, now: 102.3, evaluation: evaluation),
            .confirmedThisCycle)
    }

    // MARK: - 4. 第 2 枪发完：停止发送，但观察继续

    func testSecondShotSentStopsSendingWithoutEndingObservation() {
        let absent = undeterminedEvaluation(.absent)
        XCTAssertEqual(
            stopReason(sent: 2, now: 103, evaluation: absent),
            .secondShotSent,
            "第 2 枪发完必须返回 .secondShotSent")
        XCTAssertNil(
            endReason(sent: 2, now: 103, evaluation: absent),
            "第 2 枪发完后必须继续被动观察，不得结束观察")
        XCTAssertNil(
            endReason(sent: 2, now: 114.999, evaluation: absent),
            "上限之前观察必须保持打开")

        // 即便此后又确认，发送原因仍是"已发满"，绝不补第 3 枪。
        XCTAssertEqual(
            stopReason(sent: 2, now: 104, evaluation: confirmedEvaluation()),
            .secondShotSent)
        // 确认后才允许结束观察。
        XCTAssertEqual(
            endReason(sent: 2, now: 104, evaluation: confirmedEvaluation()),
            .confirmedThisCycle)
        // 到达 15.0s 才由上限结束观察。
        XCTAssertEqual(
            endReason(sent: 2, now: 115.0, evaluation: absent),
            .observationCeiling)
    }

    // MARK: - 5. UNKNOWN：停发但不结束观察

    func testUnknownAttributionStopsSendingButKeepsObserving() {
        let unknown = undeterminedEvaluation(.unknownDevice)
        XCTAssertEqual(
            stopReason(sent: 1, now: 102, evaluation: unknown),
            .targetUnresolved,
            "UNKNOWN 归属时必须停发")
        XCTAssertNil(
            endReason(sent: 1, now: 102, evaluation: unknown),
            "UNKNOWN 只是无法确认，不得据此提前结束观察")
        XCTAssertEqual(
            endReason(sent: 1, now: 115.0, evaluation: unknown),
            .observationCeiling)
    }

    func testEmptyEvaluationIsNeitherConfirmationNorStopReason() {
        let none = DFUExperimentEvaluation.none(reason: "no observation yet")
        XCTAssertEqual(none.attribution, .absent)
        XCTAssertEqual(none.outcome, .undetermined)
        XCTAssertNil(none.evidencePortKey)
        XCTAssertNil(none.evidenceAt)
        XCTAssertNil(stopReason(sent: 0, now: 101, evaluation: none))
        XCTAssertNil(endReason(sent: 0, now: 101, evaluation: none))
    }

    // MARK: - 6. 15.0s 共用上限取消待发动作

    func testObservationCeilingCancelsPendingSend() {
        let absent = undeterminedEvaluation(.absent)
        XCTAssertTrue(canDispatch(sent: 1, now: 114.999),
                      "上限前仍可发第二枪")
        XCTAssertFalse(canDispatch(sent: 1, now: 115.0),
                       "15.0s 之后 canDispatchTimingShot 必须为 false")

        XCTAssertEqual(
            stopReason(sent: 1, now: 115.0, evaluation: absent),
            .observationCeiling)
        XCTAssertEqual(
            endReason(sent: 1, now: 115.0, evaluation: absent),
            .observationCeiling)
        XCTAssertEqual(
            stopReason(sent: 0, now: 120.0, evaluation: absent),
            .observationCeiling)
    }

    // MARK: - 7. 发送闸门矩阵

    func testCanDispatchTimingShotMatrix() {
        XCTAssertTrue(canDispatch(phase: .timingShots, sent: 0, now: 100))
        XCTAssertTrue(canDispatch(phase: .observing, sent: 1, now: 102.3))
        XCTAssertFalse(canDispatch(phase: .timingShots, sent: 2, now: 103),
                       "最多 2 枪")
        XCTAssertFalse(canDispatch(phase: .timingShots, sent: 3, now: 103))
        XCTAssertFalse(canDispatch(phase: .timingShots, sent: -1, now: 103),
                       "非法计数失败关闭")
        XCTAssertFalse(canDispatch(phase: .idle, sent: 0, now: 100))
        XCTAssertFalse(
            canDispatch(
                arm: .arm2PathARebootThenDFU,
                phase: .awaitingRebootReconnect(portKey: targetPort),
                sent: 0, now: 100))
        XCTAssertFalse(
            canDispatch(
                arm: .arm2PathARebootThenDFU,
                phase: .reconnectedAwaitingReady(portKey: targetPort),
                sent: 0, now: 100),
            "归属未清晰就绪前不得发 0x106")
        XCTAssertFalse(canDispatch(phase: .ended, sent: 0, now: 100))
        XCTAssertFalse(canDispatch(phase: .timingShots, sent: 0, now: 99.5),
                       "点击前不得发枪")
    }

    // MARK: - 8. Arm 2 正常两阶段顺序

    func testArm2OrderedTwoPhaseSequence() {
        let absent = undeterminedEvaluation(.absent)
        let rebootPhase = DFUExperimentPhase.awaitingRebootReconnect(portKey: targetPort)
        let readyPhase = DFUExperimentPhase.reconnectedAwaitingReady(portKey: targetPort)

        // 阶段 1：显式授权后的第一次 0x105。
        XCTAssertTrue(
            DFUExperimentPolicy.canRequestReboot(
                arm: .arm2PathARebootThenDFU,
                explicitlyAuthorized: true,
                sentTimingShots: 0,
                rebootAlreadyRequested: false))
        XCTAssertFalse(
            DFUExperimentPolicy.canRequestReboot(
                arm: .arm2PathARebootThenDFU,
                explicitlyAuthorized: false,
                sentTimingShots: 0,
                rebootAlreadyRequested: false),
            "没有显式授权不得发 0x105")
        XCTAssertFalse(
            DFUExperimentPolicy.canRequestReboot(
                arm: .arm2PathARebootThenDFU,
                explicitlyAuthorized: true,
                sentTimingShots: 0,
                rebootAlreadyRequested: true),
            "0x105 每轮只能一次")

        // 等待重连期间：看不到目标是正常的，既不判停发也不结束观察。
        XCTAssertFalse(canDispatch(
            arm: .arm2PathARebootThenDFU, phase: rebootPhase, sent: 0, now: 102))
        XCTAssertNil(
            stopReason(
                arm: .arm2PathARebootThenDFU, phase: rebootPhase,
                sent: 0, now: 102, evaluation: absent),
            "Arm 2 等待重连期间不得因暂时看不到目标而停发")
        XCTAssertNil(
            endReason(
                arm: .arm2PathARebootThenDFU, sent: 0, now: 102, evaluation: absent),
            "Arm 2 等待重连期间不得因暂时看不到目标而结束观察")

        // 已见同口重连但归属未清晰：仍然不能发 0x106。
        XCTAssertFalse(canDispatch(
            arm: .arm2PathARebootThenDFU, phase: readyPhase, sent: 0, now: 104))
        XCTAssertNil(stopReason(
            arm: .arm2PathARebootThenDFU, phase: readyPhase,
            sent: 0, now: 104, evaluation: absent))

        // 就绪后进入与 Arm 1 相同的 0x106 阶段。
        XCTAssertTrue(canDispatch(
            arm: .arm2PathARebootThenDFU, phase: .timingShots, sent: 0, now: 105))
        XCTAssertNil(stopReason(
            arm: .arm2PathARebootThenDFU, phase: .timingShots,
            sent: 1, now: 106, evaluation: absent))
        XCTAssertEqual(
            stopReason(
                arm: .arm2PathARebootThenDFU, phase: .observing,
                sent: 2, now: 108.3, evaluation: absent),
            .secondShotSent)
        XCTAssertEqual(
            endReason(
                arm: .arm2PathARebootThenDFU, sent: 2, now: 110,
                evaluation: confirmedEvaluation(.sameDevice)),
            .confirmedThisCycle)
    }

    // MARK: - 9. Arm 2 重连 8.0s 超时

    func testArm2ReconnectTimeoutAtEightSeconds() {
        XCTAssertFalse(
            DFUExperimentPolicy.hasReconnectTimedOut(
                config: config, rebootRequestedAt: 100, now: 107.999,
                reconnectObservedAt: nil))
        XCTAssertTrue(
            DFUExperimentPolicy.hasReconnectTimedOut(
                config: config, rebootRequestedAt: 100, now: 108.0,
                reconnectObservedAt: nil),
            "达到 8.0s 即超时")
        XCTAssertFalse(
            DFUExperimentPolicy.hasReconnectTimedOut(
                config: config, rebootRequestedAt: nil, now: 200,
                reconnectObservedAt: nil),
            "没有请求过 0x105 就不存在重连超时")
        XCTAssertFalse(
            DFUExperimentPolicy.hasReconnectTimedOut(
                config: config, rebootRequestedAt: 100, now: 140,
                reconnectObservedAt: 103),
            "已经看到同口重连就不算超时")
        XCTAssertTrue(
            DFUExperimentPolicy.hasReconnectTimedOut(
                config: config, rebootRequestedAt: 100, now: 108,
                reconnectObservedAt: 110),
            "重连时间晚于 now 时仍按超时处理")

        let absent = undeterminedEvaluation(.absent)
        XCTAssertEqual(
            stopReason(
                arm: .arm2PathARebootThenDFU,
                phase: .awaitingRebootReconnect(portKey: targetPort),
                sent: 0, now: 108.0, evaluation: absent,
                reconnectTimedOut: true),
            .reconnectTimeout)
        XCTAssertEqual(
            endReason(
                arm: .arm2PathARebootThenDFU, sent: 0, now: 108.0,
                evaluation: absent, reconnectTimedOut: true),
            .reconnectTimeout)
    }

    // MARK: - 10. Arm 2 断连期疑似换机

    func testArm2SwapSuspectedEndsImmediately() {
        let absent = undeterminedEvaluation(.absent)
        XCTAssertEqual(
            stopReason(
                arm: .arm2PathARebootThenDFU,
                phase: .awaitingRebootReconnect(portKey: targetPort),
                sent: 0, now: 103, evaluation: absent, swapSuspected: true),
            .swapSuspected)
        XCTAssertEqual(
            endReason(
                arm: .arm2PathARebootThenDFU, sent: 0, now: 103,
                evaluation: absent, swapSuspected: true),
            .swapSuspected)
    }

    // MARK: - 11. Arm 2 重连后归属不清

    func testArm2OwnershipUnclearAfterReconnect() {
        let absent = undeterminedEvaluation(.absent)
        XCTAssertEqual(
            stopReason(
                arm: .arm2PathARebootThenDFU,
                phase: .reconnectedAwaitingReady(portKey: targetPort),
                sent: 0, now: 104, evaluation: absent, ownershipUnclear: true),
            .ownershipUnclear)
        XCTAssertEqual(
            endReason(
                arm: .arm2PathARebootThenDFU, sent: 0, now: 104,
                evaluation: absent, ownershipUnclear: true),
            .ownershipUnclear)
        XCTAssertFalse(canDispatch(
            arm: .arm2PathARebootThenDFU,
            phase: .reconnectedAwaitingReady(portKey: targetPort),
            sent: 0, now: 104))
    }

    func testArm1IgnoresArm2HardwareFlags() {
        let absent = undeterminedEvaluation(.absent)
        XCTAssertNil(
            stopReason(
                sent: 1, now: 102, evaluation: absent,
                reconnectTimedOut: true, swapSuspected: true, ownershipUnclear: true),
            "Arm 1 没有 0x105 阶段，不能吃 Arm 2 的硬件标志")
        XCTAssertNil(
            endReason(
                sent: 1, now: 102, evaluation: absent,
                reconnectTimedOut: true, swapSuspected: true, ownershipUnclear: true))
    }

    // MARK: - 12. 实验未开始 / 已结束的停发语义

    func testNotStartedAndEndedSendStopSemantics() {
        let absent = undeterminedEvaluation(.absent)
        XCTAssertEqual(
            stopReason(phase: .idle, sent: 0, now: 100, evaluation: absent),
            .notStarted,
            "前置授权未通过时一枪未发")
        XCTAssertEqual(
            stopReason(phase: .ended, sent: 0, now: 103, evaluation: absent),
            .notStarted)
        XCTAssertEqual(
            stopReason(phase: .ended, sent: 1, now: 103, evaluation: absent),
            .observationCeiling,
            "观察已结束时任何待发动作都被取消，绝不返回 nil")
        XCTAssertEqual(
            stopReason(phase: .ended, sent: 1, now: 103, evaluation: confirmedEvaluation()),
            .earlyStopConfirmed)
    }

    // MARK: - 13. outcome 推导

    func testOutcomeDerivationMatrix() {
        XCTAssertEqual(
            DFUExperimentPolicy.outcome(
                evaluation: confirmedEvaluation(), sentTimingShots: 2, backendFailedAll: true),
            .confirmed,
            "已确认进入 DFU 属观察事实，后端全失败也不推翻")
        XCTAssertEqual(
            DFUExperimentPolicy.outcome(
                evaluation: undeterminedEvaluation(.absent),
                sentTimingShots: 2, backendFailedAll: true),
            .failed)
        XCTAssertEqual(
            DFUExperimentPolicy.outcome(
                evaluation: DFUExperimentEvaluation(
                    attribution: .absent, outcome: .failed,
                    reason: "backend rejected", evidencePortKey: nil, evidenceAt: nil),
                sentTimingShots: 1, backendFailedAll: false),
            .failed)
        XCTAssertEqual(
            DFUExperimentPolicy.outcome(
                evaluation: undeterminedEvaluation(.absent),
                sentTimingShots: 0, backendFailedAll: true),
            .undetermined,
            "一枪都没发出去时不得写 FAILED")
        XCTAssertEqual(
            DFUExperimentPolicy.outcome(
                evaluation: undeterminedEvaluation(.unknownDevice),
                sentTimingShots: 2, backendFailedAll: false),
            .undetermined,
            "UNKNOWN 保持 UNKNOWN，不得升级为确认或失败")
    }

    // MARK: - 14. 归属：同 ECID 就地进入 DFU

    func testSameDeviceECIDConfirmsOnTargetPort() {
        let evaluation = DFUExperimentPolicy.evaluate(
            observation: makeObservation(ECID: "0011223344556677"),
            attachment: makeAttachment(),
            baseline: makeBaseline())
        XCTAssertEqual(evaluation.attribution, .sameDevice)
        XCTAssertEqual(evaluation.outcome, .confirmed)
        XCTAssertEqual(evaluation.evidencePortKey, targetPort)
        XCTAssertEqual(evaluation.evidenceAt, 101.2)
        XCTAssertEqual(
            stopReason(sent: 1, now: 101.2, evaluation: evaluation),
            .earlyStopConfirmed)
        XCTAssertEqual(
            endReason(sent: 1, now: 101.2, evaluation: evaluation),
            .confirmedThisCycle)
    }

    // MARK: - 15. 归属：端口迁移必须同时满足三条件

    func testPortTransitionRequiresNewIdentityAfterClick() {
        let evaluation = DFUExperimentPolicy.evaluate(
            observation: makeObservation(ECID: nil, registryID: "4294967295"),
            attachment: makeAttachment(ECID: nil),
            baseline: makeBaseline(ECID: nil))
        XCTAssertEqual(evaluation.attribution, .portTransition)
        XCTAssertEqual(evaluation.outcome, .confirmed)
        XCTAssertEqual(evaluation.reason, "target port newly enumerated a new DFU identity after the click")
    }

    func testSameECIDAlreadyInDFUBeforeClickIsNotANewEvent() {
        // firstReadAt 晚于点击只是"宿主第一次读到"，身份在点击前就已在 DFU → 不是新枚举。
        let evaluation = DFUExperimentPolicy.evaluate(
            observation: makeObservation(),
            attachment: makeAttachment(),
            baseline: makeBaseline(knownKeys: ["ecid:0011223344556677"]))
        XCTAssertEqual(evaluation.attribution, .unknownDevice,
                       "点击前已知处于 DFU 的身份不得升级为确认")
        XCTAssertEqual(evaluation.outcome, .undetermined)
        XCTAssertEqual(
            stopReason(sent: 1, now: 101.5, evaluation: evaluation),
            .targetUnresolved)
        XCTAssertNil(endReason(sent: 1, now: 101.5, evaluation: evaluation))
    }

    func testIdentityKeysNormalizeCaseAndHexPrefix() {
        let evaluation = DFUExperimentPolicy.evaluate(
            observation: makeObservation(ECID: "0x0011223344556677"),
            attachment: makeAttachment(ECID: nil),
            baseline: makeBaseline(knownKeys: ["ECID:0011223344556677"], ECID: nil))
        XCTAssertEqual(evaluation.attribution, .unknownDevice,
                       "0x 前缀与大小写不得影响已知身份判定")
        XCTAssertEqual(evaluation.outcome, .undetermined)
    }

    func testFirstReadTimestampAloneIsNotNewEnumerationEvidence() {
        let beforeClick = DFUExperimentPolicy.evaluate(
            observation: makeObservation(
                ECID: "FFEEDDCCBBAA9988", firstReadAt: baselineAt - 0.5),
            attachment: makeAttachment(ECID: nil),
            baseline: makeBaseline(ECID: nil))
        XCTAssertEqual(beforeClick.attribution, .unknownDevice)
        XCTAssertEqual(beforeClick.outcome, .undetermined)

        let missingFirstRead = DFUExperimentPolicy.evaluate(
            observation: makeObservation(
                ECID: "FFEEDDCCBBAA9988", firstReadAt: nil),
            attachment: makeAttachment(ECID: nil),
            baseline: makeBaseline(ECID: nil))
        XCTAssertEqual(missingFirstRead.attribution, .unknownDevice)
        XCTAssertEqual(missingFirstRead.outcome, .undetermined)
        XCTAssertTrue(
            missingFirstRead.reason.localizedCaseInsensitiveContains("firstReadAt alone"))
    }

    func testTargetPortAlreadyInDFUBeforeClickCannotConfirm() {
        let evaluation = DFUExperimentPolicy.evaluate(
            observation: makeObservation(),
            attachment: makeAttachment(),
            baseline: makeBaseline(targetWasAlreadyDFU: true))
        XCTAssertEqual(evaluation.attribution, .unknownDevice)
        XCTAssertEqual(evaluation.outcome, .undetermined)
        XCTAssertNil(endReason(sent: 1, now: 101.5, evaluation: evaluation))
    }

    func testECIDMismatchOnTargetPortIsUnknown() {
        let evaluation = DFUExperimentPolicy.evaluate(
            observation: makeObservation(ECID: "FFEEDDCCBBAA9988"),
            attachment: makeAttachment(),
            baseline: makeBaseline())
        XCTAssertEqual(evaluation.attribution, .unknownDevice)
        XCTAssertEqual(evaluation.outcome, .undetermined)
        XCTAssertTrue(
            evaluation.reason.localizedCaseInsensitiveContains("ECID"))
    }

    func testTargetPortNotInDFUIsAbsent() {
        for mode in [DFUObservationMode.absent, .connected, .recovery, .unknown] {
            let evaluation = DFUExperimentPolicy.evaluate(
                observation: makeObservation(mode: mode),
                attachment: makeAttachment(),
                baseline: makeBaseline())
            XCTAssertEqual(evaluation.attribution, .absent, "mode=\(mode.rawValue)")
            XCTAssertEqual(evaluation.outcome, .undetermined)
            XCTAssertNil(evaluation.evidencePortKey)
            XCTAssertNil(stopReason(sent: 1, now: 102, evaluation: evaluation))
            XCTAssertNil(endReason(sent: 1, now: 102, evaluation: evaluation))
        }
    }

    func testDegradedIdentityRecordIsUnknown() {
        let evaluation = DFUExperimentPolicy.evaluate(
            observation: makeObservation(ECID: nil, registryID: nil),
            attachment: makeAttachment(ECID: nil),
            baseline: makeBaseline(ECID: nil))
        XCTAssertEqual(evaluation.attribution, .unknownDevice)
        XCTAssertEqual(evaluation.outcome, .undetermined)
    }

    func testEmptyOrMismatchedPortKeysFailClosed() {
        let emptyTarget = DFUExperimentPolicy.evaluate(
            observation: makeObservation(),
            attachment: makeAttachment(portKey: "  "),
            baseline: makeBaseline())
        XCTAssertEqual(emptyTarget.attribution, .unknownDevice)
        XCTAssertEqual(emptyTarget.outcome, .undetermined)

        let mismatchedBaseline = DFUExperimentPolicy.evaluate(
            observation: makeObservation(),
            attachment: makeAttachment(),
            baseline: makeBaseline(portKey: otherPort))
        XCTAssertEqual(mismatchedBaseline.attribution, .unknownDevice,
                       "基线端口与冻结目标端口不一致时不得确认")
        XCTAssertEqual(mismatchedBaseline.outcome, .undetermined)
    }

    // MARK: - 16. 多口隔离硬反例：S4 已 DFU，点击 S3 后重读 S4 记录

    func testS4AlreadyDFUReadAfterS3ClickIsNeitherConfirmationNorEarlyStop() {
        // 点击 S3(=目标端口) 前：S4 已在 DFU，S4 身份已进入点击前快照。
        let baseline = makeBaseline(
            targetWasAlreadyDFU: false,
            knownKeys: ["ecid:\(neighbourECID)"],
            ECID: targetECID)
        // 点击 S3 后刷新列表，又读到 S4 那条旧记录（端口仍是 S4，firstReadAt 晚于快照）。
        let observation = makeObservation(
            portKey: otherPort,
            ECID: neighbourECID.lowercased(),
            firstReadAt: 101.5,
            readStartedAt: 101.5)
        let evaluation = DFUExperimentPolicy.evaluate(
            observation: observation,
            attachment: makeAttachment(),
            baseline: baseline)

        XCTAssertEqual(evaluation.attribution, .otherPort)
        XCTAssertEqual(evaluation.outcome, .undetermined, "不得判 S3 确认")
        XCTAssertEqual(evaluation.evidencePortKey, otherPort)
        XCTAssertEqual(evaluation.evidenceAt, 101.7)

        XCTAssertNil(stopReason(sent: 1, now: 101.8, evaluation: evaluation),
                     "不得因其它端口的 DFU 提前停发")
        XCTAssertNil(endReason(sent: 1, now: 101.8, evaluation: evaluation),
                     "不得因其它端口的 DFU 提前结束观察")
        XCTAssertNil(
            stopReason(
                arm: .arm2PathARebootThenDFU,
                phase: .awaitingRebootReconnect(portKey: targetPort),
                sent: 0, now: 101.8, evaluation: evaluation),
            "Arm 2 同理：邻口旧 DFU 不是停发理由")
        XCTAssertNil(
            endReason(
                arm: .arm2PathARebootThenDFU, sent: 0, now: 101.8,
                evaluation: evaluation),
            "Arm 2 同理：邻口旧 DFU 不是结束观察理由")
        // 到达 15.0s 才结束观察。
        XCTAssertEqual(
            endReason(sent: 1, now: 115.0, evaluation: evaluation),
            .observationCeiling)
    }

    func testAlreadyDFUIdentityMisattributedToTargetPortIsStillUnknown() {
        // 防御性反例：若宿主误把 S4 记录挂到目标端口键上，已知身份键仍必须挡住确认。
        let evaluation = DFUExperimentPolicy.evaluate(
            observation: makeObservation(
                portKey: targetPort,
                ECID: neighbourECID,
                firstReadAt: 101.5),
            attachment: makeAttachment(ECID: nil),
            baseline: makeBaseline(
                knownKeys: ["ecid:\(neighbourECID)"],
                ECID: nil))
        XCTAssertEqual(evaluation.attribution, .unknownDevice)
        XCTAssertEqual(evaluation.outcome, .undetermined)
        XCTAssertNil(endReason(sent: 1, now: 101.8, evaluation: evaluation),
                     "仍不得提前结束观察")
    }

    // MARK: - 17. 时间轴摘要行

    func testTimelineSummaryLinesEmitLockedKeysInOrder() {
        let timeline = DFUExperimentTimeline(
            arm: .arm1Timing2300ms,
            targetPortKey: targetPort,
            clickedAt: 100,
            rebootRequestedAt: nil,
            reconnectObservedAt: nil,
            readyAt: nil,
            firstShotAt: 102.3,
            secondShotAt: 104.6,
            confirmedAt: 106.0,
            endedAt: 112.0,
            outcome: .confirmed,
            sendStop: .secondShotSent,
            observationEnd: .confirmedThisCycle,
            actualTargetPorts: [targetPort],
            endReason: DFUExperimentObservationEnd.confirmedThisCycle.title)

        XCTAssertEqual(
            timeline.summaryLines(),
            [
                "arm=arm1Timing2300ms",
                "outcome=CONFIRMED",
                "send_stop=secondShotSent",
                "observation_end=confirmedThisCycle",
                "end_reason=本轮目标已确认进入 DFU",
                "t0_click_ms=0.0",
                "click_to_first_shot_ms=2300.0",
                "inter_shot_ms=2300.0",
                "arm2_reboot_to_reconnect_ms=N/A",
                "arm2_reconnect_to_ready_ms=N/A",
                "click_to_confirm_ms=6000.0",
                "click_to_end_ms=12000.0",
                "actual_target_ports=\(targetPort)",
            ])
        XCTAssertEqual(timeline.summaryLines().count, 13)
    }

    func testSecondShotNotSentMakesInterShotNotApplicable() {
        let timeline = DFUExperimentTimeline(
            arm: .arm1Timing2300ms,
            targetPortKey: targetPort,
            clickedAt: 100,
            rebootRequestedAt: nil,
            reconnectObservedAt: nil,
            readyAt: nil,
            firstShotAt: 102.3,
            secondShotAt: nil,
            confirmedAt: nil,
            endedAt: 115,
            outcome: .undetermined,
            sendStop: .observationCeiling,
            observationEnd: .observationCeiling,
            actualTargetPorts: [targetPort],
            endReason: DFUExperimentObservationEnd.observationCeiling.title)

        let lines = timeline.summaryLines()
        XCTAssertTrue(lines.contains("inter_shot_ms=N/A"),
                      "第二枪未发时 inter_shot_ms 必须是 N/A")
        XCTAssertTrue(lines.contains("click_to_first_shot_ms=2300.0"))
        XCTAssertTrue(lines.contains("click_to_confirm_ms=N/A"))
        XCTAssertTrue(lines.contains("click_to_end_ms=15000.0"))
        XCTAssertTrue(lines.contains("actual_target_ports=\(targetPort)"))
        XCTAssertTrue(lines.contains("send_stop=observationCeiling"))
        XCTAssertTrue(lines.contains("observation_end=observationCeiling"))
    }

    func testTimelineArm2DeltasUseRebootAndReadyMilestones() {
        let timeline = DFUExperimentTimeline(
            arm: .arm2PathARebootThenDFU,
            targetPortKey: targetPort,
            clickedAt: 100,
            rebootRequestedAt: 100.5,
            reconnectObservedAt: 104.0,
            readyAt: 105.0,
            firstShotAt: 106.0,
            secondShotAt: 108.3,
            confirmedAt: 111.0,
            endedAt: 111.0,
            outcome: .confirmed,
            sendStop: .secondShotSent,
            observationEnd: .confirmedThisCycle,
            actualTargetPorts: [targetPort],
            endReason: DFUExperimentObservationEnd.confirmedThisCycle.title)

        let lines = timeline.summaryLines()
        XCTAssertTrue(lines.contains("arm=arm2PathARebootThenDFU"))
        XCTAssertTrue(lines.contains("arm2_reboot_to_reconnect_ms=3500.0"))
        XCTAssertTrue(lines.contains("arm2_reconnect_to_ready_ms=1000.0"))
        XCTAssertTrue(lines.contains("click_to_first_shot_ms=6000.0"))
        XCTAssertTrue(lines.contains("inter_shot_ms=2300.0"))
        XCTAssertTrue(lines.contains("click_to_confirm_ms=11000.0"))
        XCTAssertTrue(lines.contains("click_to_end_ms=11000.0"))
    }

    func testTimelineNonArm2KeysStayNotApplicable() {
        // 非 Arm 2 即使被误填了 0x105/重连时刻，摘要仍必须输出 N/A。
        let timeline = DFUExperimentTimeline(
            arm: .arm0Baseline,
            targetPortKey: targetPort,
            clickedAt: 100,
            rebootRequestedAt: 100.2,
            reconnectObservedAt: 103.0,
            readyAt: 103.5,
            firstShotAt: 101.5,
            secondShotAt: 103.0,
            confirmedAt: nil,
            endedAt: 115.0,
            outcome: .undetermined,
            sendStop: .secondShotSent,
            observationEnd: .observationCeiling,
            actualTargetPorts: [targetPort],
            endReason: DFUExperimentObservationEnd.observationCeiling.title)

        let lines = timeline.summaryLines()
        XCTAssertTrue(lines.contains("arm2_reboot_to_reconnect_ms=N/A"))
        XCTAssertTrue(lines.contains("arm2_reconnect_to_ready_ms=N/A"))
    }

    func testTimelineActualTargetPortsNoneAndDeduplication() {
        func portsLine(_ ports: [String]) -> String {
            let timeline = DFUExperimentTimeline(
                arm: .arm1Timing2300ms,
                targetPortKey: targetPort,
                clickedAt: 100,
                rebootRequestedAt: nil,
                reconnectObservedAt: nil,
                readyAt: nil,
                firstShotAt: nil,
                secondShotAt: nil,
                confirmedAt: nil,
                endedAt: 115,
                outcome: .undetermined,
                sendStop: .notStarted,
                observationEnd: .cancelled,
                actualTargetPorts: ports,
                endReason: DFUExperimentObservationEnd.cancelled.title)
            return timeline.summaryLines()
                .first { $0.hasPrefix("actual_target_ports=") } ?? ""
        }

        XCTAssertEqual(portsLine([]), "actual_target_ports=none",
                       "无发送时 actual_target_ports 必须是 none")
        XCTAssertEqual(portsLine(["  ", ""]), "actual_target_ports=none")
        XCTAssertEqual(portsLine([targetPort]), "actual_target_ports=\(targetPort)")
        XCTAssertEqual(
            portsLine([targetPort, otherPort, targetPort, " \(otherPort) "]),
            "actual_target_ports=\(targetPort),\(otherPort)",
            "去重并保留首次出现顺序")
    }

    // MARK: - 18. 毫秒格式化

    func testMilliStringAndDeltaFormatting() {
        XCTAssertEqual(DFUExperimentTimeline.milliString(nil), "N/A")
        XCTAssertEqual(DFUExperimentTimeline.milliString(0), "0.0")
        XCTAssertEqual(DFUExperimentTimeline.milliString(2.3), "2300.0")
        XCTAssertEqual(DFUExperimentTimeline.milliString(0.05), "50.0")
        XCTAssertEqual(DFUExperimentTimeline.milliString(-0.5), "-500.0")

        XCTAssertEqual(
            DFUExperimentTimeline.milliDelta(from: nil, to: 1), "N/A")
        XCTAssertEqual(
            DFUExperimentTimeline.milliDelta(from: 1, to: nil), "N/A")
        XCTAssertEqual(
            DFUExperimentTimeline.milliDelta(from: 100, to: 102.3), "2300.0")
        XCTAssertEqual(
            DFUExperimentTimeline.milliDelta(from: 1, to: 1), "0.0")
        XCTAssertEqual(
            DFUExperimentTimeline.milliDelta(from: 0, to: 15.0), "15000.0")
    }

    // MARK: - 19. 归因为空的摘要（未发枪轮次）

    func testTimelineSummaryOfCancelledRoundWithoutAnySend() {
        let timeline = DFUExperimentTimeline(
            arm: .arm2PathARebootThenDFU,
            targetPortKey: targetPort,
            clickedAt: 100,
            rebootRequestedAt: nil,
            reconnectObservedAt: nil,
            readyAt: nil,
            firstShotAt: nil,
            secondShotAt: nil,
            confirmedAt: nil,
            endedAt: 102,
            outcome: .undetermined,
            sendStop: .notStarted,
            observationEnd: .cancelled,
            actualTargetPorts: [],
            endReason: DFUExperimentObservationEnd.cancelled.title)

        let lines = timeline.summaryLines()
        XCTAssertTrue(lines.contains("outcome=UNDETERMINED"))
        XCTAssertTrue(lines.contains("send_stop=notStarted"))
        XCTAssertTrue(lines.contains("observation_end=cancelled"))
        XCTAssertTrue(lines.contains("click_to_first_shot_ms=N/A"))
        XCTAssertTrue(lines.contains("inter_shot_ms=N/A"))
        XCTAssertTrue(lines.contains("actual_target_ports=none"))
        XCTAssertTrue(lines.contains("click_to_end_ms=2000.0"))
    }
}
