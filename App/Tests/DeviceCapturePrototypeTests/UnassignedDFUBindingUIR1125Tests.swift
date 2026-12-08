import XCTest
@testable import DeviceCapturePrototype
import Foundation

/// R11.25 子任务 3：未归属 DFU 端口绑定 UI 接线。
///
/// 覆盖：绑定写入与持久化、解绑清除、重复 / 冲突保护、投影字段
/// （ECID / USB location / 推测接口 / 已配置物理端口）以及
/// `MinimalWorkbenchView.swift` 的源码结构接线（accessibilityIdentifier +
/// 文案键）。全部为无硬件、无 GUI 测试；不发送任何设备指令。
@MainActor
final class UnassignedDFUBindingUIR1125Tests: XCTestCase {

    // MARK: - Fixtures

    private func makeCalibrationFile() throws -> (url: URL, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "r1125-unassigned-binding-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        return (directory.appendingPathComponent("calibration.json"), directory)
    }

    private func makeModel(
        document: CalibrationDocument = .initial,
        livePorts: [LiveHostPort] = [],
        url: URL
    ) -> DeviceControlModel {
        let store = CalibrationStore(
            testingDocument: document, fileURL: url)
        return DeviceControlModel(
            calibration: store,
            livePorts: livePorts,
            persistPortSelection: false,
            startLiveWork: false)
    }

    private func entry(
        _ slot: String,
        in ports: [PortCalibrationEntry]
    ) -> PortCalibrationEntry? {
        ports.first { $0.physicalPort == slot }
    }

    private func persistedDocument(at url: URL) throws -> CalibrationDocument {
        try JSONDecoder().decode(
            CalibrationDocument.self, from: Data(contentsOf: url))
    }

    private func dfuDevice(
        location: String,
        ecid: String? = "0012682E0CFB401E"
    ) -> ObservedDevice {
        ObservedDevice(
            id: ecid.map { "ecid:\($0)" } ?? "usb:\(location)",
            ecid: ecid,
            mode: .dfu,
            locationID: location,
            product: "Apple Mobile Device (DFU Mode)",
            serial: ecid.map { "ECID:\($0)" } ?? "ECID:UNKNOWN")
    }

    private func target(
        location: String = "03100000",
        ecid: String? = "0012682E0CFB401E",
        reason: UnassignedDFUReason = .noCalibrationLocation
    ) -> UnassignedDFUTarget {
        UnassignedDFUTarget(
            device: dfuDevice(location: location, ecid: ecid),
            reason: reason)
    }

    private func readSource(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(
            contentsOf: root.appendingPathComponent(relative),
            encoding: .utf8)
    }

    private func sourceSlice(
        _ source: String,
        from start: String,
        to end: String
    ) throws -> String {
        let startRange = try XCTUnwrap(source.range(of: start))
        let endRange = try XCTUnwrap(
            source.range(
                of: end,
                range: startRange.upperBound..<source.endIndex))
        return String(source[startRange.lowerBound..<endRange.lowerBound])
    }

    // MARK: - 绑定写入 + 持久化

    func testBindingWritesLocationToExistingPortAndPersists() throws {
        let (url, directory) = try makeCalibrationFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = makeModel(url: url)
        let store = model.calibration

        let originalLeft1 = try XCTUnwrap(entry("left1", in: store.ports))
        let countBefore = store.ports.count

        let outcome = model.bindUnassignedDFULocationOutcome(
            "0x03100000", toExistingPhysicalPort: "left1")

        XCTAssertEqual(outcome, .bound(slot: "left1"))
        let bound = try XCTUnwrap(entry("left1", in: store.ports))
        XCTAssertEqual(bound.id, originalLeft1.id, "绑定必须更新既有行，不能新建行")
        XCTAssertEqual(bound.location, "03100000")
        XCTAssertEqual(bound.rid, "0", "绑定必须保留原 RID")
        XCTAssertEqual(bound.label, originalLeft1.label)
        XCTAssertEqual(bound.side, originalLeft1.side)
        XCTAssertEqual(store.ports.count, countBefore)
        XCTAssertFalse(
            store.ports.contains { $0.physicalPort.hasPrefix("dfu-") },
            "不得新增合成 dfu-<location> 占位行")

        // 只读属主查询与持久化同步刷新。
        XCTAssertEqual(model.unassignedDFULocationOwnerSlot("0x03100000"), "left1")
        let persisted = try persistedDocument(at: url)
        XCTAssertEqual(entry("left1", in: persisted.ports)?.location, "03100000")
        XCTAssertEqual(entry("left1", in: persisted.ports)?.rid, "0")
        XCTAssertEqual(persisted.ports.count, countBefore)
    }

