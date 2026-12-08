import Foundation

// MARK: - R11.31（工单 A）分层结构化脱敏「正常刷机基准包」

/// 基准档位：日常标准刷机大阶段 / 深度诊断细粒度。
enum GoldenBaselineTier: String, CaseIterable, Codable, Identifiable, Sendable {
    case standard
    case deep

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "标准"
        case .deep: return "深度"
        }
    }

    /// 列表排序：标准档在前。
    var sortOrder: Int {
        switch self {
        case .standard: return 0
        case .deep: return 1
        }
    }
}

/// 原始日志范围：双流完整未截断 → full_raw；任一截断或缺失 → partial_raw；
/// 完全没有原始日志归档 → 只保留内存尾部的 memory_tail。
enum GoldenBaselineLogScope: String, Codable, Equatable, Sendable {
    case fullRaw = "full_raw"
    case partialRaw = "partial_raw"
    case memoryTail = "memory_tail"

    var title: String {
        switch self {
        case .fullRaw: return "完整原始日志"
        case .partialRaw: return "部分原始日志"
        case .memoryTail: return "内存尾部（未保存原始日志）"
        }
    }
}

/// 原始日志保存实况：stdout/stderr 原始字节长度、是否存在、是否被 2 MiB 截断。
/// 仅用于如实展示，绝不把截断/缺流伪装成完整原始日志。
struct GoldenBaselineRawLogCapture: Codable, Equatable, Sendable {
    var stdoutBytes: Int?
    var stderrBytes: Int?
    var stdoutPresent: Bool
    var stderrPresent: Bool
    var stdoutTruncated: Bool
    var stderrTruncated: Bool

    var truncated: Bool { stdoutTruncated || stderrTruncated }
    var missingAnyStream: Bool { !stdoutPresent || !stderrPresent }
}

enum GoldenBaselineSource: String, Codable, Equatable, Sendable {
    /// 本机自采（Application Support）。
    case local
    /// 软件内置（.app/Contents/Resources）。
    case builtin

    var title: String {
        switch self {
        case .local: return "本机"
        case .builtin: return "内置"
        }
    }
}

/// `manifest.json`：机型、CPID/BDID、档位、固件版本、总耗时、采集日期、
/// 日志范围与脱敏校验标记。
struct GoldenBaselineManifest: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let modelIdentifier: String
    let chipID: Int?
    let boardID: Int?
    let tier: GoldenBaselineTier
    let productVersion: String?
    let productBuild: String?
    let totalDurationSeconds: TimeInterval?
    let capturedAt: Date
    let logScope: GoldenBaselineLogScope
    let sanitationVerified: Bool
    let sanitizerVersion: Int
    /// 原始日志保存实况（老版本 manifest 缺失该键时为 nil）。
    var rawLogCapture: GoldenBaselineRawLogCapture? = nil
}

/// `milestones.json`：正常阶段/节点的脱敏时间线。
struct GoldenBaselineMilestone: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let sequence: Int
    let timestampText: String
    let kind: String
    let title: String
}

/// 已装载的基准包（manifest + milestones + sanitized log）。
struct GoldenBaselinePackage: Equatable, Sendable {
    let manifest: GoldenBaselineManifest
    let milestones: [GoldenBaselineMilestone]
    let sanitizedLog: String
    let directoryURL: URL
    let source: GoldenBaselineSource
}

/// 识别即亮的装载状态。
struct GoldenBaselineAvailability: Equatable, Sendable {
    let modelIdentifier: String
    let tier: GoldenBaselineTier
    let source: GoldenBaselineSource?
    let totalDurationSeconds: TimeInterval?

    var isLoaded: Bool { source != nil }

    var badgeText: String? {
        guard let source else { return nil }
        return "✓ 日志基准已装载 · \(tier.title) · \(source.title)"
    }
}

/// 报错/中断后的差异定位摘要。
struct BaselineDiffSummary: Equatable, Sendable {
    let modelIdentifier: String
    let tier: GoldenBaselineTier
    let lastPassedMilestone: String?
    let interruptionMilestone: String?
    let expectedNextStep: String?
    let actualDurationSeconds: TimeInterval?
    let expectedDurationSeconds: TimeInterval?
    let failureText: String

    var durationDeltaSeconds: TimeInterval? {
        guard let actualDurationSeconds, let expectedDurationSeconds else {
            return nil
        }
        return actualDurationSeconds - expectedDurationSeconds
    }

    var durationDeltaText: String? {
        guard let delta = durationDeltaSeconds else { return nil }
        let sign = delta >= 0 ? "+" : "−"
        let total = Int(abs(delta).rounded())
        return String(format: "\(sign)%02d:%02d", total / 60, total % 60)
    }

    var lines: [String] {
        var result: [String] = []
        result.append("最后通过里程碑：" + (lastPassedMilestone ?? "未记录"))
        result.append("中断位置：" + (interruptionMilestone ?? "未识别"))
        result.append("同型号正常下一步：" + (expectedNextStep ?? "无基准后续阶段"))
        if let expected = expectedDurationSeconds {
            result.append("正常耗时：" + Self.durationText(expected)
                          + (durationDeltaText.map { " · 本次偏差 \($0)" } ?? ""))
        }
        if !failureText.isEmpty {
            result.append("失败摘要：" + failureText)
        }
        return result
    }

    /// 统一走 `GoldenBaselineDuration.displayText`：亚秒显示 `<1s`，
    /// 0/负/nil 由调用方省略，绝不回退成 `00:00`。
    static func durationText(_ seconds: TimeInterval) -> String {
        GoldenBaselineDuration.displayText(for: seconds) ?? "—"
    }
}

/// 设置页管理列表的轻量条目。
struct GoldenBaselineListItem: Equatable, Identifiable, Sendable {
    let modelIdentifier: String
    let tier: GoldenBaselineTier
    let source: GoldenBaselineSource
    let productVersion: String?
    let productBuild: String?
    let totalDurationSeconds: TimeInterval?
    let capturedAt: Date
    let logScope: GoldenBaselineLogScope
    let directoryURL: URL
    /// 原始日志保存实况（老包为 nil）。
    var rawLogCapture: GoldenBaselineRawLogCapture? = nil

    var id: String { modelIdentifier + "/" + tier.rawValue + "/" + source.rawValue }

    /// 设置列表如实展示日志范围，不把 partial_raw 写成 full_raw。
    var logScopeDisplayText: String { logScope.title }

    /// 设置列表附注：stdout/stderr 原始字节与截断/缺失标记。
    var rawLogDetailText: String? {
        guard let capture = rawLogCapture else { return nil }
        func bytes(_ value: Int?) -> String {
            guard let value else { return "缺失" }
            if value >= 1024 * 1024 {
                return String(format: "%.1f MiB", Double(value) / 1048576.0)
            }
            if value >= 1024 {
                return String(format: "%.1f KiB", Double(value) / 1024.0)
            }
            return "\(value) B"
        }
        var text = "stdout \(bytes(capture.stdoutBytes)) · stderr \(bytes(capture.stderrBytes))"
        if capture.truncated { text += " · 已截断" }
        if capture.missingAnyStream { text += " · 缺流" }
        return text
    }
}
