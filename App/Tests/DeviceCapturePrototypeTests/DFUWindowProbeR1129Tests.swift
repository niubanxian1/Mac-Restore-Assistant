import XCTest
import MRAHelperProtocol
@testable import DeviceCapturePrototype

/// R11.29 — M2 (`0x1227`) 智能早停基线的红→绿用例。
///
/// 三个正向用例对应 R11.28 真机上三种被卡住的形态；负向用例钉死 fail-closed。
/// 全部纯离线：设备快照由注入的 reader 提供，绝不读真实 ioreg、绝不发指令。
final class DFUWindowProbeR1129Tests: XCTestCase {

    // 本机标定行的真实形状：controller / portNumber 为 nil，只有 rid + location。
    private let productionCalibration = [
        PortCalibrationEntry(physicalPort: "left1", location: "00100000", label: "左侧上方",
                             rid: "0", side: "左侧", controller: nil, portNumber: nil),
        PortCalibrationEntry(physicalPort: "left2", location: "01100000", label: "左侧下方",
                             rid: "1", side: "左侧", controller: nil, portNumber: nil),
        PortCalibrationEntry(physicalPort: "right1", location: "02100000", label: "右侧",
                             rid: "2", side: "右侧", controller: nil, portNumber: nil),
    ]
    private let livePorts = [
        LiveHostPort(controller: "1000004c0", portNumber: 1, rid: 0),
        LiveHostPort(controller: "1000004e0", portNumber: 2, rid: 1),
        LiveHostPort(controller: "100000500", portNumber: 3, rid: 2),
    ]
    private var target: LiveHostPort { livePorts[0] }
    private let targetECID = "0012682E0CFB401E"

    // MARK: - fixtures

    @MainActor
    private func makeModel() -> DeviceControlModel {
        let doc = CalibrationDocument(models: [], ports: productionCalibration,
                                      selectedPort: target.id)
        let store = CalibrationStore(testingDocument: doc, hostModel: "TestHost",
                                     builtInLayout: nil)
        return DeviceControlModel(
            calibration: store,
            livePorts: livePorts,
            helperAvailable: true,
            sequenceDelaySeconds: 0.02,
            persistPortSelection: false,
            startLiveWork: false,
            requestHandler: { _, _, _, _, requestID in
                HelperResponse(requestID: requestID, ok: true,
                               dispatchTruth: "REQUEST_SENT", exitCode: 0, reason: "")
            })
    }

    private func snapshot(_ devices: [ObservedDevice]) -> ObservedDeviceReadSnapshot {
        // 只用既有成员构造；若类型没有便利初始化，用成功结果包装。
        ObservedDeviceReadSnapshot(result: .success(devices), batchID: 0,
                                   readStartedAt: Date(), readCompletedAt: Date())
    }

    private func mac(ecid: String, location: String) -> ObservedDevice {
        ObservedDevice(id: "ecid:\(ecid)", ecid: ecid, mode: .connected,
                       locationID: location, product: "Mac", serial: "")
    }

    private func dfu(ecid: String?, location: String) -> ObservedDevice {
        ObservedDevice(id: ecid.map { "ecid:\($0)" } ?? "reg:\(location)",
                       ecid: ecid, mode: .dfu,
                       locationID: location, product: "Apple Mobile Device (DFU Mode)",
                       serial: "")
    }

    private func dfuSample(_ ecid: String?, _ location: String) -> DFUWindowProbe.Sample {
        DFUWindowProbe.Sample(locationID: location, identityKey: ecid, isDFUClass: true)
    }

    // MARK: - 正向 1：E1 形态（正常态同 ECID → DFU）

    @MainActor
    func testConnectedTargetWithSameECIDStillEarlyStopsWhenItBecomesDFU() async {
        let model = makeModel()
        // 点击前：目标口上是一台**正常态** Mac，ECID 与之后 DFU 的完全相同。
        let probe = await model.makeDFUWindowProbe(
            for: target,
            reader: { self.snapshot([self.mac(ecid: self.targetECID, location: "00100000")]) })
        XCTAssertFalse(probe.baselineWasDFU,
                       "a connected Mac is not DFU at click")
        XCTAssertEqual(probe.baselineSource, .fresh)

        var mutable = probe
        let confirmed = mutable.evaluate([dfuSample(targetECID, "00100000")])
        XCTAssertTrue(confirmed,
                      "connected→DFU on the frozen port must confirm; reason=\(mutable.lastBlockReason)")
    }

    // MARK: - 正向 2：E3 形态（基线该口无设备，缓存另有非 DFU 记录）

    @MainActor
    func testEmptyFreshBaselineIgnoresStaleCacheAndEarlyStops() async {
        let model = makeModel()
        // 缓存里残留上一轮的非 DFU 记录（同 ECID）——必须被新鲜快照覆盖。
        model.applyObservationResult(
            .success([mac(ecid: targetECID, location: "00100000")]), now: Date())
        let probe = await model.makeDFUWindowProbe(
            for: target, reader: { self.snapshot([]) })
        XCTAssertEqual(probe.baselineSource, .fresh)
        XCTAssertFalse(probe.baselineWasDFU)

        var mutable = probe
        XCTAssertTrue(mutable.evaluate([dfuSample(targetECID, "00100000")]),
                      "empty fresh baseline must not be poisoned by the cache; reason=\(mutable.lastBlockReason)")
    }

