import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.32A6 Track 2 行为回归：左栏微标签投影 / 快捷控制通道单行 /
/// 快捷恢复卡放大改名 / Hub 只读子行与简略模式 / RestoreOS 冻结身份不串台 /
/// 非 Apple 外设与 DP 软确认交互 / 顶栏「日志与诊断」与采集中红点 /
/// 设置页只读更新日志入口。
///
/// 全部断言为纯投影、纯状态机与源码接线契约；不跑 IOKit、不弹真实窗口、
/// 不发任何设备命令。
@MainActor
final class R11_32A6Track2WorkbenchAndHubUXTests: XCTestCase {

    private let ecidA = "0012682E0CFB401E"
    private let ecidB = "00008103-001D39003660801E"

    // MARK: - 夹具

    private func observed(
        ecid: String?,
        model: String? = "Mac14,2",
        chip: Int? = nil,
        board: Int? = nil,
        hub: String? = nil
    ) -> ObservedDevice {
        ObservedDevice(
            id: ecid ?? "location:03100000",
            ecid: ecid,
            mode: .dfu,
            locationID: "03100000",
            product: "Apple Mobile Device (DFU Mode)",
            serial: "ECID:\(ecid ?? "unknown")",
            modelIdentifier: model,
            hubName: hub,
            chipID: chip,
            boardID: board)
    }

    private func makeTarget(
        portKey: String? = "port-a",
        canonicalHex: String = "0012682E0CFB401E",
        productType: String? = "Mac16,8",
        boardID: Int? = 0x04,
        chipID: Int? = 0x6040,
        mode: ObservedDeviceMode = .dfu
    ) -> RestoreTarget {
        RestoreTarget(
            ecid: 0x0012682E0CFB401E,
            canonicalHex: canonicalHex,
            productType: productType,
            deviceClass: "j614sap",
            boardID: boardID,
            chipID: chipID,
            locationID: "01100000",
            connectionGeneration: 1,
            portKey: portKey,
            portDisplayName: "左侧下方",
            mode: mode,
            displayName: productType ?? "Mac16,8",
            machineIdentifier: "Mac16,8")
    }

    private func makeTask(
        portKey: String? = "port-a",
        canonicalHex: String = "0012682E0CFB401E",
        productType: String? = "Mac16,8",
        outcome: RestoreOutcome? = nil
    ) -> RestoreTaskSnapshot {
        let start = Date(timeIntervalSince1970: 1_770_000_000)
        var lifecycle = RestoreLifecycleTimes(
            userConfirmed: RestoreLifecycleClock.now(wallTime: start))
        lifecycle.processLaunched = RestoreLifecycleClock.now(
            wallTime: start, systemUptime: 1_000)
        var snapshot = RestoreTaskSnapshot(
            id: UUID(),
            attemptID: UUID(),
            target: makeTarget(
                portKey: portKey,
                canonicalHex: canonicalHex,
                productType: productType),
            ipswURL: URL(fileURLWithPath: "/tmp/UniversalMac_26.1_25B78_Restore.ipsw"),
            ipswIdentity: nil,
            firmwareLibraryEntryID: nil,
            buildManifestSHA256: "",
            wholeFileSHA256: nil,
            rawOutputDirectory: nil,
            metadata: nil,
            compatibility: HardwareCompatibility(
                status: .unverified, message: ""),
            operation: .revive,
            rlmStatus: .notRequested,
            rlmOwnership: .notRequested,
            rlmFinalizedAt: nil,
            rlmDrainDurationSeconds: nil,
            rlmRawLogURL: nil,
            rawPersistencePolicy: RestoreRawPersistencePolicy(
                autoSaveDefault: false,
                saveThisRun: false,
                destinationDirectory: "",
                autoMonitorEnabled: false,
                spaceWarningThresholdBytes: nil,
                retentionPolicy: "none"),
            rawEvidenceStatus: .notRequested,
            lifecycle: lifecycle,
            attemptStage: .completed,
            userConfirmedAt: start,
            phase: .terminal,
            outcome: outcome)
        snapshot.outcome = outcome
        return snapshot
    }

