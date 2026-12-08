import AppKit
import SwiftUI

/// R10/R11.31.10：刷机缓存页拆成两个互不影响的区块：
///
/// 1. **Configurator 临时目录残留**（`restore_bundle_*` 与单列的
///    `DeviceService/Data/tmp/TemporaryItems` 可识别残留）：只用
///    `RestoreBundleCleaner` 的普通用户权限、直接子项、O_NOFOLLOW 路径删除；
///    支持单行删除与批量永久删除，并在删除前重新走进程/操作/恢复门禁。
/// 2. **MRA 预热包**（可选、默认不勾选、独立释放）：Configurator 的批量删除
///    永远只接收 `RestoreBundleCleaner` 的候选，绝不能借道删除预热包。
///
/// R11.31.10（D-03）：候选体积由后台线程递归统计真实逻辑/已分配字节，
/// 列表与二次确认弹窗都展示真实体积（不再是目录 `st_size`）。
///
/// R11.31.11（Track C）：单个删除与一键清理改调 `RestoreBundleCleaner` 的
/// 异步入口——重型目录树递归删除在 `.userInitiated` 后台任务执行，主线程只
/// 负责 `isDeleting` 进度/防重入/禁用刷新，完成后在 `@MainActor` 刷新列表与
/// 反馈文案，绝不阻塞主线程（真机 131 GB `restore_bundle_*` 曾直接触发彩虹球）。
struct RestoreCacheCleanupView: View {
    // R11.30（P1-1）：「结束相关进程并刷新」的门禁需要恢复任务与租约状态。
    @EnvironmentObject private var restore: RestoreWorkspaceModel
    @State private var scanResult: RestoreBundleScanResult?
    @State private var isScanning = false
    @State private var isDeleting = false
    @State private var isMeasuringSizes = false
    @State private var measurementTask: Task<Void, Never>?
    /// R11.32A3（P1-6 UI）：后台结构扫描的代次。删除/新扫描会自增，
    /// 旧扫描完成后代次不匹配就直接丢弃，绝不覆盖删除后的新结果。
    @State private var scanGeneration: UInt64 = 0
    @State private var scanTask: Task<Void, Never>?
    @State private var isTerminatingOccupancy = false
    @State private var terminationFeedback = ""
    @State private var feedback = ""
    @State private var pendingDeletion: PendingDeletion?
    /// R11.31.20（C6）：父目录路径默认折叠；仅记录用户手动展开的根目录。
    @State private var expandedParentKeys: Set<String> =
        RestoreCacheCleanupLayout.defaultExpandedParentKeys()
    /// R11.31.20（C6）：已拒绝项与门禁/范围说明进二级折叠。
    @State private var showRejections = false
    @State private var showDetails = false
    // R11.32A2（Fix 3）：独立、默认不勾选的固件缓存/临时解包清理。
    @State private var extraCache: RestoreBundleExtraCacheScanResult?
    @State private var selectedExtraKinds: Set<RestoreBundleExtraCacheKind> = []
    @State private var isExtraScanning = false
    @State private var isExtraDeleting = false
    @State private var extraFeedback = ""
    @State private var showsExtraConfirmation = false
    /// R11.32A5（Track 2）：冷却期目录摘要默认可见；展开后显示逐项剩余秒数。
    @State private var showCoolingDetails = false
    /// 冷却倒计时的 1 秒刻度；只驱动展示与「归零重新核验」，不自动解锁删除。
    @State private var coolingTickNow = Date()
    /// 同一扫描结果内只触发一次归零重新核验，避免循环扫描。
    @State private var lastCoolingRevalidationSignature: String?
    /// 额外缓存冷却归零的重新核验签名（同上，避免循环盘点）。
    @State private var lastExtraCacheRevalidationSignature: String?
    private let cleaner = RestoreBundleCleaner()

    /// 删除请求：单行与批量共用同一个确认弹窗，避免两个 dialog 互相压制。
    private enum PendingDeletion: Identifiable {
        case row(RestoreBundleCandidate)
        case batch

        var id: String {
            switch self {
            case .row(let candidate): return "row-" + candidate.url.path
            case .batch: return "batch"
            }
        }
    }

