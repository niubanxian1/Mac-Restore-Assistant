import Foundation

/// R11.32A8：刷机失败（重点覆盖 2006 / 0xe00002ed）的结构化硬件卡点推断模型。
/// 纯解析与展示投影；绝不修改原始日志或任务终态。
enum RestoreHardwareSubsystem: String, Equatable, Sendable {
    case displayCoprocessor   // DCP / DCP2 / RestoreDCP
    case storageController    // ANS / RestoreANS
    case cameraISP            // ISP
    case alwaysOnProcessor    // AOP
    case secureEnclave        // SEP / SEPOS
    case graphicsAndMedia     // GFX / AVE / ANE
    case unknownComponent
}

struct RestoreFailureHardwareDiagnosis: Equatable, Sendable {
    let errorCodeText: String              // 例如 "2006" / "0xe00002ed · 2006"
    let lastSentComponentRaw: String?      // 例如 "Ap,RestoreDCP2"
    let lastSentStepText: String?          // 例如 "2 of 12"
    let lastSentFileName: String?          // 例如 "Ap,RestoreDCP2_t600xdcp_restore.img4"
    let subsystem: RestoreHardwareSubsystem
    let subsystemTitle: String             // 冻结中文原文，如 "显示协处理器 (DCP)"
    let busBehaviorSummary: String         // 如 "0xe00002ed (设备无响应) → libusbrestore error:2006"
    let reconnectedToRecovery: Bool        // 日志中是否观察到断连后重连回 Recovery
    /// 日常刷机 2 行展示（UI 统一经 L10n.t 包裹或拼接）：
    let quickHeadline: String              // 如 "卡在显示协处理器 (Ap,RestoreDCP2) · 错误 2006"
    let quickActionHint: String            // 如 "优先拔掉内屏排线复测；若仍报错再查屏幕座子与显示供电"
    /// 深度诊断 4 项完整证据链：
    let deepTroubleshootingSteps: [String] // 按优先级排序的 2-3 步实修排查建议
    let confidenceBoundaryNote: String     // 冻结原文："按断连前最后下发组件推断，非 100% 实测定位；若换线后仍精确死在同一组件，硬件故障概率极高。"

    /// 从任意原始/实时日志行与失败摘要纯函数解析；不命中已知硬件/2006 模式返回 nil。
    static func analyze(
        logLines: [String],
        failureText: String
    ) -> RestoreFailureHardwareDiagnosis? {
        let logLines = logLines.filter { !$0.isEmpty }
        let failureLines = failureText
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map(String.init)
            .filter { !$0.isEmpty }
        let allLines = logLines + failureLines

        // 1. 失败触发条件：命中 2006 / 0xe00002ed 任一证据才继续。
        let evidence = scanCodeEvidence(in: allLines)
        guard evidence.isHardwareStall else { return nil }

        // 2. 反向扫描断连前最后一次下发的固件组件。
        let lastSent = scanLastSentComponent(in: logLines)
            ?? scanLastSentComponent(in: failureLines)
        let subsystem = lastSent?.subsystem ?? .unknownComponent

        // 3. 断连后是否观察到自动回 Recovery 的重连特征。
        // 时序只认原始日志行：`failureText` 是摘要，无可靠位置语义。
        let reconnectedToRecovery = detectsRecoveryReconnect(in: logLines)

        let primaryCode = evidence.has2006 ? "2006" : "0xe00002ed"
        let errorCodeText: String
        if evidence.has2006, evidence.hasNotRespondingCode {
            errorCodeText = "0xe00002ed · 2006"
        } else if evidence.has2006 {
            errorCodeText = "2006"
        } else {
            errorCodeText = "0xe00002ed"
        }

        let subsystemTitle = title(for: subsystem)
        let quickHeadline: String
        if subsystem == .unknownComponent {
            // 官方 cfgutil 简洁输出常无组件名：诚实回退通用 2006 文案。
            quickHeadline = "目标在固件下发阶段无响应 · 错误 " + primaryCode
        } else {
            let componentText = lastSent?.raw ?? subsystemTitle
            let shortTitle = shortTitle(for: subsystem) ?? subsystemTitle
            quickHeadline = "卡在" + shortTitle + " (" + componentText
                + ") · 错误 " + primaryCode
        }

        return RestoreFailureHardwareDiagnosis(
            errorCodeText: errorCodeText,
            lastSentComponentRaw: lastSent?.raw,
            lastSentStepText: lastSent?.stepText,
            lastSentFileName: lastSent?.fileName,
            subsystem: subsystem,
            subsystemTitle: subsystemTitle,
            busBehaviorSummary: busBehaviorSummary(for: evidence),
            reconnectedToRecovery: reconnectedToRecovery,
            quickHeadline: quickHeadline,
            quickActionHint: actionHint(for: subsystem),
            deepTroubleshootingSteps: deepSteps(for: subsystem),
            confidenceBoundaryNote: frozenConfidenceBoundaryNote)
    }

