import Foundation
import XCTest
@testable import DeviceCapturePrototype

/// R11.32A3 Track 2（UI / 打包）行为回归。
///
/// 覆盖：
/// - 观察三态（尚未观察 / 实时 / 观察受阻）由**同一份**投影同时驱动
///   英雄卡徽章、身份「模式」字段与左栏 pill；
/// - 观察失败时旧 DFU 只能以「上次观测 + 时间」展示，且绝不作为当前设备；
/// - 快捷卡固件绑定只认本口目标 + 本口固件草稿，确认文案只消费冻结内容；
/// - 清理页后台扫描代次（旧扫描不得覆盖删除后的新结果）；
/// - 安装说明文本与 DMG 自检逻辑保持完整。
final class R11_32A3Track2Tests: XCTestCase {

    private let baseWallTime = Date(timeIntervalSince1970: 1_770_000_000)

    // MARK: - 夹具

    private func temporaryDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "R1132A3-\(label)-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeTarget(
        portKey: String? = "port-a",
        ecid: String = "0000000000000001"
    ) -> RestoreTarget {
        RestoreTarget(
            ecid: 1, canonicalHex: ecid,
            productType: "Mac16,8", deviceClass: "j614sap",
            boardID: 4, chipID: 0x6040, locationID: "01100000",
            connectionGeneration: 1, portKey: portKey,
            portDisplayName: "左侧下方", mode: .dfu,
            displayName: "Mac16,8")
    }

    private func makeDFU(
        ecid: String = "0000000000000001",
        locationID: String = "00100000"
    ) -> ObservedDevice {
        ObservedDevice(
            id: "dev-" + ecid,
            ecid: ecid,
            mode: .dfu,
            locationID: locationID,
            product: "Apple Mobile Device (DFU Mode)",
            serial: "ECID:" + ecid)
    }

    private func makeRetainedCard(
        _ device: ObservedDevice,
        lastSeen: Date
    ) -> ObservedDeviceCard {
        ObservedDeviceCard(
            id: device.id,
            device: device,
            portKey: "port-a",
            portLabel: "左侧下方",
            lastSeen: lastSeen,
            isConnected: true)
    }

    private func makeConfirmationContent() -> RestoreStartConfirmationContent {
        let firmware = URL(
            fileURLWithPath:
                "/tmp/UniversalMac_26.1_25B78_Restore.ipsw")
        return RestoreStartConfirmationContent(
            targetID: "target-a",
            operation: .restore,
            target: makeTarget(),
            firmwareURL: firmware,
            firmwareFileName: firmware.lastPathComponent,
            firmwareVersionText: "26.1 (25B78)",
            canonicalECID: "0000000000000001",
            chipIDText: "0x8012",
            boardIDText: "0x0C",
            portKey: "port-a",
            portDisplayName: "左侧下方",
            compatibility: HardwareCompatibility(
                status: .unverified, message: "需要人工确认"),
            confirmationWarning: "固件尚未验证，请确认目标唯一。",
            title: "开始此设备的 Restore？",
            confirmButtonTitle: "确认开始 Restore",
            message: "目标：Mac16,8 (左侧下方) · 确认后只启动一次任务。",
            autoRebootNotice: "本次完成后将自动发送重启请求")
    }

    private func makeLibraryEntry(_ name: String) -> FirmwareLibraryEntry {
        FirmwareLibraryEntry(
            id: UUID(),
            url: URL(fileURLWithPath: "/tmp/" + name),
            state: .available,
            addedAt: baseWallTime,
            lastSeenAt: baseWallTime,
            fileIdentity: nil,
            metadata: nil,
            validity: .valid,
            errorMessage: nil,
            wholeFileSHA256: nil,
            duplicateEntryIDs: [])
    }

    private func makeLivePort(
        location: String = "00100000",
        controller: String = "1000005fe",
        portNumber: Int = 1,
        rid: Int = 0
    ) -> LiveHostPort {
        LiveHostPort(
            controller: controller,
            portNumber: portNumber,
            rid: rid,
            link: HostPortLink(
                portLocation: location,
                parentPortTypeDescription: "USB-C"))
    }

    private func makeCalibrationRow(location: String) -> PortCalibrationEntry {
        PortCalibrationEntry(
            physicalPort: "left1",
            location: location,
            label: "左侧上方",
            rid: "0",
            side: "左侧",
            controller: nil,
            portNumber: 1,
            isEnabled: true,
            origin: .userPersisted)
    }

    @MainActor
    private func makeDeviceModel(
        live: LiveHostPort,
        row: PortCalibrationEntry
    ) -> DeviceControlModel {
        let document = CalibrationDocument(
            models: [], ports: [row], selectedPort: row.physicalPort)
        let store = CalibrationStore(
            testingDocument: document,
            hostModel: "MacBookPro18,2",
            builtInLayout: nil)
        return DeviceControlModel(
            calibration: store,
            livePorts: [live],
            startLiveWork: false)
    }

    // MARK: - 1. 观察三态：同一份投影驱动三处 UI

    func testNotStartedIgnoresStaleObservationAndNeverClaimsConnected() {
        // 即使手里有上次的 DFU 卡，尚未观察时也只能说「尚未观察」。
        let stale = makeDFU()
        let presentation = DeviceObservationPresentation.make(
            availability: .notStarted,
            observed: stale,
            retained: makeRetainedCard(
                stale, lastSeen: baseWallTime))

        XCTAssertEqual(presentation.badgeText, "尚未观察")
        XCTAssertEqual(presentation.modeFieldText, "尚未观察")
        XCTAssertEqual(presentation.railPillText, "尚未观察")
        XCTAssertFalse(presentation.isLive)
        XCTAssertNil(presentation.currentMode)
    }

    func testLiveObservationKeepsExistingModeText() {
        let presentation = DeviceObservationPresentation.make(
            availability: .live,
            observed: makeDFU(),
            retained: nil)

        XCTAssertTrue(presentation.isLive)
        XCTAssertEqual(presentation.badgeText, "DFU 模式")
        // 身份「模式」字段继续消费 `ObservedModeDisplay.modeFieldText`。
        XCTAssertEqual(
            presentation.modeFieldText,
            ObservedModeDisplay.dfu.modeFieldText)
        XCTAssertEqual(presentation.railPillText, "DFU · 就绪")
    }

    func testFailedObservationLabelsOldDFUWithTimeAndDisablesControl() {
        let retainedAt = baseWallTime.addingTimeInterval(65)
        let presentation = DeviceObservationPresentation.make(
            availability: .failed("timeout"),
            observed: nil,
            retained: makeRetainedCard(makeDFU(), lastSeen: retainedAt))

        XCTAssertFalse(presentation.isLive, "观察受阻绝不允许启用设备控制")
        XCTAssertEqual(presentation.badgeText, "观察受阻 · 待确认")
        XCTAssertNil(presentation.currentMode)
        XCTAssertEqual(presentation.retainedMode, .dfu)
        XCTAssertEqual(presentation.retainedAt, retainedAt)

        let clock = DeviceObservationPresentation.clockText(retainedAt)
        XCTAssertTrue(presentation.modeFieldText.hasPrefix("上次观测 "))
        XCTAssertTrue(presentation.modeFieldText.contains(clock))
        XCTAssertTrue(presentation.modeFieldText.contains("DFU"))
        XCTAssertEqual(presentation.railPillText, presentation.modeFieldText)
        XCTAssertTrue(presentation.helpText.contains("仅作历史"))
        XCTAssertTrue(presentation.helpText.contains("不认定拔出"))
    }

    func testFailedObservationWithoutRetainedValueStaysExplicit() {
        let presentation = DeviceObservationPresentation.make(
            availability: .failed("timeout"),
            observed: makeDFU(),   // 失败态一律忽略“当前”设备入参
            retained: nil)

        XCTAssertEqual(presentation.badgeText, "观察受阻 · 待确认")
        XCTAssertEqual(presentation.modeFieldText, "观察受阻 · 待确认")
        XCTAssertEqual(presentation.railPillText, "观察受阻 · 待确认")
        XCTAssertFalse(presentation.isLive)
    }

    func testRailPillConsumesTheSameObservationSourceAsBadge() {
        let retainedAt = baseWallTime
        let presentation = DeviceObservationPresentation.make(
            availability: .failed("timeout"),
            observed: nil,
            retained: makeRetainedCard(makeDFU(), lastSeen: retainedAt))

        let pill = PortRailMicroStatus.label(
            portKey: "port-a",
            target: makeTarget(),
            observation: presentation,
            primary: nil,
            secondary: nil)
        XCTAssertEqual(pill, presentation.railPillText)
        XCTAssertEqual(pill, presentation.modeFieldText)
        XCTAssertNotEqual(pill, "DFU · 就绪",
                          "观察受阻时绝不能显示「DFU · 就绪」")
    }

    @MainActor
    func testModelNeverExposesFailedObservationAsCurrentDevice() {
        let live = makeLivePort()
        let row = makeCalibrationRow(location: "00100000")
        let model = makeDeviceModel(live: live, row: row)

        model.applyObservationResult(.success([makeDFU()]), now: Date())
        let liveState = model.observationPresentation(for: live)
        XCTAssertTrue(liveState.isLive)
        XCTAssertEqual(liveState.badgeText, "DFU 模式")
        XCTAssertNotNil(model.observedDevice(for: live))

        // 观察失败（防抖后）→ 当前设备必须为 nil，旧值只能历史展示。
        model.applyObservationResult(.failed("timeout"), now: Date())
        model.applyObservationResult(.failed("timeout"), now: Date())
        XCTAssertNil(
            model.observedDevice(for: live),
            "观察受阻时绝不能让旧 DFU 冒充当前设备并启用控制")

        let failed = model.observationPresentation(for: live)
        XCTAssertFalse(failed.isLive)
        XCTAssertEqual(failed.badgeText, "观察受阻 · 待确认")
        XCTAssertTrue(failed.modeFieldText.hasPrefix("上次观测 "))
    }

    // MARK: - 2. 快捷卡：只认冻结目标 + 固件草稿

    func testQuickCardFirmwareBindingNeverFallsBackWithoutTargetOrDraft() {
        let target = makeTarget()
        let draft = makeLibraryEntry("draft.ipsw")
        let decoy = makeLibraryEntry("another-port.ipsw")

        // 本口目标 + 本口草稿 → 只返回草稿对应项（与列表顺序无关）。
        XCTAssertEqual(
            PortQuickRestoreFirmwareBinding.entry(
                target: target,
                draftIPSWURL: draft.url,
                entries: [decoy, draft])?.url,
            draft.url)

        // 没有目标：即使草稿 URL 存在，也绝不返回任何全局兜底固件。
        XCTAssertNil(
            PortQuickRestoreFirmwareBinding.entry(
                target: nil,
                draftIPSWURL: draft.url,
                entries: [decoy, draft]))

        // 没有本口草稿：绝不拿列表第一项/全局固件冒充已选。
        XCTAssertNil(
            PortQuickRestoreFirmwareBinding.entry(
                target: target,
                draftIPSWURL: nil,
                entries: [decoy, draft]))
    }

    func testQuickConfirmationConsumesFrozenContentOnly() {
        let content = makeConfirmationContent()
        let message = QuickRestoreConfirmationPresentation.message(for: content)

        XCTAssertEqual(
            QuickRestoreConfirmationPresentation.title(
                for: content, fallbackOperation: .revive),
            content.title)
        XCTAssertEqual(
            QuickRestoreConfirmationPresentation.confirmButtonTitle(
                for: content, fallbackOperation: .revive),
            content.confirmButtonTitle)

        XCTAssertTrue(message.contains(content.message))
        XCTAssertTrue(message.contains("ECID " + content.canonicalECID))
        XCTAssertTrue(message.contains("CPID " + content.chipIDText))
        XCTAssertTrue(message.contains("BDID " + content.boardIDText))
        XCTAssertTrue(message.contains(content.firmwareFileName))
        XCTAssertTrue(message.contains(content.confirmationWarning))
        XCTAssertTrue(message.contains("自动发送重启请求"))
    }

    func testQuickCardWiringNoLongerReadsGlobalTargetOrFirmware() throws {
        // 纯接线守卫：行为已由上面的绑定/文案测试覆盖；这里只确认快捷卡源码
        // 不再出现全局兜底读取，避免回归。
        let card = try makeSourceText(
            "App/Sources/DeviceCapturePrototype/PortQuickRestoreCard.swift")
        XCTAssertFalse(card.contains("= restore.firmwareURL"))
        XCTAssertFalse(card.contains("?? restore.firmwareURL"))
        XCTAssertFalse(card.contains("await restore.loadFirmware("))
        XCTAssertFalse(card.contains("?? restore.selectedTarget"))
        XCTAssertTrue(card.contains("restore.exportRawArchiveAsync("))
    }

    func testQuickConfirmationNilContentRevokesInsteadOfUsingGlobals() {
        XCTAssertEqual(
            QuickRestoreConfirmationPresentation.message(for: nil),
            QuickRestoreConfirmationPresentation.invalidText)
        XCTAssertEqual(
            QuickRestoreConfirmationPresentation.title(
                for: nil, fallbackOperation: .revive),
            "开始 Revive（唤醒，保资料）？")
        XCTAssertEqual(
            QuickRestoreConfirmationPresentation.confirmButtonTitle(
                for: nil, fallbackOperation: .restore),
            "确认开始 Restore")
    }

    // MARK: - 3. 清理页：后台扫描与代次

    func testScanGenerationRejectsStaleAndDeletingResults() {
        let current = RestoreCacheCleanupScanScheduler.nextGeneration(7)
        XCTAssertEqual(current, 8)

        XCTAssertTrue(
            RestoreCacheCleanupScanScheduler.shouldApply(
                scanGeneration: 8,
                currentGeneration: 8,
                isDeleting: false),
            "代次一致且未删除 → 应用")
        XCTAssertFalse(
            RestoreCacheCleanupScanScheduler.shouldApply(
                scanGeneration: 7,
                currentGeneration: 8,
                isDeleting: false),
            "旧扫描绝不能覆盖新结果")
        XCTAssertFalse(
            RestoreCacheCleanupScanScheduler.shouldApply(
                scanGeneration: 8,
                currentGeneration: 8,
                isDeleting: true),
            "删除开始后必须作废在途扫描")
        XCTAssertFalse(
            RestoreCacheCleanupScanScheduler.shouldApply(
                scanGeneration: 8,
                currentGeneration: 8,
                isDeleting: false,
                isCancelled: true),
            "页面销毁/任务取消后不得写回")
    }

    func testCleanupViewWiresBackgroundScanAndGenerationGuard() throws {
        let view = try makeSourceText(
            "App/Sources/DeviceCapturePrototype/RestoreCacheCleanupView.swift")
        XCTAssertTrue(view.contains("cleaner.scanInBackground()"))
        XCTAssertTrue(view.contains(
            "RestoreCacheCleanupScanScheduler.shouldApply("))
        XCTAssertTrue(view.contains("scanGeneration"))
        // 旧同步入口不得再出现在列表扫描路径。
        XCTAssertFalse(view.contains("let base = cleaner.scan()"))
        XCTAssertFalse(view.contains("let rescanned = cleaner.scan()"))
    }

    @MainActor
    func testCleanerScanInBackgroundReturnsStructuralResult() async throws {
        let parentURL = try temporaryDirectory("scan")
        defer { try? FileManager.default.removeItem(at: parentURL) }

        let residual = parentURL.appendingPathComponent(
            "restore_bundle_R1132A3_\(UUID().uuidString)",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: residual,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let payload = residual.appendingPathComponent("payload.bin")
        try Data(repeating: 0x5A, count: 128).write(to: payload)
        // 冷却期外，才能成为可删除候选。
        let old = Date().addingTimeInterval(-3_600)
        try FileManager.default.setAttributes(
            [.modificationDate: old], ofItemAtPath: payload.path)
        try FileManager.default.setAttributes(
            [.modificationDate: old], ofItemAtPath: residual.path)

        let environment = RestoreBundleCleaner.Environment(
            parents: [
                RestoreBundleParent(
                    id: .userTemporaryDirectory, url: parentURL),
            ],
            now: { Date() },
            currentUID: { UInt32(getuid()) },
            processNames: { [] },
            operation: { nil },
            parentAccess: { _ in .directory },
            fullDiskAccess: { .notRequired },
            removeTree: { _, _, _ in 0 },
            protectedRoots: [],
            temporaryItemsURL: {
                $0.appendingPathComponent("TemporaryItems")
            },
            restoreGate: { .clear },
            beginDeletionExclusion: { .acquired },
            endDeletionExclusion: {},
            measureDirectory: {
                RestoreBundlePOSIX.estimateDirectorySize(at: $0)
            })
        let cleaner = RestoreBundleCleaner(environment: environment)

        // 后台结构扫描 API 可直接从 @MainActor 等待，结果仍是完整值快照。
        let scan: RestoreBundleScanResult = await cleaner.scanInBackground()
        XCTAssertEqual(scan.parents.count, 1)
        XCTAssertEqual(
            scan.parents.first?.status,
            RestoreBundleParentScanStatus.scanned)
        XCTAssertEqual(scan.candidates.count, 1)
        XCTAssertEqual(
            scan.candidates.first?.url.lastPathComponent,
            residual.lastPathComponent)
    }

    // MARK: - 4. RSD 守卫推定完成披露

    func testRsdGuardInferredDisclosureUsesCanonicalCopy() {
        XCTAssertEqual(
            RestoreConfirmationSource.rsdGuardInferred.maintenanceDisclosure,
            "RestoreOS 阶段成功；已结束主机等待，设备终态待确认")
        XCTAssertNil(RestoreConfirmationSource.helperConfirmed
            .maintenanceDisclosure)
        XCTAssertNil(RestoreConfirmationSource.unrecordedLegacy
            .maintenanceDisclosure)
        XCTAssertFalse(
            RestoreConfirmationSource.rsdGuardInferred.isConfirmedSource,
            "守卫推定完成不得混入「已确认成功」统计")
    }

    // MARK: - 5. 安装说明文本（渲染不可用，做纯文本契约断言）

    func testInstallNotesContainPeerCandidateAndSafetyContracts() throws {
        let script = try makeDMGScriptText()

        for expected in [
            "R11.32A8",
            "小范围同行测试候选版",
            "未经过 Apple 公证",
            "Apple Silicon",
            "macOS 15.0",
            "macOS 15.7",
            "cfgutil",
            "拖入",
            "右键",
            "仍要打开",
            "无法验证开发者",
            "文件已损坏",
            "SHA-256",
            "安装并授权",
            "LaunchDaemon",
            "96%",
            "真实重启",
        ] {
            XCTAssertTrue(
                script.contains(expected),
                "安装说明缺少契约文本：\(expected)")
        }

        // 合同要求删除默认递归 xattr 命令，仅保留官方右键打开流程。
        XCTAssertFalse(script.contains("xattr -dr"))
        // DMG 自检逻辑必须保持完整。
        XCTAssertTrue(script.contains("SELF_CHECK=ALL_PASS"))
        XCTAssertTrue(script.contains("PAYLOAD_RELATIVE_PATHS"))
        XCTAssertTrue(script.contains("SHA256SUMS.txt"))
    }

    private func makeDMGScriptText() throws -> String {
        try makeSourceText("scripts/make_dmg.sh")
    }

    /// 从测试文件位置解析仓库根，再读取指定源码/脚本。
    private func makeSourceText(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // DeviceCapturePrototypeTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // App
            .deletingLastPathComponent()   // repo root
        let url = root.appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }
}
