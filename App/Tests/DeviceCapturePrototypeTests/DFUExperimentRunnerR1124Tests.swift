import XCTest
@testable import DeviceCapturePrototype
import MRAHelperProtocol
import Foundation

/// R11.24 subagent 2: no-hardware integration coverage for the independent DFU
/// experiment channel (`performDFUExperiment`) and the millisecond observation
/// logs. Every device command goes to a fake `requestHandler`; every observation
/// fact is injected as a snapshot through `applyObservationResult`. No real
/// Helper, no USB device action, no wall-clock-dependent assertion.
@MainActor
final class DFUExperimentRunnerR1124Tests: XCTestCase {
    // MARK: - Fixtures

    private let portS3 = LiveHostPort(controller: "100000813", portNumber: 1, rid: 0)
    private let portS4 = LiveHostPort(controller: "10000081e", portNumber: 2, rid: 1)
    private let locS3 = "01100000"
    private let locS4 = "02100000"
    private var batchSequence: UInt64 = 0

    @MainActor
    private final class SendRecorder {
        private(set) var actions: [HelperAction] = []
        private(set) var requestIDs: [String] = []
        private(set) var targetKeys: [String] = []

        func record(
            _ action: HelperAction,
            controller: String,
            portNumber: Int,
            requestID: String
        ) {
            actions.append(action)
            requestIDs.append(requestID)
            targetKeys.append("\(controller):\(portNumber)")
        }

        var actionNames: [String] { actions.map(\.rawValue) }
    }

    // MARK: - 1. Legacy performDFU() keeps its two sends, 1.5s plan and no 0x105

    func testArm0PerformDFUKeepsLegacyTwoSendsAnd1500msPlan() async {
        let recorder = SendRecorder()
        let model = makeModel(
            ports: [portS3],
            selected: portS3.id,
            delay: 1.5,
            handler: handler(recorder: recorder))
        inject([observed("AAA", mode: .connected, location: locS3)], into: model)

        model.performDFU()

        let log = model.lastActionLog
        guard let start = timestampText(after: "start=", in: log),
              let planned = timestampText(after: "plannedSecond=", in: log) else {
            XCTFail("missing legacy plan log: \(log)")
            return
        }
        let planMilliseconds = milliseconds(between: start, and: planned) ?? -1
        XCTAssertEqual(
            planMilliseconds, 1500, accuracy: 2,
            "Arm 0 must keep the locked 1.5s plan; got \(planMilliseconds)ms")

        await waitUntil("two legacy DFU sends", timeout: 4) {
            recorder.actions.count == 2 && !model.actionInFlight
        }
        XCTAssertEqual(recorder.actionNames, ["dfu", "dfu"])
        XCTAssertFalse(
            recorder.actionNames.contains("reboot"),
            "performDFU() must never send 0x105")
        XCTAssertTrue(
            recorder.targetKeys.allSatisfy { $0 == portS3.id },
            "the legacy sequence must stay on the frozen target port")
        XCTAssertNil(model.lastDFUExperimentTimeline,
                     "performDFU() itself must not record an experiment timeline")
    }

    // MARK: - 2. DFU after req2 still appends millisecond CONFIRMED/OBSERVATION_ENDED

