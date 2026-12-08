import XCTest
@testable import DeviceCapturePrototype
import MRAHelperProtocol
import Foundation

/// Records dispatched request IDs in order without a shared mutable capture.
private actor ShotRecorder {
    private(set) var requestIDs: [String] = []

    func record(_ requestID: String) {
        requestIDs.append(requestID)
    }

    func snapshot() -> [String] { requestIDs }
}

private func makeOKResponse(_ requestID: String) -> HelperResponse {
    HelperResponse(requestID: requestID, ok: true,
                   dispatchTruth: "REQUEST_SENT", exitCode: 0, reason: "")
}

/// Counts how often the passive early-stop probe was polled inside the window.
private actor ProbeCounter {
    private(set) var calls = 0

    func bump() -> Int {
        calls += 1
        return calls
    }

    func snapshot() -> Int { calls }
}

/// R11.26: three selectable DFU timing profiles (default smart early-stop 2.3s).
///
/// The tests pin the four hard boundaries the handoff prompt locks down:
/// 1. every profile keeps the frozen two-shot `0x106` maximum and the shared
///    15.0 s passive observation ceiling;
/// 2. a DFU confirmation inside the waiting window stops the sequence before
///    the second shot (exactly one send, `EARLY_STOP_CONFIRMED`);
/// 3. an expired window without a confirmation sends the second shot at the
///    profile boundary and never a third one;
/// 4. DFU on another port, and a probe before any dispatch, never stop it.
final class DFUTimingProfileR1126Tests: XCTestCase {
    // MARK: - Fixtures

    private let target = DFUSequenceTarget(controller: "100000813", portNumber: 1, rid: 0)

    // MARK: - 1. Three profiles: defaults, intervals, frozen limits

    func testThreeProfilesDefaultsAndFrozenLimits() {
        XCTAssertEqual(DFUTimingProfile.allCases.count, 4,
                       "R11.27 adds the empirical reboot-guided profile to the R11.26 three")
        // R11.28: M2 Air 5/5 (G1-G5, external 0x1227 evidence; G3's App-side
        // millisecond log is missing) plus R11.27's M4 Air 5/5 promoted the
        // reboot-guided profile to the shipped default.
        XCTAssertEqual(DFUTimingProfile.default, .rebootGuided4000ms,
                       "the default profile must be the reboot-guided 4.0s profile")

        // The raw values are persisted in UserDefaults and in evidence logs.
        XCTAssertEqual(DFUTimingProfile.smartEarlyStop2300ms.rawValue,
                       "smartEarlyStop2300ms")
        XCTAssertEqual(DFUTimingProfile.classicDualShot1500ms.rawValue,
                       "classicDualShot1500ms")
        XCTAssertEqual(DFUTimingProfile.slowLink3500ms.rawValue,
                       "slowLink3500ms")

        XCTAssertEqual(DFUTimingProfile.smartEarlyStop2300ms.interShotSeconds,
                       2.3, accuracy: 0.0001)
        XCTAssertEqual(DFUTimingProfile.classicDualShot1500ms.interShotSeconds,
                       1.5, accuracy: 0.0001)
        XCTAssertEqual(DFUTimingProfile.slowLink3500ms.interShotSeconds,
                       3.5, accuracy: 0.0001)

        for profile in DFUTimingProfile.allCases {
            XCTAssertEqual(profile.maxShotCount, 2,
                           "no profile may exceed the frozen two-shot maximum")
            XCTAssertEqual(profile.observationCeilingSeconds, 15.0,
                           "all profiles share the 15.0s passive observation ceiling")
            XCTAssertFalse(profile.title.isEmpty)
            XCTAssertFalse(profile.detail.isEmpty)
        }

        // Unknown or missing persisted values fall back to the default, never to
        // an arbitrary timing or to "no window".
        XCTAssertEqual(DFUTimingProfile.fromStoredValue(nil), .rebootGuided4000ms)
        XCTAssertEqual(DFUTimingProfile.fromStoredValue(""), .rebootGuided4000ms)
        XCTAssertEqual(DFUTimingProfile.fromStoredValue("garbage"),
                       .rebootGuided4000ms)
        XCTAssertEqual(DFUTimingProfile.fromStoredValue("slowLink3500ms"),
                       .slowLink3500ms)
    }