    private func hubItem(
        port: String = "port-a",
        hubName: String? = "Anker Hub",
        hubPortNumber: Int? = 3,
        label: String = "Mac14,2",
        ecid: String? = "0012682E0CFB401E",
        targetID: String? = nil
    ) -> WorkbenchHubDownstreamItem {
        WorkbenchHubDownstreamItem(
            parentPortKey: port,
            hubName: hubName,
            hubPortNumber: hubPortNumber,
            deviceLabel: label,
            canonicalECID: ecid,
            restoreTargetID: targetID)
    }

    private func safetyTarget(
        portID: String = "port-a",
        controller: String = "AppleHPM",
        portNumber: Int = 1,
        rid: Int = 0
    ) -> PortCommandSafetyTarget {
        PortCommandSafetyTarget(
            livePortID: portID,
            controller: controller,
            portNumber: portNumber,
            rid: rid,
            calibratedLocationHex: nil)
    }

    private func source(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(
            contentsOf: root.appendingPathComponent(relative),
            encoding: .utf8)
    }

    private func slice(
        _ text: String,
        from start: String,
        to end: String
    ) throws -> String {
        let startRange = try XCTUnwrap(text.range(of: start))
        let endRange = try XCTUnwrap(
            text.range(of: end, range: startRange.upperBound..<text.endIndex))
        return String(text[startRange.upperBound..<endRange.lowerBound])
    }

    // MARK: - 1. 左栏微标签投影 + 快捷控制通道单行

    func testRailMicroBadgeProjectionHidesNormalSpeedAndKeepsHighSpeed() {
        // 普通 480M 胶囊在视图层必须被隐藏（防挤断 S4 · 左侧下方）。
        XCTAssertNil(PortRailMicroBadgeProjection.text(
            for: .normalSpeedRestore(speedCode: "480M")))
        // 高速保留紧凑 ⚡10G。
        XCTAssertEqual(
            PortRailMicroBadgeProjection.text(
                for: .highSpeedRestore(speedCode: "10G")),
            "⚡10G")
        // 空闲 / 已验证机型指示点走圆点分支，零胶囊噪音。
        XCTAssertNil(PortRailMicroBadgeProjection.text(for: .none))
        XCTAssertNil(PortRailMicroBadgeProjection.text(
            for: .verifiedModelAvailable))
        // 模型契约语义不变（不改 microLabel）。
        XCTAssertEqual(
            PortRailHighSpeedState.normalSpeedRestore(
                speedCode: "480M").microLabel,
            "正常 · 480M")
        XCTAssertEqual(
            PortRailHighSpeedState.highSpeedRestore(
                speedCode: "10G").microLabel,
            "高速 · 10G")
    }