    func testLateDFUAfterSecondSendWritesMillisecondConfirmedAndEndedLogs() async {
        let recorder = SendRecorder()
        let model = makeModel(
            ports: [portS3],
            selected: portS3.id,
            delay: 0.02,
            windowSeconds: 2.0,
            handler: handler(recorder: recorder))
        let baselineAt = Date()
        model.applyObservationResult(
            .success([observed("AAA", mode: .connected, location: locS3)]),
            now: baselineAt,
            batchID: nextBatchID(),
            readStartedAt: baselineAt.addingTimeInterval(-0.05),
            readCompletedAt: baselineAt)

        model.performDFU()
        await waitUntil("both legacy sends finished", timeout: 3) {
            recorder.actions.count == 2 && !model.actionInFlight
        }

        // The pending action is already cleared; only the observation watch is
        // still open, exactly the R11.24 evidence gap.
        inject([observed("AAA", mode: .dfu, location: locS3)], into: model)
        inject([observed("AAA", mode: .dfu, location: locS3)], into: model)

        let log = model.lastActionLog
        XCTAssertTrue(log.contains("DFU_CONFIRMED"),
                      "late confirmed DFU must add a DFU_CONFIRMED line")
        XCTAssertTrue(log.contains("OBSERVATION_ENDED"),
                      "late confirmed DFU must add an OBSERVATION_ENDED line")
        XCTAssertTrue(log.contains("end_reason=confirmed_this_cycle"))
        XCTAssertFalse(log.contains("click_to_confirm_ms=N/A"),
                       "click→confirm total must be a real millisecond delta")
        XCTAssertTrue(
            log.range(
                of: "\\[\\d{2}:\\d{2}:\\d{2}\\.\\d{3}\\] DFU_CONFIRMED",
                options: .regularExpression) != nil,
            "DFU_CONFIRMED must carry a millisecond timestamp")
        XCTAssertTrue(
            log.range(
                of: "\\[\\d{2}:\\d{2}:\\d{2}\\.\\d{3}\\] OBSERVATION_ENDED",
                options: .regularExpression) != nil,
            "OBSERVATION_ENDED must carry a millisecond timestamp")
        XCTAssertNil(model.lastDFUExperimentTimeline)
    }

    // MARK: - 2b. A mid-sequence snapshot is not a terminal observation

    func testMidSequenceSnapshotDoesNotFakeObservationEndedLog() async {
        let recorder = SendRecorder()
        let model = makeModel(
            ports: [portS3],
            selected: portS3.id,
            delay: 0.25,
            windowSeconds: 2.0,
            handler: handler(recorder: recorder))
        inject([observed("AAA", mode: .connected, location: locS3)], into: model)

        model.performDFU()
        await waitUntil("first legacy send dispatched", timeout: 2) {
            recorder.actions.count >= 1
        }
        // Observation loop tick while the two-send sequence is still in flight:
        // the watch has no dispatch records yet, so its evaluation is UNKNOWN.
        inject([observed("AAA", mode: .connected, location: locS3)], into: model)
        XCTAssertFalse(
            model.lastActionLog.contains("OBSERVATION_ENDED"),
            "an in-flight snapshot must not log a terminal OBSERVATION_ENDED")
        XCTAssertFalse(model.lastActionLog.contains("DFU_CONFIRMED"))

        await waitUntil("legacy sequence finished", timeout: 3) {
            recorder.actions.count == 2 && !model.actionInFlight
        }
        inject([observed("AAA", mode: .dfu, location: locS3)], into: model)
        inject([observed("AAA", mode: .dfu, location: locS3)], into: model)
        XCTAssertTrue(model.lastActionLog.contains("DFU_CONFIRMED"))
        XCTAssertTrue(model.lastActionLog.contains("OBSERVATION_ENDED"))
    }

    // MARK: - 2c. Direct pending-action observation writes a millisecond line once

