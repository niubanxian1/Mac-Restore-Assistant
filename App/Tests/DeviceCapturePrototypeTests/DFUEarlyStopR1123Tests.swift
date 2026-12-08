import XCTest
@testable import DeviceCapturePrototype
import MRAHelperProtocol

/// Records dispatched request IDs in order without a shared mutable capture.
private actor DispatchRecorder {
    private(set) var requestIDs: [String] = []

    func record(_ requestID: String) {
        requestIDs.append(requestID)
    }

    func snapshot() -> [String] { requestIDs }
}

/// Models the passive watch confirming the target port after the first send
/// has already been dispatched.
private actor EarlyStopFlag {
    private(set) var isConfirmed = false

    func confirm() { isConfirmed = true }
}

private func okResponse(_ requestID: String) -> HelperResponse {
    HelperResponse(requestID: requestID, ok: true,
                   dispatchTruth: "REQUEST_SENT", exitCode: 0, reason: "")
}

/// R11.23 subagent 1: pure/unit-testable early-stop coverage for the fixed
/// two-send DFU sequence. No device, no Helper and no wall-clock dependency:
/// every early-stop decision is built from plain values.
final class DFUEarlyStopR1123Tests: XCTestCase {
    private let target = DFUSequenceTarget(controller: "100000813", portNumber: 2, rid: 1)
    private let targetPortKey = "100000813:2"
    private let otherPortKey = "100000760:3"
    private let clickedAt: TimeInterval = 100
    private let observedAt: TimeInterval = 101.25

    // MARK: - Fixtures

    private func candidate(
        port: String? = nil,
        mode: DFUObservationMode = .dfu,
        ecid: String? = nil,
        productID: Int? = nil,
        startedAt: TimeInterval? = nil
    ) -> DFUEarlyStopPolicy.Candidate {
        let start = startedAt ?? observedAt
        return DFUEarlyStopPolicy.Candidate(
            portKey: port ?? targetPortKey,
            mode: mode,
            ecid: ecid,
            productID: productID,
            readStartedAt: start,
            readCompletedAt: start + 0.2)
    }

    private func policyTarget(ecid: String? = nil) -> DFUEarlyStopPolicy.Target {
        DFUEarlyStopPolicy.Target(
            portKey: targetPortKey,
            ecid: ecid,
            clickedAt: clickedAt)
    }

    private func confirmedEvaluation(
        evidencePort: String? = nil,
        scope: DFUConfirmationScope = .portTransition
    ) -> DFUEvaluation {
        DFUEvaluation(
            result: .confirmed,
            scope: scope,
            reason: "confirmed by test fixture",
            evidencePort: evidencePort ?? targetPortKey,
            evidenceTime: observedAt + 0.2,
            baselineAge: 1.0,
            currentTargetState: .dfu)
    }

    // MARK: - 1. Confirmed target port after the first send suppresses the second

    func testConfirmedTargetPortAfterFirstSuppressesSecondSend() async {
        let probe = EarlyStopFlag()
        let stopDecision = DFUEarlyStopPolicy.decision(
            candidate: candidate(),
            target: policyTarget(),
            evaluation: confirmedEvaluation())
        XCTAssertTrue(
            stopDecision.shouldStop,
            "confirmed DFU on the frozen target port must allow an early stop")

        let recorder = DispatchRecorder()
        let runner = DFUSequenceRunner(delaySeconds: 0.25) { requestID, _ in
            await recorder.record(requestID)
            if requestID.hasSuffix("-1") {
                await probe.confirm()
            }
            return okResponse(requestID)
        }
        let result = await runner.run(
            sequenceID: "seq-early",
            target: target,
            earlyStop: { await probe.isConfirmed })

        let dispatched = await recorder.snapshot()
        XCTAssertEqual(dispatched, ["seq-early-1"],
                       "only the first send may be dispatched after a confirmed early stop")
        XCTAssertTrue(result.first.attempted,
                      "the already-dispatched first send must stay attempted")
        XCTAssertEqual(result.first.response.dispatchTruth, "REQUEST_SENT")
        XCTAssertFalse(result.second.attempted,
                       "the not-yet-dispatched second send must be cancelled")
        XCTAssertEqual(result.second.response.reason, "SEND_CANCELLED")
        XCTAssertEqual(result.second.response.dispatchTruth, "NOT_DISPATCHED")
        XCTAssertNil(result.second.response.exitCode,
                     "a cancelled send must not reach the backend")
        XCTAssertFalse(result.second.backendCalled)
        XCTAssertFalse(result.second.backendConfirmedSubmit)
    }

    // MARK: - 2. DFU on another port never stops the sequence