    // MARK: - 冲突 / 解绑 / 重复保护

    func testOccupiedLocationFailsClosedThenUnbindClearsAndRebindSucceeds() throws {
        let (url, directory) = try makeCalibrationFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = makeModel(url: url)
        let store = model.calibration
        let before = store.ports

        // 默认 left2 占用 01100000；把同一 location 绑到 left1 会让解析不唯一。
        let occupied = model.bindUnassignedDFULocationOutcome(
            "01100000", toExistingPhysicalPort: "left1")
        XCTAssertEqual(occupied, .slotOccupied(bySlot: "left2"))
        XCTAssertEqual(store.ports, before, "冲突时不得写入任何端口行")
        XCTAssertEqual(
            UnassignedDFUBindingOutcomeText.occupiedSlot(for: occupied),
            "left2")
        XCTAssertEqual(model.unassignedDFULocationOwnerSlot("01100000"), "left2")

        XCTAssertTrue(model.unbindUnassignedDFULocation("01100000"))
        let cleared = try XCTUnwrap(entry("left2", in: store.ports))
        XCTAssertEqual(cleared.location, "", "解绑只清空 location")
        XCTAssertEqual(cleared.rid, "1", "解绑不得改动 RID")
        XCTAssertEqual(cleared.label, "左侧下方", "解绑不得改动标签")
        XCTAssertEqual(store.ports.count, before.count)
        XCTAssertEqual(
            entry("left2", in: try persistedDocument(at: url).ports)?.location,
            "")

        // 重复解绑安全失败，且不再改动文件。
        let bytesAfterUnbind = try Data(contentsOf: url)
        XCTAssertFalse(
            model.unbindUnassignedDFULocation("01100000"),
            "重复解绑必须返回 false")
        XCTAssertEqual(try Data(contentsOf: url), bytesAfterUnbind)

        // 冲突解除后，同一 location 可以绑定到另一个现有物理端口。
        XCTAssertEqual(
            model.bindUnassignedDFULocationOutcome(
                "01100000", toExistingPhysicalPort: "left1"),
            .bound(slot: "left1"))
        XCTAssertEqual(
            entry("left1", in: model.calibration.ports)?.location,
            "01100000")
        XCTAssertEqual(
            model.unassignedDFULocationOwnerSlot("01100000"),
            "left1")
    }

    func testUnbindRemovesLegacySyntheticPlaceholderOnly() throws {
        let (url, directory) = try makeCalibrationFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let placeholder = PortCalibrationEntry(
            physicalPort: "dfu-03100000", location: "03100000",
            label: "未归属 DFU", rid: "", side: "左侧")
        let document = CalibrationDocument(
            models: [], ports: CalibrationDocument.initial.ports + [placeholder],
            selectedPort: "left2")
        let model = makeModel(document: document, url: url)
        let store = model.calibration
        let physicalBefore = store.ports.filter {
            !UnassignedDFULocationBinding.isSyntheticPlaceholder($0)
        }

        XCTAssertTrue(model.unbindUnassignedDFULocation("0x03100000"))

        XCTAssertFalse(
            store.ports.contains { $0.physicalPort.hasPrefix("dfu-") },
            "解除归属必须清掉旧合成占位行")
        XCTAssertEqual(
            store.ports.filter {
                !UnassignedDFULocationBinding.isSyntheticPlaceholder($0)
            },
            physicalBefore,
            "真实物理端口行一律不得删除或改写")
        XCTAssertEqual(
            model.unassignedDFULocationOwnerSlot("03100000"), nil)
    }

