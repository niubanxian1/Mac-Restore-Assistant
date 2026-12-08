import Foundation

enum RestoreLiveLogSource: String, Codable, Sendable {
    case cfgutil
    case prewarmStdout = "prewarm-stdout"
    case prewarmFramework = "prewarm-framework"
    case prewarmStderr = "prewarm-stderr"
    case model
}

enum RestoreLiveLogKind: String, Codable, Sendable {
    case fault
    case milestone
    case progress
    /// R11.30（P1-4）：Recovery 切换期常规探测。只以次要色展示一行中文摘要，
    /// 不附原始英文行、不参与故障判定，连续重复自动合并。
    case info
}

struct RestoreLiveLogRecord: Identifiable, Equatable, Sendable {
    let id: UUID
    let attemptID: UUID
    let source: RestoreLiveLogSource
    let sequence: UInt64
    let timestampText: String
    let kind: RestoreLiveLogKind
    let chineseText: String
    let rawOriginalLine: String?
}

/// Deterministic Chinese summary translator. It never replaces raw logs.
enum RestoreLiveChineseTranslator {
    static func timestampText(in line: String, fallback: Date) -> String {
        // Framework lines begin with `yyyy-MM-dd HH:mm:ss.SSS`.
        if line.count >= 23 {
            let prefix = String(line.prefix(23))
            let pattern = #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}"#
            if prefix.range(of: pattern, options: .regularExpression) != nil {
                return prefix
            }
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter.string(from: fallback)
    }

    /// R11.32A4（GPT #12）：历史遗留提示 `previous restore failed with exit status
    /// 0x100`（十进制等值 `256`）是上一轮恢复未完成时 Recovery 启动打印的常规
    /// 提示，并不是本次刷机的故障。只有**整行精确匹配**（除行首时间戳外没有
    /// 任何其他残留文本）且来源属于预热框架 / helper 启动上下文时才降级为
    /// `.info`；同行含 `| tss error`、真实 `failed`、其他退出码或畸形码的复合行
    /// 一律保留原文进入故障分类，绝不剥离、绝不误吞。
    private static let previousRestoreIncompletePattern =
        #"^previous restore failed with exit status (?:0x100|256)$"#

    static func isPreviousRestoreIncompleteNotice(
        line: String,
        source: RestoreLiveLogSource
    ) -> Bool {
        switch source {
        case .prewarmFramework, .prewarmStdout, .prewarmStderr:
            break
        case .cfgutil, .model:
            // cfgutil 输出与任务模型文案里出现该行时语义不同：保持原判定。
            return false
        }
        // 基于**原始行**判定（仅剥掉行首时间戳），绝不先剥离探针噪声，
        // 避免 `0x100 <探针片段>` 这类复合行被误降级。
        let trimmed = sanitize(line)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(
            of: previousRestoreIncompletePattern,
            options: [.regularExpression, .caseInsensitive]) else {
            return false
        }
        return range.lowerBound == trimmed.startIndex
            && range.upperBound == trimmed.endIndex
    }

    static func translate(
        line: String,
        source: RestoreLiveLogSource,
        timestampText: String
    ) -> (kind: RestoreLiveLogKind, text: String)? {
        let lower = line.lowercased()
        let (effectiveLower, hadProbe) = stripKnownProbeNoise(from: lower)
        let clean = sanitize(line)
        if isPreviousRestoreIncompleteNotice(line: line, source: source) {
            return (.info,
                    "Recovery 启动常规提示：检测到上次恢复未完成（非本次故障）")
        }
        if hadProbe && effectiveLower.trimmingCharacters(
            in: .whitespacesAndNewlines).isEmpty {
            return nil
        }
        // R11.30（P1-4）：先拆出 Recovery 切换期常规探测。纯探针行归入 .info；
        // 同行若还含真实错误（复合行），只去掉探针片段后继续按原规则判定。
        var probeFreeLower = effectiveLower
        var infoProbeSummary: String?
        if let info = stripInfoProbes(from: effectiveLower) {
            probeFreeLower = info.stripped
            infoProbeSummary = info.summary
            if info.stripped.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty,
               let summary = info.summary {
                return (.info, summary)
            }
        }
        let activeLower = probeFreeLower
        if activeLower.contains("state is now set to error:") {
            return (.fault,
                    "检测到设备异常，框架正在清理连接并等待最终错误码（约 30–60 秒）…")
        }
        if isFault(activeLower) {
            return (.fault, "故障：\(faultSummary(clean, source: source))")
        }
        if activeLower.contains("通道回退") {
            return (.milestone, clean)
        }
        if activeLower.contains("requesting tss response") {
            return (.milestone, "正在请求 Apple TSS 签名")
        }
        if activeLower.contains("received tss response") {
            return (.milestone, "已收到 Apple TSS 签名响应")
        }
        if activeLower.contains("dfu succeeded") {
            return (.milestone, "DFU 引导传输完成")
        }
        if let pct = percent(after: "operation 2 progress ", in: activeLower) {
            return (.progress, "DFU 引导传输 \(pct)%")
        }
        if activeLower.contains("recovery mode device connected") {
            return (.milestone, "设备已进入恢复模式（Recovery）")
        }
        if let pct = percent(after: "asr restore progress:", in: activeLower)
            ?? percent(after: "operation 13 progress ", in: activeLower) {
            return (.progress, "正在写入系统镜像（ASR \(pct)%）")
        }
        if let pct = percent(after: "operation 78 progress ", in: activeLower) {
            return (.progress, "正在写入固件与配置系统卷（\(pct)%）")
        }
        if activeLower.contains("using bootability bundle") {
            return (.milestone, "正在校验与写入引导包（BootabilityBundle）")
        }
        if activeLower.contains("seal_system_volume") {
            return (.milestone, "正在封印系统卷")
        }
        if activeLower.contains("bootedos mode device connected") {
            return (.milestone, "已检测到设备启动（BootedOS）")
        }
        if activeLower.contains("\"event\":\"waiting\"")
            || activeLower.contains("\"event\" : \"waiting\"") {
            return (.milestone, "正在等待设备完成恢复")
        }
        if let step = stepText(from: clean) {
            return (.milestone, step)
        }
        if activeLower.contains("stepcomplete") || activeLower.contains("step complete") {
            return (.milestone, "cfgutil 当前步骤完成")
        }
        if activeLower.contains("step ") {
            return (.milestone, "cfgutil 正在执行步骤：\(clean.prefix(80))")
        }
        if isNoise(lower) { return nil }
        return nil
    }

    static func modelSuccessRecord(
        attemptID: UUID, sequence: UInt64, timestampText: String
    ) -> RestoreLiveLogRecord {
        RestoreLiveLogRecord(
            id: UUID(), attemptID: attemptID, source: .model,
            sequence: sequence, timestampText: timestampText,
            kind: .milestone, chineseText: "Restore 已完成",
            rawOriginalLine: nil)
    }

    private static func stepText(from line: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: #"Step\s*=\s*"([^"]+)""#) else { return nil }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = regex.firstMatch(in: line, range: range),
              let textRange = Range(match.range(at: 1), in: line) else { return nil }
        return String(line[textRange]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isNoise(_ lower: String) -> Bool {
        if lower.contains("not personalizing") { return true }
        if lower.contains("max file size is:") { return true }
        if lower.contains("\"event\":\"callback\"")
            || lower.contains("\"event\" : \"callback\"") {
            return !lower.contains("\"error\"") && !lower.contains("\"failure\"")
        }
        return false
    }

    /// R11.30（P1-4）：Recovery 切换期 4 类常规探测。返回去掉探针片段后的
    /// 剩余文本与一行中文摘要；调用方只在剩余为空时归入 `.info`，否则继续
    /// 按复合行规则判定（真实错误仍必须是 `.fault`）。
    private static func stripInfoProbes(
        from lower: String
    ) -> (stripped: String, summary: String?)? {
        var stripped = lower
        // R11.31.13：允许行首时间戳/helper 进程前缀；剥离探针时一并去掉，
        // 避免残余前缀被当成复合行。真实错误仍留在 stripped 中交给 isFault。
        stripped = stripped.replacingOccurrences(
            of: #"^\s*(?:\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}\s+)?mra-deep-restore-helper\[[^\]]*\]:\s*"#,
            with: "",
            options: .regularExpression)
        var summary: String?
        var matched = false

        // 1) getenv anid / epochs / ota-uuid 返回 2008。
        //    每个名字给独立摘要：不同探针不会被「连续重复合并」误合并。
        for name in ["anid", "epochs", "ota-uuid"] {
            // 先匹配完整 command 前缀（最长优先），再退回裸 getenv 片段，
            // 避免只剥掉片段后残留 "command device request for '"，被误当成未知行丢弃。
            for probe in [
                "command device request for 'getenv \(name)' failed: 2008",
                "command device request for 'getenv \(name) failed: 2008",
                "getenv \(name)' failed: 2008",
                "getenv \(name) failed: 2008",
            ] where stripped.contains(probe) {
                stripped = stripped.replacingOccurrences(of: probe, with: "")
                matched = true
                summary = summary
                    ?? "Recovery 切换期常规探测：getenv \(name) 返回 2008（非故障）"
            }
        }

        // R11.31.13：DFU 启动初期框架常规探测（Apple Silicon/M6 固定 3 条）。
        let dfuProbes: [(String, String)] = [
            ("failed to get board config from dfu mode device",
             "DFU 启动常规探测：未读取到主板配置（非故障）"),
            ("failed to get serial number from dfu mode device",
             "DFU 启动常规探测：未读取到序列号（非故障）"),
        ]
        for (probe, text) in dfuProbes where stripped.contains(probe) {
            stripped = stripped.replacingOccurrences(of: probe, with: "")
            matched = true
            summary = summary ?? text
        }
        if stripped.contains("failed to create recovery os variant") {
            stripped = stripped.replacingOccurrences(
                of: #"failed to create recovery os variant\s*,\s*no recovery variant in options nor restore variant\.?"#,
                with: "",
                options: .regularExpression)
            if !stripped.contains("failed to create recovery os variant") {
                matched = true
                summary = summary ?? "恢复选项常规初始化：使用默认恢复变体（非故障）"
            }
        }

        // 2) 复制环境变量 21（整段消耗到 pipe/行尾，避免残留 "error:21" 被误判故障）。
        if stripped.contains("failed to copy env variable") {
            stripped = stripped.replacingOccurrences(
                of: #"failed to copy env variable[^|]*"#,
                with: "", options: .regularExpression)
            matched = true
            summary = summary
                ?? "Recovery 切换期常规探测：复制环境变量失败 error 21（非故障）"
        }

        // 3) restore bootargs 属性复制失败。
        let bootargsProbe = "_copydeviceproperty() failed for restore bootargs"
        if stripped.contains(bootargsProbe) {
            stripped = stripped.replacingOccurrences(of: bootargsProbe, with: "")
            matched = true
            summary = summary
                ?? "Recovery 切换期常规探测：restore bootargs 属性复制失败（非故障）"
        }

        // 4) DeviceRequest 0xe00002cd——与 0xe000404f 相同的真实故障排除词守卫：
        //    只要同行还提到 restore/personalize/tss/nand/asr，就绝不静默降噪。
        let deviceRequestProbe = "devicerequest failed: 0xe00002cd"
        if stripped.contains(deviceRequestProbe),
           !["restore", "personalize", "tss", "nand", "asr"]
            .contains(where: { lower.contains($0) }) {
            stripped = stripped.replacingOccurrences(
                of: deviceRequestProbe, with: "")
            matched = true
            summary = summary
                ?? "Recovery 切换期常规探测：DeviceRequest 0xe00002cd（非故障）"
        }

        guard matched else { return nil }
        stripped = stripped.trimmingCharacters(in: CharacterSet(
            charactersIn: " \t|:-;,·"))
        return (stripped, summary)
    }

    private static func stripKnownProbeNoise(
        from lower: String
    ) -> (stripped: String, hadProbe: Bool) {
        var known = [
            "command device request for 'getenv radio-error' failed: 2008",
            "command device request for 'set_spin_on_panic default' failed: 2008",
            "command device request for 'getenv ramdisk-delay' failed: 2008",
            "amauthinstallapimg4findproperty: failed to find property tag",
            "_copydeviceproperty() failed for mpn",
            "failed to create ecid key for rsd device",
        ]
        let lowerNoDeviceRequest = lower.replacingOccurrences(
            of: "devicerequest failed: 0xe000404f", with: "")
        if lowerNoDeviceRequest != lower,
           !["restore", "personalize", "tss", "nand", "asr"]
            .contains(where: { lower.contains($0) }) {
            known.append("devicerequest failed: 0xe000404f")
        }
        var stripped = lower
        var hadProbe = false
        for probe in known where stripped.contains(probe) {
            stripped = stripped.replacingOccurrences(of: probe, with: "")
            hadProbe = true
        }
        if hadProbe {
            stripped = stripped
                .trimmingCharacters(in: CharacterSet(charactersIn:
                    " \t|:-;,·"))
        }
        return (stripped, hadProbe)
    }

    private static func isFault(_ lower: String) -> Bool {
        let timeout = lower.range(
            of: #"\btimed out\b|\btimeout\b(?![A-Za-z])"#,
            options: .regularExpression) != nil
        if timeout || lower.contains("failed") || lower.contains("refused")
            || lower.contains("\"status\":\"failed\"")
            || lower.contains("checkpoint") && lower.contains("fail") {
            return true
        }
        if lower.contains("error=0") || lower.contains("error: 0")
            || lower.range(of: #""error"\s*:\s*0\b"#,
                           options: .regularExpression) != nil
            || lower.contains("expected, not fatal") || lower.contains("not fatal") {
            return false
        }
        if lower.contains("\"error\"") || lower.contains("\"failure\"") {
            return true
        }
        return lower.range(
            of: #"\berror\b\s*[:=]\s*[1-9-]"#,
            options: .regularExpression) != nil
    }

    private static func faultSummary(
        _ line: String, source: RestoreLiveLogSource
    ) -> String {
        let sourceName: String
        switch source {
        case .cfgutil: sourceName = "cfgutil"
        case .prewarmStdout: sourceName = "预热 stdout"
        case .prewarmFramework: sourceName = "预热框架"
        case .prewarmStderr: sourceName = "预热 stderr"
        case .model: sourceName = "任务模型"
        }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(sourceName) 报告错误：\(trimmed.prefix(240))"
    }

    private static func sanitize(_ line: String) -> String {
        line.replacingOccurrences(
            of: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}\s*"#,
            with: "", options: .regularExpression)
    }

    private static func percent(after marker: String, in lower: String) -> Int? {
        guard let range = lower.range(of: marker) else { return nil }
        let tail = lower[range.upperBound...].drop(while: { $0 == " " || $0 == ":" })
        let digits = tail.prefix { $0.isNumber }
        guard let value = Int(digits), (0...100).contains(value) else { return nil }
        return value
    }
}

/// 单 attempt 的有界记录存储（R11.32A4）。
///
/// 旧实现 `capacity = 4000` 只淘汰「非故障」记录：连续故障行会绕过淘汰把数组
/// 撑到无限大，并且每次超限都用 `firstIndex` 在锁内线性扫全表，直接拖垮 UI。
/// 新实现：
/// - 未超限时保持原「插入顺序数组」语义（既有行为/冻结单测不变）；
/// - 首次超限只做一次 O(n) 归并：钉住首条记录、首条关键里程碑与首部故障
///   摘要窗口，其余进入定长环形尾部窗口（保留最新 = 首尾故障摘要窗口）；
/// - 之后每次 ingest 只有 O(1) 计数与环形覆盖，锁内无全表扫描；
/// - 无论故障洪峰持续多久，单 attempt 记录数恒 ≤ 4000，展示内存严格有界。
private final class BoundedAttemptStore {
    static let capacity = 4_000
    /// 首部故障摘要窗口：超限后保留最早的这些故障行作为「故障起点」证据。
    static let headFaultWindow = 256

    var ring: [RestoreLiveLogRecord] = []
    var ringStart = 0
    var ringCapacity = BoundedAttemptStore.capacity
    var pinned: [RestoreLiveLogRecord] = []
    private(set) var overflowed = false
    private var firstRecord: RestoreLiveLogRecord?
    private var firstMilestone: RestoreLiveLogRecord?
    private(set) var lastRecord: RestoreLiveLogRecord?
    private(set) var hasSuccessRecord = false

    var count: Int { pinned.count + ring.count }

    func append(_ record: RestoreLiveLogRecord) {
        lastRecord = record
        if firstRecord == nil { firstRecord = record }
        if firstMilestone == nil, record.kind == .milestone {
            firstMilestone = record
        }
        if !hasSuccessRecord, record.source == .model,
           record.chineseText == "Restore 已完成" {
            hasSuccessRecord = true
        }
        // 首次到达容量上限时先归并（钉住首条里程碑与首部故障窗口），
        // 之后再追加；此后只做 O(1) 环形覆盖，绝不再全表扫描。
        if !overflowed, ring.count >= ringCapacity {
            compactForOverflow()
        }
        ringAppend(record)
    }

    func orderedRecords() -> [RestoreLiveLogRecord] {
        guard ringStart != 0 else { return pinned + ring }
        var result = pinned
        result.reserveCapacity(pinned.count + ring.count)
        result.append(contentsOf: ring[ringStart...])
        result.append(contentsOf: ring[..<ringStart])
        return result
    }

    private func ringAppend(_ record: RestoreLiveLogRecord) {
        if ring.count < ringCapacity {
            ring.append(record)
            return
        }
        guard ringStart < ring.count else {
            ring.append(record)
            return
        }
        ring[ringStart] = record
        ringStart += 1
        if ringStart == ring.count { ringStart = 0 }
    }

    /// 超限时只执行一次（之后进入环形覆盖）：钉住首条记录、首条关键里程碑与
    /// 首部故障摘要窗口；其余记录保留最新的定长尾部窗口，中间故障折叠丢弃。
    private func compactForOverflow() {
        overflowed = true
        var pinnedByID: Set<UUID> = []
        var pinCandidates: [RestoreLiveLogRecord] = []
        func pin(_ record: RestoreLiveLogRecord?) {
            guard let record, pinnedByID.insert(record.id).inserted else { return }
            pinCandidates.append(record)
        }
        pin(firstRecord)
        pin(firstMilestone)
        let ordered = orderedRecords()
        var headFaultCount = 0
        for record in ordered where record.kind == .fault {
            guard headFaultCount < Self.headFaultWindow else { break }
            headFaultCount += 1
            pin(record)
        }
        pinned = pinCandidates.sorted { $0.sequence < $1.sequence }
        let pinnedMaxSequence = pinned.last?.sequence ?? 0
        let newCapacity = max(1, Self.capacity - pinned.count)
        var kept: [RestoreLiveLogRecord] = []
        kept.reserveCapacity(min(ordered.count, newCapacity))
        for record in ordered
        where record.sequence > pinnedMaxSequence
            && !pinnedByID.contains(record.id) {
            kept.append(record)
        }
        if kept.count > newCapacity {
            kept = Array(kept.suffix(newCapacity))
        }
        ring = kept
        ringStart = 0
        ringCapacity = newCapacity
    }
}

/// Thread-safe per-attempt store. Faults and the first milestone are never
/// evicted; progress is throttled per operation.
final class RestoreLiveChineseTimeline: @unchecked Sendable {
    static let shared = RestoreLiveChineseTimeline()
    private let lock = NSLock()
    private var storesByAttempt: [UUID: BoundedAttemptStore] = [:]
    private var sequenceByAttempt: [UUID: UInt64] = [:]
    private var lastProgressBucket: [String: Int] = [:]
    private var op78Batch: [UUID: Int] = [:]
    private var op78LastPct: [UUID: Int] = [:]
    /// R11.32A5（Track 1）：已写过 USB 通道信息事件的 attempt（每 attempt 一条）。
    private var usbChannelRecordedAttempts: Set<UUID> = []

    func ingest(
        attemptID: UUID,
        source: RestoreLiveLogSource,
        line: String,
        receivedAt: Date = Date()
    ) {
        let timestamp = RestoreLiveChineseTranslator.timestampText(
            in: line, fallback: receivedAt)
        guard var translated = RestoreLiveChineseTranslator.translate(
            line: line, source: source, timestampText: timestamp) else { return }
        let lower = line.lowercased()
        var op78Wrapped = false
        var forcedStageKey: String?
        if translated.kind == .progress,
           let range = lower.range(of: "operation 78 progress ") {
            let tail = lower[range.upperBound...].prefix { $0.isNumber }
            if let pct = Int(tail), (0...100).contains(pct) {
                lock.lock()
                let last = op78LastPct[attemptID] ?? -1
                if last >= 0, pct + 10 < last {
                    op78Batch[attemptID, default: 0] += 1
                    lastProgressBucket["\(attemptID.uuidString)|op78"] = -1
                    op78Wrapped = true
                }
                op78LastPct[attemptID] = pct
                let batch = op78Batch[attemptID, default: 0] + 1
                lock.unlock()
                translated = (.progress,
                    "正在写入固件与系统卷（第 \(batch) 批 · \(pct)%）")
                forcedStageKey = "op78"
            }
        }
        lock.lock(); defer { lock.unlock() }
        let store = storeLocked(for: attemptID)
        if translated.kind != .fault,
           let last = store.lastRecord,
           last.kind != .fault,
           last.chineseText == translated.text {
            return
        }
        let sequence = (sequenceByAttempt[attemptID] ?? 0) + 1
        sequenceByAttempt[attemptID] = sequence
        if translated.kind == .progress {
            let stageKey: String
            if let forcedStageKey {
                stageKey = forcedStageKey
            } else if translated.text.hasPrefix("DFU") {
                stageKey = "dfu"
            } else if translated.text.contains("系统镜像") {
                stageKey = "asr"
            } else if translated.text.contains("配置系统卷") {
                stageKey = "op78"
            } else {
                stageKey = "cfgutil-step"
            }
            let key = "\(attemptID.uuidString)|\(stageKey)"
            guard let pct = firstPercent(
                in: translated.text, preferPercentToken: forcedStageKey == "op78"
            ) else { return }
            let step = stageKey == "op78" ? 20 : 10
            let bucket = pct / step
            if let previous = lastProgressBucket[key], previous == bucket,
               !op78Wrapped {
                return
            }
            lastProgressBucket[key] = bucket
        }
        let record = RestoreLiveLogRecord(
            id: UUID(), attemptID: attemptID, source: source,
            sequence: sequence, timestampText: timestamp,
            kind: translated.kind, chineseText: translated.text,
            rawOriginalLine: translated.kind == .fault ? line : nil)
        storeLocked(for: attemptID).append(record)
    }

    func recordSuccess(attemptID: UUID, at date: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        let store = storeLocked(for: attemptID)
        guard !store.hasSuccessRecord else { return }
        let sequence = (sequenceByAttempt[attemptID] ?? 0) + 1
        sequenceByAttempt[attemptID] = sequence
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        store.append(RestoreLiveChineseTranslator.modelSuccessRecord(
            attemptID: attemptID, sequence: sequence,
            timestampText: formatter.string(from: date)))
    }

    /// R11.32A5（Track 1）：每个 attempt **首次**取得有效 RestoreOS 协商速率时
    /// 只发一条清晰中文信息事件（`.info`）。
    ///
    /// 语义边界：
    /// - 不注入 helper 原始流，`rawOriginalLine` 恒为 nil；
    /// - 不参与进度/错误/终态分类（`kind == .info`，不被 translator 解析）；
    /// - 同一 attempt 只发一次，重复调用返回 false；
    /// - 速率未知（`speedText == nil`）时绝不写入。
    @discardableResult
    func recordUSBChannelIfFirst(
        attemptID: UUID,
        speedText: String?,
        topologyText: String?,
        at date: Date = Date()
    ) -> Bool {
        guard let speedText, !speedText.isEmpty else { return false }
        lock.lock(); defer { lock.unlock() }
        guard usbChannelRecordedAttempts.insert(attemptID).inserted else {
            return false
        }
        let store = storeLocked(for: attemptID)
        let sequence = (sequenceByAttempt[attemptID] ?? 0) + 1
        sequenceByAttempt[attemptID] = sequence
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let text = Self.usbChannelInfoText(
            speedText: speedText, topologyText: topologyText)
        store.append(RestoreLiveLogRecord(
            id: UUID(),
            attemptID: attemptID,
            source: .model,
            sequence: sequence,
            timestampText: formatter.string(from: date),
            kind: .info,
            chineseText: text,
            rawOriginalLine: nil))
        return true
    }

    /// 中文信息事件文案：如 `[USB 通道] 高速通道 · 10 Gb/s 协商速率（Anker Hub）`。
    static func usbChannelInfoText(
        speedText: String,
        topologyText: String?
    ) -> String {
        let kind = USBLinkSpeedFormatter.channelKindText(
            usedHighSpeedChannel: USBLinkSpeedFormatter.isHighSpeedText(
                speedText))
            ?? "USB 通道"
        var text = "[USB 通道] \(kind) · \(speedText) 协商速率"
        if let name = usbTopologyShortName(topologyText) {
            text += "（\(name)）"
        }
        return text
    }

    /// 拓扑文案 → 简短可读名称（`经外接 Hub（Anker Hub）` → `Anker Hub`）。
    static func usbTopologyShortName(_ topologyText: String?) -> String? {
        guard let topologyText, !topologyText.isEmpty else { return nil }
        if let open = topologyText.firstIndex(of: "（"),
           let close = topologyText.lastIndex(of: "）"),
           open < close {
            let name = String(
                topologyText[topologyText.index(after: open)..<close])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : name
        }
        return topologyText
    }

    func records(for attemptID: UUID) -> [RestoreLiveLogRecord] {
        lock.lock(); defer { lock.unlock() }
        return storesByAttempt[attemptID]?.orderedRecords() ?? []
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        storesByAttempt.removeAll()
        sequenceByAttempt.removeAll()
        lastProgressBucket.removeAll()
        op78Batch.removeAll()
        op78LastPct.removeAll()
        usbChannelRecordedAttempts.removeAll()
    }

    /// O(1) 取（必要时创建）attempt 存储；调用方必须已持有 `lock`。
    private func storeLocked(for attemptID: UUID) -> BoundedAttemptStore {
        if let store = storesByAttempt[attemptID] { return store }
        let store = BoundedAttemptStore()
        storesByAttempt[attemptID] = store
        return store
    }

    static func copyText(
        mode: String,
        rawTail: [String],
        records: [RestoreLiveLogRecord]
    ) -> String {
        // Copy always uses the original English preview, regardless of mode.
        rawTail.joined(separator: "\n")
    }

    private func firstPercent(in text: String, preferPercentToken: Bool) -> Int? {
        let pattern = preferPercentToken ? #"\d+(?=%)"# : #"\d+"#
        return text.range(of: pattern, options: .regularExpression).flatMap {
            Int(text[$0])
        }
    }
}