    func testQuickControlChannelLineIsSingleLineAndFollowsSelectedPort() {
        let highSpeed = PortRailChannelLineProjection.line(for:
            PortRailChannelStatusInput(
                hasSelectedPort: true,
                hasDevice: true,
                speedText: "10 Gb/s",
                usedHighSpeedChannel: true,
                topologyText: "经外接 Hub（Anker Hub）",
                verifiedModelText: nil,
                isAvailableHighSpeedModel: true,
                isWarning: false))
        XCTAssertEqual(
            highSpeed,
            "通道：高速通道 · 10 Gb/s · 经外接 Hub（Anker Hub）")
        XCTAssertEqual(
            PortRailChannelLineProjection.line(for:
                PortRailChannelStatusInput(
                    hasSelectedPort: true,
                    hasDevice: true,
                    speedText: "480 Mb/s",
                    usedHighSpeedChannel: false,
                    topologyText: nil,
                    verifiedModelText: "Mac14,2",
                    isAvailableHighSpeedModel: true,
                    isWarning: false)),
            "通道：正常刷机 · 480 Mb/s（Mac14,2）")
        XCTAssertEqual(
            PortRailChannelLineProjection.line(for:
                PortRailChannelStatusInput(
                    hasSelectedPort: true,
                    hasDevice: true,
                    speedText: "480 Mb/s",
                    usedHighSpeedChannel: nil,
                    topologyText: nil,
                    verifiedModelText: nil,
                    isAvailableHighSpeedModel: false,
                    isWarning: false)),
            "通道：USB 协商速率 480 Mb/s（通道类型未确认）")
        XCTAssertEqual(
            PortRailChannelLineProjection.line(for:
                PortRailChannelStatusInput(
                    hasSelectedPort: true,
                    hasDevice: true,
                    speedText: nil,
                    usedHighSpeedChannel: nil,
                    topologyText: nil,
                    verifiedModelText: nil,
                    isAvailableHighSpeedModel: false,
                    isWarning: true)),
            "通道：协商异常（请重连后重试）")
        XCTAssertEqual(
            PortRailChannelLineProjection.line(for:
                PortRailChannelStatusInput(
                    hasSelectedPort: false,
                    hasDevice: false,
                    speedText: nil,
                    usedHighSpeedChannel: nil,
                    topologyText: nil,
                    verifiedModelText: nil,
                    isAvailableHighSpeedModel: false,
                    isWarning: false)),
            "通道：未选择物理端口")
        XCTAssertEqual(
            PortRailChannelLineProjection.line(for:
                PortRailChannelStatusInput(
                    hasSelectedPort: true,
                    hasDevice: false,
                    speedText: nil,
                    usedHighSpeedChannel: nil,
                    topologyText: nil,
                    verifiedModelText: nil,
                    isAvailableHighSpeedModel: false,
                    isWarning: false)),
            "通道：未连接（等待本口设备）")
    }

    func testRailWiringKeepsFixedHeightsAndConsumesProjection() throws {
        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        XCTAssertTrue(workbench.contains(
            ".frame(height: presentation.detail2 == nil ? 44 : 58)"))
        for identifier in [
            "\"port-rail-highspeed-\\(presentation.portKey)\"",
            "\"port-rail-highspeed-dot-\\(presentation.portKey)\"",
        ] {
            XCTAssertTrue(workbench.contains(identifier),
                          "丢失 AX 标识：\(identifier)")
        }
        XCTAssertTrue(workbench.contains(
            "PortRailMicroBadgeProjection.text(for: highSpeed)"))
        XCTAssertTrue(workbench.contains("workbench-rail-channel-status"))
        XCTAssertTrue(workbench.contains("selectedPortChannelStatusLine"))
    }

    // MARK: - 2. 快捷恢复卡放大 + 改名

    func testQuickRestoreCardRenamesReviveAndKeepsConfirmationTitles() throws {
        XCTAssertEqual(
            PortQuickRestoreCardCopy.reviveButtonLabel, "修复 (Revive)")
        XCTAssertEqual(
            PortQuickRestoreCardCopy.idleHint,
            "修复保资料、恢复会抹盘；点按后仍需在确认弹窗确认。")

        // 确认弹窗标题与按钮文案严格不动（R11_32A3Track2Tests:331-340）。
        XCTAssertEqual(
            QuickRestoreConfirmationPresentation.title(
                for: nil, fallbackOperation: .revive),
            "开始 Revive（唤醒，保资料）？")
        XCTAssertEqual(
            QuickRestoreConfirmationPresentation.confirmButtonTitle(
                for: nil, fallbackOperation: .revive),
            "确认开始 Revive")

        let card = try source(
            "Sources/DeviceCapturePrototype/PortQuickRestoreCard.swift")
        XCTAssertTrue(card.contains(
            "L10n.t(PortQuickRestoreCardCopy.reviveButtonLabel)"))
        XCTAssertTrue(card.contains(
            "?? PortQuickRestoreCardCopy.idleHint"))
        XCTAssertFalse(card.contains("L10n.t(\"唤醒 (Revive)\")"))
        // 放大：两个主操作按钮都带 minHeight，且绝不 maxHeight 拉满。
        XCTAssertGreaterThanOrEqual(
            card.components(separatedBy: ".frame(minHeight: scaled(34))").count,
            3)
        XCTAssertFalse(card.contains("maxHeight: .infinity"))
        // 成功横幅 / 固件恢复页的既有契约串保持。
        XCTAssertTrue(card.contains("quick-restore-success-banner"))
        XCTAssertTrue(card.contains("QuickRestoreSuccessPolicy"))
    }