    func testProfileRoundTripsThroughCodable() throws {
        for profile in DFUTimingProfile.allCases {
            let data = try JSONEncoder().encode(profile)
            let decoded = try JSONDecoder().decode(DFUTimingProfile.self, from: data)
            XCTAssertEqual(decoded, profile)
        }
    }

    // MARK: - 2. Persistence in the workbench appearance store

    @MainActor
    func testProfilePersistsAndLegacySnapshotDefaultsToSmart() throws {
        let suiteName = "mra.r1126.timing.\(UUID().uuidString)"
        guard let suite = UserDefaults(suiteName: suiteName) else {
            XCTFail("could not create isolated UserDefaults suite")
            return
        }
        defer { suite.removePersistentDomain(forName: suiteName) }
        let key = WorkbenchAppearancePreferences.storageKey

        let fresh = WorkbenchAppearancePreferences(
            defaults: suite, storageKey: key, environment: [:])
        XCTAssertEqual(fresh.dfuTimingProfile, .rebootGuided4000ms,
                       "a fresh install must default to the reboot-guided profile")

        fresh.dfuTimingProfile = .slowLink3500ms
        let reloaded = WorkbenchAppearancePreferences(
            defaults: suite, storageKey: key, environment: [:])
        XCTAssertEqual(reloaded.dfuTimingProfile, .slowLink3500ms,
                       "the selected profile must persist across launches")

        reloaded.resetToDefaults()
        XCTAssertEqual(reloaded.dfuTimingProfile, .rebootGuided4000ms,
                       "restoring defaults must restore the recommended profile")

        // A legacy v1 snapshot that predates the timing field must still decode
        // and fall back to the recommended profile instead of failing to load.
        let legacy = """
        {"schemaVersion":1,"visualStyle":"precision","appearanceMode":"system",\
        "preset":"balanced","glassStrength":0.46,"edgeGlowStrength":0.16,\
        "floatingDepth":0.3,"motionStrength":0.46,"ambientBreathingEnabled":false,\
        "particlesEnabled":false,"parallaxEnabled":true,"advanced3DEnabled":false}
        """
        suite.set(Data(legacy.utf8), forKey: key)
        let legacyPrefs = WorkbenchAppearancePreferences(
            defaults: suite, storageKey: key, environment: [:])
        XCTAssertEqual(legacyPrefs.dfuTimingProfile, .rebootGuided4000ms)
        XCTAssertEqual(legacyPrefs.visualStyle, .precision,
                       "a legacy snapshot must still load its existing fields")
    }

    // MARK: - 3. DFU inside the 2.3s window stops before the second shot

