import Foundation

/// R11.23：Recovery 序列「观察驱动提前停止」的纯策略。
///
/// 既有源码语义（`DeviceControlModel.performTestBootOptionsTriple()`，不改动）：
/// - 固定点击时选中的同一主机端口，按 0/3/6/9/12 秒发送 5 次**普通** `reboot`；
/// - 15 秒窗口；窗口结束只汇报「恢复模式请求已完成」；
/// - 不调用 `reboot serial`/DVEn，不自动宣告已经进入 Recovery，更不宣告成功。
///
/// 本策略只新增一个判断：当目标物理端口上出现合格的 Recovery 观察时，哪些
/// 「尚未发起」的重启请求可以取消。它没有副作用、不能发送命令，也没有
/// USB product-name 参数——"Apple Mobile Device (Recovery Mode)" 这类字符串
/// 只是展示信息，永远不能成为目标绑定或成功证据。
enum RecoverySequencePolicy {

    /// 五次普通重启相对点击时刻的绝对偏移（秒）。语义来源：
    /// `performTestBootOptionsTriple` 中的 `offsets`。
    static let offsets: [TimeInterval] = [0, 3, 6, 9, 12]

    /// 序列观察窗口：点击后 15 秒结束。
    static let windowSeconds: TimeInterval = 15

    /// 一组 Recovery 序列包含的普通重启请求数。
    static var requestCount: Int { offsets.count }

    /// 判断单条观察是否允许提前停止剩余重启请求。
    ///
    /// 必须同时满足：
    /// - `mode == .recovery`；`.dfu` / `.connected` / `.unknown` 一律不停止；
    /// - 目标端口键非空，且候选端口键与之**完全相等**：端口身份是绑定权威，
    ///   ECID 相同但端口不同、或根本没有解析出端口，都不成立；
    /// - `alreadySubmittedIndices` 非空：至少已经发起过一次普通重启，避免把
    ///   点击前就存在的 Recovery 观察冒认成这次操作的确认；
    /// - `observedAt >= clickedAt`：早于点击的观察不能当作本次证据；
    /// - 两侧 ECID 都已知时必须一致（去空白、忽略大小写与 `0x` 前缀）。
    ///   任一侧未知时只保留端口证据，不臆造设备身份。
    ///
    /// 参数中刻意没有 product-name：USB 产品名不参与目标绑定。
    static func shouldEarlyStop(
        targetPortKey: String,
        targetECID: String?,
        candidatePortKey: String?,
        candidateECID: String?,
        mode: ObservedDeviceMode,
        observedAt: TimeInterval,
        clickedAt: TimeInterval,
        alreadySubmittedIndices: Set<Int>
    ) -> Bool {
        guard mode == .recovery else { return false }
        guard !targetPortKey.isEmpty else { return false }
        guard let candidatePortKey, candidatePortKey == targetPortKey else { return false }
        guard observedAt >= clickedAt else { return false }
        guard !alreadySubmittedIndices.isEmpty else { return false }
        if let targetECID = normalizedECID(targetECID),
           let candidateECID = normalizedECID(candidateECID),
           targetECID != candidateECID {
            return false
        }
        return true
    }

    /// 返回 `confirmedIndex` 及其之后、且尚未发起的请求下标（按计划顺序）。
    /// 调用方只允许取消这些任务。
    ///
    /// `confirmedIndex` 是 Recovery 观察被接受时那条重启请求的零基下标
    /// （`0` 表示第 1 次请求）。已提交或仍在飞行的请求不会出现在结果里；
    /// 确认点之前的未发起下标也不会被返回。
    static func remainingUnsentIndices(
        confirmedIndex: Int,
        alreadySubmittedIndices: Set<Int>
    ) -> [Int] {
        let floor = max(0, confirmedIndex)
        return offsets.indices.filter { index in
            index >= floor && !alreadySubmittedIndices.contains(index)
        }
    }

    /// 原始五次请求中尚未发起的下标（按计划顺序）。
    ///
    /// 这是「开始序列」的计划：只要存在唯一冻结目标就无条件开始；这里没有
    /// online、ECID、观察或 product-name 门槛，因此不会因为身份未知而拒绝
    /// 开始，也不会追加第 6 次请求。
    static func plannedIndices(
        alreadyStartedIndices: Set<Int> = []
    ) -> [Int] {
        offsets.indices.filter { !alreadyStartedIndices.contains($0) }
    }

    /// 序列终态的诚实标签。
    ///
    /// 只有「已发送过至少一次请求 + 提前停止 + 观察匹配」才返回
    /// `确认进入 Recovery`；其余情况只说明重启请求已经发送。两个标签都
    /// 不代表 Restore 成功。
    static func recoveryConfirmation(
        sentRequests: Int,
        earlyStop: Bool,
        matched: Bool
    ) -> String {
        if earlyStop, matched, sentRequests > 0 {
            return "确认进入 Recovery"
        }
        if sentRequests > 0 {
            return "重启请求已发送"
        }
        return "尚未发送重启请求"
    }

    private static func normalizedECID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutPrefix = trimmed.lowercased().hasPrefix("0x")
            ? String(trimmed.dropFirst(2))
            : trimmed
        let normalized = withoutPrefix.uppercased()
        return normalized.isEmpty ? nil : normalized
    }
}
