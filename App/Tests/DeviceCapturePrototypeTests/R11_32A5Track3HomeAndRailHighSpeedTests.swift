import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.32A5 Track 3 行为回归：主页英雄卡 / 快捷恢复卡 / 端口历史行 / 左栏
/// 接口行高速通道微状态 + DFU 口防插错速查与手动进 DFU 10 秒节拍器。
///
/// 本合同只做「纯投影 / 纯状态机 / 夹具映射」的真实行为断言：
/// - 左栏四态与双机并行不串台（attemptID / 冻结 ECID / 来源端口三重绑定）；
/// - 四个展示面（英雄卡、快捷卡、最近记录、历史行）同源一致性（同一观察值
///   必须得到同一文案与色调）；
/// - 最近记录对主任务 / 次任务 / 深度诊断的完整来源选择；
/// - 10 秒节拍器状态机（空闲 → 四键期 → 松三键保电源期 → 停止/重置清空）、
///   控制器空闲 0 定时器、满 10 秒仅响一次、离页取消；
/// - 截图夹具映射只在 `UIFixture.isActive` 时生效（生产不读该变量）；
/// - DFU 速查包含 M4 靠前口提示；
/// - 左栏 44pt / 58pt 固定行高与接线源码契约不退化。
@MainActor
final class R11_32A5Track3HomeAndRailHighSpeedTests: XCTestCase {

    // MARK: - 夹具