    // MARK: - 3. Hub 只读子行 + 简略模式

    func testHubSingleDeviceHasNoSwitcherAndReadsAsChildRow() {
        let item = hubItem()
        XCTAssertEqual(
            WorkbenchHubProjection.childRowText(item),
            "↳ Hub 口 3 · Mac14,2")
        XCTAssertEqual(
            WorkbenchHubProjection.heroTitle(base: "左侧下方", selected: item),
            "左侧下方 · Hub 口 3")
        XCTAssertEqual(
            WorkbenchHubProjection.hubNameLine(item), "经由 Anker Hub")
        XCTAssertFalse(WorkbenchHubProjection.showsSwitcher([item]))
        // Hub 名缺失时不出第二行文案。
        XCTAssertNil(WorkbenchHubProjection.hubNameLine(
            hubItem(hubName: nil)))
    }

    func testHubTwoDevicesShowSwitcherAndUnplugOneHidesIt() {
        let first = hubItem(label: "Mac14,2")
        let second = hubItem(
            hubPortNumber: 4, label: "Mac16,8",
            ecid: "00008103-001D39003660801E")
        XCTAssertTrue(WorkbenchHubProjection.showsSwitcher([first, second]))
        // 拔掉剩 1 台 → 自动消失。
        XCTAssertFalse(WorkbenchHubProjection.showsSwitcher([first]))
        XCTAssertFalse(WorkbenchHubProjection.showsSwitcher([]))
    }

    func testHubProjectionOnlyAppearsForExternalHubAndScopesToPort() {
        let noHub = WorkbenchHubDownstreamProjection.items(
            portKey: "port-a",
            observed: observed(ecid: ecidA, model: "Mac14,2"),
            primary: makeTask(),
            secondary: nil)
        XCTAssertTrue(noHub.isEmpty, "直连设备绝不显示 Hub 子行")

        let viaHub = WorkbenchHubDownstreamProjection.items(
            portKey: "port-a",
            observed: observed(ecid: ecidA, model: "Mac14,2", hub: "Anker Hub"),
            primary: makeTask(portKey: "port-a"),
            secondary: nil)
        XCTAssertEqual(viaHub.count, 1)
        XCTAssertEqual(viaHub.first?.parentPortKey, "port-a")
        XCTAssertEqual(
            viaHub.first?.canonicalECID, ecidA,
            "同 ECID 的恢复任务不得重复出行，也不得覆盖观察行")

        // 另一端口的任务绝不串到本口 Hub 子行。
        let otherPortTask = WorkbenchHubDownstreamProjection.items(
            portKey: "port-a",
            observed: observed(ecid: nil, model: "Mac14,2", hub: "Anker Hub"),
            primary: makeTask(portKey: "port-b"),
            secondary: nil)
        XCTAssertTrue(otherPortTask.isEmpty)
    }

    func testHubChildRowClickIsReadOnlyAndNeverSelectsControlPort() throws {
        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        let closure = try slice(
            workbench,
            from: "onViewHubDownstream: { port, item in",
            to: "},")
        XCTAssertTrue(closure.contains("navigation.viewPort(port.id)"))
        XCTAssertTrue(closure.contains("restore.selectTarget(id: targetID)"))
        XCTAssertFalse(closure.contains("device.selectPort"),
                       "Hub 子行只读查看，绝不能写校准控制目标")
        XCTAssertTrue(workbench.contains("workbench-hub-child-"))
    }