    func testDirectPendingActionObservationWritesMillisecondConfirmedOnce() async {
        let recorder = SendRecorder()
        let model = makeModel(
            ports: [portS3],
            selected: portS3.id,
            delay: 0.25,
            windowSeconds: 2.0,
            handler: handler(recorder: recorder))
        inject([observed("AAA", mode: .connected, location: locS3)], into: model)

        model.performDFU()
        await waitUntil("first legacy send dispatched", timeout: 2) {
            recorder.actions.count >= 1
        }
        // pendingAction is still set: the direct resolution path must log the
        // millisecond DFU_CONFIRMED line.
        inject([observed("AAA", mode: .dfu, location: locS3)], into: model)

        let immediateLog = model.lastActionLog
        XCTAssertTrue(
            immediateLog.range(
                of: "\\[\\d{2}:\\d{2}:\\d{2}\\.\\d{3}\\] observed DFU on",
                options: .regularExpression) != nil,
            "the observed-DFU line must carry a millisecond timestamp")
        XCTAssertTrue(
            immediateLog.range(
                of: "\\[\\d{2}:\\d{2}:\\d{2}\\.\\d{3}\\] DFU_CONFIRMED",
                options: .regularExpression) != nil)
        XCTAssertTrue(
            immediateLog.contains(
                "reason=observed DFU on the pending-action target port"))

        await waitUntil("legacy sequence finished", timeout: 3) {
            recorder.actions.count == 2 && !model.actionInFlight
        }
        inject([observed("AAA", mode: .dfu, location: locS3)], into: model)
        inject([observed("AAA", mode: .dfu, location: locS3)], into: model)
        let confirmedLines = model.lastActionLog
            .split(separator: "\n")
            .filter { $0.contains("DFU_CONFIRMED operation=") }
        XCTAssertEqual(confirmedLines.count, 1,
                       "one watch operation must log DFU_CONFIRMED at most once")
    }

    // MARK: - 3. Arm 1 early stop: only one 0x106, never 0x105

    func testArm1EarlyStopSendsOnlyOneTimingShotAndNoReboot() async throws {
        let recorder = SendRecorder()
        let model = makeModel(
            ports: [portS3],
            selected: portS3.id,
            config: config(interShot: 0.15, reconnectTimeout: 1.0, ceiling: 1.0),
            handler: handler(recorder: recorder))
        inject([observed("AAA", mode: .connected, location: locS3)], into: model)

        var injectedDFU = false
        let timelineOption = await awaitExperiment(
            on: model,
            arm: .arm1Timing2300ms,
            drive: { tick in
                if tick == 1, !injectedDFU {
                    injectedDFU = true
                    self.inject(
                        [self.observed("AAA", mode: .dfu, location: self.locS3)],
                        into: model)
                }
            })
        let timeline = try XCTUnwrap(timelineOption)

        XCTAssertEqual(recorder.actionNames, ["dfu"],
                       "early stop must suppress the second 0x106")
        XCTAssertFalse(recorder.actionNames.contains("reboot"),
                       "Arm 1 must never send 0x105")
        XCTAssertEqual(timeline.outcome, .confirmed)
        XCTAssertEqual(timeline.sendStop, .earlyStopConfirmed)
        XCTAssertEqual(timeline.observationEnd, .confirmedThisCycle)
        XCTAssertNil(timeline.secondShotAt)
        XCTAssertTrue(model.lastActionLog.contains("inter_shot_ms=N/A"))
        XCTAssertTrue(
            model.lastActionLog.contains("actual_target_ports=\(portS3.id)"))
        XCTAssertTrue(
            model.lastActionLog.contains("arm=arm1Timing2300ms"))
    }

    // MARK: - 4. Arm 1 two shots with the configured inter-shot interval

