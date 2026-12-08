import AppKit
import SwiftUI

// MARK: - R11.31.8（D2）外置预热根校验的诚实反馈投影
//
// R11.31.10（D-04）说明：外置受管根已真实承接新增预热与迁移。旧的
// 「仅资格/标记」占位文案不得再出现在设置页可见内容中；下方
// `ExternalPrewarmFeedback` 的 active 文案仅为既有冻结测试保留的兼容投影，
// 设置页只对 fallback/disabled 分支调用它，active 分支展示真实存储事实。

/// 设置页校验状态。`feedback` 不再是裸字符串：每一个阶段都有显式状态，
/// 成功/失败都必须留下可见且可断言的文案。
enum ExternalPrewarmValidationStatus: Equatable, Sendable {
    case idle
    case validating
    case active
    case fallback(ExternalPrewarmIssue)
    case disabled(ExternalPrewarmIssue)

    static func from(
        _ decision: ExternalPrewarmDecision
    ) -> ExternalPrewarmValidationStatus {
        switch decision {
        case .active:
            return .active
        case .fallbackOfficial(let issue):
            return .fallback(issue)
        case .disabled(let issue):
            return .disabled(issue)
        }
    }

    var isBusy: Bool { self == .validating }
    var isSuccess: Bool { self == .active }

    var issue: ExternalPrewarmIssue? {
        switch self {
        case .fallback(let issue), .disabled(let issue):
            return issue
        case .idle, .validating, .active:
            return nil
        }
    }

    /// 常驻状态文案：未点击校验时也必须可见（R11.31.10 不再使用占位语义）。
    var statusText: String {
        switch self {
        case .idle:
            return "尚未校验：请选择外置预热目录并点击“使用”。"
        case .validating:
            return "正在校验外部预热根…"
        case .active:
            return "已启用：外置预热盘可用于新增预热与迁移。"
        case .fallback:
            return "已回退官方 cfgutil"
        case .disabled:
            return "未启用外部预热根"
        }
    }
}

/// R11.31.8（D2）：外置预热根校验反馈的唯一纯函数投影。
///
/// 历史兼容：R11.31.8 的冻结测试要求 active 文案包含「仅资格/标记」；该文案
/// 自 R11.31.10 起不再由设置页展示（外置盘已真实承接预热数据）。设置页只在
/// fallback/disabled 分支调用本函数，失败文案统一使用 `ExternalPrewarmIssue.message`。
enum ExternalPrewarmFeedback {
    static func text(
        for status: ExternalPrewarmValidationStatus,
        storageRootURL: URL
    ) -> String? {
        switch status {
        case .idle:
            return nil
        case .validating:
            return "正在校验外部预热根…"
        case .active:
            return "外部预热根已启用（仅资格/标记）；预热缓存始终在内部："
                + storageRootURL.path
        case .fallback(let issue), .disabled(let issue):
            return issue.message
        }
    }

    static func text(
        for decision: ExternalPrewarmDecision,
        storageRootURL: URL
    ) -> String {
        text(
            for: ExternalPrewarmValidationStatus.from(decision),
            storageRootURL: storageRootURL) ?? ""
    }
}

// MARK: - R11.31.11（Track C）设置页 UX 修正（纯函数投影，便于单测）

/// 设置页状态展示投影。
///
/// `prewarm.isExternalVolumeOnline` 为真表示存储层已确认外置受管根在线可用；
/// 此时 `.idle` 只代表「本次会话尚未点击使用」，绝不能继续展示
/// 「尚未校验」占位，否则与同一页的「外置预热盘：在线」自相矛盾。
/// 只覆盖 `.idle`：校验中/失败/未启用一律保留真实状态，绝不伪造成功。
enum ExternalPrewarmStatusPresentation {
    static func displayed(
        _ status: ExternalPrewarmValidationStatus,
        isExternalVolumeOnline: Bool
    ) -> ExternalPrewarmValidationStatus {
        if isExternalVolumeOnline, status == .idle {
            return .active
        }
        return status
    }
}