    // MARK: - 其余失败分支

    func testBindingReportsInvalidMissingAndNotBindableWithoutWriting() throws {
        let (url, directory) = try makeCalibrationFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = makeModel(url: url)
        let store = model.calibration

        XCTAssertEqual(
            model.bindUnassignedDFULocationOutcome(
                "", toExistingPhysicalPort: "left1"),
            .invalidLocation)
        XCTAssertEqual(
            model.bindUnassignedDFULocationOutcome(
                "   ", toExistingPhysicalPort: "left1"),
            .invalidLocation)
        XCTAssertEqual(
            model.bindUnassignedDFULocationOutcome(
                "03100000", toExistingPhysicalPort: "right9"),
            .slotMissing(slot: "right9"))
        XCTAssertEqual(
            model.bindUnassignedDFULocationOutcome(
                "03100000", toExistingPhysicalPort: "  "),
            .slotMissing(slot: ""))

        // 停用行不可绑定：candidates 不列出，直接调用也必须失败。
        let left1Index = try XCTUnwrap(
            store.ports.firstIndex { $0.physicalPort == "left1" })
        store.ports[left1Index].isEnabled = false
        let disabledSnapshot = store.ports
        XCTAssertEqual(
            model.bindUnassignedDFULocationOutcome(
                "03100000", toExistingPhysicalPort: "left1"),
            .slotNotBindable(slot: "left1"))
        XCTAssertEqual(store.ports, disabledSnapshot)
        XCTAssertFalse(
            model.candidateExistingPortsForUnassignedLocation
                .contains { $0.physicalPort == "left1" },
            "停用行不得出现在绑定菜单候选中")

        // 无数字 RID 的行同样不可绑定。
        store.ports.append(PortCalibrationEntry(
            physicalPort: "spare1", location: "", label: "备用",
            rid: "n/a", side: "左侧"))
        let ridSnapshot = store.ports
        XCTAssertEqual(
            model.bindUnassignedDFULocationOutcome(
                "03100000", toExistingPhysicalPort: "spare1"),
            .slotNotBindable(slot: "spare1"))
        XCTAssertEqual(store.ports, ridSnapshot)
        XCTAssertFalse(
            model.candidateExistingPortsForUnassignedLocation
                .contains { $0.physicalPort == "spare1" },
            "无数字 RID 的行不得出现在绑定菜单候选中")
    }

    func testActionInFlightBlocksBindingAndUnbinding() throws {
        let (url, directory) = try makeCalibrationFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = makeModel(url: url)
        let store = model.calibration
        let before = store.ports

        model.actionInFlight = true
        XCTAssertEqual(
            model.bindUnassignedDFULocationOutcome(
                "03100000", toExistingPhysicalPort: "left1"),
            .slotNotBindable(slot: "left1"))
        XCTAssertFalse(model.unbindUnassignedDFULocation("01100000"))
        XCTAssertEqual(store.ports, before, "设备操作进行中不得改校准")

        model.actionInFlight = false
        XCTAssertEqual(
            model.bindUnassignedDFULocationOutcome(
                "03100000", toExistingPhysicalPort: "left1"),
            .bound(slot: "left1"))
    }

    // MARK: - 绑定后未归属列表刷新

    func testBindingResolvesTargetAndUnbindRestoresUnassignedState() throws {
        let (url, directory) = try makeCalibrationFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let live = [
            LiveHostPort(
                controller: "AppleHPMDevice", portNumber: 1, rid: 0)
        ]
        let model = makeModel(livePorts: live, url: url)
        model.observedDevices = [dfuDevice(location: "03100000")]

        XCTAssertEqual(model.unassignedDFUTargets.count, 1)
        XCTAssertEqual(
            model.unassignedDFUTargets.first?.reason,
            .noCalibrationLocation)

        XCTAssertEqual(
            model.bindUnassignedDFULocationOutcome(
                "03100000", toExistingPhysicalPort: "left1"),
            .bound(slot: "left1"))
        XCTAssertTrue(
            model.unassignedDFUTargets.isEmpty,
            "绑定成功后解析唯一，未归属列表必须立即刷新为空")

        XCTAssertTrue(model.unbindUnassignedDFULocation("03100000"))
        XCTAssertEqual(
            model.unassignedDFUTargets.count, 1,
            "解绑后设备必须重新出现在未归属列表")
    }

