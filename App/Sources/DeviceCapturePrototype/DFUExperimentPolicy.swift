import Foundation

/// 三个实验臂。Arm 0 只用于对照记录，绝不改变现网 `performDFU()` 的发送行为。
enum DFUExperimentArm: String, CaseIterable, Identifiable, Sendable {
    case arm0Baseline
    case arm1Timing2300ms
    case arm2PathARebootThenDFU

    var id: String { rawValue }

    /// 中文源串（UI 侧统一经 `L10n.t` 翻译），必须逐字一致。
    var menuTitle: String {
        switch self {
        case .arm0Baseline:
            return "Arm 0（基线 1.5s）"
        case .arm1Timing2300ms:
            return "Arm 1（纯时序 2.3s）"
        case .arm2PathARebootThenDFU:
            return "Arm 2（重启并进入 DFU · 实验）"
        }
    }

    /// 发 `0x106` 之前是否先发 1 次 `0x105`（仅 Arm 2 为 true）。
    var sendsRebootFirst: Bool {
        self == .arm2PathARebootThenDFU
    }

    /// 固定 2；三臂一致，绝不补第 3 枪。
    var maxTimingShotCount: Int { 2 }
}

/// 已锁定实验参数。全部为传入值，本文件不读时钟、不碰硬件、不访问磁盘。
struct DFUExperimentConfig: Equatable, Sendable {
    var arm0InterShotSeconds: TimeInterval = 1.5
    var arm1InterShotSeconds: TimeInterval = 2.3
    var arm2ReconnectTimeoutSeconds: TimeInterval = 8.0
    var sharedObservationCeilingSeconds: TimeInterval = 15.0

    static let `default` = DFUExperimentConfig()

    /// Arm 2 的 `0x106` 阶段与 Arm 1 同节奏，因此复用 `arm1InterShotSeconds`。
    func interShotSeconds(for arm: DFUExperimentArm) -> TimeInterval {
        switch arm {
        case .arm0Baseline:
            return arm0InterShotSeconds
        case .arm1Timing2300ms:
            return arm1InterShotSeconds
        case .arm2PathARebootThenDFU:
            return arm1InterShotSeconds
        }
    }
}

enum DFUExperimentOutcome: String, Equatable, Sendable {
    case confirmed = "CONFIRMED"        // 显示文案 "确认成功"
    case failed = "FAILED"              // 显示文案 "失败"
    case undetermined = "UNDETERMINED"  // 显示文案 "无法判定"

    var title: String {
        switch self {
        case .confirmed: return "确认成功"
        case .failed: return "失败"
        case .undetermined: return "无法判定"
        }
    }
}

/// 「停止发送」原因：只回答"为什么不再发下一枪"，不等于结束观察。
enum DFUExperimentSendStop: String, Equatable, Sendable {
    case secondShotSent      // 第 2 枪已发完
    case earlyStopConfirmed  // 本轮目标新 DFU 已确认，早停
    case targetUnresolved    // UNKNOWN / 归属不清 / 疑似换机 → 无法确定目标是谁
    case observationCeiling  // 到达 15.0s 共用上限，取消所有待发动作
    case reconnectTimeout    // Arm 2 重连 8.0s 超时
    case swapSuspected       // Arm 2 断连期疑似换机
    case ownershipUnclear    // Arm 2 重连后归属不清
    case notStarted          // 前置授权未通过，一枪未发

    var title: String {
        switch self {
        case .secondShotSent: return "第 2 枪已发完，不再补枪"
        case .earlyStopConfirmed: return "本轮目标已确认进入 DFU，提前停止发送"
        case .targetUnresolved: return "目标无法确定，停止发送"
        case .observationCeiling: return "到达共用观察上限，取消所有待发动作"
        case .reconnectTimeout: return "等待重连超时，停止发送"
        case .swapSuspected: return "断连期疑似换机，停止发送"
        case .ownershipUnclear: return "重连后归属不清，停止发送"
        case .notStarted: return "前置授权未通过，一枪未发"
        }
    }
}

/// 「结束观察」原因：只回答"为什么本轮观察到此为止"。
enum DFUExperimentObservationEnd: String, Equatable, Sendable {
    case confirmedThisCycle  // 本轮目标已确认进入 DFU
    case observationCeiling  // 到达 15.0s 共用上限
    case reconnectTimeout    // Arm 2 重连 8.0s 超时
    case swapSuspected       // Arm 2 断连期疑似换机
    case ownershipUnclear    // Arm 2 重连后归属不清
    case cancelled           // 本轮被取消（前置失败 / 用户离开）

