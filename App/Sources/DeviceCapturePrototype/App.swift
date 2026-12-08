import SwiftUI
import AppKit

@main
struct DeviceCapturePrototypeApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @NSApplicationDelegateAdaptor(MRAApplicationDelegate.self) private var applicationDelegate
    @StateObject private var calibration: CalibrationStore
    @StateObject private var device: DeviceControlModel
    @StateObject private var logPreferences: LogWorkspacePreferences
    @StateObject private var rawPersistenceSettings: RestoreRawPersistenceSettings
    @StateObject private var capture: CaptureModel
    @StateObject private var restore: RestoreWorkspaceModel
    @StateObject private var firmwarePreferences: FirmwarePreferencesStore
    @StateObject private var previewSettings: LogPreviewSettings
    @StateObject private var helperEnvironment: HelperEnvironmentModel
    @StateObject private var firstRunSetup: FirstRunSetupCoordinator
    @StateObject private var calibrationTool: CalibrationToolLauncher
    @StateObject private var language = LanguageStore()
    @StateObject private var appearance = WorkbenchAppearancePreferences()
    /// R11.32A（A1-6）：真实排版字号阶梯（标准/偏大/大号），持久化 UserDefaults。
    @StateObject private var fontScale = WorkbenchFontScalePreference()

    private static var requestedDefaultWindowSize: CGSize {
        if let size = requestedFixtureWindowSize { return size }
        return CGSize(width: 1000, height: 720)
    }

    /// R11.32A5：仅截图夹具使用——显式解析 `MRA_UI_WINDOW_SIZE`。
    /// 生产路径不读取该变量（避免影响真实用户窗口默认尺寸）。
    static var requestedFixtureWindowSize: CGSize? {
        guard UIFixture.isActive,
              let raw = ProcessInfo.processInfo.environment["MRA_UI_WINDOW_SIZE"],
              !raw.isEmpty else { return nil }
        let parts = raw.lowercased().split(separator: "x")
        guard parts.count == 2,
              let width = Double(parts[0]),
              let height = Double(parts[1]) else { return nil }
        return CGSize(width: max(920, width), height: max(680, height))
    }

    /// R11.29：静默截图 harness 专用开关。设置后窗口出现时不再抢前台焦点；
    /// 只有截图脚本会设置它，生产启动从不设置，因此用户可见行为不变。
    private let silentCaptureNoActivation =
        ProcessInfo.processInfo.environment["MRA_UI_SILENT_CAPTURE"] == "1"

    init() {
        FirstLaunchAuthorizationWindowGuard.configureForLaunch()
        NSApplication.shared.setActivationPolicy(.regular)
        let env = ProcessInfo.processInfo.environment
        let fixtureRuntime = UIFixtureRuntimePolicy(environment: env)
        AppSupportLocations.configureProcessIsolationRoot(
            fixtureRuntime.applicationSupportRoot)
        let calibrationModel: CalibrationStore
        let deviceModel: DeviceControlModel
        if fixtureRuntime.isActive {
            let calibration = UIFixture.makeCalibrationStore()
            calibrationModel = calibration
            deviceModel = UIFixture.makeDevice(store: calibration)
        } else {
            let calibration = CalibrationStore()
            calibrationModel = calibration
            deviceModel = DeviceControlModel(calibration: calibration)
        }
        _calibration = StateObject(wrappedValue: calibrationModel)
        _device = StateObject(wrappedValue: deviceModel)
        // P1-6：退出时同步停止观察（coordinator / 在飞刷新），不等 deinit。
        MRAApplicationDelegate.registerDevice(deviceModel)

        let simulated = fixtureRuntime.usesSimulatedCapture
        let workspacePreferences = LogWorkspacePreferences()
        _logPreferences = StateObject(wrappedValue: workspacePreferences)
        let rawPersistence = RestoreRawPersistenceSettings()
        _rawPersistenceSettings = StateObject(
            wrappedValue: rawPersistence)
        let captureRoot: URL? =
            (
                fixtureRuntime.applicationSupportRoot != nil
                || AppSupportLocations.environmentOverride != nil
            )
            ? AppSupportLocations.sessionRoot()
            : nil
        let captureModel = CaptureModel(
            root: captureRoot,
            backendMode: simulated ? .simulated : .process,
            preferences: workspacePreferences,
            activateAutoMonitor: !UIFixture.isActive)
        _capture = StateObject(wrappedValue: captureModel)
        MRAApplicationDelegate.registerCapture(captureModel)
        let restoreFixtureActive = UIFixture.isRestoreRunning
        let fixtureRestoreEngineActive = UIFixture.isActive
        let firmwareLibrary = restoreFixtureActive
            ? UIFixture.makeFirmwareLibrary()
            // R11.31.3B（P1-2）：正式 App 必须走统一生产装配（10 MiB 门禁 +
            // 外置指纹缓存 loader），不得裸构造默认 0 阈值的 store。
            : FirmwareProductionAssembly.makeFirmwareLibrary()
        let firmwarePreferenceStore = FirmwarePreferencesStore()
        _firmwarePreferences = StateObject(
            wrappedValue: firmwarePreferenceStore)
        let restoreHistory = RestoreHistoryStore()
        let restoreModel = RestoreWorkspaceModel(
            capture: captureModel,
            engine: fixtureRestoreEngineActive
                ? UIFixture.makeRestoreEngine()
                : nil,
            observationHeartbeat: deviceModel.observationHeartbeat,
            portKeyResolver: { [weak deviceModel] device in
                deviceModel?.observedPortKey(for: device)
            },
            portDisplayNameResolver: { [weak deviceModel] key in
                guard let deviceModel,
                      let live = deviceModel.livePorts.first(where: { $0.id == key }) else {
                    return "端口未归属"
                }
                return deviceModel.label(for: live)
            },
            metadataReader: restoreFixtureActive
                ? UIFixture.readFirmwareMetadata
                : { try IPSWMetadataReader.read(url: $0) },
            cfgutilURL: fixtureRestoreEngineActive
                ? URL(fileURLWithPath: "/usr/bin/true")
                : nil,
            firmwareLibrary: firmwareLibrary,
            firmwarePreferences: firmwarePreferenceStore,
            historyStore: restoreHistory,
            rawPersistenceDefaultsProvider: {
                RestoreRawPersistenceDefaults(
                    autoSaveDefault:
                        rawPersistence.autoSaveRestoreRawLogs,
                    destinationDirectory:
                        UIFixture.isActive
                        ? (UIFixture.isolatedRawLogDirectory?.path
                            ?? "/__G4_RAW_UNSAFE__")
                        : workspacePreferences.rawLogDirectory,
                    autoMonitorEnabled:
                        workspacePreferences.autoMonitorEnabled,
                    spaceWarningThresholdBytes:
                        rawPersistence.spaceWarningThresholdBytes,
                    retentionPolicy:
                        "failures-\(rawPersistence.retentionDays)d-\(rawPersistence.retentionBytes)b/manual-delete")
            },
            stablePortKeyProvider: { target in
                let hostFingerprint = PortHistoryStore.fingerprint(
                    hostModel: calibrationModel.hostModel,
                    layout: calibrationModel.builtInLayout)
                return "\(hostFingerprint)|\(target.portKey ?? "unattributed")"
            },
            // 仅夹具模式注入隔离租约；正常启动保持 nil（= 共享权威租约）。
            processLease: UIFixture.isActive
                ? UIFixture.makeProcessLease()
                : nil,
            // 夹具下第二任务也必须使用夹具引擎，绝不能落到真实 cfgutil。
            secondaryEngineFactory: {
                UIFixture.isActive
                    ? UIFixture.makeRestoreEngine()
                    : CfgutilRestoreEngine()
            },
            // R11.31.20（B2）：冻结源唯一 —— 只从 stablePortKey 的 livePortID
            // 在 `deviceModel.livePorts` 中做唯一匹配，绝不读界面选中端口。
            portBindingResolver: { [weak deviceModel] stablePortKey in
                guard let deviceModel else { return nil }
                let livePortID = stablePortKey.split(separator: "|")
                    .last.map(String.init) ?? stablePortKey
                let matches = deviceModel.livePorts.filter {
                    $0.id == livePortID
                }
                guard matches.count == 1, let live = matches.first else {
                    return nil
                }
                return FrozenPortTriple(
                    controller: live.controller,
                    portNumber: live.portNumber,
                    rid: live.rid)
            },
            // R11.31.20（B2）：单次发送；夹具模式只记录、绝不触真实 Helper。
            rebootRequestSender: { [weak deviceModel] binding in
                if UIFixture.isActive {
                    UIFixture.recordAutoRebootRequest(binding)
                    return true
                }
                guard let deviceModel else { return false }
                return await deviceModel.performReboot(
                    controller: binding.controller,
                    portNumber: binding.portNumber,
                    rid: binding.rid,
                    expectedECID: binding.canonicalECID,
                    expectedLivePortID: binding.livePortID)
            },
            // 每次发送前重读偏好；夹具强制关闭。
            autoRebootPreferenceProvider: {
                if UIFixture.isActive { return false }
                return UserDefaults.standard.object(
                    forKey: T2AutoRebootPreference.key) as? Bool ?? false
            })
        _restore = StateObject(wrappedValue: restoreModel)
        MRAApplicationDelegate.registerRestore(restoreModel)
        // R11.31.20（B3）：外部恢复结束检测只读取以下**只读事实**，绝不发命令。
        captureModel.mraRestoreActiveProvider = { [weak restoreModel] in
            restoreModel?.isRestoreTaskActive ?? false
        }
        captureModel.deviceInDFUProvider = { [weak deviceModel] in
            deviceModel?.observedDevices.contains {
                $0.mode == .dfu || $0.mode == .recovery
            } ?? false
        }
        captureModel.configuratorRunningProvider = {
            NSWorkspace.shared.runningApplications.contains {
                $0.bundleIdentifier == "com.apple.configurator.ui"
            }
        }
        if !UIFixture.isActive {
            let archiveRoot = URL(
                fileURLWithPath:
                    workspacePreferences.rawLogDirectory,
                isDirectory: true)
            let stagingRoot = AppSupportLocations.directory()
                .appendingPathComponent(
                    "RestoreStaging",
                    isDirectory: true)
            Task {
                let recovery = RestoreLogRetentionManager(
                    localStagingRoot: stagingRoot)
                _ = try? await recovery
                    .recoverPublishedArchives(
                        destinationRoot: archiveRoot)
                _ = try? await RestoreLogRetentionStore.shared
                    .recoverPendingExports()
            }
        }
        _previewSettings = StateObject(wrappedValue: LogPreviewSettings())

        let helperModel: HelperEnvironmentModel
        let helperSimulate = fixtureRuntime.helperSimulation
        if helperSimulate == .notInstalled
            || helperSimulate == .currentHealthy {
            // Isolated destinations and a mock executor: never invoke the real
            // install/uninstall scripts, and never touch system Helper paths.
            let root = AppSupportLocations.directory().appendingPathComponent("simulated-helper", isDirectory: true)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let destinations = HelperDestinations(
                helper: root.appendingPathComponent("helper"),
                backend: root.appendingPathComponent("backend"),
                plist: root.appendingPathComponent("plist"),
                socket: root.appendingPathComponent("sock"),
                logDirectory: root.appendingPathComponent("logs", isDirectory: true),
                packageDirectory: root)
            let io = MockHelperEnvironmentIO()
            if helperSimulate == .currentHealthy {
                io.files[destinations.helper.path] = (
                    KnownHelperManifest.expectedCurrentHelperSHA256, "6NFD357KL3", "签名有效")
                io.files[destinations.backend.path] = (
                    KnownHelperManifest.expectedCurrentBackendSHA256, "6NFD357KL3", "签名有效")
                io.files[destinations.plist.path] = (
                    KnownHelperManifest.expectedCurrentPlistSHA256, nil, "N/A")
                io.launchctl = "pid = 1\nstate = running"
                io.socketIsListening = true
            }
            helperModel = HelperEnvironmentModel(
                destinations: destinations,
                io: io,
                executor: MockHelperCommandExecutor(),
                requireExecutor: true)
        } else {
            helperModel = HelperEnvironmentModel(
                destinations: .system,
                io: LiveHelperEnvironmentIO(),
                executor: ProcessHelperCommandExecutor(),
                requireExecutor: false)
        }
        helperModel.bindDeviceConnection(deviceModel)
        _helperEnvironment = StateObject(wrappedValue: helperModel)
        _firstRunSetup = StateObject(
            wrappedValue: FirstRunSetupCoordinator(
                dependencies: FirstRunSetupProduction.makeDependencies(
                    helper: helperModel)))
        _calibrationTool = StateObject(wrappedValue: CalibrationToolLauncher())
        // Let Launch Services activate the app for a normal user launch.
        // Forcing activation here can cover Gatekeeper's Privacy & Security
        // password prompt when an unnotarized build is opened for the first time.
    }

    var body: some Scene {
        Window("牛半仙Mac维修辅助工具", id: "main") {
            FirstRunRootGate(coordinator: firstRunSetup)
                .environmentObject(calibration)
                .environmentObject(device)
                .environmentObject(capture)
                .environmentObject(restore)
                .environmentObject(firmwarePreferences)
                .environmentObject(logPreferences)
                .environmentObject(rawPersistenceSettings)
                .environmentObject(previewSettings)
                .environmentObject(helperEnvironment)
                .environmentObject(calibrationTool)
                .environmentObject(language)
                .environmentObject(appearance)
                .environmentObject(fontScale)
                .environment(\.workbenchFontScale, fontScale.scale)
                .environment(\.locale, language.locale)
                .frame(minWidth: 920, minHeight: 648)
                .onAppear {
                    if !silentCaptureNoActivation {
                        NSApplication.shared.activate(ignoringOtherApps: true)
                    }
                    helperEnvironment.redetect()
                    calibrationTool.attachReload {
                        calibration.reloadAdoptedOverlayFromDisk()
                    }
                    DispatchQueue.main.async {
                        for window in NSApplication.shared.windows where window.sheetParent == nil {
                            window.minSize = NSSize(width: 920, height: 680)
                            window.title = language.appDisplayName
                            window.titleVisibility = .hidden
                        }
                    }
                    if UIFixture.isActive {
                        Task { @MainActor in
                            await UIFixture.prepare(
                                device: device,
                                capture: capture,
                                restore: restore)
                            // R11.32A5：截图夹具把窗口强制到指定内容尺寸，
                            // 避免 cfprefsd 恢复上一次真实窗口 frame 干扰窄窗验收。
                            if let size = Self.requestedFixtureWindowSize {
                                for window in NSApplication.shared.windows
                                where window.sheetParent == nil {
                                    window.setContentSize(size)
                                    window.center()
                                }
                            }
                        }
                    }
                }
                .onChange(of: language.resolvedCode) { _, _ in
                    for window in NSApplication.shared.windows where window.sheetParent == nil {
                        window.title = language.appDisplayName
                        window.titleVisibility = .hidden
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    capture.setDisplayTimerPaused(phase == .background)
                }
        }
        .defaultSize(
            width: Self.requestedDefaultWindowSize.width,
            height: Self.requestedDefaultWindowSize.height)
        // R11.32A（A1-6）：主窗口自由拉伸 = 真正的响应式布局。
        // 只约束最小内容尺寸；窗口放大时中间设备区/日志区自然扩展，
        // 左侧端口栏与顶部栏保持紧凑，控件绝不等比放大变形。
        .windowResizability(.contentMinSize)
    }
}