    // MARK: - 投影：ECID / USB location / 推测接口 / 仅已配置端口

    private func makeProjection(
        targets: [UnassignedDFUTarget],
        livePorts: [LiveHostPort] = [],
        calibrationPorts: [PortCalibrationEntry] = CalibrationDocument.initial.ports,
        blockedReasonKey: String? = nil
    ) -> UnassignedDFUBindingCardProjection {
        UnassignedDFUBindingPresentation.card(
            targets: targets,
            livePorts: livePorts,
            candidatePorts: UnassignedDFULocationBinding.candidates(
                in: calibrationPorts),
            calibrationPorts: calibrationPorts,
            blockedReasonKey: blockedReasonKey)
    }

    func testCardProjectionShowsECIDLocationAndOnlyConfiguredPorts() {
        let projection = makeProjection(targets: [target()])
        XCTAssertEqual(projection.targets.count, 1)
        XCTAssertNil(projection.blockedReasonKey)

        let card = projection.targets[0]
        XCTAssertEqual(card.ecidText, "ECID 0012682E0CFB401E")
        XCTAssertEqual(card.locationText, "USB location 03100000")
        XCTAssertEqual(card.modeTitle, "DFU")
        XCTAssertEqual(card.reasonKey, UnassignedDFUReason.noCalibrationLocation.localizationKey)
        XCTAssertEqual(card.portOptions.map(\.physicalPort), ["left1", "left2", "right1"],
                       "绑定菜单只列默认配置的现有物理端口")
        XCTAssertEqual(card.portOptions.map(\.rid), ["0", "1", "2"])
        XCTAssertFalse(
            card.portOptions.contains { $0.physicalPort.hasPrefix("dfu-") },
            "不得伪造合成端口")
        XCTAssertTrue(card.canBind)
        XCTAssertNil(card.ownerSlot)
        XCTAssertEqual(card.inferredInterfaceKey,
                       UnassignedDFUBindingText.inferredNoneKey)
        XCTAssertNil(card.inferredInterfaceDetail)
    }

    func testCardProjectionShowsMissingECIDExplicitly() {
        let projection = makeProjection(
            targets: [target(ecid: nil)])
        XCTAssertEqual(
            projection.targets[0].ecidText,
            UnassignedDFUBindingText.ecidMissingKey)
    }

    func testBlockedProjectionDisablesBinding() {
        let projection = makeProjection(
            targets: [target()],
            blockedReasonKey: UnassignedDFUBindingText.blockedByRestoreKey)
        XCTAssertEqual(
            projection.blockedReasonKey,
            UnassignedDFUBindingText.blockedByRestoreKey)
        XCTAssertFalse(projection.targets[0].canBind,
                       "Restore 进行中 / 设备操作中不得开放绑定")
        XCTAssertFalse(projection.targets[0].portOptions.isEmpty,
                       "禁用绑定不等于隐藏已配置端口")
    }

    // MARK: - 推测接口只使用已有只读证据

    func testInferredInterfaceUsesCalibrationEvidenceWhenLocationIsClaimed() {
        let claimed = PortCalibrationEntry(
            physicalPort: "left2", location: "03100000",
            label: "左侧下方", rid: "1", side: "左侧")
        let inference = UnassignedDFUBindingPresentation.inferredInterface(
            location: "0x03100000",
            livePorts: [],
            calibrationPorts: CalibrationDocument.initial.ports + [claimed])
        XCTAssertEqual(
            inference.key,
            UnassignedDFUBindingText.inferredFromCalibrationKey)
        XCTAssertEqual(inference.detail, "左侧下方 · left2")

        // 校准行 location 命中时，属主也同步显示，供一键解除归属。
        let projection = makeProjection(
            targets: [target()],
            calibrationPorts: CalibrationDocument.initial.ports + [claimed])
        XCTAssertEqual(projection.targets[0].ownerSlot, "left2")
    }

