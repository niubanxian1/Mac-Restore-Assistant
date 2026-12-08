import Foundation

/// R11.14.3/4: public-facing failure summary must not leak ECID, serial,
/// or the local user's home path.
enum FailureSummaryRedactor {
    static func redact(_ text: String, ecidCanonicalHex: String) -> String {
        var value = DeepRestorePrivacy.redactArtifacts(
            text,
            ecidCanonicalHexes: [ecidCanonicalHex],
            sessionSaltHex: "",
            fingerprints: [])
        // Known-target ECID forms must also be replaced case-insensitively
        // (device=0x..., JSON values, mixed-case hex) rather than only via
        // case-sensitive canonical forms.
        for form in DeepRestorePrivacy.canonicalForms(
            ecidCanonicalHex: ecidCanonicalHex) where form.count >= 6 {
            value = replace(
                NSRegularExpression.escapedPattern(for: form),
                with: "[REDACTED]",
                in: value)
        }
        value = replace(
            #"/Users/[^/\r\n]+/"#,
            with: "/Users/[REDACTED]/",
            in: value)
        value = replace(
            #"(?i)("Serial Number"\s*=\s*)"[^"]*""#,
            with: #"$1"[REDACTED]""#,
            in: value)
        value = replace(
            #"(?i)("SerialNumber"\s*:\s*)"[^"]*""#,
            with: #"$1"[REDACTED]""#,
            in: value)
        value = replace(
            #"(?i)(serial(?:\s+number)?\s*[:=]\s*)[A-Za-z0-9]{6,}"#,
            with: "$1[REDACTED]",
            in: value)
        value = replace(
            #"(?i)(ECID\s*[:=]\s*)(0x)?[0-9a-f]{8,16}"#,
            with: "$1[REDACTED]",
            in: value)
        return value
    }

    private static func replace(
        _ pattern: String,
        with template: String,
        in text: String
    ) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(
            in: text, range: range, withTemplate: template)
    }
}
