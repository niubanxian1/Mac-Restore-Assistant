import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.31.3 Track C：恢复页主线程 I/O、成功提示归属与重扫入口统一。
///
/// 全部是确定性契约，不需要真实设备/真实截图：
/// - P1-4：预热行 / 所选固件 / 原始日志目录渲染区零同步系统调用；
/// - P1-5：同口换板（ECID 或连接代次变化）后立即隐藏旧成功提示；
/// - P2-2：两处「重新扫描」都走完整管线，摘要按成功/失败/延后三态着色。
@MainActor
final class R11_31_3UIPolishTests: XCTestCase {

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

    // MARK: - P1-4：渲染期零同步 I/O

    func testPrewarmRowRenderHasNoSynchronousFilesystemCalls() throws {
        let source = try source(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        let control = try slice(
            source,
            from: "private struct FirmwarePrewarmControl: View",
            to: "private struct UI3LiveLogView: View")
        let render = try slice(
            control,
            from: "private var content: some View",
            to: "private func start()")
        for banned in [
            "record(forIPSWAt:", "FileManager.default.fileExists",
            "Data(contentsOf:", "lstat(", "attributesOfItem",
        ] {
            XCTAssertFalse(
                render.contains(banned),
                "预热行渲染期不得出现同步系统调用 \(banned)")
        }
        XCTAssertTrue(
            control.contains("prewarm.indexedIPSWPaths.contains("),
            "渲染期只允许读发布好的纯内存索引")
        XCTAssertTrue(
            control.contains("PrewarmRecordSnapshotLoader.load("),
            "完整记录必须由 .task 异步刷新到 @State 快照")
        XCTAssertTrue(
            control.contains(".task(id: isPrewarmedInIndex)"),
            "快照刷新必须由 .task(id:) 驱动")
    }

    func testSelectedFirmwarePrewarmSnapshotIsAsyncNotRenderTime() throws {
        let source = try source(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        let render = try slice(
            source,
            from: "private var cachedPrewarmRecordForSelectedFirmware",
            to: "private var selectedFirmwarePrewarmSnapshotKey")
        XCTAssertFalse(
            render.contains("record(forIPSWAt:"),
            "所选固件预热记录不得在渲染期同步查询")
        XCTAssertTrue(
            render.contains("selectedFirmwarePrewarmRecord"),
            "渲染期只读 @State 快照")
        XCTAssertTrue(
            render.contains("indexedIPSWPaths.contains("),
            "布尔态只读发布索引")
        let refresh = try slice(
            source,
            from: "private func refreshSelectedFirmwarePrewarmSnapshot()",
            to: "private var reviveConfirmationMessage")
        XCTAssertTrue(
            refresh.contains("PrewarmRecordSnapshotLoader.load("),
            "记录读取必须走异步加载器")
        XCTAssertFalse(refresh.contains("FileManager.default.fileExists"))
        XCTAssertTrue(
            source.contains(".task(id: selectedFirmwarePrewarmSnapshotKey)"),
            "快照刷新必须由 .task(id:) 驱动")
    }

    func testRawOutputDirectoryProbeIsAsync() throws {
        let source = try source(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        let region = try slice(
            source,
            from: "private func ui3ProgressAndControls(",
            to: "private func ui3ProgressBar(")
        XCTAssertFalse(
            region.contains("FileManager.default.fileExists"),
            "原始日志目录按钮不得在渲染期同步 fileExists")
        XCTAssertTrue(
            region.contains("rawOutputDirectoryExists"),
            "存在性必须来自 @State 快照")
        XCTAssertTrue(
            region.contains(".task(id: directory.path)"),
            "存在性探测必须由 .task(id:) 驱动")
    }

    func testPrewarmSnapshotLoaderReadsOnlyInjectedReader() async {
        let record = PrewarmBundleRecord(
            bundleKey: "pm-" + String(repeating: "a", count: 64),
            ipswPath: "/tmp/fixture.ipsw",
            ipswSize: 128,
            ipswSHA256: String(repeating: "b", count: 64),
            createdAt: Date(timeIntervalSince1970: 1),
            unpackDuration: 1,
            diskBytes: 256,
            buildManifestSHA256: String(repeating: "c", count: 64))
        var received: URL?
        let loaded = await PrewarmRecordSnapshotLoader.load(
            ipswURL: URL(fileURLWithPath: "/tmp/fixture.ipsw")
        ) { url in
            received = url
            return record
        }
        XCTAssertEqual(loaded, record)
        XCTAssertEqual(received?.path, "/tmp/fixture.ipsw")

        let missing = await PrewarmRecordSnapshotLoader.load(
            ipswURL: URL(fileURLWithPath: "/tmp/missing.ipsw")
        ) { _ in nil }
        XCTAssertNil(missing)
    }

    func testRawOutputDirectoryProbeReportsRealDirectory() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R11_31_3RawOutput-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let existing = await RawOutputDirectoryProbe.exists(at: root)
        XCTAssertTrue(existing, "真实存在的目录必须探测为存在")
        let missing = await RawOutputDirectoryProbe.exists(
            at: root.appendingPathComponent("missing", isDirectory: true))
        XCTAssertFalse(missing, "不存在的目录必须探测为不存在")
    }

    // MARK: - P1-5：同口换板 / 空端口键立即隐藏

    private func makeTarget(
        portKey: String?,
        ecid: String = "0012682E0CFB401E",
        generation: UInt64 = 1
    ) -> RestoreTarget {
        RestoreTarget(
            ecid: UInt64(ecid, radix: 16) ?? 0,
            canonicalHex: ecid,
            productType: "Mac16,8",
            deviceClass: "j614sap",
            boardID: 0x04,
            chipID: 0x6040,
            locationID: "01100000",
            connectionGeneration: generation,
            portKey: portKey,
            portDisplayName: "左侧下方",
            mode: .dfu,
            displayName: "Mac16,8",
            machineIdentifier: "Mac16,8")
    }

    private func makeTask(
        portKey: String? = "port-a",
        ecid: String = "0012682E0CFB401E",
        generation: UInt64 = 1,
        outcome: RestoreOutcome = .success
    ) -> RestoreTaskSnapshot {
        let start = Date(timeIntervalSince1970: 1_770_000_000)
        let lifecycle = RestoreLifecycleTimes(
            userConfirmed: RestoreLifecycleClock.now(wallTime: start))
        var snapshot = RestoreTaskSnapshot(
            id: UUID(), attemptID: UUID(),
            target: makeTarget(
                portKey: portKey, ecid: ecid, generation: generation),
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
            attemptStage: .completed,
            userConfirmedAt: start, phase: .terminal,
            outcome: outcome)
        snapshot.finishedAt = start.addingTimeInterval(240)
        return snapshot
    }

    private func currentDevice(
        portKey: String = "port-a",
        ecid: String? = "0012682E0CFB401E",
        generation: UInt64? = 1
    ) -> QuickRestoreSuccessCurrentDevice {
        QuickRestoreSuccessCurrentDevice(
            portKey: portKey,
            ecid: ecid,
            connectionGeneration: generation)
    }

    func testSamePortSameECIDAndGenerationStillShowsSuccess() {
        let task = makeTask()
        let device = currentDevice()
        XCTAssertEqual(
            QuickRestoreSuccessPolicy.recentSuccessTask(
                primary: task, secondary: nil, currentDevice: device)?.id,
            task.id)
        XCTAssertEqual(
            QuickRestoreSuccessPolicy.recentSuccessTask(
                primary: nil, secondary: task, currentDevice: device)?.id,
            task.id)
        // ECID 大小写不影响归属。
        XCTAssertNotNil(QuickRestoreSuccessPolicy.recentSuccessTask(
            primary: task, secondary: nil,
            currentDevice: currentDevice(ecid: "0012682e0cfb401e")))
        // 连接代次未记录（0）时 ECID 已足以证明同一台机器。
        XCTAssertNotNil(QuickRestoreSuccessPolicy.recentSuccessTask(
            primary: task, secondary: nil,
            currentDevice: currentDevice(generation: 0)))
    }

    func testSamePortDifferentECIDHidesOldSuccess() {
        let task = makeTask()
        XCTAssertNil(QuickRestoreSuccessPolicy.recentSuccessTask(
            primary: task, secondary: nil,
            currentDevice: currentDevice(ecid: "00AABBCCDDEEFF00")),
            "同口换板（ECID 不同）必须立即隐藏上一台机器的成功提示")
    }

    func testSamePortDifferentConnectionGenerationHidesOldSuccess() {
        let task = makeTask()
        XCTAssertNil(QuickRestoreSuccessPolicy.recentSuccessTask(
            primary: task, secondary: nil,
            currentDevice: currentDevice(generation: 2)),
            "同口同 ECID 但连接代次不同（重新枚举）必须隐藏旧成功提示")
        XCTAssertNil(QuickRestoreSuccessPolicy.recentSuccessTask(
            primary: task, secondary: nil,
            currentDevice: currentDevice(generation: 7)))
    }

    func testEmptyPortKeyHidesOldSuccess() {
        let task = makeTask()
        XCTAssertNil(QuickRestoreSuccessPolicy.recentSuccessTask(
            primary: task, secondary: nil,
            currentDevice: currentDevice(portKey: "")),
            "端口键为空时无法证明归属，必须隐藏")
        XCTAssertNil(QuickRestoreSuccessPolicy.recentSuccessTask(
            primary: task, secondary: nil,
            currentDevice: currentDevice(portKey: "   ")))
    }

    func testNoCurrentDeviceHidesOldSuccess() {
        let task = makeTask()
        XCTAssertNil(QuickRestoreSuccessPolicy.recentSuccessTask(
            primary: task, secondary: nil, currentDevice: nil),
            "无当前设备证据时必须 fail-closed 隐藏")
        XCTAssertNil(QuickRestoreSuccessPolicy.recentSuccessTask(
            primary: task, secondary: nil,
            currentDevice: currentDevice(ecid: nil)),
            "当前设备 ECID 不可确认时必须隐藏")
    }

    func testLegacySelectedPortKeyPathStaysCompatibleForFixtures() {
        // R11.31.1 既有语义（空端口键用于空载窗口/截图夹具）保持不变；
        // 新严格入口另走 currentDevice: 重载，不切换旧调用点行为。
        let task = makeTask()
        XCTAssertNotNil(QuickRestoreSuccessPolicy.recentSuccessTask(
            primary: task, secondary: nil, selectedPortKey: ""))
        XCTAssertNil(QuickRestoreSuccessPolicy.recentSuccessTask(
            primary: task, secondary: nil, selectedPortKey: "port-b"))
    }

    func testSidebarFeedbackAlsoHidesAfterDeviceReplacement() {
        let task = makeTask()
        XCTAssertNotNil(QuickRestoreSuccessPolicy.sidebarFeedback(
            primary: task, secondary: nil,
            currentDevice: currentDevice(), isRestoreActive: false))
        XCTAssertNil(QuickRestoreSuccessPolicy.sidebarFeedback(
            primary: task, secondary: nil,
            currentDevice: currentDevice(ecid: "00AABBCCDDEEFF00"),
            isRestoreActive: false))
        XCTAssertNil(QuickRestoreSuccessPolicy.sidebarFeedback(
            primary: task, secondary: nil,
            currentDevice: currentDevice(generation: 3),
            isRestoreActive: false))
        XCTAssertNil(QuickRestoreSuccessPolicy.sidebarFeedback(
            primary: task, secondary: nil,
            currentDevice: currentDevice(portKey: ""),
            isRestoreActive: false))
        XCTAssertNil(QuickRestoreSuccessPolicy.sidebarFeedback(
            primary: task, secondary: nil,
            currentDevice: nil, isRestoreActive: false))
        // 活跃恢复仍优先于任何成功提示。
        XCTAssertNil(QuickRestoreSuccessPolicy.sidebarFeedback(
            primary: task, secondary: nil,
            currentDevice: currentDevice(), isRestoreActive: true))
    }

    func testWorkbenchSidebarPassesCurrentDeviceIdentity() throws {
        let workbench = try source(
            "Sources/DeviceCapturePrototype/MinimalWorkbenchView.swift")
        XCTAssertTrue(workbench.contains(
            "private var currentRestoreSuccessDevice: QuickRestoreSuccessCurrentDevice?"),
            "左栏成功行必须计算当前设备事实")
        XCTAssertTrue(workbench.contains("device.observedDevice(for:"),
            "ECID / 连接代次必须来自真实观察结果")
        XCTAssertTrue(workbench.contains("currentDevice: currentRestoreSuccessDevice"),
            "归属判定必须显式传入当前设备")
    }

    // MARK: - P2-2：两处重新扫描入口统一完整管线与三态配色

    func testBothRescanEntriesUseFullFirmwareRescanPipeline() throws {
        let source = try source(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        XCTAssertFalse(
            source.contains("onRescan: { restore.startFirmwareDiscovery() }"),
            "有设备列表的「重新扫描」不得停留在轻量发现管线")
        XCTAssertTrue(source.contains("private func runFirmwareRescan()"),
            "两处入口必须共享完整重扫动作")
        let action = try slice(
            source,
            from: "private func runFirmwareRescan()",
            to: "private var rescanFeedbackSummary")
        XCTAssertTrue(action.contains("await restore.rescanFirmwareLibrary()"),
            "完整管线必须是 rescanFirmwareLibrary()")
        let batch = try slice(
            source,
            from: "FirmwareLibraryBatchPanel(",
            to: "// R11.31.2（A3）")
        XCTAssertTrue(batch.contains("onRescan: { runFirmwareRescan() }"),
            "无设备面板入口必须走完整管线")
        let list = try slice(
            source,
            from: "return UI2FirmwareLibraryList(",
            to: ".onDrop(of: [UTType.fileURL]")
        XCTAssertTrue(list.contains("onRescan: { runFirmwareRescan() }"),
            "有设备列表入口必须走完整管线")
        // 扫描中转圈 + 禁用防重复：完整重扫期间扫描态必须传给列表入口。
        XCTAssertTrue(
            source.contains("isScanning: restore.isFirmwareDiscoveryActive")
                && source.contains("|| restore.isRescanning"),
            "完整重扫期间必须把扫描态传给列表入口")
    }

    func testRescanSeverityMapsSuccessFailureDeferred() {
        XCTAssertEqual(
            FirmwareRescanSeverity.resolve(
                summary: "扫描完成：可用 3 个固件，已清理 1 个失效条目"),
            .success)
        XCTAssertEqual(
            FirmwareRescanSeverity.resolve(summary: "重新扫描失败：权限不足"),
            .failure)
        XCTAssertEqual(
            FirmwareRescanSeverity.resolve(
                summary: "刷机进行中，重新扫描已延后。"),
            .deferred)
        XCTAssertNil(FirmwareRescanSeverity.resolve(summary: nil))
        XCTAssertNil(FirmwareRescanSeverity.resolve(summary: "   "))
        XCTAssertEqual(
            FirmwareRescanSeverity.resolve(
                outcome: .skippedForActiveRestore(
                    availableCount: 2,
                    summary: "刷机进行中，重新扫描已延后。")),
            .deferred)
        let failed = FirmwareRescanOutcome(
            availableCount: 1,
            cleanedMissingCount: 0,
            discoveredCandidateCount: 0,
            mountedVolumeCandidateCount: 0,
            summary: "重新扫描失败：磁盘错误",
            skippedForRestore: false)
        XCTAssertEqual(FirmwareRescanSeverity.resolve(outcome: failed), .failure)
        let success = FirmwareRescanOutcome(
            availableCount: 2,
            cleanedMissingCount: 1,
            discoveredCandidateCount: 4,
            mountedVolumeCandidateCount: 0,
            summary: "扫描完成：可用 2 个固件，已清理 1 个失效条目",
            skippedForRestore: false)
        XCTAssertEqual(FirmwareRescanSeverity.resolve(outcome: success), .success)
    }

    func testRescanSummaryPaletteKeepsFailureRedAndNeverGreen() {
        let visual = MRAVisualTokens.dark
        XCTAssertEqual(
            FirmwareRescanSummaryPalette.color(for: .success, visual: visual),
            visual.stateSuccess)
        XCTAssertEqual(
            FirmwareRescanSummaryPalette.color(for: .failure, visual: visual),
            visual.stateError)
        let failure = FirmwareRescanSummaryPalette.color(
            for: .failure, visual: visual)
        XCTAssertNotEqual(failure, visual.stateSuccess,
            "失败文案绝不染绿")
        let deferred = FirmwareRescanSummaryPalette.color(
            for: .deferred, visual: visual)
        XCTAssertNotEqual(deferred, visual.stateSuccess,
            "延后文案不得染绿")
        XCTAssertNotEqual(deferred, visual.stateError,
            "延后文案也不得染红")
        XCTAssertNotEqual(deferred, failure)
    }

    func testBothRescanSummarySitesUseSeverityPalette() throws {
        let source = try source(
            "Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift")
        let noDevice = try slice(
            source,
            from: "// R11.31.2（A3）",
            to: "请先将目标 Mac 置入 DFU 模式")
        XCTAssertTrue(noDevice.contains("rescanFeedbackSeverity"),
            "无设备面板必须用本地三态严重度着色")
        XCTAssertTrue(
            noDevice.contains("FirmwareRescanSummaryPalette.color("),
            "无设备面板摘要必须走三态配色")
        XCTAssertFalse(
            noDevice.contains(".foregroundStyle(visual.stateSuccess)"),
            "无设备面板摘要不得固定成功绿")
        let list = try slice(
            source,
            from: "private struct UI2FirmwareLibraryList: View",
            to: "private struct PrewarmProgressRing")
        XCTAssertTrue(
            list.contains("FirmwareRescanSummaryPalette.color("),
            "有设备列表摘要必须走同一三态配色")
        XCTAssertTrue(
            list.contains("ui2-prep-library-rescan-feedback"),
            "有设备列表必须展示重扫完成反馈")
    }
}
