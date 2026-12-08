import XCTest
@testable import DeviceCapturePrototype
import Foundation

/// R11.31.1 Track A：主页 UI 与反馈热修的回归守卫。
///
/// 覆盖三件事：
/// - A1 主页双列彻底解耦（左 / 右列独立自然高度，删除行高压榨）；
/// - A2 主页快捷卡成功绿条（端口匹配、真实耗时、基准状态、导出/关闭入口）；
/// - A3 左栏成功后压掉陈旧橙色 DFU 警告（纯决策函数 + 源码接线）。
///
/// 渲染本身仍由主代理按截图夹具取证；这里只锁定决策与接线契约。
@MainActor
final class R11_31_1UITests: XCTestCase {

    // MARK: - 源码读取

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

    private func slice(
        _ text: String,
        from start: String,
        to end: String
    ) throws -> String {
        let startRange = try XCTUnwrap(text.range(of: start), "缺少片段起点：\(start)")
        let endRange = try XCTUnwrap(
            text.range(of: end, range: startRange.upperBound..<text.endIndex),
            "缺少片段终点：\(end)")
        return String(text[startRange.upperBound..<endRange.lowerBound])
    }

    // MARK: - 任务夹具

    private func makeTarget(portKey: String?) -> RestoreTarget {
        RestoreTarget(
            ecid: 0x0012682E0CFB401E,
            canonicalHex: "0012682E0CFB401E",
            productType: "Mac16,8",
            deviceClass: "j614sap",
            boardID: 0x04,
            chipID: 0x6040,
            locationID: "01100000",
            connectionGeneration: 1,
            portKey: portKey,
            portDisplayName: "左侧下方",
            mode: .dfu,
            displayName: "Mac16,8",
            machineIdentifier: "Mac16,8")
    }

    private func makeTask(
        portKey: String? = "port-a",
        outcome: RestoreOutcome = .success,
        operation: RestoreOperation = .restore,
        metadata: IPSWMetadata? = nil,
        wallDuration: TimeInterval? = 240,
        start: Date = Date(timeIntervalSince1970: 1_770_000_000),
        finishedAfter: TimeInterval? = 240
    ) -> RestoreTaskSnapshot {
        var lifecycle = RestoreLifecycleTimes(
            userConfirmed: RestoreLifecycleClock.now(wallTime: start))
        if let wallDuration {
            lifecycle.processLaunched = RestoreLifecycleClock.now(
                wallTime: start, systemUptime: 1_000)
            lifecycle.processExited = RestoreLifecycleClock.now(
                wallTime: start.addingTimeInterval(wallDuration),
                systemUptime: 1_000 + wallDuration)
        }
        var snapshot = RestoreTaskSnapshot(
            id: UUID(), attemptID: UUID(),
            target: makeTarget(portKey: portKey),
            ipswURL: URL(fileURLWithPath: "/tmp/UniversalMac_26.1_25B78_Restore.ipsw"),
            ipswIdentity: nil, firmwareLibraryEntryID: nil,
            buildManifestSHA256: "", wholeFileSHA256: nil,
            rawOutputDirectory: nil, metadata: metadata,
            compatibility: HardwareCompatibility(
                status: .unverified, message: ""),
            operation: operation,
            rlmStatus: .notRequested, rlmOwnership: .notRequested,
            rlmFinalizedAt: nil, rlmDrainDurationSeconds: nil,
            rlmRawLogURL: nil,
            rawPersistencePolicy: RestoreRawPersistencePolicy(
                autoSaveDefault: false, saveThisRun: false,
                destinationDirectory: "", autoMonitorEnabled: false,
                spaceWarningThresholdBytes: nil, retentionPolicy: "none"),
            rawEvidenceStatus: .notRequested,
            lifecycle: lifecycle,
            attemptStage: .completed,
            userConfirmedAt: start, phase: .terminal,
            outcome: outcome)
        if let finishedAfter {
            snapshot.finishedAt = start.addingTimeInterval(finishedAfter)
        }
        return snapshot
    }

    private func makeMetadata(
        version: String = "26.1", build: String = "25B78"
    ) -> IPSWMetadata {
        IPSWMetadata(
            productTypes: ["Mac16,8"], identities: [],
            productVersion: version, productBuild: build)
    }

    // MARK: - A2：成功终态选择

