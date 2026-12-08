import Foundation

struct PrewarmUIProgressUpdate: Equatable {
    var stepText: String
    var overallFraction: Double?
}

/// Stateful, monotonic parser for one pre-warm attempt.
/// Input is private MobileDevice framework log text, not helper JSON alone.
final class PrewarmUIProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var phaseRank = 0
    private var maxOverall = 0.0
    private var op78CycleIndex = 0
    private var lastOp78Progress = -1
    private let reviveMode: Bool

    init(revive: Bool = false) {
        self.reviveMode = revive
    }

    private static let stageTitles: [Int: String] = [
        1: "第 1/4 步：DFU 引导传输",
        2: "第 2/4 步：切入恢复环境",
        3: "第 3/4 步：写入系统镜像",
        4: "第 4/4 步：固件写入与系统收尾",
    ]

    /// R11.31.10（9B）：RestoreOS 阶段完成、设备进入重连/过渡态时的**只读**提示。
    /// 只替换步骤文案；不触发 `.success`、不把进度改写为 100%、不改超时/终态。
    static let restoreOSPhaseCompleteHint =
        "RestoreOS 阶段已完成，等待设备重连终态…"

    private static func isRestoreOSPhaseFinished(_ lower: String) -> Bool {
        lower.contains("finished restoreos restore phase: successful")
    }

    private static func isRestoringToTransitioning(_ lower: String) -> Bool {
        lower.contains("changing state from 'restoring' to 'transitioning'")
    }

    func ingest(_ line: String) -> PrewarmUIProgressUpdate? {
        lock.lock(); defer { lock.unlock() }
        let lower = line.lowercased()
        if reviveMode {
            if lower.contains("bootedos mode device connected") {
                guard 4 >= phaseRank else { return nil }
                phaseRank = 4
                maxOverall = max(maxOverall, 0.98)
                return PrewarmUIProgressUpdate(
                    stepText: "第 3/3 步：等待设备启动",
                    overallFraction: maxOverall)
            }
            if lower.contains("finished restoreos restore phase: successful")
                || lower.contains("restore succeeded") {
                guard 4 >= phaseRank else { return nil }
                phaseRank = 4
                maxOverall = max(maxOverall, 0.92)
                // R11.31.10（9B）：只换步骤提示，进度与终态判定保持原样。
                return PrewarmUIProgressUpdate(
                    stepText: Self.isRestoreOSPhaseFinished(lower)
                        ? Self.restoreOSPhaseCompleteHint
                        : "第 3/3 步：等待设备启动",
                    overallFraction: maxOverall)
            }
            if let pct = matchDeviceProgress("restore device", 80) {
                guard 2 >= phaseRank else { return nil }
                phaseRank = 2
                maxOverall = max(maxOverall, 0.30 + 0.12 * pct)
                return PrewarmUIProgressUpdate(
                    stepText: "第 2/3 步：更新系统固件与引导",
                    overallFraction: maxOverall)
            }
            if let pct = matchDeviceProgress("restore device", 18) {
                guard 2 >= phaseRank else { return nil }
                phaseRank = 2
                maxOverall = max(maxOverall, 0.42 + 0.23 * pct)
                return PrewarmUIProgressUpdate(
                    stepText: "第 2/3 步：更新系统固件与引导",
                    overallFraction: maxOverall)
            }
            if let pct = matchDeviceProgress("restore device", 78) {
                guard 2 >= phaseRank else { return nil }
                phaseRank = 2
                maxOverall = max(maxOverall, 0.65 + 0.23 * pct)
                return PrewarmUIProgressUpdate(
                    stepText: "第 2/3 步：更新系统固件与引导",
                    overallFraction: maxOverall)
            }
            if lower.contains("recovery mode device connected")
                || lower.contains("transitioning")
                || lower.contains("restoreos")
                || matchDeviceProgress("dfu device", 2) != nil {
                guard 1 >= phaseRank else { return nil }
                phaseRank = 1
                maxOverall = max(maxOverall, lower.contains("recovery") ? 0.30 : 0.12)
                return PrewarmUIProgressUpdate(
                    stepText: "第 1/3 步：DFU 引导与恢复模式",
                    overallFraction: maxOverall)
            }
            return nil
        }
        var candidateRank = 0
        var candidateFraction = 0.0

        func matchDeviceProgress(_ device: String, _ operation: Int) -> Double? {
            guard let deviceRange = lower.range(of: "<\(device)") else { return nil }
            let tail = lower[deviceRange.lowerBound...]
            guard let close = tail.range(of: ">") else { return nil }
            let rest = lower[close.upperBound...]
            let prefix = "operation \(operation) progress "
            guard let range = rest.range(of: prefix) else { return nil }
            let digits = rest[range.upperBound...].prefix { $0.isNumber }
            guard let pct = Int(digits), (0...100).contains(pct) else { return nil }
            return Double(pct) / 100.0
        }

        if lower.contains("sent image successfully") {
            return nil
        }
        // R11.31.10（9B）：“RestoreOS 阶段已完成，等待设备重连终态…” 无侵入提示。
        // 只更新步骤文案；不宣布 success、不改写 overallFraction 为 100%，
        // 也不参与任何超时/终态/lease 判定。
        if Self.isRestoreOSPhaseFinished(lower) {
            guard 4 >= phaseRank else { return nil }
            phaseRank = 4
            maxOverall = max(maxOverall, 0.92)
            return PrewarmUIProgressUpdate(
                stepText: Self.restoreOSPhaseCompleteHint,
                overallFraction: maxOverall)
        }
        if Self.isRestoringToTransitioning(lower) {
            // 末期（已进入第 4/4 步）出现该状态切换：只提示等待设备重连。
            if phaseRank >= 4 {
                return PrewarmUIProgressUpdate(
                    stepText: Self.restoreOSPhaseCompleteHint,
                    overallFraction: maxOverall)
            }
            // 早期日志若出现同名状态串，保留既有 0.09 阶段映射，
            // 进度仍单调且低于终态。
            guard 2 >= phaseRank else { return nil }
            phaseRank = 2
            maxOverall = max(maxOverall, 0.09)
            return PrewarmUIProgressUpdate(
                stepText: Self.restoreOSPhaseCompleteHint,
                overallFraction: maxOverall)
        }
        if lower.contains("dfu succeeded") {
            candidateRank = 1; candidateFraction = 0.08
        } else if let pct = matchDeviceProgress("dfu device", 2) {
            candidateRank = 1; candidateFraction = 0.04 + 0.04 * pct
        } else if lower.contains("tss") {
            candidateRank = 1
            candidateFraction = lower.contains("response") || lower.contains("signed")
                ? 0.04 : 0.02
        } else if lower.contains("transitioning") {
            candidateRank = 2; candidateFraction = 0.09
        } else if lower.contains("recovery mode device connected") {
            candidateRank = 2; candidateFraction = 0.11
        } else if lower.contains("<recovery mode device") {
            candidateRank = 2; candidateFraction = 0.13
        } else if let pct = matchDeviceProgress("restore device", 13) {
            candidateRank = 3; candidateFraction = 0.15 + 0.40 * pct
        } else if let pct = matchDeviceProgress("restore device", 78) {
            let percent = Int((pct * 100).rounded())
            if lastOp78Progress >= 0, percent + 10 < lastOp78Progress {
                op78CycleIndex += 1
            }
            lastOp78Progress = percent
            let cycle = min(op78CycleIndex, 6)
            candidateRank = 4
            candidateFraction = min(0.91, 0.55 + 0.06 * Double(cycle) + 0.06 * pct)
        } else if lower.contains("using bootability bundle") {
            candidateRank = 4; candidateFraction = 0.92
        } else if lower.contains("seal_system_volume") {
            candidateRank = 4; candidateFraction = 0.95
        } else if lower.contains("create_system_snapshot")
            || lower.contains("unmount_filesystems") {
            candidateRank = 4; candidateFraction = 0.96
        } else if lower.contains("restore succeeded")
            || lower.contains("finished restoreos restore phase: successful") {
            candidateRank = 4; candidateFraction = 0.92
        } else if lower.contains("bootedos mode device connected") {
            candidateRank = 4; candidateFraction = 0.98
        } else if lower.contains("<restore device") {
            // First Restore Device activity only completes phase 2.
            candidateRank = 2; candidateFraction = 0.15
        } else {
            return nil
        }

        guard candidateRank >= phaseRank else { return nil }
        phaseRank = candidateRank
        maxOverall = max(maxOverall, min(0.99, candidateFraction))
        return PrewarmUIProgressUpdate(
            stepText: Self.stageTitles[candidateRank] ?? "预热 Restore",
            overallFraction: maxOverall)
    }
}

enum PrewarmUIProgressParser {
    /// Stateless convenience for one line; production uses PrewarmUIProgressTracker.
    static func parse(line: String) -> PrewarmUIProgressUpdate? {
        PrewarmUIProgressTracker().ingest(line)
    }
}

enum PrewarmOutcomeClassification {
    static func restoreOutcome(
        status: PrewarmRestoreOutcome.Status,
        interrupted: Bool,
        exitCode: Int32? = nil,
        finalReason: String? = nil,
        finalInterrupted: Bool? = nil,
        finalTerminal: Bool? = nil
    ) -> RestoreOutcome {
        let mapped: RestoreOutcome
        switch status {
        case .succeeded: mapped = .success
        case .deviceFailed, .refused, .helperUnavailable,
             .launchFailed, .frameworkError, .bundleInvalid:
            mapped = .failure
        case .noTerminal, .timedOut, .protocolError:
            mapped = .unknown
        }
        let cancelledExit = exitCode == 143 || exitCode == 15 || exitCode == 2
        if status == .noTerminal, interrupted, cancelledExit,
           finalReason == "STOPPED_BY_SIGNAL",
           finalInterrupted == true, finalTerminal == false {
            return .canceled
        }
        return mapped
    }
}
