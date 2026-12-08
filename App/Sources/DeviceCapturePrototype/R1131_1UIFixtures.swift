import Foundation

/// R11.31.1 Track A 截图夹具（只在 `MRA_UI_FIXTURE` 激活时生效）。
///
/// 所有数据只存在于本进程内存：
/// - 不写偏好设置 / Application Support；
/// - 不启动任务、不发送任何设备指令、不伪造任何持久化历史；
/// - 只在 `MRA_UI_FIXTURE_SCREEN` 精确匹配时返回合成展示数据。
@MainActor
final class R1131_1UIFixtures {
    static let shared = R1131_1UIFixtures()

    private init() {}

    /// 当前夹具屏幕名；未激活夹具时恒为 nil。
    static var activeScreen: String? {
        guard UIFixture.isActive else { return nil }
        let screen = ProcessInfo.processInfo.environment[
            "MRA_UI_FIXTURE_SCREEN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return screen?.isEmpty == false ? screen : nil
    }

    /// `quick-log-expanded`：让快捷卡的实时日志预览初始为展开态，
    /// 配合既有 `MRA_UI_FIXTURE=restore-running` 拍摄「展开实时日志」截图。
    var quickLogExpandedByDefault: Bool {
        guard UIFixture.isActive else { return false }
        return Self.activeScreen == "quick-log-expanded"
    }

    /// `quick-log-expanded`：夹具 Restore 引擎不产生中文流水，这里提供 8 行
    /// 进程内合成预览，仅用于验证「展开实时日志不改变左列布局」。
    func quickLogExpandedPreviewLines()
        -> [(timestamp: String, text: String, isFault: Bool)]? {
        guard quickLogExpandedByDefault else { return nil }
        let lines: [(String, String)] = [
            ("00:00:03", "设备已进入恢复模式（Recovery）"),
            ("00:00:11", "正在请求 Apple TSS 签名"),
            ("00:00:19", "已收到 Apple TSS 签名响应"),
            ("00:00:27", "DFU 引导传输 42%"),
            ("00:01:05", "正在写入系统镜像（ASR 58%）"),
            ("00:02:10", "正在写入固件与配置系统卷（76%）"),
            ("00:03:02", "正在封印系统卷"),
            ("00:03:48", "已检测到设备启动（BootedOS）"),
        ]
        return lines.map { (timestamp: $0.0, text: $0.1, isFault: false) }
    }

    private var quickSuccessInstalled = false

    /// 由 `MinimalWorkbenchView.onAppear` 的 UIFixture 分支调用。
    func installQuickSuccess() {
        guard UIFixture.isActive else { return }
        guard Self.activeScreen == "quick-success" else { return }
        quickSuccessInstalled = true
    }

    /// 进程内合成的成功终态展示数据；端口键按调用时的选中端口生成，
    /// 因此不依赖夹具注入与端口选择的先后顺序。仅 `quick-success` 屏幕有效。
    func quickSuccessTask(selectedPortKey: String) -> RestoreTaskSnapshot? {
        guard UIFixture.isActive,
              Self.activeScreen == "quick-success",
              quickSuccessInstalled else { return nil }
        let portKey = selectedPortKey.trimmingCharacters(
            in: .whitespacesAndNewlines)
        return Self.makeQuickSuccessTask(
            portKey: portKey.isEmpty ? "AppleHPMDevice:2:1" : portKey)
    }

    /// 合成一条 `outcome == .success` 的终态快照，用于 A2 横幅与 A3 左栏
    /// 接管行的展示验证。字段全部来自进程内常量，不读取真实设备/历史。
    static func makeQuickSuccessTask(
        portKey: String,
        modelIdentifier: String = "Mac16,8"
    ) -> RestoreTaskSnapshot {
        let now = Date()
        let start = now.addingTimeInterval(-452)
        let launched = start.addingTimeInterval(2)
        let exited = now.addingTimeInterval(-6)
        let uptimeBase = ProcessInfo.processInfo.systemUptime - 500
        let confirmedPoint = RestoreLifecycleClock.now(
            wallTime: start, systemUptime: uptimeBase)
        var lifecycle = RestoreLifecycleTimes(userConfirmed: confirmedPoint)
        lifecycle.processLaunched = RestoreLifecycleClock.now(
            wallTime: launched, systemUptime: uptimeBase + 2)
        lifecycle.processExited = RestoreLifecycleClock.now(
            wallTime: exited, systemUptime: uptimeBase + 446)
        lifecycle.outcomeConfirmed = RestoreLifecycleClock.now(
            wallTime: now.addingTimeInterval(-5),
            systemUptime: uptimeBase + 447)
        let target = RestoreTarget(
            ecid: 0x0000000000000001,
            canonicalHex: "0000000000000001",
            productType: modelIdentifier,
            deviceClass: "j614sap",
            boardID: 0x04,
            chipID: 0x6040,
            locationID: "01100000",
            connectionGeneration: 1,
            portKey: portKey,
            portDisplayName: "左侧下方",
            mode: .dfu,
            displayName: modelIdentifier,
            machineIdentifier: modelIdentifier,
            identityProvenance: .liveConfirmed)
        let metadata = IPSWMetadata(
            productTypes: [modelIdentifier],
            identities: [IPSWBuildIdentity(
                deviceClass: "j614sap", boardID: 0x04, chipID: 0x6040)],
            productVersion: "26.1",
            productBuild: "25B78")
        var snapshot = RestoreTaskSnapshot(
            id: UUID(), attemptID: UUID(),
            target: target,
            ipswURL: URL(fileURLWithPath:
                "/tmp/MRA_FIXTURE_UniversalMac_26.1_25B78_Restore.ipsw"),
            ipswIdentity: nil, firmwareLibraryEntryID: nil,
            buildManifestSHA256: "", wholeFileSHA256: nil,
            rawOutputDirectory: nil, metadata: metadata,
            compatibility: HardwareCompatibility(
                status: .compatible, message: "夹具合成：机型与固件匹配"),
            rlmStatus: .recordingReused,
            rlmOwnership: .restoreOwned,
            rlmFinalizedAt: nil, rlmDrainDurationSeconds: nil,
            rlmRawLogURL: nil,
            rawPersistencePolicy: RestoreRawPersistencePolicy(
                autoSaveDefault: false, saveThisRun: false,
                destinationDirectory: "", autoMonitorEnabled: false,
                spaceWarningThresholdBytes: nil, retentionPolicy: "manual"),
            rawEvidenceStatus: .notRequested,
            lifecycle: lifecycle,
            attemptStage: .completed,
            userConfirmedAt: start,
            phase: .terminal,
            outcome: .success,
            stepText: "恢复完成（夹具合成终态）")
        snapshot.processStartedAt = launched
        snapshot.restoreActivityObservedAt = launched.addingTimeInterval(1)
        snapshot.finishedAt = exited
        return snapshot
    }
}