    private enum RowDeletionStatus {
        case deletable
        case processBlocked(String)
        case operationBlocked(String)
        case restoreBlocked(String)
        case gateUnknown
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            configuratorResidueSection
            Divider()
            extraCacheSection
            Divider()
            prewarmBundleSection
        }
        .task {
            if scanResult == nil { scan() }
            if extraCache == nil { await refreshExtraCaches() }
            // R11.32A4（Track 3 / GPT #10）：安全快照有保鲜期（过期即 fail-closed
            // 阻断删除）；页面存续期间在后台定期重扫，避免门禁长期置灰。
            while !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds: RestoreCacheCleanupDangerGate
                        .snapshotRefreshIntervalNanoseconds)
                if !isScanning, !isDeleting, !isTerminatingOccupancy {
                    scan()
                }
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: NSApplication.didBecomeActiveNotification)
        ) { _ in
            // 从「系统设置 → 完全磁盘访问权限」切回后自动重扫。
            guard !isScanning, !isDeleting else { return }
            scan()
        }
        .onDisappear {
            measurementTask?.cancel()
            measurementTask = nil
            scanTask?.cancel()
            scanTask = nil
        }
        // R11.32A5（Track 2）：冷却倒计时归零只触发重新核验（scan + 盘点刷新），
        // 绝不自动解锁或删除；离页由 SwiftUI 取消该 task。
        .task(id: coolingCountdownKey) {
            await runCoolingCountdown()
        }
        .confirmationDialog(
            deletionDialogTitle,
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }),
            titleVisibility: .visible
        ) {
            Button(L10n.t("永久删除"), role: .destructive) { performDeletion() }
            Button(L10n.t("取消"), role: .cancel) { pendingDeletion = nil }
        } message: {
            Text(deletionDialogMessage)
        }
        .confirmationDialog(
            L10n.t("确认清理所选的 Configurator 缓存？"),
            isPresented: $showsExtraConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.t("永久删除所选缓存"), role: .destructive) {
                Task { await performExtraCacheDeletion() }
            }
            Button(L10n.t("取消"), role: .cancel) {}
        } message: {
            Text(extraCacheConfirmMessage)
        }
    }

    // MARK: - R11.32A2（Fix 3）固件缓存 / PersonalizedBundle_*

    private var extraCacheSection: some View {
        GroupBox(L10n.t("Configurator 固件缓存与刷机临时解包（默认不勾选）")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("只读盘点下面两个精确位置；清理需人工勾选并二次确认，绝不触碰 Blueprints、证书或配置。"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                // R11.32A5（Track 2）：受限目录明确提示访问受限与授权指引，
                // 绝不提示「可勾选清理」；受限期内的行不得被选中。
                if let extraCache, extraCache.hasPermissionDenial {
                    extraCachePermissionBanner(extraCache)
                }
                if isExtraScanning {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(L10n.t("正在盘点固件缓存体积…"))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(RestoreBundleExtraCacheKind.allCases, id: \.rawValue) { kind in
                    extraCacheRow(kind)
                }
                if let issues = extraCache?.issues, !issues.isEmpty {
                    Text(issues.joined(separator: "\n"))
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Button(role: .destructive) {
                        showsExtraConfirmation = true
                    } label: {
                        Text(L10n.t("清理所选缓存…"))
                    }
                    .disabled(selectedExtraKinds.isEmpty || isExtraDeleting
                              || isExtraScanning
                              || extraCacheDeletionGateDecision != nil)
                    .accessibilityIdentifier("r1132-extra-cache-delete")
                    Button(L10n.t("刷新盘点")) {
                        Task { await refreshExtraCaches() }
                    }
                    .disabled(isExtraScanning || isExtraDeleting)
                    if isExtraDeleting {
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                }
                // R11.32A5（Track 2）：删除前 UI 门禁说明（缺失/过期快照、
                // 进程/操作/Restore 占用一律 fail-closed）。
                if let block = extraCacheDeletionGateDecision {
                    Text(L10n.t(block.message))
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("r1132-extra-cache-gate")
                }
                if !extraFeedback.isEmpty {
                    Text(extraFeedback)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("r1132-extra-cache-feedback")
                }
            }
            .padding(4)
        }
        .accessibilityIdentifier("r1132-extra-cache-section")
    }

    @ViewBuilder
    private func extraCacheRow(
        _ kind: RestoreBundleExtraCacheKind
    ) -> some View {
        let items = extraCache?.items(for: kind) ?? []
        let bytes = extraCache?.totalBytes(for: kind) ?? 0
        let state = Track2CleanupExtraCachePresentation.state(
            for: kind, result: extraCache)
        let coolingRemaining = Track2CleanupExtraCachePresentation
            .coolingRemainingSeconds(items: items, now: coolingTickNow)
        // 受限 / 未知 / 不完整 / 冷却中：一律不可勾选，绝不提示「可清理」。
        let selectable = Track2CleanupExtraCachePresentation.allowsSelection(
            for: kind,
            items: items,
            now: coolingTickNow,
            permissionDeniedKinds: extraCache?.permissionDeniedKinds ?? [],
            incompleteKinds: extraCache?.incompleteKinds ?? [],
            unknownKinds: extraCache?.unknownKinds ?? [])
        let bytesText = state == .normal
            ? ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            : "—"
        let selected = selectedExtraKinds.contains(kind)
        VStack(alignment: .leading, spacing: 2) {
            Toggle(isOn: Binding(
                get: { selected },
                set: { on in
                    if on, selectable {
                        selectedExtraKinds.insert(kind)
                    } else {
                        selectedExtraKinds.remove(kind)
                    }
                })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t(kind.displayName))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(state == .normal
                            ? Color.primary : Color.orange)
                    Text(kind.locationHint)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Text(Track2CleanupExtraCachePresentation.statusLine(
                        state: state,
                        itemCount: items.count,
                        bytesText: bytesText,
                        coolingRemainingSeconds: coolingRemaining))
                        .font(.system(size: 10))
                        .foregroundStyle(state == .normal
                            ? Color.secondary : Color.orange)
                        .accessibilityIdentifier(
                            "r1132-extra-cache-status-\(kind.rawValue)")
                }
            }
            .toggleStyle(.checkbox)
            .disabled(!selectable || isExtraDeleting)
            .accessibilityIdentifier("r1132-extra-cache-toggle-\(kind.rawValue)")
            switch state {
            case .permissionDenied:
                Text(L10n.t("访问受限：不提供勾选清理（请先授权）。"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(
                        "r1132-extra-cache-permission-\(kind.rawValue)")
            case .unknown:
                Text(L10n.t("盘点结果未知：暂不提供勾选清理。"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(
                        "r1132-extra-cache-unknown-\(kind.rawValue)")
            case .incomplete:
                Text(L10n.t("盘点不完整：暂不提供勾选清理（体积未知）。"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(
                        "r1132-extra-cache-incomplete-\(kind.rawValue)")
            case .normal:
                if let coolingText = Track2CleanupExtraCachePresentation
                    .coolingDisplayText(items: items, now: coolingTickNow) {
                    Text(L10n.t(coolingText))
                        .font(.system(size: 9.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(
                            "r1132-extra-cache-cooling-\(kind.rawValue)")
                }
            }
        }
    }

    /// R11.32A5（Track 2）：受限目录的独立横幅（提示访问受限 + 授权指引），
    /// 与主 Configurator 区块的权限横幅分开，避免把「可清理」误导给受限目录。
    private func extraCachePermissionBanner(
        _ result: RestoreBundleExtraCacheScanResult
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "lock.trianglebadge.exclamationmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("部分缓存目录访问受限，当前无法盘点或清理。"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.orange)
                Text(L10n.t(
                    result.permissionDeniedReason
                        ?? Track2CleanupTransparencyCopy
                            .extraCachePermissionFallbackReason))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button(L10n.t("前往系统设置授权（完全磁盘访问）")) {
                openFullDiskAccessSettings()
            }
            .buttonStyle(.borderless)
            .font(.system(size: 9.5))
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.orange.opacity(0.10)))
        .accessibilityIdentifier("r1132-extra-cache-permission-banner")
    }

    // MARK: - R11.32A5（Track 2）冷却期可见 + 归零仅重新核验

    private var coolingSummary: Track2CleanupCoolingCountdown.Summary? {
        guard let result = scanResult else { return nil }
        let summary = Track2CleanupCoolingCountdown.make(
            rejections: result.rejections,
            scannedAt: result.scannedAt,
            now: coolingTickNow)
        return summary.entries.isEmpty ? nil : summary
    }

    /// 额外缓存仍在冷却期的最早剩余秒数（`nil` = 没有未来到期项）。
    private var extraCacheEarliestCoolingRemaining: Int? {
        guard let extraCache else { return nil }
        return Track2CleanupExtraCachePresentation.coolingRemainingSeconds(
            items: extraCache.items, now: coolingTickNow)
    }

    private var hasCoolingTicker: Bool {
        (coolingSummary?.entries.isEmpty == false)
            || extraCacheEarliestCoolingRemaining != nil
    }

    /// 扫描/盘点结果变化时重启倒计时任务；同一快照内每秒只更新刻度。
    private var coolingCountdownKey: String {
        let main = scanResult.map {
            "\($0.scannedAt.timeIntervalSince1970)|\($0.rejections.count)"
        } ?? "none"
        let extra = extraCache?.scannedAt.map {
            "\($0.timeIntervalSince1970)"
        } ?? "none"
        return main + "#" + extra
    }

    private func runCoolingCountdown() async {
        guard hasCoolingTicker else { return }
        while !Task.isCancelled {
            coolingTickNow = Date()
            let mainRemaining = coolingSummary?.earliestRemainingSeconds
            let extraHasDeadline = extraCache?.items.contains {
                $0.coolingDeadline != nil
            } ?? false
            let extraRemaining = extraCacheEarliestCoolingRemaining
            if let mainRemaining, mainRemaining <= 0 {
                revalidateCoolingIfNeeded()
                return
            }
            if extraHasDeadline, extraRemaining == nil {
                revalidateExtraCacheCoolingIfNeeded()
                return
            }
            if mainRemaining == nil, !extraHasDeadline { return }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    /// 归零只触发一次重新核验；同一快照/同一剩余秒数不重复扫描，绝不自动解锁。
    private func revalidateCoolingIfNeeded() {
        guard let summary = coolingSummary else { return }
        guard Track2CleanupCoolingCountdown.revalidationRequired(
            summary: summary,
            isScanning: isScanning || isExtraScanning,
            isDeleting: isDeleting || isExtraDeleting) else { return }
        let signature = summary.entries
            .map { "\($0.id):\($0.remainingSeconds)" }
            .joined(separator: "|")
        guard lastCoolingRevalidationSignature != signature else { return }
        lastCoolingRevalidationSignature = signature
        scan()
        Task { await refreshExtraCaches() }
    }

    /// 额外缓存冷却归零：只重新盘点（复核新冷却/身份），绝不自动勾选或删除。
    private func revalidateExtraCacheCoolingIfNeeded() {
        guard let extraCache, extraCache.scannedAt != nil else {
            return
        }
        guard !isExtraScanning, !isDeleting, !isExtraDeleting else {
            return
        }
        let hasDeadline = extraCache.items.contains {
            $0.coolingDeadline != nil
        }
        guard hasDeadline else { return }
        guard extraCacheEarliestCoolingRemaining == nil else { return }
        // 签名只取条目名 + 到期时刻（不含 scannedAt）：刷新后若到期时刻未变，
        // 说明只是复核同一结果，绝不再次触发盘点（避免循环扫描）。
        let signature = extraCache.items
            .compactMap { item -> String? in
                guard let deadline = item.coolingDeadline else { return nil }
                return "\(item.name)|\(deadline.timeIntervalSince1970)"
            }
            .joined(separator: "|")
            + "|count=\(extraCache.items.count)"
        guard lastExtraCacheRevalidationSignature != signature else {
            return
        }
        lastExtraCacheRevalidationSignature = signature
        Task { await refreshExtraCaches() }
    }

    @ViewBuilder
    private func coolingSummaryRow(
        _ summary: Track2CleanupCoolingCountdown.Summary
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "clock.badge.exclamationmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.orange)
                Text(L10n.t("冷却期目录") + " · "
                     + "\(summary.entries.count)" + L10n.t(" 项")
                     + " · " + L10n.t("最早剩余 ")
                     + "\(summary.earliestRemainingSeconds ?? 0)"
                     + L10n.t(" 秒"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.orange)
                Spacer(minLength: 4)
                Button(L10n.t(showCoolingDetails
                              ? "收起冷却明细" : "展开冷却明细")) {
                    showCoolingDetails.toggle()
                }
                .buttonStyle(.borderless)
                .font(.system(size: 9.5, weight: .medium))
                .accessibilityIdentifier("r10-cache-cooling-toggle")
            }
            .accessibilityIdentifier("r10-cache-cooling-summary")
            if showCoolingDetails {
                ForEach(summary.entries) { entry in
                    HStack(spacing: 6) {
                        Text(entry.name)
                            .font(.system(size: 9.5, design: .monospaced))
                            .lineLimit(1)
                        Text(L10n.t("剩余 ") + "\(entry.remainingSeconds)"
                             + L10n.t(" 秒"))
                            .font(.system(size: 9.5))
                            .foregroundStyle(.orange)
                        Spacer(minLength: 0)
                    }
                }
                .accessibilityIdentifier("r10-cache-cooling-details")
            }
            Text(L10n.t("倒计时归零只会重新核验冷却状态，不会自动解锁或删除。"))
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.orange.opacity(0.08)))
    }

    // MARK: - R11.32A5（Track 2）无 restore_bundle_* 但额外缓存占用引导

    private func extraOnlyGuidanceText(
        _ result: RestoreBundleScanResult
    ) -> String? {
        guard let extraCache else { return nil }
        guard Track2CleanupExtraOnlyGuidance.shouldShow(
            hasRestoreBundleCandidates: !result.candidates.isEmpty,
            hasExtraCacheItems: !extraCache.items.isEmpty) else { return nil }
        let bytes = extraCache.items.reduce(Int64(0)) {
            $0 + $1.sizeEstimate.allocatedBytes
        }
        let text = ByteCountFormatter.string(
            fromByteCount: bytes, countStyle: .file)
        return Track2CleanupExtraOnlyGuidance.message(extraBytesText: text)
    }

    private func extraOnlyGuidanceRow(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "arrow.down.right.circle")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.orange)
            Text(L10n.t(text))
                .font(.system(size: 10))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.orange.opacity(0.08)))
        .accessibilityIdentifier("r1132-cleanup-extra-only-guidance")
    }

    private var extraCacheConfirmMessage: String {
        guard let extraCache else { return L10n.t("没有可清理项。") }
        let chosen = extraCache.items.filter {
            selectedExtraKinds.contains($0.kind)
        }
        let lines = chosen.prefix(8).map {
            $0.url.path + "  ("
                + ByteCountFormatter.string(
                    fromByteCount: $0.sizeEstimate.allocatedBytes,
                    countStyle: .file) + ")"
        }
        return (lines.joined(separator: "\n")
                + (chosen.count > 8 ? "\n…" : "")
                + "\n\n" + L10n.t("此操作不可撤销。")
                + "\n" + L10n.t(
                    "删除前会重新核验 600 秒冷却、进程/操作/恢复占用与缓存身份；任何一项不安全即拒绝。"))
    }

    private func refreshExtraCaches() async {
        guard !isExtraScanning else { return }
        isExtraScanning = true
        let result = await cleaner.scanExtraCaches()
        extraCache = Track2CleanupTransparencyFixture.applyingExtra(
            result,
            fixture: Track2CleanupTransparencyFixture.resolve(
                environment: ProcessInfo.processInfo.environment,
                isFixtureActive: UIFixture.isActive),
            now: Date())
        // 受限/未知/不完整/冷却中的类别不允许被选中（含上一轮遗留选择）。
        selectedExtraKinds = selectedExtraKinds.filter { kind in
            guard let extraCache else { return false }
            return Track2CleanupExtraCachePresentation.allowsSelection(
                for: kind,
                items: extraCache.items(for: kind),
                now: Date(),
                permissionDeniedKinds: extraCache.permissionDeniedKinds,
                incompleteKinds: extraCache.incompleteKinds,
                unknownKinds: extraCache.unknownKinds)
        }
        isExtraScanning = false
    }

    private func performExtraCacheDeletion() async {
        guard let extraCache, !selectedExtraKinds.isEmpty,
              !isExtraDeleting else { return }
        // R11.32A5（Track 2）：二次确认后仍要过同一 UI 门禁——
        // 快照缺失/过期、扫描/删除进行中、进程/操作/Restore 占用一律拒绝。
        if let blocked = extraCacheDeletionGateDecision {
            showsExtraConfirmation = false
            extraFeedback = L10n.t(blocked.message)
            return
        }
        let chosen = extraCache.items.filter {
            selectedExtraKinds.contains($0.kind)
        }
        guard !chosen.isEmpty else {
            showsExtraConfirmation = false
            extraFeedback = L10n.t("所选类别当前没有可清理条目。")
            return
        }
        isExtraDeleting = true
        extraFeedback = ""
        let report = await cleaner.deleteExtraCachesAsync(chosen)
        extraFeedback = report.summary
        selectedExtraKinds.removeAll()
        isExtraDeleting = false
        await refreshExtraCaches()
    }

    /// R11.32A5（Track 2）：额外缓存删除按钮/二次确认共用的 fail-closed 门禁。
    private var extraCacheDeletionGateDecision:
        RestoreCacheCleanupDangerGate.Block? {
        Track2CleanupExtraCacheGate.decision(
            extraCache: extraCache,
            mainScanResult: scanResult,
            isScanning: isScanning || isExtraScanning,
            isDeleting: isDeleting || isExtraDeleting,
            isTerminating: isTerminatingOccupancy,
            restoreActive: restore.isRestoreTaskActive,
            operationBusy: ActiveOperationCoordinator.shared.isBusy,
            now: Date())
    }

    // MARK: - R11.30（P1-1）进程占用安全出口

    /// 占用门禁三连：恢复任务 / 其他操作 / 未知刷机事务。
    ///
    /// R11.32A4（Track 3 / GPT #10）：渲染期只读**后台已发布的安全快照**
    /// （`scanResult.restoreGate` + 内存会话状态），绝不同步
    /// `hasUnknownTransaction()` 探测事务目录；初始态/刷新中/过期一律 fail-closed。
    private var occupancyTerminationGateDecision:
        RestoreCacheCleanupDangerGate.Block? {
        RestoreCacheCleanupDangerGate.occupancyTerminationDecision(
            snapshot: scanResult,
            isScanning: isScanning,
            isDeleting: isDeleting,
            isTerminating: isTerminatingOccupancy,
            restoreActive: restore.isRestoreTaskActive,
            operationBusy: ActiveOperationCoordinator.shared.isBusy,
            now: Date())
    }

    private var occupancyTerminationGateReason: String? {
        occupancyTerminationGateDecision?.message
    }

    private var occupancyProcessNames: [String] {
        if case let .active(names) = scanResult?.processGate {
            return names
        }
        return []
    }

    private var showsOccupancyTerminationButton: Bool {
        ConfiguratorOccupancyTerminator.hasWhitelistedTarget(
            in: occupancyProcessNames)
    }

    private func terminateOccupancyProcesses() async {
        guard !isTerminatingOccupancy, !isScanning, !isDeleting else { return }
        // R11.32A4（Track 3 / GPT #10）：临动作再查放到后台（`/bin/ps` 与事务
        // 目录探测都不在主线程跑）；渲染期只读已发布快照，绝不在这里同步探测。
        let liveUnknownTransaction = await Task.detached(
            priority: .userInitiated
        ) {
            RestoreProcessLease.shared.hasUnknownTransaction()
        }.value
        if let reason = ConfiguratorOccupancyTerminator.gateReason(
            restoreActive: restore.isRestoreTaskActive,
            operationBusy: ActiveOperationCoordinator.shared.isBusy,
            unknownTransaction: liveUnknownTransaction) {
            terminationFeedback = reason
            return
        }
        if let reason = occupancyTerminationGateReason {
            terminationFeedback = reason
            return
        }
        isTerminatingOccupancy = true
        terminationFeedback = ""
        let report = await ConfiguratorOccupancyTerminator
            .terminateWhitelistedProcesses(
                restoreGate: { RestoreBundleRestoreGateEvaluator.live() })
        terminationFeedback = report.summary
        isTerminatingOccupancy = false
        // 结束后短暂等待（执行器内部已等待），再自动重新扫描刷新占用。
        scan()
    }

    // MARK: - 区块一：Configurator restore_bundle_* 与 TemporaryItems 残留
    //
    // R11.31.20（C6）：信息架构重排（纯展示层，不动任何删除路径/门禁）：
    // - 三个高频操作（刷新占用 / 结束相关进程并刷新 / 一键清理残留）
    //   前移到区块顶部；
    // - 每个父目录默认折叠为一行摘要（名称/状态/候选数/体积），点按后才
    //   展开完整路径与候选行；
    // - 已拒绝项、门禁/授权详情、清理范围说明进二级折叠。
    // 三连门禁（`ConfiguratorOccupancyTerminator.gateReason(...)`）与全部
    // accessibilityIdentifier 保持原样。

    private var configuratorResidueSection: some View {
        GroupBox(L10n.t("Configurator 临时目录残留（restore_bundle_*）")) {
            VStack(alignment: .leading, spacing: 10) {
                highFrequencyActionRow
                if let result = scanResult {
                    Text(cleanupBlockedReason(result))
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(
                            "r10-cache-cleanup-blocked-reason")
                }
                occupancyGateFeedback
                if let result = scanResult, hasPermissionLimitation(result) {
                    permissionBanner()
                }
                if let result = scanResult {
                    Text(usageText(result))
                        .font(.system(size: 11, weight: .medium))
                        .accessibilityIdentifier("r10-cache-usage")
                    // R11.32A5（Track 2）：冷却期目录不再隐藏进默认折叠，
                    // 摘要行直接提示剩余冷却时间并可展开；归零仅重新核验。
                    if let cooling = coolingSummary, !cooling.entries.isEmpty {
                        coolingSummaryRow(cooling)
                    }
                    // R11.32A5（Track 2）：顶部无 restore_bundle_* 但额外缓存
                    // 仍占用时给出明确引导，绝不伪造「已清理干净」。
                    if let guidanceText = extraOnlyGuidanceText(result) {
                        extraOnlyGuidanceRow(guidanceText)
                    }
                    pathSummaryHeader(result)
                    ForEach(result.parents, id: \.parent.id) { observation in
                        parentRow(observation, result: result)
                    }
                    if !result.rejections.isEmpty {
                        rejectionDisclosure(result.rejections)
                    }
                    if result.rejections.contains(where: {
                        $0.reason == .modificationTimeUnknown
                    }) {
                        Text(L10n.t("部分候选无法确认冷却状态（遍历上限/预算/读取失败），已按不可删除处理。"))
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    detailsDisclosure(result)
                } else if !isScanning {
                    Text(L10n.t("等待扫描…"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                if isDeleting {
                    // R11.31.11：删除已移到后台线程，主线程只负责进度与反馈。
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(L10n.t("正在后台删除临时目录…（主线程保持可响应）"))
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityIdentifier("r11-cache-deleting-progress")
                    Text(L10n.t("清理执行中：已独占 Restore 租约，期间新的 MRA Restore 启动会被拒绝。"))
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("r11-cache-exclusion-active")
                }
                if !feedback.isEmpty {
                    Text(feedback)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("r10-cache-feedback")
                }
            }
            .padding(8)
        }
    }

    /// R11.31.20（C6）：高频操作条（刷新 / 结束占用 / 一键清理）。
    /// 顺序与 identifier 由 `RestoreCacheCleanupLayout` 锁定。
    private var highFrequencyActionRow: some View {
        HStack(spacing: 8) {
            Button(L10n.t("刷新占用")) { scan() }
                .disabled(isScanning || isDeleting)
                .accessibilityIdentifier(
                    RestoreCacheCleanupLayout.refreshIdentifier)
            if showsOccupancyTerminationButton {
                Button(L10n.t("结束相关进程并刷新")) {
                    Task { await terminateOccupancyProcesses() }
                }
                .disabled(isScanning || isDeleting
                          || isTerminatingOccupancy
                          || occupancyTerminationGateReason != nil)
                .help(occupancyTerminationGateReason
                      ?? L10n.t("只温和退出 Apple Configurator，并对 DeviceService / SmartHubService 发送 TERM；不会触碰 cfgutil、AMRestore、usbd 或系统常驻更新服务。"))
                .accessibilityIdentifier(
                    RestoreCacheCleanupLayout.terminateIdentifier)
            }
            if let result = scanResult {
                Button(role: .destructive) {
                    pendingDeletion = .batch
                } label: {
                    Text(L10n.t("一键清理残留")
                         + (result.candidates.isEmpty
                            ? "" : "（\(result.candidates.count)）"))
                }
                .disabled(!result.allowsDeletion
                          || deletionGateDecision != nil
                          || result.candidates.isEmpty || isDeleting)
                .accessibilityIdentifier(
                    RestoreCacheCleanupLayout.batchDeleteIdentifier)
            }
            if isScanning || isDeleting || isTerminatingOccupancy
                || isMeasuringSizes {
                ProgressView().controlSize(.small)
            }
            Spacer()
        }
    }

    /// R11.30（P1-1）：进程占用导致清理置灰时的安全出口反馈。
    @ViewBuilder
    private var occupancyGateFeedback: some View {
        if showsOccupancyTerminationButton {
            if let reason = occupancyTerminationGateReason {
                Text(L10n.t(reason))
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(
                        RestoreCacheCleanupLayout.terminateGateIdentifier)
            }
            if !terminationFeedback.isEmpty {
                Text(terminationFeedback)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(
                        RestoreCacheCleanupLayout.terminateFeedbackIdentifier)
            }
        }
    }

    private func pathSummaryHeader(
        _ result: RestoreBundleScanResult
    ) -> some View {
        HStack(spacing: 6) {
            Text(L10n.t("路径摘要（默认折叠，点按展开）"))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text("\(result.parents.count)" + L10n.t(" 个根目录"))
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
            Spacer()
            Button(L10n.t(allParentsExpanded ? "全部收起" : "全部展开")) {
                toggleAllParents()
            }
            .buttonStyle(.borderless)
            .font(.system(size: 10, weight: .medium))
            .accessibilityIdentifier(
                RestoreCacheCleanupLayout.expandAllIdentifier)
        }
        .accessibilityIdentifier(
            RestoreCacheCleanupLayout.pathSummaryHeaderIdentifier)
    }

    private var allParentsExpanded: Bool {
        guard let result = scanResult, !result.parents.isEmpty else {
            return false
        }
        let expanded = expandedParentKeys
        return result.parents.allSatisfy {
            expanded.contains($0.parent.id.rawValue)
        }
    }

    private func toggleAllParents() {
        guard let result = scanResult else { return }
        if allParentsExpanded {
            expandedParentKeys.removeAll()
        } else {
            expandedParentKeys = Set(result.parents.map {
                $0.parent.id.rawValue
            })
        }
    }

    private func toggleParent(_ id: RestoreBundleParentID) {
        let key = id.rawValue
        if expandedParentKeys.contains(key) {
            expandedParentKeys.remove(key)
        } else {
            expandedParentKeys.insert(key)
        }
    }

    @ViewBuilder
    private func rejectionDisclosure(
        _ rejections: [RestoreBundleRejection]
    ) -> some View {
        DisclosureGroup(isExpanded: $showRejections) {
            rejectionList(rejections)
                .padding(.top, 4)
        } label: {
            Text(L10n.t("已拒绝：")
                 + "\(rejections.count)"
                 + L10n.t(" 项（非白名单/符号链接/异属主/冷却中/状态未知）"))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.orange)
        }
        .accessibilityIdentifier(
            RestoreCacheCleanupLayout.rejectionsDisclosureIdentifier)
    }

    @ViewBuilder
    private func detailsDisclosure(_ result: RestoreBundleScanResult) -> some View {
        DisclosureGroup(isExpanded: $showDetails) {
            VStack(alignment: .leading, spacing: 8) {
                gateText(result)
                guidanceView(result.guidance)
                Text(L10n.t(
                    "只扫描三个精确临时目录的直接子项 restore_bundle_*，并单列扫描 DeviceService/Data/tmp/TemporaryItems 内可识别的恢复残留（PersonalizedBundleRestore、UUID 临时目录）；普通用户权限，绝不递归、绝不走 root，也不会触碰 IPSW、Blueprints、客户数据、MRA 预热包、MRA 在制任务目录或原始日志归档。TemporaryItems 内无法识别的条目一律保留并提示，绝不清空整个 Data/tmp。"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(L10n.t(
                    "删除为永久删除，不会进入废纸篓；删除前会再次检查进程/操作锁、恢复租约与在制事务、10 分钟冷却期和 dev/inode，任何一项不安全即拒绝。本区块只删除 Configurator 临时残留，不会删除 MRA 预热包、MRA 在制任务目录或原始日志归档。"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)
        } label: {
            Text(L10n.t("门禁、授权与清理范围说明"))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier(
            RestoreCacheCleanupLayout.detailsDisclosureIdentifier)
    }

    /// R11.31.20（C6）：父目录折叠摘要。默认折叠；展开后才显示完整路径、
    /// 候选行与 TemporaryItems 明细。删除入口与门禁判定完全不变。
    @ViewBuilder
    private func parentRow(
        _ observation: RestoreBundleParentObservation,
        result: RestoreBundleScanResult
    ) -> some View {
        let parentID = observation.parent.id
        let expanded = RestoreCacheCleanupLayout.isParentExpanded(
            parentID.rawValue, expanded: expandedParentKeys)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    toggleParent(parentID)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: expanded
                              ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 9)
                        Text(L10n.t(parentID.displayName))
                            .font(.system(size: 10.5, weight: .medium))
                        Text(statusText(observation.status))
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                        Text(parentSummaryLine(observation))
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(
                    RestoreCacheCleanupLayout.parentSummaryIdentifier(
                        parentID.rawValue))
                if observation.status == .permissionDenied {
                    Button(L10n.t("前往系统设置授权（完全磁盘访问）")) {
                        openFullDiskAccessSettings()
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 9.5))
                }
            }
            if expanded {
                Text(observation.parent.url.path)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .textSelection(.enabled)
                ForEach(observation.candidates, id: \.url.path) { candidate in
                    candidateRow(candidate, result: result)
                }
                if let temporaryItems = observation.temporaryItems {
                    temporaryItemsRow(temporaryItems, result: result)
                }
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.secondary.opacity(0.05)))
    }

    /// 折叠摘要行：候选数 + 已测体积（仍在统计时如实标注）。
    private func parentSummaryLine(
        _ observation: RestoreBundleParentObservation
    ) -> String {
        let candidates = observation.allCandidates
        guard !candidates.isEmpty else { return L10n.t("无可识别残留") }
        var pieces = ["\(candidates.count)" + L10n.t(" 项")]
        let measured = candidates.filter { $0.sizeMeasured }
        if measured.count == candidates.count {
            let bytes = measured.reduce(Int64(0)) {
                $0 + $1.sizeEstimate.logicalBytes
            }
            pieces.append(sizeText(bytes))
        } else {
            pieces.append(L10n.t("统计中…"))
        }
        return pieces.joined(separator: " · ")
    }

    // MARK: - R11.31.10：单列 TemporaryItems（精确目录，未知条目只保留）

    @ViewBuilder
    private func temporaryItemsRow(
        _ temporaryItems: RestoreBundleTemporaryItemsObservation,
        result: RestoreBundleScanResult
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "folder.badge.questionmark")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                Text(L10n.t("TemporaryItems（精确单列，仅删可识别残留）"))
                    .font(.system(size: 10, weight: .medium))
                Spacer()
                Text(statusText(temporaryItems.status))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
            }
            Text(temporaryItems.url.path)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .textSelection(.enabled)
            ForEach(temporaryItems.candidates, id: \.url.path) { candidate in
                candidateRow(candidate, result: result)
            }
            if !temporaryItems.protectedEntries.isEmpty {
                Text(L10n.t("已保留 ")
                     + "\(temporaryItems.protectedEntries.count)"
                     + L10n.t(" 个无法识别的临时条目（绝不删除）：")
                     + protectedNamesSummary(temporaryItems.protectedEntries))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("r11-cache-temporary-items-unknown")
            }
        }
        .padding(5)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.secondary.opacity(0.06)))
        .accessibilityIdentifier("r11-cache-temporary-items")
    }

    private func protectedNamesSummary(
        _ entries: [RestoreBundleProtectedEntry]
    ) -> String {
        let names = entries.prefix(6).map { entry in
            entry.isDirectory ? entry.name + "/" : entry.name
        }
        return names.joined(separator: "、")
            + (entries.count > 6 ? L10n.t("…（其余略）") : "")
    }

    private func candidateRow(
        _ candidate: RestoreBundleCandidate,
        result: RestoreBundleScanResult
    ) -> some View {
        let status = deletionStatus(result)
        return HStack(spacing: 6) {
            Circle()
                .fill(candidateStatusColor(status))
                .frame(width: 6, height: 6)
            Text(candidate.name)
                .font(.system(size: 9.5, design: .monospaced))
                .lineLimit(1)
            if candidate.kind == .temporaryItemsKnownResidual {
                Text(L10n.t("临时残留"))
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            Text(candidateStatusText(status))
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(candidateStatusColor(status))
            Spacer()
            Text(candidateSizeSummary(candidate))
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(L10n.t("递归统计的真实逻辑体积与已分配磁盘字节；估算值会明确标注。"))
                .accessibilityIdentifier("r11-cache-size-row")
            Button(L10n.t("删除")) {
                pendingDeletion = .row(candidate)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(Color.red)
            .disabled(!result.allowsDeletion
                      || deletionGateDecision != nil || isDeleting)
            .accessibilityIdentifier(
                "r10-cache-row-delete-\(candidate.name)")
        }
    }

    @ViewBuilder
    private func rejectionList(_ rejections: [RestoreBundleRejection]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L10n.t("已拒绝：")
                 + "\(rejections.count)"
                 + L10n.t(" 项（非白名单/符号链接/异属主/冷却中/状态未知）"))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.orange)
            ForEach(Array(rejections.enumerated()), id: \.offset) { _, rejection in
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 5, height: 5)
                    Text(rejection.name)
                        .font(.system(size: 9.5, design: .monospaced))
                        .lineLimit(1)
                    Text(rejectionReasonText(rejection.reason))
                        .font(.system(size: 9.5))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                    Spacer()
                }
            }
        }
    }

    private func deletionStatus(
        _ result: RestoreBundleScanResult
    ) -> RowDeletionStatus {
        switch result.operationGate {
        case .busy(let operation):
            return .operationBlocked(operation)
        case .idle:
            break
        }
        switch result.processGate {
        case .clear:
            break
        case .active(let names):
            return .processBlocked(names.joined(separator: ", "))
        case .unknown:
            return .gateUnknown
        }
        if case .clear = result.restoreGate {
            return .deletable
        }
        return .restoreBlocked(
            result.restoreGate.blockingReason
                ?? L10n.t("恢复状态未知（禁止删除）"))
    }

    private func candidateStatusText(_ status: RowDeletionStatus) -> String {
        switch status {
        case .deletable: return L10n.t("可删除")
        case .processBlocked(let names): return L10n.t("进程占用：") + names
        case .operationBlocked(let operation): return L10n.t("操作占用：") + operation
        case .restoreBlocked(let reason): return L10n.t("恢复占用：") + reason
        case .gateUnknown: return L10n.t("状态未知（禁止删除）")
        }
    }

    private func candidateStatusColor(_ status: RowDeletionStatus) -> Color {
        switch status {
        case .deletable: return Color.green
        case .gateUnknown: return Color.orange
        case .processBlocked, .operationBlocked, .restoreBlocked: return Color.orange
        }
    }

    private func rejectionReasonText(_ reason: RestoreBundleRejectionReason) -> String {
        switch reason {
        case .nameMismatch: return L10n.t("名称不在白名单")
        case .notDirectChild: return L10n.t("不是直接子项")
        case .symbolicLink: return L10n.t("符号链接（拒绝跟随）")
        case .notDirectory: return L10n.t("不是目录")
        case .foreignOwner(let uid, let expected):
            return L10n.t("异属主：") + "\(uid) ≠ \(expected)"
        case .cooling(let remainingSeconds):
            return L10n.t("冷却中（剩余 ")
                + "\(max(0, remainingSeconds))"
                + L10n.t(" 秒）")
        case .modificationTimeUnknown: return L10n.t("冷却状态未知")
        case .permissionDenied: return L10n.t("权限受限")
        case .unreadable(let code): return L10n.t("读取失败：") + "errno \(code)"
        case .protectedMRAArtifact:
            return L10n.t("MRA 自身目录（在制任务/原始日志归档），绝不触碰")
        }
    }

    private func usageText(_ result: RestoreBundleScanResult) -> String {
        if result.hasUnmeasuredSizes {
            return L10n.t("残留体积：后台统计中…")
                + L10n.t(" · 可删除 ")
                + "\(result.candidates.count)"
                + L10n.t(" 项")
        }
        return L10n.t("残留逻辑体积：")
            + sizeText(result.totalLogicalBytes)
            + L10n.t(" · 已分配磁盘：")
            + sizeText(result.totalAllocatedBytes)
            + L10n.t(" · 可删除 ")
            + "\(result.candidates.count)"
            + L10n.t(" 项")
            + (result.noteAboutUnreadableOrEstimate)
    }

    private func gateText(_ result: RestoreBundleScanResult) -> some View {
        let text: String
        switch result.processGate {
        case .clear:
            // R11.32A3（P2）：移除过时的系统常驻更新服务提法
            // （该服务不在清理门禁集合内；见 Fix 2.1）。
            text = L10n.t("进程门禁：无 Configurator/cfgutil/XPC DeviceService/AMRestore/mra-deep-restore-helper 活跃进程。")
        case .active(let names):
            text = L10n.t("检测到 ")
                + humanProcessNames(names)
                + L10n.t(" 正在运行，请先退出 Apple Configurator 后即可清理")
        case .unknown: text = L10n.t("进程门禁：无法确认；已按保守策略禁用删除。")
        }
        return Text(text
                    + "\n" + operationGateText(result.operationGate)
                    + "\n" + restoreGateText(result.restoreGate))
            .font(.system(size: 10.5))
            .foregroundStyle(result.allowsDeletion ? Color.secondary : Color.orange)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("r11-cache-restore-gate")
    }

    private func operationGateText(_ gate: RestoreBundleOperationGate) -> String {
        switch gate {
        case .idle: return L10n.t("操作门禁：App 当前空闲。")
        case .busy(let operation): return L10n.t("操作门禁：锁定（") + operation + L10n.t("）。")
        }
    }

    private func restoreGateText(_ gate: RestoreBundleRestoreGate) -> String {
        switch gate {
        case .clear:
            return L10n.t("恢复门禁：无活跃 Restore 租约/在制事务/UNKNOWN。")
        case .leaseActive(let reason),
             .transactionInProgress(let reason),
             .unknownTransaction(let reason),
             .inspectionFailed(let reason):
            return L10n.t("恢复门禁：") + reason
        }
    }

    @ViewBuilder
    private func guidanceView(_ guidance: RestoreBundleCleanerGuidance) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(guidance.title).font(.system(size: 10.5, weight: .medium))
            Text(guidance.detail)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if guidance.offersOpenFullDiskAccessSettings {
                Button(L10n.t("打开完全磁盘访问权限设置")) {
                    if let url = URL(
                        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.borderless)
            }
            if guidance.requiresRelaunchAfterGrant {
                // R11.32A5（Track 2）：`terminate(nil)` 只会退出应用，不会自动
                // 重启；文案必须如实告知「退出后手动重新打开」。
                HStack(spacing: 8) {
                    Text(L10n.t(Track2CleanupTransparencyCopy.relaunchExplanation))
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L10n.t(Track2CleanupTransparencyCopy.relaunchButtonTitle)) {
                        guard !ActiveOperationCoordinator.shared.isBusy else { return }
                        NSApplication.shared.terminate(nil)
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10))
                    .disabled(ActiveOperationCoordinator.shared.isBusy)
                    .accessibilityIdentifier("r11-cache-relaunch-manual")
                }
            }
        }
    }

    // MARK: - 区块二：MRA 预热包（可选、默认不勾选、独立释放）
    //
    // 真正的内容由 `PrewarmBundleSectionView` 提供；本页只负责把它与
    // Configurator 残留清理严格分开，任何批量删除入口都只接收
    // `RestoreBundleCleaner` 的候选。

    private var prewarmBundleSection: some View {
        PrewarmBundleCleanupSection()
    }

    // MARK: - 扫描 / 删除

    private func scan() {
        // R11.31.11：删除进行中禁止并发刷新/重扫。
        guard !isScanning, !isDeleting else { return }
        isScanning = true
        scanGeneration = RestoreCacheCleanupScanScheduler
            .nextGeneration(scanGeneration)
        let generation = scanGeneration
        feedback = ""
        measurementTask?.cancel()
        measurementTask = nil
        isMeasuringSizes = false
        // R11.32A3（P1-6 UI）：结构扫描（lstat/冷却判定）整体移入
        // `scanInBackground()` 的 Task.detached；主线程只负责「扫描中」状态。
        // 代次校验保证旧扫描不能覆盖删除后的新结果。
        scanTask?.cancel()
        scanTask = Task { @MainActor in
            let base = await cleaner.scanInBackground()
            guard RestoreCacheCleanupScanScheduler.shouldApply(
                scanGeneration: generation,
                currentGeneration: scanGeneration,
                isDeleting: isDeleting,
                isCancelled: Task.isCancelled) else {
                if generation == scanGeneration {
                    isScanning = false
                }
                return
            }
            scanResult = displayOnlyFixtureOverride(base)
            isScanning = false
            // R11.32A2（Fix 2.2）：刷新占用时同步刷新上方「相关进程」状态灯。
            NotificationCenter.default.post(
                name: .mraConfiguratorProcessStateDidChange, object: nil)
            startSizeMeasurement(for: base)
        }
    }

    /// D-03：后台递归统计候选目录树真实体积，完成后刷新列表与弹窗数据。
    private func startSizeMeasurement(for base: RestoreBundleScanResult) {
        measurementTask?.cancel()
        measurementTask = nil
        guard base.candidates.contains(where: { !$0.sizeMeasured }) else {
            isMeasuringSizes = false
            return
        }
        isMeasuringSizes = true
        measurementTask = Task { @MainActor in
            let measured = await cleaner.measuredScan(base)
            guard !Task.isCancelled else { return }
            scanResult = displayOnlyFixtureOverride(measured)
            isMeasuringSizes = false
            measurementTask = nil
        }
    }

    /// R11.30 截图夹具：仅在 `MRA_UI_FIXTURE_SCREEN=cleanup-occupancy` 的
    /// 截图进程内，把进程门禁呈现为「DeviceService / SmartHubService 占用」，
    /// 用于拍摄「结束相关进程并刷新」入口与禁用门禁。**不结束任何进程**，
    /// 也不改变扫描/删除逻辑或生产环境的真实门禁。
    private func displayOnlyFixtureOverride(
        _ value: RestoreBundleScanResult
    ) -> RestoreBundleScanResult {
        let occupancy: RestoreBundleScanResult
        if UIFixture.isActive,
           ProcessInfo.processInfo.environment["MRA_UI_FIXTURE_SCREEN"]
            == "cleanup-occupancy" {
            // 仅把进程门禁呈现为占用，不结束任何进程、不改扫描/删除逻辑。
            occupancy = RestoreBundleScanResult(
                scannedAt: value.scannedAt,
                parents: value.parents,
                processGate: .active(names: ["DeviceService", "SmartHubService"]),
                operationGate: value.operationGate,
                restoreGate: value.restoreGate,
                guidance: value.guidance)
        } else {
            occupancy = value
        }
        // R11.32A5（Track 2）：透明化截图夹具只改写展示数据。
        return Track2CleanupTransparencyFixture.applying(
            occupancy,
            fixture: Track2CleanupTransparencyFixture.resolve(
                environment: ProcessInfo.processInfo.environment,
                isFixtureActive: UIFixture.isActive),
            now: Date())
    }

    private var deletionDialogTitle: String {
        switch pendingDeletion {
        case .row?: return L10n.t("确认永久删除这个刷机缓存目录？")
        case .batch?, .none: return L10n.t("确认永久删除这些刷机缓存？")
        }
    }

    private var deletionDialogMessage: String {
        switch pendingDeletion {
        case .row(let candidate)?:
            return candidate.url.path
                + "  (" + candidateSizeSummary(candidate) + ")"
        case .batch?, .none:
            guard let result = scanResult else { return L10n.t("没有候选。") }
            let lines = result.candidates.prefix(12).map {
                $0.url.path + "  (" + candidateSizeSummary($0) + ")"
            }
            var message = lines.joined(separator: "\n")
                + (result.candidates.count > 12 ? "\n…" : "")
            if result.hasUnmeasuredSizes {
                message += "\n" + L10n.t("（体积仍在后台统计中，稍后自动刷新。）")
            }
            if !result.protectedTemporaryItems.isEmpty {
                message += "\n" + L10n.t("TemporaryItems 内 ")
                    + "\(result.protectedTemporaryItems.count)"
                    + L10n.t(" 个无法识别的条目将保留，不会删除。")
            }
            return message
        }
    }

    /// R11.32A4（Track 3 / GPT #10）：删除动作的唯一 UI 门禁（fail-closed）。
    /// 初始态 / 刷新中 / 不可读 / 过期快照一律阻断，绝不进入删除链路。
    private var deletionGateDecision: RestoreCacheCleanupDangerGate.Block? {
        RestoreCacheCleanupDangerGate.deletionDecision(
            snapshot: scanResult,
            isScanning: isScanning,
            isDeleting: isDeleting,
            isTerminating: isTerminatingOccupancy,
            now: Date())
    }

    private func performDeletion() {
        guard !isDeleting else { return }
        guard let request = pendingDeletion else { return }
        defer { pendingDeletion = nil }
        guard let result = scanResult, deletionGateDecision == nil else {
            feedback = deletionGateDecision?.message
                ?? L10n.t("当前存在活跃进程、恢复操作或未决刷机事务，已拒绝清理。")
            return
        }
        let candidates: [RestoreBundleCandidate]
        switch request {
        case .row(let candidate): candidates = [candidate]
        case .batch: candidates = result.candidates
        }
        measurementTask?.cancel()
        measurementTask = nil
        isMeasuringSizes = false
        // R11.32A3（P1-6 UI）：删除开始即作废所有在途结构扫描，
        // 避免旧扫描结果覆盖删除后的新状态。
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        scanGeneration = RestoreCacheCleanupScanScheduler
            .nextGeneration(scanGeneration)
        // R11.31.11：删除进行中锁定页面（防重复点击/并发刷新），进度可见。
        isDeleting = true
        feedback = L10n.t(
            "正在后台删除…（主线程保持可响应；已独占 Restore 租约）")
        Task { @MainActor in
            // R11.31.11：重型目录树递归删除已经搬到后台线程执行
            // （RestoreBundleCleaner `Task.detached(.userInitiated)`）；
            // 删除路径仍然只经由 RestoreBundleCleaner，清理器在删除期持有权威
            // Restore 租约，逐个复核门禁/冷却/dev-inode 并逐项反馈结果。
            let report = await cleaner.clean(candidates)
            feedback = report.detailedSummaryText
            isDeleting = false
            // 完成后回到 @MainActor 刷新列表与真实体积统计；刷新同样在
            // 后台结构扫描 + 代次校验，绝不回退到同步主线程扫描。
            scanGeneration = RestoreCacheCleanupScanScheduler
                .nextGeneration(scanGeneration)
            let generation = scanGeneration
            let rescanned = await cleaner.scanInBackground()
            guard RestoreCacheCleanupScanScheduler.shouldApply(
                scanGeneration: generation,
                currentGeneration: scanGeneration,
                isDeleting: isDeleting,
                isCancelled: Task.isCancelled) else { return }
            scanResult = displayOnlyFixtureOverride(rescanned)
            startSizeMeasurement(for: rescanned)
        }
    }

    private func permissionBanner() -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.trianglebadge.exclamationmark")
            Text(L10n.t("权限受限：请在系统设置中授予完全磁盘访问权限，然后退出并手动重新打开。"))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.orange)
            Button(L10n.t("前往系统设置授权（完全磁盘访问）")) {
                openFullDiskAccessSettings()
            }
            .buttonStyle(.borderless)
            // R11.32A5（Track 2）：仅退出、不自动重启，文案如实反映。
            Button(L10n.t(Track2CleanupTransparencyCopy.relaunchButtonTitle)) {
                guard !ActiveOperationCoordinator.shared.isBusy else { return }
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.borderless)
            .disabled(ActiveOperationCoordinator.shared.isBusy)
            .accessibilityIdentifier("r11-cache-permission-relaunch-manual")
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.orange.opacity(0.10)))
        .accessibilityIdentifier("r11-cache-permission-banner")
    }

    private func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    private func hasPermissionLimitation(_ result: RestoreBundleScanResult) -> Bool {
        result.parents.contains { $0.status == .permissionDenied }
            || result.temporaryItemsObservation?.status == .permissionDenied
            || result.rejections.contains { $0.reason == .permissionDenied }
    }

    private func cleanupBlockedReason(_ result: RestoreBundleScanResult) -> String {
        if result.candidates.isEmpty {
            if hasPermissionLimitation(result) {
                return L10n.t("请先授予完全磁盘访问权限；当前没有可删除的临时残留。")
            }
            return L10n.t("当前没有可删除的 Configurator 临时残留。")
        }
        if hasPermissionLimitation(result) {
            return L10n.t("请先授予完全磁盘访问权限。")
        }
        if case .active(let names) = result.processGate {
            return L10n.t("请先退出 Apple Configurator / 相关进程：")
                + humanProcessNames(names)
        }
        if case .busy(let operation) = result.operationGate {
            return L10n.t("请先结束当前刷机/诊断操作：") + operation
        }
        if let reason = result.restoreGate.blockingReason {
            return L10n.t("请先人工核实并结束 Restore 状态：") + reason
        }
        return result.allowsDeletion ? "" : L10n.t("当前门禁未通过，清理已禁用。")
    }

    private func humanProcessNames(_ names: [String]) -> String {
        let short = names.map { name -> String in
            let leaf = (name as NSString).lastPathComponent
            let cleaned = leaf
                .replacingOccurrences(of: "com.apple.configurator.xpc.", with: "")
                .replacingOccurrences(of: ".xpc", with: "")
            // R11.32A2（Fix 2.1）：永远展示真实进程名，绝不把系统常驻
            // MobileDeviceUpdater 改名为 DeviceService。
            return cleaned
        }
        return Array(Set(short)).sorted().joined(separator: "、")
    }

    private func candidateSizeSummary(
        _ candidate: RestoreBundleCandidate
    ) -> String {
        guard candidate.sizeMeasured else {
            return L10n.t("统计中…")
        }
        return sizeSummary(
            candidate.sizeEstimate,
            unmeasured: false)
    }

    private func sizeSummary(
        _ estimate: ConfiguratorDirectorySizeEstimate,
        unmeasured: Bool
    ) -> String {
        if unmeasured { return L10n.t("统计中…") }
        var text = L10n.t("逻辑 ")
            + sizeText(estimate.logicalBytes)
            + L10n.t(" · 磁盘 ")
            + sizeText(estimate.allocatedBytes)
        if estimate.unreadableEntryCount > 0 {
            text += " · " + "\(estimate.unreadableEntryCount)" + L10n.t(" 项不可读")
        }
        if estimate.isEstimate {
            text = L10n.t("估算 ") + text
        }
        return text
    }

    private func statusText(_ status: RestoreBundleParentScanStatus) -> String {
        switch status {
        case .scanned: return L10n.t("已扫描")
        case .missing: return L10n.t("无残留（目录不存在）")
        case .permissionDenied: return L10n.t("权限受限")
        case .symbolicLink: return L10n.t("父目录是符号链接（拒绝）")
        case .notDirectory: return L10n.t("不是目录（拒绝）")
        case .failed: return L10n.t("扫描失败")
        }
    }

    private func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}

