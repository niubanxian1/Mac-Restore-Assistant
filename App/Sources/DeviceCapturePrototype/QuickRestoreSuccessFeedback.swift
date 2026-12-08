import Foundation

/// R11.31.1（A2 / A3）：主页「刷机成功」反馈的纯决策层。
///
/// 本文件只做投影：不启动任务、不写历史、不改设备反馈、不产生任何成功
/// 结论。成功事实只来自 `RestoreWorkspaceModel` 的终态快照
/// （`outcome == .success`）与 `GoldenBaselineStore` 的建档结果；这里负责
/// 判断「哪一条成功终态属于当前选中的端口」「耗时/固件/建档状态怎么显示」。
enum QuickRestoreSuccessPolicy {

    // MARK: - A2：成功终态选择

    /// 最近一次成功终态。只看 `outcome == .success`，失败 / 取消 / UNKNOWN
    /// 一律不进入成功横幅；端口不匹配时返回 nil（绝不拿另一台设备的结果
    /// 冒充当前端口的成功）。
    static func recentSuccessTask(
        primary: RestoreTaskSnapshot?,
        secondary: RestoreTaskSnapshot?,
        selectedPortKey: String
    ) -> RestoreTaskSnapshot? {
        let candidates = [primary, secondary]
            .compactMap { $0 }
            .filter { $0.outcome == .success }
        guard !candidates.isEmpty else { return nil }
        let key = selectedPortKey.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if key.isEmpty {
            // 没有选中端口时无法证明归属，只能采用最近一条成功终态；
            // 该分支主要用于无端口概念的夹具与空载窗口。
            return candidates.first
        }
        return candidates.first { $0.target.portKey == key }
    }

    // MARK: - 真实耗时（绝不显示 00:00）

    /// 真实耗时兜底链：生命周期实测 → finishedAt-processStartedAt →
    /// finishedAt-userConfirmedAt。只有严格 > 0 才返回，避免把未知耗时
    /// 显示成 00:00。
    static func durationSeconds(
        for task: RestoreTaskSnapshot
    ) -> TimeInterval? {
        if let seconds = task.lifecycle.processWallDurationSeconds,
           isValidDuration(seconds) {
            return seconds
        }
        guard let finished = task.finishedAt else { return nil }
        if let started = task.processStartedAt {
            let seconds = finished.timeIntervalSince(started)
            if isValidDuration(seconds) { return seconds }
        }
        let fallback = finished.timeIntervalSince(task.userConfirmedAt)
        return isValidDuration(fallback) ? fallback : nil
    }

    /// 耗时文本；nil 表示不显示。向上取整到 1 秒，保证任何可见耗时都
    /// 不是 `00:00`。
    static func durationText(_ seconds: TimeInterval?) -> String? {
        guard let seconds, isValidDuration(seconds) else { return nil }
        return BaselineDiffSummary.durationText(max(1, seconds.rounded()))
    }

    private static func isValidDuration(_ seconds: TimeInterval) -> Bool {
        seconds.isFinite && seconds > 0
    }

    // MARK: - 固件版本 / 构建号

    static func firmwareText(for task: RestoreTaskSnapshot) -> String? {
        let version = task.metadata?.productVersion?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let build = task.metadata?.productBuild?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var pieces: [String] = []
        if !version.isEmpty { pieces.append("macOS \(version)") }
        if !build.isEmpty { pieces.append(build) }
        if !pieces.isEmpty { return pieces.joined(separator: " · ") }
        let fileName = task.ipswURL.lastPathComponent
        return fileName.isEmpty ? nil : fileName
    }

    // MARK: - 基准建档状态

    /// `GoldenBaselineStore.handleTerminalTask` 在成功终态后台建档时写入
    /// 这段前缀文案；本 UI 只读它的进度语义，不触碰建档实现。
    static let baselineCaptureInFlightPrefix = "正在后台脱敏并建立"

    static func isBaselineCaptureInFlight(_ message: String) -> Bool {
        message.hasPrefix(baselineCaptureInFlightPrefix)
    }

    /// 已命中本机 → 「已自动更新本机基准」；后台建档 → 「后台建档中…」；
    /// 其余（无基准 / 仅内置基准）→ 「未建档」。
    static func baselineStatusText(
        availability: GoldenBaselineAvailability,
        captureMessage: String
    ) -> String {
        // 本次成功终态正在后台建档时，优先展示真实进度，而不是上一轮
        // 已存在的本机基准。
        if isBaselineCaptureInFlight(captureMessage) {
            return "后台建档中…"
        }
        if availability.source == .local {
            return "已自动更新本机基准"
        }
        return "未建档"
    }

    // MARK: - A2：横幅展示模型

    static func banner(
        for task: RestoreTaskSnapshot,
        baseline: GoldenBaselineAvailability,
        captureMessage: String
    ) -> QuickRestoreSuccessBannerPresentation {
        let isRevive = task.operation == .revive
        return QuickRestoreSuccessBannerPresentation(
            taskID: task.id,
            isRevive: isRevive,
            titleText: isRevive ? "唤醒成功" : "恢复成功",
            firmwareText: firmwareText(for: task),
            durationText: durationText(durationSeconds(for: task)),
            baselineText: baselineStatusText(
                availability: baseline,
                captureMessage: captureMessage),
            hasRawArchive: task.rawArchive != nil)
    }