    // MARK: - 正向 3：E2 形态（无设备 → 标定 location 出现 DFU）

    @MainActor
    func testLocationsComeFromRIDNotFromCalibrationControllerFields() async {
        let model = makeModel()
        let probe = await model.makeDFUWindowProbe(
            for: target, reader: { self.snapshot([]) })
        // 生产标定行没有 controller/portNumber，只能靠 RID 反查到 00100000。
        // 探针内部统一用 DFUWindowProbe.normalize 规范化，因此断言规范化后的键；
        // 关键是集合**非空**——空的集合正是旧实现（controller/portNumber 为 nil）的病征。
        XCTAssertTrue(
            probe.targetLocationKeys.contains(DFUWindowProbe.normalize("00100000")),
            "target locations must be resolved via RID; got \(probe.targetLocationKeys)")

        var mutable = probe
        XCTAssertTrue(mutable.evaluate([dfuSample(targetECID, "00100000")]),
                      "DFU appearing at the calibrated location must confirm; reason=\(mutable.lastBlockReason)")
    }

    // MARK: - 负向矩阵（fail-closed）

    private func makeProbe(
        locations: Set<String> = ["00100000"],
        identities: Set<String> = [],
        wasDFU: Bool = false,
        targetECIDs: Set<String> = [],
        source: DFUWindowProbe.BaselineSource = .fresh
    ) -> DFUWindowProbe {
        DFUWindowProbe(targetPortKey: "1000004c0:1",
                       targetLocationKeys: locations,
                       baselineIdentityKeys: identities,
                       baselineWasDFU: wasDFU,
                       baselineTargetECIDs: targetECIDs,
                       baselineSource: source)
    }

    func testNegativeBaselineAlreadyDFU() {
        var probe = makeProbe(wasDFU: true)
        XCTAssertFalse(probe.evaluate([dfuSample(targetECID, "00100000")]))
        XCTAssertEqual(probe.lastBlockReason, "target port was already DFU at click")
    }

    func testNegativeUnavailableBaselineNeverConfirms() {
        var probe = makeProbe(source: .unavailable)
        XCTAssertFalse(probe.evaluate([dfuSample(targetECID, "00100000")]))
    }

    func testNegativeTwoDFUDevicesOnPort() {
        var probe = makeProbe()
        XCTAssertFalse(probe.evaluate([
            dfuSample("A", "00100000"),
            dfuSample("B", "00100000"),
        ]), "ambiguity must never early-stop")
    }

    func testNegativeDFUOnAnotherPort() {
        var probe = makeProbe()
        XCTAssertFalse(probe.evaluate([dfuSample(targetECID, "02100000")]),
                       "a DFU on a non-target port must never early-stop")
    }

    func testNegativeIdentityAlreadyInDFUBaseline() {
        var probe = makeProbe(identities: [targetECID])
        XCTAssertFalse(probe.evaluate([dfuSample(targetECID, "00100000")]))
        XCTAssertEqual(probe.lastBlockReason, "DFU identity was already present at click")
    }

    func testNegativeCrossPortSimultaneousDFU() {
        var probe = makeProbe()
        XCTAssertFalse(probe.evaluate([
            dfuSample(targetECID, "00100000"),
            dfuSample("OTHER", "02100000"),
        ]))
    }

    func testNegativeEmptySamples() {
        var probe = makeProbe()
        XCTAssertFalse(probe.evaluate([]))
    }

    func testNegativeDFUWithoutIdentity() {
        var probe = makeProbe()
        XCTAssertFalse(probe.evaluate([dfuSample(nil, "00100000")]),
                       "an identity-less DFU cannot prove a new transition")
    }

    func testNegativeSwappedTargetECIDMismatch() {
        var probe = makeProbe(targetECIDs: [targetECID])
        XCTAssertFalse(probe.evaluate([dfuSample("SOMEOTHERDEVICE", "00100000")]),
                       "a swapped target must not early-stop")
    }

    // MARK: - 离主线程 seam：注入后不再触发真实 ioreg

    private final class BaselineCallCounter {
        var value = 0
    }

    @MainActor
    func testInjectedBaselineSeamFeedsProbeWithoutRealIOReg() async {
        let model = makeModel()
        let counter = BaselineCallCounter()
        model.dfuWindowBaselineReader = {
            counter.value += 1
            return self.snapshot([
                self.dfu(ecid: self.targetECID, location: "00100000")
            ])
        }
        let probe = await model.makeDFUWindowProbe(for: target)
        XCTAssertEqual(counter.value, 1,
                       "the injected seam must be the click-time baseline source")
        XCTAssertEqual(probe.baselineSource, .fresh)
        XCTAssertTrue(probe.baselineWasDFU,
                      "the seam snapshot must reach the probe unchanged")
    }
}

/// R11.29：离主线程基线的测试 seam。
///
/// 单测与注入环境通过它提供确定性的「点击前快照」，因此既有 `performDFU()`
/// 用例不会真的启动 `ioreg` 子进程，也不会把主线程卡住。生产进程不设置该
/// seam，默认走 `Task.detached` 的真实只读读取。
extension DeviceControlModel {
    func installOfflineDFUWindowBaseline(
        devices: [ObservedDevice] = []
    ) {
        dfuWindowBaselineReader = {
            ObservedDeviceReadSnapshot(
                result: .success(devices),
                batchID: 0,
                readStartedAt: Date(),
                readCompletedAt: Date())
        }
    }
}