    var title: String {
        switch self {
        case .confirmedThisCycle: return "本轮目标已确认进入 DFU"
        case .observationCeiling: return "到达共用观察上限"
        case .reconnectTimeout: return "等待重连超时"
        case .swapSuspected: return "断连期疑似换机"
        case .ownershipUnclear: return "重连后归属不清"
        case .cancelled: return "本轮已取消"
        }
    }
}

/// 归属判定结论：本轮看到的 DFU 到底是不是"本轮目标"。
enum DFUExperimentAttribution: String, Equatable, Sendable {
    case sameDevice     // 目标端口 + 同 ECID 就地进入 DFU
    case portTransition // 目标端口 + 本轮新增事件 + 点击前该端口不在 DFU
    case unknownDevice  // 目标端口出现 DFU，但身份无法判定
    case otherPort      // 观察到 DFU 但不在目标端口（例：S4 本来就是 DFU）
    case absent         // 目标端口没有 DFU
}

/// 点击前快照：判定"本轮新增"的唯一合法基线。
struct DFUExperimentBaseline: Equatable, Sendable {
    var takenAt: TimeInterval            // 参考日起点秒
    var targetPortKey: String
    var targetWasAlreadyDFU: Bool        // 点击前目标端口是否已在 DFU
    var targetECID: String?
    /// 点击前已经处于 DFU 的设备身份键集合（`ecid:<大写>` / `registry:<id>`）。
    var knownDFUIdentityKeys: Set<String>
}

/// 本轮目标的冻结绑定信息。
struct DFUExperimentAttachment: Equatable, Sendable {
    var targetPortKey: String
    var targetECID: String?
    var targetRID: Int?
}

/// 一次被动 USB 观察事实（纯值，自带时间，无硬件/时钟依赖）。
struct DFUExperimentObservation: Equatable, Sendable {
    var portKey: String
    var mode: DFUObservationMode          // 复用现有 DFUObservationMode
    var ecid: String?
    var registryID: String?
    var productID: Int?
    /// 宿主**首次读到这条记录**的时间；不等于设备真正新枚举的时间。
    var firstReadAt: TimeInterval?
    /// 本次观察批次的读取开始/完成时间。
    var readStartedAt: TimeInterval
    var readCompletedAt: TimeInterval
}

/// 逐次归属评估结果。
struct DFUExperimentEvaluation: Equatable, Sendable {
    var attribution: DFUExperimentAttribution
    var outcome: DFUExperimentOutcome
    var reason: String
    var evidencePortKey: String?
    var evidenceAt: TimeInterval?

    /// 尚未观察 / 或由调用方显式清空时的中性值：既不是确认，也不构成停发理由。
    static func none(reason: String) -> DFUExperimentEvaluation {
        DFUExperimentEvaluation(
            attribution: .absent,
            outcome: .undetermined,
            reason: reason,
            evidencePortKey: nil,
            evidenceAt: nil)
    }
}

/// Arm 2 两阶段状态（Arm 0/1 恒为 `.timingShots`）。
enum DFUExperimentPhase: Equatable, Sendable {
    case idle
    case awaitingRebootReconnect(portKey: String)   // 0x105 已发，等断连→重连
    case reconnectedAwaitingReady(portKey: String)  // 已见同口重连，等归属清晰就绪
    case timingShots                                // 可发 0x106
    case observing
    case ended
}

/// R11.24 DFU 实验通道的纯逻辑策略层。
///
/// 三条硬边界：
/// 1. 纯值：不 `import AppKit` / `SwiftUI`，不读时钟、不碰 USB、不访问磁盘；所有时间都是传入参数。
/// 2. 「停止发送」与「结束观察」严格分离：第 2 枪发完只是停止发送，观察必须继续到确认或 15.0s。
/// 3. 归属确认必须同时满足「点击前快照」「本轮新增事件」「目标端口归属」三者；
///    `.otherPort` 永远不得升级为确认，`firstReadAt` 不得单独当作"设备新枚举"的证据。
enum DFUExperimentPolicy {
    // MARK: - 归属判定（核心反例防线）

