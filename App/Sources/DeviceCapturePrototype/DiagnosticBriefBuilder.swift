import Foundation
import RestoreLogEngine

/// Builds a compact, human/AI-readable evidence brief from the immutable raw log.
/// The brief is derived evidence only; it never rewrites raw or invents events.
enum DiagnosticBriefBuilder {
    static let maximumBytes = 32 * 1024

    struct Coverage {
        var deviceRestoreBlocks: Int
        var updaterOutputStatus: String
        var updaterStdoutPresent: String
        var extra: [String: String]

        init(text: String, deviceRestoreBlocks: Int) {
            var values: [String: String] = [:]
            for line in text.split(separator: "\n") {
                guard let eq = line.firstIndex(of: "=") else { continue }
                let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
                let value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                if !key.isEmpty { values[key] = value }
            }
            self.deviceRestoreBlocks = deviceRestoreBlocks
            self.updaterOutputStatus = values["UPDATER_OUTPUT_STATUS"] ?? "UNVERIFIED"
            self.updaterStdoutPresent = values["UPDATER_STDOUT_PRESENT"] ?? "UNVERIFIED"
            self.extra = values
        }
    }

    private struct Event {
        let rawLine: Int
        let timestamp: String
        let message: String
        let isProgress: Bool
    }

    private struct CheckpointFailure {
        let checkpoint: String
        let name: String
        let startLine: Int?
        let startTimestamp: String?
        let failLine: Int
        let failTimestamp: String
        let duration: Double?
    }