/// 点击「使用」成功启用外置受管根后采用的写盘策略。
///
/// 成功启用 ⇒ 后续新增预热默认落外置盘（`.externalNewOnly`），避免用户已经
/// 启用外置盘却仍写满内置 SSD；校验失败/未启用 ⇒ 保持/回退内置
/// （`.internalDefault`），绝不写入不可用卷。用户仍可在设置页手动取消
/// 「仅后续新增存外置盘」切回内置；底层存储契约（偏好 key 与枚举）不变。
enum ExternalPrewarmWritePolicyAdoption {
    static func writePolicy(
        after decision: ExternalPrewarmDecision
    ) -> PrewarmExternalWritePolicy {
        decision.isActive ? .externalNewOnly : .internalDefault
    }
}

/// 一键迁移按钮的可用性与置灰原因（纯函数，便于单测）。
///
/// 保留「预热/迁移/离线期间置灰防冲突」的安全设计，同时把真实原因显式
/// 展示为按钮下方小字，避免用户只看到一个无法点击的灰按钮。
struct ExternalPrewarmMigrationAvailability: Equatable, Sendable {
    let canMigrate: Bool
    let blockedReason: String?

    static func evaluate(
        isExternalVolumeOnline: Bool,
        isBusy: Bool,
        isMigrating: Bool,
        internalPrewarmCount: Int
    ) -> ExternalPrewarmMigrationAvailability {
        if isMigrating {
            return ExternalPrewarmMigrationAvailability(
                canMigrate: false,
                blockedReason: "正在迁移内置预热包到外置盘，完成后可再次点击。")
        }
        if isBusy {
            return ExternalPrewarmMigrationAvailability(
                canMigrate: false,
                blockedReason: "预热队列或刷机进行中，完成后可点击迁移。")
        }
        if !isExternalVolumeOnline {
            return ExternalPrewarmMigrationAvailability(
                canMigrate: false,
                blockedReason: "外置预热盘不在线，插好外置盘并确认在线后可点击迁移。")
        }
        if internalPrewarmCount <= 0 {
            return ExternalPrewarmMigrationAvailability(
                canMigrate: false,
                blockedReason: "没有可迁移的内置预热包，后续新增预热后可点击迁移。")
        }
        return ExternalPrewarmMigrationAvailability(
            canMigrate: true,
            blockedReason: nil)
    }
}

/// R11.31.10（D-04）：外置预热盘的设置页。
///
/// 真实能力：
/// - 外置 APFS/HFS+ 受管根可承接「新增预热」与「一键迁移内置预热包」；
/// - 外置在线时读取优先，离线时无缝退回内置可用包且绝不删除记录；
/// - 内置/外置分别展示已预热数量与真实占用体积。
struct R11ExternalPrewarmSettingsView: View {
    @ObservedObject private var prewarm = PrewarmBundleManager.shared
    @AppStorage(ExternalPrewarmPreferences.enabledKey)
    private var externalEnabled = false
    @AppStorage(ExternalPrewarmPreferences.rootPathKey)
    private var externalRoot = ""
    @AppStorage(ExternalPrewarmPreferences.writePolicyKey)
    private var externalWritePolicyRaw = PrewarmExternalWritePolicy
        .internalDefault.rawValue
    @State private var status: ExternalPrewarmValidationStatus = .idle
    @State private var showMigrationConfirm = false
    @State private var migrationOutcome: PrewarmMigrationOutcome?

    /// 内置预热缓存根（真实存储位置之一；外置离线时的回退读路径）。
    private var storageRoot: URL {
        PrewarmBundleManager.shared.storageRootURL
    }

    /// R11.31.11（Track C）：外置盘在线时不再展示「尚未校验」占位，
    /// 统一显示与真实存储事实一致的已启用/在线状态。
    private var displayedStatus: ExternalPrewarmValidationStatus {
        ExternalPrewarmStatusPresentation.displayed(
            status,
            isExternalVolumeOnline: prewarm.isExternalVolumeOnline)
    }

    private var feedbackText: String? {
        // active 状态由下方真实存储事实承担，不再显示旧的占位语义。
        if displayedStatus.isSuccess { return nil }
        return ExternalPrewarmFeedback.text(
            for: displayedStatus,
            storageRootURL: storageRoot)
    }

    private var feedbackTone: Color {
        switch displayedStatus {
        case .active: return .green
        case .fallback, .disabled: return .orange
        case .idle, .validating: return .secondary
        }
    }

