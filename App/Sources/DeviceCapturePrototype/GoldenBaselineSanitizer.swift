import Foundation

/// R11.31（工单 A / P1-5）：独立强脱敏器 + 落盘前二次校验门禁。
///
/// 覆盖 ECID（十进制与 `0x` 十六进制，值级脱敏）、Apple 序列号、
/// 36 位 Hardware UUID / UDID、`/Users/<name>/` 个人路径、本机 hostname、
/// MAC 地址与邮箱。`validateForWrite` 在落盘前再次扫描，任何未脱敏高危特征
/// 一律 fail-closed 拒写。
struct GoldenBaselineSanitizer {
    static let version = 1

    /// 本机 hostname（可注入，测试用固定值）。
    let hostname: String

    init(hostname: String = ProcessInfo.processInfo.hostName) {
        self.hostname = hostname
    }

    // MARK: - 脱敏

    func sanitize(_ input: String) -> String {
        var text = input
        text = replace(text, pattern: #"(/Users/)[^/\s"]+"#,
                       template: "$1<redacted>")
        // JSON 字符串字段 ECID："ecid": "0x..." / "ECID": "..."（混合大小写）。
        text = replace(
            text,
            pattern: #"(?i)("(?:ecid|apple-ecid)"\s*:\s*")(?:0x)?[0-9a-fA-F]{8,20}(")"#,
            template: "$1<redacted:ecid>$2")
        // plist / 配置中的 IOPlatformSerialNumber 值（两种形态）。
        text = replace(
            text,
            pattern: #"(<key>\s*IOPlatformSerialNumber\s*</key>\s*<string>)[^<]*(</string>)"#,
            template: "$1<redacted:serial>$2")
        text = replace(
            text,
            pattern: #"(?i)(IOPlatformSerialNumber\s*=\s*"?)[A-Z0-9]{8,20}("?)"#,
            template: "$1<redacted:serial>$2")
        // 带连字符的 Apple Silicon UDID：8 hex + "-" + 8~16 hex。
        text = replace(text, pattern: #"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{8,16}\b"#,
                       template: "<redacted:udid>")
        // ECID 标签形态：ECID: 0000000000000001 / 0x...
        text = replace(text,
                       pattern: #"(?i)(\becid\b\s*[:=]?\s*)(0x)?[0-9a-fA-F]{8,20}"#,
                       template: "$1<redacted>")
        // 裸 0x 十六进制（ECID / UDID 片段）
        text = replace(text, pattern: #"\b0x[0-9a-fA-F]{10,20}\b"#,
                       template: "<redacted:hex>")
        // 裸 15–20 位十进制（ECID 十进制形态）
        text = replace(text, pattern: #"\b[0-9]{15,20}\b"#,
                       template: "<redacted:decimal>")
        // Apple 序列号（显式标签）
        text = replace(text,
                       pattern: #"(?i)(\bserial(?:\s*number)?\s*[:=]?\s*)[A-Z0-9]{8,14}\b"#,
                       template: "$1<redacted>")
        // 36 位 Hardware UUID
        text = replace(
            text,
            pattern: #"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"#,
            template: "<redacted:uuid>")
        // 40 / 24 位 UDID
        text = replace(text, pattern: #"\b[0-9a-fA-F]{40}\b"#,
                       template: "<redacted:udid>")
        text = replace(text, pattern: #"\b[0-9a-fA-F]{24}\b"#,
                       template: "<redacted:udid>")
        // MAC 地址
        text = replace(text,
                       pattern: #"\b(?:[0-9a-fA-F]{2}[:-]){5}[0-9a-fA-F]{2}\b"#,
                       template: "<redacted:mac>")
        // 邮箱
        text = replace(
            text,
            pattern: #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#,
            template: "<redacted:email>")
        // hostname（含 .local 变体）
        let trimmedHost = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedHost.count >= 3 {
            for variant in [trimmedHost, trimmedHost + ".local"] {
                text = text.replacingOccurrences(
                    of: variant, with: "<redacted:host>",
                    options: .caseInsensitive)
            }
        }
        return text
    }

    // MARK: - 红队校验（落盘门禁）

    /// 返回检出的未脱敏高危特征描述；空数组表示通过。
    func leaks(in input: String) -> [String] {
        var findings: [String] = []
        let checks: [(String, String)] = [
            ("个人路径", #"/Users/(?!<redacted>)[^/\s"]+"#),
            ("ECID", #"(?i)\becid\b\s*[:=]?\s*(0x)?[0-9a-fA-F]{8,20}"#),
            ("十六进制身份", #"\b0x[0-9a-fA-F]{10,20}\b"#),
            ("十进制身份", #"\b[0-9]{15,20}\b"#),
            ("序列号", #"(?i)\bserial(?:\s*number)?\s*[:=]?\s*[A-Z0-9]{8,14}\b"#),
            ("Hardware UUID",
             #"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"#),
            ("UDID", #"\b[0-9a-fA-F]{40}\b"#),
            ("UDID", #"\b[0-9a-fA-F]{24}\b"#),
            ("带连字符 UDID", #"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{8,16}\b"#),
            ("IOPlatformSerialNumber 值",
             #"(<key>\s*IOPlatformSerialNumber\s*</key>\s*<string>)[^<]*(</string>)"#),
            ("IOPlatformSerialNumber 值",
             #"(?i)IOPlatformSerialNumber\s*=\s*"?[A-Z0-9]{8,20}"#),
            ("JSON ECID",
             #"(?i)"(?:ecid|apple-ecid)"\s*:\s*"(?:0x)?[0-9a-fA-F]{8,20}""#),
            ("MAC 地址", #"\b(?:[0-9a-fA-F]{2}[:-]){5}[0-9a-fA-F]{2}\b"#),
            ("邮箱",
             #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#),
        ]
        for (label, pattern) in checks
        where input.range(of: pattern, options: .regularExpression) != nil {
            findings.append(label)
        }
        let trimmedHost = hostname
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedHost.count >= 3,
           input.range(of: NSRegularExpression.escapedPattern(
                for: trimmedHost), options: [.regularExpression, .caseInsensitive])
                != nil {
            findings.append("hostname")
        }
        return findings
    }

    /// 落盘前二次校验：files 为「相对路径 -> 待写内容」。
    /// 任何文件检出高危特征都 fail-closed 拒写并给出原因。
    func validateForWrite(contents: [String: String]) -> [String] {
        var failures: [String] = []
        for (name, text) in contents {
            let found = leaks(in: text)
            if !found.isEmpty {
                failures.append("\(name)：未脱敏高危特征 \(found.joined(separator: "、"))")
            }
        }
        return failures
    }

    private func replace(
        _ text: String, pattern: String, template: String
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(
            in: text, range: range, withTemplate: template)
    }
}
