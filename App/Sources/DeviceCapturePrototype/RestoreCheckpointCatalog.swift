import Foundation

enum RestoreCheckpointCatalogError: Error, Equatable, Sendable {
    case emptyMap
    case invalidMap
}

/// R9B：检查点参考名映射（静态展示字典，绝不作为恢复证据或成功来源）。
///
/// 已知固件检查点 ID → 中文参考模块名；未知 ID 回退到原始英文检查点名。
/// JSON 文件与代码分离，测试可用内联 `Data` 构造，不依赖 Package.swift
/// 资源声明（Lead 负责把 `restore-checkpoint-map.json` 加入资源）。
struct RestoreCheckpointCatalog: Equatable, Sendable {
    static let resourceName = "restore-checkpoint-map"

    struct Entry: Equatable, Sendable {
        let id: String
        let name: String
        let kind: String
        let englishReferenceName: String?
        let chineseReferenceName: String?

        var isParentContainer: Bool { kind == "container" }
        var isFirmware: Bool { kind == "firmware" }
    }

    private struct MapFile: Decodable {
        let schemaVersion: Int?
        let checkpoints: [MapEntry]?
        let parentContainers: [MapParent]?
    }

    private struct MapEntry: Decodable {
        let id: String?
        let name: String?
        let kind: String?
        let englishReferenceName: String?
        let chineseReferenceName: String?
    }

    private struct MapParent: Decodable {
        let id: String?
        let name: String?
    }

    let schemaVersion: Int
    private let entriesByID: [String: Entry]
    private let entriesByName: [String: Entry]
    private let parentIDs: Set<String>
    private let parentNames: Set<String>