    func testArm1SendsTwoTimingShotsWithConfiguredInterval() async throws {
        let recorder = SendRecorder()
        let model = makeModel(
            ports: [portS3],
            selected: portS3.id,
            config: config(interShot: 0.12, reconnectTimeout: 1.0, ceiling: 0.5),
            handler: handler(recorder: recorder))
        inject([observed("AAA", mode: .connected, location: locS3)], into: model)

        let timelineOption = await awaitExperiment(
            on: model, arm: .arm1Timing2300ms)
        let timeline = try XCTUnwrap(timelineOption)

        XCTAssertEqual(recorder.actionNames, ["dfu", "dfu"])
        XCTAssertEqual(Set(recorder.requestIDs).count, 2,
                       "every 0x106 must use an independent requestID")
        XCTAssertEqual(timeline.sendStop, .secondShotSent)
        XCTAssertEqual(timeline.observationEnd, .observationCeiling)
        guard let firstShot = timeline.firstShotAt,
              let secondShot = timeline.secondShotAt else {
            XCTFail("two-shot timeline is missing dispatch times")
            return
        }
        let gap = (secondShot - firstShot) * 1000
        XCTAssertGreaterThanOrEqual(
            gap, 110,
            "the caller-side guard must never compress the configured interval")
        XCTAssertLessThanOrEqual(gap, 400)

        // Locked production defaults stay untouched by the test override.
        XCTAssertEqual(
            DFUExperimentConfig.default.interShotSeconds(for: .arm1Timing2300ms),
            2.3)
        XCTAssertEqual(DFUExperimentConfig.default.arm2ReconnectTimeoutSeconds, 8.0)
        XCTAssertEqual(
            DFUExperimentConfig.default.sharedObservationCeilingSeconds, 15.0)
    }

    // MARK: - 5. Arm 2 normal: one 0x105, reconnect, then at most two 0x106

    func testArm2NormalReconnectSendsOneRebootThenTwoIndependentTimingShots() async throws {
        let recorder = SendRecorder()
        let model = makeModel(
            ports: [portS3],
            selected: portS3.id,
            config: config(interShot: 0.05, reconnectTimeout: 0.8, ceiling: 0.6),
            handler: handler(recorder: recorder))
        inject([observed("AAA", mode: .connected, location: locS3)], into: model)

        var sawWaitTitle = false
        let timelineOption = await awaitExperiment(
            on: model,
            arm: .arm2PathARebootThenDFU,
            authorized: true,
            drive: { tick in
                if tick == 1 {
                    sawWaitTitle = self.isReconnectWaitTitle(model.feedback.title)
                    self.inject([], into: model) // disconnect
                } else if tick == 2 {
                    // A passive observation batch during the disconnect window
                    // must not overwrite the 等待 <port> 重连 status.
                    sawWaitTitle = sawWaitTitle
                        && self.isReconnectWaitTitle(model.feedback.title)
                    self.inject(
                        [self.observed("AAA", mode: .connected,
                                       location: self.locS3)],
                        into: model) // same-port reconnect
                }
            })
        let timeline = try XCTUnwrap(timelineOption)

        XCTAssertTrue(
            sawWaitTitle,
            "the disconnect window must display 等待 <port> 重连; title was \(model.feedback.title)")
        XCTAssertEqual(recorder.actionNames, ["reboot", "dfu", "dfu"])
        XCTAssertEqual(recorder.actionNames.filter { $0 == "reboot" }.count, 1,
                       "Arm 2 must send exactly one 0x105")
        XCTAssertEqual(Set(recorder.requestIDs).count, 3,
                       "each command must use an independent requestID")
        XCTAssertEqual(recorder.targetKeys, [portS3.id, portS3.id, portS3.id])
        XCTAssertNotNil(timeline.rebootRequestedAt)
        XCTAssertNotNil(timeline.reconnectObservedAt)
        XCTAssertNotNil(timeline.readyAt)
        guard let readyAt = timeline.readyAt,
              let firstShot = timeline.firstShotAt,
              let secondShot = timeline.secondShotAt else {
            XCTFail("Arm 2 timeline is missing reconnect/shot times")
            return
        }
        XCTAssertGreaterThanOrEqual(firstShot, readyAt,
                                    "0x106 must start only after ready")
        XCTAssertGreaterThanOrEqual(secondShot, firstShot)
        XCTAssertEqual(timeline.sendStop, .secondShotSent)
        XCTAssertTrue(model.lastActionLog.contains("arm2_reboot_to_reconnect_ms="))
        XCTAssertFalse(model.lastActionLog.contains("arm2_reboot_to_reconnect_ms=N/A"))
        XCTAssertTrue(model.lastActionLog.contains("actual_target_ports=\(portS3.id)"))
    }

