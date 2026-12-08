import XCTest
@testable import DeviceCapturePrototype
import MRAHelperProtocol
import Foundation

/// R11.27 root fixes:
/// 1. full DFU identity recognition (`0x1227` SoC / `0xF014` Port DFU / `0x1881` M4 Debug USB);
/// 2. new empirical `重启引导（0x105 → 4.0s → 0x106）` profile with a hard two-command cap;
/// 3. window-time early-stop probe that no longer depends on the 1.0 s coordinator settle
///    frame or on "exactly one device on the port".
final class DFUM4RootFixesR1127Tests: XCTestCase {
    private let target = DFUSequenceTarget(controller: "100000508", portNumber: 1, rid: 0)

    // MARK: - Fixtures

    private actor CommandRecorder {
        private(set) var commands: [String] = []
        private(set) var at: [Date] = []

        func record(_ command: String) {
            commands.append(command)
            at.append(Date())
        }

        func snapshot() -> [String] { commands }
        func times() -> [Date] { at }
    }

    private func okResponse(_ requestID: String) -> HelperResponse {
        HelperResponse(requestID: requestID, ok: true,
                       dispatchTruth: "REQUEST_SENT", exitCode: 0, reason: "")
    }

    // MARK: - 1. Fourth profile

    func testRebootGuidedProfileIsTheFourthSelectableProfile() {
        XCTAssertEqual(DFUTimingProfile.allCases.count, 4)
        let guided = DFUTimingProfile.rebootGuided4000ms
        XCTAssertEqual(guided.rawValue, "rebootGuided4000ms")
        XCTAssertEqual(guided.rebootToDFUWaitSeconds, 4.0, accuracy: 0.0001)
        XCTAssertTrue(guided.sendsRebootFirst,
                      "only the reboot-guided profile starts with 0x105")
        XCTAssertEqual(guided.maxShotCount, 2,
                       "1 reboot + 1 DFU is the hard cap; never a third command")
        XCTAssertEqual(guided.observationCeilingSeconds, 15.0)
        XCTAssertTrue(guided.title.contains("重启引导"), guided.title)
        XCTAssertTrue(guided.detail.contains("先重启"), guided.detail)

        for profile in DFUTimingProfile.allCases where profile != .rebootGuided4000ms {
            XCTAssertFalse(profile.sendsRebootFirst, profile.rawValue)
        }
        XCTAssertEqual(DFUTimingProfile.fromStoredValue("rebootGuided4000ms"),
                       .rebootGuided4000ms)
    }

    // MARK: - 2. Guided sequence order and cap

    func testRebootGuidedSendsRebootThenWaitsThenOneDFU() async {
        let recorder = CommandRecorder()
        let runner = DFUSequenceRunner(
            sendReboot: { requestID, _ in
                await recorder.record("reboot")
                return HelperResponse(requestID: requestID, ok: true,
                                      dispatchTruth: "REQUEST_SENT",
                                      exitCode: 0, reason: "")
            },
            delaySeconds: 0.25
        ) { requestID, _ in
            await recorder.record("dfu")
            return self.okResponse(requestID)
        }

        let result = await runner.runRebootGuided(
            sequenceID: "seq-guided", target: target,
            profile: .rebootGuided4000ms)

        let commands = await recorder.snapshot()
        XCTAssertEqual(commands, ["reboot", "dfu"],
                       "guided sequence must send exactly one 0x105 then one 0x106")
        let times = await recorder.times()
        let gap = times.count == 2 ? times[1].timeIntervalSince(times[0]) : 0
        XCTAssertGreaterThan(gap, 0.20, "the DFU shot must wait for the reboot window")
        XCTAssertEqual(result.timing.profile, .rebootGuided4000ms)
        XCTAssertEqual(result.timing.shotsSent, 2)
        XCTAssertEqual(result.timing.sendStop, .secondShotSent)
        XCTAssertEqual(result.target, target)
        XCTAssertEqual(result.first.requestID, "seq-guided-1")
        XCTAssertEqual(result.second.requestID, "seq-guided-2")
    }