// MARK: - R11.31.20（C6）展示布局契约（纯常量 + 纯派生，便于单测）

/// 缓存清理页的折叠信息架构。只描述「显示顺序/默认折叠状态/identifier」，
/// 不参与任何扫描、删除或门禁判定；视图与测试共用同一份契约，避免
/// 「测试里写死字符串、视图里漂移」的假契约。
enum RestoreCacheCleanupLayout {
    // 高频操作（必须排在任何折叠详情之前）。
    static let refreshIdentifier = "r10-cache-refresh"
    static let terminateIdentifier = "r10-cache-terminate-occupancy"
    static let batchDeleteIdentifier = "r10-cache-batch-delete"
    static let terminateGateIdentifier = "r10-cache-terminate-gate"
    static let terminateFeedbackIdentifier = "r10-cache-terminate-feedback"
    static let permissionBannerIdentifier = "r11-cache-permission-banner"

    // 折叠摘要 / 二级折叠。
    static let pathSummaryHeaderIdentifier = "r11-cache-path-summary-header"
    static let parentSummaryIdentifierPrefix = "r11-cache-parent-summary-"
    static let expandAllIdentifier = "r11-cache-expand-all-paths"
    static let detailsDisclosureIdentifier = "r11-cache-details-disclosure"
    static let rejectionsDisclosureIdentifier =
        "r11-cache-rejections-disclosure"

