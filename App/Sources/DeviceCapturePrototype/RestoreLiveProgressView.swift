import SwiftUI

/// R9B：把 `RestoreProgressStore` 的只读快照渲染成真实进度 + 精确副标题 +
/// 独立 checkpoint 卡顿提示。显示层不产生成功/失败终态。
struct RestoreLiveProgressPanel: View {
    let snapshot: RestoreProgressSnapshot
    var compact = false
    var progressMode: RestoreProgressMode = .mRestore
    @State private var policy: RestoreProgressPolicy

    init(snapshot: RestoreProgressSnapshot, compact: Bool = false,
         progressMode: RestoreProgressMode = .mRestore) {
        self.snapshot = snapshot
        self.compact = compact
        self.progressMode = progressMode
        _policy = State(initialValue: RestoreProgressPolicy(
            mode: progressMode, prewarmEnabled: true))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 2 : 4) {
            if let fraction = policy.displayFraction ?? snapshot.fraction {
                HStack(spacing: 6) {
                    ProgressView(value: min(1, max(0, fraction)))
                        .progressViewStyle(.linear)
                        .tint(Color.accentColor)
                        .frame(maxWidth: compact ? 160 : 240)
                    Text(policy.displayPercent.map { "\($0)%" }
                         ?? snapshot.percentText ?? "")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                        .monospacedDigit()
                }
            }
            if !snapshot.subtitle.isEmpty {
                Text(L10n.t(RestoreLiveProgressCopy.localizedSubtitle(snapshot.subtitle)))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityIdentifier("r9b-progress-subtitle")
            }
            if let warning = snapshot.warning {
                let seconds = Int(warning.secondsWithoutProgress.rounded())
                let module = warning.referenceName.isEmpty
                    ? warning.checkpointName
                    : warning.referenceName
                Text(
                    L10n.t("等待偏久")
                    + " (\(seconds)s)："
                    + warning.checkpointName
                    + (module.isEmpty ? "" : "（" + L10n.t(module) + "）")
                    + L10n.t("，最终以结束报错为准"))
                    .font(.system(size: 10))
                    .foregroundStyle(Color.orange)
                    .lineLimit(2)
                    .accessibilityIdentifier("r9b-progress-stall-warning")
            }
            if (policy.displayPercent ?? 0) >= 99 || snapshot.fraction == 1 {
                R11PostRestoreObservationView()
            }
        }
        .accessibilityIdentifier("r9b-live-progress")
        .onAppear { syncPolicy() }
        .onChange(of: snapshot.fraction) { _, _ in syncPolicy() }
    }

    private func syncPolicy() {
        guard let fraction = snapshot.fraction,
              !policy.isFrozen else { return }
        let stage: RestoreProgressStage
        let subtitle = snapshot.subtitle.lowercased()
        if subtitle.contains("unpack") || subtitle.contains("tss")
            || subtitle.contains("prepar") {
            stage = .preparation
        } else if subtitle.contains("final") || subtitle.contains("complete") {
            stage = .finalization
        } else {
            stage = .execution
        }
        _ = policy.update(stage: stage, stageFraction: fraction, now: Date())
    }
}

/// 纯展示的英文副标题到四语映射；未知文本原样返回，避免把诊断内容误翻译。
enum RestoreLiveProgressCopy {
    static func localizedSubtitle(_ raw: String) -> String {
        if raw.hasPrefix("writing system image") {
            return raw.replacingOccurrences(
                of: "writing system image",
                with: L10n.t("正在写入系统镜像"))
        }
        if raw.hasPrefix("updating firmware") {
            return raw.replacingOccurrences(
                of: "updating firmware",
                with: L10n.t("正在更新固件"))
                .replacingOccurrences(of: " · elapsed ", with: " · " + L10n.t("已耗时") + " ")
        }
        if raw == "unpacking restore image" { return L10n.t("正在解包恢复镜像") }
        if raw == "requesting TSS" { return L10n.t("正在请求 TSS") }
        if raw == "finalizing restore" { return L10n.t("正在收尾恢复") }
        if raw == "restore completed" { return L10n.t("日志显示完成（待终态确认）") }
        if raw == "restore failed" { return L10n.t("恢复失败") }
        if raw == "restore canceled" { return L10n.t("恢复已取消") }
        return raw
    }
}