    /// 三者共同判定：点击前快照 + 本轮新增事件 + 目标端口归属。
    ///
    /// 仅当「目标端口 && 点击前该端口不在 DFU && 本轮新增身份 != 点击前已知 DFU 身份」才判
    /// `.portTransition`；`.otherPort` 永远不得升级为确认。
    static func evaluate(
        observation: DFUExperimentObservation,
        attachment: DFUExperimentAttachment,
        baseline: DFUExperimentBaseline
    ) -> DFUExperimentEvaluation {
        func make(
            _ attribution: DFUExperimentAttribution,
            _ outcome: DFUExperimentOutcome,
            _ reason: String,
            evidence: Bool
        ) -> DFUExperimentEvaluation {
            DFUExperimentEvaluation(
                attribution: attribution,
                outcome: outcome,
                reason: reason,
                evidencePortKey: evidence ? observation.portKey : nil,
                evidenceAt: evidence ? observation.readCompletedAt : nil)
        }

        let targetPort = attachment.targetPortKey
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let observedPort = observation.portKey
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 端口键缺失时无法判定归属，按 UNKNOWN 失败关闭。
        guard !targetPort.isEmpty, !observedPort.isEmpty else {
            return make(
                .unknownDevice, .undetermined,
                "missing port key; target attribution is impossible",
                evidence: false)
        }

        // 目标端口归属：不在目标端口的记录永远不是本轮目标的证据。
        if observedPort != targetPort {
            if observation.mode == .dfu {
                return make(
                    .otherPort, .undetermined,
                    "DFU observed on another port; it may be a different machine (for example a neighbour port that was already in DFU) and can never confirm the target",
                    evidence: true)
            }
            return make(
                .absent, .undetermined,
                "observation is neither on the target port nor in DFU",
                evidence: false)
        }

        guard observation.mode == .dfu else {
            return make(
                .absent, .undetermined,
                "target port is not in DFU (mode=\(observation.mode.rawValue))",
                evidence: false)
        }

        // 基线必须与冻结目标端口一致，否则快照不可作为"本轮新增"的判据。
        let baselinePort = baseline.targetPortKey
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard baselinePort == targetPort else {
            return make(
                .unknownDevice, .undetermined,
                "baseline snapshot was taken for another target port; attribution is unsafe",
                evidence: true)
        }

        let observedECID = normalizedECID(observation.ecid)
        let targetECID = normalizedECID(attachment.targetECID)

        // 已知目标 ECID 与观察 ECID 冲突 → 目标端口上是别的机器。
        if let targetECID, let observedECID, targetECID != observedECID {
            return make(
                .unknownDevice, .undetermined,
                "DFU record ECID does not match the frozen target ECID",
                evidence: true)
        }

        // 身份不可判定时不得确认：先要有一个可以比对的身份键。
        guard let recordIdentityKey = identityKeyForRecord(
            ecid: observation.ecid, registryID: observation.registryID)
        else {
            return make(
                .unknownDevice, .undetermined,
                "DFU record exposes no identity; it cannot be proven to be this cycle's target",
                evidence: true)
        }

        // 本轮新增事件之一：该身份在点击前就已经处于 DFU → 只是被宿主重新读到，不是新枚举。
        if normalizedKnownIdentities(baseline.knownDFUIdentityKeys)
            .contains(recordIdentityKey) {
            return make(
                .unknownDevice, .undetermined,
                "identity was already in DFU before the click; a later first read of it is not a new enumeration event",
                evidence: true)
        }

        // 本轮新增事件之二：点击前目标端口必须不在 DFU，否则无法证明是"本轮"进入 DFU。
        if baseline.targetWasAlreadyDFU {
            return make(
                .unknownDevice, .undetermined,
                "target port was already in DFU before the click; this cycle's transition cannot be proven",
                evidence: true)
        }

        // 同 ECID 就地进入 DFU：身份硬匹配，最强证据。
        if let targetECID, let observedECID, targetECID == observedECID {
            return make(
                .sameDevice, .confirmed,
                "target port shows the frozen target ECID in DFU",
                evidence: true)
        }

        // 端口迁移：目标端口 + 新身份 + 点击前该端口不在 DFU。
        // firstReadAt 只用于"这一身份是否在本轮才被宿主读到"，绝不单独作为新枚举证据。
        if let firstReadAt = observation.firstReadAt, firstReadAt > baseline.takenAt {
            return make(
                .portTransition, .confirmed,
                "target port newly enumerated a new DFU identity after the click",
                evidence: true)
        }

        return make(
            .unknownDevice, .undetermined,
            "no new identity evidence after the click; firstReadAt alone is not proof of a new enumeration",
            evidence: true)
    }