    /// 高频操作 identifier（按显示顺序）。测试断言它们全部保留且顺序稳定。
    static let highFrequencyIdentifiers: [String] = [
        refreshIdentifier,
        terminateIdentifier,
        batchDeleteIdentifier,
    ]

    /// 必须保留的旧契约 identifier（R10/R11.30/R11.31.10 源码守卫）。
    static let retainedLegacyIdentifiers: [String] = [
        refreshIdentifier,
        terminateIdentifier,
        terminateGateIdentifier,
        terminateFeedbackIdentifier,
        batchDeleteIdentifier,
        permissionBannerIdentifier,
        "r11-cache-temporary-items",
        "r11-cache-size-row",
        "r11-cache-restore-gate",
        "r10-cache-usage",
        "r10-cache-feedback",
    ]

    static func parentSummaryIdentifier(_ parentID: String) -> String {
        parentSummaryIdentifierPrefix + parentID
    }

    static func isParentExpanded(
        _ parentID: String,
        expanded: Set<String>
    ) -> Bool {
        expanded.contains(parentID)
    }

    /// 新扫描结果默认折叠全部路径（空集）。
    static func defaultExpandedParentKeys() -> Set<String> { [] }
}

// MARK: - R11.32A5（Track 2）清理页透明化 / 夹具 / 安全门禁纯函数

