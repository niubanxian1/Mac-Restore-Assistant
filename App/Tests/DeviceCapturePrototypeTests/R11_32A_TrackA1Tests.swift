import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.32A Track A1 真行为单测。
///
/// 覆盖合同 A1-2 / A1-3 / A1-4 / A1-5 / A1-6 / A1-7：
/// - 逆序/重叠采样仲裁 → 仅灯降级未知、保留卡不被误清；
/// - 展示保留门禁不续期心跳/ECID/端口/连接代际；
/// - PD 独立归属 3 例（纯 PD / 同号跨 controller 不完整 / 供电扩展坞同时有数据）；
/// - 双机并行快捷卡/端口列表严格按口绑定（不串显、不误取消）；
/// - 实时日志展开偏好、已用时/参考剩余格式化（无参考不伪造）；
/// - 字号阶梯持久化 + 顶栏存储卷胶囊三态；
/// - A1-7 RSD 10 分钟死等守卫正反两例（0.2s 可注入宽限窗口）。
///
/// 全部为确定性契约：不依赖真实 USB 设备、不睡眠、不启动真实进程、不写用户目录。
final class R11_32A_TrackA1Tests: XCTestCase {

    // MARK: - 固定时钟 / 任务夹具

    private let baseWallTime = Date(timeIntervalSince1970: 1_770_000_000)
    private let baseUptime: TimeInterval = 1_000

    private func point(_ seconds: TimeInterval) -> RestoreLifecycleTimePoint {
        RestoreLifecycleClock.now(
            wallTime: baseWallTime.addingTimeInterval(seconds),
            systemUptime: baseUptime + seconds)
    }

    private func makeTarget(
        portKey: String? = "port-a",
        ecid: String = "0000000000000001",
        chipID: Int? = 0x6040
    ) -> RestoreTarget {
        RestoreTarget(
            ecid: 1, canonicalHex: ecid,
            productType: "Mac16,8", deviceClass: "j614sap",
            boardID: 4, chipID: chipID, locationID: "01100000",
            connectionGeneration: 1, portKey: portKey,
            portDisplayName: "左侧下方", mode: .dfu,
            displayName: "Mac16,8")
    }

    private func makeTask(
        attemptID: UUID = UUID(),
        portKey: String? = "port-a",
        outcome: RestoreOutcome? = nil,
        overallFraction: Double? = nil
    ) -> RestoreTaskSnapshot {
        let lifecycle = RestoreLifecycleTimes(userConfirmed: point(0))
        var snapshot = RestoreTaskSnapshot(
            id: UUID(), attemptID: attemptID,
            target: makeTarget(portKey: portKey),
            ipswURL: URL(
                fileURLWithPath: "/tmp/UniversalMac_26.1_25B78_Restore.ipsw"),
            ipswIdentity: nil, firmwareLibraryEntryID: nil,
            buildManifestSHA256: "", wholeFileSHA256: nil,
            rawOutputDirectory: nil, metadata: nil,
            compatibility: HardwareCompatibility(
                status: .unverified, message: ""),
            rlmStatus: .notRequested, rlmOwnership: .notRequested,
            rlmFinalizedAt: nil, rlmDrainDurationSeconds: nil,
            rlmRawLogURL: nil,
            rawPersistencePolicy: RestoreRawPersistencePolicy(
                autoSaveDefault: false, saveThisRun: false,
                destinationDirectory: "", autoMonitorEnabled: false,
                spaceWarningThresholdBytes: nil, retentionPolicy: "none"),
            rawEvidenceStatus: .notRequested,
            lifecycle: lifecycle,
            attemptStage: outcome == nil ? .processRunning : .completed,
            userConfirmedAt: lifecycle.userConfirmed.wallTime,
            phase: outcome == nil ? .restoreActivityObserved : .terminal,
            outcome: outcome,
            stepText: "")
        snapshot.overallFraction = overallFraction
        snapshot.processStartedAt = lifecycle.processLaunched?.wallTime
        return snapshot
    }

    private func interval(
        _ start: UInt64, _ end: UInt64, batch: UInt64
    ) -> MonotonicSampleInterval {
        MonotonicSampleInterval(startNs: start, endNs: end, batchID: batch)
    }