    // MARK: - 6. Arm 2 reconnect timeout: zero 0x106

    func testArm2ReconnectTimeoutEndsRoundWithoutAnyTimingShot() async throws {
        let recorder = SendRecorder()
        let model = makeModel(
            ports: [portS3],
            selected: portS3.id,
            config: config(interShot: 0.05, reconnectTimeout: 0.08, ceiling: 1.0),
            handler: handler(recorder: recorder))
        inject([observed("AAA", mode: .connected, location: locS3)], into: model)

        let timelineOption = await awaitExperiment(
            on: model, arm: .arm2PathARebootThenDFU, authorized: true)
        let timeline = try XCTUnwrap(timelineOption)

        XCTAssertEqual(recorder.actionNames, ["reboot"],
                       "8.0s reconnect timeout must never send 0x106")
        XCTAssertEqual(timeline.sendStop, .reconnectTimeout)
        XCTAssertEqual(timeline.observationEnd, .reconnectTimeout)
        XCTAssertNil(timeline.firstShotAt)
        XCTAssertEqual(timeline.actualTargetPorts, [portS3.id],
                       "the single 0x105 was really sent to the frozen target port")
        XCTAssertEqual(recorder.actionNames.filter { $0 == "dfu" }.count, 0)
        XCTAssertTrue(model.lastActionLog.contains("arm2_reboot_to_reconnect_ms=N/A"))
    }

    // MARK: - 7. Arm 2 device swap during the disconnect window: zero 0x106

    func testArm2SwapSuspectedDuringDisconnectSendsNoTimingShot() async throws {
        let recorder = SendRecorder()
        let model = makeModel(
            ports: [portS3],
            selected: portS3.id,
            config: config(interShot: 0.05, reconnectTimeout: 0.8, ceiling: 1.0),
            handler: handler(recorder: recorder))
        inject([observed("AAA", mode: .connected, location: locS3)], into: model)

        let timelineOption = await awaitExperiment(
            on: model,
            arm: .arm2PathARebootThenDFU,
            authorized: true,
            drive: { tick in
                if tick == 1 {
                    self.inject([], into: model) // disconnect
                } else if tick == 2 {
                    self.inject(
                        [self.observed("BBB", mode: .connected,
                                       location: self.locS3)],
                        into: model) // a different machine on the same port
                }
            })
        let timeline = try XCTUnwrap(timelineOption)

        XCTAssertEqual(recorder.actionNames, ["reboot"],
                       "a suspected swap must never send 0x106")
        XCTAssertEqual(timeline.sendStop, .swapSuspected)
        XCTAssertEqual(timeline.observationEnd, .swapSuspected)
        XCTAssertNil(timeline.firstShotAt)
        XCTAssertEqual(timeline.actualTargetPorts, [portS3.id])
        XCTAssertEqual(recorder.actionNames.filter { $0 == "dfu" }.count, 0)
    }

    // MARK: - 8. Arm 2 unclear ownership after reconnect: zero 0x106

    func testArm2OwnershipUnclearAfterReconnectSendsNoTimingShot() async throws {
        let recorder = SendRecorder()
        let model = makeModel(
            ports: [portS3],
            selected: portS3.id,
            config: config(interShot: 0.05, reconnectTimeout: 0.8, ceiling: 1.0),
            handler: handler(recorder: recorder))
        inject([observed("AAA", mode: .connected, location: locS3)], into: model)

        let timelineOption = await awaitExperiment(
            on: model,
            arm: .arm2PathARebootThenDFU,
            authorized: true,
            drive: { tick in
                if tick == 1 {
                    self.inject([], into: model) // disconnect
                } else if tick == 2 {
                    self.inject(
                        [self.observed(nil, mode: .connected,
                                       location: self.locS3,
                                       registryID: "REG-1")],
                        into: model) // same port, no provable identity
                }
            })
        let timeline = try XCTUnwrap(timelineOption)

        XCTAssertEqual(recorder.actionNames, ["reboot"],
                       "unclear ownership must never send 0x106")
        XCTAssertEqual(timeline.sendStop, .ownershipUnclear)
        XCTAssertEqual(timeline.observationEnd, .ownershipUnclear)
        XCTAssertNil(timeline.firstShotAt)
        XCTAssertEqual(timeline.actualTargetPorts, [portS3.id])
        XCTAssertEqual(recorder.actionNames.filter { $0 == "dfu" }.count, 0)
    }

