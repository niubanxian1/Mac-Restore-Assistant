import XCTest
@testable import DeviceCapturePrototype

/// R11.22C P1: `bootedStateForActiveWatch` returned the probed `bootedState`,
/// but did not write it into `cachedHints`, so the display-only `enrich` merge
/// could never turn the 0x1881 Debug USB node into DFU. These tests pin the
/// cache write-back, not the external `cfgutil` probe.
final class TargetModelReadOnlyResolverR1122CTests: XCTestCase {
    private let locationID = "02100000"
    private let hintECID = "000259C92653801C"

    override func setUp() {
        super.setUp()
        TargetModelReadOnlyResolver.resetForTesting()
    }

    override func tearDown() {
        TargetModelReadOnlyResolver.resetForTesting()
        super.tearDown()
    }

    private func debugUSB1881Connected(ecid: String? = nil) -> ObservedDevice {
        var device = ObservedDevice(
            id: "usb:\(locationID)", ecid: ecid, mode: .connected,
            locationID: locationID, product: "Debug USB", serial: "0")
        device.productID = 0x1881
        return device
    }

    private func seedHint(bootedState: String?) {
        TargetModelReadOnlyResolver.finishQueryForTesting(hints: [
            TargetModelReadOnlyResolver.Hint(
                modelIdentifier: "Mac16,12",
                ecid: hintECID,
                locationID: locationID,
                bootedState: bootedState),
        ])
    }

    func testUpdateCachedBootedStateMakesActiveWatchDFUVisibleToEnrich() {
        seedHint(bootedState: nil)
        let device = debugUSB1881Connected()

        // Before the write-back the cached hint has no state, so the 0x1881
        // node stays connected (the P1 symptom).
        XCTAssertEqual(
            TargetModelReadOnlyResolver.enrich([device]).first?.mode,
            .connected)

        TargetModelReadOnlyResolver.updateCachedBootedState(
            ecid: hintECID, state: "DFU")

        XCTAssertEqual(
            TargetModelReadOnlyResolver.currentHints().first?.bootedState,
            "DFU")
        let enriched = TargetModelReadOnlyResolver.enrich([device])
        XCTAssertEqual(enriched.first?.mode, .dfu)
        XCTAssertEqual(enriched.first?.ecid, hintECID)
        XCTAssertEqual(enriched.first?.cfgutilModelIdentifier, "Mac16,12")
    }

    func testUpdateCachedBootedStateAcceptsPrefixedProbeECID() {
        seedHint(bootedState: nil)
        TargetModelReadOnlyResolver.updateCachedBootedState(
            ecid: "0x" + hintECID, state: "DFU")
        XCTAssertEqual(
            TargetModelReadOnlyResolver.currentHints().first?.bootedState,
            "DFU")
        XCTAssertEqual(
            TargetModelReadOnlyResolver.enrich([debugUSB1881Connected()]).first?.mode,
            .dfu)
    }

    func testUpdateCachedBootedStateIgnoresEmptyState() {
        seedHint(bootedState: "BootedOS")
        TargetModelReadOnlyResolver.updateCachedBootedState(
            ecid: hintECID, state: "")
        XCTAssertEqual(
            TargetModelReadOnlyResolver.currentHints().first?.bootedState,
            "BootedOS",
            "an empty probe must not overwrite a known state")

        TargetModelReadOnlyResolver.updateCachedBootedState(
            ecid: hintECID, state: "   \n")
        XCTAssertEqual(
            TargetModelReadOnlyResolver.currentHints().first?.bootedState,
            "BootedOS")

        TargetModelReadOnlyResolver.updateCachedBootedState(
            ecid: hintECID, state: nil)
        XCTAssertEqual(
            TargetModelReadOnlyResolver.currentHints().first?.bootedState,
            "BootedOS")
        XCTAssertEqual(
            TargetModelReadOnlyResolver.enrich([debugUSB1881Connected()]).first?.mode,
            .connected)
    }

    func testUpdateCachedBootedStateIgnoresEmptyECID() {
        seedHint(bootedState: nil)
        TargetModelReadOnlyResolver.updateCachedBootedState(
            ecid: "", state: "DFU")
        XCTAssertNil(
            TargetModelReadOnlyResolver.currentHints().first?.bootedState)
        XCTAssertEqual(
            TargetModelReadOnlyResolver.enrich([debugUSB1881Connected()]).first?.mode,
            .connected)
    }
    func testDFUWriteBackAppliesWhenObservationAlreadyHasECID() {
        let ecid = "0x000259C92653801C"
        TargetModelReadOnlyResolver.finishQueryForTesting(hints: [
            .init(modelIdentifier: "Mac16,12", ecid: ecid,
                  locationID: "02100000", bootedState: nil)
        ])
        defer { TargetModelReadOnlyResolver.resetForTesting() }
        var device = ObservedDevice(
            id: "usb:02100000", ecid: ecid, mode: .connected,
            locationID: "02100000", product: "Debug USB", serial: "0")
        device.productID = 0x1881
        XCTAssertEqual(TargetModelReadOnlyResolver.enrich([device])[0].mode, .connected)
        TargetModelReadOnlyResolver.updateCachedBootedState(ecid: ecid, state: "DFU")
        XCTAssertEqual(TargetModelReadOnlyResolver.enrich([device])[0].mode, .dfu)
    }

}
