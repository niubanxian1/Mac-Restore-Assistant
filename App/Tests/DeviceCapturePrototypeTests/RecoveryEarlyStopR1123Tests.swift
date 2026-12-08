import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.23：Recovery 序列「观察驱动提前停止」纯策略测试。
///
/// 只验证确定性策略与取消计划：不发送任何设备命令，不渲染 SwiftUI，
/// 不把观察到的 Recovery 说成 Restore 成功，也不声称硬件验证。
final class RecoveryEarlyStopR1123Tests: XCTestCase {

    private let targetPort = "100000763:3"
    private let otherPort = "100000763:9"
    private let clickedAt: TimeInterval = 1_000

    private func earlyStop(
        mode: ObservedDeviceMode = .recovery,
        port: String? = "100000763:3",
        targetECID: String? = nil,
        candidateECID: String? = nil,
        observedAt: TimeInterval? = nil,
        submitted: Set<Int> = [0, 1]
    ) -> Bool {
        RecoverySequencePolicy.shouldEarlyStop(
            targetPortKey: targetPort,
            targetECID: targetECID,
            candidatePortKey: port,
            candidateECID: candidateECID,
            mode: mode,
            observedAt: observedAt ?? (clickedAt + 2),
            clickedAt: clickedAt,
            alreadySubmittedIndices: submitted)
    }

    // MARK: - 既有序列常量

    func testScheduleConstantsMatchTheFiveRequestSourceSemantics() {
        XCTAssertEqual(RecoverySequencePolicy.offsets, [0, 3, 6, 9, 12])
        XCTAssertEqual(RecoverySequencePolicy.requestCount, 5)
        XCTAssertEqual(RecoverySequencePolicy.windowSeconds, 15)
    }

    // MARK: - 第 2 次重启确认后只抑制未发起的后三次

    func testSecondRebootConfirmationSuppressesOnlyUnsubmittedTail() {
        XCTAssertTrue(earlyStop(submitted: [0, 1]))

        // 第 2 次重启（零基下标 1）确认后，只允许取消第 3/4/5 次。
        XCTAssertEqual(
            RecoverySequencePolicy.remainingUnsentIndices(
                confirmedIndex: 1,
                alreadySubmittedIndices: [0, 1]),
            [2, 3, 4])
        XCTAssertEqual(
            Set(RecoverySequencePolicy.remainingUnsentIndices(
                confirmedIndex: 1,
                alreadySubmittedIndices: [0, 1]))
                .union([0, 1]),
            Set(RecoverySequencePolicy.offsets.indices),
            "已提交的下标不得出现在取消计划中")

        // 已在飞行或已提交的请求不能进入取消计划；确认点之前的下标也不返回。
        XCTAssertEqual(
            RecoverySequencePolicy.remainingUnsentIndices(
                confirmedIndex: 1,
                alreadySubmittedIndices: [0, 1, 2]),
            [3, 4])
        XCTAssertEqual(
            RecoverySequencePolicy.remainingUnsentIndices(
                confirmedIndex: 3,
                alreadySubmittedIndices: [0, 2]),
            [3, 4])

        // 确认标签与「仅仅发送了请求」明确区分。
        XCTAssertEqual(
            RecoverySequencePolicy.recoveryConfirmation(
                sentRequests: 2, earlyStop: true, matched: true),
            "确认进入 Recovery")
    }

    // MARK: - 其他端口 / 端口不匹配不停止

    func testRecoveryOnAnotherPortDoesNotStop() {
        XCTAssertFalse(earlyStop(port: otherPort, targetECID: "A", candidateECID: "A"))
        XCTAssertFalse(earlyStop(port: otherPort))
        XCTAssertFalse(earlyStop(port: nil, targetECID: "A", candidateECID: "A"))
        XCTAssertFalse(earlyStop(port: nil))
    }

    func testEmptyTargetPortKeyCannotBind() {
        XCTAssertFalse(RecoverySequencePolicy.shouldEarlyStop(
            targetPortKey: "",
            targetECID: nil,
            candidatePortKey: "",
            candidateECID: nil,
            mode: .recovery,
            observedAt: clickedAt + 1,
            clickedAt: clickedAt,
            alreadySubmittedIndices: [0]))
    }

    // MARK: - 产品名 / 时间 / ECID 证据门槛