    // MARK: - 9. Arm 2 without explicit authorization: nothing is sent

    func testArm2RequiresExplicitAuthorizationBeforeAnySend() {
        let recorder = SendRecorder()
        let model = makeModel(
            ports: [portS3],
            selected: portS3.id,
            handler: handler(recorder: recorder))

        model.performDFUExperiment(arm: .arm2PathARebootThenDFU)

        XCTAssertTrue(recorder.actions.isEmpty,
                      "Arm 2 must send nothing without explicit authorization")
        XCTAssertTrue(
            model.lastActionLog.contains("explicit-authorization-required"))
        XCTAssertFalse(model.actionInFlight)
        XCTAssertNil(model.lastDFUExperimentTimeline)
    }

    // MARK: - 10. Arm 0 experiment channel records a timeline, sends unchanged

    func testArm0ExperimentChannelRecordsTimelineWithoutChangingLegacySends() async throws {
        let recorder = SendRecorder()
        let model = makeModel(
            ports: [portS3],
            selected: portS3.id,
            delay: 0.02,
            windowSeconds: 0.25,
            handler: handler(recorder: recorder))
        inject([observed("AAA", mode: .connected, location: locS3)], into: model)

        let timelineOption = await awaitExperiment(
            on: model, arm: .arm0Baseline, timeout: 4)
        let timeline = try XCTUnwrap(timelineOption)

        XCTAssertEqual(recorder.actionNames, ["dfu", "dfu"],
                       "Arm 0 experiment recording must reuse the legacy sends")
        XCTAssertEqual(timeline.arm, .arm0Baseline)
        XCTAssertEqual(timeline.actualTargetPorts, [portS3.id])
        XCTAssertEqual(timeline.sendStop, .secondShotSent)
        XCTAssertEqual(timeline.observationEnd, .observationCeiling)
        XCTAssertTrue(model.lastActionLog.contains("DFU_EXPERIMENT_SUMMARY"))
        XCTAssertTrue(
            model.lastActionLog.contains("actual_target_ports=\(portS3.id)"))
    }

    // MARK: - 11. S4 already in DFU while S3 is clicked: no S3 success, no S4 send