    func testRecentSuccessTaskOnlyUsesSuccessOnSelectedPort() {
        let primarySuccess = makeTask(portKey: "port-a")
        let secondaryFailure = makeTask(portKey: "port-a", outcome: .failure)

        // 失败终态绝不进入成功横幅；成功终态可以来自第二任务。
        XCTAssertEqual(
            QuickRestoreSuccessPolicy.recentSuccessTask(
                primary: secondaryFailure,
                secondary: primarySuccess,
                selectedPortKey: "port-a")?.id,
            primarySuccess.id)

        // 端口不匹配：绝不拿另一台设备/端口的结果冒充当前端口成功。
        XCTAssertNil(QuickRestoreSuccessPolicy.recentSuccessTask(
            primary: primarySuccess,
            secondary: secondaryFailure,
            selectedPortKey: "port-b"))

        // 成功终态缺少端口键（旧记录）时，有选中端口就不能猜测归属。
        XCTAssertNil(QuickRestoreSuccessPolicy.recentSuccessTask(
            primary: makeTask(portKey: nil),
            secondary: nil,
            selectedPortKey: "port-a"))

        // 没有选中端口（空载窗口/夹具）时采用最近一条成功终态。
        XCTAssertNotNil(QuickRestoreSuccessPolicy.recentSuccessTask(
            primary: primarySuccess,
            secondary: nil,
            selectedPortKey: ""))
        XCTAssertNil(QuickRestoreSuccessPolicy.recentSuccessTask(
            primary: nil, secondary: nil, selectedPortKey: "port-a"))
    }

    // MARK: - A2：真实耗时，绝不显示 00:00

    func testDurationFallsBackAndNeverShowsZero() {
        // 1) 生命周期实测优先。
        XCTAssertEqual(
            QuickRestoreSuccessPolicy.durationSeconds(
                for: makeTask(wallDuration: 222, finishedAfter: 999)) ?? -1,
            222, accuracy: 0.001)

        // 2) 生命周期缺失 → finishedAt - processStartedAt。
        var noLifecycle = makeTask(wallDuration: nil, finishedAfter: 90)
        noLifecycle.processStartedAt = noLifecycle.userConfirmedAt
            .addingTimeInterval(3)
        noLifecycle.finishedAt = noLifecycle.userConfirmedAt
            .addingTimeInterval(93)
        XCTAssertEqual(
            QuickRestoreSuccessPolicy.durationSeconds(for: noLifecycle) ?? -1,
            90, accuracy: 0.001)

        // 3) 再兜底 finishedAt - userConfirmedAt。
        var onlyFinished = makeTask(wallDuration: nil, finishedAfter: 42)
        onlyFinished.processStartedAt = nil
        XCTAssertEqual(
            QuickRestoreSuccessPolicy.durationSeconds(for: onlyFinished) ?? -1,
            42, accuracy: 0.001)

        // 4) 全部为零/缺失 → nil，UI 不显示耗时。
        var allZero = makeTask(wallDuration: nil, finishedAfter: nil)
        allZero.processStartedAt = nil
        allZero.finishedAt = allZero.userConfirmedAt
        XCTAssertNil(QuickRestoreSuccessPolicy.durationSeconds(for: allZero))

        // 5) 任何可见耗时都不允许显示 00:00。
        XCTAssertNil(QuickRestoreSuccessPolicy.durationText(nil))
        XCTAssertNil(QuickRestoreSuccessPolicy.durationText(0))
        XCTAssertNil(QuickRestoreSuccessPolicy.durationText(-3))
        XCTAssertNotEqual(
            QuickRestoreSuccessPolicy.durationText(0.2), "00:00")
        XCTAssertEqual(QuickRestoreSuccessPolicy.durationText(452), "07:32")
    }

    func testFirmwareTextUsesVersionAndBuildOrFileName() {
        let withMetadata = makeTask(metadata: makeMetadata())
        XCTAssertEqual(
            QuickRestoreSuccessPolicy.firmwareText(for: withMetadata),
            "macOS 26.1 · 25B78")

        let withoutMetadata = makeTask(metadata: nil)
        XCTAssertEqual(
            QuickRestoreSuccessPolicy.firmwareText(for: withoutMetadata),
            "UniversalMac_26.1_25B78_Restore.ipsw")
    }

