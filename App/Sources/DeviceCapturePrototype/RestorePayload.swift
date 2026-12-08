import Foundation

/// Explicit restore payload. There is no implicit `ipsw == nil` branch.
enum RestorePayload: Equatable, Sendable {
    case localIPSW(url: URL, contentDigest: String)
    case bridgeOSOnline

    var isOnline: Bool {
        if case .bridgeOSOnline = self { return true }
        return false
    }

    var localURL: URL? {
        if case .localIPSW(let url, _) = self { return url }
        return nil
    }

    var contentDigest: String? {
        if case .localIPSW(_, let digest) = self { return digest }
        return nil
    }

    var displayName: String {
        switch self {
        case .localIPSW(let url, _): return url.lastPathComponent
        case .bridgeOSOnline: return "联网 BridgeOS"
        }
    }
}

enum RestoreOperation: String, Equatable, Sendable {
    case revive
    case restore
}

enum RestoreWorkspaceMode: String, Equatable, Sendable {
    case standard
    case deepDiagnosis
}

struct T2OnlineConfirmation: Equatable, Sendable {
    let targetID: String
    let canonicalECID: String
    let cpid: UInt32
    let bdid: UInt32
    let operation: RestoreOperation
    let portKey: String?
    let connectionGeneration: UInt64
    /// R11.31.20（B2）：确认冻结时若已能解析物理端口三元组则一并冻结；
    /// 权威尝试创建后仍以 `PendingRestoreAttempt.frozenPortBinding` 为准。
    var frozenPortBinding: FrozenRestorePortBinding? = nil
}

/// R11.31.20（B2）：物理端口三元组（controller / portNumber / RID）。
///
/// 只由 `DeviceControlModel.livePorts` 的权威枚举派生，绝不读取界面当前选中端口。
struct FrozenPortTriple: Equatable, Sendable {
    let controller: String
    let portNumber: Int
    let rid: Int
}

/// R11.31.20（B2）：一次 Restore 尝试冻结的物理端口绑定。
///
/// **冻结源唯一**：只能在 attempt 创建后通过 `portBindingResolver` 解析
/// `stablePortKeyProvider(target) ?? target.portKey` 得到。自动重启发送前必须
/// 逐项复核；任何一项不成立即 fail-closed（不发送）。
struct FrozenRestorePortBinding: Equatable, Sendable {
    let attemptID: UUID
    let controller: String
    let portNumber: Int
    let rid: Int
    /// `controller:portNumber`，与 `LiveHostPort.id` 对齐。
    let livePortID: String
    /// 冻结时的 USB location（`RestoreTarget.locationID: String`，保持原样）。
    let locationID: String
    let canonicalECID: String
    let connectionGeneration: UInt64
    let stablePortKey: String?

    var triple: FrozenPortTriple {
        FrozenPortTriple(
            controller: controller, portNumber: portNumber, rid: rid)
    }
}