    private func isolatedDefaults() -> (UserDefaults, String) {
        let suite = "mra-r1132a-a1-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    // MARK: - A1-2 逆序/重叠采样冲突仲裁

    /// 复现实机逆序：HPM 先开始 → USB 读到设备 → HPM 最后返回断开。
    /// HPM 区间与 USB 区间重叠/不可排序 ⇒ 只降级灯，不清卡、不续期门禁。
    func testReverseOrderHPMSampleNeverClearsRetainedCard() {
        // HPM 采样 [1000, 5000]，USB 观察 [2000, 2500] 落在其中。
        let hpm = interval(1_000, 5_000, batch: 1)
        let usb = interval(2_000, 2_500, batch: 2)
        XCTAssertFalse(hpm.isOrdered(with: usb),
                       "重叠/覆盖的采样必须先被判为不可排序")

        let state = HostPortLinkConflictArbiter.resolve(
            hpm: .explicitlyDisconnected,
            hpmInterval: hpm,
            usbObservationInterval: usb,
            usbSawDevice: true)
        XCTAssertEqual(state, .insufficientEvidence,
                       "逆序返回的 HPM 断开绝不能凭返回时间清卡")
        XCTAssertFalse(state.isExplicitDisconnect)

        // 通道灯只降级为未知：四路全部 unknown，但槽位能力不降级。
        // 链路字段一个都没读到（只读到能力数组）⇒ 证据不足；能力不得降级。
        let capabilityLink = HostPortLink(
            transportsSupported: ["USB2", "USB3", "Thunderbolt"],
            transportsSupportedState: .provided(
                ["USB2", "USB3", "Thunderbolt"]))
        XCTAssertEqual(capabilityLink.linkState, .insufficientEvidence)
        let permission = PortChannelSnapshotBuilder.snapshot(
            identity: RuntimePortIdentity(
                controller: "100", portNumber: 1),
            link: capabilityLink,
            sampledInterval: hpm)
        XCTAssertEqual(permission.linkState, .insufficientEvidence)
        for channel in PortChannelKind.allCases {
            XCTAssertEqual(permission[channel], .unknown,
                           "证据不足只允许把 \(channel.rawValue) 灯降级为未知")
        }
        XCTAssertEqual(permission.slotCapability.supportsUSB3, true,
                       "槽位能力必须另存，不因证据不足降级")
        XCTAssertEqual(permission.slotCapability.supportsThunderbolt, true)

        // 展示层保留门禁：心跳/ECID/端口/代际都通过时保留并标「待核对」。
        let decision = RetainedCardDisplayGate.decide(
            heartbeatFresh: true,
            ecidMatches: true,
            portKeyMatches: true,
            generationMatches: true,
            arbitration: state,
            hadConflictingEvidence: true)
        XCTAssertEqual(decision.mode, .retainedPendingReview)
        XCTAssertTrue(decision.keepsCard, "冲突时绝不误清保留卡")
        XCTAssertTrue(decision.showsReviewBadge)
        XCTAssertEqual(decision.badgeText, "待核对")

        // 心跳不新鲜：保留只作历史，绝不冒充当前连接（不续期）。
        let stale = RetainedCardDisplayGate.decide(
            heartbeatFresh: false,
            ecidMatches: true,
            portKeyMatches: true,
            generationMatches: true,
            arbitration: state,
            hadConflictingEvidence: true)
        XCTAssertEqual(stale.mode, .retainedStale)
        XCTAssertNotEqual(stale.mode, .current,
                          "展示保留不得绕过/续期新鲜心跳门禁")
        XCTAssertEqual(stale.badgeText, "已过期")

        // ECID/端口/连接代际任一不匹配同样不得续期当前态。
        for (ecid, port, generation) in [
            (false, true, true), (true, false, true), (true, true, false),
        ] {
            let blocked = RetainedCardDisplayGate.decide(
                heartbeatFresh: true,
                ecidMatches: ecid,
                portKeyMatches: port,
                generationMatches: generation,
                arbitration: state,
                hadConflictingEvidence: true)
            XCTAssertEqual(blocked.mode, .retainedStale,
                           "身份门禁未通过时不得显示为当前连接")
        }
    }

    func testOrderedSamplesResolveConflictWithoutGuessing() {
        // USB 观察严格晚于 HPM 采样：以更新的 USB 出现证据为准。
        let olderHPM = interval(1_000, 2_000, batch: 1)
        let newerUSB = interval(3_000, 3_200, batch: 2)
        XCTAssertEqual(
            HostPortLinkConflictArbiter.resolve(
                hpm: .explicitlyDisconnected,
                hpmInterval: olderHPM,
                usbObservationInterval: newerUSB,
                usbSawDevice: true),
            .connected)

        // 同批次交错：不可排序，必须证据不足。
        let sameBatchHPM = interval(1_000, 2_000, batch: 7)
        let sameBatchUSB = interval(3_000, 3_200, batch: 7)
        XCTAssertEqual(
            HostPortLinkConflictArbiter.resolve(
                hpm: .explicitlyDisconnected,
                hpmInterval: sameBatchHPM,
                usbObservationInterval: sameBatchUSB,
                usbSawDevice: true),
            .insufficientEvidence)

        // 缺失区间（来源批次未知）→ 不可排序。
        XCTAssertEqual(
            HostPortLinkConflictArbiter.resolve(
                hpm: .explicitlyDisconnected,
                hpmInterval: nil,
                usbObservationInterval: newerUSB,
                usbSawDevice: true),
            .insufficientEvidence)

        // HPM 更新且严格在 USB 观察之后：没有完整 USB 快照时仍不清卡。
        let newerHPM = interval(4_000, 5_000, batch: 3)
        XCTAssertEqual(
            HostPortLinkConflictArbiter.resolve(
                hpm: .explicitlyDisconnected,
                hpmInterval: newerHPM,
                usbObservationInterval: olderHPM,
                usbSawDevice: true),
            .insufficientEvidence)
    }

    func testExplicitRemovalAndCleanDisconnectStillClear() {
        // 可归属移除事件 → 唯一能直接清卡的事件证据。
        XCTAssertEqual(
            HostPortLinkConflictArbiter.resolve(
                hpm: .insufficientEvidence,
                hpmInterval: nil,
                usbObservationInterval: nil,
                usbSawDevice: false,
                explicitRemovalEvent: true),
            .explicitlyDisconnected)

        // 明确断开且没有任何 USB 出现证据（不存在需要解的冲突）。
        XCTAssertEqual(
            HostPortLinkConflictArbiter.resolve(
                hpm: .explicitlyDisconnected,
                hpmInterval: interval(1_000, 2_000, batch: 1),
                usbObservationInterval: nil,
                usbSawDevice: false),
            .explicitlyDisconnected)

        // 后续完整 USB 快照确认无设备（无 USB 出现证据路径）→ 清卡。
        XCTAssertEqual(
            HostPortLinkConflictArbiter.resolve(
                hpm: .explicitlyDisconnected,
                hpmInterval: interval(1_000, 2_000, batch: 1),
                usbObservationInterval: interval(3_000, 3_100, batch: 2),
                usbSawDevice: false,
                usbCompleteSnapshot: true),
            .explicitlyDisconnected)

        // HPM 肯定证据 + USB 无设备 → 连接（肯定证据优先于旧缺失观察）。
        XCTAssertEqual(
            HostPortLinkConflictArbiter.resolve(
                hpm: .connected,
                hpmInterval: interval(1_000, 2_000, batch: 1),
                usbObservationInterval: nil,
                usbSawDevice: false),
            .connected)

        // HPM 读取失败 + USB 读到设备 → 已连接。
        XCTAssertEqual(
            HostPortLinkConflictArbiter.resolve(
                hpm: .insufficientEvidence,
                hpmInterval: nil,
                usbObservationInterval: interval(3_000, 3_100, batch: 2),
                usbSawDevice: true),
            .connected)
    }

    // MARK: - A1-3 PD 独立归属 3 例

    private func makePanoramaNode(
        _ id: UInt64,
        parent: UInt64?,
        className: String,
        name: String,
        properties: [String: Any] = [:]
    ) -> PanoramaNode {
        PanoramaNode(
            id: id, parentID: parent, name: name,
            className: className, plane: "IOService",
            properties: properties)
    }

    private func makePortTree(
        controllerID: UInt64,
        portID: UInt64,
        contractID: UInt64,
        adapterName: String
    ) -> [PanoramaNode] {
        [
            makePanoramaNode(
                controllerID, parent: nil,
                className: "AppleHPMInterfaceType10",
                name: "AppleHPM"),
            makePanoramaNode(
                portID, parent: controllerID,
                className: "IOPort",
                name: "Port-USB-C@1",
                properties: ["PortNumber": 1, "PortTypeDescription": "USB-C"]),
            makePanoramaNode(
                contractID, parent: portID,
                className: "IOPortFeaturePowerSource",
                name: "PowerSource",
                properties: [
                    "ParentBuiltInPortNumber": 1,
                    "ParentBuiltInPortTypeDescription": "USB-C",
                    "WinningPowerSourceOption": [
                        "Voltage (mV)": 20_000,
                        "Max Current (mA)": 5_000,
                        "Max Power (mW)": 100_000,
                    ],
                    "PowerSourceName": adapterName,
                ]),
        ]
    }

    /// 例 1：没有任何 USB 设备/Hub 节点，只有 PD 供电合同 → 仍必须唯一归属。
    func testPurePowerDeliveryWithoutUSBDeviceIsAttributed() {
        let nodes = makePortTree(
            controllerID: 0xA00, portID: 0xA01, contractID: 0xA02,
            adapterName: "96W USB-C Power Adapter")
        XCTAssertFalse(nodes.contains {
            $0.className.contains("IOUSBHost")
        }, "夹具里不应有任何 USB 设备节点")

        let live = LiveHostPort(
            controller: "a00", portNumber: 1, rid: 1)
        let attribution = PanoramaPhysicalPortFacts.powerDeliveryAttribution(
            nodes: nodes, live: live, availability: .current)
        guard let facts = attribution.facts else {
            return XCTFail("无 USB 节点时 PD 仍必须独立归属，实际 \(attribution)")
        }
        XCTAssertEqual(facts.voltageMillivolts, 20_000)
        XCTAssertEqual(facts.maxCurrentMilliamps, 5_000)
        XCTAssertEqual(facts.maxPowerMilliwatts, 100_000)
        XCTAssertEqual(facts.sourceName, "96W USB-C Power Adapter")
        XCTAssertTrue(facts.isDisplayComplete)
        XCTAssertEqual(attribution.summaryText, "此口检测到 PD 供电")

        // 四路通道快照同时带上独立 PD 归属（与通道灯互不影响）。
        let snapshot = PortChannelSnapshotBuilder.snapshot(
            identity: PanoramaPhysicalPortFacts.identity(
                for: live, nodes: nodes),
            link: HostPortLink(connectionCount: 1, superSpeedActive: false),
            sampledInterval: interval(10, 20, batch: 1),
            powerDelivery: attribution)
        XCTAssertTrue(snapshot.powerDelivery.isUnique)
    }

    /// 例 2：同号跨 controller，且一侧采样不完整 → 绝不误挂。
    func testSamePortNumberAcrossControllersNeverMismatchesWhenSamplingIncomplete() {
        let nodes = makePortTree(
            controllerID: 0xB00, portID: 0xB01, contractID: 0xB02,
            adapterName: "Adapter-B100")
            + makePortTree(
                controllerID: 0xC00, portID: 0xC01, contractID: 0xC02,
                adapterName: "Adapter-C100")
        let liveB = LiveHostPort(controller: "b00", portNumber: 1, rid: 1)

        // 采样不完整：即使只查到一份同号合同也必须是「数据状态未知」。
        XCTAssertEqual(
            PanoramaPhysicalPortFacts.powerDeliveryAttribution(
                nodes: nodes, live: liveB, availability: .partial("read degraded")),
            .unknown,
            "不完整采样下绝不按 PortNumber 猜一份合同挂到卡上")

        // 完整采样：只取与当前 controller 匹配的那一份，绝不挑第一个。
        let uniqueB = PanoramaPhysicalPortFacts.powerDeliveryAttribution(
            nodes: nodes, live: liveB, availability: .current)
        XCTAssertEqual(uniqueB.facts?.sourceName, "Adapter-B100")

        let liveC = LiveHostPort(controller: "c00", portNumber: 1, rid: 1)
        XCTAssertEqual(
            PanoramaPhysicalPortFacts.powerDeliveryAttribution(
                nodes: nodes, live: liveC, availability: .current)
                .facts?.sourceName,
            "Adapter-C100")

        // controller 无法验证（未知 controller）：两份同号合同 → 绝不归给任一口。
        let unknownController = LiveHostPort(
            controller: "f00", portNumber: 1, rid: 1)
        let ambiguous = PanoramaPhysicalPortFacts.powerDeliveryAttribution(
            nodes: nodes, live: unknownController, availability: .current)
        XCTAssertNil(ambiguous.facts,
                     "同号跨 controller 且无法归属时绝不显示「检测到 PD 供电」")
        XCTAssertEqual(ambiguous, .unknown)
    }

    /// 例 3：供电扩展坞同时有数据（USB Hub + 设备节点）→ PD 仍唯一归属本口。
    func testPoweredDockWithDataKeepsUniquePowerDelivery() {
        var nodes = makePortTree(
            controllerID: 0xD00, portID: 0xD01, contractID: 0xD02,
            adapterName: "Dock Power")
        nodes.append(makePanoramaNode(
            0xD10, parent: 0xD01,
            className: "IOUSBHostDevice",
            name: "USB2.0 Hub",
            properties: [
                "bDeviceClass": NSNumber(value: 9),
                "USB Product Name": "USB2.0 Hub",
                "locationID": NSNumber(value: 0x0110_0000),
            ]))
        nodes.append(makePanoramaNode(
            0xD11, parent: 0xD10,
            className: "IOUSBHostDevice",
            name: "Mac DFU",
            properties: [
                "USB Product Name": "Apple Mobile Device (DFU Mode)",
                "locationID": NSNumber(value: 0x0110_1000),
            ]))
        let live = LiveHostPort(controller: "d00", portNumber: 1, rid: 1)
        let attribution = PanoramaPhysicalPortFacts.powerDeliveryAttribution(
            nodes: nodes, live: live, availability: .current)
        guard let facts = attribution.facts else {
            return XCTFail("供电扩展坞同时有数据时 PD 必须独立归属")
        }
        XCTAssertEqual(facts.sourceName, "Dock Power")
        XCTAssertEqual(attribution.summaryText, "此口检测到 PD 供电")
    }

    // MARK: - A1-4 双机并行快捷卡严格隔离

    func testQuickCardNeverShowsAnotherPortTask() {
        let taskA = makeTask(portKey: "port-a", overallFraction: 0.42)
        // A 口恢复中 + B 口空闲 DFU，选中 B：必须展示 B 的发起态。
        let planB = PortQuickRestoreCardPlanner.make(
            selectedPortKey: "port-b",
            observedECID: "0000000000000002",
            targets: [makeTarget(portKey: "port-b",
                                 ecid: "0000000000000002")],
            primary: taskA,
            secondary: nil,
            canStartSecondary: true)
        XCTAssertEqual(planB.mode, .idle)
        XCTAssertNil(planB.activeTask, "B 口绝不能串显 A 口的进度/取消")
        XCTAssertEqual(planB.target?.portKey, "port-b",
                       "B 口的目标必须绑定本口")
        XCTAssertTrue(planB.canStartOnThisPort,
                      "主任务在 A 口且允许并行时，B 口应可直接发起第二台")

        // 选中 A：只显示 A 自己的任务，且不可重复发起。
        let planA = PortQuickRestoreCardPlanner.make(
            selectedPortKey: "port-a",
            observedECID: "0000000000000001",
            targets: [makeTarget(portKey: "port-a")],
            primary: taskA,
            secondary: nil,
            canStartSecondary: true)
        XCTAssertEqual(planA.mode, .running)
        XCTAssertEqual(planA.activeTask?.attemptID, taskA.attemptID)
        XCTAssertFalse(planA.canStartOnThisPort)

        // 双口同时恢复中：切换 A/B 各自精准对应自己的进度与取消目标。
        let taskB = makeTask(portKey: "port-b", overallFraction: 0.16)
        let planB2 = PortQuickRestoreCardPlanner.make(
            selectedPortKey: "port-b",
            observedECID: "0000000000000002",
            targets: [makeTarget(portKey: "port-b",
                                 ecid: "0000000000000002")],
            primary: taskA,
            secondary: taskB,
            canStartSecondary: false)
        XCTAssertEqual(planB2.activeTask?.attemptID, taskB.attemptID)
        XCTAssertEqual(planB2.activeTask?.overallFraction, 0.16)
        let planA2 = PortQuickRestoreCardPlanner.make(
            selectedPortKey: "port-a",
            observedECID: "0000000000000001",
            targets: [makeTarget(portKey: "port-a")],
            primary: taskA,
            secondary: taskB,
            canStartSecondary: false)
        XCTAssertEqual(planA2.activeTask?.attemptID, taskA.attemptID)
        XCTAssertEqual(planA2.activeTask?.overallFraction, 0.42)

        // 本口目标歧义（同口多目标）时绝不给发起入口。
        let ambiguous = PortQuickRestoreCardPlanner.make(
            selectedPortKey: "port-b",
            observedECID: nil,
            targets: [
                makeTarget(portKey: "port-b", ecid: "0000000000000002"),
                makeTarget(portKey: "port-b", ecid: "0000000000000003"),
            ],
            primary: nil,
            secondary: nil,
            canStartSecondary: true)
        XCTAssertNil(ambiguous.target)
        XCTAssertFalse(ambiguous.canStartOnThisPort)
    }

    func testPortRailMicroStatusShowsEachPortOwnTask() {
        let taskA = makeTask(portKey: "port-a", overallFraction: 0.16)
        let taskB = makeTask(portKey: "port-b", overallFraction: 0.42)
        XCTAssertEqual(
            PortRailMicroStatus.label(
                portKey: "port-a", target: nil,
                observedMode: .dfu, primary: taskA, secondary: taskB),
            "恢复中 16%")
        XCTAssertEqual(
            PortRailMicroStatus.label(
                portKey: "port-b", target: nil,
                observedMode: .dfu, primary: taskA, secondary: taskB),
            "恢复中 42%")
        // 空闲 DFU 口直出「DFU · 就绪」，绝不显示别人的恢复百分比。
        let idleDFU = PortRailMicroStatus.label(
            portKey: "port-c", target: nil,
            observedMode: .dfu, primary: taskA, secondary: taskB)
        XCTAssertEqual(idleDFU, "DFU · 就绪")
        XCTAssertFalse(idleDFU?.contains("恢复中") ?? true)
    }

    // MARK: - A1-5 日志展开偏好与已用时格式化

    func testLiveLogExpansionPreferenceDefaultsTrueAndPersists() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = QuickRestoreLiveLogPreference(defaults: defaults)

        XCTAssertNil(defaults.object(
            forKey: QuickRestoreLiveLogPreference.userDefaultsKey))
        XCTAssertTrue(preference.isExpanded,
                      "全新安装（键不存在）必须默认展开实时日志")

        preference.isExpanded = false
        XCTAssertFalse(preference.isExpanded)
        XCTAssertEqual(
            QuickRestoreLiveLogPreference(defaults: defaults).isExpanded,
            false,
            "手动收起必须持久化，下次启动保持收起")

        preference.isExpanded = true
        XCTAssertTrue(
            QuickRestoreLiveLogPreference(defaults: defaults).isExpanded,
            "再次手动展开必须写回 true")

        // 不污染其他隔离域：全新 suite 仍默认 true。
        let (fresh, freshSuite) = isolatedDefaults()
        defer { fresh.removePersistentDomain(forName: freshSuite) }
        XCTAssertTrue(
            QuickRestoreLiveLogPreference(defaults: fresh).isExpanded)
    }