    func testBaselineStatusFollowsRealStoreState() {
        let local = GoldenBaselineAvailability(
            modelIdentifier: "Mac16,8", tier: .standard,
            source: .local, totalDurationSeconds: 444)
        let builtin = GoldenBaselineAvailability(
            modelIdentifier: "Mac16,8", tier: .standard,
            source: .builtin, totalDurationSeconds: 460)
        let none = GoldenBaselineAvailability(
            modelIdentifier: "Mac16,8", tier: .standard,
            source: nil, totalDurationSeconds: nil)

        XCTAssertEqual(
            QuickRestoreSuccessPolicy.baselineStatusText(
                availability: local, captureMessage: "已建立 Mac16,8 标准基准（444 秒）"),
            "已自动更新本机基准")
        XCTAssertEqual(
            QuickRestoreSuccessPolicy.baselineStatusText(
                availability: none,
                captureMessage: "正在后台脱敏并建立 Mac16,8 标准基准…"),
            "后台建档中…")
        XCTAssertEqual(
            QuickRestoreSuccessPolicy.baselineStatusText(
                availability: builtin, captureMessage: ""),
            "未建档")
        XCTAssertEqual(
            QuickRestoreSuccessPolicy.baselineStatusText(
                availability: none, captureMessage: ""),
            "未建档")
        // 正在后台建档优先展示真实进度，而不是上一轮已有的本机基准。
        XCTAssertEqual(
            QuickRestoreSuccessPolicy.baselineStatusText(
                availability: local,
                captureMessage: "正在后台脱敏并建立 Mac16,8 标准基准…"),
            "后台建档中…")
    }

    func testBannerTitleSwitchesByOperationAndCarriesDuration() {
        let restoreTask = makeTask(
            outcome: .success, operation: .restore,
            metadata: makeMetadata(), wallDuration: 452,
            finishedAfter: 452)
        let restoreBanner = QuickRestoreSuccessPolicy.banner(
            for: restoreTask,
            baseline: GoldenBaselineAvailability(
                modelIdentifier: "Mac16,8", tier: .standard,
                source: .local, totalDurationSeconds: 444),
            captureMessage: "")
        XCTAssertEqual(restoreBanner.titleText, "恢复成功")
        XCTAssertFalse(restoreBanner.isRevive)
        XCTAssertEqual(restoreBanner.durationText, "07:32")
        XCTAssertEqual(restoreBanner.baselineText, "已自动更新本机基准")
        XCTAssertFalse(restoreBanner.hasRawArchive)

        let reviveBanner = QuickRestoreSuccessPolicy.banner(
            for: makeTask(operation: .revive),
            baseline: GoldenBaselineAvailability(
                modelIdentifier: "Mac16,8", tier: .standard,
                source: nil, totalDurationSeconds: nil),
            captureMessage: "")
        XCTAssertEqual(reviveBanner.titleText, "唤醒成功")
        XCTAssertTrue(reviveBanner.isRevive)
        XCTAssertEqual(reviveBanner.baselineText, "未建档")
    }

    // MARK: - A3：左栏成功接管

    func testSidebarSuccessFeedbackOnlyWhenIdleAndPortMatches() {
        let success = makeTask(portKey: "port-a")

        let feedback = QuickRestoreSuccessPolicy.sidebarFeedback(
            primary: success,
            secondary: nil,
            selectedPortKey: "port-a",
            isRestoreActive: false)
        XCTAssertEqual(feedback?.taskID, success.id)
        XCTAssertFalse(feedback?.isRevive == true)
        XCTAssertEqual(feedback?.titleText, "上次恢复成功")
        XCTAssertTrue(feedback?.lineText.contains("✓") == true)
        XCTAssertTrue(feedback?.lineText.contains("详情") == true)

        // 有活跃恢复 / 端口不匹配 / 非成功终态：不接管，保留真实设备反馈。
        XCTAssertNil(QuickRestoreSuccessPolicy.sidebarFeedback(
            primary: success, secondary: nil,
            selectedPortKey: "port-a", isRestoreActive: true))
        XCTAssertNil(QuickRestoreSuccessPolicy.sidebarFeedback(
            primary: success, secondary: nil,
            selectedPortKey: "port-b", isRestoreActive: false))
        XCTAssertNil(QuickRestoreSuccessPolicy.sidebarFeedback(
            primary: makeTask(portKey: "port-a", outcome: .failure),
            secondary: nil,
            selectedPortKey: "port-a", isRestoreActive: false))

        let revive = makeTask(portKey: "port-a", operation: .revive)
        let reviveFeedback = QuickRestoreSuccessPolicy.sidebarFeedback(
            primary: revive, secondary: nil,
            selectedPortKey: "port-a", isRestoreActive: false)
        XCTAssertEqual(reviveFeedback?.titleText, "上次唤醒成功")
    }

    // MARK: - A1：主页双列彻底解耦