/// 清理页透明化截图/行为夹具：仅在 `UIFixture.isActive` 时生效，生产恒为 nil。
///
/// `MRA_UI_CLEANUP_TRANSPARENCY_FIXTURE`：
/// - `permission`：额外缓存部分目录访问受限；
/// - `cooling`：冷却期目录剩余 >0 且存在额外缓存；
/// - `extraOnly`：无 `restore_bundle_*` 候选，但额外缓存仍占用；
/// - `partial`：部分测量不完整，不显示 0 B / 可清理。
enum Track2CleanupTransparencyFixture: String, Equatable {
    case permission
    case cooling
    case extraOnly
    case partial

    static func resolve(
        environment: [String: String],
        isFixtureActive: Bool
    ) -> Track2CleanupTransparencyFixture? {
        guard isFixtureActive else { return nil }
        let raw = environment["MRA_UI_CLEANUP_TRANSPARENCY_FIXTURE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.flatMap(Track2CleanupTransparencyFixture.init(rawValue:))
    }

    /// 只改写**展示数据**（冷却拒绝项 / 候选抑制），不改真实门禁与删除路径。
    static func applying(
        _ scanResult: RestoreBundleScanResult,
        fixture: Track2CleanupTransparencyFixture?,
        now: Date
    ) -> RestoreBundleScanResult {
        guard let fixture else { return scanResult }
        switch fixture {
        case .cooling:
            let rejection = RestoreBundleRejection(
                parentID: .userTemporaryDirectory,
                name: "restore_bundle_fixture_cooling",
                reason: .cooling(remainingSeconds: 240))
            var parents = scanResult.parents
            if let index = parents.firstIndex(where: {
                $0.parent.id == .userTemporaryDirectory
            }) {
                let existing = parents[index]
                parents[index] = RestoreBundleParentObservation(
                    parent: existing.parent,
                    status: existing.status,
                    candidates: existing.candidates,
                    rejections: existing.rejections + [rejection],
                    temporaryItems: existing.temporaryItems)
            }
            return RestoreBundleScanResult(
                scannedAt: scanResult.scannedAt,
                parents: parents,
                processGate: scanResult.processGate,
                operationGate: scanResult.operationGate,
                restoreGate: scanResult.restoreGate,
                guidance: scanResult.guidance)
        case .extraOnly:
            let parents = scanResult.parents.map { observation in
                RestoreBundleParentObservation(
                    parent: observation.parent,
                    status: observation.status,
                    candidates: [],
                    rejections: observation.rejections,
                    temporaryItems: nil)
            }
            return RestoreBundleScanResult(
                scannedAt: scanResult.scannedAt,
                parents: parents,
                processGate: scanResult.processGate,
                operationGate: scanResult.operationGate,
                restoreGate: scanResult.restoreGate,
                guidance: scanResult.guidance)
        case .permission, .partial:
            return scanResult
        }
    }

    /// 夹具模式的额外缓存盘点数据（合成数据，绝不触碰真实缓存目录）。
    static func applyingExtra(
        _ result: RestoreBundleExtraCacheScanResult,
        fixture: Track2CleanupTransparencyFixture?,
        now: Date
    ) -> RestoreBundleExtraCacheScanResult {
        guard let fixture else { return result }
        switch fixture {
        case .permission:
            return RestoreBundleExtraCacheScanResult(
                items: [],
                issues: ["固件缓存目录访问受限（EPERM/EACCES）；未伪造盘点结果。"],
                permissionDeniedKinds: [.configuratorFirmware],
                permissionDeniedReason: Track2CleanupTransparencyCopy
                    .extraCachePermissionFallbackReason,
                incompleteKinds: [],
                unknownKinds: [],
                scannedAt: now)
        case .cooling:
            return RestoreBundleExtraCacheScanResult(
                items: [fixtureItem(
                    kind: .personalizedBundle,
                    name: "PersonalizedBundle_FIXTURE_COOL",
                    bytes: 3_800_000_000,
                    coolingDeadline: now.addingTimeInterval(240))],
                issues: [],
                permissionDeniedKinds: [],
                permissionDeniedReason: nil,
                incompleteKinds: [],
                unknownKinds: [],
                scannedAt: now)
        case .extraOnly:
            return RestoreBundleExtraCacheScanResult(
                items: [
                    fixtureItem(
                        kind: .configuratorFirmware,
                        name: "Firmware",
                        bytes: 12_600_000_000),
                    fixtureItem(
                        kind: .personalizedBundle,
                        name: "PersonalizedBundle_FIXTURE",
                        bytes: 4_200_000_000),
                ],
                issues: [],
                permissionDeniedKinds: [],
                permissionDeniedReason: nil,
                incompleteKinds: [],
                unknownKinds: [],
                scannedAt: now)
        case .partial:
            return RestoreBundleExtraCacheScanResult(
                items: [fixtureItem(
                    kind: .personalizedBundle,
                    name: "PersonalizedBundle_FIXTURE_PARTIAL",
                    bytes: 900_000_000,
                    incomplete: true)],
                issues: ["部分子项不可读，体积与删除资格按不完整处理（不提供勾选清理）。"],
                permissionDeniedKinds: [],
                permissionDeniedReason: nil,
                incompleteKinds: [.personalizedBundle],
                unknownKinds: [],
                scannedAt: now)
        }
    }

    private static func fixtureItem(
        kind: RestoreBundleExtraCacheKind,
        name: String,
        bytes: Int64,
        coolingDeadline: Date? = nil,
        incomplete: Bool = false
    ) -> RestoreBundleExtraCacheItem {
        RestoreBundleExtraCacheItem(
            kind: kind,
            name: name,
            url: URL(
                fileURLWithPath: "/tmp/MRA_FIXTURE/\(name)",
                isDirectory: true),
            deviceID: 1,
            fileID: 1,
            ownerUID: 501,
            modifiedAt: Date(timeIntervalSince1970: 0),
            sizeEstimate: ConfiguratorDirectorySizeEstimate(
                logicalBytes: bytes,
                allocatedBytes: bytes,
                unreadableEntryCount: incomplete ? 1 : 0,
                isEstimate: incomplete),
            sizeMeasured: !incomplete,
            measurementIncomplete: incomplete,
            coolingDeadline: coolingDeadline)
    }
}

/// 额外缓存行的透明化展示规则：受限 / 未知 / 不完整一律**不提供勾选清理**，
/// 绝不因盘点失败而显示 0 B 或「可清理」。
enum Track2CleanupExtraCachePresentation {
    enum KindState: String, Equatable {
        case normal
        case permissionDenied
        case incomplete
        case unknown
    }