    static func build(
        rawURL: URL,
        metrics: DiagnosticLogBuilder.Metrics,
        coverageText: String,
        updaterOutputText: String? = nil,
        deepCoverage: DeviceRestoreOutputResult? = nil,
        normalizedBaseDate: String = ""
    ) throws -> String {
        let coverage = Coverage(text: coverageText, deviceRestoreBlocks: metrics.deviceRestoreBlocks)
        // 会话元数据兜底：文件日志里通常没有机型/IPSW 字面量，但会话本身知道。
        let metaModel = coverage.extra["MACHINE_MODEL"] ?? ""
        let metaIPSW = coverage.extra["IPSW_NAME"] ?? ""
        let metaFingerprint = coverage.extra["SESSION_FINGERPRINT"] ?? ""
        // 基准日期来自会话/日志本身，绝不硬编码（P1-2）。
        var baseDate = normalizedBaseDate
        if baseDate.isEmpty { baseDate = coverage.extra["SESSION_DATE"] ?? "" }
        if baseDate.isEmpty { baseDate = firstISODatePrefix(url: rawURL) ?? "" }
        var events: [Event] = []
        events.reserveCapacity(min(metrics.rawLines, 50_000))
        var starts: [String: (line: Int, timestamp: String)] = [:]
        var firstFailure: CheckpointFailure?
        var blockText: String?
        var blockLine: Int?
        var blockComplete = false
        var model = "UNVERIFIED"
        var cpid = "UNVERIFIED"
        var bdid = "UNVERIFIED"
        var ipsw = "UNVERIFIED"
        var firstTimestamp: String?
        var lastTimestamp: String?
        let checkpointStart = try! NSRegularExpression(
            pattern: #"Started checkpoint id:\s*(0x[0-9A-Fa-f]+)\s*\(([^)]+)\)"#)
        let checkpointFail = try! NSRegularExpression(
            pattern: #"Checkpoint\s+(0x[0-9A-Fa-f]+)\s*\(([^)]+)\)\s+failed with result"#)
        // MobileDevice 文件日志形态：`CHECKPOINT FAILURE: FIRMWARE:[0x1308] update_madea`
        let checkpointFailFileLog = try! NSRegularExpression(
            pattern: #"CHECKPOINT FAILURE:\s*[A-Z_]+:\[(0x[0-9A-Fa-f]+)\]\s*(\S+)"#)
        let progress = try! NSRegularExpression(pattern: #"\bprogress\b"#, options: [.caseInsensitive])
        let cpidRE = try! NSRegularExpression(pattern: #"CPID:([0-9A-Fa-f]+)"#)
        let bdidRE = try! NSRegularExpression(pattern: #"BDID:([0-9A-Fa-f]+)"#)
        let modelRE = try! NSRegularExpression(pattern: #"MacBook[A-Za-z0-9,]+"#)
        let ipswRE = try! NSRegularExpression(pattern: #"[A-Za-z0-9_.+\-]+\.ipsw"#)
        let startMarker = "==== device restore output ===="
        let endMarker = "==== end of device restore output ===="

        try Integrity.forEachLineDataBounded(
            url: rawURL,
            maxLineBytes: 4 * 1024 * 1024,
            maxRetainBytes: 4 * 1024 * 1024,
            shouldRetainFull: { _ in true }
        ) { lineNo, bytes, _ in
            let line = String(decoding: bytes, as: UTF8.self)
            guard let parsed = parseEvent(line, baseDate: baseDate) else { return }
            let message = parsed.message
            guard !message.isEmpty else { return }
            let isProgress = matches(progress, message)
            if firstTimestamp == nil, !parsed.timestamp.isEmpty { firstTimestamp = parsed.timestamp }
            if !parsed.timestamp.isEmpty { lastTimestamp = parsed.timestamp }

            let hitStart = checkpointStart.firstMatch(in: message, range: NSRange(message.startIndex..., in: message))
            if let hitStart,
               let idRange = Range(hitStart.range(at: 1), in: message),
               let nameRange = Range(hitStart.range(at: 2), in: message) {
                let id = String(message[idRange])
                starts[id] = (lineNo, parsed.timestamp)
                _ = nameRange
            }
            if firstFailure == nil,
               let hit = checkpointFailFileLog.firstMatch(
                   in: message, range: NSRange(message.startIndex..., in: message)),
               let idRange = Range(hit.range(at: 1), in: message),
               let nameRange = Range(hit.range(at: 2), in: message) {
                firstFailure = CheckpointFailure(
                    checkpoint: String(message[idRange]),
                    name: String(message[nameRange]),
                    startLine: nil,
                    startTimestamp: nil,
                    failLine: lineNo,
                    failTimestamp: parsed.timestamp,
                    duration: nil)
            }
            if firstFailure == nil,
               let hit = checkpointFail.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
               let idRange = Range(hit.range(at: 1), in: message),
               let nameRange = Range(hit.range(at: 2), in: message) {
                let id = String(message[idRange])
                let name = String(message[nameRange])
                let start = starts[id]
                var duration: Double?
                if let start, !start.timestamp.isEmpty, !parsed.timestamp.isEmpty,
                   let a = parseDate(start.timestamp), let b = parseDate(parsed.timestamp) {
                    duration = b.timeIntervalSince(a)
                }
                firstFailure = CheckpointFailure(
                    checkpoint: id, name: name,
                    startLine: start?.line, startTimestamp: start?.timestamp,
                    failLine: lineNo, failTimestamp: parsed.timestamp, duration: duration)
            }
            if let m = firstMatch(modelRE, message) { model = m }
            if let m = firstMatch(cpidRE, message, group: 1) { cpid = "0x\(m)" }
            if let m = firstMatch(bdidRE, message, group: 1) { bdid = "0x\(m)" }
            if let m = firstMatch(ipswRE, message) { ipsw = m }

            if message.contains(startMarker) {
                blockLine = lineNo
                blockComplete = message.contains(endMarker)
                blockText = message
            }
            events.append(Event(rawLine: lineNo, timestamp: parsed.timestamp,
                                message: message, isProgress: isProgress))
        }

        if model == "UNVERIFIED", !metaModel.isEmpty { model = metaModel }
        if ipsw == "UNVERIFIED", !metaIPSW.isEmpty { ipsw = metaIPSW }
        let total = firstTimestamp.flatMap(parseDate).flatMap { a in
            lastTimestamp.flatMap(parseDate).map { b in b.timeIntervalSince(a) }
        }
        let failure = firstFailure
        let errorLines = errorChain(events: events, failure: failure)
        let timeline = makeTimeline(events: events, failure: failure)
        let context = failure.map { makeContext(events: events, failure: $0) } ?? []
        let block = blockText.map { excerptBlock($0, complete: blockComplete) }

        var out: [String] = []
        out.append("# Diagnostic Brief")
        out.append("")
        out.append("> Derived from the package `logs/restore.log`; the raw log remains authoritative. This brief does not establish a hardware root cause.")
        out.append("")
        out.append("## 1. 设备与任务概览")
        out.append("")
        out.append("- 机型: `\(model)`")
        out.append("- CPID: `\(cpid)`")
        out.append("- BDID: `\(bdid)`")
        out.append("- IPSW 变体: `\(ipsw)`")
        if !metaFingerprint.isEmpty {
            out.append("- 会话指纹: `\(DeepRestoreIdentity.displayForm(metaFingerprint))`（已脱敏，非原始 ECID）")
        }
        out.append("- 终态: `\(metrics.terminalKind.rawValue.uppercased())`")
        out.append("- 总耗时: \(formatDuration(total))（首末日志事件）")
        out.append("- device_restore_blocks: \(coverage.deviceRestoreBlocks)")
        out.append("- UPDATER_OUTPUT_STATUS: `\(coverage.updaterOutputStatus)`")
        out.append("- UPDATER_STDOUT_PRESENT: `\(coverage.updaterStdoutPresent)`")
        out.append("")
        out.append("## 2. 第一失败点与完整错误链（Verbatim）")
        out.append("")
        if let failure {
            out.append("- 第一失败 checkpoint: `\(failure.checkpoint) (\(failure.name))`")
            if let startLine = failure.startLine {
                out.append("- Started: `L\(startLine)` \(failure.startTimestamp ?? "")")
            }
            out.append("- Failed: `L\(failure.failLine)` \(failure.failTimestamp)")
            out.append("- 耗时: \(formatFailureDuration(failure.duration))")
        } else {
            out.append("- 未找到明确的 checkpoint failure；见下方错误行。")
        }
        out.append("")
        if errorLines.isEmpty {
            out.append("No explicit error-chain lines were found in the raw log.")
        } else {
            for event in errorLines {
                out.append("- `L\(event.rawLine)` | \(event.timestamp.isEmpty ? "-" : event.timestamp) | \(escape(event.message))")
            }
        }
        out.append("")
        out.append("## 3. 精简阶段时间线（去重、去 progress、去元数据）")
        out.append("")
        if timeline.isEmpty {
            out.append("_(no checkpoint/state/error events)_")
        } else {
            for line in timeline { out.append(line) }
        }
        out.append("")
        out.append("## 4. 失败点上下文窗口（前后各 25 行非 progress 关键原文）")
        out.append("")
        if context.isEmpty {
            out.append("_(no context window)_")
        } else {
            for line in context { out.append(line) }
        }
        out.append("")
        if let deepCoverage {
            out.append("## 5. 设备端 Restore Output 深度摘录")
            out.append("")
            out.append("### Device Restore Output 核心报错摘录")
            out.append("")
            out.append("- coverage_state: `\(deepCoverage.state.rawValue)`")
            out.append("- block_count: \(deepCoverage.blockCount)")
            out.append("- is_multiple: \(deepCoverage.isMultiple ? "YES" : "NO")")
            out.append("- source_format: `\(deepCoverage.sourceFormat)`")
            // 向后兼容深度覆盖统计：旧版被动包没有这些行，读取方可据此推断被动模式。
            let deepBytes = deepCoverage.blocks.reduce(0) { $0 + $1.bodyByteCount }
            let deepLines = deepCoverage.blocks.reduce(0) { $0 + $1.bodyLineCount }
            out.append("- DEVICE_RESTORE_OUTPUT_STATE: `\(deepCoverage.state.rawValue)`")
            out.append("- DEVICE_RESTORE_OUTPUT_BLOCKS: \(deepCoverage.blockCount)")
            out.append("- DEVICE_RESTORE_OUTPUT_BYTES: \(deepBytes)")
            out.append("- DEVICE_RESTORE_OUTPUT_LINES: \(deepLines)")
            out.append("- DEVICE_RESTORE_OUTPUT_COMPLETE: \(deepCoverage.state == .complete ? "YES" : "NO")")
            out.append("- DEEP_DIAGNOSTIC_MODE: YES")
            if deepCoverage.annotationIgnoredWithBlocks {
                out.append("- coverage_annotation: ignored (blocks are present)")
            }
            if deepCoverage.blocks.isEmpty {
                if deepCoverage.state == .unavailable {
                    out.append("- 设备端输出不可用：由可信采集注解标记，未在原始正文中嗅探该字符串。")
                } else {
                    out.append("- 未命中 `==== device restore output ====` 块。")
                }
            } else {
                for deepBlock in deepCoverage.blocks {
                    let endText = deepBlock.endLine.map { "L\($0)" } ?? "EOF"
                    out.append("- 块 #\(deepBlock.index): start=L\(deepBlock.startLine) end=\(endText) bytes=\(deepBlock.bodyByteCount) lines=\(deepBlock.bodyLineCount) closure=\(deepBlock.closure.rawValue)")
                    out.append("  摘录来源: 块 #\(deepBlock.index)")
                    let excerpt = deepExcerpt(deepBlock.bodyText)
                    if !excerpt.isEmpty {
                        out.append("")
                        out.append("```text")
                        out.append(excerpt)
                        out.append("```")
                    }
                }
            }
            out.append("")
        } else {
            out.append("## 5. 设备端 Restore Output 摘录（如有）")
            out.append("")
            // 被动模式的显式标记：深度字段整体缺席 + 本行为 NO。
            out.append("- DEEP_DIAGNOSTIC_MODE: NO")
            if let block {
                out.append("- 来源: `L\(blockLine ?? 0)`")
                out.append("- truncated_by_unified_log=\(blockComplete ? "false" : "true")")
                out.append("")
                out.append("```text")
                out.append(block)
                out.append("```")
            } else {
                out.append("- 未命中 `==== device restore output ====` 块。")
            }
            out.append("")
        }
        if let updaterOutputText, !updaterOutputText.isEmpty {
            let excerpt = updaterExcerpt(updaterOutputText)
            if !excerpt.isEmpty {
                out.append("### Updater Output 关键摘录")
                out.append("")
                out.append("```text")
                out.append(excerpt)
                out.append("```")
                out.append("")
            }
        }
        out.append("---")
        out.append("DERIVED_VIEW_ONLY=YES; HARDWARE_ROOT_CAUSE=UNVERIFIED")
        var text = out.joined(separator: "\n")
        if deepCoverage != nil {
            text = redactDeep(text)
            if Data(text.utf8).count > maximumBytes {
                text = fitDeepText(text)
            }
        } else if Data(text.utf8).count > maximumBytes {
            text = truncateToLimit(text)
        }
        return text
    }

    private static func deepExcerpt(_ body: String) -> String {
        // 纯刷屏、无诊断价值的行（实机样本 20261122-131112 统计）：
        //   exit status: 0 ×29、IODualSPIWriter ×91、restore-step-ids/names ×164、
        //   CHECKPOINT BEGIN/END ×84。这些会把真正有用的 4 轮重试挤出预算。
        let noisePrefixes = [
            "ASR RESTORE PROGRESS:",
            "ramrod_display_set_granular_progress_forced:",
            "restore-step-uptime",
            "restore-step-user-progress",
            "restore-step-ids",
            "restore-step-names",
            "restore-outcome =",
            "exit status: 0",
            "-[IODualSPIWriter",
            "CHECKPOINT BEGIN:",
            "CHECKPOINT END:",
            "Setting crash behaviors",
            "Now tracking",
            "(null)"
        ]
        // 这些行**永远保留**：4 轮重试的末行错误、非零退出、错误链、失败 checkpoint。
        let criticalNeedles = [
            "Could not find device",
            "exit status: 1",
            "CHECKPOINT FAILURE",
            "CFError domain",
            "RamrodErrorDomain",
            "AMRestoreErrorDomain",
            "Update[Madea] error",
            "update_mcdp29xx returned",
            "Restore failed",
            "Finished RestoreOS Restore Phase: Failed"
        ]
        let importantNeedles = [
            "entering update_madea", "entering ramrod_execute_command",
            "executing /usr/bin/update_mcdp29xx", "waiting for child to exit",
            "child exited", "retry", "Retrying", "error", "failed"
        ]

        let rawLines = body
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        // 正文行带 `[HH:MM:SS.ffff-GMT]{5>7}` 前缀，必须先归一化再做前缀匹配，
        // 否则 `exit status: 0`、`IODualSPIWriter` 这类刷屏行永远匹配不上。
        func normalizedContent(_ line: String) -> String {
            var text = line
            if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
                text = String(text[text.index(after: close)...])
                text = text.trimmingCharacters(in: .whitespaces)
            }
            if text.hasPrefix("{"), let close = text.firstIndex(of: "}") {
                text = String(text[text.index(after: close)...])
                text = text.trimmingCharacters(in: .whitespaces)
            }
            return text
        }

        let writerErrorKeywords = ["error", "fail", "timeout", "timed out",
                                   "i2c", "aux", "checksum", "retry", "abort"]
        func isNoise(_ line: String) -> Bool {
            let content = normalizedContent(line)
            // IODualSPIWriter 的纯正常刷写噪声过滤；带错误关键词的行必须保留。
            if content.hasPrefix("-[IODualSPIWriter") {
                let lowered = content.lowercased()
                return !writerErrorKeywords.contains { lowered.contains($0) }
            }
            return noisePrefixes.contains { content.hasPrefix($0) }
        }

        var order: [Int] = []
        var criticalLines: [Int: String] = [:]
        var secondaryLines: [Int: String] = [:]
        for (index, line) in rawLines.enumerated() {
            guard !line.isEmpty else { continue }
            let lowered = line.lowercased()
            if criticalNeedles.contains(where: { lowered.contains($0.lowercased()) }) {
                criticalLines[index] = line
                order.append(index)
                continue
            }
            if isNoise(line) { continue }
            let important = importantNeedles.contains { lowered.contains($0.lowercased()) }
            if important { secondaryLines[index] = line }
        }
        // 上下文行：只填补剩余预算，且优先靠近关键行（重试链就在它们周围）。
        let criticalIndices = Set(criticalLines.keys)
        let contextBudget = max(0, 160 - criticalLines.count)
        var contextPicked = 0
        for (index, line) in rawLines.enumerated() {
            guard contextPicked < contextBudget else { break }
            guard !line.isEmpty, criticalLines[index] == nil, secondaryLines[index] == nil else { continue }
            guard !isNoise(line) else { continue }
            let nearCritical = criticalIndices.contains { abs($0 - index) <= 12 }
            guard nearCritical else { continue }
            secondaryLines[index] = line
            contextPicked += 1
        }

        var picked: [String] = []
        for index in rawLines.indices {
            guard let line = criticalLines[index] ?? secondaryLines[index] else { continue }
            var cleaned = redactDeep(line)
            if cleaned.count > 320 { cleaned = String(cleaned.prefix(317)) + "..." }
            picked.append(cleaned)
            if picked.count >= 180 { break }
        }
        return picked.joined(separator: "\n")
    }

    private static func redactDeep(_ text: String) -> String {
        var value = text.replacingOccurrences(
            of: #"ECID[=: ]+[0-9A-Fa-f]{12,}"#,
            with: "ECID=[REDACTED]",
            options: .regularExpression)
        value = value.replacingOccurrences(
            of: #"\b[0-9A-Fa-f]{16,}\b"#,
            with: "[REDACTED]",
            options: .regularExpression)
        return value
    }

    private static func fitDeepText(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        // Low-priority sections 4 then 3 are removed first.
        for heading in ["## 4. 失败点上下文窗口", "## 3. 精简阶段时间线", "### Updater Output 关键摘录"] {
            if let start = lines.firstIndex(where: { $0.hasPrefix(heading) }) {
                let end = lines[(start + 1)...].firstIndex(where: { $0.hasPrefix("## ") || $0.hasPrefix("### ") }) ?? lines.count
                lines.removeSubrange(start..<end)
            }
        }
        var candidate = lines.joined(separator: "\n")
        if Data(candidate.utf8).count <= maximumBytes { return candidate }
        // Drop deep excerpt tail lines only, retaining headings/summary and
        // the complete error-chain section 2.
        if let heading = lines.firstIndex(where: { $0.hasPrefix("### Device Restore Output") }) {
            var index = heading + 1
            while index < lines.count, !lines[index].hasPrefix("## ") {
                if lines[index].hasPrefix("```text") {
                    var end = index + 1
                    while end < lines.count, !lines[end].hasPrefix("```") { end += 1 }
                    if end < lines.count {
                        lines.removeSubrange((index + 1)..<end)
                    }
                }
                index += 1
            }
            candidate = lines.joined(separator: "\n")
            if Data(candidate.utf8).count <= maximumBytes { return candidate }
        }
        var suffix = "\n\n_(deep brief truncated at 32 KB; raw log remains authoritative)_\n"
        if !candidate.contains("DERIVED_VIEW_ONLY=YES") {
            suffix += "DERIVED_VIEW_ONLY=YES; HARDWARE_ROOT_CAUSE=UNVERIFIED\n"
        }
        let room = max(0, maximumBytes - Data(suffix.utf8).count)
        var bytes = Array(candidate.utf8.prefix(room))
        while let last = bytes.last, last & 0xC0 == 0x80 { bytes.removeLast() }
        if bytes.last.map({ $0 & 0xC0 == 0xC0 }) == true { bytes.removeLast() }
        return String(decoding: bytes, as: UTF8.self) + suffix
    }

    /// 取日志里第一条完整的 `yyyy-MM-dd` 前缀，作为文件日志时钟的基准日。
    private static func firstISODatePrefix(url: URL) -> String? {
        let pattern = try? NSRegularExpression(pattern: #"^(\d{4}-\d{2}-\d{2})\s"#)
        var found: String?
        _ = try? Integrity.forEachLineDataBounded(
            url: url, maxLineBytes: 64 * 1024, maxRetainBytes: 64 * 1024,
            shouldRetainFull: { _ in found == nil }
        ) { _, bytes, _ in
            guard found == nil else { return }
            let line = String(decoding: bytes, as: UTF8.self)
            if let regex = pattern,
               let match = regex.firstMatch(
                   in: line, range: NSRange(line.startIndex..., in: line)),
               let range = Range(match.range(at: 1), in: line) {
                found = String(line[range])
            }
        }
        return found
    }

    private static func parseEvent(
        _ line: String,
        baseDate: String = ""
    ) -> (timestamp: String, message: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // MobileDevice 文件日志形态：`[00:31:12.0698-GMT]{5>7} ...`
        // 归一化为固定基准日的 ISO 时间，使耗时计算可用。
        if let normalized = normalizeFileLogTimestamp(trimmed, baseDate: baseDate) {
            return normalized
        }
        if trimmed.first == "{" {
            if let data = trimmed.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let message = object["eventMessage"] as? String {
                return ((object["timestamp"] as? String) ?? "", message)
            }
            return nil
        }
        let pattern = #"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d(?:\.\d+)?(?:[+-]\d{4}|\s*[+-]\d{2}:\d{2})?)\s+(.*)$"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let ts = Range(match.range(at: 1), in: trimmed),
           let msg = Range(match.range(at: 2), in: trimmed) {
            return (String(trimmed[ts]), String(trimmed[msg]))
        }
        return ("", trimmed)
    }

    /// `[HH:MM:SS.ffff-GMT]` → `2026-11-22 HH:MM:SS.ffff00+0000`
    private static func normalizeFileLogTimestamp(
        _ line: String,
        baseDate: String
    ) -> (timestamp: String, message: String)? {
        guard line.hasPrefix("["),
              let close = line.firstIndex(of: "]") else { return nil }
        let stamp = String(line[line.index(after: line.startIndex)..<close])
        guard stamp.hasSuffix("-GMT") else { return nil }
        let clock = String(stamp.dropLast(4))
        let parts = clock.split(separator: ":")
        guard parts.count == 3 else { return nil }
        let secondsAndFraction = parts[2].split(separator: ".")
        guard let hour = Int(parts[0]), let minute = Int(parts[1]),
              let second = Int(secondsAndFraction[0]) else { return nil }
        var fraction = secondsAndFraction.count > 1 ? String(secondsAndFraction[1]) : "0"
        fraction = String(fraction.prefix(6))
        while fraction.count < 6 { fraction += "0" }
        let day = baseDate.isEmpty ? "1970-01-01" : baseDate
        let normalized = String(
            format: "%@ %02d:%02d:%02d.%@+0000",
            day, hour, minute, second, fraction)
        let rest = String(line[line.index(after: close)...])
            .trimmingCharacters(in: .whitespaces)
        return (normalized, rest.isEmpty ? line : rest)
    }

    private static func firstMatch(_ regex: NSRegularExpression, _ text: String, group: Int = 0) -> String? {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: group), in: text) else { return nil }
        return String(text[range])
    }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func parseDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZZZ"
        if let date = formatter.date(from: text) { return date }
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSZZZ"
        if let date = formatter.date(from: text) { return date }
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ssZZZ"
        return formatter.date(from: text)
    }

    private static func formatFailureDuration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "UNVERIFIED" }
        return String(format: "%.1fs", seconds)
    }

    private static func formatDuration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "UNVERIFIED" }
        let total = Int(seconds.rounded())
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " ⏎ ")
    }