    func testSmartProfileEarlyStopsWithinWindowWithASingleShot() async {
        let recorder = ShotRecorder()
        let startedAt = Date()
        let runner = DFUSequenceRunner(
            delaySeconds: DFUTimingProfile.smartEarlyStop2300ms.interShotSeconds
        ) { requestID, _ in
            await recorder.record(requestID)
            return makeOKResponse(requestID)
        }
        // The simulated passive watch confirms the target port at ~1.6s: inside
        // the 2.3s window, before the planned second shot.
        let result = await runner.run(
            sequenceID: "seq-smart",
            target: target,
            startedAt: startedAt,
            profile: .smartEarlyStop2300ms,
            earlyStop: { Date().timeIntervalSince(startedAt) >= 1.6 })

        let dispatched = await recorder.snapshot()
        XCTAssertEqual(dispatched, ["seq-smart-1"],
                       "a confirmed in-window DFU must suppress the second shot")
        XCTAssertTrue(result.first.attempted)
        XCTAssertFalse(result.second.attempted)
        XCTAssertEqual(result.second.response.reason, "SEND_CANCELLED")
        XCTAssertEqual(result.second.response.dispatchTruth, "NOT_DISPATCHED")
        XCTAssertNil(result.second.response.exitCode)

        XCTAssertEqual(result.timing.profile, .smartEarlyStop2300ms)
        XCTAssertEqual(result.timing.shotsSent, 1)
        XCTAssertEqual(result.timing.sendStop, .earlyStopConfirmed)
        XCTAssertNil(result.timing.interShotMs,
                     "a single-shot early stop has no inter-shot interval")
        let confirmMilliseconds = try? XCTUnwrap(result.timing.clickToConfirmMs)
        XCTAssertEqual(
            confirmMilliseconds ?? -1, 1600, accuracy: 400,
            "click→confirm must be close to the observed 1.6s transition")
        let firstShotMilliseconds = try? XCTUnwrap(result.timing.clickToFirstShotMs)
        XCTAssertLessThan(firstShotMilliseconds ?? 999, 500,
                          "the first shot must leave the click promptly")
    }

    // MARK: - 4. Window expires without DFU: the second shot goes at the boundary

    func testSmartProfileSendsSecondShotWhenWindowExpiresWithoutDFU() async {
        let recorder = ShotRecorder()
        let counter = ProbeCounter()
        let runner = DFUSequenceRunner(
            delaySeconds: DFUTimingProfile.smartEarlyStop2300ms.interShotSeconds
        ) { requestID, _ in
            await recorder.record(requestID)
            return makeOKResponse(requestID)
        }
        // A powered-off / unresponsive target: the passive probe never confirms.
        let result = await runner.run(
            sequenceID: "seq-miss",
            target: target,
            profile: .smartEarlyStop2300ms,
            earlyStop: { _ = await counter.bump(); return false })

        let dispatched = await recorder.snapshot()
        XCTAssertEqual(dispatched, ["seq-miss-1", "seq-miss-2"],
                       "an unconfirmed window must still send the second shot")
        XCTAssertEqual(result.timing.shotsSent, 2)
        XCTAssertEqual(result.timing.sendStop, .secondShotSent)
        XCTAssertNil(result.timing.clickToConfirmMs,
                     "an unconfirmed round must not report a confirmation time")
        let interval = try? XCTUnwrap(result.timing.interShotMs)
        XCTAssertGreaterThan(interval ?? 0, 2_150,
                             "the second shot must not leave before the 2.3s boundary")
        XCTAssertLessThan(interval ?? 0, 3_200,
                          "the second shot must leave promptly at the boundary")

        // Continuous passive monitoring, not a single boundary poll.
        let probes = await counter.snapshot()
        XCTAssertGreaterThan(probes, 8,
                             "the window must be monitored continuously (~120ms cadence)")
    }

    // MARK: - 5. DFU on another port never stops the sequence

    func testOtherPortDFUDoesNotSuppressTheSecondShot() async {
        let otherPortKey = "100000760:3"
        let decision = DFUEarlyStopPolicy.decision(
            candidate: DFUEarlyStopPolicy.Candidate(
                portKey: otherPortKey,
                mode: .dfu,
                ecid: nil,
                productID: nil,
                readStartedAt: 2,
                readCompletedAt: 2.2),
            target: DFUEarlyStopPolicy.Target(
                portKey: "100000813:1", ecid: nil, clickedAt: 1),
            evaluation: DFUEvaluation(
                result: .confirmed,
                scope: .portTransition,
                reason: "fixture: another port is in DFU",
                evidencePort: otherPortKey,
                evidenceTime: 2.2,
                baselineAge: 0.2,
                currentTargetState: .dfu))
        XCTAssertFalse(decision.shouldStop,
                       "another port's DFU is never evidence for the frozen target")

        let recorder = ShotRecorder()
        let runner = DFUSequenceRunner(delaySeconds: 0.4) { requestID, _ in
            await recorder.record(requestID)
            return makeOKResponse(requestID)
        }
        let result = await runner.run(
            sequenceID: "seq-other",
            target: target,
            profile: .classicDualShot1500ms,
            earlyStop: { decision.shouldStop })

        let dispatched = await recorder.snapshot()
        XCTAssertEqual(dispatched, ["seq-other-1", "seq-other-2"])
        XCTAssertEqual(result.timing.sendStop, .secondShotSent)
        XCTAssertEqual(result.timing.profile, .classicDualShot1500ms)
    }