    // MARK: - 失败触发条件

    private struct CodeEvidence {
        var has0xe00002ed = false              // 字面 0xe00002ed
        var hasKIO = false                     // kIOReturnNotResponding（等价 0xe00002ed）
        var hasUSB2006 = false                 // libusbrestore error:2006
        var hasCommandRequest2006 = false      // command device request for 'firmware' failed: 2006
        var hasAMRestore2006 = false           // AMRestoreErrorDomain error 2006
        var hasGeneric2006 = false             // error:2006 / error 2006 / error=2006

        var has2006: Bool {
            hasUSB2006 || hasCommandRequest2006
                || hasAMRestore2006 || hasGeneric2006
        }

        var hasNotRespondingCode: Bool { has0xe00002ed || hasKIO }

        var isHardwareStall: Bool { hasNotRespondingCode || has2006 }
    }

    private static func scanCodeEvidence(in lines: [String]) -> CodeEvidence {
        var evidence = CodeEvidence()
        for line in lines {
            let lower = line.lowercased()
            if lower.contains("0xe00002ed") { evidence.has0xe00002ed = true }
            if lower.contains("kioreturnnotresponding") { evidence.hasKIO = true }
            if lower.contains("libusbrestore error:2006")
                || lower.contains("libusbrestore error 2006") {
                evidence.hasUSB2006 = true
            }
            if lower.contains("command device request") {
                if lower.contains("2006") { evidence.hasCommandRequest2006 = true }
            }
            if lower.contains("amrestoreerrordomain")
                && (lower.contains("error 2006") || lower.contains("error:2006")) {
                evidence.hasAMRestore2006 = true
            }
            if lower.contains("error:2006") || lower.contains("error 2006")
                || lower.contains("error=2006") {
                evidence.hasGeneric2006 = true
            }
        }
        return evidence
    }

    private static func busBehaviorSummary(for evidence: CodeEvidence) -> String {
        var parts: [String] = []
        if evidence.has0xe00002ed {
            parts.append("0xe00002ed (设备无响应)")
        }
        if evidence.hasKIO {
            parts.append("kIOReturnNotResponding")
        }
        if evidence.hasUSB2006 {
            parts.append("libusbrestore error:2006")
        }
        if evidence.hasCommandRequest2006 {
            parts.append("command device request for 'firmware' failed: 2006")
        }
        if evidence.hasAMRestore2006 {
            parts.append("AMRestoreErrorDomain error 2006")
        }
        if parts.isEmpty {
            parts.append("error 2006")
        }
        return parts.joined(separator: " → ")
    }

    // MARK: - 断连前最后下发的固件组件

    private struct LastSentComponent {
        let raw: String
        let fileName: String?
        let stepText: String?
        let subsystem: RestoreHardwareSubsystem
    }

    private static let sendingFirmwarePattern = try? NSRegularExpression(
        pattern: #"sending firmware \((\d{1,3})\s+of\s+(\d{1,3})\)\s+(\S+)"#,
        options: [.caseInsensitive])

    private static let personalizedImagePattern = try? NSRegularExpression(
        pattern: #"(?i)sendingpersonalizedimage[^\r\n]*?\b([A-Za-z]{2,4},[A-Za-z][A-Za-z0-9]{1,})"#,
        options: [])

    private static let personalizingPattern = try? NSRegularExpression(
        pattern: #"(?i)personalizing\s+"?([A-Za-z]{2,4},[A-Za-z][A-Za-z0-9]{1,})"?"#,
        options: [])

    /// 反向扫描：真实 `Sending firmware (N of M) <文件>` 优先；
    /// `SendingPersonalizedImage` / `personalizing` 仅作兜底，绝不覆盖真实行。
    private static func scanLastSentComponent(
        in lines: [String]
    ) -> LastSentComponent? {
        for line in lines.reversed() {
            if let parsed = parseSendingFirmwareLine(line) { return parsed }
        }
        for line in lines.reversed() {
            if let parsed = parseFallbackLine(line) { return parsed }
        }
        return nil
    }

    private static func parseSendingFirmwareLine(
        _ line: String
    ) -> LastSentComponent? {
        guard let groups = captureGroups(pattern: sendingFirmwarePattern, in: line),
              groups.count >= 4,
              !groups[3].isEmpty else { return nil }
        let stepText = "\(groups[1]) of \(groups[2])"
        let fileName = groups[3]
        let raw = componentRaw(fromFileName: fileName)
        return LastSentComponent(
            raw: raw,
            fileName: fileName,
            stepText: stepText,
            subsystem: subsystem(for: raw))
    }

