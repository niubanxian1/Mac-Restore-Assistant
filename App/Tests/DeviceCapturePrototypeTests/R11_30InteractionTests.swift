import XCTest
@testable import DeviceCapturePrototype
import Foundation

/// R11.30：交互与状态机精修批的回归守卫。
///
/// 覆盖：成功/失败/取消/UNKNOWN 终态策略、主页不自动跳页、共享父层确认层、
/// 主页一屏快刷卡、时序下拉 4 档文案、左栏恢复接管、实验通道下线、
/// 清理页退进程门禁白名单、中文日志 4 类探针降噪、S5 动态行高与空载文案。
final class R11_30InteractionTests: XCTestCase {

    private func root() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func source(_ relative: String) throws -> String {
        try String(contentsOf: root().appendingPathComponent(relative),
                   encoding: .utf8)
    }

    // MARK: - 工单 2：终态策略（success / failed / canceled / unknown）

    func testTerminalPresentationPolicyCoversAllFourOutcomes() {
        XCTAssertEqual(
            RestoreTerminalPresentationPolicy.presentation(for: .success),
            .autoReturnToPrepare)
        XCTAssertEqual(
            RestoreTerminalPresentationPolicy.presentation(for: .failure),
            .stayInTerminal)
        XCTAssertEqual(
            RestoreTerminalPresentationPolicy.presentation(for: .canceled),
            .stayInTerminal)
        XCTAssertEqual(
            RestoreTerminalPresentationPolicy.presentation(for: .unknown),
            .stayInTerminal)
        XCTAssertEqual(
            RestoreTerminalPresentationPolicy.presentation(for: nil),
            .stayInTerminal)
        XCTAssertTrue(
            RestoreTerminalPresentationPolicy.autoReturnsToPrepare(.success))
        XCTAssertFalse(
            RestoreTerminalPresentationPolicy.autoReturnsToPrepare(.failure))
    }

    func testSuccessBannerAndManualTerminalExitWiring() throws {
        let view = try source("Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        XCTAssertTrue(view.contains(".accessibilityIdentifier(\"restore-success-banner\")"))
        XCTAssertTrue(view.contains(".accessibilityIdentifier(\"restore-success-view-log\")"))
        XCTAssertTrue(view.contains(".accessibilityIdentifier(\"restore-success-banner-close\")"))
        XCTAssertTrue(view.contains("restore-success-return"))
        XCTAssertTrue(view.contains("ui3RequestedSuccessLogID = nil"))
        // 只读回看：不调用 dismissCompletedTaskForPresentation 清除记录。
        let logButtonStart = view.range(of: "L10n.t(\"查看本次日志\")")!.lowerBound
        let logButtonEnd = view.range(
            of: "L10n.t(\"关闭结果横幅\")",
            range: logButtonStart..<view.endIndex)!.lowerBound
        let logButtonBody = String(view[logButtonStart..<logButtonEnd])
        XCTAssertFalse(logButtonBody.contains("dismissCompletedTaskForPresentation"))
    }

    // MARK: - 工单 1：取消自动跳页 + 共享父层

