import CryptoKit
import Foundation

/// R11.3: stable, local-only per-install pseudonym salt for board grouping.
/// 32 random bytes at 0600; never leaves Application Support.
enum ECIDHistorySaltStore {
    static func url(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory,
                                    in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("MRA/ecid-history-salt.bin")
    }

    static func loadOrCreate(fileManager: FileManager = .default) -> Data? {
        let target = url(fileManager: fileManager)
        if let data = try? Data(contentsOf: target), data.count == 32 {
            return data
        }
        do {
            try fileManager.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            var bytes = Data(count: 32)
            let status = bytes.withUnsafeMutableBytes { raw -> Int32 in
                guard let p = raw.baseAddress else { return -1 }
                return SecRandomCopyBytes(kSecRandomDefault, 32, p)
            }
            guard status == errSecSuccess else { return nil }
            try bytes.write(to: target, options: [.atomic])
            try fileManager.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: target.path)
            return bytes
        } catch { return nil }
    }

    /// 16-hex stable pseudonymous board key; never the full ECID.
    static func boardPseudonym(ecidCanonicalHex: String,
                               salt: Data) -> String? {
        guard ecidCanonicalHex.count == 16,
              let ecid = Data(hex: ecidCanonicalHex) else { return nil }
        var data = salt
        data.append(ecid)
        let digest = SHA256.hash(data: data)
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

private extension Data {
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        self = data
    }
}
