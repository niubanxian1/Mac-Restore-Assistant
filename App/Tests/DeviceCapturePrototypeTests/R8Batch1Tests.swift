import XCTest
@testable import DeviceCapturePrototype

@MainActor
final class R8Batch1Tests: XCTestCase {
    private func entry(
        physicalPort: String = "right1",
        location: String = "02100000",
        rid: String = "2",
        controller: String? = "c1",
        portNumber: Int? = 2,
        isEnabled: Bool = true
    ) -> PortCalibrationEntry {
        PortCalibrationEntry(
            physicalPort: physicalPort, location: location, label: "test",
            rid: rid, side: "right", controller: controller,
            portNumber: portNumber, isEnabled: isEnabled)
    }

    private func live(
        controller: String = "c1",
        portNumber: Int = 2,
        rid: Int = 2,
        location: String? = "02100000"
    ) -> LiveHostPort {
        LiveHostPort(
            controller: controller, portNumber: portNumber, rid: rid,
            link: location.map { HostPortLink(portLocation: $0, connectionActive: true, connectionCount: 1) })
    }

    private func observed(
        location: String = "02100000",
        mode: ObservedDeviceMode = .dfu,
        ecid: String = "0123456789ABCDEF"
    ) -> ObservedDevice {
        ObservedDevice(
            id: ecid, ecid: ecid, mode: mode,
            locationID: location, product: "Mac", serial: "SERIAL")
    }

    private func target(
        ecid: String,
        portKey: String?
    ) -> RestoreTarget {
        RestoreTarget(
            ecid: 1, canonicalHex: ecid, productType: "Mac14,2",
            deviceClass: "MacBookPro18,2", boardID: 1, chipID: 1,
            locationID: "02100000", connectionGeneration: 1,
            portKey: portKey, portDisplayName: "right",
            mode: .dfu, displayName: "Test Mac")
    }

    func testLegacyPortEntryDefaultsEnabled() throws {
        let json = """
        {"id":"11111111-1111-1111-1111-111111111111","physicalPort":"left1","location":"01100000","label":"L","rid":"1","side":"left"}
        """
        let decoded = try JSONDecoder().decode(
            PortCalibrationEntry.self, from: Data(json.utf8))
        XCTAssertTrue(decoded.isEnabled)
        XCTAssertTrue(decoded.controller == nil)
    }

    func testCalibrationEnabledStatePersists() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("r8-cal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("calibration.json")
        let doc = CalibrationDocument(
            models: [], ports: [entry()], selectedPort: "right1")
        let store = CalibrationStore(testingDocument: doc, fileURL: url)
        let id = try XCTUnwrap(store.ports.first?.id)
        XCTAssertTrue(store.setPortEnabled(entryID: id, enabled: false))
        let reloaded = CalibrationStore(testingDocument: doc, fileURL: url)
        reloaded.reload()
        XCTAssertEqual(reloaded.ports.first?.isEnabled, false)
        XCTAssertEqual(reloaded.selectedPort, "")
    }

    func testUnassignedReasons() {
        let goodEntry = entry()
        let port = live()
        XCTAssertTrue(UnassignedDFUDiagnosis.targets(
            devices: [observed()], livePorts: [port],
            calibrationPorts: [goodEntry],
            portReadState: .success(at: Date())).isEmpty)

        XCTAssertEqual(UnassignedDFUDiagnosis.reason(
            for: observed(location: ""), livePorts: [port],
            calibrationPorts: [goodEntry],
            portReadState: .success(at: Date())), .noLocation)

        XCTAssertEqual(UnassignedDFUDiagnosis.reason(
            for: observed(), livePorts: [port], calibrationPorts: [goodEntry],
            portReadState: .failed(reason: "ioreg", at: Date())), .portReadFailed)

        XCTAssertEqual(UnassignedDFUDiagnosis.reason(
            for: observed(), livePorts: [port], calibrationPorts: [goodEntry],
            portReadState: .success(at: Date().addingTimeInterval(-30))), .portReadStale)

        XCTAssertEqual(UnassignedDFUDiagnosis.reason(
            for: observed(), livePorts: [], calibrationPorts: [goodEntry],
            portReadState: .success(at: Date())), .noLivePorts)

        XCTAssertEqual(UnassignedDFUDiagnosis.reason(
            for: observed(), livePorts: [port], calibrationPorts: [],
            portReadState: .success(at: Date())), .noCalibrationLocation)

        XCTAssertEqual(UnassignedDFUDiagnosis.reason(
            for: observed(), livePorts: [port],
            calibrationPorts: [entry(location: "", controller: nil, portNumber: nil)],
            portReadState: .success(at: Date())), .locationEmpty)

        XCTAssertEqual(UnassignedDFUDiagnosis.reason(
            for: observed(), livePorts: [port],
            calibrationPorts: [entry(rid: "3")],
            portReadState: .success(at: Date())), .calibrationMismatch)

        let ambiguousPorts = [
            live(controller: "c1"), live(controller: "c2"), live(controller: "c3")
        ]
        XCTAssertEqual(UnassignedDFUDiagnosis.reason(
            for: observed(), livePorts: ambiguousPorts,
            calibrationPorts: [entry(controller: nil, portNumber: nil)],
            portReadState: .success(at: Date())), .ambiguousLivePort)
    }