    private var writePolicyBinding: Binding<Bool> {
        Binding(
            get: {
                PrewarmExternalWritePolicy(rawValue: externalWritePolicyRaw)
                    == .externalNewOnly
            },
            set: { enabled in
                let policy: PrewarmExternalWritePolicy =
                    enabled ? .externalNewOnly : .internalDefault
                externalWritePolicyRaw = policy.rawValue
                ExternalPrewarmPreferences.saveWritePolicy(policy)
                Task { await prewarm.refreshAsync() }
            })
    }

    /// R11.31.11（Track C）：一键迁移的可用性与置灰原因（纯函数投影）。
    private var migrationAvailability: ExternalPrewarmMigrationAvailability {
        ExternalPrewarmMigrationAvailability.evaluate(
            isExternalVolumeOnline: prewarm.isExternalVolumeOnline,
            isBusy: prewarm.isBusy,
            isMigrating: prewarm.isMigratingPrewarmBundles,
            internalPrewarmCount: prewarm.internalPrewarmCount)
    }

    private var canMigrate: Bool { migrationAvailability.canMigrate }

    private var internalStorageText: String {
        L10n.t("内置预热缓存：")
            + "\(prewarm.internalPrewarmCount)"
            + L10n.t(" 项 · 占用 ")
            + Self.sizeText(prewarm.internalPrewarmBytes)
            + " · "
            + storageRoot.path
    }

    private var externalStorageText: String {
        switch prewarm.externalStatus {
        case .notConfigured:
            return L10n.t("外置预热盘：未启用（新增预热仍写内置缓存）。")
        case .unavailable(let reason):
            return L10n.t("外置离线：")
                + reason
                + L10n.t("；读取已退回内置可用包，记录保留、绝不删除。")
        case .active(let root, _):
            return L10n.t("外置预热盘：在线 · ")
                + "\(prewarm.externalPrewarmCount)"
                + L10n.t(" 项 · 占用 ")
                + Self.sizeText(prewarm.externalPrewarmBytes)
                + " · "
                + root.path
        }
    }