    // MARK: - 6. A probe before any dispatch can never stop the sequence

    func testProbeBeforeAnyDispatchCannotStopTheSequence() async {
        // The model's probe is fail-closed by construction: the observation watch
        // is recreated per operation and starts at OUTCOME_UNKNOWN, so the policy
        // below (which is the real production rule) refuses to stop here.
        let policyKey = "100000813:1"
        let decision = DFUEarlyStopPolicy.decision(
            candidate: DFUEarlyStopPolicy.Candidate(
                portKey: policyKey,
                mode: .dfu,
                ecid: nil,
                productID: nil,
                readStartedAt: 1.0,
                readCompletedAt: 1.2),
            target: DFUEarlyStopPolicy.Target(
                portKey: policyKey, ecid: nil, clickedAt: 0.5),
            evaluation: DFUEvaluation.unknown("no command dispatch recorded"))
        XCTAssertFalse(decision.shouldStop,
                       "no dispatch record ⇒ UNKNOWN ⇒ the second shot still goes")

        let recorder = ShotRecorder()
        let runner = DFUSequenceRunner(delaySeconds: 0.25) { requestID, _ in
            await recorder.record(requestID)
            return makeOKResponse(requestID)
        }
        let result = await runner.run(
            sequenceID: "seq-pre",
            target: target,
            earlyStop: { decision.shouldStop })
        let dispatched = await recorder.snapshot()
        XCTAssertEqual(dispatched, ["seq-pre-1", "seq-pre-2"])
        XCTAssertEqual(result.timing.shotsSent, 2)
    }

    // MARK: - 7. Hard cap: two shots, never a third, even if DFU appears later

    func testHardCapTwoShotsEvenWhenDFUAppearsAfterTheSecondShot() async {
        let recorder = ShotRecorder()
        let startedAt = Date()
        let runner = DFUSequenceRunner(delaySeconds: 0.4) { requestID, _ in
            await recorder.record(requestID)
            return makeOKResponse(requestID)
        }
        // The watch would confirm only at 0.9s — after the send phase ended.
        let result = await runner.run(
            sequenceID: "seq-cap",
            target: target,
            startedAt: startedAt,
            profile: .classicDualShot1500ms,
            earlyStop: { Date().timeIntervalSince(startedAt) >= 0.9 })

        let dispatched = await recorder.snapshot()
        XCTAssertEqual(dispatched, ["seq-cap-1", "seq-cap-2"],
                       "the frozen two-shot maximum allows exactly two sends")
        XCTAssertEqual(result.timing.shotsSent, 2)
        XCTAssertEqual(result.timing.sendStop, .secondShotSent)
    }

    // MARK: - 8. The millisecond summary line carries the locked keys