    func testAutoSelectionRequiresSingleAssignedTarget() {
        let assigned = target(ecid: "A1", portKey: "c1:2")
        let unassigned = target(ecid: "A2", portKey: nil)
        XCTAssertEqual(RestoreTargetAutoSelection.autoSelectedID(
            in: [assigned], currentlySelected: nil), "A1")
        XCTAssertNil(RestoreTargetAutoSelection.autoSelectedID(
            in: [unassigned], currentlySelected: nil))
        XCTAssertNil(RestoreTargetAutoSelection.autoSelectedID(
            in: [assigned, target(ecid: "A3", portKey: "c1:3")],
            currentlySelected: nil))
        XCTAssertNil(RestoreTargetAutoSelection.autoSelectedID(
            in: [assigned], currentlySelected: "A1"))
    }

    func testDisabledPortCannotBeSelectedAndHiddenDFUCanBeEnabled() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("r8-device-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let calibration = CalibrationStore(
            testingDocument: CalibrationDocument(
                models: [], ports: [entry()], selectedPort: ""),
            fileURL: directory.appendingPathComponent("calibration.json"))
        let port = live()
        let model = DeviceControlModel(
            calibration: calibration, livePorts: [port], startLiveWork: false)
        model.hostPortReadHandler = { .success([port]) }
        model.refreshPorts()
        // P1-3：refreshPorts 已异步化；等待本次读取完成再断言。
        for _ in 0..<400 where model.selectedLiveKey != port.id {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(model.selectedLiveKey, port.id)
        model.observedDevices = [observed()]
        XCTAssertEqual(model.orderedDisplayPorts.count, 1)
        XCTAssertTrue(model.hiddenDFUTargets.isEmpty)

        let target = try XCTUnwrap(model.observedPortKey(for: observed()))
        XCTAssertEqual(target, port.id)
        let entryID = try XCTUnwrap(calibration.ports.first?.id)
        XCTAssertTrue(model.setPortEnabled(entryID: entryID, enabled: false))
        XCTAssertNil(model.selectedLivePort)
        XCTAssertTrue(model.orderedDisplayPorts.isEmpty)
        XCTAssertEqual(model.hiddenDFUTargets.count, 1)
        XCTAssertEqual(calibration.selectedPort, "")
        XCTAssertEqual(model.selectedLiveKey, "")

        let hidden = try XCTUnwrap(model.hiddenDFUTargets.first)
        model.enableHiddenPort(hidden)
        for _ in 0..<400 where model.selectedLiveKey != port.id {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(model.isPortEnabled(port))
        XCTAssertTrue(model.hiddenDFUTargets.isEmpty)
        XCTAssertEqual(model.selectedLiveKey, port.id)
    }

    func testR8CopyTranslatesInFourLanguages() {
        let defaults = UserDefaults.standard
        let prior = defaults.object(forKey: "ui.languageMode")
        defer {
            if let prior { defaults.set(prior, forKey: "ui.languageMode") }
            else { defaults.removeObject(forKey: "ui.languageMode") }
        }
        let keys = [
            "隐藏端口有 DFU", "全部启用端口", "检测到未归属 DFU / Recovery 设备",
            "端口与设备详情", "端口未归属（未校准）", "请选择目标",
            "设置 → 端口校准", "打开端口校准", "复制 location",
            "前往固件与恢复", "从 live 端口填入", "预填草稿",
            "主机端口读取失败，不能判定校准状态。",
        ]
        for code in ["zh-Hant", "en", "ja", "ko"] {
            defaults.set(code, forKey: "ui.languageMode")
            for key in keys {
                XCTAssertNotEqual(L10n.t(key), key, "\(code) missing R8 translation for \(key)")
            }
        }
    }

    func testPortStatusSummaryUsesCompactThreshold() {
        XCTAssertFalse(EnabledPortStatusSummary(total: 3, dfu: 1).isCompact)
        XCTAssertTrue(EnabledPortStatusSummary(total: 4, dfu: 0).isCompact)
        XCTAssertTrue(EnabledPortStatusSummary(total: 6, dfu: 1).isCompact)
    }

    func testR75LegacyTripletAndOldBackendPairsRecognized() {
        XCTAssertTrue(KnownHelperManifest.isKnownLegacyTriplet(
            helper: KnownHelperManifest.r75HelperSHA256,
            backend: KnownHelperManifest.r75BackendSHA256,
            plist: KnownHelperManifest.r75PlistSHA256))
        XCTAssertTrue(KnownHelperManifest.isKnownLegacyTriplet(
            helper: KnownHelperManifest.r75HelperSHA256,
            backend: "b03160fd14e0424a180c460f4fdd142767fdf8d26bdef0e7a1f1f7b01ad4d418",
            plist: KnownHelperManifest.r75PlistSHA256))
        XCTAssertTrue(KnownHelperManifest.isKnownLegacyTriplet(
            helper: KnownHelperManifest.r75HelperSHA256,
            backend: "7105ddd2ce10f735d86747068c68749bce728f5a50502b6d093b2957a69dba25",
            plist: KnownHelperManifest.r75PlistSHA256))
        XCTAssertTrue(KnownHelperManifest.isKnownLegacyTriplet(
            helper: KnownHelperManifest.expectedCurrentHelperSHA256,
            backend: "b03160fd14e0424a180c460f4fdd142767fdf8d26bdef0e7a1f1f7b01ad4d418",
            plist: KnownHelperManifest.expectedCurrentPlistSHA256))
        XCTAssertEqual(
            KnownHelperManifest.classifyHelper(sha256: KnownHelperManifest.r75HelperSHA256),
            .knownLegacy)
    }
}