    // MARK: - 停止发送（严格独立于结束观察）

    /// 返回 nil 表示可以继续（含"可以发下一枪"）。
    ///
    /// 判定顺序是锁定的：
    /// 1. 已发满 `maxTimingShotCount` → `.secondShotSent`（第 2 枪发完绝不补第 3 枪）。
    /// 2. 观察已结束（`.ended`）→ 由已确认状态推导出的终止原因。
    /// 3. Arm 2 硬终止：重连超时 / 断连期疑似换机 / 重连后归属不清。
    /// 4. 本轮目标已确认 → `.earlyStopConfirmed`。
    /// 5. 到达共用观察上限 → `.observationCeiling`（取消一切待发动作）。
    /// 6. 归属 UNKNOWN → `.targetUnresolved`（绝不向无法确定的目标准备发送）。
    /// 7. 实验尚未开始（`.idle` 且一枪未发）→ `.notStarted`。
    ///
    /// `.ended` 状态下若既未确认也没有更具体原因，仍返回非 nil 的 `.observationCeiling`：
    /// 该 case 在契约中的语义就是"取消所有待发动作"，绝不让调用方把 nil 读成"还可以发"。
    static func shouldStopSending(
        arm: DFUExperimentArm,
        config: DFUExperimentConfig,
        phase: DFUExperimentPhase,
        sentTimingShots: Int,
        clickedAt: TimeInterval,
        now: TimeInterval,
        evaluation: DFUExperimentEvaluation,
        reconnectTimedOut: Bool,
        deviceSwapSuspected: Bool,
        ownershipUnclear: Bool
    ) -> DFUExperimentSendStop? {
        let sent = max(0, sentTimingShots)
        let elapsed = now - clickedAt

        if sent >= arm.maxTimingShotCount {
            return .secondShotSent
        }

        if phase == .ended {
            if evaluation.outcome == .confirmed { return .earlyStopConfirmed }
            if sent == 0 { return .notStarted }
            return .observationCeiling
        }

        if arm.sendsRebootFirst {
            if reconnectTimedOut { return .reconnectTimeout }
            if deviceSwapSuspected { return .swapSuspected }
            if ownershipUnclear { return .ownershipUnclear }
        }

        if evaluation.outcome == .confirmed { return .earlyStopConfirmed }

        if elapsed >= config.sharedObservationCeilingSeconds { return .observationCeiling }

        if evaluation.attribution == .unknownDevice { return .targetUnresolved }

        if phase == .idle, sent == 0 { return .notStarted }

        return nil
    }

    // MARK: - 结束观察

    /// 只有「本轮目标确认进入 DFU」或「15.0s 上限」或 Arm 2 的硬终止才结束观察。
    ///
    /// 第 2 枪发完、目标端口暂时看不到、其它端口出现 DFU 都不会结束观察：
    /// 本轮目标可能还在重启/重连/重新枚举，必须继续被动观察。
    static func shouldEndObservation(
        arm: DFUExperimentArm,
        config: DFUExperimentConfig,
        sentTimingShots: Int,
        clickedAt: TimeInterval,
        now: TimeInterval,
        evaluation: DFUExperimentEvaluation,
        reconnectTimedOut: Bool,
        deviceSwapSuspected: Bool,
        ownershipUnclear: Bool
    ) -> DFUExperimentObservationEnd? {
        // 本轮目标确认进入 DFU 是唯一可以提前结束观察的"成功"原因。
        if evaluation.outcome == .confirmed { return .confirmedThisCycle }

        // Arm 2 的硬终止只因为"这一轮已经不可能再判定目标"，不因为暂时看不到目标。
        if arm.sendsRebootFirst {
            if reconnectTimedOut { return .reconnectTimeout }
            if deviceSwapSuspected { return .swapSuspected }
            if ownershipUnclear { return .ownershipUnclear }
        }

        if now - clickedAt >= config.sharedObservationCeilingSeconds {
            return .observationCeiling
        }

        return nil
    }

    // MARK: - 发送闸门