    func testElapsedAndReferenceFormattingNeverFabricatesCountdown() {
        // 有参考且未超时：已用时 + 同型号参考 + 参考剩余。
        let withReference = RestoreElapsedDisplay(
            elapsedSeconds: 258, referenceSeconds: 695)
        XCTAssertEqual(withReference.elapsedText, "已用时 04:18")
        XCTAssertEqual(withReference.referenceText, "同型号参考 11:35")
        XCTAssertEqual(withReference.remainingText, "参考剩余约 07:17")
        XCTAssertEqual(
            withReference.line,
            "已用时 04:18 · 同型号参考 11:35 · 参考剩余约 07:17")

        // 无参考：绝不伪造倒计时。
        let withoutReference = RestoreElapsedDisplay(
            elapsedSeconds: 258, referenceSeconds: nil)
        XCTAssertEqual(withoutReference.line, "已用时 04:18")
        XCTAssertNil(withoutReference.remainingText)
        XCTAssertNil(withoutReference.referenceText)

        // 参考为 0 / 负数 / NaN 一律视为无参考。
        for invalid in [0.0, -5.0, Double.nan] {
            let display = RestoreElapsedDisplay(
                elapsedSeconds: 10, referenceSeconds: invalid)
            XCTAssertNil(display.referenceText)
            XCTAssertNil(display.remainingText)
        }

        // 已超时：不再显示剩余。
        let overtime = RestoreElapsedDisplay(
            elapsedSeconds: 800, referenceSeconds: 695)
        XCTAssertNil(overtime.remainingText)

        // 终态定格：最终耗时 + 不显示剩余。
        let finalized = RestoreElapsedDisplay(
            elapsedSeconds: 120, referenceSeconds: 695)
            .finalized(elapsedSeconds: 742)
        XCTAssertEqual(finalized.elapsedText, "已用时 12:22")
        XCTAssertNil(finalized.remainingText)
        XCTAssertTrue(finalized.isTerminal)
        XCTAssertEqual(RestoreElapsedDisplay.clockText(0), "00:00")
        XCTAssertEqual(RestoreElapsedDisplay.clockText(59.9), "00:59")
        XCTAssertEqual(RestoreElapsedDisplay.clockText(3600), "60:00")
    }

