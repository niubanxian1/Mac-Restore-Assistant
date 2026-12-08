import SwiftUI
import UniformTypeIdentifiers
import AppKit

/// 真实环境实现：把 App 既有的设备观测、刷机任务模型与互斥接到深度会话协调器。
@MainActor
final class AppDeepRestoreEnvironment: DeepRestoreSessionEnvironment {
    let helperURL: URL
    let sessionRoot: URL
    let runner: DeepRestoreHelperExecuting
    let lease: RestoreProcessLease
    private let devicesProvider: () -> [DeepRestoreDeviceIdentity]
    private let busyProvider: () -> Bool
    private let wholeSHAProvider: (URL) -> String?

    init(
        helperURL: URL = AppDeepRestoreEnvironment.bundledHelperURL(),
        sessionRoot: URL = AppDeepRestoreEnvironment.defaultSessionRoot(),
        runner: DeepRestoreHelperExecuting = DeepRestoreHelperRunner(),
        lease: RestoreProcessLease = .shared,
        devicesProvider: @escaping () -> [DeepRestoreDeviceIdentity],
        busyProvider: @escaping () -> Bool,
        wholeSHAProvider: @escaping (URL) -> String? = { _ in nil }
    ) {
        self.helperURL = helperURL
        self.sessionRoot = sessionRoot
        self.runner = runner
        self.lease = lease
        self.devicesProvider = devicesProvider
        self.busyProvider = busyProvider
        self.wholeSHAProvider = wholeSHAProvider
    }

    /// 子进程嵌入在 App Bundle 的标准嵌套代码位置 `Contents/Frameworks/`
    /// （独立签名、独立进程），不在 MRA 主进程内 dlopen。
    /// 说明：任务书举例的 `Contents/Helpers/` 在本机 macOS 上会让整个 Bundle
    /// 无法签名（codesign 报 detritus），`Contents/MacOS/` 同样被拒；只有标准
    /// 嵌套代码位置能同时满足独立签名与 --deep --strict 验证。
    nonisolated static func bundledHelperURL() -> URL {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents")
            .appendingPathComponent("Frameworks")
            .appendingPathComponent("mra-deep-restore-helper")
    }

    nonisolated static func defaultSessionRoot() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("MRA", isDirectory: true)
            .appendingPathComponent("DeepRestore", isDirectory: true)
    }

    func currentDevices() -> [DeepRestoreDeviceIdentity] {
        devicesProvider()
    }

    func externalRestoreBusy() -> Bool {
        busyProvider()
    }

    func isHelperProcessAlive(_ pid: Int32) -> Bool {
        DeepRestoreOrphanGuard.defaultIsAlive(pid)
    }

    func wholeFileSHA256(for url: URL) -> String? {
        wholeSHAProvider(url)
    }

    func isUsableIPSW(_ url: URL) -> Bool {
        AppDeepRestoreEnvironment.isUsableIPSWFile(url)
    }

    /// R11.31.20b（P1-6）：深度诊断平台硬过滤用的固件元数据。
    ///
    /// 只在后台调用（`scheduleFirmwareIdentityPreload` 的 detached 任务）：
    /// BuildManifest 解析是文件 I/O，绝不能放在主线程。
    nonisolated func firmwareMetadata(for url: URL) -> IPSWMetadata? {
        (try? IPSWMetadataReader.read(url: url))?.metadata
    }

    /// 静态版本：供界面在尚未构造环境对象时过滤固件库。
    nonisolated static func isUsableIPSWFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              url.pathExtension.lowercased() == "ipsw" else { return false }
        var fileStat = stat()
        guard lstat(url.path, &fileStat) == 0,
              (fileStat.st_mode & S_IFMT) == S_IFREG,
              fileStat.st_size > 0 else { return false }
        return true
    }
}

/// R11.32A6（Track 3）：深度诊断日志双模式预览的显示投影。
///
/// 「中文简略」与「原始原文」只切换**内存快照**的渲染方式；导出始终沿用既有
/// raw / derived / brief 三条链路，切换预览不改变任何导出内容。
enum DeepRestoreLogPreviewMode: String, CaseIterable, Identifiable {
    case chinese
    case raw

    var id: String { rawValue }

    /// 源文案键（由 L10n.t 负责四语翻译）。
    var title: String { self == .chinese ? "中文简略" : "原始原文" }

    /// 默认中文简略（合同要求）。
    static let defaultMode: DeepRestoreLogPreviewMode = .chinese
}

