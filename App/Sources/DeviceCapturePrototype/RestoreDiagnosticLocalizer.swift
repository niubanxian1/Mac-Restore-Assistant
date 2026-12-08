import Foundation

/// R11.8: presentation-only localization for restore diagnostics. Raw logs and
/// exported evidence always keep the original English bytes.
enum RestoreDiagnosticLocalizer {
    static func isNoise(_ line: String) -> Bool {
        let lower = line.lowercased()
        return lower.contains("amaI: _cfdictionarygetboolean: dict is null".lowercased())
            || lower.contains("_cfdictionarygetboolean: dict is null")
    }

    static func stage(_ raw: String) -> String {
        if isNoise(raw) { return "" }
        let lower = raw.lowercased()
        if lower.contains("bootability bundle not found") {
            return L10n.t("引导包缺失导致恢复失败（bootability bundle not found · error 11）")
        }
        if lower.contains("ramrod") {
            return L10n.t("Ramrod 模块报错（原始日志保留英文）")
        }
        if lower.contains("amrestoreerrordomain") {
            return L10n.t("恢复框架报告错误（AMRestoreErrorDomain）")
        }
        if lower.contains("update_mcdp29xx") && lower.contains("timeout") {
            return L10n.t("主板固件更新超时（update_mcdp29xx）")
        }
        if lower.contains("asr") {
            if let percent = firstPercent(in: raw) {
                return L10n.t("正在写入系统镜像（ASR \(percent)%）")
            }
            return L10n.t("正在写入系统镜像（ASR）")
        }
        if lower.contains("operation 78") {
            return L10n.t("正在写入系统镜像")
        }
        if lower.contains("checkpoint") {
            return L10n.t("系统恢复检查点")
        }
        if lower.contains("restore_started") || lower.contains("restoring") {
            return L10n.t("恢复进行中（预热高速通道）")
        }
        if lower.contains("tss") || lower.contains("personaliz") {
            return L10n.t("请求苹果 TSS 签名")
        }
        if lower.contains("ramrod") || lower.contains("boot") {
            return L10n.t("引导 RestoreOS")
        }
        return raw
    }

    static func failure(_ raw: String) -> String {
        if isNoise(raw) { return "" }
        let lower = raw.lowercased()
        // R11.32A8：2006 / 0xe00002ed（kIOReturnNotResponding）固件下发阶段
        // 设备无响应的中文摘要；原始英文日志字节保持不动，只替换展示摘要。
        if let hardwareStall = hardwareStallSummary(lower) {
            return hardwareStall
        }
        if lower.contains("bootability bundle not found") || lower.contains("error: 11") {
            return L10n.t("引导包缺失导致恢复失败（bootability bundle not found · error 11）")
        }
        if lower.contains("ramroderror") {
            return L10n.t("Ramrod 模块报错（RamrodErrorDomain）")
        }
        if lower.contains("amrestoreerrordomain") {
            return L10n.t("恢复框架报告错误（AMRestoreErrorDomain）")
        }
        if lower.contains("update_mcdp29xx") {
            return L10n.t("主板固件更新失败（update_mcdp29xx）")
        }
        return raw
    }

    /// R11.32A8：`2006` / `0xe00002ed` 硬件卡点摘要（纯字符串判定，零 I/O）。
    private static func hardwareStallSummary(_ lower: String) -> String? {
        let has2006 = lower.contains("libusbrestore error:2006")
            || lower.contains("libusbrestore error 2006")
            || lower.contains("error:2006")
            || lower.contains("error 2006")
            || lower.contains("error=2006")
            || (lower.contains("command device request")
                && lower.contains("2006"))
        let hasNotResponding = lower.contains("0xe00002ed")
            || lower.contains("kioreturnnotresponding")
        if has2006 && hasNotResponding {
            return L10n.t("固件下发阶段设备无响应（USB 2006 · 0xe00002ed）")
        }
        if has2006 {
            return L10n.t("固件下发阶段设备无响应（USB 2006）")
        }
        if hasNotResponding {
            return L10n.t("固件下发阶段设备无响应（0xe00002ed · kIOReturnNotResponding）")
        }
        return nil
    }

    private static func firstPercent(in text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: "([0-9]{1,3})\\s*%") else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let valueRange = Range(match.range(at: 1), in: text) else { return nil }
        return Int(text[valueRange])
    }
}