    func testHubSimplifiedModeCollapsesPDAndKeepsCardCallSites() throws {
        XCTAssertEqual(
            WorkbenchHubProjection.simplifiedPDSummary,
            "经由外接 Hub · 仅透传 USB 数据，无直连 PD / CC")

        let sections = try source(
            "Sources/DeviceCapturePrototype/PortDeviceOverviewSections.swift")
        XCTAssertTrue(sections.contains("var hubSummary: String? = nil"))
        XCTAssertTrue(sections.contains("var viaExternalHub: Bool = false"))
        XCTAssertTrue(sections.contains("port-hpm-pd-hub-summary"))
        XCTAssertTrue(sections.contains("struct PortHPMStatusCard"))
        XCTAssertTrue(sections.contains("struct PortLiveStatusCard"))
        XCTAssertTrue(sections.contains("struct PortRecentConnectionsCard"))

        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        for call in ["hpmPDCard", "liveStatusCard", "recentConnectionsCard"] {
            XCTAssertTrue(workbench.contains(call),
                          "左列调用点丢失：\(call)")
        }
        XCTAssertTrue(workbench.contains("hubSummary:"))
        XCTAssertTrue(workbench.contains("viaExternalHub:"))
    }

    // MARK: - 4. RestoreOS 冻结身份不串台

    func testFrozenIdentityFillsMissingFieldsFromMatchedActiveTask() {
        let presentation = PortHeroIdentityPresentation.make(
            observed: observed(
                ecid: ecidA, model: nil, chip: nil, board: nil),
            activeTask: makeTask())
        XCTAssertTrue(presentation.isFrozenIdentity)
        XCTAssertEqual(presentation.frozenBadgeText, "冻结身份")
        XCTAssertTrue(presentation.modelAndANumber.contains("Mac16,8"))
        XCTAssertTrue(presentation.cpidBDID.contains("0x6040"))
        XCTAssertTrue(presentation.cpidBDID.contains("0x0004"))
    }

    func testFrozenIdentityUsedForRestoreOSWithoutDescriptor() {
        let task = makeTask()
        let presentation = PortHeroIdentityPresentation.make(
            observed: nil,
            activeTask: task)
        XCTAssertTrue(presentation.isFrozenIdentity)
        XCTAssertTrue(presentation.modelAndANumber.contains("Mac16,8"))
        XCTAssertEqual(
            presentation.ecid.uppercased(),
            task.target.canonicalHex.uppercased())
    }

    func testDifferentECIDIdleDeviceNeverShowsFrozenIdentity() {
        let presentation = PortHeroIdentityPresentation.make(
            observed: observed(
                ecid: ecidB, model: "Mac14,2"),
            activeTask: makeTask(canonicalHex: ecidA))
        XCTAssertFalse(
            presentation.isFrozenIdentity,
            "不同 ECID 的空闲机绝不能回退旧任务机型")
        XCTAssertNil(presentation.frozenBadgeText)
        XCTAssertTrue(presentation.modelAndANumber.contains("Mac14,2"))
        XCTAssertFalse(presentation.modelAndANumber.contains("Mac16,8"))
        XCTAssertTrue(presentation.ecid.uppercased().contains(
            ecidB.uppercased()))
    }

    func testLiveValuesWinWhenObservedIsComplete() {
        let presentation = PortHeroIdentityPresentation.make(
            observed: observed(
                ecid: ecidA, model: "Mac14,2", chip: 0x6040, board: 0x04),
            activeTask: makeTask(canonicalHex: ecidA))
        XCTAssertFalse(presentation.isFrozenIdentity)
        XCTAssertTrue(presentation.modelAndANumber.contains("Mac14,2"))
        XCTAssertFalse(presentation.modelAndANumber.contains("Mac16,8"))
    }

    func testWorkbenchNeverLeaksBoardIDOrChipIDLiterals() throws {
        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        XCTAssertFalse(workbench.contains("BoardID"))
        XCTAssertFalse(workbench.contains("ChipID"))
    }

    // MARK: - 5. 非 Apple 外设 / DP 软确认交互