    // MARK: - 3. Full DFU identity recognition

    func testM4PortDFUAndDebugUSBIdentitiesAreRecognised() {
        let soc = ObservedDevice(
            id: "soc", ecid: "0012682E0CFB401E", mode: .dfu,
            locationID: "00100000", product: "Apple Mobile Device (DFU Mode)",
            serial: "SDOM:01 CPID:8112", productID: 0x1227)
        XCTAssertEqual(soc.dfuKind, .socDFU)
        XCTAssertTrue(soc.isDFUClass)

        let port = ObservedDevice(
            id: "port", ecid: "0DDD53DD2835CF63", mode: .dfu,
            locationID: "00100000", product: "Apple Device (Port DFU Mode)",
            serial: "SDOM:01 CPID:0022", productID: 0xF014)
        XCTAssertEqual(port.dfuKind, .portDFU,
                       "0xF014 is the ACE3 port-controller DFU and must be labelled")
        XCTAssertTrue(port.isDFUClass)
        XCTAssertTrue(DFUKind.portDFU.hint.contains("DFU"),
                      "the UI hint must tell the operator to check the DFU port")

        let debug = ObservedDevice(
            id: "debug", ecid: "KXVK45W4YY", mode: .connected,
            locationID: "00100000", product: "Debug USB",
            serial: "SDOM:01 CPID:8132", productID: 0x1881)
        XCTAssertEqual(debug.dfuKind, .debugUSB)
        XCTAssertTrue(debug.isDFUClass,
                      "M4 Debug USB must count as DFU evidence for the window probe")
        XCTAssertEqual(debug.mode, .connected,
                       "static classification stays .connected (R11.21G safety)")

        let normal = ObservedDevice(
            id: "mac", ecid: "KXVK45W4YY", mode: .connected,
            locationID: "00100000", product: "Mac",
            serial: "KXVK45W4YY", productID: 0x1905)
        XCTAssertEqual(normal.dfuKind, .none)
        XCTAssertFalse(normal.isDFUClass)
    }

    // MARK: - 3b. The observation watch must confirm a new M4 Debug USB too

    func testWatchConfirmsNewM4DebugUSBAfterTheClick() {
        let batch = { (at: TimeInterval, mode: DFUObservationMode, kind: DFUKind) in
            DFUObservationBatch(
                batchID: UInt64(at * 1000), readStartedAt: at - 0.02,
                readCompletedAt: at, isValid: true,
                portKey: "100000508:1", mode: mode,
                ecid: "KXVK45W4YY", registryID: nil, dfuKind: kind)
        }
        var watch = DFUObservationWatch(
            operationID: UUID(),
            targetPortKey: "100000508:1",
            clickedAt: 100,
            baseline: batch(99.9, .connected, .none))
        _ = watch.noteDispatch(requestID: "req-1", dispatchedAt: 100.1,
                               confirmedSubmit: true)
        // The M4 briefly re-enumerates as Debug USB (0x1881) after the DFU shot.
        _ = watch.observe(batch(101.5, .connected, .debugUSB))
        _ = watch.observe(batch(101.8, .connected, .debugUSB))
        let evaluation = watch.finalize(at: 102)
        XCTAssertEqual(evaluation.result, .confirmed,
                       "a newly appeared Debug USB must confirm the cycle")
        XCTAssertEqual(evaluation.evidencePort, "100000508:1")
    }

    func testWatchDoesNotConfirmDebugUSBThatExistedAtClick() {
        let batch = { (at: TimeInterval, mode: DFUObservationMode, kind: DFUKind) in
            DFUObservationBatch(
                batchID: UInt64(at * 1000), readStartedAt: at - 0.02,
                readCompletedAt: at, isValid: true,
                portKey: "100000508:1", mode: mode,
                ecid: "KXVK45W4YY", registryID: nil, dfuKind: kind)
        }
        var watch = DFUObservationWatch(
            operationID: UUID(),
            targetPortKey: "100000508:1",
            clickedAt: 100,
            baseline: batch(99.9, .connected, .debugUSB))
        _ = watch.noteDispatch(requestID: "req-1", dispatchedAt: 100.1,
                               confirmedSubmit: true)
        _ = watch.observe(batch(101.5, .connected, .debugUSB))
        _ = watch.observe(batch(101.8, .connected, .debugUSB))
        let evaluation = watch.finalize(at: 102)
        XCTAssertNotEqual(evaluation.result, .confirmed,
                          "a Debug USB that was already present at click is not a transition")
    }