    // MARK: - A1-6 字号阶梯 + 顶栏存储卷标签

    func testFontScalePreferencePersistsAcrossInstances() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = WorkbenchFontScalePreference(defaults: defaults)
        XCTAssertEqual(preference.scale, .standard,
                       "未设置时默认标准档")

        preference.scale = .largest
        XCTAssertEqual(
            WorkbenchFontScalePreference(defaults: defaults).scale,
            .largest,
            "字号档位必须持久化")
        XCTAssertEqual(defaults.string(
            forKey: WorkbenchFontScalePreference.userDefaultsKey),
            WorkbenchFontScale.largest.rawValue)

        preference.scale = .larger
        XCTAssertEqual(
            WorkbenchFontScalePreference(defaults: defaults).scale, .larger)

        // 真实排版阶梯：字号/行高/内边距都随档位单调变大，且日志倍率 >= 正文。
        let sizes = WorkbenchFontScale.allCases.map {
            ($0.fontSize(10), $0.logFontSize(10))
        }
        XCTAssertLessThan(sizes[0].0, sizes[1].0)
        XCTAssertLessThan(sizes[1].0, sizes[2].0)
        XCTAssertGreaterThanOrEqual(sizes[2].1, sizes[2].0)
        for scale in WorkbenchFontScale.allCases {
            XCTAssertGreaterThanOrEqual(scale.lineSpacing(10), 0)
            XCTAssertGreaterThan(scale.padding(8), 0)
        }