    func testClearToSendSendsImmediatelyAndArmsOnlyOnce() async {
        let gate = PortCommandSoftConfirmGate()
        var events: [String] = []
        let outcome = await gate.run(
            frozen: safetyTarget(),
            evaluate: { _ in .clearToSend(reason: "fixture") },
            confirm: { _, _ in
                XCTFail("放行路径不得弹确认")
                return false
            },
            currentTarget: { nil },
            armAutoNavigation: { portID in events.append("arm:\(portID)") },
            perform: { events.append("send") })
        XCTAssertEqual(outcome, .sentImmediately)
        XCTAssertEqual(gate.sendCount, 1)
        XCTAssertEqual(gate.armCount, 1)
        XCTAssertEqual(events, ["arm:port-a", "send"],
                       "arm 必须在即将发送前，且只 arm 一次")
        XCTAssertEqual(gate.evaluateCount, 1)
    }

    func testCancelOrWindowCloseSendsNothing() async {
        for wantsSend in [false] {
            let gate = PortCommandSoftConfirmGate()
            var sent = false
            var armed = false
            let outcome = await gate.run(
                frozen: safetyTarget(),
                evaluate: { _ in
                    .confirmNonAppleOrDisplay(
                        deviceName: "Samsung SSD",
                        kind: .nonAppleUSBPeripheral,
                        reason: "nonApple")
                },
                confirm: { _, _ in wantsSend },
                currentTarget: { self.safetyTarget() },
                armAutoNavigation: { _ in armed = true },
                perform: { sent = true })
            XCTAssertEqual(outcome, .canceled(deviceName: "Samsung SSD"))
            XCTAssertFalse(sent, "取消 / 关窗 / Esc 必须零发送")
            XCTAssertFalse(armed, "取消时绝不 arm autoNavigation")
            XCTAssertEqual(gate.sendCount, 0)
            XCTAssertEqual(gate.armCount, 0)
        }
    }

    func testConfirmWithChangedTargetIsRejectedWithoutSending() async {
        let gate = PortCommandSoftConfirmGate()
        var sent = false
        var armed = false
        let outcome = await gate.run(
            frozen: safetyTarget(portNumber: 1),
            evaluate: { _ in
                .confirmNonAppleOrDisplay(
                    deviceName: "Studio Display",
                    kind: .displayPortSink,
                    reason: "dp")
            },
            confirm: { _, kind in
                XCTAssertEqual(kind, .displayPortSink)
                return true
            },
            currentTarget: { self.safetyTarget(portNumber: 3) },
            armAutoNavigation: { _ in armed = true },
            perform: { sent = true })
        XCTAssertEqual(outcome, .targetChanged(deviceName: "Studio Display"))
        XCTAssertFalse(sent, "目标变化必须拒发")
        XCTAssertFalse(armed, "拒发时绝不 arm autoNavigation")
        XCTAssertEqual(gate.sendCount, 0)
    }

    func testConfirmUnchangedTargetSendsAfterConfirmation() async {
        let gate = PortCommandSoftConfirmGate()
        var events: [String] = []
        let outcome = await gate.run(
            frozen: safetyTarget(portNumber: 1),
            evaluate: { _ in
                .confirmNonAppleOrDisplay(
                    deviceName: "Anker Hub",
                    kind: .nonAppleUSBPeripheral,
                    reason: "nonApple")
            },
            confirm: { _, _ in true },
            currentTarget: { self.safetyTarget(portNumber: 1) },
            armAutoNavigation: { _ in events.append("arm") },
            perform: { events.append("send") })
        XCTAssertEqual(outcome, .confirmedAndSent(deviceName: "Anker Hub"))
        XCTAssertEqual(events, ["arm", "send"])
        XCTAssertEqual(gate.sendCount, 1)
        XCTAssertEqual(gate.armCount, 1)
    }