    // MARK: - 4. Window probe: new DFU while the old Mac record is still present

    func testWindowProbeConfirmsNewDFUWhileOldMacRecordStillPresent() {
        var probe = DFUWindowProbe(
            targetPortKey: "100000508:1",
            targetLocationKeys: ["00100000"],
            baselineIdentityKeys: ["old-mac"],
            baselineWasDFU: false)
        let samples = [
            DFUWindowProbe.Sample(locationID: "00100000",
                                  identityKey: "old-mac", isDFUClass: false),
            DFUWindowProbe.Sample(locationID: "00100000",
                                  identityKey: "new-dfu", isDFUClass: true),
        ]
        XCTAssertTrue(probe.evaluate(samples),
                      "a new DFU identity must stop the second shot even while the old Mac record is still visible")
        XCTAssertEqual(probe.ticks, 1)
        XCTAssertTrue(probe.lastBlockReason.contains("confirmed"), probe.lastBlockReason)
    }

    func testWindowProbeStaysFailClosed() {
        var otherPort = DFUWindowProbe(
            targetPortKey: "100000508:1",
            targetLocationKeys: ["00100000"],
            baselineIdentityKeys: [],
            baselineWasDFU: false)
        XCTAssertFalse(otherPort.evaluate([
            .init(locationID: "00200000", identityKey: "x", isDFUClass: true)
        ]), "DFU on another port must never stop the sequence")
        XCTAssertEqual(otherPort.ticks, 1, "ticks must count real samples")

        var sameIdentity = DFUWindowProbe(
            targetPortKey: "100000508:1",
            targetLocationKeys: ["00100000"],
            baselineIdentityKeys: ["old-mac"],
            baselineWasDFU: false)
        XCTAssertFalse(sameIdentity.evaluate([
            .init(locationID: "00100000", identityKey: "old-mac", isDFUClass: true)
        ]), "a DFU identity that was already present at click is not this cycle's transition")

        var notDFUClass = DFUWindowProbe(
            targetPortKey: "100000508:1",
            targetLocationKeys: ["00100000"],
            baselineIdentityKeys: [],
            baselineWasDFU: false)
        XCTAssertFalse(notDFUClass.evaluate([
            .init(locationID: "00100000", identityKey: "mac", isDFUClass: false)
        ]))

        var alreadyDFU = DFUWindowProbe(
            targetPortKey: "100000508:1",
            targetLocationKeys: ["00100000"],
            baselineIdentityKeys: [],
            baselineWasDFU: true)
        XCTAssertFalse(alreadyDFU.evaluate([
            .init(locationID: "00100000", identityKey: "new-dfu", isDFUClass: true)
        ]), "a target that was already in DFU at click cannot confirm this cycle")
    }

    // MARK: - 5. Millisecond summary carries the probe diagnostics

    func testTimingSummaryCarriesProbeDiagnostics() {
        let timing = DFUSequenceTiming(
            profile: .smartEarlyStop2300ms,
            windowSeconds: 2.3,
            shotsSent: 2,
            clickToFirstShotMs: 40,
            interShotMs: 2250,
            clickToConfirmMs: nil,
            sendStop: .secondShotSent,
            probeTicks: 19,
            probeBlockReason: "no DFU device on the target port")
        let line = timing.summaryLine()
        XCTAssertTrue(line.contains("early_stop_probe_ticks=19"), line)
        XCTAssertTrue(
            line.contains("early_stop_block_reason=no DFU device on the target port"),
            line)
    }
}