    private let attemptA = UUID(
        uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    private let attemptB = UUID(
        uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!
    private let ecidA = "0012682E0CFB401E"
    private let ecidB = "00008103-001D39003660801E"

    private func railInput(
        portKey: String,
        activeAttempt: UUID?,
        activeECID: String?,
        snapshotAttempt: UUID?,
        snapshotECID: String?,
        speedText: String?,
        usedHighSpeed: Bool?,
        isWarning: Bool = false,
        verifiedModel: Bool = false,
        deviceConnected: Bool = true
    ) -> PortRailHighSpeedInput {
        PortRailHighSpeedInput(
            portKey: portKey,
            hasActiveRestore: activeAttempt != nil,
            activeAttemptID: activeAttempt,
            activeCanonicalECID: activeECID,
            snapshotAttemptID: snapshotAttempt,
            snapshotCanonicalECID: snapshotECID,
            snapshotSpeedText: speedText,
            snapshotUsedHighSpeedChannel: usedHighSpeed,
            snapshotIsWarning: isWarning,
            isVerifiedHighSpeedModel: verifiedModel,
            isDeviceConnected: deviceConnected)
    }

    private func observation(
        speedText: String?,
        topologyText: String? = nil,
        usedHighSpeedChannel: Bool?,
        isAvailableHighSpeedModel: Bool? = nil,
        verifiedModelText: String? = nil,
        isWarning: Bool = false
    ) -> HighSpeedChannelObservation {
        HighSpeedChannelObservation(
            speedText: speedText,
            topologyText: topologyText,
            usedHighSpeedChannel: usedHighSpeedChannel,
            isAvailableHighSpeedModel: isAvailableHighSpeedModel,
            verifiedModelText: verifiedModelText,
            isWarning: isWarning)
    }

    /// 测试夹具：必须与生产映射同口径——主/次任务 `hasPhaseFold == true`，
    /// 深度诊断 `hasPhaseFold == false`（深诊没有内存阶段流，绝不伪造）。
    private func descriptor(
        _ source: Track3RecentRecordSource,
        identity: String,
        summary: String = "摘要",
        channel: HighSpeedChannelPresentation = .hidden,
        hasPhaseFold: Bool = true,
        attemptID: UUID? = nil
    ) -> Track3RecentRecordDescriptor {
        Track3RecentRecordDescriptor(
            source: source,
            identity: identity,
            summaryText: summary,
            outcome: nil,
            timestampText: nil,
            channel: channel,
            hasPhaseFold: hasPhaseFold,
            attemptID: attemptID)
    }

    private final class PingCounter {
        var count = 0
    }

    // MARK: - 源码读取（只做接线契约，不冒充渲染验证）

    private func root() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func source(_ relative: String) throws -> String {
        try String(
            contentsOf: root().appendingPathComponent(relative),
            encoding: .utf8)
    }

    // MARK: - 1. 左栏四态

    func testRailHighSpeedStateCoversFourContractStates() {
        let high = PortRailHighSpeedResolver.state(
            for: railInput(
                portKey: "AppleHPMDevice:2:1",
                activeAttempt: attemptA,
                activeECID: ecidA,
                snapshotAttempt: attemptA,
                // ECID 大小写/前缀差异必须归一化后仍视为同一台机器。
                snapshotECID: "0x0012682e0cfb401e",
                speedText: "10 Gb/s",
                usedHighSpeed: true))
        XCTAssertEqual(high, .highSpeedRestore(speedCode: "10G"))
        XCTAssertEqual(high.microLabel, "高速 · 10G")
        XCTAssertTrue(high.isHighSpeed)
        XCTAssertFalse(high.showsVerifiedModelDot)
        XCTAssertEqual(high.accessibilityText, "本口高速通道 · 10G 协商速率")

        let normal = PortRailHighSpeedResolver.state(
            for: railInput(
                portKey: "AppleHPMDevice:2:1",
                activeAttempt: attemptA,
                activeECID: ecidA,
                snapshotAttempt: attemptA,
                snapshotECID: ecidA,
                speedText: "480 Mb/s",
                usedHighSpeed: false))
        XCTAssertEqual(normal, .normalSpeedRestore(speedCode: "480M"))
        XCTAssertEqual(normal.microLabel, "正常 · 480M")
        XCTAssertFalse(normal.isHighSpeed)

        let verified = PortRailHighSpeedResolver.state(
            for: railInput(
                portKey: "AppleHPMDevice:3:2",
                activeAttempt: nil,
                activeECID: nil,
                snapshotAttempt: nil,
                snapshotECID: nil,
                speedText: nil,
                usedHighSpeed: nil,
                verifiedModel: true))
        XCTAssertEqual(verified, .verifiedModelAvailable)
        XCTAssertNil(verified.microLabel)
        XCTAssertTrue(verified.showsVerifiedModelDot)
        XCTAssertEqual(verified.accessibilityText, "本机型曾实测高速通道")

        let unverifiedIdle = PortRailHighSpeedResolver.state(
            for: railInput(
                portKey: "AppleHPMDevice:4:3",
                activeAttempt: nil,
                activeECID: nil,
                snapshotAttempt: nil,
                snapshotECID: nil,
                speedText: "480 Mb/s",
                usedHighSpeed: false,
                verifiedModel: false))
        XCTAssertEqual(unverifiedIdle, .none)
        XCTAssertNil(unverifiedIdle.microLabel)
        XCTAssertFalse(unverifiedIdle.showsVerifiedModelDot)
        XCTAssertNil(unverifiedIdle.accessibilityText)
    }

    // MARK: - 2. 双机并行不串台

    func testRailHighSpeedResolverNeverCrossTalksBetweenTwoPorts() {
        // A 机 10G、B 机 480M：两口各自读出自己的通道，绝不互相借值。
        let inputA = railInput(
            portKey: "AppleHPMDevice:2:1",
            activeAttempt: attemptA,
            activeECID: ecidA,
            snapshotAttempt: attemptA,
            snapshotECID: ecidA,
            speedText: "10 Gb/s",
            usedHighSpeed: true)
        let inputB = railInput(
            portKey: "AppleHPMDevice:3:2",
            activeAttempt: attemptB,
            activeECID: ecidB,
            snapshotAttempt: attemptB,
            snapshotECID: ecidB,
            speedText: "480 Mb/s",
            usedHighSpeed: false)
        let stateA = PortRailHighSpeedResolver.state(for: inputA)
        let stateB = PortRailHighSpeedResolver.state(for: inputB)
        XCTAssertEqual(stateA, .highSpeedRestore(speedCode: "10G"))
        XCTAssertEqual(stateB, .normalSpeedRestore(speedCode: "480M"))
        XCTAssertNotEqual(stateA, stateB)

        // 如果把 A 的快照误绑到 B 口（attemptID 不匹配）：B 必须零噪音。
        let bWithASnapshot = railInput(
            portKey: "AppleHPMDevice:3:2",
            activeAttempt: attemptB,
            activeECID: ecidB,
            snapshotAttempt: attemptA,
            snapshotECID: ecidA,
            speedText: "10 Gb/s",
            usedHighSpeed: true)
        XCTAssertEqual(
            PortRailHighSpeedResolver.state(for: bWithASnapshot), .none)

        // 如果把 A 的快照绑到 B 任务（attempt 匹配但 ECID 不匹配）：同样零噪音。
        let bWrongECID = railInput(
            portKey: "AppleHPMDevice:3:2",
            activeAttempt: attemptB,
            activeECID: ecidB,
            snapshotAttempt: attemptB,
            snapshotECID: ecidA,
            speedText: "10 Gb/s",
            usedHighSpeed: true)
        XCTAssertEqual(
            PortRailHighSpeedResolver.state(for: bWrongECID), .none)

        // 两机互换后结果跟随各自绑定，不残留上一轮状态。
        let swappedA = railInput(
            portKey: "AppleHPMDevice:2:1",
            activeAttempt: attemptA,
            activeECID: ecidA,
            snapshotAttempt: attemptA,
            snapshotECID: ecidA,
            speedText: "480 Mb/s",
            usedHighSpeed: false)
        XCTAssertEqual(
            PortRailHighSpeedResolver.state(for: swappedA),
            .normalSpeedRestore(speedCode: "480M"))
    }

    // MARK: - 3. 串台/告警/未绑定护栏

    func testRailHighSpeedResolverRejectsUnsafeInputs() {
        // 告警快照绝不亮灯。
        let warning = railInput(
            portKey: "P1",
            activeAttempt: attemptA,
            activeECID: ecidA,
            snapshotAttempt: attemptA,
            snapshotECID: ecidA,
            speedText: "10 Gb/s",
            usedHighSpeed: true,
            isWarning: true)
        XCTAssertEqual(PortRailHighSpeedResolver.state(for: warning), .none)

        // 通道类型未确认（三态 nil）：零噪音，绝不猜高速。
        let unconfirmed = railInput(
            portKey: "P1",
            activeAttempt: attemptA,
            activeECID: ecidA,
            snapshotAttempt: attemptA,
            snapshotECID: ecidA,
            speedText: "10 Gb/s",
            usedHighSpeed: nil)
        XCTAssertEqual(
            PortRailHighSpeedResolver.state(for: unconfirmed), .none)

        // 无速率文本：即使通道类型为 true 也不亮灯。
        let noSpeed = railInput(
            portKey: "P1",
            activeAttempt: attemptA,
            activeECID: ecidA,
            snapshotAttempt: attemptA,
            snapshotECID: ecidA,
            speedText: "   ",
            usedHighSpeed: true)
        XCTAssertEqual(PortRailHighSpeedResolver.state(for: noSpeed), .none)

        // 有活跃任务但快照未绑定 attemptID：即便机型已验证也不亮灯。
        let unboundButVerified = railInput(
            portKey: "P1",
            activeAttempt: attemptA,
            activeECID: ecidA,
            snapshotAttempt: nil,
            snapshotECID: nil,
            speedText: nil,
            usedHighSpeed: nil,
            verifiedModel: true)
        XCTAssertEqual(
            PortRailHighSpeedResolver.state(for: unboundButVerified), .none)

        // 已验证机型但未接设备：不挂指示点。
        let verifiedDisconnected = railInput(
            portKey: "P1",
            activeAttempt: nil,
            activeECID: nil,
            snapshotAttempt: nil,
            snapshotECID: nil,
            speedText: nil,
            usedHighSpeed: nil,
            verifiedModel: true,
            deviceConnected: false)
        XCTAssertEqual(
            PortRailHighSpeedResolver.state(for: verifiedDisconnected), .none)

        // 已验证机型 + 活跃普通速率任务：以真实速率为主，不冒充高速灯。
        let verifiedNormal = railInput(
            portKey: "P1",
            activeAttempt: attemptA,
            activeECID: ecidA,
            snapshotAttempt: attemptA,
            snapshotECID: ecidA,
            speedText: "480 Mb/s",
            usedHighSpeed: false,
            verifiedModel: true)
        XCTAssertEqual(
            PortRailHighSpeedResolver.state(for: verifiedNormal),
            .normalSpeedRestore(speedCode: "480M"))

        // 空端口键 / nil 输入：零噪音。
        XCTAssertEqual(
            PortRailHighSpeedResolver.state(
                for: railInput(
                    portKey: "   ",
                    activeAttempt: nil,
                    activeECID: nil,
                    snapshotAttempt: nil,
                    snapshotECID: nil,
                    speedText: nil,
                    usedHighSpeed: nil)),
            .none)
        XCTAssertEqual(PortRailHighSpeedResolver.state(for: nil), .none)
    }

    // MARK: - 4. 速率短码

    func testRailSpeedCodeFormatting() {
        XCTAssertEqual(
            PortRailHighSpeedResolver.speedCode("10 Gb/s"), "10G")
        XCTAssertEqual(
            PortRailHighSpeedResolver.speedCode("5 Gb/s"), "5G")
        XCTAssertEqual(
            PortRailHighSpeedResolver.speedCode("480 Mb/s"), "480M")
        XCTAssertEqual(
            PortRailHighSpeedResolver.speedCode("20 Gb/s"), "20G")
        XCTAssertEqual(
            PortRailHighSpeedResolver.speedCode("1.5 Mb/s"), "1.5M")
        XCTAssertEqual(
            PortRailHighSpeedResolver.speedCode("10000000000"), "10G")
        XCTAssertEqual(
            PortRailHighSpeedResolver.speedCode("480000000"), "480M")
        XCTAssertNil(PortRailHighSpeedResolver.speedCode(nil))
        XCTAssertNil(PortRailHighSpeedResolver.speedCode("  "))
        XCTAssertEqual(
            PortRailHighSpeedResolver.normalizedECID(" 0x0012682e0cfb401e "),
            "0012682E0CFB401E")
        // T2 的 `<CPID>-<ECID>` 与纯 16 位十六进制两种书写形式必须归一化一致。
        XCTAssertEqual(
            PortRailHighSpeedResolver.normalizedECID(
                "00008103-001d39003660801e"),
            PortRailHighSpeedResolver.normalizedECID(
                "00008103001D39003660801E"))
        XCTAssertNil(PortRailHighSpeedResolver.normalizedECID(" "))
    }

    // MARK: - 5. 四个展示面同源一致性

    func testHighSpeedPresentationIsSingleSourceAcrossFourSurfaces() {
        let liveObservation = observation(
            speedText: "10 Gb/s",
            topologyText: "直连主机",
            usedHighSpeedChannel: true)
        // 已落盘历史字段走同一投影（历史行 / 最近记录共用）。
        let historyObservation = HighSpeedChannelObservation(
            historyLinkSpeedText: "10 Gb/s",
            historyTopologyText: "直连主机",
            historyUsedHighSpeedChannel: true)

        let hero = HighSpeedChannelPresentation.make(liveObservation)
        let quick = HighSpeedChannelPresentation.make(liveObservation)
        let recent = HighSpeedChannelPresentation.make(liveObservation)
        let history = HighSpeedChannelPresentation.make(historyObservation)

        XCTAssertEqual(hero, quick)
        XCTAssertEqual(hero, recent)
        XCTAssertEqual(hero, history)
        XCTAssertEqual(hero.displayText, "高速通道 · 10 Gb/s")
        XCTAssertEqual(hero.detailText, "直连主机")
        XCTAssertEqual(hero.tone, .highSpeed)
        XCTAssertTrue(hero.isHighSpeedLamp)
        XCTAssertTrue(hero.isVisible)

        // 历史行直接消费的入口与本投影同源。
        XCTAssertEqual(
            HighSpeedChannelPresentation.make(
                HighSpeedChannelObservation(
                    historyLinkSpeedText: "10 Gb/s",
                    historyTopologyText: "直连主机",
                    historyUsedHighSpeedChannel: true)),
            hero)
    }

    // MARK: - 6. 普通速率 + 已验证机型：并列说明，不冒充高速

    func testNormalSpeedWithVerifiedModelKeepsCapabilitySeparate() {
        let presentation = HighSpeedChannelPresentation.make(
            observation(
                speedText: "480 Mb/s",
                topologyText: "直连主机",
                usedHighSpeedChannel: false,
                isAvailableHighSpeedModel: true,
                verifiedModelText: "本机型曾实测 10 Gb/s"))
        XCTAssertEqual(
            presentation,
            .activeNormalSpeed(
                text: "正常刷机 · 480 Mb/s",
                detail: "直连主机 · 本机型曾实测 10 Gb/s"))
        XCTAssertEqual(presentation.tone, .normal)
        XCTAssertFalse(presentation.isHighSpeedLamp)
        XCTAssertFalse(
            presentation.displayText?.contains("高速通道 · ") == true)
    }

    // MARK: - 7. 未知 / 告警 / 仅可用

    func testHighSpeedPresentationUnknownWarningAndVerifiedOnly() {
        // 告警一律不亮灯。
        XCTAssertEqual(
            HighSpeedChannelPresentation.make(
                observation(
                    speedText: "10 Gb/s",
                    usedHighSpeedChannel: true,
                    isWarning: true)),
            .hidden)

        // 只命中机型基准（没有实时速率）：仅展示「可用高速通道」，不冒充当前高速。
        let verifiedOnly = HighSpeedChannelPresentation.make(
            observation(
                speedText: nil,
                usedHighSpeedChannel: nil,
                isAvailableHighSpeedModel: true,
                verifiedModelText: "本机型曾实测 10 Gb/s"))
        XCTAssertEqual(
            verifiedOnly,
            .verifiedModelOnly(text: "可用高速通道（本机型曾实测 10 Gb/s）"))
        XCTAssertEqual(verifiedOnly.tone, .available)
        XCTAssertFalse(verifiedOnly.isHighSpeedLamp)

        // 无速率无基准：隐藏。
        XCTAssertEqual(
            HighSpeedChannelPresentation.make(
                observation(
                    speedText: nil,
                    usedHighSpeedChannel: nil)),
            .hidden)

        // 有速率但通道类型未确认：中性提示，不判高速也不判正常。
        let unknown = HighSpeedChannelPresentation.make(
            observation(
                speedText: "10 Gb/s",
                usedHighSpeedChannel: nil))
        XCTAssertEqual(
            unknown,
            .unknownSpeedType(text: "协商速率 10 Gb/s（通道类型未确认）"))
        XCTAssertEqual(unknown.tone, .neutral)
        XCTAssertFalse(unknown.isHighSpeedLamp)
    }

    // MARK: - 8. 最近记录三来源

    func testRecentRecordComposerCoversPrimarySecondaryAndDeep() {
        let primary = descriptor(
            .primaryTask,
            identity: attemptA.uuidString,
            summary: "恢复 · 左侧下方 · 成功",
            channel: HighSpeedChannelPresentation.make(
                observation(
                    speedText: "10 Gb/s",
                    usedHighSpeedChannel: true)))
        let secondary = descriptor(
            .secondaryTask,
            identity: attemptB.uuidString,
            summary: "恢复 · 右侧 · 执行中",
            channel: HighSpeedChannelPresentation.make(
                observation(
                    speedText: "480 Mb/s",
                    usedHighSpeedChannel: false)))
        let deep = descriptor(
            .deepDiagnosis,
            identity: "deep-session-1",
            summary: "success · exit 0",
            channel: .verifiedModelOnly(
                text: "可用高速通道（本机型曾实测 10 Gb/s）"),
            hasPhaseFold: false)

        let entries = Track3RecentRecordComposer.entries(
            primary: primary,
            secondary: secondary,
            deepDiagnosis: deep)
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(
            entries.map(\.source),
            [.primaryTask, .secondaryTask, .deepDiagnosis])
        XCTAssertEqual(
            Track3RecentRecordComposer.availableSources(entries: entries),
            Track3RecentRecordSource.allCases)
        XCTAssertEqual(entries[0].channelText, "高速通道 · 10 Gb/s")
        XCTAssertEqual(entries[1].channelText, "正常刷机 · 480 Mb/s")
        XCTAssertEqual(
            entries[2].channelText,
            "可用高速通道（本机型曾实测 10 Gb/s）")
        // 摘要与阶段折叠能力随来源保留，深诊不伪造阶段流。
        XCTAssertEqual(entries[0].summaryText, primary.summaryText)
        XCTAssertTrue(entries[0].hasPhaseFold)
        XCTAssertFalse(entries[2].hasPhaseFold)
        XCTAssertEqual(entries[2].attemptID, nil)

        // 单一深诊来源：仍可用，来源回落到深诊而不是空。
        let deepOnly = Track3RecentRecordComposer.entries(
            primary: nil,
            secondary: nil,
            deepDiagnosis: deep)
        XCTAssertEqual(deepOnly.map(\.source), [.deepDiagnosis])
        XCTAssertEqual(
            Track3RecentRecordComposer.resolvedSource(
                preferred: .primaryTask,
                entries: deepOnly),
            .deepDiagnosis)

        // 空数据：无来源、无条目。
        let empty = Track3RecentRecordComposer.entries(
            primary: nil,
            secondary: nil,
            deepDiagnosis: nil)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertNil(
            Track3RecentRecordComposer.resolvedSource(
                preferred: nil,
                entries: empty))
    }

    // MARK: - 9. 最近记录来源选择 / 去重 / 上限

    func testRecentRecordComposerSelectionAndLimits() {
        let primary = descriptor(.primaryTask, identity: "a")
        let secondary = descriptor(.secondaryTask, identity: "b")
        let deep = descriptor(.deepDiagnosis, identity: "c")
        let entries = Track3RecentRecordComposer.entries(
            primary: primary,
            secondary: secondary,
            deepDiagnosis: deep)

        XCTAssertEqual(
            Track3RecentRecordComposer.resolvedSource(
                preferred: .secondaryTask,
                entries: entries),
            .secondaryTask)
        XCTAssertEqual(
            Track3RecentRecordComposer.resolvedSource(
                preferred: .deepDiagnosis,
                entries: entries),
            .deepDiagnosis)
        XCTAssertEqual(
            Track3RecentRecordComposer.resolvedSource(
                preferred: nil,
                entries: entries),
            .primaryTask)

        // 同一来源重复只保留第一条；不同来源同 identity 属不同记录。
        let duplicatedPrimary = Track3RecentRecordComposer.entries(
            primary: primary,
            secondary: descriptor(
                .primaryTask, identity: "a"),
            deepDiagnosis: nil)
        XCTAssertEqual(duplicatedPrimary.map(\.source), [.primaryTask])

        let one = Track3RecentRecordComposer.entries(
            primary: primary,
            secondary: secondary,
            deepDiagnosis: deep,
            limit: 1)
        XCTAssertEqual(one.map(\.source), [.primaryTask])
        XCTAssertTrue(
            Track3RecentRecordComposer.entries(
                primary: primary,
                secondary: secondary,
                deepDiagnosis: deep,
                limit: 0).isEmpty)
    }

    // MARK: - 10. 节拍器纯状态机

    func testDFUMetronomeMachineFullCycle() {
        var machine = DFUHoldMetronomeMachine()
        XCTAssertEqual(machine.phase, .idle)
        XCTAssertFalse(machine.isRunning)
        XCTAssertNil(machine.progressText)
        XCTAssertEqual(machine.fraction, 0)
        XCTAssertEqual(
            machine.promptText, DFUHoldMetronomeMachine.idlePrompt)

        machine.start()
        XCTAssertEqual(machine.phase, .holdFourKeys(second: 1))
        XCTAssertTrue(machine.isRunning)
        XCTAssertEqual(
            machine.promptText, DFUHoldMetronomeMachine.fourKeyPrompt)
        // 四键期提示必须完整给出四个按键。
        for key in ["左 Ctrl", "左 Opt", "右 Shift", "电源键"] {
            XCTAssertTrue(
                machine.promptText.contains(key),
                "四键期提示缺少：\(key)")
        }
        XCTAssertEqual(machine.progressText, "第 1 / 10 秒")
        XCTAssertEqual(machine.fraction, 0.1, accuracy: 0.0001)

        for expected in 2...10 {
            XCTAssertFalse(machine.advanceOneSecond())
            XCTAssertEqual(
                machine.phase, .holdFourKeys(second: expected))
        }
        XCTAssertEqual(machine.progressText, "第 10 / 10 秒")
        XCTAssertEqual(machine.fraction, 1, accuracy: 0.0001)

        // 满 10 秒：切换「松开三键保电源」阶段，且仅提示切换一次。
        XCTAssertTrue(machine.advanceOneSecond())
        XCTAssertEqual(machine.phase, .holdPowerOnly)
        XCTAssertEqual(
            machine.promptText, DFUHoldMetronomeMachine.powerOnlyPrompt)
        XCTAssertTrue(machine.promptText.contains("松开三键"))
        XCTAssertTrue(machine.promptText.contains("5～10 秒"))
        XCTAssertNil(machine.progressText)
        XCTAssertFalse(machine.advanceOneSecond())

        // 停止 / 重置都清空回空闲。
        machine.stop()
        XCTAssertEqual(machine.phase, .idle)
        machine.start()
        XCTAssertEqual(machine.phase, .holdFourKeys(second: 1))
        machine.reset()
        XCTAssertEqual(machine.phase, .idle)
    }

    // MARK: - 11. 控制器空闲 0 定时器 / 离页取消

    func testDFUMetronomeControllerIdleTimerAndCancellation() {
        let pings = PingCounter()
        let controller = DFUHoldMetronomeController(
            environment: [:],
            isFixtureActive: false,
            ping: { pings.count += 1 })
        XCTAssertFalse(controller.isTimerActive)
        XCTAssertFalse(controller.isRunning)
        XCTAssertFalse(controller.isFixturePreview)
        XCTAssertEqual(controller.phase, .idle)

        controller.start()
        XCTAssertTrue(controller.isTimerActive)
        XCTAssertEqual(controller.phase, .holdFourKeys(second: 1))

        controller.stop()
        XCTAssertFalse(controller.isTimerActive)
        XCTAssertEqual(controller.phase, .idle)

        controller.start()
        XCTAssertTrue(controller.isTimerActive)
        // 关闭卡片 / 离页：立即销毁定时器并回到空闲。
        controller.cancelOnDisappear()
        XCTAssertFalse(controller.isTimerActive)
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertEqual(pings.count, 0)
        XCTAssertEqual(controller.chimeCount, 0)
    }

    // MARK: - 12. 满 10 秒仅响一次且自动停表

    func testDFUMetronomeControllerChimesOnceAndStopsTimer() {
        let pings = PingCounter()
        let controller = DFUHoldMetronomeController(
            environment: [:],
            isFixtureActive: false,
            ping: { pings.count += 1 })
        controller.start()
        for _ in 0..<10 {
            controller.tick()
        }
        XCTAssertEqual(controller.phase, .holdPowerOnly)
        XCTAssertEqual(controller.chimeCount, 1)
        XCTAssertEqual(pings.count, 1)
        XCTAssertFalse(controller.isTimerActive)
        XCTAssertNil(controller.machine.progressText)
        // 真实跑完不是「夹具预览」：卡片必须显示真实阶段而不是截图注记。
        XCTAssertFalse(controller.isFixturePreview)

        // 再 tick 也不会重复响铃或改变阶段。
        controller.tick()
        XCTAssertEqual(controller.chimeCount, 1)
        XCTAssertEqual(pings.count, 1)
        XCTAssertEqual(controller.phase, .holdPowerOnly)

        controller.reset()
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertFalse(controller.isTimerActive)
    }

    // MARK: - 13. 夹具映射（仅夹具激活生效）

    func testDFUMetronomeFixtureMappingOnlyWhenFixtureActive() {
        // 0 / 7 / done → 三个展示态。
        XCTAssertEqual(
            DFUHoldMetronomeFixtureMode.resolve(
                environment: ["MRA_UI_DFU_METRONOME_FIXTURE": "0"],
                isFixtureActive: true),
            .idle)
        XCTAssertEqual(
            DFUHoldMetronomeFixtureMode.resolve(
                environment: ["MRA_UI_DFU_METRONOME_FIXTURE": "7"],
                isFixtureActive: true),
            .seventhSecond)
        XCTAssertEqual(
            DFUHoldMetronomeFixtureMode.resolve(
                environment: ["MRA_UI_DFU_METRONOME_FIXTURE": "done"],
                isFixtureActive: true),
            .done)
        XCTAssertEqual(
            DFUHoldMetronomeFixtureMode.resolve(
                environment: ["MRA_UI_DFU_METRONOME_FIXTURE": "DONE"],
                isFixtureActive: true),
            .done)
        XCTAssertEqual(DFUHoldMetronomeFixtureMode.knownValues, ["0", "7", "done"])
        XCTAssertEqual(
            DFUHoldMetronomeFixtureMode.seventhSecond.phase,
            .holdFourKeys(second: 7))
        XCTAssertEqual(
            DFUHoldMetronomeFixtureMode.done.phase, .holdPowerOnly)

        // 非法值 / 空值 / 非夹具：nil（生产路径不读该变量、不进入展示态）。
        XCTAssertNil(
            DFUHoldMetronomeFixtureMode.resolve(
                environment: ["MRA_UI_DFU_METRONOME_FIXTURE": "9"],
                isFixtureActive: true))
        XCTAssertNil(
            DFUHoldMetronomeFixtureMode.resolve(
                environment: ["MRA_UI_DFU_METRONOME_FIXTURE": "  "],
                isFixtureActive: true))
        XCTAssertNil(
            DFUHoldMetronomeFixtureMode.resolve(
                environment: ["MRA_UI_DFU_METRONOME_FIXTURE": "7"],
                isFixtureActive: false))
        XCTAssertFalse(
            DFUHoldMetronomeFixtureMode.isPreviewRequested(
                environment: ["MRA_UI_DFU_METRONOME_FIXTURE": "7"],
                isFixtureActive: false))
        XCTAssertTrue(
            DFUHoldMetronomeFixtureMode.isPreviewRequested(
                environment: ["MRA_UI_DFU_METRONOME_FIXTURE": "7"],
                isFixtureActive: true))
        XCTAssertTrue(
            DFUHoldMetronomeFixtureMode.isFixtureEnvironmentActive(
                environment: ["MRA_UI_FIXTURE": "restore-running"]))
        XCTAssertFalse(
            DFUHoldMetronomeFixtureMode.isFixtureEnvironmentActive(
                environment: ["MRA_UI_FIXTURE": "   "]))
        XCTAssertFalse(
            DFUHoldMetronomeFixtureMode.isFixtureEnvironmentActive(
                environment: [:]))

        // 夹具控制器：只进入展示态，不创建定时器（截图路径 0 定时器）。
        let preview = DFUHoldMetronomeController(
            environment: ["MRA_UI_DFU_METRONOME_FIXTURE": "7"],
            isFixtureActive: true,
            ping: {})
        XCTAssertEqual(preview.phase, .holdFourKeys(second: 7))
        XCTAssertFalse(preview.isTimerActive)
        XCTAssertTrue(preview.isFixturePreview)
        XCTAssertEqual(
            preview.machine.progressText, "第 7 / 10 秒")

        let donePreview = DFUHoldMetronomeController(
            environment: ["MRA_UI_DFU_METRONOME_FIXTURE": "done"],
            isFixtureActive: true,
            ping: {})
        XCTAssertEqual(
            donePreview.phase, .holdPowerOnly)
        XCTAssertFalse(donePreview.isTimerActive)

        let idlePreview = DFUHoldMetronomeController(
            environment: ["MRA_UI_DFU_METRONOME_FIXTURE": "0"],
            isFixtureActive: true,
            ping: {})
        XCTAssertEqual(idlePreview.phase, .idle)
        XCTAssertFalse(idlePreview.isTimerActive)

        // 非夹具环境即使变量存在也完全不生效。
        let production = DFUHoldMetronomeController(
            environment: ["MRA_UI_DFU_METRONOME_FIXTURE": "7"],
            isFixtureActive: false,
            ping: {})
        XCTAssertEqual(production.phase, .idle)
        XCTAssertFalse(production.isTimerActive)
        XCTAssertFalse(production.isFixturePreview)
    }

    // MARK: - 14. DFU 口防插错速查

    func testDFUPlacementCheatSheetCoversM4FrontPortAndOthers() {
        let entries = PortDFUPlacementCheatSheet.entries
        XCTAssertEqual(entries.count, 5)
        let highlighted = entries.filter(\.isHighlighted)
        XCTAssertEqual(highlighted.count, 2, "M4 两个机型必须高亮为靠前口")
        let highlightedModels = highlighted
            .map(\.modelText)
            .joined(separator: " | ")
        XCTAssertTrue(highlightedModels.contains("M4 MacBook Pro 14"))
        XCTAssertTrue(highlightedModels.contains("标准版 M4"))
        XCTAssertTrue(highlightedModels.contains("MacBook Air"))
        XCTAssertTrue(highlightedModels.contains("2025"))
        for entry in highlighted {
            XCTAssertEqual(entry.portText, "左侧靠前口（远离转轴）")
        }

        let lines = PortDFUPlacementCheatSheet.lines
            .joined(separator: "\n")
        XCTAssertGreaterThanOrEqual(
            lines.components(separatedBy: "远离转轴").count - 1,
            2,
            "两条 M4 机型都必须写明远离转轴")
        XCTAssertTrue(lines.contains("左侧靠转轴口"))
        XCTAssertTrue(lines.contains("其余 Apple Silicon 笔记本"))
        XCTAssertTrue(lines.contains("T2"))
        XCTAssertTrue(lines.contains("右侧 / 前口"))
        XCTAssertTrue(lines.contains("台式机"))
        XCTAssertTrue(lines.contains("网口 / 电源接口旁"))
        XCTAssertFalse(PortDFUPlacementCheatSheet.footnote.isEmpty)
    }

    // MARK: - 15. 左栏 44/58pt 行高与接线契约（源码级守卫）

    func testRailRowKeepsFixed44And58HeightsAndWiring() throws {
        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        // 固定两档行高契约：新增微状态不得改变行高计算。
        XCTAssertTrue(
            workbench.contains(
                ".frame(height: presentation.detail2 == nil ? 44 : 58)"),
            "左栏行高必须保持 44pt / 58pt 两档固定值")
        XCTAssertTrue(workbench.contains(
            "\"port-rail-highspeed-\\(presentation.portKey)\""))
        XCTAssertTrue(workbench.contains(
            "\"port-rail-highspeed-dot-\\(presentation.portKey)\""))
        XCTAssertTrue(workbench.contains("highSpeed: railHighSpeedState(for: port)"))
        XCTAssertTrue(workbench.contains("USBLinkSpeedCenter.shared"))
        XCTAssertTrue(workbench.contains("port-hero-highspeed-badge"))
        XCTAssertTrue(
            workbench.contains("displaySnapshot("),
            "英雄卡/左栏必须只消费 Track 1 共享快照 API")

        // 视图层铁律：不在视图里写历史 / 晋级机型。
        XCTAssertFalse(workbench.contains("VerifiedHighSpeedModelStore"))
        XCTAssertFalse(workbench.contains("USBLinkSpeedCenter.shared.record"))
    }

    // MARK: - 16. 四个展示面接线契约（同源 + 零第二套状态来源）

    func testViewWiringConsumesSingleSharedProjectionAndLamps() throws {
        let card = try source(
            "Sources/DeviceCapturePrototype/PortQuickRestoreCard.swift")
        let sections = try source(
            "Sources/DeviceCapturePrototype/PortDeviceOverviewSections.swift")

        // 快捷卡与英雄卡共用同一只读快照中心与同一徽章；不自建第二套灯状态源。
        XCTAssertTrue(card.contains("USBLinkSpeedCenter.shared"))
        XCTAssertTrue(card.contains("quick-restore-highspeed-badge"))
        XCTAssertTrue(card.contains("availabilitySnapshot("))
        // 视图文件绝不直接引入 IOKit（IOKit 查询只在 Track 1 探针内部）。
        XCTAssertFalse(card.contains("import IOKit"))

        // 历史行通道信息来自统一投影，并且有稳定可访问标识。
        XCTAssertTrue(sections.contains("HighSpeedChannelObservation.make(record: record)"))
        XCTAssertTrue(
            sections.contains(
                "\"port-history-channel-\\(record.attemptID.uuidString)\""))
        // 速查与节拍器放在排查指引卡内，且节拍器按钮有稳定标识。
        XCTAssertTrue(sections.contains("port-dfu-placement-cheatsheet"))
        XCTAssertTrue(sections.contains("port-dfu-metronome"))
        XCTAssertTrue(sections.contains("port-dfu-metronome-start"))
        XCTAssertTrue(sections.contains("port-dfu-metronome-stop"))
        XCTAssertTrue(sections.contains("port-dfu-metronome-reset"))
        XCTAssertTrue(sections.contains(".onDisappear { metronome.cancelOnDisappear() }"))
        // 视图层不写历史 / 不晋级机型。
        XCTAssertFalse(sections.contains("VerifiedHighSpeedModelStore"))
        XCTAssertFalse(card.contains("VerifiedHighSpeedModelStore"))
    }
}