    static func state(
        for kind: RestoreBundleExtraCacheKind,
        permissionDeniedKinds: Set<RestoreBundleExtraCacheKind>,
        incompleteKinds: Set<RestoreBundleExtraCacheKind>,
        unknownKinds: Set<RestoreBundleExtraCacheKind>
    ) -> KindState {
        if permissionDeniedKinds.contains(kind) { return .permissionDenied }
        if unknownKinds.contains(kind) { return .unknown }
        if incompleteKinds.contains(kind) { return .incomplete }
        return .normal
    }

    static func state(
        for kind: RestoreBundleExtraCacheKind,
        result: RestoreBundleExtraCacheScanResult?
    ) -> KindState {
        guard let result else { return .unknown }
        return state(
            for: kind,
            permissionDeniedKinds: result.permissionDeniedKinds,
            incompleteKinds: result.incompleteKinds,
            unknownKinds: result.unknownKinds)
    }

    /// 额外缓存条目的冷却剩余秒数统一走 Track 1 的
    /// `extraCacheCoolingStatus`（唯一口径；`nil` = 不在冷却期）。
    static func coolingRemainingSeconds(
        items: [RestoreBundleExtraCacheItem],
        now: Date
    ) -> Int? {
        let remaining = items.compactMap { item -> Int? in
            let status = RestoreBundleCleaner.extraCacheCoolingStatus(
                item: item, now: now)
            guard status.isCooling, let seconds = status.remainingSeconds else {
                return nil
            }
            return Int(seconds.rounded(.up))
        }
        return remaining.min()
    }

