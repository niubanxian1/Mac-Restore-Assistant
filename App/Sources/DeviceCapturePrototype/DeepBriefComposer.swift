import Foundation

/// R6 深度简报：分享前的最终脱敏层。
///
/// 只作用于**派生文本**（简报/清单）；原始 `raw/`、`helper/` 日志是本地权威证据，
/// 允许原样包含设备标识，绝不改写、也绝不进入可分享副本。
enum DeepBriefRedaction {
    /// 必须原样保留的固定系统命令路径（不得被通用路径规则吞掉）。
    static let preservedCommands = [
        "/usr/bin/update_mcdp29xx", "/usr/bin/update_", "/usr/bin/newfs_apfs",
        "/sbin/mount_apfs", "/usr/bin/asr", "/usr/libexec/"
    ]

    static func apply(_ text: String) -> String {
        var value = text
        // 1) IPv6（含 fe80: 链路本地、2001:/fd00: 全球/唯一本地、::1 回环，以及 %scope）
        value = replace(value, #"fe80:[0-9a-fA-F:]+(%[A-Za-z0-9]+)?"#, "<link-local-ipv6>")
        value = replace(
            value,
            #"\b(?:[0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}(?:%[A-Za-z0-9]+)?\b"#,
            "<ipv6>")
        value = replace(value, #"\b::1\b"#, "<ipv6>")
        // 2) 临时目录里的 updater 输出（UUID 属于会话指纹级信息）
        value = replace(
            value,
            #"/(?:private/)?tmp/updater_output-[0-9A-Fa-f-]{8,}"#,
            "<tmp>/updater_output-<REDACTED_UUID>")
        value = replace(value, #"/(?:private/)?var/folders/[^\s"']+"#, "<tmp>")
        value = replace(value, #"/(?:private/)?tmp/[0-9A-Fa-f-]{8,}"#, "<tmp>/<REDACTED_UUID>")
        // 3) 本机用户主目录（保留固定的 /usr/bin 等系统路径）
        value = replace(value, #"/Users/[^/\s"']+"#, "<home>")
        // 4) ECID 的多种表示
        value = replace(value, #"(?i)\bECID\s*[:=]\s*(0x)?[0-9A-Fa-f]{4,20}"#, "ECID=<REDACTED>")
        value = replace(value, #"\b0x[0-9A-Fa-f]{12,16}\b"#, "<REDACTED_ECID>")
        value = replace(value, #"\b[0-9A-Fa-f]{16,}\b"#, "<REDACTED_HEX>")
        // 5) serial descriptor / Serial Number（CPID/BDID 是板卡型号，保留）
        value = replace(value, #"(?i)serial\s*[:=]\s*\S+"#, "serial=<REDACTED>")
        value = replace(value, #"(?i)Serial Number\s*[:=]\s*\S+"#, "Serial Number: <REDACTED>")
        // 6) 带空格的本机用户名（/Users/John Doe/...）
        value = replace(value, #"/Users/[^/\n]+"#, "<home>")
        return value
    }

    private static func replace(_ text: String, _ pattern: String, _ template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(
            in: text, range: range, withTemplate: template)
    }
}

/// R6 深度简报合成器：先建立事件关系，再按字节预算渲染。
enum DeepBriefComposer {
    struct SessionInfo {
        var startedAt: Date?
        var finishedAt: Date?
        var fingerprint: String?
        var ipswName: String?
        var model: String?
        var cpid: String?
        var bdid: String?
        var deviceResult: String
        var helperExit: Int
    }

    struct BlockLine {
        let number: Int      // 原始行号 Lxxxx
        let text: String
        let deviceSeconds: Double?  // 设备端 [HH:MM:SS.ffff-GMT]
    }

    // 预算（字节，UTF-8）
    static let priority1Budget = 2048
    static let priority2Budget = 14336
    static let priority3Budget = 4096
    static let priority4Budget = 6144

    private static let noiseFragments = [
        "withError:", "error=0", "waiting for child to exit", "child exited",
        "newfs_apfs", "mount_apfs", "restore-step-ids", "restore-step-names",
        "CHECKPOINT BEGIN:", "CHECKPOINT END:", "restore-outcome =",
        "exit status: 0", "ASR RESTORE PROGRESS:",
        "ramrod_display_set_granular_progress_forced:"
    ]

    private static let hexDumpPattern = try! NSRegularExpression(
        pattern: #"^(?:[0-9A-Fa-f]{2}\s+){4,}"#)
    private static let deviceTimePattern = try! NSRegularExpression(
        pattern: #"^\[(\d{2}):(\d{2}):(\d{2})\.(\d{4})-GMT\]"#)

    static func compose(
        blockText: String,
        startLine: Int,
        session: SessionInfo,
        updaterTextPresent: Bool,
        blockBytes: Int,
        blockLines: Int,
        blockCount: Int,
        closure: String,
        hostCheckpoint: (id: String?, name: String?, startLine: Int?, startDate: Date?,
                         failLine: Int?, failDate: Date?)?,
        baseline: GoldenBaselinePackage? = nil
    ) -> String {
        // 正文首行 = 开始标记行的下一行（1-based）。
        let lines = parseBlockLines(blockText, startLine: startLine + 1)

        var out: [String] = []
        out.append("# Diagnostic Brief")
        out.append("")
        out.append("> 权威原始证据为 `raw/device-restore-output.log`；本简报是派生视图，"
                   + "不构成硬件根因结论。分享前已做脱敏。")
        out.append("")

        // ---------- 优先级 1：首页与首败终态（~2 KiB） ----------
        out.append("## 1. 设备与任务概览（首败终态）")
        out.append("")
        out.append("- 机型: `\(session.model?.isEmpty == false ? session.model! : "UNVERIFIED")`")
        out.append("- CPID: `\(session.cpid ?? "UNVERIFIED")` / BDID: `\(session.bdid ?? "UNVERIFIED")`")
        out.append("- IPSW: `\(session.ipswName?.isEmpty == false ? session.ipswName! : "UNVERIFIED")`")
        if let fingerprint = session.fingerprint, fingerprint.count >= 12 {
            out.append("- 会话指纹: `\(DeepRestoreIdentity.displayForm(fingerprint))`（盐派生，非原始 ECID）")
        }
        out.append("- 最终设备结果: `\(session.deviceResult)` · 独立 helperExit: `\(session.helperExit)`")
        out.append("- 会话总耗时: \(sessionDurationText(session))")
        out.append("- 设备端输出: blocks=\(blockCount) · bytes=\(blockBytes) · lines=\(blockLines) · closure=`\(closure)`")
        out.append("- UPDATER_OUTPUT_STATUS: `\(updaterTextPresent ? "captured_in_device_restore_output" : "UNVERIFIED")`")
        out.append("- UPDATER_TEXT_PRESENT: `\(updaterTextPresent ? "YES" : "NO")`（通道未区分，见 UPDATER_OUTPUT_STATUS）")
        out.append("")
        if let first = hostCheckpoint, first.id != nil || first.failLine != nil {
            out.append("### 首个失败 checkpoint（first failure）")
            out.append("")
            out.append("- checkpoint: `\(first.id ?? "UNKNOWN")` (\(first.name ?? "UNKNOWN"))")
            if let line = first.startLine {
                out.append("- 主机观测 Started: `L\(line)` \(dateText(first.startDate))")
            }
            if let line = first.failLine {
                out.append("- 主机观测 Failed: `L\(line)` \(dateText(first.failDate))")
            }
            out.append("- 主机观测 checkpoint 耗时: \(durationText(first.startDate, first.failDate))")
            let deviceWindow = deviceFailureWindow(lines)
            out.append("- 设备端 BEGIN→FAILURE 耗时: \(deviceWindow.durationText)")
            out.append("- 叶子 vs 父级: 叶子为 `\(deviceWindow.leafId ?? "UNKNOWN")`；"
                       + "父级传播链 `\(deviceWindow.parentChain)`")
            out.append("")
            if let line = deviceWindow.failLine {
                out.append("```text")
                out.append("L\(line.number) | \(line.text)")
                out.append("```")
                out.append("")
            }
        }

        // ---------- 优先级 2：致死操作闭环（~14 KiB） ----------
        out.append("## 2. 致死操作闭环（命令 → 异常 → 全部重试 → 域错误）")
        out.append("")
        out.append(contentsOf: fatalClosure(lines: lines))
        out.append("")

        // ---------- 优先级 3：相邻并发成功与反证（~4 KiB） ----------
        out.append("## 3. 相邻并发成功与反证（防止误归属）")
        out.append("")
        out.append(contentsOf: adjacentEvidence(lines: lines))
        out.append("")

        // ---------- 优先级 4：精简全阶段时间线（4–6 KiB） ----------
        out.append("## 4. 精简全阶段时间线（覆盖 DFU → Recovery → RestoreOS 首败与终态）")
        out.append("")
        out.append(contentsOf: phaseTimeline(lines: lines, session: session))
        out.append("")

        // ---------- 优先级 5：深度块覆盖统计 ----------
        out.append("## 5. 设备端 Restore Output 覆盖统计")
        out.append("")
        out.append("- DEVICE_RESTORE_OUTPUT_BYTES: \(blockBytes)")
        out.append("- DEVICE_RESTORE_OUTPUT_LINES: \(blockLines)")
        out.append("- DEVICE_RESTORE_OUTPUT_BLOCKS: \(blockCount)")
        out.append("- DEVICE_RESTORE_OUTPUT_CLOSURE: `\(closure)`")
        out.append("- DEEP_DIAGNOSTIC_MODE: YES")
        out.append("")

        // ---------- 优先级 6：黄金基准对照（R11.31.20 C5） ----------
        // 只对照 manifest 的机型/档位/耗时与末段里程碑；基准日志本身不再重复
        // 写入简报（避免双份脱敏文本）。无基准时零变化。
        if let baseline {
            out.append("## 6. 黄金基准对照")
            out.append("")
            out.append("- 基准机型: `\(baseline.manifest.modelIdentifier)` · 档位: `\(baseline.manifest.tier.title)` · 来源: `\(baseline.source.title)`")
            out.append("- 基准采集: \(dateText(baseline.manifest.capturedAt)) · 基准总耗时: \(baselineDurationText(baseline.manifest.totalDurationSeconds))")
            if let expected = baseline.manifest.totalDurationSeconds,
               expected > 0,
               let startedAt = session.startedAt,
               let finishedAt = session.finishedAt {
                let actual = finishedAt.timeIntervalSince(startedAt)
                out.append("- 本次总耗时: \(String(format: "%.0fs", actual)) · 相对基准偏差: \(String(format: "%+.0fs", actual - expected))")
            }
            if let last = baseline.milestones.last {
                out.append("- 基准末段里程碑: `\(last.title)`（\(last.timestampText)）")
            }
            out.append("- 基准仅作正常流程对照，不构成硬件根因结论。")
            out.append("")
        }
        out.append("---")
        out.append("DERIVED_VIEW_ONLY=YES; HARDWARE_ROOT_CAUSE=UNVERIFIED")

        let rendered = DeepBriefRedaction.apply(out.joined(separator: "\n"))
        return enforceBudget(rendered)
    }

    // MARK: - 优先级 2

    private static func fatalClosure(lines: [BlockLine]) -> [String] {
        guard !lines.isEmpty else { return ["_（无设备端正文）_"] }
        var out: [String] = []

        // 重试轮次：以 “Could not find device” 作为失败锚点聚类。
        let anchors = lines.indices.filter {
            lines[$0].text.localizedCaseInsensitiveContains("Could not find device")
        }
        // 命令启动与首个具体异常
        if let commandLine = lines.first(where: {
            $0.text.localizedCaseInsensitiveContains("update_mcdp29xx")
        }) {
            out.append("- 命令启动: `L\(commandLine.number)` \(clip(commandLine.text))")
        }
        if let firstAnchor = anchors.first {
            let window = lines[max(0, firstAnchor - 6)...min(lines.count - 1, firstAnchor + 2)]
            out.append("- 首个具体异常（首轮全文）:")
            out.append("```text")
            for line in dedupeNoise(window) { out.append("L\(line.number) | \(clip(line.text))") }
            out.append("```")
        }

        if anchors.count > 1 {
            // 首轮 + 末轮完整，中间轮压缩为行号范围（长重复压缩）。
            let firstIndex = anchors.first!
            let lastIndex = anchors.last!
            let middleCount = max(0, anchors.count - 2)
            out.append("- 重试次数: 共 \(anchors.count) 次（首轮 L\(lines[firstIndex].number)"
                       + " · 末轮 L\(lines[lastIndex].number)"
                       + (middleCount > 0
                          ? " · 中间 \(middleCount) 轮见 L\(lines[anchors[1]].number)–L\(lines[anchors[anchors.count - 2]].number)"
                          : "")
                       + "）")
            let lastWindow = lines[max(0, lastIndex - 4)...min(lines.count - 1, lastIndex + 3)]
            out.append("- 末轮完整原文:")
            out.append("```text")
            for line in dedupeNoise(lastWindow) { out.append("L\(line.number) | \(clip(line.text))") }
            out.append("```")
        }

        // 非零退出码（全部保留）
        let exitLines = lines.filter {
            $0.text.localizedCaseInsensitiveContains("exit status:")
                && !$0.text.localizedCaseInsensitiveContains("exit status: 0")
        }
        if !exitLines.isEmpty {
            out.append("- 非零退出码（全部）:")
            for line in exitLines.prefix(12) {
                out.append("  - `L\(line.number)` \(clip(line.text))")
            }
        }

        // 域错误链
        let domainLines = lines.filter {
            let lowered = $0.text.lowercased()
            return lowered.contains("ramroderror") || lowered.contains("amrestoreerror")
                || lowered.contains("checkpoint failure")
        }
        if !domainLines.isEmpty {
            out.append("- 域错误链:")
            for line in domainLines.prefix(12) {
                out.append("  - `L\(line.number)` \(clip(line.text))")
            }
        }
        if out.isEmpty {
            out.append("_（未在设备端正文中找到致死闭环线索）_")
        }
        return out
    }

    // MARK: - 优先级 3

    private static func adjacentEvidence(lines: [BlockLine]) -> [String] {
        var out: [String] = []
        let others = lines.filter {
            let lowered = $0.text.lowercased()
            return (lowered.contains("update_tcon") && lowered.contains("success"))
                || lowered.contains("update_nand_firmware")
                || lowered.contains("finished restore phase")
        }
        if others.isEmpty {
            return ["_（未发现可作反证的相邻成功信号）_"]
        }
        for line in others.prefix(20) {
            out.append("- `L\(line.number)` \(clip(line.text))")
        }
        out.append("")
        out.append("> 这些相邻成功行**不归属**到失败命令；仅用于防止把并发成功误判为同一失败链。")
        return out
    }

    // MARK: - 优先级 4

    private static func phaseTimeline(lines: [BlockLine], session: SessionInfo) -> [String] {
        var out: [String] = []
        var completed = 0
        var phase = "会话开始"
        var sawRestoreOSFailure = false
        for line in lines {
            let text = line.text
            if let marker = phaseMarker(text) {
                if completed > 0 {
                    out.append("- （上一阶段折叠：完成 checkpoint \(completed) 个）")
                    completed = 0
                }
                phase = marker
                out.append("- `L\(line.number)` 进入 \(marker) · \(clip(text))")
                continue
            }
            if text.localizedCaseInsensitiveContains("Completed checkpoint") {
                completed += 1
                continue
            }
            if text.localizedCaseInsensitiveContains("CHECKPOINT FAILURE")
                || text.localizedCaseInsensitiveContains("failed with result") {
                sawRestoreOSFailure = true
                if completed > 0 {
                    out.append("- （本阶段折叠：完成 checkpoint \(completed) 个）")
                    completed = 0
                }
                out.append("- `L\(line.number)` 首败/终态 · \(clip(text))")
            }
        }
        if completed > 0 {
            out.append("- （末尾阶段折叠：完成 checkpoint \(completed) 个）")
        }
        if !sawRestoreOSFailure {
            out.append("- 终态: deviceResult=`\(session.deviceResult)` · helperExit=`\(session.helperExit)`")
        }
        if out.isEmpty {
            out.append("_（没有可用的阶段标记）_")
        }
        return out
    }

    private static func phaseMarker(_ text: String) -> String? {
        let lowered = text.lowercased()
        if lowered.contains("state:dfu") || lowered.contains("dfu mode device") { return "DFU" }
        if lowered.contains("state:recovery") { return "Recovery" }
        if lowered.contains("state:restoreos") || lowered.contains("restoreos restore phase") {
            return "RestoreOS"
        }
        return nil
    }

    // MARK: - 工具

    private static func parseBlockLines(_ text: String, startLine: Int) -> [BlockLine] {
        var result: [BlockLine] = []
        var number = startLine
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            var deviceSeconds: Double?
            if let match = deviceTimePattern.firstMatch(
                in: line, range: NSRange(line.startIndex..., in: line)) {
                deviceSeconds = secondsOfDay(line, match: match)
            }
            result.append(BlockLine(number: number, text: line, deviceSeconds: deviceSeconds))
            number += 1
        }
        return result
    }

    private static func secondsOfDay(_ line: String, match: NSTextCheckingResult) -> Double? {
        guard match.numberOfRanges >= 5,
              let hRange = Range(match.range(at: 1), in: line),
              let mRange = Range(match.range(at: 2), in: line),
              let sRange = Range(match.range(at: 3), in: line),
              let fRange = Range(match.range(at: 4), in: line),
              let h = Double(line[hRange]), let m = Double(line[mRange]),
              let s = Double(line[sRange]), let f = Double(line[fRange]) else { return nil }
        return h * 3600 + m * 60 + s + f / 10_000
    }

    private static func deviceFailureWindow(_ lines: [BlockLine])
        -> (durationText: String, leafId: String?, parentChain: String, failLine: BlockLine?) {
        let begin = lines.last { $0.text.localizedCaseInsensitiveContains("CHECKPOINT BEGIN: FIRMWARE:[") }
        let failure = lines.first { $0.text.localizedCaseInsensitiveContains("CHECKPOINT FAILURE") }
        var duration = "UNVERIFIED"
        if let begin, let failure,
           let a = begin.deviceSeconds, let b = failure.deviceSeconds {
            let delta = b >= a ? b - a : (86_400 - a + b)
            duration = String(format: "%.2fs", delta)
        }
        let leafId = failure.flatMap { extractCheckpointId($0.text) }
        var parents: [String] = []
        for id in ["0x0635", "0x067B"] where lines.contains(where: { $0.text.contains(id) }) {
            parents.append(id)
        }
        return (duration, leafId, parents.isEmpty ? "UNVERIFIED" : parents.joined(separator: " → "), failure)
    }

    private static func extractCheckpointId(_ text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"\[(0x[0-9A-Fa-f]{4})\]"#) else {
            return nil
        }
        guard let match = regex.firstMatch(
            in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private static func dedupeNoise<T: Sequence>(_ lines: T) -> [BlockLine] where T.Element == BlockLine {
        var out: [BlockLine] = []
        for line in lines {
            let lowered = line.text.lowercased()
            if noiseFragments.contains(where: { lowered.contains($0.lowercased()) }) { continue }
            if hexDumpPattern.firstMatch(
                in: line.text, range: NSRange(line.text.startIndex..., in: line.text)) != nil {
                continue
            }
            out.append(line)
        }
        return out
    }

    private static func clip(_ text: String, limit: Int = 320) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 3)) + "..."
    }

    private static func sessionDurationText(_ session: SessionInfo) -> String {
        guard let a = session.startedAt, let b = session.finishedAt else { return "UNVERIFIED" }
        let seconds = Int(b.timeIntervalSince(a))
        let minutes = seconds / 60
        return "\(seconds)s（\(minutes)m\(seconds % 60)s）"
    }

    private static func durationText(_ a: Date?, _ b: Date?) -> String {
        guard let a, let b else { return "UNVERIFIED" }
        return String(format: "%.1fs", b.timeIntervalSince(a))
    }

    private static func dateText(_ date: Date?) -> String {
        guard let date else { return "-" }
        let formatter = ISO8601DateFormatter()
        return formatter.string(from: date)
    }

    /// 严格执行 32,768 B：按优先级从低到高裁剪整段，绝不截断多字节字符。
    private static func baselineDurationText(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds > 0 else { return "UNKNOWN" }
        return String(format: "%.0fs", seconds)
    }

    private static func enforceBudget(_ text: String) -> String {
        guard Data(text.utf8).count > DiagnosticBriefBuilder.maximumBytes else { return text }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // 从尾部（第 5/4 节）先删整行，保留第 1/2 节
        while Data(lines.joined(separator: "\n").utf8).count > DiagnosticBriefBuilder.maximumBytes,
              lines.count > 40 {
            lines.removeLast()
        }
        var result = lines.joined(separator: "\n")
        if Data(result.utf8).count > DiagnosticBriefBuilder.maximumBytes {
            let suffix = "\n\n_(brief truncated at 32 KiB; see raw/device-restore-output.log)_\n"
            let room = DiagnosticBriefBuilder.maximumBytes - Data(suffix.utf8).count
            var bytes = Array(result.utf8.prefix(max(0, room)))
            while let last = bytes.last, last & 0xC0 == 0x80 { bytes.removeLast() }
            if bytes.last.map({ $0 & 0xC0 == 0xC0 }) == true { bytes.removeLast() }
            result = String(decoding: bytes, as: UTF8.self) + suffix
        }
        return result
    }
}