    func testArm1IgnoresPreExistingS4DFUAndNeverSendsToS4() async throws {
        let recorder = SendRecorder()
        let model = makeModel(
            ports: [portS3, portS4],
            selected: portS3.id,
            config: config(interShot: 0.05, reconnectTimeout: 1.0, ceiling: 0.35),
            handler: handler(recorder: recorder))
        inject(
            [observed("AAA", mode: .connected, location: locS3),
             observed("BBB", mode: .dfu, location: locS4)],
            into: model)

        var sawSuccessFeedback = false
        let timelineOption = await awaitExperiment(
            on: model,
            arm: .arm1Timing2300ms,
            drive: { tick in
                if model.feedback.tone == .success {
                    sawSuccessFeedback = true
                }
                if tick == 1 {
                    // Passive re-read still shows the neighbour S4 in DFU.
                    self.inject(
                        [self.observed("BBB", mode: .dfu,
                                       location: self.locS4)],
                        into: model)
                }
            })
        let timeline = try XCTUnwrap(timelineOption)

        XCTAssertFalse(
            sawSuccessFeedback,
            "S4's pre-existing DFU must never light up S3 as a success")
        XCTAssertEqual(
            recorder.targetKeys.filter { $0 == portS4.id }.count, 0,
            "no command may ever be sent to S4")
        XCTAssertTrue(recorder.targetKeys.allSatisfy { $0 == portS3.id })
        XCTAssertEqual(recorder.actionNames.filter { $0 == "dfu" }.count, 2)
        XCTAssertEqual(timeline.outcome, .undetermined)
        XCTAssertEqual(timeline.actualTargetPorts, [portS3.id])
        XCTAssertTrue(
            model.lastActionLog.contains("actual_target_ports=\(portS3.id)"))
        XCTAssertFalse(model.lastActionLog.contains("已确认进入 DFU"))
        XCTAssertNotEqual(model.feedback.tone, .success)

        // Policy-level guard as well: a DFU record on another port can never
        // confirm the frozen target.
        let policyBaseline = DFUExperimentBaseline(
            takenAt: 0,
            targetPortKey: portS3.id,
            targetWasAlreadyDFU: false,
            targetECID: "AAA",
            knownDFUIdentityKeys: ["ecid:BBB"])
        let foreignObservation = DFUExperimentObservation(
            portKey: portS4.id,
            mode: .dfu,
            ecid: "BBB",
            registryID: nil,
            productID: nil,
            firstReadAt: 10,
            readStartedAt: 10,
            readCompletedAt: 10.1)
        let foreignEvaluation = DFUExperimentPolicy.evaluate(
            observation: foreignObservation,
            attachment: DFUExperimentAttachment(
                targetPortKey: portS3.id, targetECID: "AAA", targetRID: 0),
            baseline: policyBaseline)
        XCTAssertEqual(foreignEvaluation.attribution, .otherPort)
        XCTAssertEqual(foreignEvaluation.outcome, .undetermined)
    }

    // MARK: - Fixtures: calibration / model / observations

    private func calibrationEntries() -> [PortCalibrationEntry] {
        [
            PortCalibrationEntry(
                physicalPort: "left2", location: locS3, label: "左侧下方",
                rid: "0", side: "左侧",
                controller: portS3.controller, portNumber: portS3.portNumber),
            PortCalibrationEntry(
                physicalPort: "right1", location: locS4, label: "右侧",
                rid: "1", side: "右侧",
                controller: portS4.controller, portNumber: portS4.portNumber),
        ]
    }

    private func config(
        interShot: TimeInterval,
        reconnectTimeout: TimeInterval,
        ceiling: TimeInterval
    ) -> DFUExperimentConfig {
        DFUExperimentConfig(
            arm0InterShotSeconds: 1.5,
            arm1InterShotSeconds: interShot,
            arm2ReconnectTimeoutSeconds: reconnectTimeout,
            sharedObservationCeilingSeconds: ceiling)
    }

    private func makeModel(
        ports: [LiveHostPort],
        selected: String,
        config: DFUExperimentConfig = .default,
        tick: TimeInterval = 0.002,
        timeout: TimeInterval = 5,
        delay: TimeInterval = 0.02,
        windowSeconds: TimeInterval = 15,
        // R11.28: pin the non-guided profile. The new shipped default sends a
        // real 0x105 first; THIS suite locks the legacy two-`dfu` rhythm and
        // the "performDFU() never sends 0x105" contract for a pinned profile.
        profile: DFUTimingProfile = .smartEarlyStop2300ms,
        handler: @escaping DeviceControlModel.HelperRequestHandler
    ) -> DeviceControlModel {
        let document = CalibrationDocument(
            models: [],
            ports: calibrationEntries(),
            selectedPort: selected)
        let store = CalibrationStore(
            testingDocument: document,
            hostModel: "TestHost",
            builtInLayout: nil)
        let model = DeviceControlModel(
            calibration: store,
            livePorts: ports,
            helperAvailable: true,
            sendTimeout: timeout,
            sequenceDelaySeconds: delay,
            persistPortSelection: false,
            startLiveWork: false,
            requestHandler: handler)
        model.applyDFUTimingProfile(profile)
        model.lastActionLog = ""
        model.dfuExperimentConfig = config
        model.dfuExperimentTickSeconds = tick
        model.dfuObservationWindowSeconds = windowSeconds
        // R11.29: hermetic click-time baseline; no real ioreg in unit tests.
        model.installOfflineDFUWindowBaseline()
        return model
    }

