import Foundation

/// R11.31.8：预热缓存验证状态的唯一可信投影。
///
/// 语义（与 R11.31.7 只读排查 REPORT 的共享契约一致）：
/// - `.verified`：`directoryRestoreVerified == true`。仅表示该缓存已通过当前要求的
///   真实目录 Restore 结构 + 完整性校验，可被路由采信。
/// - `.pendingVerification`：历史记录（R11.31.6 及更早）缺少验证结论。在后台真实
///   重新验证完成前，**不可用于**预热 Restore；不得展示为“已验证”。
/// - `.rejected`：已验证失败（`false`）或记录了拒绝原因；保留原因，绝不自动升级。
/// - `.notCached`：没有该 IPSW 的绑定缓存记录。
///
/// UI、路由、测试必须共用本类型，禁止各自解释 `directoryRestoreVerified`。
enum PrewarmVerificationState: Equatable, Sendable {
    case verified
    case pendingVerification(reason: String)
    case rejected(reason: String)
    case notCached

    var isVerified: Bool { self == .verified }

    /// 是否允许路由进入目录 Restore。只有真实校验通过才为 true。
    var allowsPrewarmDirectoryRestore: Bool { isVerified }

    /// 固件行/设置页共用标题。
    var titleText: String {
        switch self {
        case .verified:
            return "已预热 · 目录恢复可用"
        case .pendingVerification:
            return "已有缓存 · 待验证"
        case .rejected:
            return "已缓存 · 仅官方 cfgutil"
        case .notCached:
            return "未预热"
        }
    }

    /// 可展示的原因；`.verified` 为 nil。
    var detailText: String? {
        switch self {
        case .verified:
            return nil
        case .pendingVerification(let reason):
            return reason.isEmpty
                ? "历史缓存尚未重新验证；验证通过前仅使用官方 cfgutil。"
                : reason
        case .rejected(let reason):
            return reason.isEmpty
                ? "预热包结构或完整性校验未通过，只能使用官方 cfgutil。"
                : reason
        case .notCached:
            return "未找到该固件的预热缓存。"
        }
    }

    /// 旧记录 → 状态。只读投影，绝不写盘、绝不推断成功。
    static func from(record: PrewarmBundleRecord?) -> PrewarmVerificationState {
        guard let record else { return .notCached }
        let rawReason = record.directoryRestoreRejectionReason?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if record.directoryRestoreVerified == true {
            return .verified
        }
        if record.directoryRestoreVerified == false {
            return .rejected(
                reason: rawReason.isEmpty
                    ? "预热包结构或完整性校验未通过，只能使用官方 cfgutil。"
                    : rawReason)
        }
        return .pendingVerification(
            reason: rawReason.isEmpty
                ? "历史缓存尚未重新验证；验证通过前仅使用官方 cfgutil。"
                : rawReason)
    }
}