    func testInferredInterfaceUsesLiveLinkEvidenceOnlyWithoutCalibrationRow() {
        let live = LiveHostPort(
            controller: "AppleHPMDevice",
            portNumber: 2,
            rid: 1,
            link: HostPortLink(portLocation: "0x03100000"))
        let inference = UnassignedDFUBindingPresentation.inferredInterface(
            location: "03100000",
            livePorts: [live],
            calibrationPorts: CalibrationDocument.initial.ports)
        XCTAssertEqual(
            inference.key,
            UnassignedDFUBindingText.inferredFromLiveKey)
        // 默认校准行没有 controller/PortNumber，不能按 RID 猜测；回退到
        // 主机端口的只读原始标题，仍标注「仅供核对」。
        XCTAssertEqual(inference.detail, "AppleHPMDevice · P2 · RID 1")
    }

    func testInferredInterfaceAmbiguousAndMissingAreExplicit() {
        let liveA = LiveHostPort(
            controller: "AppleHPMDevice", portNumber: 1, rid: 0,
            link: HostPortLink(portLocation: "03100000"))
        let liveB = LiveHostPort(
            controller: "AppleHPMDevice", portNumber: 2, rid: 1,
            link: HostPortLink(portLocation: "03100000"))
        let ambiguous = UnassignedDFUBindingPresentation.inferredInterface(
            location: "03100000",
            livePorts: [liveA, liveB],
            calibrationPorts: CalibrationDocument.initial.ports)
        XCTAssertEqual(
            ambiguous.key,
            UnassignedDFUBindingText.inferredAmbiguousKey)
        XCTAssertNil(ambiguous.detail)

        let missing = UnassignedDFUBindingPresentation.inferredInterface(
            location: "",
            livePorts: [liveA],
            calibrationPorts: CalibrationDocument.initial.ports)
        XCTAssertEqual(missing.key, UnassignedDFUBindingText.inferredNoneKey)
    }

    // MARK: - 结果文案映射

    func testOutcomeTextMapsEveryFailureToItsOwnMessage() {
        typealias Outcome = DeviceControlModel.UnassignedDFUBindingOutcome
        let cases: [(Outcome, String)] = [
            (.bound(slot: "left1"), UnassignedDFUBindingText.boundKey),
            (.invalidLocation, UnassignedDFUBindingText.invalidLocationKey),
            (.slotMissing(slot: "left1"), UnassignedDFUBindingText.slotMissingKey),
            (.slotNotBindable(slot: "left1"), UnassignedDFUBindingText.slotNotBindableKey),
            (.slotOccupied(bySlot: "left2"), UnassignedDFUBindingText.slotOccupiedKey),
        ]
        XCTAssertEqual(
            Set(cases.map { UnassignedDFUBindingOutcomeText.messageKey(for: $0.0) }).count,
            cases.count,
            "五种结果必须有互不相同的明确文案键")
        for (outcome, key) in cases {
            XCTAssertEqual(
                UnassignedDFUBindingOutcomeText.messageKey(for: outcome), key)
        }
        XCTAssertEqual(
            UnassignedDFUBindingOutcomeText.boundSlot(for: .bound(slot: "left1")),
            "left1")
        XCTAssertTrue(UnassignedDFUBindingOutcomeText.isSuccess(.bound(slot: "left1")))
        XCTAssertFalse(UnassignedDFUBindingOutcomeText.isSuccess(.invalidLocation))
        XCTAssertNil(
            UnassignedDFUBindingOutcomeText.occupiedSlot(for: .slotMissing(slot: "left1")))
    }