    /// 是否允许发出下一枪 `0x106`。
    ///
    /// `sentTimingShots` 是本轮**已经成功发出**的 `0x106` 数量（0-based 计数）；
    /// 只允许在 `.timingShots` / `.observing` 阶段、未发满 2 枪、且仍在 15.0s 共用上限内发送。
    static func canDispatchTimingShot(
        arm: DFUExperimentArm,
        config: DFUExperimentConfig,
        phase: DFUExperimentPhase,
        sentTimingShots: Int,
        clickedAt: TimeInterval,
        now: TimeInterval
    ) -> Bool {
        guard sentTimingShots >= 0 else { return false }
        guard sentTimingShots < arm.maxTimingShotCount else { return false }

        let elapsed = now - clickedAt
        guard elapsed >= 0, elapsed < config.sharedObservationCeilingSeconds else {
            return false
        }

        switch phase {
        case .timingShots, .observing:
            return true
        case .idle, .awaitingRebootReconnect, .reconnectedAwaitingReady, .ended:
            return false
        }
    }

    /// Arm 2 是否允许发出 `0x105`（必须是显式授权后的第一次；Arm 0/1 恒 false）。
    static func canRequestReboot(
        arm: DFUExperimentArm,
        explicitlyAuthorized: Bool,
        sentTimingShots: Int,
        rebootAlreadyRequested: Bool
    ) -> Bool {
        guard arm == .arm2PathARebootThenDFU else { return false }
        guard explicitlyAuthorized else { return false }
        guard sentTimingShots == 0 else { return false }
        return !rebootAlreadyRequested
    }

    /// Arm 2 `0x105` → 重连超时判定。
    ///
    /// - 从未请求重启 → 不超时。
    /// - 已经观察到同口重连 → 不超时（否则会因一次慢重连丢掉可用的设备）。
    /// - 否则从 `rebootRequestedAt` 起算，达到 `arm2ReconnectTimeoutSeconds` 即超时。
    static func hasReconnectTimedOut(
        config: DFUExperimentConfig,
        rebootRequestedAt: TimeInterval?,
        now: TimeInterval,
        reconnectObservedAt: TimeInterval?
    ) -> Bool {
        guard let rebootRequestedAt else { return false }
        if let reconnectObservedAt, reconnectObservedAt <= now {
            return false
        }
        let elapsed = now - rebootRequestedAt
        guard elapsed > 0 else { return false }
        return elapsed >= config.arm2ReconnectTimeoutSeconds
    }

    /// 由观察结论 + 是否发过枪推导最终 outcome（失败/无法判定/确认成功）。
    ///
    /// - 已确认进入 DFU 属观察事实：即使后端全失败也不会被推翻。
    /// - 一枪都没发出去时绝不写 FAILED（没有发送事实就既不能判成功也不能判失败）。
    /// - 其余一律保持 UNDETERMINED：UNKNOWN 不升级。
    static func outcome(
        evaluation: DFUExperimentEvaluation,
        sentTimingShots: Int,
        backendFailedAll: Bool
    ) -> DFUExperimentOutcome {
        if evaluation.outcome == .confirmed { return .confirmed }
        guard sentTimingShots > 0 else { return .undetermined }
        if evaluation.outcome == .failed { return .failed }
        if backendFailedAll { return .failed }
        return .undetermined
    }

    // MARK: - 身份键规范化（仅本文件内部使用）