    func testOtherPortDFUDoesNotStopSecondSend() async {
        let otherPortDecision = DFUEarlyStopPolicy.decision(
            candidate: candidate(port: otherPortKey),
            target: policyTarget(),
            evaluation: confirmedEvaluation())
        XCTAssertFalse(
            otherPortDecision.shouldStop,
            "DFU on another physical port cannot be evidence for the frozen target port")
        XCTAssertTrue(
            otherPortDecision.reason
                .localizedCaseInsensitiveContains("frozen target port"))

        let recorder = DispatchRecorder()
        let runner = DFUSequenceRunner(delaySeconds: 0.25) { requestID, _ in
            await recorder.record(requestID)
            return okResponse(requestID)
        }
        let result = await runner.run(
            sequenceID: "seq-other",
            target: target,
            earlyStop: { otherPortDecision.shouldStop })

        let dispatched = await recorder.snapshot()
        XCTAssertEqual(dispatched, ["seq-other-1", "seq-other-2"])
        XCTAssertTrue(result.first.attempted)
        XCTAssertTrue(result.second.attempted)
        XCTAssertEqual(result.second.response.dispatchTruth, "REQUEST_SENT")
        XCTAssertNotEqual(result.second.response.reason, "SEND_CANCELLED")
    }

    // MARK: - 3. M4 Debug USB 0x1881 is candidate evidence only in DFU on target

    func testDebugUSB1881IsOnlyCandidateInDFUOnTargetPort() {
        let connected = candidate(
            mode: .connected, productID: DFUEarlyStopPolicy.m4DebugUSBProductID)
        XCTAssertFalse(
            DFUEarlyStopPolicy.isDebugUSBCandidate(connected, targetPortKey: targetPortKey))
        XCTAssertFalse(DFUEarlyStopPolicy.shouldStopSecondSend(
            candidate: connected,
            target: policyTarget(),
            evaluation: confirmedEvaluation()))

        let recovery = candidate(
            mode: .recovery, productID: DFUEarlyStopPolicy.m4DebugUSBProductID)
        XCTAssertFalse(
            DFUEarlyStopPolicy.isDebugUSBCandidate(recovery, targetPortKey: targetPortKey))
        XCTAssertFalse(DFUEarlyStopPolicy.shouldStopSecondSend(
            candidate: recovery,
            target: policyTarget(),
            evaluation: confirmedEvaluation()))

        let foreignPort = candidate(
            port: otherPortKey, mode: .dfu,
            productID: DFUEarlyStopPolicy.m4DebugUSBProductID)
        XCTAssertFalse(
            DFUEarlyStopPolicy.isDebugUSBCandidate(foreignPort, targetPortKey: targetPortKey))
        XCTAssertFalse(DFUEarlyStopPolicy.shouldStopSecondSend(
            candidate: foreignPort,
            target: policyTarget(),
            evaluation: confirmedEvaluation()))

        let targetPortDFU = candidate(
            mode: .dfu, productID: DFUEarlyStopPolicy.m4DebugUSBProductID)
        XCTAssertTrue(
            DFUEarlyStopPolicy.isDebugUSBCandidate(targetPortDFU, targetPortKey: targetPortKey))
        XCTAssertTrue(DFUEarlyStopPolicy.shouldStopSecondSend(
            candidate: targetPortDFU,
            target: policyTarget(),
            evaluation: confirmedEvaluation()))
        // Candidate evidence alone is not enough: the evaluation must confirm.
        XCTAssertFalse(DFUEarlyStopPolicy.shouldStopSecondSend(
            candidate: targetPortDFU,
            target: policyTarget(),
            evaluation: DFUEvaluation.unknown("no confirmed command receipt")))
    }

    // MARK: - 4. UNKNOWN never suppresses and never adds a dispatch

    func testUnknownEvaluationCannotSuppressOrAddDispatch() async {
        let unknownDecision = DFUEarlyStopPolicy.decision(
            candidate: candidate(
                mode: .dfu, productID: DFUEarlyStopPolicy.m4DebugUSBProductID),
            target: policyTarget(),
            evaluation: DFUEvaluation.unknown("no confirmed command receipt"))
        XCTAssertFalse(unknownDecision.shouldStop,
                       "UNKNOWN must never trigger an early stop")
        XCTAssertTrue(
            unknownDecision.reason.localizedCaseInsensitiveContains("not confirmed"))

        let recorder = DispatchRecorder()
        let runner = DFUSequenceRunner(delaySeconds: 0.25) { requestID, _ in
            await recorder.record(requestID)
            return okResponse(requestID)
        }
        let result = await runner.run(
            sequenceID: "seq-unknown",
            target: target,
            earlyStop: { unknownDecision.shouldStop })

        let dispatched = await recorder.snapshot()
        XCTAssertEqual(
            dispatched, ["seq-unknown-1", "seq-unknown-2"],
            "the fixed two-send maximum is unchanged and UNKNOWN adds no resend")
        XCTAssertTrue(result.first.attempted)
        XCTAssertTrue(result.second.attempted)
        XCTAssertNotEqual(result.second.response.reason, "SEND_CANCELLED")
    }