    func testDuplicateClicksAreSuppressedByOneShotToken() async {
        let gate = PortCommandSoftConfirmGate()
        var continuation: CheckedContinuation<Void, Never>?
        var sentCount = 0
        let first = Task { @MainActor in
            await gate.run(
                frozen: self.safetyTarget(),
                evaluate: { _ in
                    await withCheckedContinuation { pending in
                        continuation = pending
                    }
                    return .clearToSend(reason: "fixture")
                },
                confirm: { _, _ in false },
                currentTarget: { nil },
                perform: { sentCount += 1 })
        }
        await Task.yield()
        XCTAssertTrue(gate.isRunning)
        // 评估未结束时第二次点击 → 一次性令牌拦截，零新增评估、零发送。
        let second = await gate.run(
            frozen: safetyTarget(),
            evaluate: { _ in
                XCTFail("防连点令牌生效后不得再次评估")
                return .clearToSend(reason: "unexpected")
            },
            confirm: { _, _ in false },
            currentTarget: { nil },
            perform: { sentCount += 1 })
        XCTAssertEqual(second, .duplicateIgnored)
        XCTAssertEqual(gate.evaluateCount, 1)
        XCTAssertEqual(sentCount, 0)
        continuation?.resume()
        _ = await first.value
        XCTAssertEqual(sentCount, 1)
    }

    func testSoftConfirmWiringUsesNonBlockingAlertAndNoRunModal() throws {
        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        XCTAssertTrue(workbench.contains("PortCommandSafetyGuard.evaluate"))
        XCTAssertTrue(workbench.contains("withCheckedContinuation"))
        XCTAssertTrue(workbench.contains("NonBlockingAlert.present"))
        XCTAssertTrue(workbench.contains("alert.addButton(withTitle: L10n.t(\"取消\"))"))
        XCTAssertTrue(workbench.contains("alert.addButton(withTitle: L10n.t(\"仍要发送\"))"))
        XCTAssertFalse(workbench.contains("runModal"))
        // 严禁改 DeviceControlModel 的三个 perform 方法（这里只消费）。
        let model = try source(
            "Sources/DeviceCapturePrototype/Models.swift")
        XCTAssertTrue(model.contains("func performDFU()"))
        XCTAssertTrue(model.contains("func performReboot()"))
        XCTAssertTrue(model.contains("func performRecoveryMode()"))
    }

    // MARK: - 6. 日志与诊断 + 采集中红点 + 更新日志入口

    func testWorkspaceTabLogsRenamedAndRecordingBadgeProjection() {
        XCTAssertEqual(PrimaryWorkspaceTab.logs.title, "日志与诊断")
        XCTAssertEqual(
            PrimaryWorkspaceTab.allCases.map(\.title),
            ["端口与设备", "固件与恢复", "日志与诊断"])
        XCTAssertEqual(CaptureRecordingBadgeProjection.text, "● 采集中")
        XCTAssertTrue(CaptureRecordingBadgeProjection.isVisible(
            isCapturing: true))
        XCTAssertFalse(CaptureRecordingBadgeProjection.isVisible(
            isCapturing: false))
    }

    func testLogsTitleAndRedDotWiring() throws {
        let content = try source(
            "Sources/DeviceCapturePrototype/ContentView.swift")
        XCTAssertTrue(content.contains("case .logs: return \"日志与诊断\""))
        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        XCTAssertTrue(workbench.contains("case .logs: return \"日志与诊断\""))
        XCTAssertTrue(workbench.contains(
            "CaptureRecordingBadgeProjection.isVisible("))
        XCTAssertTrue(workbench.contains("workbench-capture-recording-badge"))
        // 原生分段 Picker 与其 AX 标识保持不动。
        XCTAssertTrue(workbench.contains("workbench-workspace-picker"))
        XCTAssertTrue(workbench.contains(".pickerStyle(.segmented)"))
    }

    func testSettingsChangelogSheetIsReadOnlyAndAddsNoTab() throws {
        let content = try source(
            "Sources/DeviceCapturePrototype/ContentView.swift")
        XCTAssertTrue(content.contains("settings-changelog-entry"))
        XCTAssertTrue(content.contains("AppChangelogSheet()"))
        XCTAssertTrue(content.contains(".sheet(isPresented: $showChangelog)"))
        XCTAssertTrue(content.contains("AppChangelogProvider.entries()"))
        // 截图夹具：仅 changelog 屏自动打开；生产零影响。
        XCTAssertTrue(content.contains(
            "\"MRA_UI_FIXTURE_SCREEN\"] == \"changelog\""))
        // 不新增 SettingsTab case。
        let tabSlice = try slice(
            content,
            from: "enum SettingsTab",
            to: "struct SettingsView")
        XCTAssertFalse(tabSlice.contains("case changelog"))
        XCTAssertEqual(AppChangelogProvider.entries().first?.version, "R11.32A8")
    }