    func testWideLayoutUsesTwoIndependentColumnsInNaturalHeight() throws {
        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        let wide = try slice(
            workbench,
            from: "if columnCount >= 2 {",
            to: "} else {")
        XCTAssertTrue(wide.contains("HStack(alignment: .top, spacing: scaled(10))"))
        let columnMarkers = wide.components(
            separatedBy: "VStack(alignment: .leading,")
        XCTAssertEqual(
            columnMarkers.count - 1,
            2,
            "宽窗必须是两个完全独立的左 / 右列 VStack")

        // 左列只放 HPM / 实时状态 / 最近连接；右列只放固件 / 排查 / 历史。
        let first = try XCTUnwrap(wide.range(of: "VStack(alignment: .leading,"))
        let second = try XCTUnwrap(wide.range(
            of: "VStack(alignment: .leading,",
            range: first.upperBound..<wide.endIndex))
        let left = String(wide[first.upperBound..<second.lowerBound])
        let right = String(wide[second.upperBound..<wide.endIndex])
        for symbol in ["hpmPDCard", "liveStatusCard", "recentConnectionsCard"] {
            XCTAssertTrue(left.contains(symbol), "左列缺少 \(symbol)")
        }
        for symbol in ["firmwarePrewarmCard", "troubleshootingGuideCard", "recentHistoryCard"] {
            XCTAssertTrue(right.contains(symbol), "右列缺少 \(symbol)")
        }
        XCTAssertFalse(left.contains("firmwarePrewarmCard"))
        XCTAssertFalse(left.contains("recentHistoryCard"))
        XCTAssertFalse(right.contains("hpmPDCard"))

        // 行高压榨与 PreferenceKey 反向测量必须彻底移除。
        XCTAssertFalse(workbench.contains("rowOneHeight"))
        XCTAssertFalse(workbench.contains("rowTwoHeight"))
        XCTAssertFalse(workbench.contains("TopContentHeightPreferenceKey"))
        XCTAssertFalse(workbench.contains("bottomStatusDashboard"))
        XCTAssertFalse(workbench.contains(".frame(height: rowOneHeight)"))
        XCTAssertFalse(workbench.contains(".frame(height: rowTwoHeight)"))
        XCTAssertFalse(workbench.contains("topContentHeight"))
    }

    func testNarrowLayoutKeepsNaturalVerticalOrder() throws {
        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        let bodyStart = try XCTUnwrap(
            workbench.range(of: "if columnCount >= 2 {"))
        let body = String(workbench[bodyStart.lowerBound...])
        let narrow = try slice(
            body,
            from: "} else {",
            to: "if let diff = goldenBaselines.lastDiffSummary")
        let order = [
            "hpmPDCard", "firmwarePrewarmCard", "liveStatusCard",
            "troubleshootingGuideCard", "recentConnectionsCard",
            "recentHistoryCard",
        ]
        var cursor = narrow.startIndex
        for symbol in order {
            let range = try XCTUnwrap(
                narrow.range(of: symbol, range: cursor..<narrow.endIndex),
                "窄窗顺序丢失：\(symbol)")
            cursor = range.upperBound
        }
        XCTAssertFalse(narrow.contains(".frame(height:"))
    }

    func testPortDeviceCardsNoLongerStretchVertically() throws {
        let quickRestore = try source(
            "Sources/DeviceCapturePrototype/PortQuickRestoreCard.swift")
        XCTAssertFalse(
            quickRestore.contains("maxHeight: .infinity"),
            "快捷卡不应再被 maxHeight .infinity 拉满")

        let sections = try source(
            "Sources/DeviceCapturePrototype/PortDeviceOverviewSections.swift")
        XCTAssertFalse(sections.contains("maxHeight: .infinity"))
        for card in [
            "struct PortHPMStatusCard",
            "struct PortLiveStatusCard",
            "struct PortRecentHistoryCard",
            "struct PortTroubleshootingGuideCard",
            "struct PortRecentConnectionsCard",
        ] {
            XCTAssertTrue(sections.contains(card), "缺少卡片：\(card)")
        }
    }

    func testLayoutContractStringsArePreserved() throws {
        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        for contract in [
            "firmwarePrewarmCard",
            "densityPickerRow",
            "portPageHeader",
            "portIdentityCard(",
            "unassignedDFUBindingSection",
            ".defaultScrollAnchor(.top)",
            "port-device-detail-scroll",
            "port-device-tree",
            "showPanoramaSummary: false",
        ] {
            XCTAssertTrue(workbench.contains(contract), "源码契约丢失：\(contract)")
        }
        // 基准差异卡保持全宽，且不参与高度压榨。
        XCTAssertTrue(workbench.contains("GoldenBaselineDiffCard("))
        XCTAssertFalse(workbench.contains("GoldenBaselineDiffCard(")
            && workbench.contains("rowOneHeight"))
    }