/// 深度诊断 Restore 面板。
///
/// 这是本版**唯一**的深度模式入口，只开放抹盘 Restore；Revive 不暴露。
struct DeepRestoreSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var device: DeviceControlModel
    @ObservedObject private var restore: RestoreWorkspaceModel
    let onOpenPortCalibration: () -> Void
    let inline: Bool
    @ObservedObject private var model: DeepRestoreSessionModel
    /// R11.31.20（C5-UI）：基准对照入口。列表与差分只从内存/异步刷新读取。
    @ObservedObject private var goldenBaselines = GoldenBaselineStore.shared
    /// R11.32A5（Track 2）：Track 1 的 USB 协商速率/可用高速快照。只读消费，
    /// 不在视图层创建监听器或做 IOKit 查询。
    @ObservedObject private var usbLinkSpeedCenter = USBLinkSpeedCenter.shared
    @StateObject private var baselineWorkspace = GoldenBaselineWorkspaceModel()
    @State private var showBaselineComparison = false
    @State private var showImporter = false
    @State private var showEraseConfirm = false
    @State private var showForceAbortConfirm = false
    /// R11.32A6（Track 3）：诊断日志「中文简略 ｜ 原始原文」切换，默认中文简略。
    @State private var logPreviewMode: DeepRestoreLogPreviewMode = .defaultMode
    @State private var exportFeedback = ""
    @State private var exportedPath = ""
    /// 是否已尝试从「固件与恢复」主界面继承当前固件（只继承一次）。
    @State private var didPrefillFirmware = false
    /// R11.32A4（Track 3 / GPT #10）：本地固件库「可用条目」的后台预计算快照。
    /// body 渲染期只读该快照，绝不在主线程逐条 `lstat`（isUsableIPSWFile）。
    @State private var usableLibraryEntries: [FirmwareLibraryEntry] = []
    /// 快照代次守卫：只有最新一次后台计算才能发布。
    @State private var usableLibraryGeneration: UInt64 = 0

    init(model: DeepRestoreSessionModel,
         device: DeviceControlModel,
         restore: RestoreWorkspaceModel,
         onOpenPortCalibration: @escaping () -> Void = {},
         inline: Bool = false) {
        self.model = model
        self.device = device
        self.restore = restore
        self.onOpenPortCalibration = onOpenPortCalibration
        self.inline = inline
    }

    static func bridge(_ observed: ObservedDevice) -> DeepRestoreDeviceIdentity? {
        guard observed.mode == .dfu || observed.mode == .recovery else { return nil }
        let canonical = observed.ecid.flatMap { ECIDIdentity(hex: $0)?.canonicalHex } ?? ""
        let cpid = observed.chipID.flatMap { UInt32(exactly: $0) } ?? 0
        let bdid = observed.boardID.flatMap { UInt32(exactly: $0) } ?? 0
        return DeepRestoreDeviceIdentity(
            ecidCanonicalHex: canonical,
            cpid: cpid,
            bdid: bdid,
            mode: observed.mode,
            modelIdentifier: observed.modelIdentifier)
    }

    private var ipswType: UTType {
        UTType(filenameExtension: "ipsw") ?? .data
    }

    var body: some View {
        Group {
            if inline {
                ScrollView {
                    content
                }
                .scrollIndicators(.visible)
            } else {
                content
            }
        }
        .padding(inline ? 10 : 16)
        .frame(minWidth: inline ? nil : 620,
               minHeight: inline ? 0 : 560,
               alignment: .topLeading)
        .task {
            // 打开弹窗即继承主界面已选中的有效 IPSW（用户要求：不用再选一次）。
            if !didPrefillFirmware {
                didPrefillFirmware = true
                if model.firmwareURL == nil, let inherited = restore.firmwareURL {
                    model.firmwareURL = inherited
                    model.refreshPreflight()
                }
            }
            // 只读轮询：让拓扑变化立即使确认失效。
            // R11.32A4（Track 3 / Track 2 协作）：`refreshPreflight()` /
            // `refreshLiveTelemetry()` 保持同步签名（Track 2 内部改为「合并
            // 在飞 + 后台执行 + 主线程发布」，调用立即返回），因此本循环
            // 每秒调用不会在主线程读盘/读日志；本文件不引用任何新增符号。
            while !Task.isCancelled {
                model.refreshPreflight()
                model.refreshLiveTelemetry()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .confirmationDialog(
            model.operation == .revive
                ? L10n.t("确认保资料深度诊断（Revive）")
                : L10n.t("确认对当前这一个目标抹盘执行？"),
            isPresented: $showEraseConfirm
        ) {
            if model.operation == .revive {
                Button(L10n.t("开始保资料深度诊断（Revive）")) {
                    if !model.consumeFrozenConfirmationAndStart() {
                        exportFeedback = L10n.t("目标已变化，确认失效，请重新核对后再试。")
                    }
                }
            } else {
                Button(L10n.t("抹盘并开始诊断"), role: .destructive) {
                    if !model.consumeFrozenConfirmationAndStart() {
                        exportFeedback = L10n.t("目标已变化，确认失效，请重新核对后再试。")
                    }
                }
            }
            Button(L10n.t("取消"), role: .cancel) {
                model.disarmSecondConfirmation()
            }
        } message: {
            Text((model.frozenTokenSummary.map { $0 + "\n" } ?? "") + (model.operation == .revive
                ? L10n.t("当前通道：本地预热 Revive。仅修复系统固件并保留用户数据；失败绝不自动转为抹盘 Restore。")
                : L10n.t("该操作会抹除该设备上的全部数据，且本机无法中止底层恢复。")))
        }
        .alert(
            L10n.t("强制中止深度诊断？"),
            isPresented: $showForceAbortConfirm
        ) {
            Button(L10n.t("强制中止并收尾日志"), role: .destructive) {
                model.forceAbortAfterUserConfirmation()
            }
            Button(L10n.t("继续等待"), role: .cancel) {}
        } message: {
            Text(L10n.t("仅在目标 Mac 已刷崩、反复重启或卡死无法完成时使用；正常刷写中请勿中止。中止后会立即生成诊断简报，并保留中止前已捕获的原始日志。"))
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [ipswType, .data],
            allowsMultipleSelection: false) { useCase in
            if case .success(let urls) = useCase, let url = urls.first {
                model.firmwareURL = url
                model.refreshPreflight()
            }
        }
        // R11.32A4（Track 3 / GPT #10）：可用固件条目在后台预计算后再发布，
        // 渲染期零 lstat。
        .task(id: usableLibrarySignature) {
            await refreshUsableLibrarySnapshot()
        }
    }

    private func deepCard<Content: View>(
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        content()
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.8)
            }
    }

    private var content: some View {
            VStack(alignment: .leading, spacing: 14) {
                header
                deepCard {
                    Picker("", selection: $model.operation) {
                        Text(L10n.t("保资料诊断（Revive）")).tag(DeepRestoreOperation.revive)
                        Text(L10n.t("抹盘诊断（Restore）")).tag(DeepRestoreOperation.eraseRestore)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(model.phase.isBusy)
                    .accessibilityIdentifier("deep-restore-operation")
                }
                deepCard { identitySection }
                deepCard { firmwareSection }
                // R11.31.20（C5-UI）：同型号黄金基准对照入口（只读展示）。
                deepCard { baselineComparisonSection }
                eraseWarning
                // R11.32A6（Track 3 / P0-1）：前置勾选只在抹盘 Restore 时渲染；
                // 保资料 Revive 的确认仍由「主按钮 → freeze → 确认弹窗 → consume」完成。
                if model.requiresPrefatoryConfirmation {
                    deepCard { confirmationSection }
                }
                Divider()
                actionSection
                // R11.31.20b（P1-2）：强制中止后的子进程回收横幅（橙色未确认 /
                // 红色耗尽）。租约仍被占用时必须在界面上可见，不能只写日志。
                reclaimBanner
                deepCard { statusSection }
                R11DiagnosticKnowledgeCard(model: model)
                R11HistoryPanelView()
                Spacer(minLength: 0)
            }

    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.t("深度诊断"))
                .font(.system(size: 18, weight: .bold))
            Text(L10n.t("用于故障板深度诊断：通过独立签名子进程开启设备端文件日志，捕获完整 restore output。支持保资料诊断（Revive）与抹盘诊断（Restore）。"))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var identitySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.t("唯一目标设备")).font(.system(size: 13, weight: .semibold))
            ForEach(Array(model.devices.enumerated()), id: \.offset) { _, identity in
                let fingerprint = model.fingerprints[identity.ecidCanonicalHex] ?? ""
                HStack(spacing: 8) {
                    Image(systemName: "cable.connector")
                    Text(identity.displayIdentity(fingerprint: fingerprint))
                        .font(.system(size: 11.5, design: .monospaced))
                }
            }
            if model.devices.isEmpty {
                Text(L10n.t("未发现处于 DFU/恢复模式的设备。"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            if !device.unassignedDFUTargets.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.t("端口未归属（未校准）"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.orange)
                        Text(L10n.t("ECID/CPID/BDID 绑定仍有效；请先确认物理连接，端口映射仅用于工作台关联。"))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Button(L10n.t("设置 → 端口校准")) {
                        dismiss()
                        onOpenPortCalibration()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .accessibilityIdentifier("deep-restore-unassigned-port")
            }
            // R11.32A5（Track 2）：目标身份栏同步展示「可用高速通道」灯与
            // 「实时协商速率」灯；未知时如实显示未知，绝不推断高速。
            deepUSBIdentityLamps
            if !model.blockReason.isEmpty, !model.phase.isBusy {
                Text(model.blockReason)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.orange)
            }
        }
    }

    /// 本地固件库里当前可用的条目（去重、按名称排序）——**后台预计算快照**。
    ///
    /// R11.32A4（Track 3 / GPT #10）：渲染期不得逐条 `isUsableIPSWFile`（lstat）。
    /// 快照由 `.task(id:)` 在 `Task.detached` 内计算后回主线程发布。
    private var usableLibrarySignature: String {
        restore.firmwareLibraryEntries.map { entry in
            let identity = entry.fileIdentity
            return entry.url.standardizedFileURL.path
                + "|" + String(identity?.sizeBytes ?? 0)
                + "|" + String(identity?.mtimeNs ?? 0)
                + "|" + entry.state.rawValue
        }.joined(separator: "\n")
    }

    private func refreshUsableLibrarySnapshot() async {
        let source = restore.firmwareLibraryEntries
        let generation = usableLibraryGeneration &+ 1
        usableLibraryGeneration = generation
        let snapshot = await Task.detached(priority: .userInitiated) {
            Self.computeUsableLibraryEntries(source)
        }.value
        guard generation == usableLibraryGeneration else { return }
        usableLibraryEntries = snapshot
    }

    /// 纯后台计算：文件可用性（lstat）绝不回到主线程。
    nonisolated static func computeUsableLibraryEntries(
        _ source: [FirmwareLibraryEntry]
    ) -> [FirmwareLibraryEntry] {
        var seen = Set<String>()
        var usable: [FirmwareLibraryEntry] = []
        usable.reserveCapacity(source.count)
        for entry in source {
            guard AppDeepRestoreEnvironment.isUsableIPSWFile(entry.url) else {
                continue
            }
            let path = entry.url.standardizedFileURL.path
            guard seen.insert(path).inserted else { continue }
            usable.append(entry)
        }
        return usable.sorted { lhs, rhs in
            lhs.url.lastPathComponent < rhs.url.lastPathComponent
        }
    }

    private var firmwareSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(L10n.t("本地 IPSW")).font(.system(size: 13, weight: .semibold))
                if model.hasPrewarmBundleForSelectedFirmware {
                    Text(L10n.t("预热加速（零解包）"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(.green)
                        .background(Color.green.opacity(0.12), in: Capsule())
                } else {
                    Text(L10n.t("完整 IPSW"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(.secondary)
                        .background(Color.secondary.opacity(0.10), in: Capsule())
                }
                if usableLibraryEntries.isEmpty {
                    Text(L10n.t("固件库暂无可用的本地 IPSW；请用下方按钮手动选择。"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    Picker(L10n.t("固件库"), selection: Binding(
                        get: { model.firmwareURL?.standardizedFileURL.path ?? "" },
                        set: { path in
                            guard let url = usableLibraryEntries
                                .first(where: { $0.url.standardizedFileURL.path == path })?
                                .url else { return }
                            model.firmwareURL = url
                            model.refreshPreflight()
                        })) {
                        Text(L10n.t("请选择固件库中的 IPSW")).tag("")
                        ForEach(usableLibraryEntries) { entry in
                            Text(entry.url.lastPathComponent)
                                .tag(entry.url.standardizedFileURL.path)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 360, alignment: .leading)
                    .disabled(model.phase.isBusy)
                    .accessibilityIdentifier("deep-restore-library-picker")
                }
                Button(L10n.t("手动选择 IPSW…")) { showImporter = true }
                    .disabled(model.phase.isBusy)
                    .accessibilityIdentifier("deep-restore-manual-ipsw")
                Spacer(minLength: 0)
            }
            Text(model.firmwareURL?.lastPathComponent ?? L10n.t("未选择"))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let inherited = restore.firmwareURL,
               model.firmwareURL?.standardizedFileURL == inherited.standardizedFileURL {
                Text(L10n.t("已自动继承「固件与恢复」界面当前选中的固件。"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// R11.31.20（C5-UI）：DeepRestoreSheet 的基准对照入口。
    ///
    /// 只读：`GoldenBaselineStore.shared` 的列表在 `.task` 里异步刷新（后台读盘），
    /// 差分耗时由相邻里程碑时间戳在展示层推算并标注「推算」；body 不读盘。
    private var baselineComparisonSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(L10n.t("黄金基准对照"))
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 4)
                Button(showBaselineComparison
                       ? L10n.t("收起") : L10n.t("查看")) {
                    showBaselineComparison.toggle()
                }
                .buttonStyle(.borderless)
                .font(.system(size: 10, weight: .medium))
                .accessibilityIdentifier("deep-restore-baseline-toggle")
            }
            if showBaselineComparison {
                if deepRestoreModelIdentifier == nil {
                    Text(L10n.t("尚未获取机型，无法做同型号基准对照。"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                } else if matchingBaselineRows.isEmpty {
                    Text(L10n.t("同型号暂无基准包；完成一次无报错的全量刷机后会自动建档。"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(matchingBaselineRows) { item in
                        baselineRow(item)
                    }
                }
                Text(L10n.t("简报会附同型号标准档基准对照（若已建档）；差分为相邻里程碑时间戳推算，仅作参考，不替代真实证据。"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task {
            // 唯一读盘入口：异步刷新 store 列表 + 后台读取里程碑时间戳。
            await baselineWorkspace.refresh(from: goldenBaselines)
        }
        .accessibilityIdentifier("deep-restore-baseline-section")
    }

    private var deepRestoreModelIdentifier: String? {
        if let modelIdentifier = model.devices.first?.modelIdentifier,
           !modelIdentifier.isEmpty {
            return modelIdentifier
        }
        let selected = restore.selectedTarget?.productType ?? ""
        return selected.isEmpty ? nil : selected
    }

    // MARK: - R11.32A5（Track 2）目标身份栏高速通道灯

    /// 目标身份栏的两盏灯：「可用高速通道」（仅命中实测基准时显示）与
    /// 「实时协商速率」（未知时如实显示未知）。数据全部来自 Track 1 快照。
    @ViewBuilder
    private var deepUSBIdentityLamps: some View {
        let modelIdentifier = deepRestoreModelIdentifier
        VStack(alignment: .leading, spacing: 2) {
            let availability = Track2USBLampPresentation.preparation(
                usbLinkSpeedCenter.availabilitySnapshot(
                    modelIdentifier: modelIdentifier))
            if availability.isVisible {
                deepUSBLampRow(availability)
            }
            let live = Track2USBLampPresentation.running(
                model.usbLinkSnapshot
                    ?? usbLinkSpeedCenter.displaySnapshot(
                        attemptID: model.usbTrackingAttemptID,
                        canonicalECID: model.devices.first?.ecidCanonicalHex,
                        modelIdentifier: modelIdentifier))
            deepUSBLampRow(live)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("deep-restore-target-lamps")
    }

    private func deepUSBLampRow(_ lamp: Track2USBLamp) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(deepUSBLampTone(lamp.tone))
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(lamp.text)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(deepUSBLampTone(lamp.tone))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if let secondary = lamp.secondaryText, !secondary.isEmpty {
                Text("· " + secondary)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .accessibilityLabel(lamp.text)
        .accessibilityValue(lamp.secondaryText ?? "")
        .accessibilityIdentifier(lamp.accessibilityIdentifier)
    }

    private func deepUSBLampTone(_ tone: Track2USBLamp.Tone) -> Color {
        switch tone {
        case .highSpeed: return .green
        case .normal: return .secondary
        case .neutral: return .secondary
        case .available: return .blue
        }
    }

    private var matchingBaselineRows: [GoldenBaselineWorkspaceRow] {
        guard let modelIdentifier = deepRestoreModelIdentifier else { return [] }
        return baselineWorkspace.rows.filter {
            $0.modelIdentifier == modelIdentifier && $0.tier == .standard
        }
    }

    private func baselineRow(_ item: GoldenBaselineWorkspaceRow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 7) {
                Text(item.modelIdentifier)
                    .font(.system(size: 10.5, weight: .semibold,
                                  design: .monospaced))
                Text(item.tierTitle)
                    .font(.system(size: 9.5))
                Text(item.sourceLabel)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(item.source == .local
                                     ? Color.green : Color.secondary)
                Text(L10n.t("采集于") + " " + item.capturedAtText)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                if let duration = item.totalDurationText {
                    Text(L10n.t("总耗时") + " " + duration)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            if !item.milestoneDeltas.isEmpty {
                Text(L10n.t("相邻里程碑差分") + "："
                     + item.milestoneDeltas.prefix(3).map {
                         "\($0.fromTitle)→\($0.toTitle) \($0.displayText)"
                     }.joined(separator: " · "))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityIdentifier("deep-restore-baseline-row")
    }

    private var eraseWarning: some View {
        let revive = model.operation == .revive
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: revive ? "checkmark.shield" : "exclamationmark.triangle.fill")
                .foregroundStyle(revive ? Color.blue : Color.red)
            Text(revive
                ? L10n.t("仅修复系统固件并保留用户数据，全程开启设备端日志采集；失败绝不自动转为抹盘 Restore。")
                : L10n.t("抹盘风险：该操作会擦除设备上的全部数据，无法撤销，且本机无法中止底层恢复。请先确认已备份并得到用户授权。"))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(revive ? Color.blue : Color.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background((revive ? Color.blue : Color.red).opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 12))
    }

    /// R11.32A6（Track 3 / P0-1）：抹盘 Restore 的前置勾选。
    ///
    /// 只在 `model.requiresPrefatoryConfirmation`（= 抹盘 Restore）时为真时渲染；
    /// `eraseConfirmed` 只由用户在这里点击写入，视图层绝不代填。
    private var confirmationSection: some View {
        Toggle(
            L10n.t("我确认对该设备执行抹盘 Restore，并已知悉数据将被清除"),
            isOn: Binding(
                get: { model.eraseConfirmed },
                set: { model.eraseConfirmed = $0; model.refreshPreflight() }))
            .toggleStyle(.checkbox)
            .disabled(model.phase.isBusy)
            .accessibilityIdentifier("deep-restore-erase-confirm")
    }

    private var actionSection: some View {
        // R11.32A5（Track 2）：窄窗（920×680 / 130%）只让主操作区自动重排，
        // 主按钮始终可见不裁切；「关闭」保持既有冻结结构：
        // `if !inline {` 内直接是 `Button(L10n.t("关闭"))`（旧契约字面量不变）。
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    deepStartButton
                    deepBusyActionControls
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 8) {
                    deepStartButton
                    deepBusyActionControls
                }
            }
            if !inline {
                Button(L10n.t("关闭")) { dismiss() }
                    .disabled(model.phase.isBusy)
            }
        }
    }

    private var deepStartButton: some View {
        Button {
            // Freeze the token BEFORE presenting the final confirmation.
            if model.freezeConfirmationToken() {
                showEraseConfirm = true
            } else {
                exportFeedback = L10n.t("目标或固件已变化，请重新核对后再试。")
            }
        } label: {
            Label(model.operation == .revive
                ? L10n.t("开始保资料深度诊断 Revive…")
                : L10n.t("开始抹盘深度诊断 Restore…"),
                  systemImage: "stethoscope")
                .font(.system(size: 12.5, weight: .semibold))
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(!model.canStart || model.phase.isBusy)
        .opacity(model.phase.isBusy ? 0.45 : 1)
        .accessibilityIdentifier("deep-restore-start")
    }

    @ViewBuilder
    private var deepBusyActionControls: some View {
        if model.phase.isBusy {
            // A1: restoreStarted 后设备侧恢复无法中止，禁止留下"可点却无效"的停止按钮。
            if model.canStop {
                Button(role: .destructive) {
                    model.stop()
                } label: {
                    Label(model.stopButtonTitle, systemImage: "stop.circle")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .controlSize(.large)
                .accessibilityIdentifier("deep-restore-stop")
            } else if model.stopIsExitOnly {
                Label(L10n.t("设备恢复中，无法中止"), systemImage: "lock.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .controlSize(.large)
                    .accessibilityIdentifier("deep-restore-stop-disabled")
            }
            if model.phase == .running {
                HStack(spacing: 8) {
                    Button(L10n.t("查看当前原始日志")) {
                        if let url = model.liveRawLogURL {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)
                    .disabled(model.liveRawLogURL == nil)
                    .accessibilityIdentifier("deep-restore-open-live-log")
                    Button(L10n.t("在 Finder 显示会话目录")) {
                        if let dir = model.liveSessionDirectoryURL {
                            NSWorkspace.shared.activateFileViewerSelecting([dir])
                        }
                    }
                    .controlSize(.small)
                    .disabled(model.liveSessionDirectoryURL == nil)
                    .accessibilityIdentifier("deep-restore-reveal-session-dir")
                    Button(role: .destructive) {
                        showForceAbortConfirm = true
                    } label: {
                        Label(L10n.t("强制中止并看日志…"),
                              systemImage: "exclamationmark.octagon")
                    }
                    .controlSize(.small)
                    .disabled(!model.canForceAbort)
                    .accessibilityIdentifier("deep-restore-force-abort")
                }
            }
        }
    }

    private func reclaimBannerRow(
        text: String,
        color: Color,
        icon: String
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(color)
            Text(text)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            color.opacity(0.12),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(color.opacity(0.45), lineWidth: 0.8)
        }
        .accessibilityIdentifier("deep-restore-reclaim-banner")
    }

    /// R11.31.20b（P1-2）：子进程回收未确认（橙）/ 有界重试耗尽（红）横幅。
    ///
    /// 文案全部来自 `DeepRestoreSessionModel` 的真实状态（没有本地猜测），
    /// 耗尽时明确告知「租约仍被占用、需手动检查目标机」。
    @ViewBuilder
    private var reclaimBanner: some View {
        if let text = model.forcedAbortReclaimExhaustedBanner {
            reclaimBannerRow(
                text: text, color: .red, icon: "xmark.octagon.fill")
        } else if let text = model.forcedAbortReclaimBanner {
            reclaimBannerRow(
                text: text, color: .orange,
                icon: "exclamationmark.triangle.fill")
        }
    }

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            // R11.32A8（Track 2）：失败终态的「故障定位结论」置顶展示（纯内存快照）。
            if let diagnosis = failureHardwareDiagnosis {
                failureHardwareDiagnosisCard(diagnosis)
            }
            if model.phase.isBusy {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: model.overallFraction)
                        .progressViewStyle(.linear)
                        .accessibilityIdentifier("deep-restore-progress")
                    Text("\(Int((model.overallFraction * 100).rounded()))%")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    HStack(spacing: 10) {
                        Text(L10n.t("已运行 ") + DeepRestoreSessionModel.elapsedText(model.elapsedSeconds))
                            .font(.system(size: 11, design: .monospaced))
                            .accessibilityIdentifier("deep-restore-elapsed")
                        Text(L10n.t("阶段：") + model.stageText)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text(L10n.t("原始日志：")
                             + DeepRestoreSessionModel.logSizeText(model.liveLogBytes))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("deep-restore-log-size")
                        Spacer(minLength: 0)
                    }
                }
                Text(model.stopNotice)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(model.statusText)
                .font(.system(size: 12, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            if !model.detailText.isEmpty {
                Text(model.detailText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            if model.phase == .finished, model.deviceResult == .success {
                ProgressView(value: 1.0)
                    .progressViewStyle(.linear)
                Text("100%")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
            }
            RestoreLiveProgressPanel(snapshot: model.progressSnapshot)
                .frame(minHeight: 180, alignment: .top)
            memoryLogPreviewSection
            if model.phase == .finished || model.phase == .refused {
                HStack(spacing: 8) {
                    Text(L10n.t("设备结果"))
                        .font(.system(size: 11, weight: .semibold))
                    Text(resultLabel(model.deviceResult))
                        .font(.system(size: 11, design: .monospaced))
                    Text(L10n.t("回调数"))
                        .font(.system(size: 11, weight: .semibold))
                    Text("\(model.callbackCount)")
                        .font(.system(size: 11, design: .monospaced))
                    Spacer(minLength: 0)
                }
                if let evidence = model.evidence {
                    Text(evidence.sessionDirectory.path)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 8) {
                        Button(L10n.t("打开证据目录")) {
                            NSWorkspace.shared.open(evidence.sessionDirectory)
                        }
                        Button(L10n.t("导出证据副本")) {
                            Task { @MainActor in
                                let choice = await DeepRestoreEvidenceExporter.runExportPanel(
                                    for: evidence.sessionDirectory,
                                    sessionName: evidence.sessionDirectory.lastPathComponent)
                                switch choice {
                                case .folder(let url), .zip(let url), .summary(let url):
                                    exportedPath = url.path
                                    exportFeedback = L10n.t("已导出：") + url.path
                                    DeepRestoreEvidenceExporter.reveal(url)
                                case .cancelled:
                                    break
                                }
                            }
                        }
                        if !exportedPath.isEmpty {
                            Text(L10n.t("导出位置：") + exportedPath)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .textSelection(.enabled)
                                .accessibilityIdentifier("deep-restore-export-path")
                        }
                        if !exportFeedback.isEmpty {
                            Text(exportFeedback)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    /// R11.32A6（Track 3）：会话层有界内存快照的只读投影（渲染期零读盘）。
    private var memoryLogSnapshot: DeepRestoreMemoryLogSnapshot {
        model.memoryLogSnapshot
    }

    // MARK: - R11.32A8（Track 2）故障定位结论（纯内存快照，渲染期零读盘）

    /// 失败终态（finished / refused）且设备结果非成功时的硬件卡点推断。
    ///
    /// 只消费会话层已发布的有界内存快照与失败摘要，**渲染期零读盘**；
    /// 未命中已知 2006 / 0xe00002ed 模式时返回 nil（绝不硬凑结论）。
    private var failureHardwareDiagnosis: RestoreFailureHardwareDiagnosis? {
        guard model.phase == .finished || model.phase == .refused,
              model.deviceResult != .success else { return nil }
        return RestoreFailureHardwareDiagnosis.analyze(
            logLines: memoryLogSnapshot.lines.map(\.rawOriginalLine),
            failureText: model.detailText + " " + model.statusText)
    }

    /// 4 行「故障定位结论」：最后下发组件 / 总线与复位特征 / 建议排查顺序 /
    /// 工程边界说明。数据全部来自 `RestoreFailureHardwareDiagnosis` 的冻结投影。
    private func failureHardwareDiagnosisCard(
        _ diagnosis: RestoreFailureHardwareDiagnosis
    ) -> some View {
        // ① 组件名 + 步骤 + 映射硬件子系统；官方 cfgutil 简洁输出不含组件名时，
        // 只诚实展示子系统的「无法定位的具体组件」，绝不编造组件。
        let componentLine: String
        if let raw = diagnosis.lastSentComponentRaw {
            let step = diagnosis.lastSentStepText.map { " · " + $0 } ?? ""
            componentLine = raw + step
                + " · " + L10n.t(diagnosis.subsystemTitle)
        } else {
            componentLine = L10n.t(diagnosis.subsystemTitle)
        }
        // ② 错误码链 + 是否观察到断连后重连回 Recovery。
        let busLine = L10n.t("总线与复位特征：")
            + L10n.t(diagnosis.busBehaviorSummary)
            + " · " + (diagnosis.reconnectedToRecovery
                ? L10n.t("已观察到重连回 Recovery")
                : L10n.t("未观察到重连回 Recovery"))
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "stethoscope")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.orange)
                Text(L10n.t("故障定位结论"))
                    .font(.system(size: 12.5, weight: .bold))
                Spacer(minLength: 4)
            }
            // ① 最后下发组件 + 步骤 + 映射硬件子系统（推断，不是 100% 实测）。
            Text(L10n.t("最后下发组件：") + componentLine)
                .font(.system(size: 11, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            // ② 错误码链 + 是否观察到断连后重连回 Recovery。
            Text(busLine)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            // ③ 按优先级编号的实修排查顺序。
            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.t("建议排查顺序"))
                    .font(.system(size: 10.5, weight: .semibold))
                ForEach(
                    Array(diagnosis.deepTroubleshootingSteps.enumerated()),
                    id: \.offset
                ) { item in
                    Text("\(item.offset + 1). " + L10n.t(item.element))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // ④ 诚实工程边界（冻结原文）。
            Text(L10n.t("工程边界说明：")
                 + L10n.t(diagnosis.confidenceBoundaryNote))
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.orange.opacity(0.10),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.45), lineWidth: 0.8)
        }
        .accessibilityIdentifier("deep-restore-hardware-diagnosis-card")
    }

    /// R11.32A6（Track 3）：「中文简略 ｜ 原始原文」双模式预览。
    ///
    /// 数据全部来自 `DeepRestoreSessionModel.memoryLogSnapshot`（后台增量读取时
    /// 同步产出的**有界内存**快照），因此视图渲染路径**不做任何同步文件读取**。
    /// 导出仍沿用既有 raw / derived / brief，切换本预览不改变导出内容。
    private var memoryLogPreviewSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(L10n.t("诊断日志预览"))
                    .font(.system(size: 12, weight: .semibold))
                Picker("", selection: $logPreviewMode) {
                    ForEach(DeepRestoreLogPreviewMode.allCases) { mode in
                        Text(L10n.t(mode.title)).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 168)
                .accessibilityIdentifier("deep-restore-log-mode")
                Spacer(minLength: 4)
                Text(L10n.t("内存快照 · 最多 400 行，导出不受影响"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            if memoryLogSnapshot.isEmpty {
                Text(L10n.t("尚无可预览的诊断日志；导出仍包含完整原始日志与派生日志。"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("deep-restore-memory-log-empty")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(memoryLogSnapshot.lines) { line in
                            Text(memoryLogPreviewText(line))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(
                                    line.isErrorLine
                                        ? Color(nsColor: .systemRed)
                                        : Color(nsColor: .labelColor))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(6)
                }
                .frame(minHeight: 96, maxHeight: 180)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(nsColor: .textBackgroundColor)))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.8))
                .accessibilityIdentifier("deep-restore-memory-log")
            }
        }
        .accessibilityIdentifier("deep-restore-memory-log-section")
    }

    /// 纯渲染投影：中文简略附带时间，原始原文逐字节显示。
    private func memoryLogPreviewText(_ line: DeepRestoreMemoryLogLine) -> String {
        switch logPreviewMode {
        case .chinese:
            return line.timestampText + "  " + line.chineseText
        case .raw:
            return line.rawOriginalLine
        }
    }

    private func resultLabel(_ result: DeepRestoreDeviceResult) -> String {
        switch result {
        case .success: return L10n.t("成功（设备终态 Successful）")
        case .failure: return L10n.t("失败（设备终态 Failed）")
        case .unknown: return L10n.t("未知（无设备终态）")
        }
    }
}
