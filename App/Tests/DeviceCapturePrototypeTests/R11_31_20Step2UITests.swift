import XCTest
@testable import DeviceCapturePrototype
import Foundation

/// R11.31.20 第二步 Track B：SwiftUI 视图契约与展示层真断言。
///
/// 覆盖（对应 plan §3.2 B9）：
/// - C4：两处分段入口放大到 `.regular`，且三处 picker 由同一常量接线；
/// - B1-UI：T2 目标绝不回退展示 `UniversalMac` 固件；
/// - C3：阶段折叠视图 1 行/阶段、最新百分比与阶段耗时（纯派生）；
/// - C6：缓存清理页折叠摘要 + 高频操作前移后，稳定性 identifier 全部保留；
/// - C5-UI：RLM 黄金基准分栏「body 不读盘」的刷新路径与「推算 / 本机自采」派生；
/// - D：就绪卡三计数派生与连通指示映射；
/// - C2-UI：封印前断线提示三合取判定（绝不把观察失败当断开）。
///
/// 说明：本文件**不**用「源码 contains 新字符串」冒充旧行为断言；源码切片只用于
/// 校验真实接线结构（同一常量、调用顺序、无磁盘 API），纯逻辑全部走真实派生函数。
@MainActor
final class R11_31_20Step2UITests: XCTestCase {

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
        let startRange = try XCTUnwrap(
            text.range(of: start), "缺少片段起点：\(start)")
        let endRange = try XCTUnwrap(
            text.range(of: end, range: startRange.upperBound..<text.endIndex),
            "缺少片段终点：\(end)")
        return String(text[startRange.upperBound..<endRange.lowerBound])
    }

    // MARK: - C4：分段入口放大

    func testRestoreModePickerControlSizeIsRegular() {
        // 视图常量断言：两处入口共用的唯一尺寸来源必须是 `.regular`。
        XCTAssertEqual(RestoreModePickerMetrics.controlSize, .regular)
        XCTAssertNotEqual(RestoreModePickerMetrics.controlSize, .mini)
        XCTAssertNotEqual(RestoreModePickerMetrics.controlSize, .small)
    }

    func testQuickRestoreCardPickerUsesSharedControlSizeConstant() throws {
        let card = try source(
            "Sources/DeviceCapturePrototype/PortQuickRestoreCard.swift")
        let picker = try slice(
            card,
            from: "Picker(\"\", selection: $mode)",
            to: "accessibilityIdentifier(\"quick-restore-mode-toggle\")")
        XCTAssertTrue(
            picker.contains(
                ".controlSize(RestoreModePickerMetrics.controlSize)"),
            "快捷卡分段入口必须使用放大后的共享尺寸常量")
        XCTAssertFalse(picker.contains(".controlSize(.mini)"))
        XCTAssertFalse(picker.contains(".controlSize(.small)"))
    }

    func testFirmwareRestoreBothModePickersUseSharedControlSizeConstant() throws {
        let view = try source(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        let marker = "accessibilityIdentifier(\"restore-mode-picker\")"
        let parts = view.components(separatedBy: marker)
        XCTAssertEqual(
            parts.count - 1, 2,
            "恢复页必须仍有两处 restore-mode-picker（顶部与准备态身份行）")
        // 每处 picker 的修饰链都在 identifier 之前；取前 600 字符校验接线。
        for index in 0..<2 {
            let chain = String(parts[index].suffix(600))
            XCTAssertTrue(
                chain.contains(
                    ".controlSize(RestoreModePickerMetrics.controlSize)"),
                "第 \(index + 1) 处 restore-mode-picker 未使用放大后的共享常量")
            XCTAssertFalse(chain.contains(".controlSize(.mini)"))
        }
    }

    // MARK: - B1-UI：T2 固件池硬过滤

    private func makeFirmwareEntry(
        _ fileName: String
    ) -> FirmwareLibraryEntry {
        FirmwareLibraryEntry(
            id: UUID(),
            url: URL(fileURLWithPath: "/tmp/" + fileName),
            state: .available,
            addedAt: Date(timeIntervalSince1970: 1_770_000_000),
            lastSeenAt: Date(timeIntervalSince1970: 1_770_000_000),
            fileIdentity: nil,
            metadata: nil,
            validity: .unverified,
            errorMessage: nil,
            wholeFileSHA256: nil,
            duplicateEntryIDs: [],
            accessState: nil)
    }

    func testT2FirmwarePolicyDropsUniversalMacNeverFallsBackToAll() {
        let entries = [
            makeFirmwareEntry("UniversalMac_26.1_25B78_Restore.ipsw"),
            makeFirmwareEntry("iBridge2,7_26.1_25B78_Restore.ipsw"),
            makeFirmwareEntry("UniversalMac_26.2_25C10_Restore.ipsw"),
        ]
        let t2 = T2LocalFirmwarePolicy.filteredEntries(
            entries, targetIsT2: true)
        XCTAssertEqual(t2.count, 1)
        XCTAssertEqual(
            t2.first?.url.lastPathComponent,
            "iBridge2,7_26.1_25B78_Restore.ipsw")
        // 非 T2 目标行为不变。
        XCTAssertEqual(
            T2LocalFirmwarePolicy.filteredEntries(
                entries, targetIsT2: false).count,
            entries.count)
        XCTAssertTrue(
            T2LocalFirmwarePolicy.isUniversalMacFile(
                "UniversalMac_26.1_25B78_Restore.ipsw"))
        XCTAssertFalse(
            T2LocalFirmwarePolicy.isUniversalMacFile(
                "iBridge2,7_26.1_25B78_Restore.ipsw"))
        XCTAssertEqual(
            T2LocalFirmwarePolicy.bridgeOSHint,
            "当前为 Intel + T2 · 默认使用 Configurator 在线/缓存 bridgeOS")
    }

    // MARK: - C3：阶段折叠视图（1 行/阶段）

    private func makeRecord(
        sequence: UInt64,
        timestamp: String,
        kind: RestoreLiveLogKind,
        text: String,
        attemptID: UUID = UUID()
    ) -> RestoreLiveLogRecord {
        RestoreLiveLogRecord(
            id: UUID(), attemptID: attemptID, source: .prewarmFramework,
            sequence: sequence, timestampText: timestamp,
            kind: kind, chineseText: text, rawOriginalLine: nil)
    }

    func testPhaseFoldDerivesExactlyOneRowPerStageWithLatestPercent() {
        let attemptID = UUID()
        let records = [
            makeRecord(
                sequence: 1, timestamp: "2026-12-05 10:00:00.000",
                kind: .progress, text: "DFU 引导传输 5%", attemptID: attemptID),
            makeRecord(
                sequence: 2, timestamp: "2026-12-05 10:00:03.500",
                kind: .progress, text: "DFU 引导传输 42%", attemptID: attemptID),
            makeRecord(
                sequence: 3, timestamp: "2026-12-05 10:00:05.000",
                kind: .milestone, text: "已收到 Apple TSS 签名响应",
                attemptID: attemptID),
            makeRecord(
                sequence: 4, timestamp: "2026-12-05 10:00:06.000",
                kind: .info, text: "Recovery 切换期常规探测（非故障）",
                attemptID: attemptID),
            makeRecord(
                sequence: 5, timestamp: "2026-12-05 10:00:07.000",
                kind: .progress, text: "正在写入系统镜像（ASR 10%）",
                attemptID: attemptID),
            makeRecord(
                sequence: 6, timestamp: "2026-12-05 10:00:09.000",
                kind: .progress, text: "正在写入系统镜像（ASR 55%）",
                attemptID: attemptID),
            makeRecord(
                sequence: 7, timestamp: "2026-12-05 10:00:11.000",
                kind: .progress,
                text: "正在写入固件与系统卷（第 1 批 · 20%）",
                attemptID: attemptID),
            makeRecord(
                sequence: 8, timestamp: "2026-12-05 10:01:16.000",
                kind: .progress,
                text: "正在写入固件与系统卷（第 2 批 · 45%）",
                attemptID: attemptID),
            makeRecord(
                sequence: 9, timestamp: "2026-12-05 10:01:20.000",
                kind: .fault, text: "故障：框架报告错误", attemptID: attemptID),
        ]
        let rows = RestorePhaseFold.rows(from: records)
        XCTAssertEqual(rows.map(\.id), ["dfu", "asr", "op78"])
        XCTAssertEqual(rows.map(\.latestPercent), [42, 55, 45])
        XCTAssertEqual(rows.map(\.latestPercentText), ["42%", "55%", "45%"])
        XCTAssertEqual(rows.map(\.recordCount), [2, 2, 2])
        // 相邻时间戳差：3.5s / 2s / 65s。
        XCTAssertEqual(rows[0].durationSeconds ?? -1, 3.5, accuracy: 0.001)
        XCTAssertEqual(rows[0].durationText, "3.5s")
        XCTAssertEqual(rows[1].durationText, "2.0s")
        XCTAssertEqual(rows[2].durationSeconds ?? -1, 65, accuracy: 0.001)
        XCTAssertEqual(rows[2].durationText, "01:05")
        // 里程碑 / info / fault 绝不折叠成阶段行。
        XCTAssertNil(RestorePhaseFold.stageKey(for: records[2]))
        XCTAssertNil(RestorePhaseFold.stageKey(for: records[3]))
        XCTAssertNil(RestorePhaseFold.stageKey(for: records[8]))
    }

    func testPhaseFoldSingleRecordHasNoGuessedDuration() {
        let row = RestorePhaseFold.rows(from: [
            makeRecord(
                sequence: 1, timestamp: "2026-12-05 10:00:00.000",
                kind: .progress, text: "DFU 引导传输 10%"),
        ]).first
        XCTAssertEqual(row?.latestPercent, 10)
        XCTAssertNil(row?.durationSeconds)
        XCTAssertNil(row?.durationText, "单条记录不得猜 0 秒阶段耗时")
    }

    func testPhaseFoldPercentParserRejectsOutOfRangeAndGarbage() {
        XCTAssertEqual(
            RestorePhaseFold.percent(in: "正在写入系统镜像（ASR 42%）"), 42)
        XCTAssertNil(RestorePhaseFold.percent(in: "没有百分比的进度行"))
        XCTAssertNil(RestorePhaseFold.percent(in: "进度 140%"))
    }

    // MARK: - C6：折叠摘要 + 高频操作前移

    func testCacheCleanupLayoutContractSurvivesFolding() {
        XCTAssertEqual(
            RestoreCacheCleanupLayout.highFrequencyIdentifiers,
            [
                "r10-cache-refresh",
                "r10-cache-terminate-occupancy",
                "r10-cache-batch-delete",
            ])
        XCTAssertEqual(
            Set(RestoreCacheCleanupLayout.retainedLegacyIdentifiers).count,
            RestoreCacheCleanupLayout.retainedLegacyIdentifiers.count,
            "旧 identifier 列表不得重复")
        for required in [
            "r10-cache-refresh",
            "r10-cache-terminate-occupancy",
            "r10-cache-terminate-gate",
            "r10-cache-terminate-feedback",
            "r10-cache-batch-delete",
            "r11-cache-permission-banner",
            "r11-cache-temporary-items",
            "r11-cache-size-row",
            "r11-cache-restore-gate",
        ] {
            XCTAssertTrue(
                RestoreCacheCleanupLayout.retainedLegacyIdentifiers
                    .contains(required),
                "折叠重排后旧 identifier 丢失：\(required)")
        }
        // 路径默认全部折叠，点按才展开；identifier 前缀稳定。
        XCTAssertTrue(
            RestoreCacheCleanupLayout.defaultExpandedParentKeys().isEmpty)
        XCTAssertFalse(RestoreCacheCleanupLayout.isParentExpanded(
            "privateTmp",
            expanded: RestoreCacheCleanupLayout.defaultExpandedParentKeys()))
        XCTAssertTrue(RestoreCacheCleanupLayout.isParentExpanded(
            "privateTmp", expanded: ["privateTmp"]))
        XCTAssertEqual(
            RestoreCacheCleanupLayout.parentSummaryIdentifier("privateTmp"),
            "r11-cache-parent-summary-privateTmp")
    }

    func testCacheCleanupViewPutsHighFrequencyRowBeforeFoldedDetails() throws {
        let view = try source(
            "Sources/DeviceCapturePrototype/RestoreCacheCleanupView.swift")
        let section = try slice(
            view,
            from: "private var configuratorResidueSection: some View {",
            to: "private var highFrequencyActionRow")
        let high = try XCTUnwrap(section.range(of: "highFrequencyActionRow"))
        let summary = try XCTUnwrap(section.range(of: "pathSummaryHeader("))
        let details = try XCTUnwrap(section.range(of: "detailsDisclosure("))
        XCTAssertLessThan(
            high.lowerBound, summary.lowerBound,
            "高频操作条必须前移到路径摘要之前")
        XCTAssertLessThan(
            summary.lowerBound, details.lowerBound,
            "门禁/范围详情必须在摘要之后折叠")
        XCTAssertTrue(section.contains("ForEach(result.parents"))

        let highRow = try slice(
            view,
            from: "private var highFrequencyActionRow",
            to: "private var occupancyGateFeedback")
        // 三个高频操作都由布局契约常量接线（不是散落的字面量）。
        XCTAssertTrue(
            highRow.contains("RestoreCacheCleanupLayout.refreshIdentifier"))
        XCTAssertTrue(
            highRow.contains("RestoreCacheCleanupLayout.terminateIdentifier"))
        XCTAssertTrue(
            highRow.contains("RestoreCacheCleanupLayout.batchDeleteIdentifier"))
        // 三连门禁与深层授权口子原样保留。
        for required in [
            "ConfiguratorOccupancyTerminator.gateReason(",
            "前往系统设置授权（完全磁盘访问）",
            "打开完全磁盘访问权限设置",
            "r11-cache-permission-banner",
        ] {
            XCTAssertTrue(
                view.contains(required), "缓存清理安全出口丢失：\(required)")
        }
        // 折叠采用纯布局契约派生，禁止在视图里另建第二套默认值。
        let parentRow = try slice(
            view,
            from: "private func parentRow(",
            to: "private func parentSummaryLine(")
        XCTAssertTrue(
            parentRow.contains(
                "RestoreCacheCleanupLayout.isParentExpanded("))
        XCTAssertTrue(
            parentRow.contains(
                "RestoreCacheCleanupLayout.parentSummaryIdentifier("))
    }

    // MARK: - C5-UI：RLM 黄金基准分栏（body 不读盘 + 推算差分）

    private func makeBaselineItem(
        model: String = "Mac16,8",
        source: GoldenBaselineSource = .local,
        capturedAt: Date = Date(timeIntervalSince1970: 1_780_000_000)
    ) -> GoldenBaselineListItem {
        GoldenBaselineListItem(
            modelIdentifier: model,
            tier: .standard,
            source: source,
            productVersion: "26.1",
            productBuild: "25B78",
            totalDurationSeconds: 452,
            capturedAt: capturedAt,
            logScope: .fullRaw,
            directoryURL: URL(fileURLWithPath: "/tmp/GoldenBaselines/\(model)/standard"))
    }

    private func makeMilestones() -> [GoldenBaselineMilestone] {
        [
            GoldenBaselineMilestone(
                id: "m1", sequence: 1,
                timestampText: "2026-12-05 10:00:00.000",
                kind: "milestone", title: "已收到 Apple TSS 签名响应"),
            GoldenBaselineMilestone(
                id: "m2", sequence: 2,
                timestampText: "2026-12-05 10:00:12.400",
                kind: "milestone", title: "DFU 引导传输完成"),
            GoldenBaselineMilestone(
                id: "m3", sequence: 3,
                timestampText: "2026-12-05 10:02:12.400",
                kind: "milestone", title: "正在封印系统卷"),
        ]
    }

    func testGoldenBaselineWorkspaceDerivationMarksInferredDeltas() {
        let rows = GoldenBaselineWorkspaceDerivation.rows(
            items: [makeBaselineItem()],
            milestonesByItemID: ["Mac16,8/standard/local": makeMilestones()])
        XCTAssertEqual(rows.count, 1)
        let row = try? XCTUnwrap(rows.first)
        XCTAssertEqual(row?.modelIdentifier, "Mac16,8")
        XCTAssertEqual(row?.sourceLabel, L10n.t("本机自采"))
        XCTAssertEqual(row?.totalDurationText, "07:32")
        XCTAssertFalse(row?.capturedAtText.isEmpty ?? true)
        XCTAssertEqual(row?.milestoneDeltas.count, 2)
        let firstDelta = row?.milestoneDeltas.first
        XCTAssertEqual(firstDelta?.seconds ?? -1, 12.4, accuracy: 0.001)
        XCTAssertTrue(
            firstDelta?.displayText.contains(L10n.t("推算")) == true,
            "差分耗时是展示层推算值，必须标注「推算」")
        // 乱序/重复时间戳不得猜出差分。
        let duplicated = [
            GoldenBaselineMilestone(
                id: "a", sequence: 1,
                timestampText: "2026-12-05 10:00:00.000",
                kind: "milestone", title: "A"),
            GoldenBaselineMilestone(
                id: "b", sequence: 2,
                timestampText: "2026-12-05 10:00:00.000",
                kind: "milestone", title: "B"),
        ]
        XCTAssertTrue(
            GoldenBaselineWorkspaceDerivation.adjacentDeltas(duplicated)
                .isEmpty)
    }

    /// 关键约束：构造模型本身**不读盘**；只有 `.task` 触发的 async `apply`
    /// 才调用里程碑 loader。用注入 spy 计数证明。
    func testGoldenBaselineWorkspaceModelOnlyLoadsOnExplicitRefresh() async {
        let spy = MilestoneLoaderSpy(result: [
            "Mac16,8/standard/local": makeMilestones(),
        ])
        let model = GoldenBaselineWorkspaceModel { items in
            await spy.load(items)
        }
        let before = await spy.callCount
        XCTAssertEqual(before, 0, "构造视图模型不得触发磁盘读取")
        XCTAssertTrue(model.rows.isEmpty)

        await model.apply(items: [makeBaselineItem()])
        let after = await spy.callCount
        XCTAssertEqual(after, 1, "一次显式刷新只允许一次 loader 调用")
        XCTAssertEqual(model.rows.count, 1)
        XCTAssertFalse(model.isRefreshing)
    }

    func testGoldenBaselineWorkspaceViewsDoNotReadDiskInBody() throws {
        // RLM 分栏 body 不读盘：磁盘读取只允许出现在 .task 触发的刷新路径。
        let views = try source(
            "Sources/DeviceCapturePrototype/GoldenBaselineViews.swift")
        let start = try XCTUnwrap(
            views.range(of: "struct GoldenBaselineWorkspaceSection: View"))
        let section = String(views[start.lowerBound...])
        for forbidden in [
            "Data(contentsOf:", "String(contentsOf:", "FileManager",
            "try Data(", "contentsOf: URL",
        ] {
            XCTAssertFalse(
                section.contains(forbidden),
                "RLM 黄金基准分栏 body 不得同步读盘：\(forbidden)")
        }
        XCTAssertTrue(section.contains(
            ".task { await model.refresh(from: store) }"))

        // RLM 页本身：body 里只挂子视图，不直接读盘。
        let page = try source(
            "Sources/DeviceCapturePrototype/LogCaptureWorkspaceView.swift")
        let body = try slice(
            page,
            from: "var body: some View {",
            to: ".onAppear { capture.setPreviewVisible(true) }")
        XCTAssertTrue(body.contains("GoldenBaselineWorkspaceSection()"))
        XCTAssertFalse(body.contains("Data(contentsOf:"))
        XCTAssertFalse(body.contains("FileManager"))
    }

    // MARK: - D：就绪卡三计数与连通指示

    func testReadinessSnapshotClampsCountsAndDerivesText() {
        let snapshot = WorkbenchReadinessSnapshot(
            signingState: .reachable,
            prewarmedFirmwareCount: -2,
            goldenBaselineCount: 3)
        XCTAssertEqual(snapshot.prewarmedFirmwareCount, 0)
        XCTAssertEqual(snapshot.goldenBaselineCount, 3)
        XCTAssertEqual(snapshot.prewarmedText, "0")
        XCTAssertEqual(snapshot.goldenBaselineText, "3")
        XCTAssertEqual(snapshot.totalAssetCount, 3)
        XCTAssertEqual(
            snapshot.signingAccessibilityLabel,
            "Apple 签名：" + L10n.t("连通")
                + "（仅作连通指示，非刷机成功保证）")
        XCTAssertEqual(
            WorkbenchReadinessSnapshot.empty,
            WorkbenchReadinessSnapshot(
                signingState: .unknown,
                prewarmedFirmwareCount: 0,
                goldenBaselineCount: 0))
    }

    func testSigningReachabilityMappingNeverFallsBackToReachable() {
        XCTAssertEqual(
            WorkbenchAppleSigningState(.unknown), .unknown)
        XCTAssertEqual(
            WorkbenchAppleSigningState(.checking), .checking)
        XCTAssertEqual(
            WorkbenchAppleSigningState(.reachable), .reachable)
        XCTAssertEqual(
            WorkbenchAppleSigningState(.unreachable(reason: "tls")),
            .unreachable)
        XCTAssertEqual(
            WorkbenchAppleSigningState(.skipped), .fixtureSkipped)
        XCTAssertEqual(
            WorkbenchAppleSigningState.fixtureSkipped.tone, .neutral)
        XCTAssertEqual(
            WorkbenchAppleSigningState.unreachable.tone, .negative)
        XCTAssertEqual(
            WorkbenchAppleSigningState(.reachable).tone, .positive)
        XCTAssertEqual(
            WorkbenchAppleSigningState.honestyNote,
            "仅作连通指示，非刷机成功保证")
    }

    func testReadinessLayoutIdentifiersAreUniqueAndOrdered() {
        XCTAssertEqual(WorkbenchReadinessLayout.itemIdentifiers.count, 3)
        XCTAssertEqual(
            Set(WorkbenchReadinessLayout.itemIdentifiers).count, 3)
        XCTAssertEqual(
            WorkbenchReadinessLayout.itemIdentifiers,
            [
                "workbench-readiness-signing",
                "workbench-readiness-prewarm",
                "workbench-readiness-baseline",
            ])
        XCTAssertEqual(
            WorkbenchReadinessLayout.cardIdentifier,
            "workbench-readiness-card")
    }

    func testReadinessCardWiresAllThreeJumpChipsToLayoutContract() throws {
        let design = try source(
            "Sources/DeviceCapturePrototype/WorkbenchDesignSystem.swift")
        let card = try slice(
            design,
            from: "struct WorkbenchReadinessCard: View {",
            to: "extension WorkbenchAppleSigningState {")
        for identifier in [
            "WorkbenchReadinessLayout.signingIdentifier",
            "WorkbenchReadinessLayout.prewarmIdentifier",
            "WorkbenchReadinessLayout.baselineIdentifier",
            "WorkbenchReadinessLayout.cardIdentifier",
        ] {
            XCTAssertTrue(
                card.contains(identifier),
                "就绪卡未使用布局契约 identifier：\(identifier)")
        }
        // 三项各有独立跳转闭包。
        XCTAssertTrue(card.contains("openSigningSettings"))
        XCTAssertTrue(card.contains("openFirmwareRestore"))
        XCTAssertTrue(card.contains("openGoldenBaselines"))
        // 光晕必须是纯静态渐变：不得引入 GeometryReader / TimelineView。
        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        let glow = try slice(
            workbench,
            from: "private var heroAmbientGlow: some View {",
            to: "// MARK: - R11.31.20（D2/C3/C5）")
        XCTAssertTrue(glow.contains("RadialGradient("))
        XCTAssertFalse(glow.contains("GeometryReader"))
        XCTAssertFalse(glow.contains("TimelineView"))
    }

    // MARK: - C2-UI：封印前断线三合取

    func testPreSealDisconnectHintRequiresAllThreeConjuncts() {
        // 来源 A：结构化 IOKit removal（首选）——观测即使降级也成立。
        XCTAssertTrue(RestorePreSealDisconnectHint.shouldShow(
            targetWasDFUOrRecovery: true,
            observationValid: false,
            proxyRemovalObserved: false,
            structuredRemovalObserved: true,
            restoreProcessEnded: true,
            sealObserved: false),
            "结构化 IOKit 移除是独立事实，不应被观察降级掩盖")
        // 来源 B：有效观测下的代理信号（兜底）。
        XCTAssertTrue(RestorePreSealDisconnectHint.shouldShow(
            targetWasDFUOrRecovery: true,
            observationValid: true,
            proxyRemovalObserved: true,
            structuredRemovalObserved: false,
            restoreProcessEnded: true,
            sealObserved: false))
        // 两条来源都缺失 → 不显示。
        XCTAssertFalse(RestorePreSealDisconnectHint.shouldShow(
            targetWasDFUOrRecovery: true,
            observationValid: true,
            proxyRemovalObserved: false,
            structuredRemovalObserved: false,
            restoreProcessEnded: true,
            sealObserved: false))
        // 目标原本不在 DFU/Recovery → 不显示。
        XCTAssertFalse(RestorePreSealDisconnectHint.shouldShow(
            targetWasDFUOrRecovery: false,
            observationValid: true,
            proxyRemovalObserved: true,
            structuredRemovalObserved: true,
            restoreProcessEnded: true,
            sealObserved: false))
        // 观察失败时**不得**把代理信号当断开（结构化信号缺失）。
        XCTAssertFalse(RestorePreSealDisconnectHint.shouldShow(
            targetWasDFUOrRecovery: true,
            observationValid: false,
            proxyRemovalObserved: true,
            structuredRemovalObserved: false,
            restoreProcessEnded: true,
            sealObserved: false),
            "观察失败不得当作设备断开")
        // 进程未退出/未终态 → 不显示。
        XCTAssertFalse(RestorePreSealDisconnectHint.shouldShow(
            targetWasDFUOrRecovery: true,
            observationValid: true,
            proxyRemovalObserved: true,
            structuredRemovalObserved: true,
            restoreProcessEnded: false,
            sealObserved: false))
        // 已观察到封印/启动回报 → 不是「封印前」，不显示。
        XCTAssertFalse(RestorePreSealDisconnectHint.shouldShow(
            targetWasDFUOrRecovery: true,
            observationValid: true,
            proxyRemovalObserved: true,
            structuredRemovalObserved: true,
            restoreProcessEnded: true,
            sealObserved: true))
    }

    /// C2：USB location 规范化（十进制/十六进制/0x 前缀）必须命中同一移除事实。
    func testUSBRemovalLocationNormalizationMatchesTargetString() {
        XCTAssertEqual(
            USBHotplugMonitor.normalizedLocation("01100000"), "01100000")
        XCTAssertEqual(
            USBHotplugMonitor.normalizedLocation("0x01100000"), "01100000")
        XCTAssertEqual(
            USBHotplugMonitor.normalizedLocation("0X01100000"), "01100000")
        XCTAssertEqual(
            USBHotplugMonitor.normalizedLocation(
                String(0x0110_0000)), "01100000")
        XCTAssertEqual(
            USBHotplugMonitor.formattedLocation(0x0110_0000), "01100000")
        XCTAssertEqual(
            USBHotplugMonitor.normalizedLocation("  "), "")
        // 空 location 永不匹配（避免误报）。
        let monitor = USBHotplugMonitor()
        XCTAssertFalse(monitor.lastRemovalMatches(locationID: ""))
        XCTAssertTrue(monitor.recentRemovals.isEmpty)
    }

    // MARK: - 弹窗 / 标识保留

    func testDeepRestoreSheetKeepsEveryLegacyIdentifierAndAddsBaselineEntry() throws {
        let sheet = try source(
            "Sources/DeviceCapturePrototype/DeepRestoreSheet.swift")
        let pattern = try NSRegularExpression(
            pattern: #"deep-restore-[a-z-]+"#)
        let range = NSRange(sheet.startIndex..<sheet.endIndex, in: sheet)
        var identifiers = Set<String>()
        for match in pattern.matches(in: sheet, range: range) {
            if let matchRange = Range(match.range, in: sheet) {
                identifiers.insert(String(sheet[matchRange]))
            }
        }
        let legacy: Set<String> = [
            "deep-restore-elapsed",
            "deep-restore-erase-confirm",
            "deep-restore-export-path",
            "deep-restore-force-abort",
            "deep-restore-helper",
            "deep-restore-library-picker",
            "deep-restore-log-size",
            "deep-restore-manual-ipsw",
            "deep-restore-open-live-log",
            "deep-restore-operation",
            "deep-restore-progress",
            "deep-restore-reveal-session-dir",
            "deep-restore-start",
            "deep-restore-stop",
            "deep-restore-stop-disabled",
            "deep-restore-unassigned-port",
        ]
        XCTAssertTrue(
            identifiers.isSuperset(of: legacy),
            "深诊弹窗旧 identifier 丢失："
                + legacy.subtracting(identifiers).sorted().joined(separator: ","))
        XCTAssertTrue(identifiers.contains("deep-restore-baseline-toggle"))
        XCTAssertTrue(identifiers.contains("deep-restore-baseline-section"))
    }

    func testConfirmationDialogsPreviewAutoRebootWhenPreferenceEnabled() throws {
        // 纯展示接线：确认弹窗的预告由偏好开关直接派生（不是硬编码常显）。
        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        let quick = try slice(
            workbench,
            from: "private var quickRestoreConfirmationMessage: String {",
            to: "/// 主页快捷卡请求标准恢复 / 唤醒")
        XCTAssertTrue(quick.contains("restore.autoRebootPreferenceEnabled"))
        XCTAssertTrue(
            quick.contains("本次完成后将自动发送重启请求"))

        let firmware = try source(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        let notice = try slice(
            firmware,
            from: "private var autoRebootConfirmationNotice: Text {",
            to: "private var t2AutoRebootPreferenceEnabledForNotice")
        XCTAssertTrue(notice.contains("本次完成后将自动发送重启请求"))
        let confirmation = try slice(
            firmware,
            from: "private var confirmationMessage: Text {",
            to: "private func sectionCard")
        XCTAssertTrue(confirmation.contains("autoRebootConfirmationNotice"))
    }
}

/// 里程碑 loader 注入 spy：只统计调用次数，不触碰磁盘。
private actor MilestoneLoaderSpy {
    private(set) var callCount = 0
    private let result: [String: [GoldenBaselineMilestone]]

    init(result: [String: [GoldenBaselineMilestone]]) {
        self.result = result
    }

    func load(
        _ items: [GoldenBaselineListItem]
    ) -> [String: [GoldenBaselineMilestone]] {
        callCount += 1
        return result
    }
}