    // MARK: - A2：快捷卡成功绿条接线

    func testQuickRestoreSuccessBannerWiring() throws {
        let card = try source(
            "Sources/DeviceCapturePrototype/PortQuickRestoreCard.swift")
        XCTAssertTrue(card.contains("QuickRestoreSuccessPolicy"))
        XCTAssertTrue(card.contains("quick-restore-success-banner"))
        XCTAssertTrue(card.contains("quick-restore-success-title"))
        XCTAssertTrue(card.contains("quick-restore-success-close"))
        XCTAssertTrue(card.contains("quick-restore-success-detail"))
        XCTAssertTrue(card.contains("quick-restore-success-export"))
        XCTAssertTrue(card.contains("dismissedSuccessTaskID"))
        XCTAssertTrue(card.contains("L10n.t(\"查看详细日志\")"))
        XCTAssertTrue(card.contains("L10n.t(\"导出证据\")"))
        XCTAssertTrue(card.contains("L10n.t(\"关闭\")"))
        // R11.32A3：复用 raw archive 导出（异步切分），绝不伪造成功提示。
        XCTAssertTrue(card.contains("restore.exportRawArchiveAsync("))
        XCTAssertTrue(card.contains("RestoreRawArchive"))
        XCTAssertTrue(card.contains("该任务没有可导出的原始日志归档"))
        // 运行中同型号参考耗时只在 > 0 时显示。
        XCTAssertTrue(card.contains(
            "if let reference = baselineAvailability.totalDurationSeconds,"))
        XCTAssertTrue(card.contains("reference > 0 {"))
    }

    // MARK: - A3：左栏成功接管接线

    func testSidebarSuccessFeedbackWiring() throws {
        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        XCTAssertTrue(workbench.contains(
            "restoreSuccessFeedback: sidebarRestoreSuccessFeedback"))
        XCTAssertTrue(workbench.contains(
            "private var sidebarRestoreSuccessFeedback: RestoreSidebarSuccessFeedback?"))
        XCTAssertTrue(workbench.contains(
            "QuickRestoreSuccessPolicy.sidebarFeedback("))
        XCTAssertTrue(workbench.contains("workbench-restore-success-feedback"))

        let sidebar = try slice(
            workbench,
            from: "private struct MinimalControlSidebar",
            to: "private enum MRAPortState")
        let execution = try slice(
            sidebar,
            from: "private var executionFeedback: some View",
            to: "private func restoreWriteProgressRow")
        let successIndex = try XCTUnwrap(
            execution.range(of: "restoreSuccessFeedbackRow("))
        let deviceIndex = try XCTUnwrap(
            execution.range(of: "deviceExecutionFeedback"))
        XCTAssertLessThan(
            successIndex.lowerBound, deviceIndex.lowerBound,
            "成功终态必须优先于真实设备反馈（陈旧橙色 DFU 警告）")
        XCTAssertTrue(sidebar.contains("checkmark.circle.fill"))
    }

    // MARK: - 截图夹具

    func testScreenshotFixturesAreProcessLocalAndGuarded() throws {
        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        let fixtureBranch = try slice(
            workbench,
            from: "// R11.1: screenshot-only fixture navigation; never active in production.",
            to: ".animation(")
        XCTAssertTrue(fixtureBranch.contains("case \"quick-success\""))
        XCTAssertTrue(fixtureBranch.contains(
            "R1131_1UIFixtures.shared.installQuickSuccess()"))
        XCTAssertTrue(fixtureBranch.contains("观察到 DFU · 结果未确认"))
        XCTAssertTrue(fixtureBranch.contains("guard UIFixture.isActive"))

        let fixtures = try source(
            "Sources/DeviceCapturePrototype/R1131_1UIFixtures.swift")
        XCTAssertTrue(fixtures.contains("guard UIFixture.isActive"))
        XCTAssertTrue(fixtures.contains("\"quick-success\""))
        XCTAssertTrue(fixtures.contains("\"quick-log-expanded\""))
        // 只影响本进程：不得写偏好设置 / 文件系统 / 真实历史。
        XCTAssertFalse(fixtures.contains("UserDefaults."))
        XCTAssertFalse(fixtures.contains("FileManager"))
        XCTAssertFalse(fixtures.contains("AppSupportLocations"))
        XCTAssertFalse(fixtures.contains("write(to:"))

        let card = try source(
            "Sources/DeviceCapturePrototype/PortQuickRestoreCard.swift")
        XCTAssertTrue(card.contains(
            "R1131_1UIFixtures.shared.quickLogExpandedByDefault"))
    }