    func testWorkbenchNoLongerAutoSwitchesTabs() throws {
        let workbench = try source("Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        XCTAssertFalse(workbench.contains("if active { activeTab = .restore }"))
        XCTAssertTrue(workbench.contains("已留在当前页"))
        // 类型与协调器保留（WorkbenchIntegrationTests 兼容）。
        XCTAssertTrue(workbench.contains("DFUAutoNavigationCoordinator"))
        XCTAssertTrue(workbench.contains("handleDFUConfirmation"))
    }

    func testSharedParentOwnsLifecycleDialogsAndLockBanner() throws {
        let workbench = try source("Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        // 生命周期提升
        XCTAssertTrue(workbench.contains("await restore.loadRestoreHistory()"))
        XCTAssertTrue(workbench.contains("restore.startFirmwareRealtimeTracking()"))
        XCTAssertTrue(workbench.contains("restore.syncFirmwareRealtimeTrackingForTaskState()"))
        // 未知事务锁定横幅 + 解除确认
        XCTAssertTrue(workbench.contains("r11-unknown-transaction-banner"))
        XCTAssertTrue(workbench.contains("showSharedUnknownAckConfirmation"))
        // 单一确认令牌
        XCTAssertTrue(workbench.contains("restore.freezeRestoreConfirmation("))
        XCTAssertTrue(workbench.contains("restore.beginRestoreOnlyAfterConfirmation("))
        XCTAssertTrue(workbench.contains("restore.beginReviveAfterConfirmation("))
        // DeepRestoreSheet 入口提升
        XCTAssertTrue(workbench.contains("DeepRestoreSheet("))
    }

    // MARK: - 工单 1.3：主页一屏快刷卡

    func testQuickRestoreCardHasBothModesAndRunningState() throws {
        let card = try source("Sources/DeviceCapturePrototype/PortQuickRestoreCard.swift")
        XCTAssertTrue(card.contains("enum PortQuickRestoreMode"))
        XCTAssertTrue(card.contains("case standard"))
        XCTAssertTrue(card.contains("case deepDiagnosis"))
        XCTAssertTrue(card.contains("quick-restore-mode-toggle"))
        XCTAssertTrue(card.contains("quick-restore-firmware-menu"))
        XCTAssertTrue(card.contains("quick-restore-revive"))
        XCTAssertTrue(card.contains("quick-restore-restore"))
        XCTAssertTrue(card.contains("quick-restore-deep-start"))
        XCTAssertTrue(card.contains("quick-restore-cancel"))
        XCTAssertTrue(card.contains("quick-restore-log-toggle"))
        XCTAssertTrue(card.contains("quick-restore-detail-link"))
        XCTAssertTrue(card.contains("详细恢复 / 导出证据 →"))
        XCTAssertTrue(card.contains("展开实时日志 ▾"))
        XCTAssertTrue(card.contains("查看详细恢复页 →"))
        // T2 机型深度诊断置灰
        XCTAssertTrue(card.contains("chipID == 0x8012"))
        let workbench = try source("Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        XCTAssertTrue(workbench.contains("firmwarePrewarmCard"))
        XCTAssertTrue(workbench.contains("PortQuickRestoreCard("))
    }

    // MARK: - 工单 3：时序下拉

    func testTimingDropdownUsesFourRealProfilesInOrder() {
        XCTAssertEqual(DFUTimingProfile.menuOrder, [
            .rebootGuided4000ms,
            .smartEarlyStop2300ms,
            .classicDualShot1500ms,
            .slowLink3500ms,
        ])
        XCTAssertEqual(
            DFUTimingProfile.slowLink3500ms.title,
            "慢链路 / 长线（3.5s）")
        XCTAssertFalse(
            DFUTimingProfile.slowLink3500ms.title.contains("强力连发"))
        XCTAssertEqual(
            DFUTimingProfile.rebootGuided4000ms.title,
            "重启引导（0x105→4.0s→0x106）")
        XCTAssertEqual(
            DFUTimingProfile.smartEarlyStop2300ms.title, "智能早停（2.3s）")
        XCTAssertEqual(
            DFUTimingProfile.classicDualShot1500ms.title, "经典双发（1.5s）")
        XCTAssertEqual(
            DFUTimingProfile.rebootGuided4000ms.shortTitle, "重启引导")
    }

    func testTimingDropdownWiringKeepsSettingsEntryAndDisableGate() throws {
        let workbench = try source("Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        let chipStart = workbench.range(of: "R11.30（P0-5）：改成原生原地下拉菜单")!.lowerBound
        let chipEnd = workbench.range(
            of: "dfuExperimentMenuControl",
            range: chipStart..<workbench.endIndex)!.lowerBound
        let chip = String(workbench[chipStart..<chipEnd])
        XCTAssertTrue(chip.contains("ForEach(DFUTimingProfile.menuOrder)"))
        XCTAssertTrue(chip.contains("openTimingSettings()"))
        XCTAssertTrue(chip.contains("查看时序详细说明…"))
        XCTAssertTrue(chip.contains("timingMenuDisabled"))
        XCTAssertTrue(chip.contains(".disabled(timingMenuDisabled)"))
    }

    // MARK: - 工单 4：左栏恢复接管

    private func makeRestoreTarget(portKey: String) -> RestoreTarget {
        RestoreTarget(
            ecid: 1, canonicalHex: "0000000000000001",
            productType: "Mac14,2", deviceClass: "MacBookAir10,1",
            boardID: 1, chipID: 0x8103, locationID: "00100000",
            connectionGeneration: 1, portKey: portKey,
            portDisplayName: "左侧上方", mode: .dfu,
            displayName: "MacBook Air")
    }

    private func task(
        portKey: String,
        outcome: RestoreOutcome? = nil,
        stepText: String = ""
    ) -> RestoreTaskSnapshot {
        let now = RestoreLifecycleClock.now()
        var snapshot = RestoreTaskSnapshot(
            id: UUID(), attemptID: UUID(),
            target: makeRestoreTarget(portKey: portKey),
            ipswURL: URL(fileURLWithPath: "/tmp/a.ipsw"),
            ipswIdentity: nil, firmwareLibraryEntryID: nil,
            buildManifestSHA256: "", wholeFileSHA256: nil,
            rawOutputDirectory: nil, metadata: nil,
            compatibility: HardwareCompatibility(status: .unverified, message: ""),
            rlmStatus: .notRequested, rlmOwnership: .notRequested,
            rlmFinalizedAt: nil, rlmDrainDurationSeconds: nil,
            rlmRawLogURL: nil,
            rawPersistencePolicy: RestoreRawPersistencePolicy(
                autoSaveDefault: false, saveThisRun: false,
                destinationDirectory: "", autoMonitorEnabled: false,
                spaceWarningThresholdBytes: nil, retentionPolicy: "none"),
            rawEvidenceStatus: .notRequested,
            lifecycle: RestoreLifecycleTimes(userConfirmed: now),
            attemptStage: .processRunning,
            userConfirmedAt: Date(), phase: .restoreActivityObserved,
            outcome: outcome, stepText: stepText)
        snapshot.stepText = stepText
        return snapshot
    }

    func testSidebarTakeoverOnlyForActiveTaskOnSelectedPort() {
        var progress = RestoreProgressSnapshot()
        progress.phase = .writingSystemImage
        progress.fraction = 0.39
        progress.elapsedSeconds = 42

        let active = task(portKey: "port-a")
        let text = RestoreSidebarWriteProgress.make(
            selectedPortKey: "port-a", task: active, progress: progress)
        XCTAssertNotNil(text)
        XCTAssertTrue(text?.contains("恢复写入中") == true)
        XCTAssertTrue(text?.contains("第 6/8 步") == true)
        XCTAssertTrue(text?.contains("39%") == true)
        XCTAssertTrue(text?.contains("00:42") == true)

        // 选中端口不匹配：不接管 → 真实「DFU 已断开」反馈得以透出。
        XCTAssertNil(RestoreSidebarWriteProgress.make(
            selectedPortKey: "port-b", task: active, progress: progress))
        // 终态（失败/取消/UNKNOWN）：立即撤除接管。
        for outcome in [RestoreOutcome.failure, .canceled, .unknown, .success] {
            XCTAssertNil(RestoreSidebarWriteProgress.make(
                selectedPortKey: "port-a",
                task: task(portKey: "port-a", outcome: outcome),
                progress: progress),
                "\(outcome) must not keep the write takeover")
        }
        // 无任务：不接管。
        XCTAssertNil(RestoreSidebarWriteProgress.make(
            selectedPortKey: "port-a", task: nil, progress: progress))
    }

    func testSidebarTakeoverIsWiredIntoExecutionFeedback() throws {
        let workbench = try source("Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        XCTAssertTrue(workbench.contains("workbench-restore-write-progress"))
        XCTAssertTrue(workbench.contains("RestoreSidebarWriteProgress.make("))
        XCTAssertTrue(workbench.contains("deviceExecutionFeedback"))
    }

    // MARK: - 工单 5：实验通道下线（保护 L10n 与旧行为）

    func testExperimentSectionRemovedFromSettingsButKeysRemain() throws {
        let settings = try source(
            "Sources/DeviceCapturePrototype/WorkbenchAppearanceSettingsView.swift")
        let bodyStart = settings.range(of: "var body: some View")!.lowerBound
        let bodyEnd = settings.range(
            of: "private func scrollToFixtureSection",
            range: bodyStart..<settings.endIndex)!.lowerBound
        let body = String(settings[bodyStart..<bodyEnd])
        XCTAssertFalse(body.contains("dfuExperimentSection\n"))
        XCTAssertTrue(settings.contains("private var dfuExperimentSection"))
        // 词典键与偏好字段保留（L10nCoverageTests 兼容）。
        let l10n = try source("Sources/DeviceCapturePrototype/L10n.swift")
        XCTAssertTrue(l10n.contains("DFU 实验通道"))
        let appearance = try source(
            "Sources/DeviceCapturePrototype/WorkbenchAppearance.swift")
        XCTAssertTrue(appearance.contains("dfuExperimentEnabled"))
        // 生产左栏不再渲染实验菜单（仅夹具进程）。
        let workbench = try source("Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        XCTAssertTrue(workbench.contains(
            "if appearance.dfuExperimentEnabled, UIFixture.isActive"))
    }

    // MARK: - 工单 6：清理页退进程白名单与门禁

    func testCleanupTerminationGateRequiresThreeClearChecks() {
        XCTAssertNil(ConfiguratorOccupancyTerminator.gateReason(
            restoreActive: false, operationBusy: false,
            unknownTransaction: false))
        XCTAssertNotNil(ConfiguratorOccupancyTerminator.gateReason(
            restoreActive: true, operationBusy: false,
            unknownTransaction: false))
        XCTAssertNotNil(ConfiguratorOccupancyTerminator.gateReason(
            restoreActive: false, operationBusy: true,
            unknownTransaction: false))
        XCTAssertNotNil(ConfiguratorOccupancyTerminator.gateReason(
            restoreActive: false, operationBusy: false,
            unknownTransaction: true))
    }

    func testCleanupTerminationWhitelistAndForbiddenProcesses() {
        for allowed in ["DeviceService", "SmartHubService",
                        "deviceservice", "smarthubservice"] {
            XCTAssertTrue(
                ConfiguratorOccupancyTerminator.isWhitelistedXPCExecutable(allowed),
                allowed)
        }
        for forbidden in ["cfgutil", "AMRestore", "MobileDeviceUpdater", "usbd"] {
            XCTAssertTrue(
                ConfiguratorOccupancyTerminator.isForbiddenExecutable(forbidden),
                forbidden)
            XCTAssertFalse(
                ConfiguratorOccupancyTerminator.isWhitelistedXPCExecutable(forbidden),
                forbidden)
        }
        XCTAssertTrue(
            ConfiguratorOccupancyTerminator.isWhitelistedApplicationBundle(
                "com.apple.configurator.ui"))
        XCTAssertFalse(
            ConfiguratorOccupancyTerminator.isWhitelistedApplicationBundle(
                "com.apple.AMPDevicesAgent"))
        // R11.32A2（Fix 2.3）：真实路径必须位于 Apple Configurator.app 内。
        XCTAssertTrue(
            ConfiguratorOccupancyTerminator.hasWhitelistedTarget(
                in: [
                    "/Applications/Apple Configurator.app/Contents/MacOS/DeviceService",
                    "/usr/local/bin/cfgutil",
                ]))
        XCTAssertFalse(
            ConfiguratorOccupancyTerminator.hasWhitelistedTarget(
                in: [
                    "/usr/local/bin/cfgutil",
                    "/usr/libexec/AMRestore",
                ]))
        XCTAssertFalse(
            ConfiguratorOccupancyTerminator.hasWhitelistedTarget(
                in: ["/tmp/DeviceService"]),
            "路径不在 Apple Configurator.app 内的同名进程不得作为白名单目标")
    }

    @MainActor
    func testCleanupTerminatorOnlySignalsWhitelistedXPC() async {
        let allowed = ConfiguratorOccupancyProcess(
            pid: 111, executableName: "deviceservice",
            displayName: "DeviceService")
        let allowedHub = ConfiguratorOccupancyProcess(
            pid: 222, executableName: "smarthubservice",
            displayName: "SmartHubService")
        let forbidden = ConfiguratorOccupancyProcess(
            pid: 333, executableName: "cfgutil", displayName: "cfgutil")
        var signalled: [pid_t] = []
        let report = await ConfiguratorOccupancyTerminator
            .terminateWhitelistedProcesses(
                appLister: { _ in [] },
                processLister: { [allowed, allowedHub, forbidden] },
                termSender: { pid in
                    signalled.append(pid)
                    return true
                })
        XCTAssertEqual(Set(signalled), [111, 222])
        XCTAssertEqual(report.terminatedXPC.count, 2)
        XCTAssertTrue(report.skipped.contains("cfgutil"))
        XCTAssertTrue(report.succeeded)
    }

    func testCleanupViewMountsTerminationButtonWithGate() throws {
        let view = try source("Sources/DeviceCapturePrototype/RestoreCacheCleanupView.swift")
        XCTAssertTrue(view.contains("r10-cache-terminate-occupancy"))
        XCTAssertTrue(view.contains("结束相关进程并刷新"))
        XCTAssertTrue(view.contains("restore.isRestoreTaskActive"))
        XCTAssertTrue(view.contains("ActiveOperationCoordinator.shared.isBusy"))
        XCTAssertTrue(view.contains("RestoreProcessLease.shared.hasUnknownTransaction()"))
        XCTAssertTrue(view.contains("scan()"))
    }

    // MARK: - 工单 7：中文日志 4 类探针降噪

    private func ingest(
        _ lines: [String],
        source: RestoreLiveLogSource = .prewarmFramework
    ) -> [RestoreLiveLogRecord] {
        let store = RestoreLiveChineseTimeline.shared
        store.reset()
        let attempt = UUID()
        for line in lines {
            store.ingest(attemptID: attempt, source: source, line: line)
        }
        return store.records(for: attempt)
    }

    func testRecoveryTransitionProbesBecomeInfoWithoutRawLine() {
        let lines = [
            "command device request for 'getenv anid' failed: 2008",
            "command device request for 'getenv epochs' failed: 2008",
            "command device request for 'getenv ota-uuid' failed: 2008",
            "Failed to copy env variable, error:21",
            "_copyDeviceProperty() failed for restore bootargs",
            "DeviceRequest failed: 0xe00002cd",
        ]
        let records = ingest(lines)
        XCTAssertEqual(records.count, lines.count)
        for record in records {
            XCTAssertEqual(record.kind, .info, record.chineseText)
            XCTAssertNil(record.rawOriginalLine, record.chineseText)
        }
    }

    func testRecoveryProbeCompositeLinesStillReportRealErrors() {
        // 复合行：探针 + 真实进度 → 进度（不能整体降噪）。
        let progressRecords = ingest([
            "Failed to copy env variable, error:21 | ASR restore progress: 40",
        ])
        XCTAssertEqual(progressRecords.last?.kind, .progress)
        XCTAssertTrue(progressRecords.last?.chineseText.contains("40%") == true)

        // 复合行：探针 + 真实错误 → fault，并保留原始英文行。
        let faultLine = "DeviceRequest failed: 0xe00002cd | State is now set to error: 9"
        let faultRecords = ingest([faultLine])
        XCTAssertEqual(faultRecords.last?.kind, .fault)
        XCTAssertEqual(faultRecords.last?.rawOriginalLine, faultLine)
    }

    func testRecoveryProbeExclusionGuardForRealRestoreContext() {
        // 与 0xe000404f 相同守卫：同行出现真实故障上下文词时绝不降噪。
        let line = "DeviceRequest failed: 0xe00002cd during restore personalization"
        let records = ingest([line])
        XCTAssertEqual(records.last?.kind, .fault)
        XCTAssertEqual(records.last?.rawOriginalLine, line)
    }

    func testExistingSilentProbesStillProduceNoRecord() {
        let records = ingest([
            "command device request for 'getenv radio-error' failed: 2008",
            "command device request for 'set_spin_on_panic default' failed: 2008",
            "command device request for 'getenv ramdisk-delay' failed: 2008",
            "devicerequest failed: 0xe000404f",
            "AMAuthInstallApImg4FindProperty: failed to find property tag",
        ])
        XCTAssertTrue(records.isEmpty)
    }

    func testConsecutiveDuplicateInfoLinesAreMerged() {
        let records = ingest([
            "Failed to copy env variable, error:21",
            "Failed to copy env variable, error:21",
            "Failed to copy env variable, error:21",
        ])
        XCTAssertEqual(records.count, 1)
    }

    // MARK: - 工单 8：S5 动态行高与空载文案

    func testPortListHeightUsesRealRowHeights() {
        // 1 口连机 + 2 口空载：58 + 44 + 44 + 2×2 = 150（旧 3×46=138 会裁切）。
        XCTAssertEqual(WorkbenchPortListMetrics.contentHeight(
            rowHeights: [58, 44, 44]), 150)
        XCTAssertEqual(WorkbenchPortListMetrics.contentHeight(
            rowHeights: [44, 44, 44]), 136)
        XCTAssertEqual(WorkbenchPortListMetrics.contentHeight(
            rowHeights: [58, 58, 58]), 178)
        XCTAssertEqual(WorkbenchPortListMetrics.contentHeight(
            rowHeights: Array(repeating: 58, count: 6)), 190)
        XCTAssertEqual(WorkbenchPortListMetrics.contentHeight(rowHeights: []), 0)
        XCTAssertEqual(WorkbenchPortListMetrics.rowHeight(connected: true), 58)
        XCTAssertEqual(WorkbenchPortListMetrics.rowHeight(connected: false), 44)
    }

    func testPortListHeightNoLongerHardcodesCountTimes46() throws {
        let workbench = try source("Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        XCTAssertFalse(workbench.contains("CGFloat(device.orderedDisplayPorts.count) * 46"))
        XCTAssertTrue(workbench.contains("WorkbenchPortListMetrics.contentHeight("))
    }

    func testEmptyIdleCopyAlignsWithHeroCard() {
        var snapshot = PortLiveStatusSnapshot.make(
            observedMode: nil,
            link: HostPortLink(connectionCount: 1),
            attribution: nil,
            linkSpeedBps: nil,
            recentChanges: 0,
            portName: "左侧上方",
            observationWindowSeconds: 15)
        XCTAssertEqual(snapshot.connectionText, "未接目标机（HPM 控制器正常）")

        snapshot = PortLiveStatusSnapshot.make(
            observedMode: .connected,
            link: HostPortLink(connectionCount: 1),
            attribution: nil,
            linkSpeedBps: nil,
            recentChanges: 0,
            portName: "左侧上方",
            observationWindowSeconds: 15)
        XCTAssertEqual(snapshot.connectionText, "已连接")

        snapshot = PortLiveStatusSnapshot.make(
            observedMode: nil,
            link: nil,
            attribution: nil,
            linkSpeedBps: nil,
            recentChanges: 0,
            portName: "左侧上方",
            observationWindowSeconds: 15)
        XCTAssertEqual(snapshot.connectionText, "空闲")
    }
}