    /// 冷却中文展示（Track 1 契约文案，已含「到期后需重新核验」）。
    static func coolingDisplayText(
        items: [RestoreBundleExtraCacheItem],
        now: Date
    ) -> String? {
        let cooling = items.compactMap {
            item -> RestoreBundleExtraCacheCoolingStatus? in
            let status = RestoreBundleCleaner.extraCacheCoolingStatus(
                item: item, now: now)
            return status.isCooling ? status : nil
        }
        guard let earliest = cooling.min(by: {
            ($0.remainingSeconds ?? 0) < ($1.remainingSeconds ?? 0)
        }) else { return nil }
        return earliest.displayText
    }

    /// 是否允许勾选清理：受限/未知/不完整/冷却中一律禁止，且必须有条目。
    static func allowsSelection(
        for kind: RestoreBundleExtraCacheKind,
        items: [RestoreBundleExtraCacheItem],
        now: Date,
        permissionDeniedKinds: Set<RestoreBundleExtraCacheKind>,
        incompleteKinds: Set<RestoreBundleExtraCacheKind>,
        unknownKinds: Set<RestoreBundleExtraCacheKind>
    ) -> Bool {
        guard state(
            for: kind,
            permissionDeniedKinds: permissionDeniedKinds,
            incompleteKinds: incompleteKinds,
            unknownKinds: unknownKinds) == .normal else { return false }
        guard !items.isEmpty else { return false }
        guard coolingRemainingSeconds(items: items, now: now) == nil else {
            return false
        }
        return true
    }

    static func statusLine(
        state: KindState,
        itemCount: Int,
        bytesText: String,
        coolingRemainingSeconds: Int?
    ) -> String {
        switch state {
        case .permissionDenied:
            return "访问受限：暂不提供勾选清理（请先授权）"
        case .unknown:
            return "盘点结果未知：暂不提供勾选清理"
        case .incomplete:
            return "盘点不完整：暂不提供勾选清理（体积未知）"
        case .normal:
            var line = "\(itemCount)" + " 项 · " + bytesText
            if let cooling = coolingRemainingSeconds {
                line += " · 冷却中（剩余 \(cooling) 秒）"
            }
            return line
        }
    }
}

/// 冷却期目录：默认可见的摘要行 + 倒计时。倒计时归零**只触发重新核验**，
/// 绝不自动解锁或删除。
enum Track2CleanupCoolingCountdown {
    struct Entry: Equatable, Identifiable {
        let id: String
        let name: String
        let remainingSeconds: Int
    }

    struct Summary: Equatable {
        let entries: [Entry]

        var earliestRemainingSeconds: Int? {
            entries.map(\.remainingSeconds).min()
        }

        var hasExpired: Bool {
            guard let earliest = earliestRemainingSeconds else { return false }
            return earliest <= 0
        }
    }