    func testFixtureSuccessTaskFeedsBannerPolicy() {
        let fixtureTask = R1131_1UIFixtures.makeQuickSuccessTask(
            portKey: "port-fixture")
        XCTAssertEqual(fixtureTask.outcome, .success)
        XCTAssertEqual(fixtureTask.target.portKey, "port-fixture")
        XCTAssertGreaterThan(
            QuickRestoreSuccessPolicy.durationSeconds(for: fixtureTask) ?? 0,
            400)
        let banner = QuickRestoreSuccessPolicy.banner(
            for: fixtureTask,
            baseline: GoldenBaselineAvailability(
                modelIdentifier: "Mac16,8", tier: .standard,
                source: nil, totalDurationSeconds: nil),
            captureMessage: "")
        XCTAssertEqual(banner.titleText, "恢复成功")
        XCTAssertEqual(banner.firmwareText, "macOS 26.1 · 25B78")
        XCTAssertEqual(banner.durationText, "07:24")
        XCTAssertEqual(banner.baselineText, "未建档")
    }

    // MARK: - R11.31.20（D1/C3）双列结构演进：真实派生 / 薄包装 View 符号

    /// R11.31.20（D1）：左下「环境与资产就绪卡」的三计数派生。
    /// 只断言真实派生值，不以「源码新增字符串」代替结构断言。
    func testReadinessSnapshotDerivationForD1Card() {
        let snapshot = WorkbenchReadinessSnapshot(
            signingState: .reachable,
            prewarmedFirmwareCount: -1,
            goldenBaselineCount: 4)
        XCTAssertEqual(snapshot.prewarmedFirmwareCount, 0)
        XCTAssertEqual(snapshot.goldenBaselineCount, 4)
        XCTAssertEqual(snapshot.prewarmedText, "0")
        XCTAssertEqual(snapshot.goldenBaselineText, "4")
        XCTAssertEqual(snapshot.totalAssetCount, 4)
        XCTAssertEqual(
            snapshot.signingAccessibilityLabel,
            "Apple 签名：" + L10n.t("连通")
                + "（" + WorkbenchAppleSigningState.honestyNote + "）")
        // 连通指示映射：失败不得回落成「正常/连通」。
        XCTAssertEqual(
            WorkbenchAppleSigningState(.unreachable(reason: "offline")),
            .unreachable)
        XCTAssertEqual(
            WorkbenchAppleSigningState(.skipped), .fixtureSkipped)
    }

    /// R11.31.20（C3）：阶段折叠流从真实 record 派生 1 行/阶段。
    func testPhaseFoldOneRowPerStageFromLiveRecords() {
        let attemptID = UUID()
        func record(
            _ sequence: UInt64,
            _ timestamp: String,
            _ kind: RestoreLiveLogKind,
            _ text: String
        ) -> RestoreLiveLogRecord {
            RestoreLiveLogRecord(
                id: UUID(), attemptID: attemptID, source: .cfgutil,
                sequence: sequence, timestampText: timestamp,
                kind: kind, chineseText: text, rawOriginalLine: nil)
        }
        let rows = RestorePhaseFold.rows(from: [
            record(1, "2026-12-05 10:00:00.000", .progress,
                   "DFU 引导传输 0%"),
            record(2, "2026-12-05 10:00:02.000", .progress,
                   "DFU 引导传输 100%"),
            record(3, "2026-12-05 10:00:03.000", .milestone,
                   "已收到 Apple TSS 签名响应"),
            record(4, "2026-12-05 10:00:04.000", .progress,
                   "正在写入系统镜像（ASR 30%）"),
            record(5, "2026-12-05 10:00:34.000", .progress,
                   "正在写入系统镜像（ASR 90%）"),
        ])
        XCTAssertEqual(rows.map(\.id), ["dfu", "asr"])
        XCTAssertEqual(rows.map(\.latestPercentText), ["100%", "90%"])
        XCTAssertEqual(rows[0].durationText, "2.0s")
        XCTAssertEqual(rows[1].durationText, "30.0s")
        XCTAssertEqual(rows.map(\.recordCount), [2, 2])
    }
}