    func testProductNameAloneCanNeverDeclareRecovery() {
        // 策略没有 product-name 参数：仅凭 "Apple Mobile Device (Recovery Mode)"
        // 这类 USB 产品字符串无法绑定目标；必须解析出与目标相等的端口键。
        XCTAssertFalse(earlyStop(port: nil, targetECID: "A", candidateECID: "A"))
        XCTAssertFalse(earlyStop(port: otherPort, targetECID: "A", candidateECID: "A"))
        XCTAssertNotEqual(
            RecoverySequencePolicy.recoveryConfirmation(
                sentRequests: 1, earlyStop: false, matched: false),
            "确认进入 Recovery")
    }

    func testObservationBeforeClickCannotDeclareRecovery() {
        XCTAssertFalse(earlyStop(observedAt: clickedAt - 0.001))
        XCTAssertTrue(earlyStop(observedAt: clickedAt),
                      "等于点击时刻属于 observedAt >= clickedAt")
    }

    func testECIDMustMatchWhenBothKnown() {
        XCTAssertFalse(earlyStop(targetECID: "A", candidateECID: "B"))
        XCTAssertTrue(earlyStop(targetECID: "A", candidateECID: "a"))
        XCTAssertTrue(earlyStop(targetECID: "abc", candidateECID: " 0xABC "))
        // 只有一侧已知或两侧都未知时，端口匹配仍可成立；身份不臆造。
        XCTAssertTrue(earlyStop(targetECID: "A", candidateECID: nil))
        XCTAssertTrue(earlyStop(targetECID: nil, candidateECID: "A"))
        XCTAssertTrue(earlyStop(targetECID: "", candidateECID: ""))
    }

    // MARK: - UNKNOWN 不触发停止、也不产生额外请求

    func testUnknownOrNonRecoveryModesNeverEarlyStop() {
        for mode: ObservedDeviceMode in [.unknown, .dfu, .connected] {
            XCTAssertFalse(earlyStop(mode: mode), "\(mode) 不得停止序列")
        }
        // 没有合格确认时，计划仍只有原始 5 个下标；不会出现重试/第 6 次请求。
        XCTAssertEqual(
            RecoverySequencePolicy.plannedIndices(alreadyStartedIndices: [0]),
            [1, 2, 3, 4])
        XCTAssertTrue(RecoverySequencePolicy.plannedIndices().allSatisfy {
            $0 >= 0 && $0 < RecoverySequencePolicy.requestCount
        })
    }

    func testNoSuccessBeforeAnyRequestIsSubmitted() {
        XCTAssertFalse(earlyStop(submitted: []),
                       "点击前就存在的 Recovery 观察不能冒认成本次序列的成功")
        XCTAssertEqual(
            RecoverySequencePolicy.recoveryConfirmation(
                sentRequests: 0, earlyStop: false, matched: true),
            "尚未发送重启请求")
    }

    // MARK: - 开始序列没有 online / ECID 门槛

    func testStartingPlanHasNoOnlineOrECIDGate() {
        XCTAssertEqual(RecoverySequencePolicy.plannedIndices(), [0, 1, 2, 3, 4])
        XCTAssertEqual(
            RecoverySequencePolicy.plannedIndices(alreadyStartedIndices: [0, 1]),
            [2, 3, 4])
        XCTAssertEqual(
            RecoverySequencePolicy.plannedIndices(alreadyStartedIndices: [0, 1, 2, 3, 4]),
            [])
        // 编译期证据：开始计划只接收「已发起下标」；函数类型里没有 online、
        // ECID、观察或 product-name 参数，因此不存在身份门槛。
        let startPlan: (Set<Int>) -> [Int] = RecoverySequencePolicy.plannedIndices
        XCTAssertEqual(startPlan([]), [0, 1, 2, 3, 4])
    }

    // MARK: - 诚实标签

    func testConfirmationLabelsDistinguishRequestsSentFromRecoveryConfirmed() {
        let confirmed = RecoverySequencePolicy.recoveryConfirmation(
            sentRequests: 2, earlyStop: true, matched: true)
        let sent = RecoverySequencePolicy.recoveryConfirmation(
            sentRequests: 2, earlyStop: false, matched: true)
        let earlyStopWithoutMatch = RecoverySequencePolicy.recoveryConfirmation(
            sentRequests: 2, earlyStop: true, matched: false)

        XCTAssertEqual(confirmed, "确认进入 Recovery")
        XCTAssertEqual(sent, "重启请求已发送")
        XCTAssertEqual(earlyStopWithoutMatch, "重启请求已发送")
        XCTAssertNotEqual(confirmed, sent)
        XCTAssertFalse(confirmed.contains("成功"))
        XCTAssertFalse(sent.contains("成功"))
    }
}