        // 设置弹窗侧栏：所有标签在最大字号档位下都放得进内容宽度（零裁切）。
        for tab in SettingsTab.allCases {
            XCTAssertTrue(
                SettingsSidebarLayout.fits(tab.title, scale: .largest),
                "设置侧栏标签「\(tab.title)」在最大字号下不得被裁切")
        }
    }

    func testStorageVolumePillStatesNeverFallBackToBareCapacity() {
        // 内置盘。
        let builtIn = WorkbenchStoragePill.make(
            location: .builtIn,
            volumeName: "Macintosh HD",
            availableBytes: 663_000_000_000,
            mountPath: "/")
        XCTAssertEqual(
            builtIn.label,
            "内置 · Macintosh HD · 663.0 GB 可用")
        XCTAssertEqual(builtIn.location.symbol, "internaldrive")

        // 外置盘。
        let external = WorkbenchStoragePill.make(
            location: .external,
            volumeName: "Samsung T7",
            availableBytes: 1_200_000_000_000,
            mountPath: "/Volumes/Samsung T7")
        XCTAssertTrue(external.label.hasPrefix("外置 · Samsung T7 · "))
        XCTAssertTrue(external.label.hasSuffix("GB 可用"))
        XCTAssertEqual(external.location.symbol, "externaldrive")

        // 未知卷：绝不猜测，也不退回裸「663.0 GB 可用」。
        let unknown = WorkbenchStoragePill.make(
            location: .unknown,
            volumeName: nil,
            availableBytes: 663_000_000_000,
            mountPath: nil)
        XCTAssertTrue(unknown.label.contains("未知卷"))
        XCTAssertTrue(unknown.label.contains("未知卷名"))
        XCTAssertNotEqual(unknown.label, "663.0 GB 可用")
        XCTAssertNotEqual(unknown.compactLabel, "663G")
        XCTAssertEqual(unknown.location.symbol, "questionmark.circle")
        XCTAssertTrue(unknown.helpText.contains("挂载于"))

        // 过长卷名截断 + tooltip 保留完整卷名与挂载路径。
        let longName = "WD My Passport Ultra External Storage Disk"
        let long = WorkbenchStoragePill.make(
            location: .external,
            volumeName: longName,
            availableBytes: 500_000_000,
            mountPath: "/Volumes/WD My Passport Ultra External Storage Disk")
        XCTAssertLessThan(long.displayName.count, longName.count)
        XCTAssertTrue(long.displayName.hasSuffix("…"))
        XCTAssertEqual(long.fullName, longName)
        XCTAssertTrue(long.helpText.contains(longName))
        XCTAssertTrue(long.helpText.contains("/Volumes/WD My Passport"))
        XCTAssertTrue(long.label.contains(long.displayName))
    }

    // MARK: - A1-7 RSD 10 分钟死等守卫

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var nanoseconds: UInt64
        init(_ value: UInt64) { nanoseconds = value }
        func now() -> UInt64 {
            lock.lock(); defer { lock.unlock() }
            return nanoseconds
        }
        func advance(seconds: TimeInterval) {
            lock.lock()
            nanoseconds &+= UInt64(seconds * 1_000_000_000)
            lock.unlock()
        }
    }

    func testRSDDeadWaitGuardCompletesAfterGraceOnFullSignal() {
        let clock = TestClock(1_000_000_000)
        let guardUnit = RSDDeadWaitGuard(
            configuration: .init(graceSeconds: 0.2),
            nowNanoseconds: { clock.now() })

        XCTAssertEqual(
            guardUnit.ingest("Finished RestoreOS Restore Phase: Successful"),
            .successSignal)
        XCTAssertEqual(
            guardUnit.ingest(
                "Changing state from 'Restoring' to 'Transitioning'"),
            .transitionSignal)
        XCTAssertEqual(
            guardUnit.ingest("RestoreOS mode device disconnected"),
            .graceStarted)
        XCTAssertTrue(guardUnit.isWaitingForGrace)

        // 宽限期内：仍在等待，绝不提前判完成。
        clock.advance(seconds: 0.1)
        if case .waitingForGrace = guardUnit.evaluate() {
        } else {
            XCTFail("宽限期未满时不得判完成")
        }
        XCTAssertFalse(guardUnit.isCompleted)

        // 宽限期满：本任务 100% 完成并带明确标注。
        clock.advance(seconds: 0.15)
        XCTAssertEqual(guardUnit.evaluate(), .completed)
        XCTAssertTrue(guardUnit.isCompleted)
        XCTAssertEqual(
            guardUnit.completionNote,
            "RestoreOS 写入成功，已跳过 RSD 10 分钟等待")

        // 完成后再收到失败/断开不得回退。
        XCTAssertEqual(guardUnit.ingest("restore failed"), .ignored)
        XCTAssertEqual(guardUnit.evaluate(), .completed)
    }

    func testRSDDeadWaitGuardSupportsPairSuccessSignalAndRSDKeyError() {
        let clock = TestClock(0)
        let guardUnit = RSDDeadWaitGuard(
            configuration: .init(graceSeconds: 0.2),
            nowNanoseconds: { clock.now() })
        XCTAssertEqual(guardUnit.ingest("device returned success"), .successSignal)
        XCTAssertEqual(guardUnit.ingest("Restore succeeded"), .successSignal)
        XCTAssertEqual(
            guardUnit.ingest(
                "Waiting for device to connect back to host to send restore complete event"),
            .transitionSignal)
        XCTAssertEqual(
            guardUnit.ingest("Failed to create ecid key for RSD device"),
            .graceStarted,
            "RSD 异常里的 failed 不得被误判为任务失败")
        clock.advance(seconds: 1)
        XCTAssertEqual(guardUnit.evaluate(), .completed)
    }

    func testRSDDeadWaitGuardNeverTriggersWithoutExplicitSuccessSignal() {
        let clock = TestClock(0)
        let guardUnit = RSDDeadWaitGuard(
            configuration: .init(graceSeconds: 0.2),
            nowNanoseconds: { clock.now() })
        // 只有过渡态断开 / RSD 报错，没有 RestoreOS 成功信号 → 绝不误判成功。
        guardUnit.ingest("RestoreOS mode device disconnected")
        guardUnit.ingest("Device disconnected during transition")
        guardUnit.ingest("Failed to create ecid key for RSD device")
        clock.advance(seconds: 600)
        XCTAssertEqual(guardUnit.evaluate(), .notTriggered)
        XCTAssertFalse(guardUnit.isCompleted)

        // 有成功但缺过渡态 / 缺 RSD 异常 → 同样不触发。
        let noTransition = RSDDeadWaitGuard(
            configuration: .init(graceSeconds: 0.2),
            nowNanoseconds: { clock.now() })
        noTransition.ingest("Finished RestoreOS Restore Phase: Successful")
        noTransition.ingest("RestoreOS mode device disconnected")
        clock.advance(seconds: 600)
        XCTAssertEqual(noTransition.evaluate(), .notTriggered)
        XCTAssertFalse(noTransition.isCompleted)

        let noAnomaly = RSDDeadWaitGuard(
            configuration: .init(graceSeconds: 0.2),
            nowNanoseconds: { clock.now() })
        noAnomaly.ingest("Finished RestoreOS Restore Phase: Successful")
        noAnomaly.ingest(
            "Changing state from 'Restoring' to 'Transitioning'")
        clock.advance(seconds: 600)
        XCTAssertEqual(noAnomaly.evaluate(), .notTriggered)
        XCTAssertFalse(noAnomaly.isCompleted)

        // 出现失败/报错终态：即便成功+过渡+断开齐全也绝不判成功。
        let failed = RSDDeadWaitGuard(
            configuration: .init(graceSeconds: 0.2),
            nowNanoseconds: { clock.now() })
        failed.ingest("Finished RestoreOS Restore Phase: Successful")
        failed.ingest(
            "Changing state from 'Restoring' to 'Transitioning'")
        failed.ingest("Restore failed with error: AMRestoreErrorDomain 21")
        failed.ingest("RestoreOS mode device disconnected")
        clock.advance(seconds: 600)
        XCTAssertEqual(failed.evaluate(), .notTriggered)
        XCTAssertFalse(failed.isCompleted)

        // 明确 RestoreOS 失败标志 → 立即失败，不进入守卫。
        let phaseFailed = RSDDeadWaitGuard(
            configuration: .init(graceSeconds: 0.2),
            nowNanoseconds: { clock.now() })
        XCTAssertEqual(
            phaseFailed.ingest("Finished RestoreOS Restore Phase: Failed"),
            .failureSignal)
        XCTAssertEqual(phaseFailed.evaluate(), .notTriggered)
    }

    func testRSDDeadWaitGuardYieldsToNormalTerminalWithinGrace() {
        let clock = TestClock(0)
        let guardUnit = RSDDeadWaitGuard(
            configuration: .init(graceSeconds: 0.2),
            nowNanoseconds: { clock.now() })
        guardUnit.ingest("Finished RestoreOS Restore Phase: Successful")
        guardUnit.ingest(
            "Changing state from 'Restoring' to 'Transitioning'")
        guardUnit.ingest("RestoreOS mode device disconnected")
        XCTAssertTrue(guardUnit.isWaitingForGrace)

        // 宽限期内 helper 正常返回：按原终态走，守卫让位。
        guardUnit.markNormalTerminal()
        clock.advance(seconds: 1)
        XCTAssertEqual(guardUnit.evaluate(), .bypassedByNormalTerminal)
        XCTAssertFalse(guardUnit.isCompleted)
        XCTAssertTrue(guardUnit.isBypassed)
    }

    // MARK: - A1-2 E2E 粘合（Wave 2 主智能体接线后补）
    //
    // 这些用例驱动真实 `DeviceControlModel.applyDiscoveredPorts`，证明 Wave 2 粘合后：
    // - HPM 逆序/重叠返回断开 → 保留 USB 观察、仅标「待核对」、绝不续期心跳门禁；
    // - USB 观察严格晚于 HPM 采样 → 以更新的 USB 出现证据为准，保持连接；
    // - HPM 缺采样区间（批次未知）→ 不可排序，同样保留不误清。

    @MainActor
    private func makeRetentionPort(
        connectionActive: Bool?,
        interval: MonotonicSampleInterval?
    ) -> LiveHostPort {
        LiveHostPort(
            controller: "1000005fe",
            portNumber: 1,
            rid: 0,
            link: HostPortLink(
                connectionActive: connectionActive,
                connectionCount: connectionActive == true ? 1 : 0,
                transportsProvisioned: ["CC"],
                transportsSupported: ["USB2", "USB3", "Thunderbolt"],
                transportsProvisionedState: .provided(["CC"]),
                transportsSupportedState: .provided(
                    ["USB2", "USB3", "Thunderbolt"]),
                sampleInterval: interval))
    }

    @MainActor
    private func makeRetentionModel(
        livePorts: [LiveHostPort]
    ) -> DeviceControlModel {
        let document = CalibrationDocument(
            models: [],
            ports: [
                PortCalibrationEntry(
                    physicalPort: "S3",
                    location: "00100000",
                    label: "左侧上方",
                    rid: "0",
                    side: "左侧",
                    controller: nil,
                    portNumber: 1,
                    isEnabled: true),
            ],
            selectedPort: "S3")
        let store = CalibrationStore(
            testingDocument: document,
            hostModel: "MacBookPro18,2",
            builtInLayout: nil)
        return DeviceControlModel(
            calibration: store,
            livePorts: livePorts,
            startLiveWork: false)
    }

    @MainActor
    private func retentionDevice() -> ObservedDevice {
        ObservedDevice(
            id: "0012682E0CFB401E",
            ecid: "0012682E0CFB401E",
            mode: .dfu,
            locationID: "00100000",
            product: "Apple Mobile Device (DFU Mode)",
            serial: "ECID:0012682E0CFB401E")
    }

    @MainActor
    func testWave2ReverseOrderHPMSampleKeepsCardAndPendingReview() {
        // 逆序：HPM 采样 [1000,5000] 先开始；USB 观察 [2000,2500] 落在其中；
        // HPM 最后返回「断开」。绝不能凭返回时间把已枚举设备清掉。
        let hpmPort = makeRetentionPort(
            connectionActive: false,
            interval: interval(1_000, 5_000, batch: 11))
        let model = makeRetentionModel(livePorts: [hpmPort])

        model.applyObservationResult(
            .success([retentionDevice()]),
            now: Date(),
            batchID: 12,
            monotonicInterval: interval(2_000, 2_500, batch: 12))
        XCTAssertEqual(model.observedDevices.count, 1)
        XCTAssertEqual(model.deviceCards.first?.isConnected, true)
        XCTAssertEqual(
            model.observedPortKey(for: retentionDevice()), hpmPort.id,
            "夹具必须先让 USB 观察唯一归属到该物理口")

        let heartbeatBefore = model.observationHeartbeat.latest
        model.applyDiscoveredPorts([hpmPort], persistCalibration: false)

        XCTAssertEqual(
            model.observedDevices.map(\.id), [retentionDevice().id],
            "逆序返回的 HPM 断开绝不能清掉 USB 已枚举设备")
        XCTAssertEqual(
            model.deviceCards.first?.isConnected, true,
            "设备卡必须保持连接，不得标记已断开")
        XCTAssertTrue(
            model.portArbitrationPendingReview.contains(hpmPort.id),
            "重叠/逆序采样必须标「待核对」，不能静默放过")
        XCTAssertEqual(
            model.observationHeartbeat.latest.observationSequence,
            heartbeatBefore.observationSequence,
            "展示保留不得续期/改写观察心跳")
        XCTAssertEqual(
            model.observationHeartbeat.latest.completedUptimeNs,
            heartbeatBefore.completedUptimeNs,
            "展示保留不得刷新心跳完成的单调时钟")
    }

    @MainActor
    func testWave2NewerUSBAppearanceWinsOverOlderHPMDisconnect() {
        // HPM 采样 [1000,2000] 严格早于 USB 观察 [3000,3500]：以更新的 USB 出现为准。
        let hpmPort = makeRetentionPort(
            connectionActive: false,
            interval: interval(1_000, 2_000, batch: 21))
        let model = makeRetentionModel(livePorts: [hpmPort])
        model.applyObservationResult(
            .success([retentionDevice()]),
            now: Date(),
            batchID: 22,
            monotonicInterval: interval(3_000, 3_500, batch: 22))

        model.applyDiscoveredPorts([hpmPort], persistCalibration: false)
        XCTAssertEqual(model.observedDevices.count, 1)
        XCTAssertFalse(
            model.portArbitrationPendingReview.contains(hpmPort.id),
            "USB 证据严格更新且设备仍在，不应误标待核对")
    }

    @MainActor
    func testWave2UnknownHPMSampleIntervalNeverClearsCard() {
        // HPM 采样区间缺失（批次不可排序）：按合同必须保留并标待核对。
        let hpmPort = makeRetentionPort(
            connectionActive: false,
            interval: nil)
        let model = makeRetentionModel(livePorts: [hpmPort])
        model.applyObservationResult(
            .success([retentionDevice()]),
            now: Date(),
            batchID: 32,
            monotonicInterval: interval(4_000, 4_200, batch: 32))

        model.applyDiscoveredPorts([hpmPort], persistCalibration: false)
        XCTAssertEqual(
            model.observedDevices.count, 1,
            "采样区间未知时绝不清卡")
        XCTAssertTrue(model.portArbitrationPendingReview.contains(hpmPort.id))
    }
}