    // MARK: - 5. Offline / no-ECID target still starts the fixed sequence

    func testOfflineTargetWithoutECIDStillStartsFixedSequence() async {
        // A confirmed port transition without a known ECID is still a valid
        // early-stop decision: identity is only required when the target knows it.
        let decision = DFUEarlyStopPolicy.decision(
            candidate: candidate(ecid: nil),
            target: policyTarget(ecid: nil),
            evaluation: confirmedEvaluation())
        XCTAssertTrue(
            decision.shouldStop,
            "an unknown target ECID must not turn a confirmed port transition into a non-decision")

        // The runner itself must not gate on online/identity state: with no
        // probe it runs the fixed two-send sequence exactly as before.
        let recorder = DispatchRecorder()
        let runner = DFUSequenceRunner(delaySeconds: 0.25) { requestID, _ in
            await recorder.record(requestID)
            return okResponse(requestID)
        }
        let result = await runner.run(sequenceID: "seq-offline", target: target)

        let dispatched = await recorder.snapshot()
        XCTAssertEqual(dispatched, ["seq-offline-1", "seq-offline-2"])
        XCTAssertTrue(result.first.attempted)
        XCTAssertTrue(result.second.attempted)
        XCTAssertEqual(result.second.response.dispatchTruth, "REQUEST_SENT")
    }

    // MARK: - 6. Remaining fail-closed guards

    func testEarlyStopRequiresConfirmedMatchingIdentityAndTiming() {
        // ECID mismatch.
        let mismatch = DFUEarlyStopPolicy.decision(
            candidate: candidate(ecid: "00000000000000AA"),
            target: policyTarget(ecid: "00000000000000BB"),
            evaluation: confirmedEvaluation(scope: .sameDevice))
        XCTAssertFalse(mismatch.shouldStop)
        XCTAssertTrue(
            mismatch.reason.localizedCaseInsensitiveContains("does not match"))

        // Known target ECID but the observation has none.
        let missingIdentity = DFUEarlyStopPolicy.decision(
            candidate: candidate(ecid: nil),
            target: policyTarget(ecid: "00000000000000BB"),
            evaluation: confirmedEvaluation(scope: .sameDevice))
        XCTAssertFalse(missingIdentity.shouldStop)
        XCTAssertTrue(
            missingIdentity.reason.localizedCaseInsensitiveContains("no ECID"))

        // The same ECID with different case/whitespace still matches.
        let normalized = DFUEarlyStopPolicy.decision(
            candidate: candidate(ecid: " 00000000000000bb "),
            target: policyTarget(ecid: "00000000000000BB"),
            evaluation: confirmedEvaluation(scope: .sameDevice))
        XCTAssertTrue(normalized.shouldStop)

        // Observation started before the operation click.
        let stale = DFUEarlyStopPolicy.decision(
            candidate: candidate(startedAt: clickedAt - 0.5),
            target: policyTarget(),
            evaluation: confirmedEvaluation())
        XCTAssertFalse(stale.shouldStop)
        XCTAssertTrue(
            stale.reason
                .localizedCaseInsensitiveContains("before the operation click"))

        // Confirmed evaluation whose evidence port is another port.
        let foreignEvidence = DFUEarlyStopPolicy.decision(
            candidate: candidate(),
            target: policyTarget(),
            evaluation: confirmedEvaluation(evidencePort: otherPortKey))
        XCTAssertFalse(foreignEvidence.shouldStop)
        XCTAssertTrue(
            foreignEvidence.reason.localizedCaseInsensitiveContains("another port"))

        // Any non-confirmed result keeps the fixed sequence unchanged.
        let results: [DFUConfirmationResult] = [.requestSent, .observed, .unknown]
        for result in results {
            let evaluation = DFUEvaluation(
                result: result,
                scope: .none,
                reason: "test fixture",
                evidencePort: targetPortKey,
                evidenceTime: observedAt,
                baselineAge: nil,
                currentTargetState: .dfu)
            XCTAssertFalse(
                DFUEarlyStopPolicy.shouldStopSecondSend(
                    candidate: candidate(),
                    target: policyTarget(),
                    evaluation: evaluation),
                "\(result.rawValue) must not suppress the second send")
        }
    }
}
