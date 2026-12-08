import Foundation

/// Immutable, display-only hardware catalog. It never selects or binds a target.
struct MacDeviceCatalogRecord: Codable, Equatable, Hashable, Sendable {
    enum RestoreType: String, Codable, Sendable {
        case bridgeOSOnline = "bridgeos_online"
        case universalMacIPSW = "universal_mac_ipsw"
    }

    let cpid: UInt32
    let bdid: UInt32
    let identifier: String
    let aNumbers: [String]
    let displayName: String
    let chipFamily: String
    let formFactor: String
    let restoreType: RestoreType
    let dfuPortHint: String
    let source: String
    let verification: String
}

enum MacDeviceCatalogLookup: Equatable, Sendable {
    case exact(MacDeviceCatalogRecord)
    case unrecordedT2(cpid: UInt32, bdid: UInt32)
    case unrecordedAppleSilicon(cpid: UInt32, bdid: UInt32)
    case unavailable

    var record: MacDeviceCatalogRecord? {
        if case .exact(let record) = self { return record }
        return nil
    }
}

struct MacDeviceCatalog: Equatable, Sendable {
    enum LoadError: Error, Equatable {
        case missing
        case invalid(String)
        case duplicate(cpid: UInt32, bdid: UInt32)
    }

    struct File: Codable, Sendable {
        let schemaVersion: Int
        let generatedFrom: [String]
        let sourceNote: String
        let recordCount: Int
        let adpPolicy: String
        let records: [MacDeviceCatalogRecord]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case generatedFrom = "generated_from"
            case sourceNote = "source_note"
            case recordCount = "record_count"
            case adpPolicy = "adp_policy"
            case records
        }
    }

    let records: [MacDeviceCatalogRecord]
    private let byChip: [ChipKey: MacDeviceCatalogRecord]

    private struct ChipKey: Hashable, Sendable {
        let cpid: UInt32
        let bdid: UInt32
    }

    static let builtIn: MacDeviceCatalog = {
        (try? loadBuiltIn()) ?? MacDeviceCatalog(records: [], loadError: "catalog unavailable")
    }()

    private let loadError: String?

    init(records: [MacDeviceCatalogRecord], loadError: String? = nil) {
        self.records = records
        var index: [ChipKey: MacDeviceCatalogRecord] = [:]
        for record in records {
            index[ChipKey(cpid: record.cpid, bdid: record.bdid)] = record
        }
        self.byChip = index
        self.loadError = loadError
    }

    static func normalize(_ value: Int?) -> UInt32? {
        guard let value, value >= 0 else { return nil }
        return UInt32(clamping: value)
    }

    static func pair(cpid: Int?, bdid: Int?) -> (UInt32, UInt32)? {
        guard let cpid = normalize(cpid), let bdid = normalize(bdid) else {
            return nil
        }
        return (cpid, bdid)
    }

    func record(cpid: Int?, bdid: Int?) -> MacDeviceCatalogRecord? {
        guard let pair = Self.pair(cpid: cpid, bdid: bdid) else { return nil }
        return byChip[ChipKey(cpid: pair.0, bdid: pair.1)]
    }

    func lookup(cpid: Int?, bdid: Int?) -> MacDeviceCatalogLookup {
        guard let pair = Self.pair(cpid: cpid, bdid: bdid) else {
            return .unavailable
        }
        if let record = byChip[ChipKey(cpid: pair.0, bdid: pair.1)] {
            return .exact(record)
        }
        if pair.0 == 0x8012 {
            return .unrecordedT2(cpid: pair.0, bdid: pair.1)
        }
        return .unrecordedAppleSilicon(cpid: pair.0, bdid: pair.1)
    }

    var t2Records: [MacDeviceCatalogRecord] {
        records.filter { $0.restoreType == .bridgeOSOnline }
    }

    var appleSiliconRecords: [MacDeviceCatalogRecord] {
        records.filter { $0.restoreType == .universalMacIPSW }
    }

    var duplicatePairs: [(cpid: UInt32, bdid: UInt32)] {
        let keys = records.map { ChipKey(cpid: $0.cpid, bdid: $0.bdid) }
        let counts = Dictionary(grouping: keys, by: { $0 }).filter { $0.value.count > 1 }
        return counts.keys.map { ($0.cpid, $0.bdid) }.sorted {
            $0.cpid == $1.cpid ? $0.bdid < $1.bdid : $0.cpid < $1.cpid
        }
    }

    var problem: String? { loadError }

    private static func loadBuiltIn() throws -> MacDeviceCatalog {
        let bundles = [Bundle.main, Bundle.module]
        guard let url = bundles.compactMap({
            $0.url(forResource: "mac-device-catalog", withExtension: "json")
        }).first else {
            throw LoadError.missing
        }
        let data = try Data(contentsOf: url)
        let file = try JSONDecoder().decode(File.self, from: data)
        guard file.schemaVersion == 1, file.recordCount == file.records.count else {
            throw LoadError.invalid("schema/count mismatch")
        }
        var seen = Set<ChipKey>()
        for record in file.records {
            let key = ChipKey(cpid: record.cpid, bdid: record.bdid)
            guard seen.insert(key).inserted else {
                throw LoadError.duplicate(cpid: record.cpid, bdid: record.bdid)
            }
        }
        return MacDeviceCatalog(records: file.records)
    }
}
