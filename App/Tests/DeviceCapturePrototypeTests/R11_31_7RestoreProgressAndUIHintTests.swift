import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.31.7 Track B：三处恢复进度按 attempt/端口严格统一 + 平台标签与逐条预热原因可见化。
///
/// 全部是确定性契约，不启动任何真实设备动作、不触碰真实缓存目录：
/// - B1：主/次任务进度按 attempt 隔离、三处消费点只吃 attempt 作用域快照、
///   端口严格匹配（无 `candidates.first` 跨端口兜底）、stepText/耗时/终态冻结；
/// - B2：平台分类矩阵、固件库标题、逐条预热状态四类原因、批量汇总分类计数、
///   行快照刷新令牌、同 bundleKey 并发校验去重与取消退出。
@MainActor
final class R11_31_7RestoreProgressAndUIHintTests: XCTestCase {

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
        chipID: Int? = 0x6040
    ) -> RestoreTarget {
        RestoreTarget(
            ecid: 1, canonicalHex: "0000000000000001",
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
        stepText: String = "",
        overallFraction: Double? = nil,
        stageFraction: Double? = nil,
        lifecycle: RestoreLifecycleTimes? = nil
    ) -> RestoreTaskSnapshot {
        let resolvedLifecycle = lifecycle
            ?? RestoreLifecycleTimes(userConfirmed: point(0))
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
            lifecycle: resolvedLifecycle,
            attemptStage: outcome == nil ? .processRunning : .completed,
            userConfirmedAt: resolvedLifecycle.userConfirmed.wallTime,
            phase: outcome == nil ? .restoreActivityObserved : .terminal,
            outcome: outcome,
            stepText: stepText)
        snapshot.overallFraction = overallFraction
        snapshot.stageFraction = stageFraction
        snapshot.stepText = stepText
        // 阶段百分比只在进程真实启动后才可信（与 RestoreStageProgressPresentation 一致）。
        snapshot.processStartedAt = resolvedLifecycle.processLaunched?.wallTime
        return snapshot
    }

    private func makeRecord(
        bundleKey: String = "pm-" + String(repeating: "a", count: 64),
        ipswPath: String = "/tmp/UniversalMac_26.1_25B78_Restore.ipsw",
        directoryRestoreVerified: Bool? = nil,
        rejectionReason: String? = nil
    ) -> PrewarmBundleRecord {
        var record = PrewarmBundleRecord(
            bundleKey: bundleKey,
            ipswPath: ipswPath,
            ipswSize: 15_400_000_000,
            ipswSHA256: String(repeating: "b", count: 64),
            createdAt: Date(timeIntervalSince1970: 1),
            unpackDuration: 1,
            diskBytes: 256,
            buildManifestSHA256: String(repeating: "c", count: 64))
        record.directoryRestoreVerified = directoryRestoreVerified
        record.directoryRestoreRejectionReason = rejectionReason
        return record
    }

    // MARK: - B1.1 端口严格匹配（移除 candidates.first 兜底）

    func testQuickCardSelectionNeverFallsBackToAnotherPort() {
        let otherPortPrimary = makeTask(portKey: "port-b")
        let otherPortSecondary = makeTask(portKey: "port-c")
        XCTAssertNil(
            PortQuickRestoreTaskSelection.activeTask(
                selectedPortKey: "port-a",
                primary: otherPortPrimary,
                secondary: otherPortSecondary),
            "选中端口没有任务时，绝不能显示其它端口的任务")

        let primary = makeTask(portKey: "port-a")
        XCTAssertEqual(
            PortQuickRestoreTaskSelection.activeTask(
                selectedPortKey: "port-a",
                primary: primary,
                secondary: otherPortSecondary)?.attemptID,
            primary.attemptID)

        // 主任务优先：同端口主/次任务同时活跃时选中主任务。
        let secondarySamePort = makeTask(portKey: "port-a")
        XCTAssertEqual(
            PortQuickRestoreTaskSelection.activeTask(
                selectedPortKey: "port-a",
                primary: primary,
                secondary: secondarySamePort)?.attemptID,
            primary.attemptID)

        // 只有次任务落在选中端口时，才展示次任务。
        XCTAssertEqual(
            PortQuickRestoreTaskSelection.activeTask(
                selectedPortKey: "port-a",
                primary: otherPortPrimary,
                secondary: secondarySamePort)?.attemptID,
            secondarySamePort.attemptID)

        // 终态任务不参与「活跃」判定；空端口键不猜测。
        let finished = makeTask(portKey: "port-a", outcome: .success)
        XCTAssertNil(PortQuickRestoreTaskSelection.activeTask(
            selectedPortKey: "port-a", primary: finished, secondary: nil))
        XCTAssertNil(PortQuickRestoreTaskSelection.activeTask(
            selectedPortKey: "", primary: primary, secondary: secondarySamePort))
    }

    func testQuickCardSourceRemovesCrossPortFallbackAndReadsProjection() throws {
        let card = try source(
            "Sources/DeviceCapturePrototype/PortQuickRestoreCard.swift")
        XCTAssertFalse(
            card.contains("return candidates.first"),
            "旧的全端口兜底必须移除")
        XCTAssertFalse(
            card.contains("let progress = restore.progressSnapshot"),
            "不得再直接读全局进度快照")
        let region = try slice(
            card,
            from: "private func runningBody(",
            to: "/// R11.31.2（B3）：运行中")
        XCTAssertTrue(
            region.contains("RestoreLiveProgressProjection.make("),
            "快捷卡必须使用统一进度投影")
        XCTAssertTrue(
            region.contains("restore.progressSnapshot(for: task.attemptID)"),
            "进度必须按 attempt 作用域读取")
        XCTAssertTrue(
            region.contains("TimelineView(.periodic(from: .now, by: 1))"),
            "运行中每秒刷新耗时")
        XCTAssertTrue(
            region.contains("RestoreLiveProgressLine.text("),
            "三处消费点必须共用同一状态文案格式")
        XCTAssertTrue(region.contains("projection?.fraction"),
                      "进度条与数字必须同源")
    }

    // MARK: - B1.2 三处消费点统一进度投影

    func testSidebarConsumesAttemptScopedProgressWithOneSecondTicker() throws {
        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        XCTAssertTrue(workbench.contains("RestoreSidebarWriteProgress.make("))
        XCTAssertTrue(
            workbench.contains("progressSnapshot(for:"),
            "左栏必须按 attempt 作用域读取进度")
        XCTAssertFalse(
            workbench.contains("progress: restore.progressSnapshot)"),
            "左栏不得直接把全局进度快照传给接管行")
        XCTAssertTrue(
            workbench.contains("RestoreSidebarWriteProgressTicker("),
            "1 秒刷新外壳只在接管行存在时创建")
        XCTAssertFalse(
            workbench.contains("TimelineView"),
            "左栏不得内联 TimelineView（保持 R11.25 不新增 TimelineView 断言）")

        let helper = try source(
            "Sources/DeviceCapturePrototype/RestoreSidebarWriteProgress.swift")
        XCTAssertTrue(
            helper.contains("TimelineView(.periodic(from: .now, by: 1))"),
            "刷新外壳必须提供 1 秒时间轴")
        XCTAssertTrue(helper.contains("RestoreSidebarWriteProgressTicker"))
    }

    func testDetailedRestoreRunningAreaUsesProjection() throws {
        let view = try source(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        let region = try slice(
            view,
            from: "private func ui3ProgressAndControls(",
            to: "private func ui3ProgressBar(")
        XCTAssertTrue(
            region.contains("RestoreLiveProgressProjection.make("),
            "详细恢复页运行区必须使用统一进度投影")
        XCTAssertTrue(
            region.contains("restore.progressSnapshot(for: task.attemptID)"),
            "详细页必须按 attempt 作用域读取进度")
        XCTAssertTrue(
            region.contains("TimelineView(.periodic(from: .now, by: 1))"),
            "运行中每秒刷新耗时")
        XCTAssertTrue(region.contains("percentText"))
        XCTAssertTrue(region.contains("elapsedText"))
        XCTAssertTrue(region.contains("stepText"))
    }

    // MARK: - B1.2 左栏接管行：端口/终态不变量 + 投影优先

    func testSidebarTakeoverKeepsPortAndTerminalInvariants() {
        var progress = RestoreProgressSnapshot()
        progress.phase = .writingSystemImage
        progress.fraction = 0.39
        progress.elapsedSeconds = 42
        let active = makeTask(
            portKey: "port-a",
            lifecycle: RestoreLifecycleTimes(
                userConfirmed: RestoreLifecycleClock.now()))

        let text = RestoreSidebarWriteProgress.make(
            selectedPortKey: "port-a", task: active, progress: progress)
        XCTAssertNotNil(text)
        XCTAssertTrue(text?.contains("恢复写入中") == true)
        XCTAssertTrue(text?.contains("第 6/8 步") == true)
        XCTAssertTrue(text?.contains("39%") == true)
        XCTAssertTrue(text?.contains("00:42") == true)

        // 选中端口不匹配：不接管 → 继续透出真实设备反馈。
        XCTAssertNil(RestoreSidebarWriteProgress.make(
            selectedPortKey: "port-b", task: active, progress: progress))
        // 终态：立即撤除接管。
        for outcome in [RestoreOutcome.failure, .canceled, .unknown, .success] {
            XCTAssertNil(RestoreSidebarWriteProgress.make(
                selectedPortKey: "port-a",
                task: makeTask(portKey: "port-a", outcome: outcome),
                progress: progress),
                "\(outcome) 不得保留写入接管")
        }
        // 无任务：不接管。
        XCTAssertNil(RestoreSidebarWriteProgress.make(
            selectedPortKey: "port-a", task: nil, progress: progress))
    }

    func testSidebarTakeoverPrefersProjectionContractOverEnginePercent() {
        let task = makeTask(
            portKey: "port-a",
            stepText: "第 2/2 步：正在安装系统",
            overallFraction: 0.5,
            lifecycle: RestoreLifecycleTimes(
                userConfirmed: RestoreLifecycleClock.now()))
        var progress = RestoreProgressSnapshot()
        progress.fraction = 0.2
        progress.elapsedSeconds = 3
        let text = RestoreSidebarWriteProgress.make(
            selectedPortKey: "port-a", task: task, progress: progress)
        XCTAssertTrue(text?.contains("第 2/2 步：正在安装系统") == true,
                      "接管行必须显示真实 task.stepText")
        XCTAssertTrue(text?.contains("50%") == true,
                      "接管行百分比以投影契约为准")
        XCTAssertFalse(text?.contains("20%") == true,
                       "投影有可信百分比时不得改用引擎快照")
    }

    // MARK: - B1.2 投影契约：effectiveFraction / stepText / 耗时 / 终态冻结

    func testLiveProgressProjectionKeepsEffectiveFractionStepTextAndElapsed() throws {
        var lifecycle = RestoreLifecycleTimes(userConfirmed: point(0))
        lifecycle.processLaunched = point(10)
        let task = makeTask(
            stepText: "第 2/2 步：正在安装系统",
            overallFraction: 0,
            stageFraction: 0.495,
            lifecycle: lifecycle)
        var snapshot = RestoreProgressSnapshot()
        snapshot.phase = .writingSystemImage
        // 进度引擎快照里的数字不得覆盖 task 契约（overall=0, stage=0.495 → 50%）。
        snapshot.fraction = 0.99
        let projection = try XCTUnwrap(
            RestoreLiveProgressProjection.make(
                task: task, snapshot: snapshot, now: point(484)))
        XCTAssertEqual(try XCTUnwrap(projection.fraction), 0.495, accuracy: 0.0001)
        XCTAssertEqual(projection.percentText, "50%")
        XCTAssertEqual(projection.stepText, "第 2/2 步：正在安装系统")
        XCTAssertEqual(projection.elapsedSeconds, 474, accuracy: 0.01)
        XCTAssertEqual(projection.elapsedText, "07:54")
        XCTAssertFalse(projection.isTerminal)
        XCTAssertEqual(projection.attemptID, task.attemptID)
        XCTAssertEqual(projection.portKey, "port-a")

        let line = RestoreLiveProgressLine.text(projection: projection)
        XCTAssertTrue(line.contains("恢复写入中"))
        XCTAssertTrue(line.contains("第 2/2 步：正在安装系统"),
                      "必须透出真实 task.stepText")
        XCTAssertTrue(line.contains("50%"))
        XCTAssertTrue(line.contains("07:54"))
        XCTAssertFalse(line.contains("99%"),
                       "不得显示全局进度引擎快照的无关百分比")
    }

    func testTerminalProjectionFreezesElapsed() throws {
        var lifecycle = RestoreLifecycleTimes(userConfirmed: point(0))
        lifecycle.processLaunched = point(10)
        lifecycle.processExited = point(484)
        lifecycle.outcomeConfirmed = point(490)
        let task = makeTask(
            outcome: .success,
            overallFraction: 1,
            stageFraction: 1,
            lifecycle: lifecycle)
        var snapshot = RestoreProgressSnapshot()
        snapshot.phase = .completed
        snapshot.fraction = 1
        let first = try XCTUnwrap(RestoreLiveProgressProjection.make(
            task: task, snapshot: snapshot, now: point(1_000)))
        let later = try XCTUnwrap(RestoreLiveProgressProjection.make(
            task: task, snapshot: snapshot, now: point(5_000)))
        XCTAssertTrue(first.isTerminal)
        XCTAssertEqual(first.elapsedSeconds, later.elapsedSeconds,
                       "终态耗时必须冻结")
        XCTAssertEqual(first.elapsedText, "08:00")
        XCTAssertEqual(first.percentText, "100%")
    }

    func testProjectionKeepsUnknownInsteadOfFabricatingZeroPercent() throws {
        let task = makeTask()
        let projection = try XCTUnwrap(
            RestoreLiveProgressProjection.make(
                task: task,
                snapshot: RestoreProgressSnapshot(),
                now: point(30)))
        XCTAssertNil(projection.fraction)
        XCTAssertEqual(projection.percentText, "—")
        let line = RestoreLiveProgressLine.text(projection: projection)
        XCTAssertFalse(line.contains("%"), "无可信数据时不得伪造 0%")
        XCTAssertFalse(line.contains("0%"))
    }

    // MARK: - B1.3 主/次任务 attempt 进度隔离

    func testSamePortDifferentAttemptsKeepProgressSeparate() {
        let attemptPrimary = UUID()
        let attemptSecondary = UUID()
        let primary = makeTask(
            attemptID: attemptPrimary, portKey: "port-a", overallFraction: 0.2)
        let secondary = makeTask(
            attemptID: attemptSecondary, portKey: "port-a", overallFraction: 0.8)
        let snapshots: [UUID: RestoreProgressSnapshot] = [
            attemptPrimary: RestoreProgressSnapshot(),
            attemptSecondary: RestoreProgressSnapshot(),
        ]
        let primaryProjection = try? XCTUnwrap(RestoreLiveProgressProjection.make(
            task: primary,
            snapshot: snapshots[primary.attemptID] ?? RestoreProgressSnapshot(),
            now: point(100)))
        let secondaryProjection = try? XCTUnwrap(RestoreLiveProgressProjection.make(
            task: secondary,
            snapshot: snapshots[secondary.attemptID] ?? RestoreProgressSnapshot(),
            now: point(100)))
        XCTAssertEqual(primaryProjection?.percentText, "20%")
        XCTAssertEqual(secondaryProjection?.percentText, "80%")
        XCTAssertNotEqual(
            primaryProjection?.attemptID, secondaryProjection?.attemptID)
    }

    func testAttemptProgressTrackerIsolatesEnginesPerAttempt() {
        let tracker = RestoreAttemptProgressTracker()
        let attemptA = UUID()
        let attemptB = UUID()

        var outputA = RestoreOutputSnapshot()
        outputA.outputTail = ["AMRestore: attempting to unpack it"]
        outputA.outputSequence = 1
        let firstA = tracker.ingest(outputA, attemptID: attemptA)
        XCTAssertEqual(firstA.phase, .unpacking)

        var outputB = RestoreOutputSnapshot()
        outputB.outputTail = ["ASR RESTORE PROGRESS: 42"]
        outputB.outputSequence = 1
        let firstB = tracker.ingest(outputB, attemptID: attemptB)
        XCTAssertEqual(firstB.phase, .writingSystemImage)
        XCTAssertEqual(firstB.asrPercent, 42)

        // A 的引擎没有被 B 的输出污染。
        XCTAssertEqual(tracker.snapshot(for: attemptA)?.phase, .unpacking)
        XCTAssertEqual(tracker.snapshot(for: attemptB)?.asrPercent, 42)
        XCTAssertNil(tracker.snapshot(for: UUID()))

        // 同一 attempt 只增量消费新增行。
        outputA.outputTail.append("ASR RESTORE PROGRESS: 7")
        outputA.outputSequence = 2
        let secondA = tracker.ingest(outputA, attemptID: attemptA)
        XCTAssertEqual(secondA.phase, .writingSystemImage)
        XCTAssertEqual(secondA.asrPercent, 7)
        XCTAssertEqual(tracker.snapshot(for: attemptB)?.asrPercent, 42,
                       "B 的进度不得被 A 的增量覆盖")

        tracker.reset()
        XCTAssertNil(tracker.snapshot(for: attemptA))
        XCTAssertNil(tracker.snapshot(for: attemptB))
    }

    func testSecondarySnapshotWritesAttemptScopedProgressIntoModel() throws {
        let model = try source(
            "Sources/DeviceCapturePrototype/RestoreWorkspaceModel.swift")
        let region = try slice(
            model,
            from: "private func applySecondarySnapshot(",
            to: "private func finishSecondary(")
        XCTAssertTrue(
            region.contains("secondaryProgressTracker.ingest("),
            "次任务必须使用按 attempt 隔离的独立进度引擎")
        XCTAssertTrue(
            region.contains("progressSnapshotsByAttempt[attemptID] ="),
            "次任务进度必须写入该 attempt 的进度表")
        XCTAssertFalse(
            region.contains("progressSnapshot = progressStore.refresh()"),
            "次任务不得改写主任务的全局进度快照")
    }

    func testFallbackSnapshotRequiresMatchingAttemptToken() {
        let attemptA = UUID()
        let attemptB = UUID()
        var progressA = RestoreProgressSnapshot()
        progressA.phase = .writingSystemImage
        progressA.fraction = 0.42

        // 1. 自身条目命中：直接返回。
        let stored = RestoreAttemptProgressFallback.resolve(
            requestedAttemptID: attemptA,
            byAttempt: [attemptA: progressA],
            globalSnapshot: RestoreProgressSnapshot(),
            globalSnapshotAttemptID: nil)
        XCTAssertEqual(stored.fraction, 0.42)

        // 2. 回退令牌一致（全局快照确实属于该 attempt）：允许回退。
        let sameAttemptFallback = RestoreAttemptProgressFallback.resolve(
            requestedAttemptID: attemptB,
            byAttempt: [attemptA: progressA],
            globalSnapshot: progressA,
            globalSnapshotAttemptID: attemptB)
        XCTAssertEqual(sameAttemptFallback.fraction, 0.42)

        // 3. 全局快照属于别的 attempt：返回未知空快照，绝不串台。
        let crossAttempt = RestoreAttemptProgressFallback.resolve(
            requestedAttemptID: attemptB,
            byAttempt: [attemptA: progressA],
            globalSnapshot: progressA,
            globalSnapshotAttemptID: attemptA)
        XCTAssertEqual(crossAttempt, RestoreProgressSnapshot())
        XCTAssertNil(crossAttempt.fraction)
    }

    // MARK: - B2.1 平台分类矩阵

    private func metadata(
        productTypes: [String],
        chipID: Int?,
        version: String? = "26.1",
        build: String? = "25B78"
    ) -> IPSWMetadata {
        IPSWMetadata(
            productTypes: productTypes,
            identities: [
                IPSWBuildIdentity(
                    deviceClass: "fixture",
                    boardID: 4,
                    chipID: chipID)
            ],
            productVersion: version,
            productBuild: build)
    }

    func testFirmwarePlatformClassificationMatrix() {
        let asi = FirmwarePlatformClassifier.classify(
            metadata: metadata(productTypes: ["Mac16,8"], chipID: 0x6040),
            fileName: "UniversalMac_26.1_25B78_Restore.ipsw")
        XCTAssertEqual(asi, .appleSiliconMac)
        XCTAssertEqual(asi.title, "Mac 固件（Apple Silicon）")

        let t2 = FirmwarePlatformClassifier.classify(
            metadata: metadata(
                productTypes: ["MacBookPro16,1"], chipID: 0x8012),
            fileName: "UniversalMac_26.1_25B78_Restore.ipsw")
        XCTAssertEqual(t2, .t2IntelMac)
        XCTAssertEqual(t2.title, "Mac 固件（T2 Intel）")

        let iphone = FirmwarePlatformClassifier.classify(
            metadata: metadata(productTypes: ["iPhone17,1"], chipID: 0x8120),
            fileName: "iPhone17,1_26.1_23B80_Restore.ipsw")
        XCTAssertEqual(iphone, .nonMacIOS(family: .iOS))
        XCTAssertEqual(iphone.title, "非 Mac 固件（iOS）")

        let ipad = FirmwarePlatformClassifier.classify(
            metadata: metadata(productTypes: ["iPad14,1"], chipID: 0x8110),
            fileName: "iPad14,1_26.1_23B80_Restore.ipsw")
        XCTAssertEqual(ipad, .nonMacIOS(family: .iPadOS))
        XCTAssertEqual(ipad.title, "非 Mac 固件（iPadOS）")

        // 资料不足：UniversalMac 文件名只能证明是 Mac，不能猜 ASI/T2。
        let unknown = FirmwarePlatformClassifier.classify(
            metadata: nil,
            fileName: "UniversalMac_26.1_25B78_Restore.ipsw")
        XCTAssertEqual(unknown, .unknownPlatform)
        XCTAssertEqual(unknown.title, "平台未知")

        // 芯片信息既非 T60xx 也非 T2：不猜型号，标未知。
        let unknownChip = FirmwarePlatformClassifier.classify(
            metadata: metadata(productTypes: ["MacPro7,1"], chipID: 0x1234),
            fileName: "UniversalMac_26.1_25B78_Restore.ipsw")
        XCTAssertEqual(unknownChip, .unknownPlatform)
    }

    func testFirmwareLibraryTitleKeepsVersionBuildAndPlatform() {
        let asiEntry = FirmwareLibraryEntry(
            id: UUID(),
            url: URL(fileURLWithPath:
                "/firmware/UniversalMac_26.1_25B78_Restore.ipsw"),
            state: .available,
            addedAt: Date(timeIntervalSince1970: 1),
            lastSeenAt: Date(timeIntervalSince1970: 2),
            fileIdentity: nil,
            metadata: metadata(productTypes: ["Mac16,8"], chipID: 0x6040),
            validity: .valid,
            errorMessage: nil,
            wholeFileSHA256: nil,
            duplicateEntryIDs: [])
        let title = RestoreWorkspaceModel.firmwareLibraryTitle(for: asiEntry)
        XCTAssertTrue(title.contains("UniversalMac_26.1_25B78_Restore.ipsw"))
        XCTAssertTrue(title.contains("macOS 26.1"))
        XCTAssertTrue(title.contains("25B78"))
        XCTAssertTrue(title.contains("Mac 固件（Apple Silicon）"))

        let iphoneEntry = FirmwareLibraryEntry(
            id: UUID(),
            url: URL(fileURLWithPath:
                "/firmware/iPhone17,1_26.1_23B80_Restore.ipsw"),
            state: .available,
            addedAt: Date(timeIntervalSince1970: 1),
            lastSeenAt: Date(timeIntervalSince1970: 2),
            fileIdentity: nil,
            metadata: metadata(productTypes: ["iPhone17,1"], chipID: 0x8120),
            validity: .valid,
            errorMessage: nil,
            wholeFileSHA256: nil,
            duplicateEntryIDs: [])
        let iphoneTitle = RestoreWorkspaceModel.firmwareLibraryTitle(
            for: iphoneEntry)
        XCTAssertTrue(iphoneTitle.contains("非 Mac 固件（iOS）"))
        XCTAssertTrue(iphoneTitle.contains("macOS 26.1"))
    }

    // MARK: - B2.2 逐条预热状态四类原因

    func testPrewarmRowStatusDistinguishesFourVisibleReasonClasses() {
        // 1. directoryRestoreVerified == true → 目录恢复可用。
        let ready = FirmwarePrewarmRowStatus.make(
            record: makeRecord(directoryRestoreVerified: true),
            productVersion: "26.1",
            integrityVerified: true)
        XCTAssertEqual(ready.kind, .directoryRestoreReady)
        XCTAssertEqual(ready.title, "已预热 · 目录恢复可用")
        XCTAssertNil(ready.reason)

        // 2. R11.31.8（D8.1）契约修正：历史记录 directoryRestoreVerified == nil
        //    只表示「尚未重新验证」，绝不能再显示「已验证」。
        //    旧断言 (kind == .verified / title == "已预热 · 已验证") 已作废。
        let pending = FirmwarePrewarmRowStatus.make(
            record: makeRecord(),
            productVersion: "26.1",
            integrityVerified: true)
        XCTAssertEqual(pending.kind, .pendingVerification)
        XCTAssertEqual(pending.title, "已有缓存 · 待验证")
        XCTAssertTrue(pending.reason?.contains("历史缓存尚未重新验证") == true)
        XCTAssertNotEqual(pending.title, "已预热 · 已验证")
        XCTAssertTrue(pending.hasUsableRecord)

        // 3. 记录存在但结构校验未通过 → 仅官方 cfgutil，并可见拒绝原因。
        let rejected = FirmwarePrewarmRowStatus.make(
            record: makeRecord(
                directoryRestoreVerified: false,
                rejectionReason: "预热包缺少 BuildManifest.plist，已拒绝目录恢复。"),
            productVersion: "12.6",
            integrityVerified: true)
        XCTAssertEqual(rejected.kind, .officialOnly)
        XCTAssertEqual(rejected.title, "已缓存 · 仅官方 cfgutil")
        XCTAssertTrue(rejected.reason?.contains("缺少 BuildManifest") == true)

        // 3b. 版本不支持目录恢复 → 仅官方 cfgutil，并可见版本原因。
        let unsupportedVersion = FirmwarePrewarmRowStatus.make(
            record: makeRecord(),
            productVersion: "18.0",
            integrityVerified: true)
        XCTAssertEqual(unsupportedVersion.kind, .officialOnly)
        XCTAssertEqual(unsupportedVersion.title, "已缓存 · 仅官方 cfgutil")
        XCTAssertTrue(
            unsupportedVersion.reason?.contains("未验证的 macOS 主版本") == true)

        // 4. 失败原因可见（prewarmErrors）。
        let failed = FirmwarePrewarmRowStatus.make(
            record: nil,
            productVersion: "26.1",
            integrityVerified: nil,
            prewarmError: "解包 IPSW 失败：ditto 退出 1")
        XCTAssertEqual(failed.kind, .failure)
        XCTAssertEqual(failed.reason, "解包 IPSW 失败：ditto 退出 1")
        XCTAssertTrue(failed.isFailure)

        // 4b. 资格原因可见（不支持）。
        let ineligible = FirmwarePrewarmRowStatus.make(
            record: nil,
            productVersion: nil,
            integrityVerified: nil,
            eligibilityReason: "固件版本未知，暂不启用预热")
        XCTAssertEqual(ineligible.kind, .unsupported)
        XCTAssertEqual(ineligible.reason, "固件版本未知，暂不启用预热")
        XCTAssertTrue(ineligible.isFailure)
    }

    func testPrewarmRowHidesNothingWithColorClearAndShowsUnavailableReason() throws {
        let view = try source(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        // 只针对预热状态区域：固件行内不再用 Color.clear 占位隐藏原因。
        let rowRegion = try slice(
            view,
            from: "if prewarmEngineEnabled {",
            to: "private func rowLabel(")
        XCTAssertFalse(
            rowRegion.contains("Color.clear"),
            "预热状态/原因不得再被 Color.clear 隐藏")
        XCTAssertTrue(rowRegion.contains("FirmwarePrewarmUnavailableLabel("),
                      "不支持预热时必须显示资格原因")

        let control = try slice(
            view,
            from: "private struct FirmwarePrewarmControl: View",
            to: "private struct UI3LiveLogView: View")
        XCTAssertTrue(control.contains("FirmwarePrewarmRowStatus"))
        let render = try slice(
            control,
            from: "private var content: some View",
            to: "private var prewarmButton")
        for banned in [
            "record(forIPSWAt:", "FileManager.default.fileExists",
            "Data(contentsOf:", "lstat(", "attributesOfItem",
        ] {
            XCTAssertFalse(
                render.contains(banned),
                "渲染期不得出现同步系统调用 \(banned)")
        }
        XCTAssertTrue(control.contains("PrewarmIntegrityVerificationCoordinator"),
                      "同 bundleKey 校验必须走去重协调器")
        XCTAssertTrue(control.contains(".task(id: isPrewarmedInIndex)"),
                      "保留既有异步快照刷新入口")
        XCTAssertTrue(control.contains(".task(id: rowSnapshotKey)"),
                      "行快照必须按 (bundleKey, directoryRestoreVerified, generation) 刷新")
    }

    func testPrewarmAvailabilityReasonExplainsUnsupportedRows() {
        XCTAssertTrue(
            FirmwarePrewarmAvailabilityReason.make(
                targetIsT2: true,
                isRestoreEligible: true,
                compatibility: .compatible,
                fileName: "UniversalMac_26.1_25B78_Restore.ipsw")?
                .contains("T2") == true)
        XCTAssertTrue(
            FirmwarePrewarmAvailabilityReason.make(
                targetIsT2: false,
                isRestoreEligible: false,
                compatibility: .unverified,
                fileName: "UniversalMac_26.1_25B78_Restore.ipsw") != nil)
        XCTAssertTrue(
            FirmwarePrewarmAvailabilityReason.make(
                targetIsT2: false,
                isRestoreEligible: true,
                compatibility: .incompatible,
                fileName: "UniversalMac_26.1_25B78_Restore.ipsw")?
                .contains("不兼容") == true)
        XCTAssertTrue(
            FirmwarePrewarmAvailabilityReason.make(
                targetIsT2: false,
                isRestoreEligible: true,
                compatibility: .compatible,
                fileName: "iPhone17,1_26.1_23B80_Restore.ipsw")?
                .contains("Universal Mac") == true)
        XCTAssertNil(FirmwarePrewarmAvailabilityReason.make(
            targetIsT2: false,
            isRestoreEligible: true,
            compatibility: .compatible,
            fileName: "UniversalMac_26.1_25B78_Restore.ipsw"))
    }

    // MARK: - B2.4 行快照刷新令牌

    func testRowSnapshotKeyRefreshesOnBundleVerificationAndGeneration() {
        let base = FirmwarePrewarmRowSnapshotKey(
            bundleKey: "pm-key",
            directoryRestoreVerified: false,
            generation: 1)
        XCTAssertEqual(base, FirmwarePrewarmRowSnapshotKey(
            bundleKey: "pm-key",
            directoryRestoreVerified: false,
            generation: 1))
        XCTAssertNotEqual(base, FirmwarePrewarmRowSnapshotKey(
            bundleKey: "pm-key",
            directoryRestoreVerified: true,
            generation: 1),
            "directoryRestoreVerified 变化必须刷新行快照")
        XCTAssertNotEqual(base, FirmwarePrewarmRowSnapshotKey(
            bundleKey: "pm-key",
            directoryRestoreVerified: false,
            generation: 2),
            "generation 变化必须刷新行快照")
        XCTAssertNotEqual(base, FirmwarePrewarmRowSnapshotKey(
            bundleKey: "pm-other",
            directoryRestoreVerified: false,
            generation: 1),
            "bundleKey 变化必须刷新行快照")

        let fromRecord = FirmwarePrewarmRowSnapshotKey(
            record: makeRecord(
                bundleKey: "pm-record", directoryRestoreVerified: true),
            generation: 7)
        XCTAssertEqual(fromRecord.bundleKey, "pm-record")
        XCTAssertTrue(fromRecord.directoryRestoreVerified)
        XCTAssertEqual(fromRecord.generation, 7)
        XCTAssertEqual(FirmwarePrewarmRowSnapshotKey(record: nil, generation: 0)
            .bundleKey, "")
    }

    // MARK: - B2.3 批量预热汇总分类计数

    func testBatchPrewarmSummaryKeepsReasonCategoriesSeparated() {
        let summary = PrewarmBatchEnqueueSummary(items: [
            PrewarmBatchItemDecision(
                ipswPath: "/a.ipsw", decision: .queued),
            PrewarmBatchItemDecision(
                ipswPath: "/b.ipsw",
                decision: .alreadyPrewarmed(bundleKey: "pm-b")),
            PrewarmBatchItemDecision(
                ipswPath: "/c.ipsw",
                decision: .skipped(reason: "已启用强制官方 cfgutil，已跳过预热。")),
            PrewarmBatchItemDecision(
                ipswPath: "/d.ipsw",
                decision: .skipped(reason: "已在预热队列中")),
        ])
        XCTAssertEqual(summary.queuedCount, 1)
        XCTAssertEqual(summary.skippedCount, 3)
        XCTAssertEqual(summary.alreadyPrewarmedCount, 1)
        let text = summary.summaryText
        XCTAssertTrue(text.contains("已加入串行预热队列 1 个"))
        XCTAssertTrue(text.contains("已有缓存 1 个"))
        XCTAssertTrue(text.contains("跳过 2 个"),
                      "跳过原因必须分类计数，不能合并成一个数字")
        XCTAssertFalse(text.contains("跳过 3 个"))
    }

    func testBatchPrewarmModelUsesSummaryText() throws {
        let model = try source(
            "Sources/DeviceCapturePrototype/RestoreWorkspaceModel.swift")
        let region = try slice(
            model,
            from: "func batchEnqueuePrewarm(",
            to: "func batchReleasePrewarm(")
        XCTAssertTrue(
            region.contains("PrewarmBatchEnqueueSummary("),
            "批量预热必须使用冻结的逐条决策汇总")
        XCTAssertTrue(region.contains("summary.summaryText"))
        XCTAssertTrue(region.contains("alreadyPrewarmed"),
                      "已有缓存必须成为独立分类而非笼统跳过")
        XCTAssertTrue(region.contains("FirmwareBatchPrewarmResult("))
        XCTAssertTrue(region.contains("summaryText:"))
        XCTAssertTrue(
            region.contains("prewarmSkipReasonBreakdown("),
            "不同跳过原因必须逐类计数，不能合并成一个数字")
        XCTAssertTrue(region.contains("逐条跳过原因"))
    }

    // MARK: - B2.5 同 bundleKey 并发校验去重 / 取消立即退出

    func testPrewarmVerificationDeduplicatesInFlightBundleKey() async {
        let coordinator = PrewarmIntegrityVerificationCoordinator()
        let probe = VerificationProbe(sleepNanoseconds: 200_000_000)
        let first = Task { @MainActor in
            await coordinator.verify(bundleKey: "pm-dedupe") { key in
                await probe.run(key)
            }
        }
        let second = Task { @MainActor in
            await coordinator.verify(bundleKey: "pm-dedupe") { key in
                await probe.run(key)
            }
        }
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertEqual(firstResult, true)
        XCTAssertEqual(secondResult, true)
        XCTAssertEqual(probe.startCount, 1,
                       "同 bundleKey 的并发校验必须共享同一在途任务")
        XCTAssertTrue(coordinator.inFlightBundleKeys.isEmpty,
                      "校验完成后必须释放去重表")
    }

    func testPrewarmVerificationExitsImmediatelyOnCallerCancellation() async {
        let coordinator = PrewarmIntegrityVerificationCoordinator()
        let probe = VerificationProbe(sleepNanoseconds: 2_000_000_000)
        let startedAt = Date()
        let task = Task { @MainActor in
            await coordinator.verify(bundleKey: "pm-cancel") { key in
                await probe.run(key)
            }
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        let result = await task.value
        XCTAssertNil(result, "调用方取消后不得把校验结果回写 UI")
        XCTAssertLessThan(
            Date().timeIntervalSince(startedAt), 1.0,
            "取消/离页必须立即退出，而不是等慢校验跑完")
    }

    func testRowSnapshotRefreshHonoursCancellation() throws {
        let view = try source(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        let region = try slice(
            view,
            from: "private func refreshRowSnapshot(",
            to: "private func releaseButton(")
        XCTAssertTrue(region.contains("Task.isCancelled"),
                      "刷新/校验流程必须在取消时立即退出")
        XCTAssertTrue(region.contains("PrewarmRecordSnapshotLoader.load("))
        XCTAssertTrue(region.contains("PrewarmIntegrityVerificationCoordinator.shared"))
    }
}

/// 校验探针：统计真实执行次数，并让在途校验持续足够长时间以便覆盖并发/取消。
@MainActor
private final class VerificationProbe {
    private(set) var startCount = 0
    private let sleepNanoseconds: UInt64

    init(sleepNanoseconds: UInt64) {
        self.sleepNanoseconds = sleepNanoseconds
    }

    func run(_ key: String) async -> Bool {
        startCount += 1
        try? await Task.sleep(nanoseconds: sleepNanoseconds)
        return !key.isEmpty
    }
}