    func testFeedbackCarriesOccupiedSlotForOneClickUnbind() {
        let bound = UnassignedDFUBindingOutcomeText.feedback(
            for: .bound(slot: "left1"),
            location: "03100000",
            targetID: "ecid:test")
        XCTAssertEqual(bound.kind, .success)
        XCTAssertEqual(bound.messageKey, UnassignedDFUBindingText.boundKey)
        XCTAssertEqual(bound.detail, "03100000 → left1")
        XCTAssertNil(bound.occupiedSlot)

        let conflict = UnassignedDFUBindingOutcomeText.feedback(
            for: .slotOccupied(bySlot: "left2"),
            location: "01100000",
            targetID: "ecid:test")
        XCTAssertEqual(conflict.kind, .warning)
        XCTAssertEqual(conflict.messageKey, UnassignedDFUBindingText.slotOccupiedKey)
        XCTAssertEqual(conflict.occupiedSlot, "left2",
                       "冲突反馈必须带被占用端口，UI 据此显示一键解除归属")
        XCTAssertEqual(conflict.location, "01100000")

        let unbindDone = UnassignedDFUBindingOutcomeText.unbindFeedback(
            didUnbind: true, location: "01100000", targetID: "ecid:test")
        XCTAssertEqual(unbindDone.kind, .success)
        XCTAssertEqual(
            unbindDone.messageKey, UnassignedDFUBindingText.unbindDoneKey)
        XCTAssertNil(unbindDone.occupiedSlot)

        let nothing = UnassignedDFUBindingOutcomeText.unbindFeedback(
            didUnbind: false, location: "01100000", targetID: "ecid:test")
        XCTAssertEqual(nothing.kind, .info)
        XCTAssertEqual(
            nothing.messageKey, UnassignedDFUBindingText.unbindNothingKey)
    }

    // MARK: - 源码结构接线（accessibilityIdentifier + 文案键）

