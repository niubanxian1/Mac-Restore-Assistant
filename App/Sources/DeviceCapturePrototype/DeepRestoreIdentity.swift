import Foundation
import CryptoKit

/// 深度诊断模式的身份绑定单元。
///
/// 安全约束：**原始 ECID 绝不出现在命令行参数、JSONL、控制台或简报中**。
/// App 与子进程之间只传会话盐和「盐 + ECID」派生的指纹。
enum DeepRestoreIdentity {
    static let saltByteCount = 16
    static let fingerprintHexLength = 64

    /// 生成会话盐（16 字节，系统随机）。
    static func makeSessionSalt() -> Data {
        var bytes = [UInt8](repeating: 0, count: saltByteCount)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            // 系统随机不可用时不得降级为可预测盐：直接返回高位候选，
            // 由调用方在 `isUsableSalt` 上 fail-closed。
            return Data()
        }
        return Data(bytes)
    }

    static func isUsableSalt(_ salt: Data) -> Bool {
        salt.count == saltByteCount
    }

    /// 指纹 = SHA-256(盐 ‖ ECID 的小端 8 字节)。
    ///
    /// 与 Objective-C 子进程用 CommonCrypto 计算的布局逐字节一致：
    /// 盐在前、8 字节小端 ECID 在后，取 32 字节摘要输出小写十六进制。
    static func fingerprint(salt: Data, ecidCanonicalHex: String) -> String? {
        guard isUsableSalt(salt),
              let identity = ECIDIdentity(hex: ecidCanonicalHex) else { return nil }
        var value = identity.value.littleEndian
        var payload = salt
        withUnsafeBytes(of: &value) { payload.append(contentsOf: $0) }
        return SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    }

    /// 指纹的展示形态：不泄露 ECID，但允许维修人员在屏幕上核对。
    static func displayForm(_ fingerprint: String) -> String {
        guard fingerprint.count == fingerprintHexLength else { return "UNKNOWN" }
        return String(fingerprint.prefix(12)).uppercased()
    }

    static func isWellFormedFingerprint(_ text: String) -> Bool {
        text.count == fingerprintHexLength
            && text.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func data(hex: String) -> Data? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard cleaned.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }
}

/// 深度模式可见的设备身份。ECID 只在本进程内保存，永不输出。
struct DeepRestoreDeviceIdentity: Equatable, Sendable {
    let ecidCanonicalHex: String
    let cpid: UInt32
    let bdid: UInt32
    let mode: ObservedDeviceMode
    /// 只读解析得到的机型（如 MacBookPro17,1），仅用于简报概览。
    var modelIdentifier: String? = nil

    var isDFUOrRecovery: Bool {
        mode == .dfu || mode == .recovery
    }

    var cpidText: String { String(format: "0x%04X", cpid) }
    var bdidText: String { String(format: "0x%04X", bdid) }

    /// 展示用身份：CPID/BDID + 指纹短形态，绝不含 ECID 明文。
    func displayIdentity(fingerprint: String) -> String {
        "\(mode.title) · CPID \(cpidText) · BDID \(bdidText) · 指纹 \(DeepRestoreIdentity.displayForm(fingerprint))"
    }
}

/// 深度模式派生文本的统一脱敏。
///
/// 语义边界（review F7）：
/// - **原始日志是本地权威证据**，允许原样包含 ECID；绝不为脱敏而改写唯一原始证据。
/// - 脱敏只作用于**派生文本**：简报、helper-events、coverage、UI 与控制台。
/// - 采用**值级**脱敏：给定本会话的规范 ECID，把它所有可能的字面形态
///   （大写/小写十六进制、`0x` 前缀、十进制、去前导零）全部替换。
///   仅靠正则形态匹配会漏掉 ≤15 位十进制或短十六进制形态。
enum DeepRestorePrivacy {
    /// 由规范 ECID 十六进制派生出的全部字面形态。
    static func canonicalForms(ecidCanonicalHex: String) -> [String] {
        guard let identity = ECIDIdentity(hex: ecidCanonicalHex) else { return [] }
        let upper = identity.canonicalHex
        let lower = upper.lowercased()
        var forms: Set<String> = [
            upper, lower,
            "0x" + upper, "0x" + lower, "0X" + upper,
            identity.canonicalDecimal
        ]
        // 去掉前导零的短形态（十六进制与十进制都可能是运维截图里的写法）。
        let trimmedUpper = upper.drop(while: { $0 == "0" })
        if !trimmedUpper.isEmpty {
            forms.insert(String(trimmedUpper))
            forms.insert(String(trimmedUpper).lowercased())
        }
        let trimmedDecimal = identity.canonicalDecimal.drop(while: { $0 == "0" })
        if !trimmedDecimal.isEmpty { forms.insert(String(trimmedDecimal)) }
        return forms.filter { $0.count >= 6 }.sorted { $0.count > $1.count }
    }

    /// 值级脱敏：先替换最长形态，避免短形态破坏长形态。
    static func redact(_ text: String, secrets: [String]) -> String {
        var value = text
        for secret in secrets.sorted(by: { $0.count > $1.count }) where secret.count >= 6 {
            value = value.replacingOccurrences(of: secret, with: "[REDACTED]")
        }
        return value
    }

    /// 派生文本的综合脱敏：值级形态 + 会话盐 + 指纹。
    static func redactArtifacts(
        _ text: String,
        ecidCanonicalHexes: [String],
        sessionSaltHex: String,
        fingerprints: [String]
    ) -> String {
        var secrets: [String] = []
        for ecid in ecidCanonicalHexes {
            secrets.append(contentsOf: canonicalForms(ecidCanonicalHex: ecid))
        }
        secrets.append(contentsOf: fingerprints.filter { $0.count >= 16 })
        if sessionSaltHex.count >= 16 { secrets.append(sessionSaltHex) }
        return redact(text, secrets: secrets)
    }
}
