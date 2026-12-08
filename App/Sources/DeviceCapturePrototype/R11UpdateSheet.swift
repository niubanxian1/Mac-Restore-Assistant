import AppKit
import SwiftUI

/// R11.1 complete update flow: check → download (SHA hard gate) → explicit open.
struct R11UpdateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var result: UpdateCheckResult?
    @State private var prepared: PreparedUpdate?
    @State private var feedback = ""
    @State private var busy = false
    private let checker = UpdateChecker(
        restorePathActive: { ActiveOperationCoordinator.shared.isBusy })

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("检查更新")).font(.system(size: 15, weight: .semibold))
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("r11-update-close")
            }
            if busy { HStack { ProgressView().controlSize(.small); Text(L10n.t("处理中…")) } }
            if let release = result?.release {
                Text(VersionSource.current + " → " + release.version)
                    .font(.system(size: 13, weight: .medium))
                if let notes = release.notes, !notes.isEmpty {
                    Text(notes).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                if let minHelper = release.minHelperVersion {
                    Text(L10n.t("最低 Helper 版本：") + minHelper
                         + L10n.t("（仅提示，不阻断本地刷机）"))
                        .font(.system(size: 10)).foregroundStyle(.orange)
                }
                HStack(spacing: 8) {
                    Button(L10n.t("下载并校验")) { download(release) }
                        .disabled(busy || !release.hasWellFormedSHA256)
                    Button(L10n.t("打开安装")) { openPrepared() }
                        .disabled(prepared == nil)
                }
                HStack(spacing: 8) {
                    Link(L10n.t("百度网盘下载"),
                         destination: UpdateEndpoints.baiduURL)
                    Link(L10n.t("前往迅维网查看"),
                         destination: UpdateEndpoints.chinaFixURL)
                }
            } else if let error = result?.errorDescription {
                Text(error).font(.system(size: 10)).foregroundStyle(.secondary)
            } else if !busy {
                Text(L10n.t("未发现可解析的更新。离线时静默。"))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if !feedback.isEmpty {
                Text(feedback).font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(minWidth: 520, minHeight: 220, alignment: .topLeading)
        .task { await check() }
    }

    private func check() async {
        busy = true
        result = await checker.checkForUpdate()
        busy = false
    }

    private func download(_ release: LatestRelease) {
        busy = true
        Task {
            do { prepared = try await checker.download(release); feedback = L10n.t("下载完成，SHA-256 已通过。") }
            catch { feedback = error.localizedDescription }
            busy = false
        }
    }

    private func openPrepared() {
        guard let prepared else { return }
        do {
            try checker.open(prepared, userConfirmed: true)
            feedback = L10n.t("已打开 DMG（签名仅提示，SHA-256 已二次校验）。")
        } catch { feedback = error.localizedDescription }
    }
}