    var body: some View {
        GroupBox(L10n.t("外部预热盘")) {
            VStack(alignment: .leading, spacing: 7) {
                Toggle(L10n.t("启用外部预热盘"), isOn: $externalEnabled)
                    .accessibilityIdentifier("r11-external-prewarm-toggle")
                HStack(spacing: 6) {
                    Text(externalRoot.isEmpty ? L10n.t("未选择") : externalRoot)
                        .font(.system(size: 9.5, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button(L10n.t("选择目录")) { chooseDirectory() }
                        .controlSize(.small)
                    Button(L10n.t("使用")) { validateAndSave() }
                        .controlSize(.small)
                        .disabled(!externalEnabled || status.isBusy)
                        .accessibilityIdentifier("r11-external-prewarm-validate")
                }
                // 常驻展示内置/外置真实存储位置与体积；不依赖点击“使用”。
                Text(L10n.t("内部预热缓存（始终保留可读）：") + storageRoot.path)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .help(storageRoot.path)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("r11-external-prewarm-storage")
                Text(internalStorageText)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("r11-external-prewarm-internal-usage")
                Text(externalStorageText)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(
                        prewarm.isExternalVolumeOnline ? .green : .orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("r11-external-prewarm-external-usage")
                if let issue = prewarm.externalDiscoveryIssues.first {
                    Text(L10n.t("外置发现提示：") + issue)
                        .font(.system(size: 9))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(
                            "r11-external-prewarm-discovery-issue")
                }
                Text(L10n.t("状态：") + L10n.t(displayedStatus.statusText))
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(feedbackTone)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("r11-external-prewarm-status")
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Text(L10n.t("外置盘操作"))
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Button(L10n.t("一键迁移内置预热包到外置盘")) {
                            showMigrationConfirm = true
                        }
                        .controlSize(.small)
                        .disabled(!canMigrate)
                        .accessibilityIdentifier(
                            "r11-external-prewarm-migrate")
                        .help(L10n.t(
                            "先复制并校验全部内置预热包；全部成功后才释放内置源包。任一项失败都会保留全部内置副本，可重复点击重试。"))
                        Spacer()
                    }
                    // R11.31.11（Track C）：置灰时给出真实原因小字，避免只剩
                    // 一个无法点击的灰按钮（预热/迁移/离线期间仍保持置灰防冲突）。
                    if let blockedReason = migrationAvailability.blockedReason {
                        Text(L10n.t(blockedReason))
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier(
                                "r11-external-prewarm-migrate-blocked")
                    }
                    Toggle(
                        L10n.t("仅后续新增存外置盘"),
                        isOn: writePolicyBinding)
                        .controlSize(.small)
                        .disabled(!prewarm.isExternalVolumeOnline)
                        .accessibilityIdentifier(
                            "r11-external-prewarm-new-only")
                    Text(L10n.t("仅后续新增存外置盘（保留内置）：内置已有预热包继续可读，只有之后新增的预热写入外置受管根。"))
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if prewarm.isMigratingPrewarmBundles {
                        HStack(spacing: 6) {
                            ProgressView(value: prewarm.migrationFraction)
                                .controlSize(.mini)
                            Text(L10n.t(ExternalPrewarmMigrationProgressText.text(
                                bundleName: prewarm.migrationCurrentBundleName,
                                completed: prewarm.migrationCompletedBundleCount,
                                totalBundles: prewarm.migrationTotalBundleCount,
                                copiedBytes: prewarm.migrationCopiedBytes,
                                totalBytes: prewarm.migrationTotalBytes,
                                bytesPerSecond: prewarm.migrationBytesPerSecond)))
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .accessibilityIdentifier(
                            "r11-external-prewarm-migration-progress")
                    }
                    if let migrationOutcome {
                        Text(migrationResultText(migrationOutcome))
                            .font(.system(size: 9.5))
                            .foregroundStyle(
                                migrationOutcome.failedCount > 0
                                    ? .orange : .green)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .accessibilityIdentifier(
                                "r11-external-prewarm-migration-result")
                    }
                }
                Text(L10n.t("读写边界：外置 APFS/HFS+ 受管根在线时读取优先；拔盘或离线时自动退回内置可用包，不删除任何记录。"))
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(L10n.t("文件系统受限：仅允许 APFS / HFS+，已拦截 exFAT / FAT32；同名但卷 UUID 不同的外置盘一律拒绝。"))
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(L10n.t("如需强制使用官方 cfgutil，请前往「固件与恢复」准备区。"))
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let feedbackText, !feedbackText.isEmpty {
                    Text(L10n.t(feedbackText))
                        .font(.system(size: 9.5))
                        .foregroundStyle(feedbackTone)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("r11-external-prewarm-feedback")
                }
            }
            .padding(6)
        }
        .confirmationDialog(
            L10n.t("一键迁移内置预热包到外置盘"),
            isPresented: $showMigrationConfirm,
            titleVisibility: .visible
        ) {
            Button(L10n.t("确认迁移"), role: .destructive) {
                runMigration()
            }
            .accessibilityIdentifier("r11-external-prewarm-migrate-confirm")
            Button(L10n.t("取消"), role: .cancel) {}
        } message: {
            Text(
                L10n.t("将把 ")
                + "\(prewarm.internalPrewarmCount)"
                + L10n.t(" 个内置预热包（占用 ")
                + Self.sizeText(prewarm.internalPrewarmBytes)
                + L10n.t("）复制到外置盘并逐个校验；只有全部成功后才释放内置源包。任一项失败都会保留全部内置副本，可重复点击重试。"))
        }
        .onChange(of: externalEnabled) { _, enabled in
            if !enabled, status.isSuccess {
                status = .idle
            }
            Task { await prewarm.refreshAsync() }
        }
        .task {
            // R11.32A4（Track 3）：索引/外置根扫描在后台完成后再发布。
            await prewarm.refreshAsync()
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        NonBlockingPanel.present(panel) { response in
            guard response == .OK, let url = panel.url else { return }
            externalRoot = url.path
            status = .idle
        }
    }

    private func validateAndSave() {
        guard !status.isBusy else { return }
        let config = ExternalPrewarmConfiguration(
            enabled: externalEnabled, rootPath: externalRoot)
        // R11.1: prepare validates APFS/HFS+ and writes the ownership marker
        // BEFORE persisting a routable path. Invalid volumes are never saved.
        status = .validating
        Task { @MainActor in
            // R11.32A4（Track 3 / GPT #2）：prepare（statfs/标记读写）与卷 UUID
            // 查询是真磁盘 I/O，全部在后台执行；主线程只发布终态。
            let outcome = await Task.detached(priority: .userInitiated) {
                let decision = ExternalPrewarmStore.prepare(
                    configuration: config)
                let expectedVolumeUUID: String?
                switch decision {
                case .active(let root):
                    expectedVolumeUUID = ExternalPrewarmPosix.volumeUUID(
                        at: root.url)
                case .fallbackOfficial, .disabled:
                    expectedVolumeUUID = nil
                }
                return ExternalPrewarmValidationOutcome(
                    decision: decision,
                    expectedVolumeUUID: expectedVolumeUUID)
            }.value
            let decision = outcome.decision
            switch decision {
            case .active:
                ExternalPrewarmPreferences.save(config)
                ExternalPrewarmPreferences.saveExpectedVolumeUUID(
                    outcome.expectedVolumeUUID)
            case .fallbackOfficial, .disabled:
                ExternalPrewarmPreferences.save(ExternalPrewarmConfiguration())
                ExternalPrewarmPreferences.saveExpectedVolumeUUID(nil)
            }
            // R11.31.11（Track C）：成功启用外置盘后自动把「后续新增」写到
            // 外置受管根，避免已启用外置盘却仍写满内置 SSD；失败/未启用保持
            // 内置。用户仍可在下方手动取消「仅后续新增存外置盘」切回内置。
            let policy = ExternalPrewarmWritePolicyAdoption.writePolicy(
                after: decision)
            externalWritePolicyRaw = policy.rawValue
            ExternalPrewarmPreferences.saveWritePolicy(policy)
            status = ExternalPrewarmValidationStatus.from(decision)
            await prewarm.refreshAsync()
        }
    }

    /// R11.32A4（Track 3）：后台校验结果的值快照（Sendable，回主线程发布）。
    private struct ExternalPrewarmValidationOutcome: Sendable {
        let decision: ExternalPrewarmDecision
        let expectedVolumeUUID: String?
    }

    private func runMigration() {
        guard canMigrate else { return }
        migrationOutcome = nil
        Task { @MainActor in
            migrationOutcome =
                await prewarm.migrateAllInternalBundlesToExternal()
        }
    }

    private func migrationResultText(
        _ outcome: PrewarmMigrationOutcome
    ) -> String {
        var text = L10n.t("迁移结果：成功 ")
            + "\(outcome.migratedCount)"
            + L10n.t(" 项，跳过 ")
            + "\(outcome.skippedCount)"
            + L10n.t(" 项，失败 ")
            + "\(outcome.failedCount)"
            + L10n.t(" 项；释放内置空间 ")
            + Self.sizeText(outcome.reclaimedInternalBytes)
        if !outcome.messages.isEmpty {
            text += " · " + outcome.messages.joined(separator: "；")
        }
        return text
    }

    private static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}


/// R11.31.12：迁移实时进度文案纯函数（便于单测）。
enum ExternalPrewarmMigrationProgressText {
    static func text(
        bundleName: String,
        completed: Int,
        totalBundles: Int,
        copiedBytes: Int64,
        totalBytes: Int64,
        bytesPerSecond: Double
    ) -> String {
        let name = bundleName.isEmpty ? "内置预热包" : bundleName
        let current = min(max(completed + 1, 1), max(totalBundles, 1))
        let fraction = totalBytes > 0
            ? min(1, max(0, Double(copiedBytes) / Double(totalBytes)))
            : 0
        let percent = Int((fraction * 100).rounded())
        let mbps = bytesPerSecond / (1024 * 1024)
        return "正在迁移 \(name)（\(current)/\(max(totalBundles, 1))）"
            + " · \(bytesText(copiedBytes)) / \(bytesText(totalBytes))"
            + "（\(percent)%）· \(String(format: "%.1f", mbps)) MB/s"
    }

    private static func bytesText(_ bytes: Int64) -> String {
        let value = Double(max(0, bytes))
        let gb = value / (1024 * 1024 * 1024)
        if gb >= 0.1 { return String(format: "%.2f GB", gb) }
        let mb = value / (1024 * 1024)
        return String(format: "%.1f MB", mb)
    }
}