    func testFixtureOnlyScreenshotEntriesExist() throws {
        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        XCTAssertTrue(workbench.contains("case \"logs\":"))
        XCTAssertTrue(workbench.contains("workspaceTab = .logs"))
        let content = try source(
            "Sources/DeviceCapturePrototype/ContentView.swift")
        XCTAssertTrue(content.contains("== \"changelog\""))
    }

    // MARK: - 6b. 直接消费 Track 1 冻结 Hub 纯值模型

    func testTrack1HubDownstreamDeviceItemIsConsumedDirectly() {
        let deviceItem = HubDownstreamDeviceItem(
            parentPortKey: "port-a",
            hubName: "Anker Hub",
            hubPortNumber: 3,
            canonicalECID: "0012682E0CFB401E",
            deviceName: "Mac14,2",
            isActiveRestore: true)
        let viewItem = WorkbenchHubDownstreamItem(
            deviceItem, restoreTargetID: "target-a")
        XCTAssertEqual(viewItem.parentPortKey, "port-a")
        XCTAssertEqual(viewItem.hubName, "Anker Hub")
        XCTAssertEqual(viewItem.hubPortNumber, 3)
        XCTAssertEqual(viewItem.canonicalECID, "0012682E0CFB401E")
        XCTAssertEqual(viewItem.deviceLabel, "Mac14,2")
        XCTAssertTrue(viewItem.isActiveRestore)
        XCTAssertEqual(
            WorkbenchHubProjection.childRowText(viewItem),
            "↳ Hub 口 3 · Mac14,2")
        XCTAssertTrue(WorkbenchHubProjection.showsSwitcher([
            viewItem,
            WorkbenchHubDownstreamItem(
                HubDownstreamDeviceItem(
                    parentPortKey: "port-a",
                    hubName: "Anker Hub",
                    hubPortNumber: 4,
                    canonicalECID: "00008103-001D39003660801E",
                    deviceName: "Mac16,8")),
        ]))
    }

    // MARK: - 7. 行高常量与 Hub 子行高度重载

    func testPortListMetricsKeepsFixedHeightsAndExtendsHubChildRows() {
        XCTAssertEqual(WorkbenchPortListMetrics.connectedRowHeight, 58)
        XCTAssertEqual(WorkbenchPortListMetrics.idleRowHeight, 44)
        XCTAssertEqual(WorkbenchPortListMetrics.maximumHeight, 190)
        // 旧签名语义不变。
        XCTAssertEqual(
            WorkbenchPortListMetrics.rowHeight(connected: true), 58)
        XCTAssertEqual(
            WorkbenchPortListMetrics.rowHeight(connected: false), 44)
        // 新增 Hub 子行高度重载。
        XCTAssertEqual(
            WorkbenchPortListMetrics.rowHeight(connected: true, hubChild: true),
            WorkbenchPortListMetrics.hubChildRowHeight)
        XCTAssertEqual(WorkbenchPortListMetrics.hubChildRowHeight, 32)
        // 视图里主机口行、子行、下一主机口行都处于 2pt 间距的同一视觉流：
        // 58 + 32 + 44 三行 + 两段 2pt 间距 = 138（旧签名 contentHeight([44,44,44]) 仍为 136）。
        XCTAssertEqual(
            WorkbenchPortListMetrics.contentHeight(
                rowHeights: [58, 44],
                hubChildRowCounts: [1, 0]),
            58 + 32 + 44 + 2 + 2)
        // 上限 190pt 仍生效（不因新增子行撑破）。
        XCTAssertEqual(
            WorkbenchPortListMetrics.contentHeight(
                rowHeights: Array(repeating: 58, count: 4),
                hubChildRowCounts: [2, 1, 1, 1]),
            190)
    }
}
