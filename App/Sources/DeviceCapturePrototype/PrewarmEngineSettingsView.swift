import AppKit
import SwiftUI

/// R10「预热刷机引擎」的持久化开关。
///
/// 管理器（`PrewarmBundleManager`）本身永远按需解包/释放；是否把预热入口暴露给
/// 用户由这里的总开关决定。固件列表与设置页共用同一个 key，保证任何入口一致。
enum PrewarmEnginePreferences {
    static let enabledKey = "ui.prewarmEngineEnabled"
    static let defaultEnabled = true
}

/// 「预热刷机引擎」总控区块：设置 > 固件偏好底部。
///
/// 只管理**本地解包副本**（存储路径、已预热条目、占用、单独/全部释放），
/// 不启动任何刷机，也不改变目标绑定、固件复验或结果判定。
struct PrewarmEngineSettingsView: View {
    @ObservedObject private var prewarm = PrewarmBundleManager.shared
    @AppStorage(PrewarmEnginePreferences.enabledKey)
    private var engineEnabled = PrewarmEnginePreferences.defaultEnabled
    @AppStorage("ui.autoPrewarmOnRestore")
    private var autoPrewarmOnRestore = false
    @State private var feedback = ""
    @State private var verifyingKeys: Set<String> = []
    @State private var integrityByKey: [String: Bool] = [:]
    @State private var showReleaseAllConfirm = false