    private func handler(
        recorder: SendRecorder,
        ok: Bool = true,
        truth: String = "REQUEST_SENT"
    ) -> DeviceControlModel.HelperRequestHandler {
        { action, controller, portNumber, _, requestID in
            recorder.record(
                action,
                controller: controller,
                portNumber: portNumber,
                requestID: requestID)
            return HelperResponse(
                requestID: requestID,
                ok: ok,
                dispatchTruth: truth,
                exitCode: ok ? 0 : 1,
                reason: ok ? "REQUEST_SENT" : "BACKEND_FAILED")
        }
    }

    private func isReconnectWaitTitle(_ title: String) -> Bool {
        title.contains("等待")
            && title.contains("重连")
            && title.contains("左侧下方")
    }

    private func observed(
        _ ecid: String?,
        mode: ObservedDeviceMode,
        location: String,
        registryID: String? = nil
    ) -> ObservedDevice {
        let product: String
        switch mode {
        case .dfu: product = "Apple Mobile Device (DFU Mode)"
        case .recovery: product = "Apple Mobile Device (Recovery Mode)"
        case .connected: product = "Mac"
        case .unknown: product = "Apple Mobile Device"
        }
        return ObservedDevice(
            id: "obs:\(ecid ?? "none"):\(mode.rawValue):\(location)",
            ecid: ecid,
            mode: mode,
            locationID: location,
            product: product,
            serial: ecid.map { "ECID:\($0)" } ?? "TESTSERIAL",
            registryID: registryID)
    }

    private func inject(
        _ devices: [ObservedDevice],
        into model: DeviceControlModel
    ) {
        let now = Date()
        model.applyObservationResult(
            .success(devices),
            now: now,
            batchID: nextBatchID(),
            readStartedAt: now.addingTimeInterval(-0.002),
            readCompletedAt: now)
    }

    private func nextBatchID() -> UInt64 {
        batchSequence &+= 1
        return batchSequence
    }

    // MARK: - Async helpers

    private func awaitExperiment(
        on model: DeviceControlModel,
        arm: DFUExperimentArm,
        authorized: Bool = false,
        timeout: TimeInterval = 5,
        drive: ((Int) -> Void)? = nil
    ) async -> DFUExperimentTimeline? {
        var completed: DFUExperimentTimeline?
        let expectation = expectation(
            description: "dfu experiment round completed: \(arm.rawValue)")
        expectation.assertForOverFulfill = true
        model.dfuExperimentCompletionProbe = { timeline in
            completed = timeline
            expectation.fulfill()
        }
        if let drive {
            model.dfuExperimentTickProbe = { tick in drive(tick) }
        }
        model.performDFUExperiment(
            arm: arm, explicitlyAuthorized: authorized)
        await fulfillment(of: [expectation], timeout: timeout)
        return completed
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 3,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("timed out waiting for: \(description)")
                return
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func timestampText(after marker: String, in text: String) -> String? {
        guard let range = text.range(of: marker) else { return nil }
        let tail = text[range.upperBound...]
        guard tail.count >= 12 else { return nil }
        return String(tail.prefix(12))
    }

    private func milliseconds(between start: String, and end: String) -> Double? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        guard let startDate = formatter.date(from: "2000-01-01 " + start),
              let endDate = formatter.date(from: "2000-01-01 " + end) else {
            return nil
        }
        return endDate.timeIntervalSince(startDate) * 1000
    }
}