    private static func errorChain(events: [Event], failure: CheckpointFailure?) -> [Event] {
        guard let failure else { return [] }
        // The unified log can print the CFError chain hundreds of lines after
        // the checkpoint failure. Search from the first failure to EOF; dedupe
        // and keep the final 32KB cap, never truncate the deepest line first.
        // 同时覆盖 unified log 与 MobileDevice 文件日志两种失败形态。
        let needles = ["CFError domain", "AMRestoreErrorDomain", "RamrodErrorDomain",
                       "Underlying error", "NSUnderlyingError", "update_madea",
                       "update_mcdp29xx returned", "Restore failed",
                       "CHECKPOINT FAILURE", "failed to update device firmware",
                       "ramrod firmware update failed",
                       "Finished RestoreOS Restore Phase: Failed",
                       "RestoreOS Restore Phase: Failed"]
        var result: [Event] = []
        var seen = Set<String>()
        for event in events where event.rawLine >= failure.failLine {
            guard needles.contains(where: { event.message.contains($0) }) else { continue }
            guard seen.insert(event.message).inserted else { continue }
            result.append(event)
        }
        return Array(result.prefix(20))
    }

    private static func makeTimeline(events: [Event], failure: CheckpointFailure?) -> [String] {
        let needles = ["Started checkpoint", "Completed checkpoint", "Checkpoint ",
                       "CHECKPOINT FAILURE", "Restore failed",
                       "Finished RestoreOS", "RestoreOS Restore Phase",
                       "State Machine", "transitioning from", "TSS", "Restore failed",
                       "Restore succeeded", "CFError domain", "Wrote updater output",
                       "Finished RestoreOS", "Finished DFU", "Recovery succeeded",
                       "Device disconnected", "failed with result"]
        var lines: [String] = []
        var seen = Set<String>()
        var starts: [String: (line: Int, timestamp: String)] = [:]
        let startRE = try! NSRegularExpression(pattern: #"Started checkpoint id:\s*(0x[0-9A-Fa-f]+)"#)
        let completeRE = try! NSRegularExpression(pattern: #"Completed checkpoint id:\s*(0x[0-9A-Fa-f]+)"#)
        for event in events {
            guard !event.isProgress else { continue }
            guard needles.contains(where: { event.message.contains($0) }) else { continue }
            if let id = firstMatch(startRE, event.message, group: 1) {
                starts[id] = (event.rawLine, event.timestamp)
            }
            var message = event.message.replacingOccurrences(
                of: #"\s*"(?:backtrace|UUID|personaID|launchPersonaID|threadID|senderImageUUID)"\s*:\s*[^,}]+"#,
                with: "",
                options: .regularExpression)
            message = escape(message)
            if let id = firstMatch(completeRE, event.message, group: 1), let start = starts[id],
               let a = parseDate(start.timestamp), let b = parseDate(event.timestamp) {
                let duration = b.timeIntervalSince(a)
                if duration >= 30 {
                    message += " [\(String(format: "%.1f", duration))s]"
                }
            }
            if message.count > 320 { message = String(message.prefix(317)) + "..." }
            let key = "\(event.rawLine)|\(message)"
            guard seen.insert(key).inserted else { continue }
            lines.append("L\(event.rawLine) | \(event.timestamp.isEmpty ? "-" : event.timestamp) | \(message)")
            if lines.count >= 90 { break }
        }
        return lines
    }

    private static func makeContext(events: [Event], failure: CheckpointFailure) -> [String] {
        let lo = max(0, failure.failLine - 25)
        let hi = failure.failLine + 25
        var lines: [String] = []
        for event in events where event.rawLine >= lo && event.rawLine <= hi && !event.isProgress {
            guard !isContextNoise(event.message) else { continue }
            var message = escape(event.message)
            if message.count > 260 { message = String(message.prefix(257)) + "..." }
            lines.append("L\(event.rawLine) | \(event.timestamp.isEmpty ? "-" : event.timestamp) | \(message)")
            if lines.count >= 50 { break }
        }
        return lines
    }

    private static func isContextNoise(_ message: String) -> Bool {
        if message.contains("CFPrefsSearchListSource") { return true }
        // 与第 5 节同一套降噪：上下文窗口里也不该出现纯刷屏行。
        let spam = [
            "exit status: 0", "IODualSPIWriter", "restore-step-ids",
            "restore-step-names", "CHECKPOINT BEGIN:", "CHECKPOINT END:",
            "restore-outcome =", "ASR RESTORE PROGRESS:",
            "ramrod_display_set_granular_progress_forced:"
        ]
        if spam.contains(where: { message.contains($0) }) { return true }
        let low = message.lowercased()
        return low.contains("found no value for key")
            && (low.contains("com.apple.defaults") || low.contains("user defaults"))
    }

    private static func updaterExcerpt(_ text: String) -> String {
        let needles = ["error", "fail", "return", "timeout", "mcdp", "i2c", "aux", "status"]
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var picked: [String] = []
        for line in lines {
            let low = line.lowercased()
            guard needles.contains(where: { low.contains($0) }) else { continue }
            var cleaned = line.replacingOccurrences(
                of: #"\s+"#,
                with: " ",
                options: .regularExpression
            ).trimmingCharacters(in: .whitespaces)
            if cleaned.count > 300 { cleaned = String(cleaned.prefix(297)) + "..." }
            if !picked.contains(cleaned) { picked.append(cleaned) }
            if picked.count >= 20 { break }
        }
        if picked.isEmpty {
            picked = lines.suffix(6).map {
                $0.trimmingCharacters(in: .whitespaces)
            }.filter { !$0.isEmpty }
        }
        return picked.prefix(20).joined(separator: "\n")
    }

    private static func excerptBlock(_ text: String, complete: Bool) -> String {
        let start = text.range(of: "==== device restore output ====")?.upperBound ?? text.startIndex
        let end = text.range(of: "==== end of device restore output ====")?.lowerBound ?? text.endIndex
        let body = String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let excerpt = Array(lines.prefix(8)) + (lines.count > 16 ? ["…"] : []) + Array(lines.suffix(8))
        return excerpt.joined(separator: "\n") + (complete ? "" : "\n<…>")
    }

    private static func truncateToLimit(_ text: String) -> String {
        let suffix = "\n\n_(brief truncated at 32 KB; see raw restore.log)_\n"
        let room = maximumBytes - Data(suffix.utf8).count
        var bytes = Array(text.utf8.prefix(max(0, room)))
        while let last = bytes.last, last & 0xC0 == 0x80 { bytes.removeLast() }
        if bytes.last.map({ $0 & 0xC0 == 0xC0 }) == true { bytes.removeLast() }
        return String(decoding: bytes, as: UTF8.self) + suffix
    }
}