    static func make(
        rejections: [RestoreBundleRejection],
        scannedAt: Date?,
        now: Date
    ) -> Summary {
        let elapsed = scannedAt.map {
            max(0, now.timeIntervalSince($0))
        } ?? 0
        var entries: [Entry] = []
        for rejection in rejections {
            guard case .cooling(let remaining) = rejection.reason else {
                continue
            }
            let live = max(0, Int((Double(remaining) - elapsed).rounded(.up)))
            entries.append(Entry(
                id: rejection.parentID.rawValue + "|" + rejection.name,
                name: rejection.name,
                remainingSeconds: live))
        }
        return Summary(entries: entries)
    }

    /// 归零后只允许重新核验：扫描/删除进行中或尚未归零时不得触发。
    static func revalidationRequired(
        summary: Summary,
        isScanning: Bool,
        isDeleting: Bool
    ) -> Bool {
        guard !isScanning, !isDeleting else { return false }
        guard let earliest = summary.earliestRemainingSeconds else {
            return false
        }
        return earliest <= 0
    }
}

/// 额外缓存删除按钮/二次确认的唯一 UI 门禁（fail-closed）。
///
/// 拒绝：快照缺失、快照过期、扫描/删除进行中、进程/操作/Restore 占用；
/// 执行层 `RestoreBundleCleaner.deleteExtraCachesAsync` 仍做临动作再查与
/// 逐项冷却/身份复核，本门禁只是 UI 第一道拦截。
enum Track2CleanupExtraCacheGate {
    static let maximumSnapshotAge: TimeInterval = 120

    static func decision(
        extraCache: RestoreBundleExtraCacheScanResult?,
        mainScanResult: RestoreBundleScanResult?,
        isScanning: Bool,
        isDeleting: Bool,
        isTerminating: Bool,
        restoreActive: Bool,
        operationBusy: Bool,
        now: Date
    ) -> RestoreCacheCleanupDangerGate.Block? {
        guard let mainScanResult else { return .snapshotMissing }
        guard let extraCache, let scannedAt = extraCache.scannedAt else {
            return .snapshotMissing
        }
        if isScanning { return .scanning }
        if isDeleting { return .deleting }
        if isTerminating { return .terminating }
        if now.timeIntervalSince(scannedAt) > maximumSnapshotAge {
            return .snapshotExpired
        }
        if restoreActive {
            return .restoreBlocked(.leaseActive(
                reason: "当前有恢复任务在执行，已拒绝清理额外缓存。"))
        }
        if operationBusy { return .operationBusy }
        if mainScanResult.processGate != .clear {
            return .processBlocked(mainScanResult.processGate)
        }
        if mainScanResult.operationGate != .idle { return .operationBusy }
        if !mainScanResult.restoreGate.isClear {
            return .restoreBlocked(mainScanResult.restoreGate)
        }
        return nil
    }
}

/// 顶部无 `restore_bundle_*` 但额外缓存仍占用时的明确引导。
enum Track2CleanupExtraOnlyGuidance {
    static func shouldShow(
        hasRestoreBundleCandidates: Bool,
        hasExtraCacheItems: Bool
    ) -> Bool {
        !hasRestoreBundleCandidates && hasExtraCacheItems
    }

    static func message(extraBytesText: String) -> String {
        "未发现可清理的 restore_bundle_* 临时残留；但「Configurator 固件缓存与刷机临时解包」仍占用 "
            + extraBytesText
            + "，请到下方区块人工勾选清理（需二次确认）。"
    }
}

/// 清理页「重启 MRA」如实文案：`terminate(nil)` 只会退出应用，不会自动重启。
enum Track2CleanupTransparencyCopy {
    static let relaunchButtonTitle = "退出后手动重新打开 MRA"
    static let relaunchExplanation =
        "已授权但需退出 MRA 并手动重新打开才会生效（点击只退出，不会自动重启）。"
    static let extraCachePermissionFallbackReason =
        "部分缓存目录访问受限（EPERM/EACCES），当前不提供勾选清理；请在系统设置授予完全磁盘访问权限后退出并手动重新打开 MRA。"
}

// MARK: - R11.31.10（D-03）体积展示辅助

private extension RestoreBundleScanResult {
    /// 不可读项/估算性质的统一提示文字（列表页使用）。
    var noteAboutUnreadableOrEstimate: String {
        guard !hasUnmeasuredSizes else { return "" }
        var pieces: [String] = []
        if unreadableEntryCount > 0 {
            pieces.append(
                L10n.t(" · ") + "\(unreadableEntryCount)"
                    + L10n.t(" 项不可读（已计入估算）"))
        }
        if isSizeEstimate {
            pieces.append(L10n.t(" · 含估算值"))
        }
        return pieces.joined()
    }
}


/// R11.32A3（P1-6 UI）：清理页后台扫描的代次判定（纯函数，便于直接断言）。
///
/// 结构扫描在 `Task.detached` 中执行；删除或新扫描都会自增代次。旧扫描即使
/// 晚到，也必须被丢弃，绝不能覆盖删除后的新状态。
enum RestoreCacheCleanupScanScheduler {
    static func nextGeneration(_ current: UInt64) -> UInt64 {
        current &+ 1
    }

    static func shouldApply(
        scanGeneration: UInt64,
        currentGeneration: UInt64,
        isDeleting: Bool,
        isCancelled: Bool = false
    ) -> Bool {
        !isCancelled
            && !isDeleting
            && scanGeneration == currentGeneration
    }
}

// MARK: - R11.32A4（Track 3 / GPT #10）清理页危险操作 fail-closed 门禁

/// 清理页危险操作（永久删除 / 结束相关进程并刷新）的唯一 UI 门禁。
///
/// 设计原则（合同第四节第 3 条）：
/// - 渲染期只读**后台已发布的安全快照**，绝不再同步探测磁盘/进程/租约；
/// - 初始态（无快照）、刷新中、不可读（`inspectionFailed` / `unknownTransaction`）
///   与快照过期 ⇒ 一律阻断（fail-closed）；
/// - 执行层（`RestoreBundleCleaner`）仍保留临动作再查、租约独占与目标身份
///   复核；本门禁只是 UI 第一道拦截，不替代执行层。
enum RestoreCacheCleanupDangerGate {
    /// 安全快照有效期：超过即视为过期，必须重新扫描后才允许危险操作。
    static let maximumSnapshotAge: TimeInterval = 120
    /// 页面存续期间的后台重扫间隔（短于有效期，避免门禁长期置灰）。
    static let snapshotRefreshIntervalNanoseconds: UInt64 = 45_000_000_000

    enum Block: Equatable {
        case snapshotMissing
        case scanning
        case deleting
        case terminating
        case snapshotExpired
        case processBlocked(RestoreBundleProcessGate)
        case operationBusy
        case restoreBlocked(RestoreBundleRestoreGate)

        var message: String {
            switch self {
            case .snapshotMissing:
                return "尚未完成安全扫描，已按保守策略阻断操作。"
            case .scanning:
                return "正在刷新安全快照，已临时阻断危险操作。"
            case .deleting:
                return "正在删除，禁止并发操作。"
            case .terminating:
                return "正在结束相关进程，禁止并发操作。"
            case .snapshotExpired:
                return "安全快照已过期，请刷新占用后重试。"
            case .processBlocked(.unknown):
                return "无法确认 Configurator 进程状态，已拒绝清理。"
            case .processBlocked(.active(let names)):
                return "请先退出 Apple Configurator / 相关进程："
                    + names.joined(separator: "、")
            case .processBlocked(.clear):
                return "进程门禁未通过，已拒绝清理。"
            case .operationBusy:
                return "当前有刷机/诊断操作占用，已拒绝操作。"
            case .restoreBlocked(let gate):
                return gate.blockingReason ?? "恢复门禁阻断，已拒绝操作。"
            }
        }
    }

    /// 永久删除 / 一键清理的前置门禁。
    static func deletionDecision(
        snapshot: RestoreBundleScanResult?,
        isScanning: Bool,
        isDeleting: Bool,
        isTerminating: Bool,
        now: Date
    ) -> Block? {
        guard let snapshot else { return .snapshotMissing }
        if isScanning { return .scanning }
        if isDeleting { return .deleting }
        if isTerminating { return .terminating }
        if now.timeIntervalSince(snapshot.scannedAt) > maximumSnapshotAge {
            return .snapshotExpired
        }
        if snapshot.processGate != .clear {
            return .processBlocked(snapshot.processGate)
        }
        if snapshot.operationGate != .idle { return .operationBusy }
        if !snapshot.restoreGate.isClear {
            return .restoreBlocked(snapshot.restoreGate)
        }
        return nil
    }

    /// 「结束相关进程并刷新」的前置门禁。
    ///
    /// 恢复任务/操作占用来自内存会话状态；未知刷机事务来自后台快照，
    /// 绝不在渲染期同步 `hasUnknownTransaction()` 读事务目录。
    static func occupancyTerminationDecision(
        snapshot: RestoreBundleScanResult?,
        isScanning: Bool,
        isDeleting: Bool,
        isTerminating: Bool,
        restoreActive: Bool,
        operationBusy: Bool,
        now: Date
    ) -> Block? {
        guard let snapshot else { return .snapshotMissing }
        if isScanning { return .scanning }
        if isDeleting { return .deleting }
        if isTerminating { return .terminating }
        if now.timeIntervalSince(snapshot.scannedAt) > maximumSnapshotAge {
            return .snapshotExpired
        }
        if restoreActive {
            return .restoreBlocked(.leaseActive(
                reason: "当前有恢复任务在执行，禁止结束相关进程。"))
        }
        if operationBusy { return .operationBusy }
        if !snapshot.restoreGate.isClear {
            return .restoreBlocked(snapshot.restoreGate)
        }
        if snapshot.processGate == .unknown {
            return .processBlocked(.unknown)
        }
        return nil
    }
}

extension Notification.Name {
    /// R11.32A2（Fix 2.2）：清理页刷新占用后，只读盘点页同步重扫相关进程。
    static let mraConfiguratorProcessStateDidChange = Notification.Name(
        "MRA.ConfiguratorProcessStateDidChange")
}