    func testTimingSummaryLineCarriesLockedMillisecondKeys() async {
        let runner = DFUSequenceRunner(delaySeconds: 0.05) { requestID, _ in
            makeOKResponse(requestID)
        }
        let result = await runner.run(
            sequenceID: "seq-line",
            target: target,
            profile: .smartEarlyStop2300ms)
        let line = result.timing.summaryLine()

        XCTAssertTrue(line.hasPrefix("timing_profile=smartEarlyStop2300ms "),
                      "the line must start with the profile: \(line)")
        XCTAssertTrue(line.contains("shots_sent=2"), line)
        XCTAssertTrue(line.contains("click_to_first_shot_ms="), line)
        XCTAssertTrue(line.contains("inter_shot_ms="), line)
        XCTAssertTrue(
            line.contains("click_to_confirm_ms=PENDING"),
            "an unconfirmed send phase must not fabricate a confirmation time: \(line)")
        XCTAssertTrue(line.contains("send_stop=SECOND_SHOT_SENT"), line)
        XCTAssertFalse(line.contains("click_to_first_shot_ms=N/A"),
                       "the first shot must always have a millisecond delta")
    }

    // MARK: - 9. Model wiring: default window is 2.3s, experiment arm stays 1.5s

    @MainActor
    func testModelDefaultWindowFollowsProfileAndExperimentKeepsLegacyWindow() {
        let model = makeModel(delay: nil) { _, _, _, _, requestID in
            return HelperResponse(requestID: requestID, ok: true,
                                  dispatchTruth: "REQUEST_SENT",
                                  exitCode: 0, reason: "")
        }
        XCTAssertEqual(model.dfuTimingProfile, DFUTimingProfile.rebootGuided4000ms)
        XCTAssertEqual(model.sequenceDelaySeconds, 4.0, accuracy: 0.0001,
                       "the production 进入 DFU window must default to the 4.0s guided wait")
        XCTAssertEqual(model.experimentSequenceDelaySeconds, 1.5, accuracy: 0.0001,
                       "the locked Arm 0 baseline stays 1.5s (R11.24 contract)")

        model.applyDFUTimingProfile(.slowLink3500ms)
        XCTAssertEqual(model.dfuTimingProfile, DFUTimingProfile.slowLink3500ms)
        XCTAssertEqual(model.sequenceDelaySeconds, 3.5, accuracy: 0.0001)
        XCTAssertEqual(model.experimentSequenceDelaySeconds, 1.5, accuracy: 0.0001,
                       "selecting a profile must not change the experiment arm timing")
    }

    @MainActor
    func testModelSmartProfileRunPlans2300msAndLogsTimingSummary() async {
        let recorder = ModelSendRecorder()
        let model = makeModel(delay: nil) { action, controller, portNumber, _, requestID in
            await recorder.record(action: action,
                                  key: "\(controller):\(portNumber)",
                                  requestID: requestID)
            return HelperResponse(requestID: requestID, ok: true,
                                  dispatchTruth: "REQUEST_SENT",
                                  exitCode: 0, reason: "")
        }
        model.applyObservationResult(.success([]), now: Date())
        // R11.28: pin the smart profile explicitly. The shipped default is now
        // the reboot-guided profile; THIS test's intent is the 2.3s two-shot
        // smart rhythm, so it must not follow the default.
        model.applyDFUTimingProfile(.smartEarlyStop2300ms)
        model.lastActionLog = ""

        model.performDFU()
        let log = model.lastActionLog
        guard let start = timestampText(after: "start=", in: log),
              let planned = timestampText(after: "plannedSecond=", in: log) else {
            XCTFail("missing the legacy plan log: \(log)")
            return
        }
        let planMilliseconds = milliseconds(between: start, and: planned) ?? -1
        XCTAssertEqual(planMilliseconds, 2_300, accuracy: 5,
                       "the default profile must plan the second shot at 2.3s")

        await waitUntil("two default-profile DFU sends", timeout: 6) {
            recorder.count == 2 && !model.actionInFlight
        }
        XCTAssertEqual(recorder.keys, ["100000800:1", "100000800:1"],
                       "both sends must stay on the frozen target port")
        XCTAssertTrue(
            model.lastActionLog.contains("timing_profile=smartEarlyStop2300ms"),
            "the detail log must expose the active profile: \(model.lastActionLog)")
        XCTAssertTrue(model.lastActionLog.contains("shots_sent=2"))
        XCTAssertTrue(model.lastActionLog.contains("send_stop=SECOND_SHOT_SENT"))
    }