    let palette: WorkbenchPalette
    let contrast: ColorSchemeContrast

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.t("预热刷机引擎"))
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.35)
                .foregroundStyle(palette.secondaryText)
            VStack(alignment: .leading, spacing: 9) {
                Toggle(L10n.t("启用预热刷机引擎"), isOn: $engineEnabled)
                    .font(.system(size: 10.5))
                    .accessibilityIdentifier("r10-prewarm-engine-toggle")
                Text(L10n.t("仅加速 M 系列抹盘 Restore，Revive 与 T2 仍走官方 cfgutil"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(palette.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("r10-prewarm-scope-copy")
                if !engineEnabled {
                    Text(L10n.t("已关闭：固件列表不再显示预热入口；已预热的解包副本仍保留，可随时释放。"))
                        .font(.system(size: 9.5))
                        .foregroundStyle(palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Toggle(L10n.t("抹盘 Restore 时自动预热所选固件"), isOn: $autoPrewarmOnRestore)
                    .font(.system(size: 9.5))
                    .accessibilityIdentifier("r11-auto-prewarm-toggle")
                Text(L10n.t("默认关闭；仅对 M 系列抹盘 Restore 生效，Revive 与 T2 绝不触发。"))
                    .font(.system(size: 9))
                    .foregroundStyle(palette.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Divider()
                    .overlay(palette.separator)
                HStack(spacing: 8) {
                    Text(L10n.t("存储位置"))
                        .font(.system(size: 10))
                        .foregroundStyle(palette.secondaryText)
                    Text(prewarm.storageRootURL.path)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(palette.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(prewarm.storageRootURL.path)
                    Spacer(minLength: 6)
                    Button(L10n.t("在访达中显示")) {
                        revealStorage()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("r10-prewarm-reveal-storage")
                }
                HStack(spacing: 8) {
                    Text(usageText)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.secondaryText)
                        .accessibilityIdentifier("r10-prewarm-usage")
                    Spacer(minLength: 6)
                    Button(L10n.t("刷新")) {
                        prewarm.refresh()
                        feedback = ""
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 9.5))
                    .disabled(prewarm.isBusy)
                    .accessibilityIdentifier("r10-prewarm-refresh")
                    Button(L10n.t("释放全部")) {
                        showReleaseAllConfirm = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(prewarm.entries.isEmpty || prewarm.isBusy)
                    .accessibilityIdentifier("r10-prewarm-release-all")
                }
                // R11.31.10（D-04）：内置/外置分别展示真实数量与占用体积。
                Text(splitUsageText)
                    .font(.system(size: 9))
                    .foregroundStyle(palette.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("r10-prewarm-split-usage")
                HStack(spacing: 6) {
                    Image(systemName: prewarm.isExternalVolumeOnline
                        ? "externaldrive.fill.badge.checkmark"
                        : "externaldrive.badge.xmark")
                        .font(.system(size: 9))
                        .foregroundStyle(
                            prewarm.isExternalVolumeOnline
                                ? palette.success : palette.warning)
                    Text(prewarm.externalAvailabilityText)
                        .font(.system(size: 9))
                        .foregroundStyle(palette.tertiaryText)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(prewarm.externalAvailabilityText)
                        .accessibilityIdentifier("r10-prewarm-external-status")
                }
                if prewarm.isBusy {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(L10n.t("预热引擎工作中…"))
                            .font(.system(size: 9.5))
                            .foregroundStyle(palette.secondaryText)
                    }
                }
                if prewarm.entries.isEmpty {
                    Text(L10n.t("尚未预热任何固件。"))
                        .font(.system(size: 10))
                        .foregroundStyle(palette.tertiaryText)
                } else {
                    ForEach(prewarm.entries) { record in
                        entryRow(record)
                    }
                    Text(L10n.t("释放只删除 MRA 的解包副本，不会删除原始 IPSW；有刷机进行时会被管理器拒绝。"))
                        .font(.system(size: 9.2))
                        .foregroundStyle(palette.tertiaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let lastError = prewarm.lastError, !lastError.isEmpty {
                    Text(L10n.t(lastError))
                        .font(.system(size: 9.5))
                        .foregroundStyle(palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("r10-prewarm-error")
                }
                if !feedback.isEmpty {
                    Text(feedback)
                        .font(.system(size: 9.5))
                        .foregroundStyle(palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("r10-prewarm-feedback")
                }
            }
            .padding(11)
            .background(
                palette.panel,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(
                        contrast == .increased
                            ? palette.strongSeparator
                            : palette.separator,
                        lineWidth: contrast == .increased ? 1.1 : 0.65)
            }
        }
        .confirmationDialog(
            L10n.t("释放全部预热包"),
            isPresented: $showReleaseAllConfirm,
            titleVisibility: .visible
        ) {
            Button(L10n.t("释放全部预热包"), role: .destructive) {
                releaseAll()
            }
            .accessibilityIdentifier("r10-prewarm-release-all-confirm")
            Button(L10n.t("取消"), role: .cancel) {}
        } message: {
            Text(L10n.t("释放只删除 MRA 的解包副本，不会删除原始 IPSW；有刷机进行时会被管理器拒绝。"))
        }
    }

    private var usageText: String {
        L10n.t("已预热：")
            + "\(prewarm.entries.count)"
            + L10n.t(" 项 · 占用 ")
            + Self.sizeText(prewarm.totalBytes)
    }

    /// R11.31.10（D-04）：内置/外置分别展示数量与真实占用。
    private var splitUsageText: String {
        L10n.t("内置 ")
            + "\(prewarm.internalPrewarmCount)"
            + L10n.t(" 项 · ")
            + Self.sizeText(prewarm.internalPrewarmBytes)
            + L10n.t(" ｜ 外置 ")
            + "\(prewarm.externalPrewarmCount)"
            + L10n.t(" 项 · ")
            + Self.sizeText(prewarm.externalPrewarmBytes)
    }

    @ViewBuilder
    private func entryRow(_ record: PrewarmBundleRecord) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "shippingbox")
                .font(.system(size: 9.5))
                .foregroundStyle(palette.secondaryText)
            VStack(alignment: .leading, spacing: 1) {
                Text(record.ipswName)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(record.ipswPath)
                HStack(spacing: 4) {
                    Text(record.isStoredOnExternalVolume
                        ? L10n.t("外置") : L10n.t("内置"))
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(
                            record.isStoredOnExternalVolume
                                ? palette.success : palette.tertiaryText)
                    Text(Self.sizeText(record.diskBytes)
                         + " · "
                         + record.createdAt.formatted(
                            date: .abbreviated,
                            time: .shortened))
                        .font(.system(size: 8.8))
                        .foregroundStyle(palette.tertiaryText)
                }
                if prewarm.isExternalRecordUnavailable(record) {
                    Text(L10n.t("外置离线：记录保留，可读内置回退"))
                        .font(.system(size: 8.4))
                        .foregroundStyle(palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            if verifyingKeys.contains(record.bundleKey) {
                ProgressView()
                    .controlSize(.mini)
            } else if let verified = integrityByKey[record.bundleKey] {
                Circle()
                    .fill(verified ? palette.success : palette.warning)
                    .frame(width: 5, height: 5)
                Text(verified ? L10n.t("已预热") : L10n.t("校验失败"))
                    .font(.system(size: 8.8, weight: .medium))
                    .foregroundStyle(
                        verified ? palette.success : palette.warning)
            }
            Button(L10n.t("验证")) {
                verify(record)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 9.5))
            .disabled(prewarm.isBusy
                || verifyingKeys.contains(record.bundleKey))
            .help(L10n.t("只读复核预热包完整性；大包可能需要较长时间。"))
            .accessibilityIdentifier("r10-prewarm-verify-\(record.bundleKey)")
            Button(L10n.t("释放")) {
                release(record)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 9.5))
            .disabled(prewarm.isBusy
                || verifyingKeys.contains(record.bundleKey))
            .accessibilityIdentifier("r10-prewarm-release-\(record.bundleKey)")
        }
        .padding(.vertical, 2)
    }

    private func revealStorage() {
        let url = prewarm.storageRootURL
        try? FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            feedback = L10n.t("无法创建预热存储目录。")
        }
    }

    private func verify(_ record: PrewarmBundleRecord) {
        guard !prewarm.isBusy,
              !verifyingKeys.contains(record.bundleKey) else { return }
        verifyingKeys.insert(record.bundleKey)
        Task { @MainActor in
            let verified =
                await PrewarmBundleManager.shared.verifyBundleIntegrity(
                    bundleKey: record.bundleKey)
            verifyingKeys.remove(record.bundleKey)
            integrityByKey[record.bundleKey] = verified
            feedback = verified
                ? L10n.t("完整性校验通过：") + record.ipswName
                : (PrewarmBundleManager.shared.lastError
                    ?? L10n.t("预热包完整性校验失败。"))
        }
    }

    private func release(_ record: PrewarmBundleRecord) {
        guard !prewarm.isBusy else {
            feedback = L10n.t("预热引擎正忙，暂不能释放。")
            return
        }
        Task { @MainActor in
            let outcome = await prewarm.removeAsyncWithOutcome(
                bundleKey: record.bundleKey)
            switch outcome {
            case .removed, .prunedMissingRecord:
                integrityByKey[record.bundleKey] = nil
                feedback = L10n.t("已释放：") + record.ipswName
            case .partialIndexWriteFailed(let reason):
                feedback = L10n.t("目录已删除，但索引写入失败，可重试修复：")
                    + reason
            case .rejected(let reason):
                feedback = L10n.t("释放失败：") + reason
            }
        }
    }

    private func releaseAll() {
        guard !prewarm.isBusy else {
            feedback = L10n.t("预热引擎正忙，暂不能释放。")
            return
        }
        Task { @MainActor in
        let result = await prewarm.removeAllAsync()
        if result.failed > 0 {
            feedback = L10n.t("已释放 ")
                + "\(result.removed)"
                + L10n.t(" 项；")
                + "\(result.failed)"
                + L10n.t(" 项失败（可能有刷机正在进行）。")
        } else {
            feedback = L10n.t("已释放 ")
                + "\(result.removed)"
                + L10n.t(" 个预热包。")
        }
        }
    }

    static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}

/// 刷机缓存页的**第二个区块**：MRA 预热包（可选、默认不勾选、独立释放）。
///
/// 与区块一（Configurator `restore_bundle_*`）完全独立：区块一只调用
/// `RestoreBundleCleaner`，本区块只调用 `PrewarmBundleManager`；任何批量删除
/// 都不会跨对象删除预热包。
struct PrewarmBundleCleanupSection: View {
    @ObservedObject private var prewarm = PrewarmBundleManager.shared
    @State private var showsPrewarmBundles = false
    @State private var showReleaseAllConfirm = false
    @State private var feedback = ""

    var body: some View {
        GroupBox(L10n.t("MRA 预热包（可选）")) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.t(
                    "默认不勾选。Configurator 的批量删除永远不会删除 MRA 预热包；只有本区块的独立释放会删除解包副本，原始 IPSW 不受影响。"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle(L10n.t("列出并管理 MRA 预热包"), isOn: $showsPrewarmBundles)
                    .accessibilityIdentifier("r10-cache-prewarm-toggle")
                if showsPrewarmBundles {
                    if prewarm.entries.isEmpty {
                        Text(L10n.t("尚未预热任何固件。"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(L10n.t("已预热：")
                             + "\(prewarm.entries.count)"
                             + L10n.t(" 项 · 占用 ")
                             + PrewarmEngineSettingsView.sizeText(
                                prewarm.totalBytes))
                            .font(.system(size: 11, weight: .medium))
                        ForEach(prewarm.entries) { record in
                            prewarmRow(record)
                        }
                        Button(L10n.t("释放全部预热包"), role: .destructive) {
                            showReleaseAllConfirm = true
                        }
                        .disabled(prewarm.isBusy)
                        .accessibilityIdentifier("r10-cache-prewarm-release-all")
                    }
                } else {
                    Text(L10n.t("未勾选：本区块不列出预热包，也不会删除任何预热包。"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                if !feedback.isEmpty {
                    Text(feedback)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("r10-cache-prewarm-feedback")
                }
            }
            .padding(8)
        }
        .confirmationDialog(
            L10n.t("释放全部预热包"),
            isPresented: $showReleaseAllConfirm,
            titleVisibility: .visible
        ) {
            Button(L10n.t("释放全部预热包"), role: .destructive) {
                releaseAllPrewarm()
            }
            .accessibilityIdentifier("r10-cache-prewarm-release-all-confirm")
            Button(L10n.t("取消"), role: .cancel) {}
        } message: {
            Text(L10n.t("释放只删除 MRA 的解包副本，不会删除原始 IPSW；有刷机进行时会被管理器拒绝。"))
        }
    }

    @ViewBuilder
    private func prewarmRow(_ record: PrewarmBundleRecord) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "shippingbox")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(record.ipswName)
                    .font(.system(size: 10, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(record.ipswPath)
                Text(PrewarmEngineSettingsView.sizeText(record.diskBytes))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(L10n.t("独立释放")) {
                releaseOne(record)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 10))
            .disabled(prewarm.isBusy)
            .accessibilityIdentifier("r10-cache-prewarm-release-\(record.bundleKey)")
        }
        .padding(.vertical, 2)
    }

    private func releaseOne(_ record: PrewarmBundleRecord) {
        guard !prewarm.isBusy else {
            feedback = L10n.t("预热引擎正忙，暂不能释放。")
            return
        }
        Task { @MainActor in
            let outcome = await prewarm.removeAsyncWithOutcome(
                bundleKey: record.bundleKey)
            switch outcome {
            case .removed, .prunedMissingRecord:
                feedback = L10n.t("已独立释放：") + record.ipswName
            case .partialIndexWriteFailed(let reason):
                feedback = L10n.t("目录已删除，但索引写入失败，可重试修复：")
                    + reason
            case .rejected(let reason):
                feedback = L10n.t("释放失败：") + reason
            }
        }
    }

    private func releaseAllPrewarm() {
        guard !prewarm.isBusy else {
            feedback = L10n.t("预热引擎正忙，暂不能释放。")
            return
        }
        Task { @MainActor in
            let result = await prewarm.removeAllAsync()
            if result.failed > 0 {
                feedback = L10n.t("已释放 ")
                    + "\(result.removed)"
                    + L10n.t(" 项；")
                    + "\(result.failed)"
                    + L10n.t(" 项失败（可能有刷机正在进行）。")
            } else {
                feedback = L10n.t("已独立释放全部预热包：")
                    + "\(result.removed)"
                    + L10n.t(" 项。")
            }
        }
    }
}