    private static func parseFallbackLine(
        _ line: String
    ) -> LastSentComponent? {
        let lower = line.lowercased()
        guard lower.contains("sendingpersonalizedimage")
            || lower.contains("personalizing") else { return nil }
        let pattern = lower.contains("sendingpersonalizedimage")
            ? personalizedImagePattern
            : personalizingPattern
        guard let groups = captureGroups(pattern: pattern, in: line),
              groups.count >= 2,
              !groups[1].isEmpty else { return nil }
        let raw = groups[1]
        return LastSentComponent(
            raw: raw,
            fileName: nil,
            stepText: nil,
            subsystem: subsystem(for: raw))
    }

    /// `Ap,RestoreDCP2_t600xdcp_restore.img4` → `Ap,RestoreDCP2`
    /// （组件名与文件后缀/参数以 `_` 分隔；没有 `_` 时退化为去镜像后缀）。
    private static func componentRaw(fromFileName fileName: String) -> String {
        var base = fileName
        if let underscore = base.firstIndex(of: "_") {
            base = String(base[..<underscore])
        } else {
            for suffix in [".img4", ".im4p", ".img3", ".dmg"] where base.hasSuffix(suffix) {
                base = String(base.dropLast(suffix.count))
                break
            }
        }
        return base.isEmpty ? fileName : base
    }

    private static func captureGroups(
        pattern: NSRegularExpression?,
        in line: String
    ) -> [String]? {
        guard let pattern else { return nil }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = pattern.firstMatch(in: line, options: [], range: range)
        else { return nil }
        var groups: [String] = []
        for index in 0..<match.numberOfRanges {
            if let groupRange = Range(match.range(at: index), in: line) {
                groups.append(String(line[groupRange]))
            } else {
                groups.append("")
            }
        }
        return groups
    }

    // MARK: - 子系统映射

    private static func subsystem(
        for componentRaw: String
    ) -> RestoreHardwareSubsystem {
        let token = componentRaw.uppercased()
        if token.contains("DCP") { return .displayCoprocessor }
        if token.contains("ANS") { return .storageController }
        if token.contains("ISP") { return .cameraISP }
        if token.contains("AOP") { return .alwaysOnProcessor }
        if token.contains("SEP") { return .secureEnclave }
        if token.contains("GFX") || token.contains("AVE") || token.contains("ANE") {
            return .graphicsAndMedia
        }
        return .unknownComponent
    }

    private static func shortTitle(
        for subsystem: RestoreHardwareSubsystem
    ) -> String? {
        switch subsystem {
        case .displayCoprocessor: return "显示协处理器"
        case .storageController: return "存储控制器"
        case .cameraISP: return "摄像头"
        case .alwaysOnProcessor: return "常开处理器"
        case .secureEnclave: return "安全隔区"
        case .graphicsAndMedia: return "图形与媒体模块"
        case .unknownComponent: return nil
        }
    }

    private static func title(
        for subsystem: RestoreHardwareSubsystem
    ) -> String {
        switch subsystem {
        case .displayCoprocessor: return "显示协处理器 (DCP)"
        case .storageController: return "存储控制器 (ANS)"
        case .cameraISP: return "摄像头 (ISP)"
        case .alwaysOnProcessor: return "常开处理器 (AOP)"
        case .secureEnclave: return "安全隔区 (SEP)"
        case .graphicsAndMedia: return "图形与媒体模块 (GFX/AVE/ANE)"
        case .unknownComponent: return "无法定位的具体组件"
        }
    }

    private static func actionHint(
        for subsystem: RestoreHardwareSubsystem
    ) -> String {
        switch subsystem {
        case .displayCoprocessor:
            return "优先拔掉内屏排线复测；若仍报错再查屏幕座子与显示供电"
        case .storageController:
            return "优先查硬盘供电（NAND/PPBUS 轨）与存储芯片虚焊/短路"
        case .cameraISP:
            return "优先拔掉前摄/屏幕排线复测，排查摄像头供电与 I2C"
        case .alwaysOnProcessor:
            return "优先拔掉音频/传感器/触控 ID 外设排线复测"
        case .secureEnclave:
            return "偏向主板安全隔区（SEP）供电或核心轨异常，建议换线后查主板"
        case .graphicsAndMedia:
            return "偏向 SoC 图形/媒体模块供电或主板端故障，建议换线并在深度诊断核对"
        case .unknownComponent:
            return "可先换被动 USB-C 数据线复测，或切「深度诊断」定位具体卡死的硬件组件"
        }
    }