    /// 统一 `ecid:<大写去 0x>` / `registry:<大写>` 身份键格式。
    /// 观察记录与点击前快照两侧都走同一套规范化，避免大小写/`0x` 前缀造成漏判。
    private static func normalizedIdentityKey(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let colon = trimmed.firstIndex(of: ":") else {
            return "raw:" + trimmed.lowercased()
        }
        let prefix = trimmed[..<colon].lowercased()
        let payload = String(trimmed[trimmed.index(after: colon)...])
        switch prefix {
        case "ecid":
            guard let value = normalizedECID(payload) else { return nil }
            return "ecid:" + value
        case "registry":
            let value = payload
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .uppercased()
            guard !value.isEmpty else { return nil }
            return "registry:" + value
        default:
            return prefix + ":"
                + payload.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func normalizedKnownIdentities(_ keys: Set<String>) -> Set<String> {
        Set(keys.compactMap { normalizedIdentityKey($0) })
    }

    /// ECID 归一化：去空白、去 `0x` 前缀、转大写。
    private static func normalizedECID(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty
        else { return nil }
        if value.lowercased().hasPrefix("0x") {
            value = String(value.dropFirst(2))
        }
        value = value
            .uppercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// 观察记录的身份键：优先 ECID，其次 registry ID；都没有则无法判定身份。
    private static func identityKeyForRecord(
        ecid: String?,
        registryID: String?
    ) -> String? {
        if let ecidValue = normalizedECID(ecid) {
            return "ecid:" + ecidValue
        }
        if let registry = registryID?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !registry.isEmpty {
            return "registry:" + registry.uppercased()
        }
        return nil
    }
}

/// 统一时间轴记录结构：所有毫秒显示都从这里出，测试直接断言。
struct DFUExperimentTimeline: Equatable, Sendable {
    var arm: DFUExperimentArm
    var targetPortKey: String
    var clickedAt: TimeInterval              // t = 0
    var rebootRequestedAt: TimeInterval?     // Arm 2 0x105
    var reconnectObservedAt: TimeInterval?   // Arm 2 断连→同口重连
    var readyAt: TimeInterval?               // Arm 2 归属清晰就绪
    var firstShotAt: TimeInterval?           // 点击 → 首枪 0x106
    var secondShotAt: TimeInterval?
    var confirmedAt: TimeInterval?
    var endedAt: TimeInterval?
    var outcome: DFUExperimentOutcome
    var sendStop: DFUExperimentSendStop
    var observationEnd: DFUExperimentObservationEnd
    var actualTargetPorts: [String]
    var endReason: String

    /// 毫秒格式化；nil → "N/A"。固定 1 位小数，例 "2300.0"。
    static func milliString(_ value: TimeInterval?) -> String {
        guard let value else { return "N/A" }
        return String(format: "%.1f", value * 1000.0)
    }

    /// 两个时间点之差（毫秒）；任一为 nil → "N/A"。
    static func milliDelta(from: TimeInterval?, to: TimeInterval?) -> String {
        guard let from, let to else { return "N/A" }
        return milliString(to - from)
    }

    /// 结构化摘要行（不含行首时间戳，由调用方加）。
    ///
    /// 逐字包含契约锁定的 key，顺序固定：
    /// arm= / outcome= / send_stop= / observation_end= / end_reason= /
    /// t0_click_ms=0.0 / click_to_first_shot_ms= / inter_shot_ms= /
    /// arm2_reboot_to_reconnect_ms= / arm2_reconnect_to_ready_ms= /
    /// click_to_confirm_ms= / click_to_end_ms= / actual_target_ports=
    func summaryLines() -> [String] {
        let isArm2 = arm == .arm2PathARebootThenDFU
        return [
            "arm=\(arm.rawValue)",
            "outcome=\(outcome.rawValue)",
            "send_stop=\(sendStop.rawValue)",
            "observation_end=\(observationEnd.rawValue)",
            "end_reason=\(endReason)",
            "t0_click_ms=0.0",
            "click_to_first_shot_ms=\(Self.milliDelta(from: clickedAt, to: firstShotAt))",
            "inter_shot_ms=\(Self.milliDelta(from: firstShotAt, to: secondShotAt))",
            "arm2_reboot_to_reconnect_ms=\(isArm2 ? Self.milliDelta(from: rebootRequestedAt, to: reconnectObservedAt) : "N/A")",
            "arm2_reconnect_to_ready_ms=\(isArm2 ? Self.milliDelta(from: reconnectObservedAt, to: readyAt) : "N/A")",
            "click_to_confirm_ms=\(Self.milliDelta(from: clickedAt, to: confirmedAt))",
            "click_to_end_ms=\(Self.milliDelta(from: clickedAt, to: endedAt))",
            "actual_target_ports=\(Self.joinedPortKeys(actualTargetPorts))",
        ]
    }

    /// 实际发送过的目标端口：去空白、去重（保留首次出现顺序）、空集 → "none"。
    private static func joinedPortKeys(_ ports: [String]) -> String {
        var seen = Set<String>()
        var ordered: [String] = []
        for raw in ports {
            let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            if seen.insert(key).inserted { ordered.append(key) }
        }
        return ordered.isEmpty ? "none" : ordered.joined(separator: ",")
    }
}