    init(data: Data) throws {
        let file: MapFile
        do {
            file = try JSONDecoder().decode(MapFile.self, from: data)
        } catch {
            throw RestoreCheckpointCatalogError.invalidMap
        }

        var entries: [Entry] = []
        var byID: [String: Entry] = [:]
        var byName: [String: Entry] = [:]
        for raw in file.checkpoints ?? [] {
            let normalizedID = raw.id.map(Self.normalizedID) ?? ""
            let name = raw.name?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !normalizedID.isEmpty || !name.isEmpty else { continue }
            let kind = (raw.kind ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let entry = Entry(
                id: normalizedID,
                name: name,
                kind: kind,
                englishReferenceName: raw.englishReferenceName,
                chineseReferenceName: raw.chineseReferenceName)
            entries.append(entry)
            if !normalizedID.isEmpty {
                byID[normalizedID] = entry
            }
            if !name.isEmpty {
                byName[Self.normalizedKey(name)] = entry
            }
        }
        guard !entries.isEmpty else {
            throw RestoreCheckpointCatalogError.emptyMap
        }

        var parentIDSet = Set<String>()
        var parentNameSet = Set<String>()
        for parent in file.parentContainers ?? [] {
            if let id = parent.id {
                let normalized = Self.normalizedID(id)
                if !normalized.isEmpty { parentIDSet.insert(normalized) }
            }
            if let name = parent.name {
                let key = Self.normalizedKey(name)
                if !key.isEmpty { parentNameSet.insert(key) }
            }
        }
        for entry in entries where entry.isParentContainer {
            if !entry.id.isEmpty { parentIDSet.insert(entry.id) }
            let key = Self.normalizedKey(entry.name)
            if !key.isEmpty { parentNameSet.insert(key) }
        }

        self.init(
            schemaVersion: file.schemaVersion ?? 1,
            entries: entries,
            parentIDs: parentIDSet,
            parentNames: parentNameSet)
    }

    private init(
        schemaVersion: Int,
        entries: [Entry],
        parentIDs: Set<String>,
        parentNames: Set<String>
    ) {
        self.schemaVersion = schemaVersion
        var byID: [String: Entry] = [:]
        var byName: [String: Entry] = [:]
        for entry in entries {
            if !entry.id.isEmpty { byID[entry.id] = entry }
            let key = Self.normalizedKey(entry.name)
            if !key.isEmpty { byName[key] = entry }
        }
        self.entriesByID = byID
        self.entriesByName = byName
        self.parentIDs = parentIDs
        self.parentNames = parentNames
    }

    /// 内置兜底：资源缺失（Package.swift 尚未加入 JSON）时仍可工作。
    static let fallback: RestoreCheckpointCatalog = {
        let entries: [Entry] = [
            Entry(
                id: "0x1308",
                name: "update_madea",
                kind: "firmware",
                englishReferenceName: "HDMI conversion firmware",
                chineseReferenceName: "HDMI 转换固件"),
            Entry(
                id: "0x60E",
                name: "update_nand",
                kind: "firmware",
                englishReferenceName: "NAND firmware",
                chineseReferenceName: "NAND 固件"),
            Entry(
                id: "0x609",
                name: "update_sep",
                kind: "firmware",
                englishReferenceName: "SEP firmware",
                chineseReferenceName: "SEP 固件"),
            Entry(
                id: "0x0635",
                name: "update_device_firmware",
                kind: "container",
                englishReferenceName: "device firmware container",
                chineseReferenceName: "设备固件容器"),
            Entry(
                id: "0x067B",
                name: "perform_restore_installing",
                kind: "container",
                englishReferenceName: "restore installation container",
                chineseReferenceName: "系统安装容器"),
        ]
        return RestoreCheckpointCatalog(
            schemaVersion: 1,
            entries: entries,
            parentIDs: ["0x0635", "0x067B"],
            parentNames: [
                "update_device_firmware",
                "perform_restore_installing",
            ])
    }()

    /// 生产加载：依次尝试目标资源 bundle 与主 bundle，失败回退内置字典。
    /// 仅在资源已被 Lead 加入 Package.swift 后命中；测试不依赖此路径。
    static func bundled() -> RestoreCheckpointCatalog {
        var seen = Set<String>()
        for bundle in [Bundle.module, Bundle.main] {
            guard seen.insert(bundle.bundlePath).inserted else { continue }
            if let catalog = load(from: bundle) { return catalog }
        }
        return .fallback
    }

    static func load(from bundle: Bundle) -> RestoreCheckpointCatalog? {
        guard let url = bundle.url(
                forResource: resourceName,
                withExtension: "json"),
            let data = try? Data(contentsOf: url),
            let catalog = try? RestoreCheckpointCatalog(data: data) else {
            return nil
        }
        return catalog
    }

    func entry(id: String? = nil, name: String? = nil) -> Entry? {
        if let id, !id.isEmpty, let found = entriesByID[Self.normalizedID(id)] {
            return found
        }
        if let name, !name.isEmpty {
            let key = Self.normalizedKey(name)
            if let found = entriesByName[key] { return found }
        }
        return nil
    }

    /// 中文参考模块名；未知检查点回退到原始英文检查点名。
    func referenceName(id: String?, name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let chinese = entry(id: id, name: trimmed)?.chineseReferenceName,
           !chinese.isEmpty {
            return chinese
        }
        if !trimmed.isEmpty { return trimmed }
        return id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// 已知英文参考名；未知回退 nil（调用方保留原始名称）。
    func englishReferenceName(id: String?, name: String?) -> String? {
        entry(id: id, name: name)?.englishReferenceName
    }

    func isParentContainer(id: String?, name: String?) -> Bool {
        if let id, !id.isEmpty,
           parentIDs.contains(Self.normalizedID(id)) {
            return true
        }
        if let name, !name.isEmpty,
           parentNames.contains(Self.normalizedKey(name)) {
            return true
        }
        return entry(id: id, name: name)?.isParentContainer ?? false
    }

    func isFirmware(id: String?, name: String?) -> Bool {
        entry(id: id, name: name)?.isFirmware ?? false
    }

    /// 检查点 ID 规范化：`0x060e` / `0X60E` / `60E` 统一为 `0x60E`。
    static func normalizedID(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var hex = trimmed
        if hex.lowercased().hasPrefix("0x") {
            hex = String(hex.dropFirst(2))
        }
        hex = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hex.isEmpty, let value = UInt64(hex, radix: 16) else {
            return trimmed.lowercased()
        }
        return "0x" + String(value, radix: 16, uppercase: true)
    }

    private static func normalizedKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