    /// R11.28: the shipped default must send the reboot FIRST, then the DFU shot,
    /// with the 4.0s guided window and still at most two commands.
    @MainActor
    func testModelGuidedDefaultRunStartsWithRebootAndPlans4000ms() async {
        let recorder = ModelSendRecorder()
        let model = makeModel(delay: nil) { action, controller, portNumber, _, requestID in
            await recorder.record(action: action,
                                  key: "\(controller):\(portNumber)",
                                  requestID: requestID)
            return HelperResponse(requestID: requestID, ok: true,
                                  dispatchTruth: "REQUEST_SENT",
                                  exitCode: 0, reason: "")
        }
        model.applyObservationResult(.success([]), now: Date())
        XCTAssertEqual(model.dfuTimingProfile, .rebootGuided4000ms,
                       "this test must run against the shipped default, not a pin")

        model.performDFU()
        let log = model.lastActionLog
        guard let start = timestampText(after: "start=", in: log),
              let planned = timestampText(after: "plannedSecond=", in: log) else {
            XCTFail("missing the guided plan log: \(log)")
            return
        }
        let planMilliseconds = milliseconds(between: start, and: planned) ?? -1
        XCTAssertEqual(planMilliseconds, 4_000, accuracy: 50,
                       "the guided default must plan the DFU shot after the 4.0s wait")

        await waitUntil("guided default two commands", timeout: 8) {
            recorder.count == 2 && !model.actionInFlight
        }
        XCTAssertEqual(recorder.actionNames, ["reboot", "dfu"],
                       "the default 进入 DFU must send a real 0x105 first, then 0x106")
        XCTAssertEqual(recorder.keys, ["100000800:1", "100000800:1"],
                       "both commands must stay on the frozen target port")
        for line in ["timing_profile=rebootGuided4000ms", "shots_sent=2"] {
            XCTAssertTrue(model.lastActionLog.contains(line),
                          "the detail log must expose \(line): \(model.lastActionLog)")
        }
    }

    // MARK: - Model fixtures

    @MainActor
    private final class ModelSendRecorder {
        private(set) var actions: [HelperAction] = []
        private(set) var keys: [String] = []
        private(set) var requestIDs: [String] = []

        var count: Int { actions.count }

        /// R11.28: raw action names so a test can assert the command ORDER
        /// (guided sends `reboot` before `dfu`).
        var actionNames: [String] { actions.map(\.rawValue) }

        func record(action: HelperAction, key: String, requestID: String) {
            actions.append(action)
            keys.append(key)
            requestIDs.append(requestID)
        }
    }

    @MainActor
    private func makeModel(
        delay: TimeInterval?,
        handler: @escaping DeviceControlModel.HelperRequestHandler
    ) -> DeviceControlModel {
        let port = LiveHostPort(controller: "100000800", portNumber: 1, rid: 0)
        let document = CalibrationDocument(
            models: [],
            ports: [
                PortCalibrationEntry(
                    physicalPort: "left1", location: "00100000", label: "左侧上方",
                    rid: "0", side: "左侧",
                    controller: port.controller, portNumber: port.portNumber)
            ],
            selectedPort: port.id)
        let store = CalibrationStore(
            testingDocument: document,
            hostModel: "TestHost",
            builtInLayout: nil)
        let model = DeviceControlModel(
            calibration: store,
            livePorts: [port],
            helperAvailable: true,
            sendTimeout: 5,
            sequenceDelaySeconds: delay,
            persistPortSelection: false,
            startLiveWork: false,
            requestHandler: handler)
        // R11.29: hermetic click-time baseline; no real ioreg in unit tests.
        model.installOfflineDFUWindowBaseline()
        return model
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
