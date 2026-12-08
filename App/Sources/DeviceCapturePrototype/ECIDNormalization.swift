import Foundation

/// Normalized Apple ECID identity. Log text is parsed by labeled ECID tokens,
/// never by substring containment.
struct ECIDIdentity: Hashable {
    let value: UInt64

    init?(hex: String) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
        guard !cleaned.isEmpty, cleaned.allSatisfy({ $0.isHexDigit }),
              let value = UInt64(cleaned, radix: 16) else { return nil }
        self.value = value
    }

    init?(decimal: String) {
        let cleaned = decimal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.allSatisfy({ $0.isNumber }),
              let value = UInt64(cleaned, radix: 10) else { return nil }
        self.value = value
    }

    init(canonical: String) {
        if let hex = ECIDIdentity(hex: canonical) {
            self = hex
        } else {
            preconditionFailure("invalid canonical ECID")
        }
    }

    var canonicalHex: String {
        String(format: "%016llX", value)
    }

    var canonicalDecimal: String { String(value) }

    static func fromUSB(serial: String, numericProperty: String?) -> ECIDIdentity? {
        // The USB serial field is the authoritative textual form and is hex.
        if let range = serial.range(of: "ECID:", options: .caseInsensitive) {
            let tail = serial[range.upperBound...]
            let token = String(tail.prefix { $0.isHexDigit })
            if let identity = ECIDIdentity(hex: token) { return identity }
        }
        // UsbAppleDeviceECID is numeric/decimal.
        if let numericProperty { return ECIDIdentity(decimal: numericProperty) }
        return nil
    }

    /// Parses only explicitly labeled ECID tokens. A token with 0x or hex
    /// letters is hex; an all-digit token is decimal (including leading zeros).
    static func values(in line: String) -> Set<UInt64> {
        let pattern = #"(?i)\bECID\s*[:=]\s*(0x)?([0-9A-F]{8,20})\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = line as NSString
        let range = NSRange(location: 0, length: ns.length)
        var result = Set<UInt64>()
        for match in regex.matches(in: line, options: [], range: range) {
            let prefix = match.range(at: 1).location != NSNotFound
            guard let tokenRange = Range(match.range(at: 2), in: line) else { continue }
            let token = String(line[tokenRange])
            let value: UInt64?
            if prefix || token.contains(where: { $0.isHexDigit && !$0.isNumber }) {
                value = UInt64(token, radix: 16)
            } else {
                value = UInt64(token, radix: 10)
            }
            if let value { result.insert(value) }
        }
        return result
    }
}

// MARK: - R11.32A5（Track 1）USB 序列号严格身份语法
//
// 只接受两种**完整**序列号语法：
// 1. `ECID:<hex>`（大小写不敏感；8...16 位十六进制；前导零归一化）；
// 2. `<CPID>-<ECID>`（各 8 / 16 位十六进制，如 `00008103-001D39003660801E`）。
//
// 拒绝：空串、截断（ECID 少于 8 位）、溢出（超过 16 位）、非十六进制、
// 控制字符/换行、同时出现两种语法的冲突串、ECID 为零。
// 该 API 只用于「唯一身份归属」，绝不做模糊子串匹配。

extension ECIDIdentity {
    enum USBSerialSyntax: Equatable {
        case labeledECID(ECIDIdentity)
        case cpidECID(cpid: UInt32, identity: ECIDIdentity)

        var identity: ECIDIdentity {
            switch self {
            case .labeledECID(let identity): return identity
            case .cpidECID(_, let identity): return identity
            }
        }

        var cpid: UInt32? {
            switch self {
            case .labeledECID: return nil
            case .cpidECID(let cpid, _): return cpid
            }
        }
    }

    /// Apple USB 厂商 ID。
    static let usbAppleVendorID: UInt32 = 0x05AC

    /// 严格解析 USB 序列号（不含 VID/PID 判定）。
    static func usbSerialSyntax(_ serial: String?) -> USBSerialSyntax? {
        guard let raw = serial else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return nil }
        // 控制字符 / 换行一律拒绝：身份字段绝不接受多行注入。
        guard !trimmed.unicodeScalars.contains(where: {
            $0.value < 0x20 || $0.value == 0x7F
        }) else { return nil }

        let lowered = trimmed.lowercased()
        let hasLabeled = lowered.contains("ecid:")
        // 整个串恰好是 <CPID>-<ECID>：唯一合法位置。
        let isExactCPIDECID = trimmed.range(
            of: #"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}$"#,
            options: .regularExpression) != nil
        // 任意位置出现 <CPID>-<ECID> 片段（用于冲突检测）。
        let containsCPIDECID = trimmed.range(
            of: #"(?<![0-9A-Fa-f])[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}(?![0-9A-Fa-f])"#,
            options: .regularExpression) != nil
        // 带标签 ECID 与 <CPID>-<ECID> 同时出现 ⇒ 冲突，拒绝（绝不挑一个）。
        if hasLabeled && containsCPIDECID { return nil }

        if hasLabeled {
            guard let range = trimmed.range(
                of: "ECID:", options: .caseInsensitive) else { return nil }
            let token = String(trimmed[range.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard token.count >= 8, token.count <= 16,
                  token.allSatisfy({ $0.isHexDigit }),
                  let value = UInt64(token, radix: 16),
                  value != 0 else { return nil }
            return .labeledECID(ECIDIdentity(canonical: String(
                format: "%016llX", value)))
        }

        if isExactCPIDECID {
            let parts = trimmed.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  parts[0].count == 8, parts[1].count == 16,
                  let cpid = UInt32(parts[0], radix: 16),
                  let ecidValue = UInt64(parts[1], radix: 16),
                  ecidValue != 0 else { return nil }
            return .cpidECID(
                cpid: cpid,
                identity: ECIDIdentity(canonical: String(
                    format: "%016llX", ecidValue)))
        }
        return nil
    }

    /// 严格 USB 身份：Apple VID（0x05ac）+ 完整序列号语法 + 唯一非零 ECID。
    ///
    /// 数值属性 `UsbAppleDeviceECID` 不参与本 API：身份归属只认完整序列号语法。
    static func usbIdentity(
        serial: String?,
        idVendor: UInt32?
    ) -> (identity: ECIDIdentity, cpid: UInt32?)? {
        guard let idVendor, idVendor == usbAppleVendorID,
              let syntax = usbSerialSyntax(serial) else { return nil }
        return (syntax.identity, syntax.cpid)
    }
}

enum ECIDLogAttribution {
    static func line(_ line: String, belongsTo canonicalECID: String) -> Bool {
        guard let identity = ECIDIdentity(hex: canonicalECID) else { return false }
        let values = ECIDIdentity.values(in: line)
        return values.count == 1 && values.contains(identity.value)
    }

    static func unbound(_ lines: [String], knownCanonicalECIDs: [String]) -> [String] {
        let known = Set(knownCanonicalECIDs.compactMap { ECIDIdentity(hex: $0)?.value })
        guard !known.isEmpty else { return lines }
        return lines.filter { line in
            let values = ECIDIdentity.values(in: line)
            if values.isEmpty { return true }
            if values.count > 1 { return true } // multiple identities -> never pick one
            return values.isDisjoint(with: known)
        }
    }
}