    func testBindingCardIsWiredIntoPortPageBetweenIdentityAndBanners() throws {
        let workbench = try readSource(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        let body = try sourceSlice(
            workbench,
            from: "portPageHeader",
            to: "densityPickerRow")
        let identity = try XCTUnwrap(body.range(of: "portIdentityCard("))
        let binding = try XCTUnwrap(body.range(of: "unassignedDFUBindingSection"))
        let prewarm = try XCTUnwrap(body.range(of: "firmwarePrewarmCard"))
        XCTAssertLessThan(
            identity.lowerBound, binding.lowerBound,
            "未归属 DFU 绑定卡必须跟在身份卡之后")
        XCTAssertLessThan(
            binding.lowerBound, prewarm.lowerBound,
            "绑定卡必须位于端口页概览卡片区，不与设备树/详情混杂")
        XCTAssertTrue(workbench.contains("private struct UnassignedDFUBindingCard: View"))
        XCTAssertEqual(
            workbench.components(
                separatedBy: "UnassignedDFUBindingA11y.card"
            ).count - 1,
            1,
            "绑定卡识别符必须唯一")
        XCTAssertFalse(
            workbench.contains("TimelineView"),
            "不新增 TimelineView")
    }

    func testBindingCardUsesModelBindingAPIsAndSharedTextKeys() throws {
        let workbench = try readSource(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        let helper = try readSource(
            "Sources/DeviceCapturePrototype/UnassignedDFU.swift")

        // 只调用模型层已落地的绑定/解绑/候选 API，不自行改校准。
        XCTAssertTrue(workbench.contains("device.bindUnassignedDFULocationOutcome("))
        XCTAssertTrue(workbench.contains("device.unbindUnassignedDFULocation("))
        XCTAssertTrue(
            workbench.contains("device.candidateExistingPortsForUnassignedLocation"),
            "绑定菜单候选必须来自模型的已配置物理端口查询")
        XCTAssertTrue(workbench.contains("UnassignedDFUBindingPresentation.card("))
        XCTAssertTrue(workbench.contains("UnassignedDFUBindingOutcomeText.feedback("))
        XCTAssertTrue(workbench.contains("UnassignedDFUBindingText.unbindKey"))
        XCTAssertTrue(workbench.contains("feedback.occupiedSlot"))

        // 刷新与持久化：卡片观察校准存储，动作后模型自行 save()。
        XCTAssertTrue(workbench.contains(
            "@EnvironmentObject private var calibration: CalibrationStore"))
        XCTAssertTrue(workbench.contains(
            "onChange(of: projection.targets.map(\\.id))"))

        // 窄窗 / 130% 缩放不横向溢出：允许换行、随缩放算尺寸、无固定大宽度。
        XCTAssertTrue(workbench.contains("ViewThatFits(in: .horizontal)"))
        XCTAssertTrue(workbench.contains(
            "PortDeviceZoomMetrics.scaled(value, scale: zoomScale)"))
        XCTAssertTrue(workbench.contains(
            "PortDeviceZoomMetrics.fontSize(baseSize, scale: zoomScale)"))
        XCTAssertTrue(workbench.contains(".fixedSize(horizontal: false, vertical: true)"))
        XCTAssertTrue(workbench.contains(".lineLimit("))

        // 标识符与文案键集中在 UnassignedDFU.swift，视图只引用常量。
        XCTAssertTrue(helper.contains("enum UnassignedDFUBindingA11y"))
        XCTAssertTrue(helper.contains("enum UnassignedDFUBindingText"))
        XCTAssertTrue(helper.contains("static let bindMenuKey = \"绑定到指定物理端口\""))
        XCTAssertTrue(helper.contains("static let unbindKey = \"解除归属\""))
        XCTAssertTrue(helper.contains("static let slotOccupiedKey"))
        XCTAssertTrue(helper.contains("static let ecidPrefix"))
        XCTAssertTrue(helper.contains("static let locationPrefix"))
        XCTAssertTrue(helper.contains("static let inferredInterfacePrefix"))
        XCTAssertTrue(helper.contains("static func scoped("))
        XCTAssertFalse(
            helper.contains("var body: some View"),
            "UnassignedDFU.swift 只放纯投影/辅助属性，不放视图")
    }

    func testBindingCardHasAccessibilityIdentifiersForEveryAction() throws {
        let workbench = try readSource(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        // 固定元素：识别符直接挂在控件上。
        for identifier in [
            "UnassignedDFUBindingA11y.card",
            "UnassignedDFUBindingA11y.title",
            "UnassignedDFUBindingA11y.subtitle",
            "UnassignedDFUBindingA11y.feedback",
            "UnassignedDFUBindingA11y.openCalibration",
            "UnassignedDFUBindingA11y.noCandidates",
        ] {
            XCTAssertTrue(
                workbench.contains(".accessibilityIdentifier(\(identifier)"),
                "缺少可访问性标识接线：\(identifier)")
        }
        // 按目标/端口动态生成的元素：标识前缀必须全部经 scoped 展开。
        XCTAssertTrue(workbench.contains(
            ".accessibilityIdentifier(UnassignedDFUBindingA11y.scoped("))
        for prefix in [
            "UnassignedDFUBindingA11y.ecidPrefix",
            "UnassignedDFUBindingA11y.locationPrefix",
            "UnassignedDFUBindingA11y.inferredInterfacePrefix",
            "UnassignedDFUBindingA11y.reasonPrefix",
            "UnassignedDFUBindingA11y.ownerPrefix",
            "UnassignedDFUBindingA11y.bindMenuPrefix",
            "UnassignedDFUBindingA11y.bindOptionPrefix",
            "UnassignedDFUBindingA11y.unbindPrefix",
        ] {
            XCTAssertTrue(
                workbench.contains(prefix),
                "缺少按目标生成的标识前缀接线：\(prefix)")
        }
        // 识别符必须唯一解析到同一常量，而不是复制字符串。
        XCTAssertFalse(
            workbench.contains("unassigned-dfu-bind-menu-"),
            "不得在视图里复制识别符字面量")
    }
}