    // MARK: - A3：左栏成功接管行

    /// 无活跃恢复、且当前选中端口存在成功终态时，用绿色单行接管
    /// `executionFeedback`，压掉刷机前残留的橙色 DFU 观察警告；
    /// 否则返回 nil，左栏维持真实设备反馈。
    static func sidebarFeedback(
        primary: RestoreTaskSnapshot?,
        secondary: RestoreTaskSnapshot?,
        selectedPortKey: String,
        isRestoreActive: Bool
    ) -> RestoreSidebarSuccessFeedback? {
        guard !isRestoreActive else { return nil }
        guard let task = recentSuccessTask(
            primary: primary,
            secondary: secondary,
            selectedPortKey: selectedPortKey) else { return nil }
        return RestoreSidebarSuccessFeedback(
            taskID: task.id,
            isRevive: task.operation == .revive)
    }
}

/// A2：主页快捷卡空闲态的绿色成功横幅数据。
struct QuickRestoreSuccessBannerPresentation: Equatable, Sendable {
    let taskID: UUID
    let isRevive: Bool
    let titleText: String
    let firmwareText: String?
    let durationText: String?
    let baselineText: String
    let hasRawArchive: Bool
}

/// A3：左栏 `executionFeedback` 的单行绿色接管数据。
///
/// `titleText` 保持源码中文字面量，渲染时再走 `L10n.t`，便于单测在无
/// UI 环境下断言决策结果。
struct RestoreSidebarSuccessFeedback: Equatable, Sendable {
    let taskID: UUID
    let isRevive: Bool

    var titleText: String {
        isRevive ? "上次唤醒成功" : "上次恢复成功"
    }

    var lineText: String {
        "✓ " + titleText + " · 详情"
    }
}

/// R11.31.3（P1-5）：成功提示归属所需的「当前设备」事实。
///
/// 同口换板后端口键不变；只有 ECID 与连接代次能证明「还是上一台机器」。
struct QuickRestoreSuccessCurrentDevice: Equatable, Sendable {
    let portKey: String
    let ecid: String?
    let connectionGeneration: UInt64?

    init(
        portKey: String,
        ecid: String? = nil,
        connectionGeneration: UInt64? = nil
    ) {
        self.portKey = portKey
        self.ecid = ecid
        self.connectionGeneration = connectionGeneration
    }

    /// 端口键空 = 没有可证明的当前端口，一律 fail-closed。
    var normalizedPortKey: String {
        portKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 空 ECID = 当前设备身份不可确认，不能证明「还是上一台机器」。
    var normalizedECID: String? {
        let value = ecid?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }

    /// 连接代次 0 是 `ObservedDevice` 的「未记录」哨兵，不能用来证明换机；
    /// 此时 ECID 仍然唯一标识同一台物理机器。
    var knownConnectionGeneration: UInt64? {
        guard let connectionGeneration, connectionGeneration > 0 else {
            return nil
        }
        return connectionGeneration
    }
}

extension QuickRestoreSuccessPolicy {
    // MARK: - R11.31.3（P1-5）：同口换板严格归属

    /// 成功终态必须同时属于当前端口、当前 ECID 与当前连接代次。
    ///
    /// - 端口键为空 / 当前设备不可确认（无观察设备、ECID 为空）→ nil；
    /// - 同一端口但 ECID 不同（换板）→ nil；
    /// - 同一端口同一 ECID 但连接代次不同（重新枚举）→ nil；
    /// - 连接代次 0（未记录）时只以 ECID 证明同一台机器。
    ///
    /// 旧记录不会被删除，仍可在历史列表中查看，只是不再冒充当前设备的成功。
    static func recentSuccessTask(
        primary: RestoreTaskSnapshot?,
        secondary: RestoreTaskSnapshot?,
        currentDevice: QuickRestoreSuccessCurrentDevice?
    ) -> RestoreTaskSnapshot? {
        guard let currentDevice else { return nil }
        let key = currentDevice.normalizedPortKey
        guard !key.isEmpty else { return nil }
        guard let currentECID = currentDevice.normalizedECID else {
            return nil
        }
        let generation = currentDevice.knownConnectionGeneration
        let candidates = [primary, secondary]
            .compactMap { $0 }
            .filter { $0.outcome == .success }
        return candidates.first { task in
            guard task.target.portKey == key else { return false }
            let taskECID = task.target.canonicalHex.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard !taskECID.isEmpty,
                  taskECID.caseInsensitiveCompare(currentECID) == .orderedSame
            else { return false }
            if let generation,
               task.target.connectionGeneration != generation {
                return false
            }
            return true
        }
    }

    /// 左栏绿色接管行的严格版本：设备已更换时立即让位给真实设备反馈。
    static func sidebarFeedback(
        primary: RestoreTaskSnapshot?,
        secondary: RestoreTaskSnapshot?,
        currentDevice: QuickRestoreSuccessCurrentDevice?,
        isRestoreActive: Bool
    ) -> RestoreSidebarSuccessFeedback? {
        guard !isRestoreActive else { return nil }
        guard let task = recentSuccessTask(
            primary: primary,
            secondary: secondary,
            currentDevice: currentDevice) else { return nil }
        return RestoreSidebarSuccessFeedback(
            taskID: task.id,
            isRevive: task.operation == .revive)
    }
}
