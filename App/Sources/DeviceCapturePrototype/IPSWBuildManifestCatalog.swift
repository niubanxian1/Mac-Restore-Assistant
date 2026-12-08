import Foundation

/// Display-only Layer 2: derive `(CPID, BDID)` identities from the
/// BuildManifest of a local IPSW. It reuses `IPSWMetadataReader`'s bounded
/// single-member reader (32 MiB, 8 s, stat-before/after) and never expands the
/// archive. Results are cached by BuildManifest content identity.
struct IPSWBuildManifestRecord: Equatable, Hashable, Sendable {
    let cpid: UInt32
    let bdid: UInt32
    let deviceClass: String
}

enum IPSWBuildManifestCatalog {
    struct CacheKey: Hashable, Sendable {
        let sizeBytes: UInt64
        let manifestSHA256: String
    }

    private static let lock = NSLock()
    private static var cache: [CacheKey: [IPSWBuildManifestRecord]] = [:]

    static func resetForTesting() {
        lock.lock()
        cache = [:]
        lock.unlock()
    }

    /// Background entry point. No target/T2 decision is made here; callers
    /// must skip T2 online paths.
    static func resolve(url: URL) async -> [IPSWBuildManifestRecord] {
        await Task.detached(priority: .utility) {
            (try? read(url: url)) ?? []
        }.value
    }

    static func read(url: URL) throws -> [IPSWBuildManifestRecord] {
        guard let data = try IPSWMetadataReader.readBuildManifestData(url: url),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data, options: [], format: nil),
              let manifest = plist as? [String: Any] else {
            return []
        }
        let digest = IPSWMetadataReader.sha256Hex(data)
        let size = (try? FileManager.default.attributesOfItem(
            atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
        let key = CacheKey(sizeBytes: size, manifestSHA256: digest)
        lock.lock()
        if let cached = cache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let records = parse(manifest)
        lock.lock()
        cache[key] = records
        lock.unlock()
        return records
    }

    static func parse(_ manifest: [String: Any]) -> [IPSWBuildManifestRecord] {
        guard let rows = manifest["BuildIdentities"] as? [[String: Any]] else {
            return []
        }
        var seen = Set<String>()
        var result: [IPSWBuildManifestRecord] = []
        for row in rows {
            let info = row["Info"] as? [String: Any] ?? [:]
            guard let chip = integer(row["ApChipID"] ?? info["ApChipID"]),
                  let board = integer(row["ApBoardID"] ?? info["ApBoardID"]),
                  let pair = MacDeviceCatalog.pair(cpid: chip, bdid: board) else {
                continue
            }
            let deviceClass = (info["DeviceClass"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let key = "\(pair.0):\(pair.1):\(deviceClass)"
            guard seen.insert(key).inserted else { continue }
            result.append(IPSWBuildManifestRecord(
                cpid: pair.0, bdid: pair.1, deviceClass: deviceClass))
        }
        return result.sorted {
            $0.cpid == $1.cpid ? $0.bdid < $1.bdid : $0.cpid < $1.cpid
        }
    }

    private static func integer(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("0x") {
            return Int(trimmed.dropFirst(2), radix: 16)
        }
        return Int(trimmed, radix: 10)
    }
}
