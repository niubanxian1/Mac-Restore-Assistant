import Foundation
import CryptoKit

/// IPSW 采样内容摘要：文件头 / 中间 / 尾部各 1 MiB 的 SHA-256（R5.1 起为三段）。
///
/// 与 Objective-C helper 的 `sampledDigestOfFile()` 逐字节一致，用于在**不**读完整
/// 19.8 GB 文件的前提下，检出"大小相同但内容被替换"的固件（P0-4）。
enum IPSWSampleDigest {
    static let chunkBytes = 1 << 20

    static func digest(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        var hasher = SHA256()
        let chunk = UInt64(chunkBytes)
        let tailOffset = size > chunk ? size - chunk : 0
        let middleOffset = size > chunk ? (size - chunk) / 2 : 0
        // 顺序固定：头 → 中 → 尾，与 Objective-C `sampledDigestOfFile` 完全一致。
        for offset in [UInt64(0), middleOffset, tailOffset] {
            guard (try? handle.seek(toOffset: offset)) != nil else { return nil }
            let optional: Data? = try? handle.read(upToCount: chunkBytes)
            guard let data = optional, !data.isEmpty else { return nil }
            hasher.update(data: data)
        }

        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