    private static func deepSteps(
        for subsystem: RestoreHardwareSubsystem
    ) -> [String] {
        switch subsystem {
        case .displayCoprocessor:
            return [
                "拔内屏排线，裸板复测同一固件",
                "换好屏总成验证",
                "查屏座 / eDP / 背光供电与相关 I2C 阻值",
            ]
        case .storageController:
            return [
                "查硬盘供电（NAND/PPBUS 轨）",
                "查存储芯片虚焊 / 短路",
                "换线后复测：仍精确死在同一组件则按主板存储链路排查",
            ]
        case .cameraISP:
            return [
                "拔掉前摄 / 屏幕排线复测",
                "查摄像头供电与 I2C",
                "换线后复测：仍精确死在同一组件则按摄像头链路排查",
            ]
        case .alwaysOnProcessor:
            return [
                "拔掉音频 / 传感器 / 触控 ID 外设排线复测",
                "查外设排线与座子",
                "换线后复测：仍精确死在同一组件则查 AOP 供电",
            ]
        case .secureEnclave:
            return [
                "先换被动 USB-C 数据线复测",
                "查主板 SEP 供电与核心轨",
                "仍精确死在同一组件：按主板端故障送修排查",
            ]
        case .graphicsAndMedia:
            return [
                "先换被动 USB-C 数据线复测",
                "对照深度诊断日志确认是否固定死在同一组件",
                "查 SoC 图形 / 媒体模块供电与主板端故障",
            ]
        case .unknownComponent:
            return [
                "先换一根被动 USB-C 数据线复测",
                "换端口 / 重新插拔后再刷一次",
                "仍报 2006：官方 cfgutil 简洁输出可能不含组件名，切「深度诊断」看内存日志的最后下发组件",
            ]
        }
    }

    // MARK: - Recovery 重连特征

    private static let recoveryReconnectMarkers = [
        "recovery mode device connected",
        "restore device connected in recovery",
        "reconnected in recovery",
        "reconnected to recovery",
    ]

    /// 只看「最后一次 2006 / 0xe00002ed 证据行之后」的**原始日志行**：
    /// 断连前就出现的 Recovery 行不算「断连后自动回 Recovery」；`failureText`
    /// 摘要没有可靠的时序位置，不参与边界判定（仅在日志内完全没有证据行时
    /// 退化为扫描全部日志行）。
    private static func detectsRecoveryReconnect(in lines: [String]) -> Bool {
        let searchRange: ArraySlice<String>
        if let lastStallIndex = lines.lastIndex(where: { isHardwareStallLine($0) }) {
            searchRange = lines[(lastStallIndex + 1)...]
        } else {
            searchRange = lines[...]
        }
        for line in searchRange {
            let lower = line.lowercased()
            if recoveryReconnectMarkers.contains(where: { lower.contains($0) }) {
                return true
            }
        }
        return false
    }

    private static func isHardwareStallLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        if lower.contains("0xe00002ed") || lower.contains("kioreturnnotresponding") {
            return true
        }
        if lower.contains("libusbrestore error:2006")
            || lower.contains("libusbrestore error 2006") {
            return true
        }
        if lower.contains("error:2006") || lower.contains("error 2006")
            || lower.contains("error=2006") {
            return true
        }
        if lower.contains("command device request") && lower.contains("2006") {
            return true
        }
        return false
    }

    // MARK: - 冻结文案

    /// 与实例字段 `confidenceBoundaryNote` 同名会构成重复声明，静态冻结源改名。
    private static let frozenConfidenceBoundaryNote =
        "按断连前最后下发组件推断，非 100% 实测定位；若换线后仍精确死在同一组件，硬件故障概率极高。"
}

/// R11.32A8：确认撤销原因分类（区分高频闪断重连 vs 目标消失/换机）。
enum QuickRestoreRevocationReason: Equatable, Sendable {
    case flappingReconnect(recentChangesPerMinute: Int)
    case targetChangedOrDisconnected

    var bannerTitle: String {
        switch self {
        case .flappingReconnect:
            return "该口刚发生闪断重连，确认已撤销"
        case .targetChangedOrDisconnected:
            return "目标已变化或已断开，确认已撤销"
        }
    }

    var bannerDetail: String {
        switch self {
        case .flappingReconnect(let count):
            return "近 1 分钟连接变化 \(count) 次，请先检查线材或接口接触，再点「刷新目标并重试」。"
        case .targetChangedOrDisconnected:
            return "设备状态已更新或已更换目标，请核对当前设备后点「刷新目标并重试」。"
        }
    }
}
