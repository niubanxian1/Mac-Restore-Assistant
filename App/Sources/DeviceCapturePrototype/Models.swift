import Foundation
import Combine
import RestoreLogEngine
import MRAHelperProtocol
import AppKit
import Darwin

// MARK: - Calibration data (editable, JSON, no database)

struct ModelCalibrationEntry: Codable, Identifiable, Hashable {
    var id = UUID()
    var model: String
    var layout: String
    var physicalPort: String
    var rid: String
}

// MARK: - R11.32A A2-2：带版本的增量校准 Schema

/// 校准 Schema 版本。
///
/// - `1`：R11.31.x 及更早的隐式格式（没有 `schemaVersion` 字段）。
/// - `2`：R11.32A 增量字段（`zone` / `order` / `busCapability` /
///   `stableSlotID` / `rootFingerprint` / `origin`）与未识别扩展数据保留。
///
/// 读取规则（合同 A2-2）：
/// - 「首次无文件」→ 生成默认行并允许首次落盘；
/// - 「已存在但损坏」→ 保留原文件，**绝不**用默认模板回写；
/// - 「未来版本」→ 保留原文件，只读，**绝不**降级覆盖。
enum CalibrationSchema {
    static let currentVersion = 2
    /// 旧文件没有版本字段时按 1 读取，绝不当作损坏。
    static let legacyUnversionedVersion = 1

    static func isFuture(_ version: Int) -> Bool { version > currentVersion }

    static func isSupported(_ version: Int) -> Bool {
        version >= legacyUnversionedVersion && version <= currentVersion
    }
}

/// 端口朝向/分区。旧文件只有 `side`（左侧/右侧/…），读取时按 `side` 推导，
/// 写入时保留 `side` 原值并补 `zone`。
enum PortZone: String, Codable, Hashable, CaseIterable {
    case left
    case right
    case front
    case back
    case top
    case custom

    /// 从旧 `side` 值推导。无法识别时返回 `.custom`，绝不猜测左右。
    static func from(side: String) -> PortZone {
        switch side.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "左侧", "左", "LEFT", "left": return .left
        case "右侧", "右", "RIGHT", "right": return .right
        case "正面", "前", "FRONT", "front": return .front
        case "背面", "后", "REAR", "rear", "back": return .back
        case "顶部", "TOP", "top": return .top
        default: return .custom
        }
    }

    /// 写回旧 `BuiltInSlot.face` 的兼容值。
    var face: String {
        switch self {
        case .left: return "LEFT"
        case .right: return "RIGHT"
        case .front: return "FRONT"
        case .back: return "REAR"
        case .top: return "TOP"
        case .custom: return ""
        }
    }

    var displayText: String {
        switch self {
        case .left: return "左侧"
        case .right: return "右侧"
        case .front: return "正面"
        case .back: return "背面"
        case .top: return "顶部"
        case .custom: return "自定义"
        }
    }
}

/// 端口槽位的总线能力。`unknown` 是「未读到」，绝不等于不支持。
enum PortBusCapability: String, Codable, Hashable, CaseIterable {
    case unknown
    case cc
    case usb2
    case usb3
    case thunderbolt

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = PortBusCapability(rawValue: raw) ?? .unknown
    }

    var displayText: String {
        switch self {
        case .unknown: return "未知"
        case .cc: return "CC 连接检测"
        case .usb2: return "USB2"
        case .usb3: return "USB3"
        case .thunderbolt: return "雷雳"
        }
    }
}

/// 端口绑定来源（合同 A2-1）。三种来源必须显式区分：
///
/// - `syntheticDefault`：`defaultPorts(for: nil)` 生成的合成默认行；
///   **严禁参与任何控制解析**（含 legacy RID 命中与启动选择分支）。
/// - `builtInVerified`：内置已验证行（内置布局里有稳定 PortNumber + RID 的槽位，
///   或由内置布局同步/迁移得到的行）。
/// - `userPersisted`：用户持久化绑定（旧文件里的用户行、本机校准、导入/套用
///   布局同步出来的行，以及用户显式绑定 location 后的行）。
enum PortBindingOrigin: String, Codable, Hashable, CaseIterable {
    case syntheticDefault
    case builtInVerified
    case userPersisted

    var displayText: String {
        switch self {
        case .syntheticDefault: return "合成默认行"
        case .builtInVerified: return "内置已验证"
        case .userPersisted: return "用户持久化绑定"
        }
    }

    /// 只有非合成默认行才允许进入控制解析。
    var isControlEligible: Bool { self != .syntheticDefault }
}

/// 校准根指纹：版本 + 宿主型号 + 稳定内置根路径。
///
/// 运行期 controller registry ID（`ioreg` 的 `id 0x...`，每次开机重新分配）
/// **绝不**写入本指纹，只做本次启动的运行期关联。
struct CalibrationRootFingerprint: Codable, Hashable {
    var schemaVersion: Int
    var hostModel: String
    /// 稳定内置根路径（例如 `builtin/<内置布局来源>`、`user/<稳定槽位 ID>`）。
    var stableRootPath: String

    init(schemaVersion: Int = CalibrationSchema.currentVersion,
         hostModel: String,
         stableRootPath: String) {
        self.schemaVersion = schemaVersion
        self.hostModel = hostModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.stableRootPath = stableRootPath
    }

    static func make(hostModel: String, stableRootPath: String) -> CalibrationRootFingerprint {
        CalibrationRootFingerprint(hostModel: hostModel, stableRootPath: stableRootPath)
    }

    var text: String { "v\(schemaVersion)|\(hostModel)|\(stableRootPath)" }
}

/// 未识别扩展数据的通用 JSON 值：读取时原样保留，写回时原样输出。
/// 只用于「本版本不认识但必须不丢」的字段，不参与任何业务判定。
enum CalibrationJSONValue: Codable, Hashable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([CalibrationJSONValue])
    case object([String: CalibrationJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
            return
        }
        if let value = try? container.decode(Int.self) {
            self = .int(value)
            return
        }
        if let value = try? container.decode(Double.self) {
            self = .double(value)
            return
        }
        if let value = try? container.decode(String.self) {
            self = .string(value)
            return
        }
        if let value = try? container.decode([CalibrationJSONValue].self) {
            self = .array(value)
            return
        }
        if let value = try? container.decode([String: CalibrationJSONValue].self) {
            self = .object(value)
            return
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "unsupported calibration extension value")
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

/// 通用 CodingKey，用于「已知字段 + 未识别扩展数据」的读写。
fileprivate struct CalibrationCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

fileprivate extension KeyedDecodingContainer where Key == CalibrationCodingKey {
    func value<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try decode(type, forKey: CalibrationCodingKey(stringValue: name)!)
    }

    func optional<T: Decodable>(_ type: T.Type, _ name: String) throws -> T? {
        try decodeIfPresent(type, forKey: CalibrationCodingKey(stringValue: name)!)
    }
}

struct PortCalibrationEntry: Codable, Identifiable, Hashable {
    var id = UUID()
    var physicalPort: String
    var location: String
    var label: String
    var rid: String
    var side: String
    // Optional exact host binding. A PortNumber alone is not a key across
    // AppleHPM controllers, so the controller is retained when known.
    var controller: String?
    var portNumber: Int?
    /// Disabled rows stay persisted for re-enabling but are excluded from the
    /// physical-port list and control-target selection.
    var isEnabled: Bool
    /// R11.32A A2-2 增量 Schema（全部可选，旧文件无这些字段也能读）。
    var zone: PortZone? = nil
    var order: Int? = nil
    var busCapability: PortBusCapability? = nil
    /// 稳定槽位 ID：不依赖运行期 controller registry ID 的槽位标识。
    var stableSlotID: String? = nil
    /// 版本 + 宿主型号 + 稳定内置根路径；运行期 controller ID 绝不进入。
    var rootFingerprint: CalibrationRootFingerprint? = nil
    /// 绑定来源（A2-1）。`nil` 仅在旧文件里出现，加载时按规则推导。
    var origin: PortBindingOrigin? = nil
    /// 未识别扩展数据：读取保留，写回原样输出。
    var extensionData: [String: CalibrationJSONValue] = [:]

    init(id: UUID = UUID(), physicalPort: String, location: String, label: String,
         rid: String, side: String, controller: String? = nil, portNumber: Int? = nil,
         isEnabled: Bool = true,
         zone: PortZone? = nil, order: Int? = nil,
         busCapability: PortBusCapability? = nil,
         stableSlotID: String? = nil,
         rootFingerprint: CalibrationRootFingerprint? = nil,
         origin: PortBindingOrigin? = nil,
         extensionData: [String: CalibrationJSONValue] = [:]) {
        self.id = id
        self.physicalPort = physicalPort
        self.location = location
        self.label = label
        self.rid = rid
        self.side = side
        self.controller = controller
        self.portNumber = portNumber
        self.isEnabled = isEnabled
        self.zone = zone
        self.order = order
        self.busCapability = busCapability
        self.stableSlotID = stableSlotID
        self.rootFingerprint = rootFingerprint
        self.origin = origin
        self.extensionData = extensionData
    }

    /// R11.32A2（Fix 4.2）：内置槽位缺 USB location 的显式状态。
    /// 这是「未实测确认」的事实，不是空字符串可忽略的默认值。
    var hasMissingLocation: Bool {
        location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 本版本认识的持久化字段（其余字段进入 `extensionData` 原样保留）。
    static let persistedFieldNames: Set<String> = [
        "id", "physicalPort", "location", "label", "rid", "side",
        "controller", "portNumber", "isEnabled",
        "zone", "order", "busCapability", "stableSlotID",
        "rootFingerprint", "origin",
    ]

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CalibrationCodingKey.self)
        id = try container.optional(UUID.self, "id") ?? UUID()
        physicalPort = try container.value(String.self, "physicalPort")
        location = try container.optional(String.self, "location") ?? ""
        label = try container.optional(String.self, "label") ?? physicalPort
        rid = try container.optional(String.self, "rid") ?? ""
        side = try container.optional(String.self, "side") ?? ""
        controller = try container.optional(String.self, "controller")
        portNumber = try container.optional(Int.self, "portNumber")
        isEnabled = try container.optional(Bool.self, "isEnabled") ?? true
        zone = try container.optional(PortZone.self, "zone")
        order = try container.optional(Int.self, "order")
        busCapability = try container.optional(PortBusCapability.self, "busCapability")
        stableSlotID = try container.optional(String.self, "stableSlotID")
        rootFingerprint = try container.optional(CalibrationRootFingerprint.self, "rootFingerprint")
        origin = try container.optional(PortBindingOrigin.self, "origin")
        var extras: [String: CalibrationJSONValue] = [:]
        for key in container.allKeys
        where !Self.persistedFieldNames.contains(key.stringValue) {
            if let value = try? container.decode(CalibrationJSONValue.self, forKey: key) {
                extras[key.stringValue] = value
            }
        }
        extensionData = extras
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CalibrationCodingKey.self)
        func key(_ name: String) -> CalibrationCodingKey {
            CalibrationCodingKey(stringValue: name)!
        }
        try container.encode(id, forKey: key("id"))
        try container.encode(physicalPort, forKey: key("physicalPort"))
        try container.encode(location, forKey: key("location"))
        try container.encode(label, forKey: key("label"))
        try container.encode(rid, forKey: key("rid"))
        try container.encode(side, forKey: key("side"))
        try container.encodeIfPresent(controller, forKey: key("controller"))
        try container.encodeIfPresent(portNumber, forKey: key("portNumber"))
        try container.encode(isEnabled, forKey: key("isEnabled"))
        try container.encodeIfPresent(zone, forKey: key("zone"))
        try container.encodeIfPresent(order, forKey: key("order"))
        try container.encodeIfPresent(busCapability, forKey: key("busCapability"))
        try container.encodeIfPresent(stableSlotID, forKey: key("stableSlotID"))
        try container.encodeIfPresent(rootFingerprint, forKey: key("rootFingerprint"))
        try container.encodeIfPresent(origin, forKey: key("origin"))
        for name in extensionData.keys.sorted()
        where !Self.persistedFieldNames.contains(name) {
            try container.encode(extensionData[name], forKey: key(name))
        }
    }

    /// 旧 `side` 推导的分区；`zone` 一旦写入即以其为准。
    var resolvedZone: PortZone { zone ?? PortZone.from(side: side) }

    /// 稳定槽位 ID（不依赖运行期 controller registry ID）。
    var resolvedStableSlotID: String {
        if let stableSlotID {
            let trimmed = stableSlotID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        let slot = physicalPort.trimmingCharacters(in: .whitespacesAndNewlines)
        if !slot.isEmpty { return "slot/\(slot)" }
        return "row/\(id.uuidString)"
    }

    /// 校准根指纹。运行期 controller ID 绝不进入。
    func resolvedRootFingerprint(
        hostModel: String,
        builtInLayout: BuiltInLayout?,
        origin: PortBindingOrigin
    ) -> CalibrationRootFingerprint {
        if let rootFingerprint { return rootFingerprint }
        let host = hostModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let stableRootPath: String
        switch origin {
        case .builtInVerified:
            let source = builtInLayout?.sourceFile
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            stableRootPath = source.isEmpty ? "builtin/\(host)" : "builtin/\(source)"
        case .syntheticDefault:
            stableRootPath = "synthetic/\(host)"
        case .userPersisted:
            stableRootPath = "user/\(resolvedStableSlotID)"
        }
        return CalibrationRootFingerprint(hostModel: host, stableRootPath: stableRootPath)
    }

    /// 总线能力：未读到一律 `unknown`，绝不从槽位名/侧面猜测。
    var resolvedBusCapability: PortBusCapability { busCapability ?? .unknown }
}

struct CalibrationDocument: Codable {
    var models: [ModelCalibrationEntry]
    var ports: [PortCalibrationEntry]
    var selectedPort: String
    /// R11.32A A2-2：Schema 版本。旧文件缺省按 v1 读取。
    var schemaVersion: Int = CalibrationSchema.currentVersion
    /// 版本 + 宿主型号 + 稳定内置根路径（不含运行期 controller ID）。
    var rootFingerprint: CalibrationRootFingerprint? = nil
    /// 未识别扩展数据：读取保留，写回原样输出。
    var extensionData: [String: CalibrationJSONValue] = [:]

    init(models: [ModelCalibrationEntry],
         ports: [PortCalibrationEntry],
         selectedPort: String,
         schemaVersion: Int = CalibrationSchema.currentVersion,
         rootFingerprint: CalibrationRootFingerprint? = nil,
         extensionData: [String: CalibrationJSONValue] = [:]) {
        self.models = models
        self.ports = ports
        self.selectedPort = selectedPort
        self.schemaVersion = schemaVersion
        self.rootFingerprint = rootFingerprint
        self.extensionData = extensionData
    }

    static let persistedFieldNames: Set<String> = [
        "models", "ports", "selectedPort", "schemaVersion", "rootFingerprint",
    ]

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CalibrationCodingKey.self)
        models = try container.optional([ModelCalibrationEntry].self, "models") ?? []
        ports = try container.optional([PortCalibrationEntry].self, "ports") ?? []
        selectedPort = try container.optional(String.self, "selectedPort") ?? ""
        schemaVersion = try container.optional(Int.self, "schemaVersion")
            ?? CalibrationSchema.legacyUnversionedVersion
        rootFingerprint = try container.optional(
            CalibrationRootFingerprint.self, "rootFingerprint")
        var extras: [String: CalibrationJSONValue] = [:]
        for key in container.allKeys
        where !Self.persistedFieldNames.contains(key.stringValue) {
            if let value = try? container.decode(CalibrationJSONValue.self, forKey: key) {
                extras[key.stringValue] = value
            }
        }
        extensionData = extras
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CalibrationCodingKey.self)
        func key(_ name: String) -> CalibrationCodingKey {
            CalibrationCodingKey(stringValue: name)!
        }
        try container.encode(models, forKey: key("models"))
        try container.encode(ports, forKey: key("ports"))
        try container.encode(selectedPort, forKey: key("selectedPort"))
        try container.encode(schemaVersion, forKey: key("schemaVersion"))
        try container.encodeIfPresent(rootFingerprint, forKey: key("rootFingerprint"))
        for name in extensionData.keys.sorted()
        where !Self.persistedFieldNames.contains(name) {
            try container.encode(extensionData[name], forKey: key(name))
        }
    }

    static let initial = CalibrationDocument(
        models: [
            .init(model: "Mac14,2", layout: "LEFT_DUAL_DATA", physicalPort: "left2", rid: "1"),
            .init(model: "Mac14,2", layout: "LEFT_DUAL_DATA", physicalPort: "left1", rid: "0"),
            .init(model: "MacBookAir10,1", layout: "LEFT_DUAL_DATA", physicalPort: "left2", rid: "0"),
            .init(model: "MacBookAir10,1", layout: "LEFT_DUAL_DATA", physicalPort: "left1", rid: "1"),
        ],
        ports: [
            // R11.23: built-in defaults align USB locations by physical side:
            // left upper 001, left lower 011, right 021. Only used when no
            // user-saved calibration exists; saved rows are never rewritten.
            .init(physicalPort: "left2", location: "01100000", label: "左侧下方", rid: "1", side: "左侧"),
            .init(physicalPort: "left1", location: "00100000", label: "左侧上方", rid: "0", side: "左侧"),
            .init(physicalPort: "right1", location: "02100000", label: "右侧", rid: "2", side: "右侧"),
        ],
        selectedPort: "left2"
    )
}

/// 校准文件的读取结论（合同 A2-2：严格区分「首次无文件」「已存在但损坏」
/// 「未来版本」）。后两者必须保留原文件，严禁以默认模板回写。
enum CalibrationFileLoadState: Equatable {
    case noFile
    case loaded(version: Int)
    case corrupt(reason: String)
    case futureVersion(found: Int, supported: Int)

    /// 是否禁止一切落盘（损坏 / 未来版本）。
    var isPersistenceBlocked: Bool {
        switch self {
        case .corrupt, .futureVersion: return true
        case .noFile, .loaded: return false
        }
    }

    var blockedReason: String? {
        switch self {
        case .noFile, .loaded:
            return nil
        case .corrupt(let reason):
            return "校准文件已存在但损坏、无法解析（\(reason)）"
        case .futureVersion(let found, let supported):
            return "校准文件版本过新（文件 v\(found)，本版本支持到 v\(supported)）"
        }
    }

    var displayText: String {
        switch self {
        case .noFile: return "尚无校准文件（首次启动）"
        case .loaded(let version): return "已读取校准文件（Schema v\(version)）"
        case .corrupt: return "校准文件损坏：原文件已保留，未写回默认模板"
        case .futureVersion(_, let supported):
            return "校准文件版本过新：只读保留，未降级覆盖（本版本 v\(supported)）"
        }
    }
}

/// 校准文件读取探测：先只看版本号，未来版本绝不尝试按当前 Schema 解析。
fileprivate struct CalibrationSchemaProbe: Decodable {
    let schemaVersion: Int?
}

/// 原子写盘失败原因。
enum CalibrationPersistenceError: LocalizedError, Equatable {
    case persistenceBlocked(String)
    case writeVerificationFailed
    case decodeVerificationFailed

    var errorDescription: String? {
        switch self {
        case .persistenceBlocked(let reason):
            return "保存已阻止：\(reason)；原文件保持不变，不会用默认模板覆盖。"
        case .writeVerificationFailed:
            return "写盘回读校验失败：临时文件内容与预期不一致，未提交。"
        case .decodeVerificationFailed:
            return "写盘回读校验失败：临时文件无法按当前 Schema 解析，未提交。"
        }
    }
}

/// 校准文件的原子提交点：
///
/// 1. 先写同目录临时文件；
/// 2. **回读临时文件字节**并校验完全一致；
/// 3. 再校验回读内容能被当前 Schema 解析；
/// 4. 两步都通过后才原子替换正式文件。
///
/// 任一步失败都不会触碰原文件，也不会点亮「精确校准绿灯」。
enum CalibrationAtomicFile {
    static func commit(
        _ data: Data,
        to url: URL,
        readBackVerifier: ((Data) -> Bool)? = nil,
        decodeVerifier: ((Data) throws -> Void)? = CalibrationAtomicFile.verifyCalibrationDocument
    ) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let temp = directory.appendingPathComponent(
            ".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        try data.write(to: temp, options: .atomic)
        let readBack = try Data(contentsOf: temp)
        guard readBack == data else {
            throw CalibrationPersistenceError.writeVerificationFailed
        }
        if let readBackVerifier, !readBackVerifier(readBack) {
            throw CalibrationPersistenceError.writeVerificationFailed
        }
        if let decodeVerifier {
            try decodeVerifier(readBack)
        }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: url)
        }
    }

    /// 默认的「回读内容可按当前 Schema 解析」校验。
    static func verifyCalibrationDocument(_ data: Data) throws {
        guard (try? JSONDecoder().decode(CalibrationDocument.self, from: data)) != nil else {
            throw CalibrationPersistenceError.decodeVerificationFailed
        }
    }
}

/// 校准行绑定来源推导（旧文件没有 `origin` 字段时使用）。
enum CalibrationOriginInference {
    /// 旧文件里的「未做真实控制口绑定」的旧笔记本默认模板行 → 合成默认行。
    /// 与 `CalibrationStore.isLegacyDefaultPortTemplate` 同一判定口径。
    static func isUntouchedLegacyTemplateRow(_ entry: PortCalibrationEntry) -> Bool {
        guard entry.controller == nil, entry.portNumber == nil else { return false }
        let legacyPorts: Set<String> = ["left1", "left2", "right1"]
        let legacySides: Set<String> = ["左侧", "右侧"]
        return entry.isEnabled
            && legacyPorts.contains(entry.physicalPort)
            && legacySides.contains(entry.side)
    }

    static func inferredOrigin(
        for entry: PortCalibrationEntry,
        builtInLayout: BuiltInLayout?
    ) -> PortBindingOrigin {
        if matchesBuiltInVerifiedSlot(entry, builtInLayout: builtInLayout) {
            return .builtInVerified
        }
        if isUntouchedLegacyTemplateRow(entry) {
            return .syntheticDefault
        }
        return .userPersisted
    }

    static func matchesBuiltInVerifiedSlot(
        _ entry: PortCalibrationEntry,
        builtInLayout: BuiltInLayout?
    ) -> Bool {
        guard let layout = builtInLayout else { return false }
        return layout.slots.contains { slot in
            guard slot.slot == entry.physicalPort,
                  let portNumber = slot.portNumber,
                  let rid = slot.rid else { return false }
            guard entry.portNumber == portNumber else { return false }
            guard let entryRID = Int(entry.rid.trimmingCharacters(
                in: .whitespacesAndNewlines)) else { return false }
            return entryRID == rid
        }
    }
}

/// Pure, UI-free rules for claiming an observed unassigned DFU/Recovery USB
/// location on an *existing* physical port row. The old prefill flow appended a
/// synthetic `dfu-<location>` row with an empty RID, which can never resolve to
/// a host port; binding now updates a real row and preserves its RID.
enum UnassignedDFULocationBinding {
    static let syntheticPortPrefix = "dfu-"

    static func normalizedLocation(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "0X", with: "")
            .uppercased()
    }

    static func isSyntheticPlaceholder(_ entry: PortCalibrationEntry) -> Bool {
        entry.physicalPort
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .hasPrefix(syntheticPortPrefix)
    }

    private static func hasUsableRID(_ entry: PortCalibrationEntry) -> Bool {
        Int(entry.rid.trimmingCharacters(in: .whitespacesAndNewlines)) != nil
    }

    /// Existing physical port rows that may receive an unassigned location.
    /// Synthetic placeholders, disabled rows and rows without a numeric RID are
    /// excluded: a binding must stay resolvable by location + RID. Results use
    /// the fixed bench order 左侧上方 → 左侧下方 → 右侧.
    static func candidates(in ports: [PortCalibrationEntry]) -> [PortCalibrationEntry] {
        ports
            .filter { entry in
                !isSyntheticPlaceholder(entry) && entry.isEnabled && hasUsableRID(entry)
            }
            .sorted { lhs, rhs in
                let left = (sideRank(lhs), labelRank(lhs), lhs.physicalPort)
                let right = (sideRank(rhs), labelRank(rhs), rhs.physicalPort)
                if left.0 != right.0 { return left.0 < right.0 }
                if left.1 != right.1 { return left.1 < right.1 }
                return left.2 < right.2
            }
    }

    private static func sideRank(_ entry: PortCalibrationEntry) -> Int {
        switch entry.side {
        case "左侧": return 0
        case "右侧": return 1
        case "背面": return 2
        default: return 3
        }
    }

    private static func labelRank(_ entry: PortCalibrationEntry) -> Int {
        switch entry.label {
        case "左侧上方": return 0
        case "左侧下方": return 1
        case "右侧": return 2
        // R11.31.4: Mac mini rear trio is physical 左 → 中 → 右, never
        // PortNumber order (R1=4 / R2=1 / R3=2).
        case "背面左": return 10
        case "背面中": return 11
        case "背面右": return 12
        default:
            switch entry.physicalPort {
            case "left1": return 0
            case "left2": return 1
            case "right1": return 2
            case "R1": return 10
            case "R2": return 11
            case "R3": return 12
            default: return 20
            }
        }
    }

    /// Binds `location` to the existing physical port row named `slot`, changing
    /// only that row's location. Returns false and leaves `ports` untouched when
    /// the slot is missing/ambiguous/disabled, has no usable RID, or when another
    /// physical row already claims the same location (the resolver must stay
    /// unique). A stale synthetic `dfu-<location>` placeholder for the same
    /// location is removed so binding never leaves a duplicate location row.
    @discardableResult
    static func bind(location: String,
                     toExistingPhysicalPort slot: String,
                     in ports: inout [PortCalibrationEntry]) -> Bool {
        let normalized = normalizedLocation(location)
        let targetSlot = slot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, !targetSlot.isEmpty else { return false }

        let matches = ports.indices.filter { index in
            ports[index].physicalPort
                .trimmingCharacters(in: .whitespacesAndNewlines) == targetSlot
                && !isSyntheticPlaceholder(ports[index])
        }
        // Duplicate slots fail closed instead of guessing one row.
        guard matches.count == 1, let targetIndex = matches.first else { return false }
        let target = ports[targetIndex]
        guard target.isEnabled, hasUsableRID(target) else { return false }

        // Never create two physical rows for the same location: the resolver
        // groups by location and would otherwise stay ambiguous.
        let claimedByOtherPhysicalRow = ports.indices.contains { index in
            guard index != targetIndex else { return false }
            return !isSyntheticPlaceholder(ports[index])
                && normalizedLocation(ports[index].location) == normalized
        }
        guard !claimedByOtherPhysicalRow else { return false }

        ports.removeAll { entry in
            isSyntheticPlaceholder(entry)
                && normalizedLocation(entry.location) == normalized
        }
        // Removal can shift indices; re-resolve the target row by stable id.
        guard let updatedIndex = ports.firstIndex(where: { $0.id == target.id }) else {
            return false
        }
        ports[updatedIndex].location = normalized
        // R11.32A A2-1：用户显式绑定 location 后，该行从合成默认行升格为
        // 用户持久化绑定；此后按旧兼容规则参与解析。
        if ports[updatedIndex].origin == nil
            || ports[updatedIndex].origin == .syntheticDefault {
            ports[updatedIndex].origin = .userPersisted
        }
        if ports[updatedIndex].stableSlotID == nil {
            ports[updatedIndex].stableSlotID = ports[updatedIndex].resolvedStableSlotID
        }
        return true
    }
}

@MainActor
final class CalibrationStore: ObservableObject {
    @Published var models: [ModelCalibrationEntry]
    @Published var ports: [PortCalibrationEntry]
    @Published var selectedPort: String
    @Published var saveMessage = ""
    @Published var loadError = ""
    /// A specific unassigned DFU target staged by the port banner for the
    /// calibration editor. Never persisted; cleared when the device disappears.
    @Published var pendingUnassignedDFUTarget: UnassignedDFUTarget?
    /// Layout actually in use after a tool save / pack import / applied layout.
    /// Independent of the exact verified builtin hit.
    @Published var adoptedOverlay: AdoptedCalibrationOverlay?
    /// 校准文件读取结论（A2-2）。损坏 / 未来版本会阻止一切落盘。
    @Published private(set) var fileLoadState: CalibrationFileLoadState = .noFile
    /// 最后一次落盘是否通过「临时文件 + 回读校验」原子提交。
    @Published private(set) var lastSaveVerified = false
    /// 测试注入：写盘回读校验钩子（生产 nil）。
    var saveVerificationOverride: ((Data) -> Bool)?
    /// 旧文件里本版本不认识的顶层扩展数据：保留并原样写回。
    private var calibrationExtensionData: [String: CalibrationJSONValue] = [:]

    private let url: URL
    let hostModel: String
    let builtInLayout: BuiltInLayout?
    let builtInLayouts: [String: BuiltInLayout]
    let sharedLayoutCandidates: [SharedCandidate]
    let builtInNotes: [String]
    let builtInSourceFile: String?
    let adoptedLayoutFileURL: URL
    let isPersistentStore: Bool

    convenience init() {
        self.init(startupFileURL: nil, layoutProvider: { BuiltInCalibration.load() })
    }

    /// Production/debug startup path with an injectable host-layout source and
    /// calibration file URL. The migration and first-launch defaults below are
    /// therefore testable without touching the real `~/Library` file.
    init(startupFileURL: URL?,
         layoutProvider: () -> BuiltInCalibration.Snapshot) {
        let loaded = layoutProvider()
        hostModel = loaded.host
        builtInLayout = loaded.database[loaded.host]
        builtInLayouts = loaded.database
        sharedLayoutCandidates = loaded.shared
        builtInNotes = loaded.notes
        builtInSourceFile = builtInLayout?.sourceFile
        if let startupFileURL {
            url = startupFileURL
            adoptedLayoutFileURL = startupFileURL.deletingLastPathComponent()
                .appendingPathComponent("adopted-layout.json")
        } else {
            url = AppSupportLocations.calibrationURL()
            adoptedLayoutFileURL = CalibrationToolLauncher.adoptedLayoutURL()
        }
        isPersistentStore = true
        adoptedOverlay = nil
        fileLoadState = .noFile
        var loadedDocument: CalibrationDocument?
        if let data = try? Data(contentsOf: url) {
            // A2-2：先只探测版本号。未来版本绝不按当前 Schema 降级解析，
            // 也绝不回写默认模板。
            let probedVersion = (try? JSONDecoder().decode(
                CalibrationSchemaProbe.self, from: data))?.schemaVersion
            if let probedVersion, CalibrationSchema.isFuture(probedVersion) {
                fileLoadState = .futureVersion(
                    found: probedVersion, supported: CalibrationSchema.currentVersion)
                loadError = "校准文件版本过新（文件 v\(probedVersion)，本版本支持到 v\(CalibrationSchema.currentVersion)）"
            } else {
                do {
                    let doc = try JSONDecoder().decode(CalibrationDocument.self, from: data)
                    loadedDocument = doc
                    fileLoadState = .loaded(version: doc.schemaVersion)
                } catch {
                    fileLoadState = .corrupt(reason: "JSON 解析失败")
                    // R11.32A2（Fix 7.2）：损坏 ≠ 没有文件。
                    loadError = "校准文件已损坏（JSON 解析失败），已拒绝写入以保护原文件。"
                }
            }
        }
        if let doc = loadedDocument {
            models = doc.models
            calibrationExtensionData = doc.extensionData
            ports = Self.originsAssigned(
                doc.ports, builtInLayout: builtInLayout)
            selectedPort = doc.selectedPort
            // R11.31.6（契约 B）：R11.31.4 / R11.31.5 会把驱动类名写进
            // controller（AppleHPMDeviceHALType3 / AppleHPMDevice），与真实
            // 十六进制 IORegistry ID 永不相等。启动时自动清为 nil 并落盘一次；
            // 合法十六进制 ID 原样保留。
            let sanitized = Self.sanitizingServiceControllers(doc.ports)
            if sanitized.clearedCount > 0 {
                ports = Self.originsAssigned(sanitized.ports, builtInLayout: builtInLayout)
                save()
                saveMessage = "已自动修复 \(sanitized.clearedCount) 个端口的旧版驱动类名 controller 记录"
                    + "（清空为未指定，保留 PortNumber / RID）。"
            }
            // R11.31.4: an untouched legacy MacBook Pro default template on a
            // host whose built-in layout has REAR slots is migrated once to the
            // real host slots. Any user edit (rename/location/controller/
            // portNumber) makes the template check fail and is never rewritten.
            if Self.isLegacyDefaultPortTemplate(doc.ports),
               Self.layoutProvidesRearControlSlots(builtInLayout) {
                let migrated = Self.defaultPorts(for: builtInLayout)
                if !migrated.isEmpty {
                    ports = migrated
                    selectedPort = Self.validSelection(selectedPort, in: migrated)
                    save()
                    saveMessage = "已将旧版默认端口迁移为当前主机的内置接口布局。"
                }
            }
        } else {
            models = CalibrationDocument.initial.models
            let defaults = Self.defaultPorts(for: builtInLayout)
            ports = defaults
            selectedPort = Self.validSelection(CalibrationDocument.initial.selectedPort,
                                               in: defaults)
        }
        if migrateLegacyRightPortIfNeeded() {
            save()
        }
        reloadAdoptedOverlayFromDisk()
    }

    /// Default physical port rows for the current host. When the built-in
    /// layout has controller-addressable slots (real PortNumber + RID) those
    /// slots win, so a Mac mini is never seeded with the MacBook Pro
    /// `left1/left2/right1` template. Otherwise the legacy template is kept.
    ///
    /// R11.32A A2-1：内置布局派生行标记为 `builtInVerified`；没有内置布局时
    /// 生成的旧笔记本模板行标记为 `syntheticDefault`（**严禁参与控制解析**）。
    nonisolated static func defaultPorts(for layout: BuiltInLayout?) -> [PortCalibrationEntry] {
        guard let layout else { return syntheticDefaultPorts() }
        let faceOrder: [String: Int] = [
            "左侧": 0, "右侧": 1, "正面": 2, "背面": 3,
        ]
        let derived: [PortCalibrationEntry] = layout.slots.compactMap { slot in
            guard let portNumber = slot.portNumber, let rid = slot.rid else { return nil }
            // R11.31.6（契约 A）：`slot.binding` 的第 2 段是驱动类名
            // （AppleHPMDeviceHALType3 / AppleHPMDevice），不是 IORegistry
            // controller ID。内置 / 同步端口行一律写 nil，由下游按
            // (portNumber, rid) 唯一匹配；绝不把类名写进 controller，
            // 否则会与真实十六进制 controller（如 1000005fe）永不相等。
            return PortCalibrationEntry(
                physicalPort: slot.slot,
                location: slot.defaultLocation ?? legacyLocation(for: slot),
                label: slot.physicalName ?? slot.displayLabel,
                rid: String(rid),
                side: slot.faceText,
                controller: nil,
                portNumber: portNumber,
                zone: PortZone.from(side: slot.faceText),
                busCapability: .unknown,
                stableSlotID: "slot/\(slot.slot)",
                origin: .builtInVerified)
        }
        guard !derived.isEmpty else { return syntheticDefaultPorts() }
        let sorted = derived.sorted { lhs, rhs in
            let left = (faceOrder[lhs.side] ?? 9, lhs.physicalPort)
            let right = (faceOrder[rhs.side] ?? 9, rhs.physicalPort)
            if left.0 != right.0 { return left.0 < right.0 }
            return left.1 < right.1
        }
        return sorted.enumerated().map { index, row in
            var copy = row
            copy.order = index
            return copy
        }
    }

    /// `defaultPorts(for: nil)` 的合成默认行。来源标记必须为
    /// `syntheticDefault`，控制解析一律不得消费。
    nonisolated static func syntheticDefaultPorts() -> [PortCalibrationEntry] {
        CalibrationDocument.initial.ports.enumerated().map { index, row in
            var copy = row
            copy.origin = .syntheticDefault
            copy.zone = PortZone.from(side: row.side)
            copy.order = index
            copy.busCapability = .unknown
            copy.stableSlotID = "slot/\(row.physicalPort)"
            return copy
        }
    }

    /// 旧文件（无 `origin` 字段）的绑定来源推导；已有来源的行原样保留。
    nonisolated static func originsAssigned(
        _ ports: [PortCalibrationEntry],
        builtInLayout: BuiltInLayout?
    ) -> [PortCalibrationEntry] {
        ports.enumerated().map { index, entry in
            var copy = entry
            if copy.origin == nil {
                copy.origin = CalibrationOriginInference.inferredOrigin(
                    for: entry, builtInLayout: builtInLayout)
            }
            if copy.zone == nil {
                copy.zone = PortZone.from(side: entry.side)
            }
            if copy.order == nil {
                copy.order = index
            }
            if copy.stableSlotID == nil {
                copy.stableSlotID = entry.resolvedStableSlotID
            }
            return copy
        }
    }

    /// 单行绑定来源（旧内存对象也安全：缺省按推导规则回答）。
    nonisolated func bindingOrigin(for entry: PortCalibrationEntry) -> PortBindingOrigin {
        if let origin = entry.origin { return origin }
        return CalibrationOriginInference.inferredOrigin(
            for: entry, builtInLayout: builtInLayout)
    }

    /// 是否合成默认行（严禁参与控制解析）。
    nonisolated func isSyntheticDefaultRow(_ entry: PortCalibrationEntry) -> Bool {
        // R11.32A2（Fix 7.3）：控制入口统一消费 `origin.isControlEligible`，
        // 不再散落比较具体来源枚举。
        !bindingOrigin(for: entry).isControlEligible
    }

    /// 当前文件的根指纹（版本 + 宿主型号 + 稳定内置根路径）。
    var currentRootFingerprint: CalibrationRootFingerprint {
        let stableRootPath: String
        if let source = builtInSourceFile?.trimmingCharacters(
            in: .whitespacesAndNewlines), !source.isEmpty {
            stableRootPath = "builtin/\(source)"
        } else {
            stableRootPath = "no-builtin"
        }
        return CalibrationRootFingerprint(
            hostModel: hostModel, stableRootPath: stableRootPath)
    }

    /// The R11.31.4 / R11.31.5 已落盘脏 controller 启动自愈：把驱动类名等非 IORegistry
    /// 十六进制 ID 的 controller 清为 nil，合法 hex 原样保留。
    nonisolated static func sanitizeNonRegistryController(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()
        // 驱动类名 / 设备类名前缀一律不是 registry ID。
        if lowered.hasPrefix("applehpm") || lowered.hasPrefix("ioport") { return nil }
        let candidate = lowered.hasPrefix("0x") ? String(lowered.dropFirst(2)) : lowered
        guard !candidate.isEmpty else { return nil }
        let hexCharacters = CharacterSet(charactersIn: "0123456789abcdef")
        guard candidate.unicodeScalars.allSatisfy({ hexCharacters.contains($0) }) else { return nil }
        return trimmed
    }

    /// 批量清洗端口行的 controller；返回清洗后的行与被清除的数量。
    nonisolated static func sanitizingServiceControllers(
        _ ports: [PortCalibrationEntry]
    ) -> (ports: [PortCalibrationEntry], clearedCount: Int) {
        var cleared = 0
        let sanitized = ports.map { entry -> PortCalibrationEntry in
            guard let raw = entry.controller else { return entry }
            if let value = sanitizeNonRegistryController(raw) {
                var copy = entry
                copy.controller = value
                return copy
            }
            cleared += 1
            var copy = entry
            copy.controller = nil
            return copy
        }
        return (sanitized, cleared)
    }

    /// R11.31.6（契约 B2）：跨重启旧十六进制 controller 运行时自愈。
    ///
    /// `ioreg` 的 `id 0x...` 每次重启都会重新分配，旧版 App 写进
    /// `calibration.json` 的十六进制 controller 重启后会失效。只有同时满足：
    ///   1. `controller` 非空、`portNumber != nil`、`Int(rid) != nil`；
    ///   2. 当前 `livePorts` 中不存在任何 `live.controller == entry.controller`
    ///      （确认是上次开机的过期 ID，不是本次开机的有效绑定）；
    ///   3. 当前 `livePorts` 按 `(portNumber, rid)` 精确命中唯一 1 个
    ///      （0 个或多个 → fail-closed，绝不清空）；
    /// 才把 `controller` 清为 `nil`（其余字段原样保留）。
    nonisolated static func reconcileStaleControllers(
        in ports: [PortCalibrationEntry],
        against livePorts: [LiveHostPort]
    ) -> (ports: [PortCalibrationEntry], clearedCount: Int) {
        guard !livePorts.isEmpty else { return (ports, 0) }
        let liveControllers = Set(
            livePorts.map {
                $0.controller.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            })
        var cleared = 0
        let reconciled = ports.map { entry -> PortCalibrationEntry in
            guard let raw = entry.controller else { return entry }
            let controller = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !controller.isEmpty,
                  let portNumber = entry.portNumber,
                  let rid = Int(entry.rid) else { return entry }
            // 条件 2：本次开机仍存在该 controller → 有效绑定，绝不清空。
            if liveControllers.contains(controller.lowercased()) { return entry }
            // 条件 3：按 (portNumber, rid) 唯一命中；0 / 多命中一律 fail-closed。
            let matches = livePorts.filter {
                $0.portNumber == portNumber && $0.rid == rid
            }
            guard matches.count == 1 else { return entry }
            cleared += 1
            var copy = entry
            copy.controller = nil
            return copy
        }
        return (reconciled, cleared)
    }

    /// The R11.23 side-aligned locations are only re-used for slots whose
    /// built-in physical name is the same laptop label. Unlabelled slots keep
    /// an empty location instead of guessing.
    nonisolated private static func legacyLocation(for slot: BuiltInSlot) -> String {
        switch slot.physicalName {
        case "左侧上方": return "00100000"
        case "左侧下方": return "01100000"
        case "右侧": return "02100000"
        default: return ""
        }
    }

    /// R11.31.5：旧版笔记本默认模板的**宽松**识别。
    ///
    /// 覆盖升级用户的 `calibration.json` 常出现：行顺序被打乱、`location`
    /// 为空或为旧值（如 `01200000`）、label/RID 与当前初始模板不完全一致。
    /// 只要非空且每一行都是「未做真实控制口绑定」的旧笔记本槽位
    /// （`left1`/`left2`/`right1`，`controller == nil && portNumber == nil`，
    /// `side` 为左侧/右侧），即视为旧默认模板；行顺序与 location 不参与判定。
    ///
    /// 调用方仍只会在当前主机 `builtInLayout` 含 REAR 控制槽位时迁移，
    /// 因此笔记本主机上的旧文件不会被改写。任何填过 controller /
    /// PortNumber / 自定义槽位名的行都会让本判定失败，绝不触发覆盖。
    nonisolated static func isLegacyDefaultPortTemplate(_ ports: [PortCalibrationEntry]) -> Bool {
        guard !ports.isEmpty else { return false }
        let legacyPorts: Set<String> = ["left1", "left2", "right1"]
        let legacySides: Set<String> = ["左侧", "右侧"]
        return ports.allSatisfy { port in
            port.controller == nil
                && port.portNumber == nil
                && port.isEnabled
                && legacyPorts.contains(port.physicalPort)
                && legacySides.contains(port.side)
        }
    }

    /// R11.31.5：把生效布局派生出的端口行与现有端口表合并。
    ///
    /// - 完整布局：以布局槽位为准重建端口表；
    /// - 部分布局（跳过槽位）：布局槽位覆盖/追加，未涉及的用户行保留；
    /// - 按 `physicalPort` 或 `(controller, portNumber)` 匹配旧行，保留用户
    ///   已绑定的非空 `location`（空则采用槽位 `defaultLocation`）。
    nonisolated static func portsSynced(
        from layout: BuiltInLayout,
        existing: [PortCalibrationEntry],
        mergeUnmatched: Bool = false,
        derivedOrigin: PortBindingOrigin = .builtInVerified
    ) -> [PortCalibrationEntry] {
        let derived = defaultPorts(for: layout)
        guard !derived.isEmpty else { return existing }
        let existingByPhysical = Dictionary(
            existing.map { ($0.physicalPort, $0) },
            uniquingKeysWith: { first, _ in first })
        var existingByControl: [String: PortCalibrationEntry] = [:]
        for entry in existing {
            guard let controller = entry.controller,
                  let portNumber = entry.portNumber else { continue }
            existingByControl["\(controller)|\(portNumber)"] = entry
        }
        // R11.31.6（契约 C3）：内置 / 同步行为 controller == nil，旧文件里用户
        // 可能已改过 physicalPort 名，因此必须再用 (portNumber, rid) 匹配一次，
        // 才能稳定保留用户已绑定的非空 location 并正确去重 untouched。
        var existingByLegacyControl: [String: PortCalibrationEntry] = [:]
        for entry in existing {
            guard entry.controller == nil, let portNumber = entry.portNumber else { continue }
            existingByLegacyControl["\(portNumber)|\(entry.rid)"] = entry
        }
        func match(_ row: PortCalibrationEntry) -> PortCalibrationEntry? {
            if let physical = existingByPhysical[row.physicalPort] {
                return physical
            }
            if let controller = row.controller,
               let portNumber = row.portNumber,
               let matched = existingByControl["\(controller)|\(portNumber)"] {
                return matched
            }
            if row.controller == nil, let portNumber = row.portNumber {
                return existingByLegacyControl["\(portNumber)|\(row.rid)"]
            }
            return nil
        }
        let merged = derived.map { row -> PortCalibrationEntry in
            var result = row
            if let bound = match(row) {
                let trimmed = bound.location.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    result.location = trimmed
                }
                // 保留既有行的绑定来源；用户行同步后仍是用户持久化绑定。
                if let boundOrigin = bound.origin {
                    result.origin = boundOrigin
                } else {
                    result.origin = derivedOrigin
                }
            } else {
                result.origin = derivedOrigin
            }
            return result
        }
        guard mergeUnmatched else { return merged }
        let mergedIDs = Set(merged.map { $0.physicalPort })
        let mergedControls = Set(merged.compactMap { row -> String? in
            guard let controller = row.controller,
                  let portNumber = row.portNumber else { return nil }
            return "\(controller)|\(portNumber)"
        })
        // R11.31.6（契约 C3）：同步行的 (portNumber, rid) 同样视为已合并。
        let mergedLegacyControls = Set(merged.compactMap { row -> String? in
            guard row.controller == nil, let portNumber = row.portNumber else { return nil }
            return "\(portNumber)|\(row.rid)"
        })
        let untouched = existing.filter { entry in
            guard !mergedIDs.contains(entry.physicalPort) else { return false }
            if let controller = entry.controller,
               let portNumber = entry.portNumber,
               mergedControls.contains("\(controller)|\(portNumber)") {
                return false
            }
            if entry.controller == nil, let portNumber = entry.portNumber,
               mergedLegacyControls.contains("\(portNumber)|\(entry.rid)") {
                return false
            }
            return true
        }
        return merged + untouched
    }

    nonisolated private static func layoutProvidesRearControlSlots(_ layout: BuiltInLayout?) -> Bool {
        layout?.slots.contains {
            $0.face == "REAR" && $0.portNumber != nil && $0.rid != nil
        } == true
    }

    nonisolated private static func validSelection(_ current: String,
                                                   in ports: [PortCalibrationEntry]) -> String {
        if ports.contains(where: { $0.physicalPort == current }) { return current }
        return ports.first { $0.side == "背面" }?.physicalPort
            ?? ports.first?.physicalPort
            ?? ""
    }

    /// In-memory store for tests. Writes only to a unique temp file, never the user calibration.
    init(testingDocument document: CalibrationDocument,
         hostModel: String = "TestHost",
         builtInLayout: BuiltInLayout? = nil,
         builtInLayouts: [String: BuiltInLayout]? = nil,
         sharedLayoutCandidates: [SharedCandidate] = [],
         fileURL: URL? = nil) {
        self.hostModel = hostModel
        self.builtInLayout = builtInLayout
        self.builtInLayouts = builtInLayouts ?? builtInLayout.map { [hostModel: $0] } ?? [:]
        self.sharedLayoutCandidates = sharedLayoutCandidates
        self.builtInNotes = []
        self.builtInSourceFile = builtInLayout?.sourceFile
        self.isPersistentStore = false
        if let fileURL {
            self.url = fileURL
            self.adoptedLayoutFileURL = fileURL.deletingLastPathComponent().appendingPathComponent("adopted-layout.json")
        } else {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("MRA_022_B_tests_\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            self.url = directory.appendingPathComponent("calibration.json")
            self.adoptedLayoutFileURL = directory.appendingPathComponent("adopted-layout.json")
        }
        models = document.models
        // 测试注入的端口行模拟「已持久化的用户校准」：缺省来源按用户持久化绑定
        // 处理（内置槽位匹配的行仍标记为内置已验证），绝不当作首次启动的合成默认行。
        ports = document.ports.map { entry in
            var copy = entry
            if copy.origin == nil {
                copy.origin = CalibrationOriginInference.matchesBuiltInVerifiedSlot(
                    entry, builtInLayout: builtInLayout)
                    ? .builtInVerified : .userPersisted
            }
            if copy.zone == nil { copy.zone = PortZone.from(side: entry.side) }
            if copy.stableSlotID == nil {
                copy.stableSlotID = entry.resolvedStableSlotID
            }
            return copy
        }
        selectedPort = document.selectedPort
        adoptedOverlay = nil
        fileLoadState = .noFile
        _ = migrateLegacyRightPortIfNeeded()
    }

    /// Old right1 / USB location 02100000 rows sometimes stored RID 0, which
    /// is S3 (left, PortNumber 1). Migrate those to RID 2 (S5) and explain why.
    @discardableResult
    func migrateLegacyRightPortIfNeeded() -> Bool {
        var changed = false
        var names: [String] = []
        for index in ports.indices where isLegacyRightRID0(ports[index]) {
            ports[index].rid = "2"
            names.append(ports[index].physicalPort)
            changed = true
        }
        if changed {
            let label = names.joined(separator: "、")
            saveMessage = "已将右侧 02100000 / \(label) 的旧 RID 0 迁移为 RID 2；不会映射到 S3。"
        }
        return changed
    }

    private func isLegacyRightRID0(_ entry: PortCalibrationEntry) -> Bool {
        guard entry.rid == "0" else { return false }
        let location = Self.normalizedLocation(entry.location)
        return entry.physicalPort == "right1" || location == "02100000"
    }

    private static func normalizedLocation(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
            .uppercased()
    }

    var selectedPortEntry: PortCalibrationEntry? {
        ports.first { $0.physicalPort == selectedPort }
    }

    var selectedModel: ModelCalibrationEntry? {
        guard let port = selectedPortEntry else { return nil }
        // Model calibration is an explicit association. Do not substitute a
        // different port's model merely to fill the panel.
        return models.first { $0.physicalPort == port.physicalPort }
    }

    var builtInStatusText: String {
        if let layout = builtInLayout {
            return L10n.builtInStatus(host: hostModel, layout: layout.displayName, partial: layout.partial, skipped: layout.skippedSlots.joined(separator: ", "))
        }
        return L10n.builtInStatus(host: hostModel, layout: "—", partial: false, skipped: "")
    }

    func builtInSlot(for live: LiveHostPort) -> BuiltInSlot? {
        guard let layout = builtInLayout else { return nil }
        let matches = layout.slots.filter {
            $0.portNumber == live.portNumber && $0.rid == live.rid
        }
        return matches.count == 1 ? matches[0] : nil
    }

    func stageUnassignedDFUTarget(_ target: UnassignedDFUTarget) {
        pendingUnassignedDFUTarget = target
    }

    func clearPendingUnassignedDFUTarget() {
        pendingUnassignedDFUTarget = nil
    }

    @discardableResult
    func setPortEnabled(entryID: UUID, enabled: Bool) -> Bool {
        guard let index = ports.firstIndex(where: { $0.id == entryID }) else {
            return false
        }
        ports[index].isEnabled = enabled
        reconcileSelectedPort()
        save()
        return true
    }

    private func reconcileSelectedPort() {
        guard let selected = ports.first(where: { $0.physicalPort == selectedPort }),
              !selected.isEnabled else { return }
        selectedPort = ""
        save()
    }

    /// 原子落盘：临时文件 + 写盘回读校验成功后才替换正式文件。
    /// 损坏 / 未来版本的校准文件绝不写回默认模板。
    @discardableResult
    func save() -> Bool {
        if let blocked = fileLoadState.blockedReason {
            lastSaveVerified = false
            saveMessage = CalibrationPersistenceError
                .persistenceBlocked(blocked).localizedDescription
            return false
        }
        // R11.32A2（Fix 7.1）：提交前重读磁盘目标文件。运行期间外部写入
        // 更高 schemaVersion 或损坏文件时，拒绝写入且原文件字节 100% 不变。
        if let refusal = diskGuardAgainstOverwrite() {
            lastSaveVerified = false
            saveMessage = refusal
            return false
        }
        do {
            let doc = makeDocument()
            let data = try JSONEncoder.pretty.encode(doc)
            try CalibrationAtomicFile.commit(
                data, to: url, readBackVerifier: saveVerificationOverride)
            fileLoadState = .loaded(version: doc.schemaVersion)
            lastSaveVerified = true
            saveMessage = "已保存，重启后仍会复用。"
            return true
        } catch {
            lastSaveVerified = false
            saveMessage = "保存失败：\(error.localizedDescription)"
            return false
        }
    }

    /// R11.32A2（Fix 7.1）：写入前探测磁盘真实状态；返回非 nil 表示拒绝写入。
    /// 只读取，不创建/不覆盖目标文件。
    private func diskGuardAgainstOverwrite() -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            // 读不到也不能覆盖：按未知状态拒绝。
            fileLoadState = .corrupt(
                reason: "写入前无法读取磁盘文件：\(error.localizedDescription)")
            loadError = "磁盘校准文件暂时不可读，已拒绝写入以保护原文件。"
            return "保存已拒绝：无法复核磁盘校准文件，原文件保持不变。"
        }
        let probe = try? JSONDecoder().decode(
            CalibrationSchemaProbe.self, from: data)
        if let version = probe?.schemaVersion,
           CalibrationSchema.isFuture(version) {
            fileLoadState = .futureVersion(
                found: version,
                supported: CalibrationSchema.currentVersion)
            loadError = fileLoadState.displayText
            return "保存已拒绝：磁盘校准文件为更新版本 schemaVersion \(version)，"
                + "原文件保持不变。"
        }
        do {
            _ = try JSONDecoder().decode(CalibrationDocument.self, from: data)
        } catch {
            fileLoadState = .corrupt(reason: "写入前复核 JSON 解析失败")
            loadError = "校准文件已损坏（JSON 解析失败），已拒绝写入以保护原文件。"
            return "保存已拒绝：磁盘校准文件已损坏，原文件保持不变。"
        }
        return nil
    }

    /// 构造本次要落盘的文档：补齐 A2-2 增量字段与根指纹，但绝不改写
    /// `side` / `label` / `id` 等既有字段原值。
    private func makeDocument() -> CalibrationDocument {
        let normalized = ports.enumerated().map { index, entry -> PortCalibrationEntry in
            var row = entry
            if row.origin == nil {
                row.origin = bindingOrigin(for: entry)
            }
            if row.zone == nil { row.zone = PortZone.from(side: row.side) }
            if row.order == nil { row.order = index }
            if row.busCapability == nil { row.busCapability = .unknown }
            if row.stableSlotID == nil {
                row.stableSlotID = row.resolvedStableSlotID
            }
            if row.rootFingerprint == nil {
                row.rootFingerprint = row.resolvedRootFingerprint(
                    hostModel: hostModel,
                    builtInLayout: builtInLayout,
                    origin: row.origin ?? .userPersisted)
            }
            return row
        }
        let preservedExtension = calibrationExtensionData
        return CalibrationDocument(
            models: models,
            ports: normalized,
            selectedPort: selectedPort,
            schemaVersion: CalibrationSchema.currentVersion,
            rootFingerprint: currentRootFingerprint,
            extensionData: preservedExtension)
    }

    func reload() {
        // A2-2：没有文件 ≠ 文件损坏。缺文件保持 noFile（允许首次落盘），
        // 绝不把「尚无可载入文件」误标为 corrupt 从而永久阻止保存。
        guard FileManager.default.fileExists(atPath: url.path) else {
            fileLoadState = .noFile
            saveMessage = ""
            loadError = "尚无可载入的保存文件。"
            reloadAdoptedOverlayFromDisk()
            return
        }
        do {
            let data = try Data(contentsOf: url)
            let probedVersion = (try? JSONDecoder().decode(
                CalibrationSchemaProbe.self, from: data))?.schemaVersion
            if let probedVersion, CalibrationSchema.isFuture(probedVersion) {
                fileLoadState = .futureVersion(
                    found: probedVersion, supported: CalibrationSchema.currentVersion)
                loadError = fileLoadState.displayText
                return
            }
            let doc = try JSONDecoder().decode(CalibrationDocument.self, from: data)
            models = doc.models
            calibrationExtensionData = doc.extensionData
            ports = Self.originsAssigned(doc.ports, builtInLayout: builtInLayout)
            selectedPort = doc.selectedPort
            fileLoadState = .loaded(version: doc.schemaVersion)
            // R11.31.6（契约 B）：reload 路径同样执行 controller 自愈。
            let sanitized = Self.sanitizingServiceControllers(doc.ports)
            if sanitized.clearedCount > 0 {
                ports = Self.originsAssigned(
                    sanitized.ports, builtInLayout: builtInLayout)
                save()
                saveMessage = "已自动修复 \(sanitized.clearedCount) 个端口的旧版驱动类名 controller 记录"
                    + "（清空为未指定，保留 PortNumber / RID）。"
            } else {
                saveMessage = "已重新载入已保存的校准。"
            }
            loadError = ""
        } catch {
            fileLoadState = .corrupt(reason: "JSON 解析失败")
            saveMessage = ""
            // R11.32A2（Fix 7.2）：损坏不是「没有文件」，必须如实说明并拒绝写入。
            loadError = "校准文件已损坏（JSON 解析失败），已拒绝写入以保护原文件。"
        }
        reloadAdoptedOverlayFromDisk()
    }

    /// Layout actually adopted for port details. Overlay wins over the builtin exact record.
    var adoptedLayout: BuiltInLayout? { adoptedOverlay?.layout ?? builtInLayout }

    func adoptedSlot(for live: LiveHostPort) -> BuiltInSlot? {
        guard let layout = adoptedLayout else { return nil }
        let matches = layout.slots.filter {
            $0.portNumber == live.portNumber && $0.rid == live.rid
        }
        return matches.count == 1 ? matches[0] : nil
    }

    func sameMoldPair(_ model: String) -> Bool {
        let host = hostModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let other = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, !other.isEmpty else { return false }
        return sharedLayoutCandidates.contains { candidate in
            let models = candidate.models.map { $0.lowercased() }
            return models.contains(host.lowercased()) && models.contains(other.lowercased())
        }
    }

    func addHostModel(_ model: String, layoutName: String = "") {
        let identifier = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty else {
            saveMessage = "添加模型失败：机型标识为空。"
            return
        }
        if !models.contains(where: { $0.model.caseInsensitiveCompare(identifier) == .orderedSame }) {
            models.append(.init(model: identifier, layout: layoutName, physicalPort: "", rid: ""))
        }
        if adoptedOverlay == nil {
            adoptedOverlay = AdoptedCalibrationOverlay(
                source: .addedModelOnly,
                sourceHostModel: identifier,
                sourceFile: nil,
                displayName: "已添加 \(identifier)",
                layout: BuiltInLayout(displayName: "已添加 \(identifier)", sourceFile: "", slots: [],
                                      partial: true, skippedSlots: [], generatedAt: ""),
                savedAt: ISO8601DateFormatter().string(from: Date()))
            persistAdoptedOverlay()
        }
        saveMessage = "已添加主机模型 \(identifier)。仅添加模型不会将本机标为已精确校准。"
        save()
    }

    @discardableResult
    func importModelPack(from url: URL, as source: AdoptedLayoutSource = .importedPack) throws -> HardwarePreviewReport {
        let report = try HardwarePreviewPack.load(from: url)
        addHostModel(report.hostModel, layoutName: report.displayHint)
        let overlay = report.makeOverlay(source: source)
        adoptedOverlay = overlay
        persistAdoptedOverlay()
        try writeIsolatedPreviewDraft(from: report)
        saveMessage = "已导入 \(report.hostModel) 的模型包（\(url.lastPathComponent)）。导入或套用布局不会自动升级为「机型已精确校准」。"
        return report
    }

    @discardableResult
    func exportModelPack(
        to destination: URL,
        layout suppliedLayout: BuiltInLayout? = nil,
        hostModel suppliedHostModel: String? = nil
    ) throws -> HardwarePreviewReport {
        guard let layout = suppliedLayout ?? adoptedLayout ?? builtInLayout else {
            throw HardwarePreviewPackWriteError.noSlots
        }
        let host: String
        if let suppliedHostModel, !suppliedHostModel.isEmpty {
            host = suppliedHostModel
        } else if let overlay = adoptedOverlay, overlay.layout == layout {
            host = overlay.sourceHostModel
        } else if let bindingHost = layout.slots.compactMap({
            let value = HardwarePreviewReport.parseBinding($0.binding).hostModel
            return value.isEmpty ? nil : value
        }).first {
            host = bindingHost
        } else {
            host = hostModel
        }
        let report = try HardwarePreviewPack.export(
            layout: layout,
            hostModel: host,
            sourceFile: adoptedOverlay?.sourceFile ?? builtInSourceFile,
            to: destination)
        saveMessage = "模型包已导出：\(destination.lastPathComponent)"
        return report
    }

    func applyImportedLayout() {
        guard var overlay = adoptedOverlay, overlay.source == .importedPack else { return }
        let previous = adoptedOverlay
        overlay.source = .appliedLayout
        adoptedOverlay = overlay
        guard persistAdoptedOverlay() else {
            adoptedOverlay = previous
            saveMessage = "保存失败：生效布局未能写盘校验通过，已保留原生效记录。\(loadError)"
            return
        }
        var message = "已套用导入的布局。套用布局不会将本机标为已精确校准。"
        if syncPortsFromEffectiveLayout(overlay.layout) {
            message += " 端口校准已同步。"
        }
        saveMessage = message
    }

    /// R11.31.5：模型校准生效后，把布局中带真实 `portNumber` + `rid` 的
    /// 控制槽位同步进端口校准表，打通「模型校准 / 端口校准 / 接口位置图 /
    /// 未归属绑定候选」四张表。返回是否发生了端口表变化。
    @discardableResult
    private func syncPortsFromEffectiveLayout(
        _ layout: BuiltInLayout,
        mergeUnmatched: Bool = false,
        derivedOrigin: PortBindingOrigin = .userPersisted
    ) -> Bool {
        let hasControlSlot = layout.slots.contains {
            $0.portNumber != nil && $0.rid != nil
        }
        guard hasControlSlot else { return false }
        let synced = Self.portsSynced(
            from: layout, existing: ports,
            mergeUnmatched: mergeUnmatched,
            derivedOrigin: derivedOrigin)
        guard !synced.isEmpty else { return false }
        let selectionChanged = !synced.contains {
            $0.physicalPort == selectedPort
        }
        guard synced != ports || selectionChanged else { return false }
        ports = synced
        selectedPort = Self.validSelection(selectedPort, in: synced)
        save()
        return true
    }

    /// Save the in-App slot calibration and make it the effective record
    /// immediately. Only a complete, unskipped calibration is exact.
    func applyInAppCalibration(layout: BuiltInLayout, displayName: String, complete: Bool) {
        let overlay = AdoptedCalibrationOverlay(
            source: complete ? .inAppCalibration : .customLayout,
            sourceHostModel: hostModel,
            sourceFile: nil,
            displayName: displayName,
            layout: layout,
            savedAt: ISO8601DateFormatter().string(from: Date()))
        let previous = adoptedOverlay
        adoptedOverlay = overlay
        // A2-2：只有写盘 + 回读校验成功，才允许这份记录成为生效精确校准
        //（绿灯的唯一依据），失败则回滚到原生效记录。
        guard persistAdoptedOverlay() else {
            adoptedOverlay = previous
            saveMessage = "保存失败：精确校准记录未能写盘校验通过，未点亮精确校准。"
                + loadError
            return
        }
        var message = complete
            ? "已保存并立即应用本机精确校准（\(displayName)）。"
            : "已保存并应用自定义布局；未完成全部槽位，不标记精确校准。"
        if syncPortsFromEffectiveLayout(
            layout, mergeUnmatched: !complete || layout.partial,
            derivedOrigin: .userPersisted) {
            message += " 端口校准已同步。"
        }
        // A2-2：精确校准绿灯必须同时建立在「校准文件写盘 + 回读校验成功」之上。
        if complete, !save() {
            adoptedOverlay = previous
            restoreAdoptedOverlayFile(previous)
            saveMessage = "保存失败：精确校准记录未能写盘校验通过，未点亮精确校准。"
                + loadError
            return
        }
        saveMessage = message
    }

    /// 精确校准写盘失败时，尽量把生效记录文件恢复为上一个状态（失败不声明成功）。
    private func restoreAdoptedOverlayFile(_ previous: AdoptedCalibrationOverlay?) {
        guard let previous else {
            try? FileManager.default.removeItem(at: adoptedLayoutFileURL)
            return
        }
        do {
            let data = try JSONEncoder.pretty.encode(previous)
            try CalibrationAtomicFile.commit(
                data, to: adoptedLayoutFileURL,
                decodeVerifier: { payload in
                    guard (try? JSONDecoder().decode(
                        AdoptedCalibrationOverlay.self, from: payload)) != nil else {
                        throw CalibrationPersistenceError.decodeVerificationFailed
                    }
                })
        } catch {
            loadError = "回滚生效记录失败：\(error.localizedDescription)"
        }
    }

    func reloadAdoptedOverlayFromDisk() {
        // Only a usable effective record may override the builtin exact hit.
        // A legacy B.1 draft with no host id / no port mapping is ignored and
        // is not re-imported from the old tool directory.
        if let overlay = readOverlay(at: adoptedLayoutFileURL), overlay.isUsableEffectiveRecord {
            adoptedOverlay = overlay
            return
        }
        adoptedOverlay = nil
    }

    /// 生效布局同样走原子提交点（临时文件 + 回读校验 + 解析校验）。
    @discardableResult
    private func persistAdoptedOverlay() -> Bool {
        guard let overlay = adoptedOverlay else { return false }
        // 校准文件处于「损坏 / 未来版本」只读状态时，绝不新增生效记录：
        // 精确校准绿灯必须建立在「校准数据能原子写盘并回读校验」之上。
        if let blocked = fileLoadState.blockedReason {
            loadError = CalibrationPersistenceError
                .persistenceBlocked(blocked).localizedDescription
            return false
        }
        do {
            let data = try JSONEncoder.pretty.encode(overlay)
            try CalibrationAtomicFile.commit(
                data, to: adoptedLayoutFileURL,
                decodeVerifier: { payload in
                    guard (try? JSONDecoder().decode(
                        AdoptedCalibrationOverlay.self, from: payload)) != nil else {
                        throw CalibrationPersistenceError.decodeVerificationFailed
                    }
                })
            return true
        } catch {
            loadError = "无法保存实际采用的布局：\(error.localizedDescription)"
            return false
        }
    }

    private func readOverlay(at url: URL) -> AdoptedCalibrationOverlay? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AdoptedCalibrationOverlay.self, from: data)
    }

    private func writeIsolatedPreviewDraft(from report: HardwarePreviewReport) throws {
        guard isPersistentStore else { return }
        let support = CalibrationToolLauncher.previewSupportURL()
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let defaultLibrary = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Yifei.MacFlashAssistantHardwarePreview")
            .standardizedFileURL
        if support.standardizedFileURL.path == defaultLibrary.path {
            throw HardwarePreviewPackError.unreadable
        }
        let payload: [String: Any] = [
            "version": report.version,
            "associations": report.associations,
            "skipped": report.skippedSlots,
            "slot_index": 0,
            "revision_ids": [],
            "slots": report.slots.map { ["slot_id": $0.slotID, "face": $0.face, "label": $0.label] },
            "device_name": report.hostModel,
            "updated_at": report.generatedAt,
            "imported_from": report.sourceFile ?? "",
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: CalibrationToolLauncher.draftURL(), options: .atomic)
    }
}

private extension JSONEncoder {
    static var pretty: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return e
    }
}

// MARK: - Device control (real fixed-action backend; no simulated Helper)

enum ControlFeedbackTone { case neutral, working, success, warning, failure }

/// Stable UI semantics. Business decisions must use this value, never a
/// localized title/detail string.
enum ControlFeedbackSemantic: Equatable { case generic, idle, requestSent }

struct ControlFeedback: Equatable {
    var title: String
    var detail: String
    var tone: ControlFeedbackTone = .neutral
    var semantic: ControlFeedbackSemantic = .generic
    static let idle = ControlFeedback(title: "等待操作", detail: "选择物理端口后可执行设备控制。", semantic: .idle)
}

@MainActor
final class DeviceControlModel: ObservableObject {
    @Published var livePorts: [LiveHostPort] = []
    @Published var selectedLiveKey = ""
    @Published var helperAvailable = false
    @Published var helperStatusText = "正在查询…"
    @Published var helperVersion = ""
    @Published var actionInFlight = false
    @Published var activeAction = ""
    @Published var feedback = ControlFeedback.idle
    @Published var lastActionLog = ""
    @Published var refreshMessage = ""
    @Published var mappingNote = ""
    @Published var observedDevices: [ObservedDevice] = []
    @Published var deviceCards: [ObservedDeviceCard] = []
    @Published private(set) var ipswBuildManifestRecords: [IPSWBuildManifestRecord] = []
    @Published var observationMessage = ""
    @Published var historyMessage = ""
    @Published var connectionEvents: [ConnectionChangeEvent] = []
    @Published var brieflyHighlightedPortKeys: Set<String> = []
    /// R11.32A（A1-2 Wave 2 粘合）：USB 与 HPM 采样重叠/逆序/不可排序的端口键。
    /// 这些端口上的设备观察被**保留**（不误清），只把通道灯降级为未知并给「待核对」标记。
    @Published private(set) var portArbitrationPendingReview: Set<String> = []
    @Published private(set) var observationAvailability: DeviceObservationAvailability = .notStarted
    @Published private(set) var hostPortReadState: HostPortReadState = .notStarted
    // BEGIN OBSERVATION_HEARTBEAT_DECL
    enum ObservationHeartbeatResult: Equatable, Sendable {
        case pending
        case successChanged
        case successUnchanged
        case failed(reason: String)
    }
    struct ObservationHeartbeatSnapshot: Equatable, Sendable {
        let observationSequence: UInt64
        let completedUptimeNs: UInt64?
        let observationResult: ObservationHeartbeatResult
        let devices: [ObservedDevice]

        func isFreshSuccess(
            atUptimeNs now: UInt64,
            maximumAgeNs: UInt64 = 3_000_000_000
        ) -> Bool {
            guard let completedUptimeNs,
                  now >= completedUptimeNs,
                  now - completedUptimeNs <= maximumAgeNs else {
                return false
            }
            switch observationResult {
            case .successChanged, .successUnchanged:
                return true
            case .pending, .failed:
                return false
            }
        }
    }
    @MainActor
    final class ObservationHeartbeatChannel: ObservableObject {
        @Published private(set) var latest = ObservationHeartbeatSnapshot(
            observationSequence: 0,
            completedUptimeNs: nil,
            observationResult: .pending,
            devices: []
        )

        fileprivate func publish(_ snapshot: ObservationHeartbeatSnapshot) {
            latest = snapshot
        }
    }
    let observationHeartbeat = ObservationHeartbeatChannel()
    // END OBSERVATION_HEARTBEAT_DECL
    private(set) var deviceQueryCount = 0
    var connectionEngine = ConnectionChangeEngine()
    var observationReadHandler: (() -> ObservedDeviceReadResult)?
    var hostPortReadHandler: (() -> HostPortReader.Result)?
    private var observationTask: Task<Void, Never>?
    private var deviceRefreshCoordinator: DeviceRefreshCoordinator?
    private var deviceRefreshCoordinatorToken: UUID?
    private var portRefreshTask: Task<Void, Never>?
    private var portRefreshManualTask: Task<Void, Never>?
    private var portRefreshAgainAfterInFlight = false
    private var highlightTask: Task<Void, Never>?
    /// Same-ECID trusted cache: a model identifier is written only from an
    /// explicit descriptor field on that ECID, then reused when a later
    /// observation of the same ECID no longer carries the field.
    private var targetModelByECID: [String: String] = [:]
    private var targetModelSourceByECID: [String: String] = [:]
    private var targetModelCandidateByECID: [String: Bool] = [:]
    private var targetModelCapturedAtByECID: [String: Date] = [:]
    private var identityGenerations: [String: UInt64] = [:]
    private var identityFingerprints: [String: String] = [:]
    private var identityCapturedAtByKey: [String: Date] = [:]
    private var activeIdentityKeys: Set<String> = []
    private var observationIntervalNanoseconds: UInt64 = 1_000_000_000
    nonisolated static let readOnlyPortRefreshIntervalNanoseconds: UInt64 = 3_000_000_000
    private var pendingAction: HelperAction?
    private var pendingActionPort: String?
    private var actionGeneration: UInt64 = 0
    /// R11.31.20b（P1-3）：冻结绑定重启发送的在飞快照。进入即置位、`defer` 清除；
    /// 连点 / 自动+手动并发时第二次调用直接返回 `false`，绝不重复发送。
    private var rebootRequestInFlight = false
    private var inFlightWorkTask: Task<Void, Never>?
    private var activeDFUWatch: DFUObservationWatch?
    private var dfuWindowRecheckedECIDs: Set<String> = []
    private var bootOptionsTestPortKey: String?
    private var bootOptionsEarlyStopConfirmed = false
    private var dfuWatchExpiryTask: Task<Void, Never>?
    private var lastObservationSnapshot: ObservedDeviceReadSnapshot?
    private var observationBatchSequence: UInt64 = 0
    /// A1：最后一次**成功**观测的设备列表；失败心跳携带它，而不是空数组。
    private var lastSuccessfulObservationDevices: [ObservedDevice] = []
    private var consecutiveObservationFailures = 0
    private var firstFailureAt: Date?
    private var observationFailureDebounceTask: Task<Void, Never>?
    // R11.24 millisecond observation logs: one terminal log line pair per watch.
    private var dfuWatchLoggedConfirmationOperationID: UUID?
    private var dfuWatchLoggedEndOperationID: UUID?
    // R11.24 experiment channel run state. Only one round may be armed at a
    // time; every round appends its timeline summary exactly once.
    private var dfuExperimentRoundGeneration: UInt64?
    private var dfuExperimentContext: DFUExperimentContext?
    private var pendingDFUExperimentTimeline: DFUExperimentTimeline?
    private(set) var lastDFUExperimentTimeline: DFUExperimentTimeline?

    private struct DFUExperimentContext {
        let arm: DFUExperimentArm
        let targetPortKey: String
        let clickedAt: TimeInterval
        var rebootRequestedAt: TimeInterval?
        var reconnectObservedAt: TimeInterval?
        var readyAt: TimeInterval?
        var firstShotAt: TimeInterval?
        var secondShotAt: TimeInterval?
    }

    // Test-only boot-options hypothesis. This state is inert unless the
    // MRA_TEST_BOOT_OPTIONS UI calls performTestBootOptionsTriple().
    @Published private(set) var bootOptionsTestActive = false
    @Published private(set) var bootOptionsTestAttempted = 0
    @Published private(set) var bootOptionsTestStatusText = ""
    @Published private(set) var bootOptionsTestCanStop = false
    private var bootOptionsTestGroupID: UUID?
    private var bootOptionsTestTarget: DFUSequenceTarget?
    private var bootOptionsTestTasks: [Task<Void, Never>] = []
    private var bootOptionsTestCompletionTask: Task<Void, Never>?
    private var bootOptionsTestStarted = [false, false, false, false, false]
    private var bootOptionsTestFinished = [false, false, false, false, false]
    private var bootOptionsTestCancelled = [false, false, false, false, false]
    private var bootOptionsTestStopRequested = false
    private var bootOptionsTestStoppedForTarget = false
    private var bootOptionsTestStartedAt = Date()
    private let offlineSampleCards = ProcessInfo.processInfo.environment["MRA_OFFLINE_SAMPLE_CARDS"] == "1"

    let calibration: CalibrationStore
    let portHistory: PortHistoryStore
    private let client = HelperClient()
    private let persistPortSelection: Bool
    private var requestHandler: HelperRequestHandler?
    var sendTimeout: TimeInterval
    /// R11.26: the selectable「进入 DFU」timing profile. Production follows the
    /// persisted preference applied by the workbench; tests may inject a
    /// window through `sequenceDelaySeconds:` at init, which always wins.
    var dfuTimingProfile: DFUTimingProfile = .default
    /// Test-only injected window. `nil` in production, so the effective window
    /// follows `dfuTimingProfile.interShotSeconds`.
    private(set) var interShotWindowOverride: TimeInterval?
    /// The effective「进入 DFU」window (injected override first, then profile).
    var sequenceDelaySeconds: TimeInterval {
        interShotWindowOverride ?? dfuTimingProfile.interShotSeconds
    }
    /// The R11.24 experiment channel keeps its locked Arm 0 baseline (1.5s);
    /// selecting a timing profile must never silently change an experiment arm.
    var experimentSequenceDelaySeconds: TimeInterval {
        interShotWindowOverride
            ?? DFUExperimentConfig.default.arm0InterShotSeconds
    }
    var dfuObservationWindowSeconds: TimeInterval = 15
    var dfuObservationMaxBaselineAgeSeconds: TimeInterval = 5
    /// R11.24 experiment-channel parameters. Production keeps the locked
    /// defaults (1.5s / 2.3s / 8.0s / 15.0s); tests may shrink only the
    /// scheduling values, never the production default.
    var dfuExperimentConfig = DFUExperimentConfig.default
    /// Passive polling cadence for the experiment channel. This is a read-only
    /// wait between observations, never a device action.
    var dfuExperimentTickSeconds: TimeInterval = 0.05
    /// Test-only deterministic tick probe for the experiment channel. It is
    /// never set in production and must not send any device command.
    var dfuExperimentTickProbe: ((Int) -> Void)?
    /// Test-only completion probe; receives the final timeline exactly once.
    var dfuExperimentCompletionProbe: ((DFUExperimentTimeline) -> Void)?
    /// R11.29: injectable click-time baseline reader for the read-only DFU
    /// window probe. Production leaves this `nil`, so the default performs the
    /// fresh read-only `ioreg` snapshot on a **detached** task and never blocks
    /// the main actor. Unit tests and injected environments set this seam so an
    /// existing `performDFU()` test never spawns a real `ioreg` subprocess.
    var dfuWindowBaselineReader: (() async -> ObservedDeviceReadSnapshot)?

    typealias HelperRequestHandler = @MainActor (HelperAction, String, Int, Int, String) async -> HelperResponse
    nonisolated static let defaultSendTimeout: TimeInterval = 10

    convenience init(calibration: CalibrationStore) {
        self.init(calibration: calibration, startLiveWork: true)
    }

    init(calibration: CalibrationStore,
         livePorts: [LiveHostPort] = [],
         helperAvailable: Bool = false,
         sendTimeout: TimeInterval = DeviceControlModel.defaultSendTimeout,
         sequenceDelaySeconds: TimeInterval? = nil,
         persistPortSelection: Bool = true,
         startLiveWork: Bool = true,
         requestHandler: HelperRequestHandler? = nil,
         historyURL: URL? = nil) {
        self.calibration = calibration
        self.persistPortSelection = persistPortSelection
        self.sendTimeout = sendTimeout
        self.interShotWindowOverride = sequenceDelaySeconds
        self.requestHandler = requestHandler
        let fingerprint = PortHistoryStore.fingerprint(hostModel: calibration.hostModel, layout: calibration.builtInLayout)
        let resolvedHistoryURL: URL
        if let historyURL {
            resolvedHistoryURL = historyURL
        } else if startLiveWork {
            resolvedHistoryURL = PortHistoryStore.defaultURL()
        } else {
            resolvedHistoryURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("mra-history-\(UUID().uuidString).json")
        }
        self.portHistory = PortHistoryStore(
            fileURL: resolvedHistoryURL,
            hostModel: calibration.hostModel,
            slotMapFingerprint: fingerprint)
        self.historyMessage = portHistory.availabilityMessage
        if startLiveWork {
            refreshPorts()
            startPortRefreshLoop(
                intervalNanoseconds: Self.readOnlyPortRefreshIntervalNanoseconds)
            Task { @MainActor in await self.refreshHelper() }
            if offlineSampleCards {
                installOfflineSampleCards()
            } else {
                startObservation()
            }
        } else {
            self.helperAvailable = helperAvailable
            self.helperStatusText = helperAvailable ? "测试桩 · 已连接" : "测试桩 · 不可用"
            self.observationAvailability = .live
            self.hostPortReadState = .success(at: Date())
            applyDiscoveredPorts(livePorts, persistCalibration: false)
        }
    }

    deinit {
        observationTask?.cancel()
        deviceRefreshCoordinatorToken = nil
        deviceRefreshCoordinator?.stop()
        deviceRefreshCoordinator = nil
        portRefreshTask?.cancel()
        portRefreshManualTask?.cancel()
        dfuWatchExpiryTask?.cancel()
        inFlightWorkTask?.cancel()
    }

    /// P1-6：退出清理入口（原只有 deinit，StateObject 在退出时不会释放）。
    /// 只停止本软件的观察/在飞任务，绝不终止设备侧操作。
    func stopObservation() {
        observationTask?.cancel()
        observationTask = nil
        deviceRefreshCoordinatorToken = nil
        deviceRefreshCoordinator?.stop()
        deviceRefreshCoordinator = nil
        portRefreshTask?.cancel()
        portRefreshTask = nil
        portRefreshManualTask?.cancel()
        portRefreshManualTask = nil
        dfuWatchExpiryTask?.cancel()
        dfuWatchExpiryTask = nil
        inFlightWorkTask?.cancel()
        inFlightWorkTask = nil
        observationFailureDebounceTask?.cancel()
        observationFailureDebounceTask = nil
    }

    var selectedLivePort: LiveHostPort? {
        guard let live = livePorts.first(where: { $0.id == selectedLiveKey }) else { return nil }
        return isMapped(live) && isPortEnabled(live) ? live : nil
    }

    /// R11.32A2（Fix 6 / A1-2）：只有当前观察有效时才返回「当前设备」。
    /// 观察失败期间一律返回 nil，由 `retainedObservedDeviceCard(for:)` 提供
    /// 显式的「上次观测 · 待确认 / 已过期」展示，绝不以「当前：DFU」冒充。
    func observedDevice(for live: LiveHostPort) -> ObservedDevice? {
        guard observationAvailability.isCurrent else { return nil }
        return observedDevices.first { observedPortKey(for: $0) == live.id }
    }

    /// 观察失败期间保留的上次观测卡片（只读历史，不参与控制门禁）。
    func retainedObservedDeviceCard(for live: LiveHostPort) -> ObservedDeviceCard? {
        guard !observationAvailability.isCurrent else { return nil }
        return deviceCards.first { $0.portKey == live.id }
    }

    /// 保留展示的明确状态文案；与 `RetainedCardDisplayGate` 的语义一致：
    /// 只作历史核对，不续期心跳/ECID/端口/连接代际。
    func retainedObservationStatusText(for live: LiveHostPort) -> String? {
        guard !observationAvailability.isCurrent else { return nil }
        guard let card = retainedObservedDeviceCard(for: live) else {
            return observationDegradedText
        }
        return observationDegradedText + " · " + card.device.mode.title
            + L10n.t("（已过期，仅供核对）")
    }

    /// Model shown in a current title. Only current-generation evidence is
    /// accepted; same-ECID cache is exposed as a historical hint elsewhere.
    func identifiedTargetModel(for device: ObservedDevice) -> String? {
        guard let model = device.modelIdentifier else { return nil }
        return TargetModelCatalog.identifier(from: model)
    }

    func identifiedTargetModelSource(for device: ObservedDevice) -> String? {
        device.modelIdentifier == nil ? nil : device.modelSource
    }

    func identifiedTargetModelIsCandidate(for device: ObservedDevice) -> Bool {
        device.modelIdentifier == nil ? false : device.modelIsCandidate
    }

    func resolvedIdentity(for device: ObservedDevice) -> ResolvedMacIdentity? {
        device.identityResolution
    }

    func retainedCard(for live: LiveHostPort) -> ObservedDeviceCard? {
        deviceCards.first { $0.portKey == live.id }
    }

    func observedPortKey(for device: ObservedDevice) -> String? {
        PortAssociationResolver.resolve(locationID: device.locationID,
                                         calibratedPorts: calibration.ports,
                                         livePorts: livePorts)
    }

    func deviceStatusText(for live: LiveHostPort) -> String {
        if let device = observedDevice(for: live) {
            return "当前：\(observedStatusPhrase(for: device))"
        }
        if live.link?.isConnected == true {
            return "已连接"
        }
        if let slot = uniquelyMappedBuiltInSlot(for: live)?.slot {
            let fingerprint = PortHistoryStore.fingerprint(hostModel: calibration.hostModel, layout: calibration.builtInLayout)
            return portHistory.displayStatus(slotID: slot,
                                             hostModel: calibration.hostModel,
                                             fingerprint: fingerprint,
                                             isPresent: false)
        }
        if let card = retainedCard(for: live), !card.isConnected {
            return "当前未识别设备 · 上次 \(card.device.mode.title)"
        }
        return "无设备"
    }

    /// Host ports in a fixed bench order: 左侧上方 → 左侧下方 → 右侧.
    /// Order does not change with online state or recent use.
    var orderedDisplayPorts: [LiveHostPort] {
        matchedLivePorts.filter { isPortEnabled($0) }.sorted { a, b in
            let ra = displayPortRank(a)
            let rb = displayPortRank(b)
            if ra != rb { return ra < rb }
            return a.id < b.id
        }
    }

    func displayPortRank(_ live: LiveHostPort) -> Int {
        let name = uniquelyMappedBuiltInSlot(for: live)?.physicalName
            ?? uniquelyMappedBuiltInSlot(for: live)?.displayLabel
            ?? label(for: live)
        if name == "左侧上方" || name.contains("左侧上方") { return 0 }
        if name == "左侧下方" || name.contains("左侧下方") { return 1 }
        if name == "右侧" || name.hasPrefix("右侧") { return 2 }
        // R11.31.4: Mac mini REAR ports read 背面左 → 背面中 → 背面右.
        if name == "背面左" || name.contains("背面左") || name == "R1" { return 30 }
        if name == "背面中" || name.contains("背面中") || name == "R2" { return 31 }
        if name == "背面右" || name.contains("背面右") || name == "R3" { return 32 }
        if let built = uniquelyMappedBuiltInSlot(for: live) {
            if built.face == "LEFT" { return 10 + (built.portNumber ?? 99) }
            if built.face == "RIGHT" { return 20 + (built.portNumber ?? 99) }
            if built.face == "REAR" {
                switch built.slot {
                case "R1": return 30
                case "R2": return 31
                case "R3": return 32
                default: return 33
                }
            }
        }
        return 100
    }

    var operationTargetText: String {
        guard let live = selectedLivePort else { return "操作目标：未选择端口" }
        return "操作目标：\(L10n.localizedPortName(label(for: live)))"
    }

    func selectedDeviceStatus() -> String {
        guard let live = selectedLivePort else { return "无设备" }
        if let card = retainedCard(for: live) {
            let state = card.isConnected ? card.device.mode.title : "已断开（保留记录）"
            return "Mac · \(state)" + (card.device.ecid.map { " · ECID \($0)" } ?? "")
        }
        return "无设备"
    }

    func startObservation() {
        guard !offlineSampleCards else { return }
        // UIFixture / injected readers keep the deterministic old loop.
        if observationReadHandler != nil || UIFixture.isActive {
            startObservationLoop(intervalNanoseconds: 1_000_000_000)
            return
        }
        observationTask?.cancel()
        observationTask = nil
        deviceRefreshCoordinator?.stop()
        deviceRefreshCoordinator = nil
        deviceRefreshCoordinatorToken = nil
        let coordinator = DeviceRefreshCoordinator(
            policy: DeviceRefreshPolicy.current(),
            readHandler: {
                ObservedDeviceReader.readSnapshotWithTimeout(timeout: 2.5)
            })
        let coordinatorToken = UUID()
        deviceRefreshCoordinatorToken = coordinatorToken
        coordinator.onSnapshot = { [weak self] (snapshot: DeviceRefreshSnapshot) in
            guard let self else { return }
            guard self.deviceRefreshCoordinator === coordinator,
                  DeviceRefreshSnapshotIdentityGate.accepts(
                    currentToken: self.deviceRefreshCoordinatorToken,
                    incomingToken: coordinatorToken) else { return }
            guard !self.offlineSampleCards else { return }
            self.applyObservationResult(
                snapshot.read.result,
                now: snapshot.readCompletedAt,
                batchID: snapshot.read.batchID,
                readStartedAt: snapshot.readStartedAt,
                readCompletedAt: snapshot.readCompletedAt)
        }
        coordinator.onEvent = { (event: DeviceRefreshEvent) in
            UIFixture.debugEvent("R9B_REFRESH_EVENT", String(describing: event))
        }
        deviceRefreshCoordinator = coordinator
        coordinator.start()
    }

    private func startObservationLoop(intervalNanoseconds: UInt64) {
        if offlineSampleCards { return }
        observationIntervalNanoseconds = intervalNanoseconds
        observationTask?.cancel()
        observationTask = Task { @MainActor in
            while !Task.isCancelled {
                self.refreshObservedDevices()
                try? await Task.sleep(nanoseconds: intervalNanoseconds)
            }
        }
    }

    private func installOfflineSampleCards() {
        let samples = [
            ("0000000000000001", ObservedDeviceMode.dfu, "01100000"),
            ("0011223344556677", ObservedDeviceMode.dfu, "02100000"),
            ("00AABBCCDDEEFF00", ObservedDeviceMode.recovery, "03100000"),
        ]
        deviceCards = samples.enumerated().map { index, item in
            let device = ObservedDevice(
                id: "sample:\(index)", ecid: item.0, mode: item.1,
                locationID: item.2,
                product: item.1 == .recovery ? "Apple Mobile Device (Recovery Mode)" : "Apple Mobile Device (DFU Mode)",
                serial: "SAMPLE ECID:\(item.0)")
            return ObservedDeviceCard(
                id: device.id, device: device, portKey: nil,
                portLabel: ["左侧上方", "左侧下方", "右侧"][index],
                lastSeen: Date(), isConnected: true, isSample: true)
        }
        observationMessage = "离线样本：仅用于双/三设备布局与日志隔离检查，不是实机状态。"
    }

    func refreshObservedDevices() {
        deviceQueryCount += 1
        if let deviceRefreshCoordinator {
            deviceRefreshCoordinator.requestRefresh()
            return
        }
        let snapshot: ObservedDeviceReadSnapshot
        // R11.32A：单调时钟起止区间（Wave 2 冲突仲裁只认这个，不看墙钟）。
        let readStartNs = MonotonicClock.nowNanoseconds()
        if let observationReadHandler {
            let startedAt = Date()
            let result = observationReadHandler()
            let completedAt = Date()
            observationBatchSequence &+= 1
            let batchID = DispatchTime.now().uptimeNanoseconds
                ^ observationBatchSequence
            snapshot = ObservedDeviceReadSnapshot(
                result: result,
                batchID: batchID,
                readStartedAt: startedAt,
                readCompletedAt: completedAt,
                monotonicInterval: MonotonicSampleInterval(
                    startNs: readStartNs,
                    endNs: MonotonicClock.nowNanoseconds(),
                    batchID: batchID))
        } else {
            var fresh = ObservedDeviceReader.readSnapshot()
            fresh.monotonicInterval = MonotonicSampleInterval(
                startNs: readStartNs,
                endNs: MonotonicClock.nowNanoseconds(),
                batchID: fresh.batchID)
            snapshot = fresh
        }
        applyObservationResult(
            snapshot.result,
            now: snapshot.readCompletedAt,
            batchID: snapshot.batchID,
            readStartedAt: snapshot.readStartedAt,
            readCompletedAt: snapshot.readCompletedAt,
            monotonicInterval: snapshot.monotonicInterval)
    }

    func applyObservationResult(
        _ result: ObservedDeviceReadResult,
        now: Date = Date(),
        batchID: UInt64? = nil,
        readStartedAt: Date? = nil,
        readCompletedAt: Date? = nil,
        monotonicInterval: MonotonicSampleInterval? = nil
    ) {
        let completedAt = readCompletedAt ?? now
        observationBatchSequence &+= 1
        let resolvedBatchID = batchID
            ?? (DispatchTime.now().uptimeNanoseconds ^ observationBatchSequence)
        let snapshot = ObservedDeviceReadSnapshot(
            result: result,
            batchID: resolvedBatchID,
            readStartedAt: readStartedAt ?? completedAt,
            readCompletedAt: completedAt,
            // 调用方没有提供真实采样区间时保持 nil（区间未知），绝不伪造。
            monotonicInterval: monotonicInterval)
        lastObservationSnapshot = snapshot
        switch result {
        case .failed(let reason):
            // A1：失败观测不立刻把界面打成「未连接」；连续 ≥2 次或 ≥1.5s 才降级。
            // 恢复启动门禁只看心跳（见下），因此这里的展示防抖绝不放宽安全门禁。
            consecutiveObservationFailures &+= 1
            if firstFailureAt == nil { firstFailureAt = completedAt }
            let elapsed = completedAt.timeIntervalSince(firstFailureAt ?? completedAt)
            if consecutiveObservationFailures >= 2 || elapsed >= 1.5 {
                applyObservationFailureAvailability(reason)
            } else {
                scheduleObservationFailureAvailability(reason)
            }
            _ = connectionEngine.ingest(.failed(), at: Date())
            consumeFailedDFUObservation(snapshot: snapshot)
        case .success(let devices):
            consecutiveObservationFailures = 0
            firstFailureAt = nil
            observationFailureDebounceTask?.cancel()
            observationFailureDebounceTask = nil
            // 真实成功（含 `.success([])` 拔线）立即刷新可用性，绝不延迟。
            if observationAvailability != .live {
                observationAvailability = .live
            }
            // Apply raw port/device state immediately; model enrichment is
            // display-only and must never block observation or a send.
            applyObservedDevices(
                TargetModelReadOnlyResolver.enrich(devices),
                now: now)
            lastSuccessfulObservationDevices = observedDevices
            clearStaleDFUConfirmationIfNeeded(devices: devices)
            if TargetModelReadOnlyResolver.shouldStartQuery(for: devices) {
                let unknownECID = devices.first {
                    $0.modelIdentifier == nil
                }?.ecid
                Task { @MainActor [weak self] in
                    let hints = await TargetModelReadOnlyResolver.refreshHints(
                        probeECID: unknownECID)
                    self?.applyReadOnlyModelHints(hints)
                }
            }
            consumeDFUObservation(devices: devices, snapshot: snapshot)
        }
        // BEGIN OBSERVATION_HEARTBEAT_PUBLISH
        let heartbeatResult: ObservationHeartbeatResult
        let heartbeatDevices: [ObservedDevice]
        switch result {
        case .success:
            heartbeatDevices = observedDevices
            heartbeatResult = observationHeartbeat.latest.devices == observedDevices
                ? .successUnchanged : .successChanged
        case .failed(let reason):
            // A1：失败心跳携带最后一次成功快照的设备列表；`isFreshSuccess`
            // 仍然对 `.failed` 返回 false，安全门禁绝不放宽。
            heartbeatDevices = lastSuccessfulObservationDevices
            heartbeatResult = .failed(reason: reason)
        }
        observationHeartbeat.publish(
            ObservationHeartbeatSnapshot(
                observationSequence: observationHeartbeat.latest.observationSequence &+ 1,
                completedUptimeNs: DispatchTime.now().uptimeNanoseconds,
                observationResult: heartbeatResult,
                devices: heartbeatDevices
            )
        )
        // END OBSERVATION_HEARTBEAT_PUBLISH
    }

    // MARK: - A1 失败观测展示（防抖只影响展示，不影响安全门禁）

    /// 当前是否处于「上次观测 · 待确认」的降级展示。
    var observationIsDegraded: Bool {
        if case .failed = observationAvailability { return true }
        return false
    }

    /// 唯一降级文案：既不断言 DFU 可直接刷，也不报「未连接」。
    /// 只有在确实存在上一次成功观测时才说「上次观测」，否则仍是「当前观察未知」。
    var observationDegradedText: String {
        observationHasLastKnownHistory
            ? L10n.t("上次观测 · 待确认")
            : L10n.t("当前观察未知")
    }

    var observationHasLastKnownHistory: Bool {
        !lastSuccessfulObservationDevices.isEmpty
    }

    /// 最后一次成功观测的设备列表（失败观测期间 UI 如实展示「上次观测」）。
    var lastKnownObservedDevices: [ObservedDevice] {
        lastSuccessfulObservationDevices
    }

    private func applyObservationFailureAvailability(_ reason: String) {
        observationFailureDebounceTask?.cancel()
        observationFailureDebounceTask = nil
        if observationAvailability != .failed(reason) {
            observationAvailability = .failed(reason)
        }
    }

    private func scheduleObservationFailureAvailability(_ reason: String) {
        observationFailureDebounceTask?.cancel()
        observationFailureDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !Task.isCancelled else { return }
            self.applyObservationFailureAvailability(reason)
        }
    }

    /// R10: a confirmed-DFU message must not survive unplug/removal/exit-DFU.
    /// This only clears presentation state; it never sends a device command.
    private func clearStaleDFUConfirmationIfNeeded(
        devices: [ObservedDevice]
    ) {
        let confirmationTitles = [
            "已确认进入 DFU · 同一设备",
            "已确认该端口出现 DFU · 设备身份未确认",
            "已确认出现 DFU",
        ]
        guard confirmationTitles.contains(feedback.title) else { return }
        let selected = selectedLiveKey
        let stillDFU = devices.contains { device in
            guard device.mode == .dfu else { return false }
            if selected.isEmpty { return true }
            return observedPortKey(for: device) == selected
        }
        guard !stillDFU else { return }
        feedback = ControlFeedback(
            title: "DFU 已断开 · 确认状态已清除",
            detail: "目标设备已断开、移除或退出 DFU；上次确认状态已失效。",
            tone: .warning)
    }

    func startObservationForTests(intervalNanoseconds: UInt64) {
        startObservationLoop(intervalNanoseconds: intervalNanoseconds)
    }

    func stopObservationForTests() {
        observationTask?.cancel()
        observationTask = nil
        deviceRefreshCoordinatorToken = nil
        let coordinator = deviceRefreshCoordinator
        deviceRefreshCoordinator = nil
        coordinator?.stop()
    }

    /// Testable observation intake. Does not send device commands.
    func applyObservedDevices(_ devices: [ObservedDevice], now: Date = Date()) {
        let isolatedDevices = isolateIdentityObservations(devices)
        let annotatedDevices = isolatedDevices.map { device in
            let historical = historicalIdentityHint(for: device)
            let resolved = MacIdentityResolver.resolve(
                device: device,
                historicalHint: historical)
            var copy = device
            copy.identityResolution = resolved
            copy.modelIdentifier = resolved.primaryModelIdentifier
            copy.modelSource = resolved.sourceSummary.isEmpty
                ? nil : resolved.sourceSummary.joined(separator: "\n")
            copy.modelIsCandidate = resolved.state == .candidates
            copy.modelCandidates = (
                resolved.state == .candidates || resolved.state == .conflict
            ) ? resolved.modelIdentifiers : []
            copy.modelFieldsConflict = resolved.state == .conflict
            // Exact public hardware-table fallback is display-only. It is
            // marked as a candidate and never feeds target binding.
            if copy.modelIdentifier == nil,
               let catalogRecord = MacDeviceCatalog.builtIn.record(
                   cpid: device.chipID, bdid: device.boardID) {
                copy.catalogDisplayName = catalogRecord.displayName
                copy.modelSource =
                    "内置硬件识别库 · \(catalogRecord.chipFamily) · \(catalogRecord.source)"
            }
            return copy
        }
        // Remember only validated model identifiers, keyed by the device's
        // ECID. A generic Mac observation later on the same ECID may reuse it.
        for device in annotatedDevices {
            guard let model = device.modelIdentifier,
                  let identifier = TargetModelCatalog.identifier(from: model),
                  let ecid = device.ecid, !ecid.isEmpty else { continue }
            targetModelByECID[ecid.uppercased()] = identifier
            targetModelSourceByECID[ecid.uppercased()] = device.modelSource
            targetModelCandidateByECID[ecid.uppercased()] = device.modelIsCandidate
            targetModelCapturedAtByECID[ecid.uppercased()] = now
        }
        if observedDevices != annotatedDevices {
            observedDevices = annotatedDevices
        }
        var changed = false
        for device in annotatedDevices {
            let key = device.id
            let port = observedPortKey(for: device)
            if let index = deviceCards.firstIndex(where: { $0.id == key }) {
                if deviceCards[index].device != device || !deviceCards[index].isConnected {
                    deviceCards[index].device = device
                    deviceCards[index].portKey = port
                    deviceCards[index].portLabel = port.flatMap { key in
                        livePorts.first(where: { $0.id == key }).map { label(for: $0) }
                    }
                    deviceCards[index].lastSeen = now
                    deviceCards[index].isConnected = true
                    changed = true
                } else if deviceCards[index].portKey != port {
                    deviceCards[index].portKey = port
                    deviceCards[index].portLabel = port.flatMap { key in
                        livePorts.first(where: { $0.id == key }).map { label(for: $0) }
                    }
                    changed = true
                }
            } else {
                deviceCards.append(ObservedDeviceCard(
                    id: key, device: device, portKey: port,
                    portLabel: port.flatMap { key in
                        livePorts.first(where: { $0.id == key }).map { label(for: $0) }
                    },
                    lastSeen: now, isConnected: true))
                changed = true
            }
            observeActionResolution(device: device, portKey: port)
        }
        for index in deviceCards.indices where !annotatedDevices.contains(where: { $0.id == deviceCards[index].id }) {
            if deviceCards[index].isConnected {
                deviceCards[index].isConnected = false
                changed = true
            }
        }
        updatePortHistory(devices: annotatedDevices, now: now)
        recordConnectionChanges(devices: annotatedDevices, now: now)
        if changed {
            observationMessage = "只读设备观察已更新；不会自动开始日志采集。"
        }
        if let live = selectedLivePort,
           let observed = observedDevice(for: live),
           observed.mode == .dfu,
           pendingAction == nil,
           feedback.semantic == .idle || feedback.semantic == .requestSent {
            feedback = ControlFeedback(
                title: "设备当前在 DFU",
                detail: "Mac · DFU" + (observed.ecid.map { " · ECID \($0)" } ?? "") + "；来自被动 USB 观察。",
                tone: .success)
        }
    }

    private func isolateIdentityObservations(
        _ devices: [ObservedDevice]
    ) -> [ObservedDevice] {
        let previousActive = activeIdentityKeys
        var nextActive = Set<String>()
        let isolated = devices.map { device in
            let key = identityEvidenceKey(device)
            let fingerprint = identityFingerprint(device)
            let wasActive = previousActive.contains(key)
            let changed = identityFingerprints[key] != fingerprint
            let generation: UInt64
            let capturedAt: Date
            if wasActive && !changed {
                generation = identityGenerations[key] ?? 1
                capturedAt = identityCapturedAtByKey[key] ?? Date()
            } else {
                generation = max(1, (identityGenerations[key] ?? 0) + 1)
                capturedAt = Date()
            }
            identityGenerations[key] = generation
            identityFingerprints[key] = fingerprint
            identityCapturedAtByKey[key] = capturedAt
            nextActive.insert(key)
            var copy = device
            copy.connectionGeneration = generation
            copy.observationID = "identity:\(key):\(generation)"
            copy.identityCapturedAt = capturedAt
            return copy
        }
        activeIdentityKeys = nextActive
        return isolated
    }

    private func identityEvidenceKey(_ device: ObservedDevice) -> String {
        if let ecid = device.ecid, !ecid.isEmpty {
            return "ecid:\(ecid.uppercased())"
        }
        if let registryID = device.registryID, !registryID.isEmpty {
            return "registry:\(registryID)"
        }
        return "usb:\(device.locationID):\(device.mode.rawValue):\(device.product)"
    }

    private func identityFingerprint(_ device: ObservedDevice) -> String {
        [
            device.ecid ?? "",
            device.registryID ?? "",
            device.locationID,
            device.mode.rawValue,
            device.product,
            device.vendorID.map(String.init) ?? "",
            device.productID.map(String.init) ?? "",
            device.hardwareCode ?? "",
            device.chipID.map(String.init) ?? "",
            device.boardID.map(String.init) ?? "",
        ].joined(separator: "|")
    }

    private func historicalIdentityHint(
        for device: ObservedDevice
    ) -> HistoricalIdentityHint? {
        guard let ecid = device.ecid, !ecid.isEmpty,
              let model = targetModelByECID[ecid.uppercased()] else {
            return nil
        }
        if let current = device.identityResolution?.primaryModelIdentifier
            ?? device.modelIdentifier,
           current.caseInsensitiveCompare(model) == .orderedSame {
            return nil
        }
        return HistoricalIdentityHint(
            modelIdentifier: model,
            capturedAt: targetModelCapturedAtByECID[ecid.uppercased()] ?? Date(),
            source: targetModelSourceByECID[ecid.uppercased()]
                ?? "同 ECID 历史缓存")
    }

    /// Display-only Layer 2 enrichment. It never changes target binding and
    /// never runs for the T2 online path.
    func applyIPSWBuildManifestCatalog(url: URL) async {
        let records = await IPSWBuildManifestCatalog.resolve(url: url)
        guard !records.isEmpty else {
            ipswBuildManifestRecords = []
            return
        }
        ipswBuildManifestRecords = records
        var changed = false
        for index in observedDevices.indices {
            let device = observedDevices[index]
            guard device.modelIdentifier == nil,
                  let record = records.first(where: {
                      $0.cpid == UInt32(clamping: device.chipID ?? -1)
                          && $0.bdid == UInt32(clamping: device.boardID ?? -1)
                  }) else { continue }
            if let catalogRecord = MacDeviceCatalog.builtIn.record(
                cpid: device.chipID, bdid: device.boardID) {
                observedDevices[index].catalogDisplayName = catalogRecord.displayName
                observedDevices[index].modelSource =
                    "IPSW BuildManifest · \(catalogRecord.chipFamily)"
            } else {
                observedDevices[index].modelSource =
                    "IPSW BuildManifest · DeviceClass \(record.deviceClass)"
            }
            changed = true
        }
        if changed { objectWillChange.send() }
    }

    private func applyReadOnlyModelHints(_ hints: [TargetModelReadOnlyResolver.Hint]) {
        guard !hints.isEmpty else { return }
        let enriched = TargetModelReadOnlyResolver.enrich(observedDevices, hints: hints)
        guard enriched != observedDevices else { return }
        observedDevices = enriched
        for device in enriched {
            if let model = device.modelIdentifier,
               let identifier = TargetModelCatalog.identifier(from: model),
               let ecid = device.ecid, !ecid.isEmpty {
                targetModelByECID[ecid.uppercased()] = identifier
                targetModelSourceByECID[ecid.uppercased()] = device.modelSource ?? "同 ECID 历史缓存"
                targetModelCandidateByECID[ecid.uppercased()] = device.modelIsCandidate
                targetModelCapturedAtByECID[ecid.uppercased()] = Date()
            }
        }
        for index in deviceCards.indices {
            if let device = enriched.first(where: { $0.id == deviceCards[index].id }) {
                deviceCards[index].device = device
            }
        }
    }

    private func observeActionResolution(device: ObservedDevice, portKey: String?) {
        guard let pendingAction, let portKey, portKey == pendingActionPort else { return }
        guard pendingAction == .dfu, device.mode == .dfu else { return }
        RestoreAlertSounds.shared.play(.dfuArrival)
        let kind = device.dfuKind
        let kindNote = kind == .none ? "" : " · \(L10n.t(kind.title))"
        feedback = ControlFeedback(
            title: "设备已进入 DFU",
            detail: "Mac · DFU\(kindNote)" + (device.ecid.map { " · ECID \($0)" } ?? "") + "；来自被动 USB 观察。" + kind.hint,
            tone: .success)
        lastActionLog += "\n[\(timeStampMillis())] observed DFU on \(portKey) ecid=\(device.ecid ?? "—")"
        // R11.24: millisecond evidence for the direct pending-action path. The
        // observation watch may confirm on a later batch; dedup by operation.
        let now = Date().timeIntervalSinceReferenceDate
        if let watch = activeDFUWatch {
            if dfuWatchLoggedConfirmationOperationID != watch.operationID {
                dfuWatchLoggedConfirmationOperationID = watch.operationID
                let scope = watch.evaluation.result == .confirmed
                    ? watch.evaluation.scope.rawValue
                    : DFUConfirmationScope.none.rawValue
                lastActionLog += "\n[\(timeStampMillis())] DFU_CONFIRMED operation=\(watch.operationID.uuidString) port=\(portKey) ecid=\(device.ecid ?? "—") scope=\(scope) evidence_port=\(portKey) click_to_confirm_ms=\(milliseconds(from: watch.clickedAt, to: now)) reason=observed DFU on the pending-action target port"
            }
        } else {
            lastActionLog += "\n[\(timeStampMillis())] DFU_CONFIRMED operation=— port=\(portKey) ecid=\(device.ecid ?? "—") scope=\(DFUConfirmationScope.none.rawValue) evidence_port=\(portKey) click_to_confirm_ms=N/A reason=observed DFU on the pending-action target port"
        }
        self.pendingAction = nil
        self.pendingActionPort = nil
    }

    func calibrationEntry(for live: LiveHostPort) -> PortCalibrationEntry? {
        // Exact controller + PortNumber wins. A RID-only match is accepted only
        // when it is unique among live ports; never merge two controllers by
        // PortNumber alone.
        //
        // R11.32A A2-1：`syntheticDefault` 合成默认行严禁参与任何控制解析
        //（含 legacy RID 命中）；它们只用于展示与「请先校准」提示。
        if let exact = calibration.ports.first(where: {
            $0.controller == live.controller && $0.portNumber == live.portNumber
                && !calibration.isSyntheticDefaultRow($0)
        }) { return exact }
        // R11.31.6（契约 C2）：controller == nil + portNumber != nil 的内置 /
        // 同步行，按 (portNumber, rid) 唯一匹配；livePorts 中该组合必须唯一。
        if let unique = Self.uniqueLegacyControlEntry(for: live,
                                                     ports: calibration.ports,
                                                     livePorts: livePorts),
           !calibration.isSyntheticDefaultRow(unique) {
            return unique
        }
        // Built-in host data wins over legacy RID-only custom rows; otherwise
        // an old row could silently mask the exact host calibration.
        if calibration.builtInSlot(for: live) != nil { return nil }
        let ridMatches = calibration.ports.filter {
            $0.rid == String(live.rid) && !calibration.isSyntheticDefaultRow($0)
        }
        let sameRIDLive = livePorts.filter { $0.rid == live.rid }
        if ridMatches.count == 1 && sameRIDLive.count == 1 { return ridMatches[0] }
        return nil
    }

    func renamePort(_ live: LiveHostPort, to name: String) {
        PortNamingStore.setName(name, for: live.id)
        objectWillChange.send()
    }

    func resetPortName(_ live: LiveHostPort) {
        PortNamingStore.setName(nil, for: live.id)
        objectWillChange.send()
    }

    func setStartupDefaultPort(_ live: LiveHostPort) {
        PortNamingStore.setStartupDefaultKey(live.id)
    }

    func label(for live: LiveHostPort) -> String {
        if let customName = PortNamingStore.name(for: live.id) {
            return customName
        }
        if let custom = calibrationEntry(for: live) { return custom.label }
        if let built = uniquelyMappedBuiltInSlot(for: live) { return built.displayLabel }
        return "控制器 \(live.controller) · 端口 \(live.portNumber)"
    }

    func physicalPortID(for live: LiveHostPort) -> String {
        if let custom = calibrationEntry(for: live) { return custom.physicalPort }
        if let built = uniquelyMappedBuiltInSlot(for: live) { return built.slot }
        return live.id
    }

    func exactCustom(for live: LiveHostPort) -> PortCalibrationEntry? {
        calibration.ports.first {
            $0.controller == live.controller && $0.portNumber == live.portNumber
                && !calibration.isSyntheticDefaultRow($0)
        }
    }

    /// 旧式「仅 RID 命中」兼容分支：`syntheticDefault` 行绝不参与。
    func legacyRIDCustom(for live: LiveHostPort) -> PortCalibrationEntry? {
        guard exactCustom(for: live) == nil, calibration.builtInSlot(for: live) == nil else { return nil }
        let matches = calibration.ports.filter {
            $0.rid == String(live.rid) && !calibration.isSyntheticDefaultRow($0)
        }
        let sameRIDLive = livePorts.filter { $0.rid == live.rid }
        return matches.count == 1 && sameRIDLive.count == 1 ? matches[0] : nil
    }

    func uniquelyMappedBuiltInSlot(for live: LiveHostPort) -> BuiltInSlot? {
        guard let slot = calibration.builtInSlot(for: live),
              let portNumber = slot.portNumber, let rid = slot.rid else { return nil }
        let same = livePorts.filter { $0.portNumber == portNumber && $0.rid == rid }
        // Ambiguous portNumber+RID across controllers is fail-closed: no slot.
        return same.count == 1 ? slot : nil
    }

    func uniquelyMappedAdoptedSlot(for live: LiveHostPort) -> BuiltInSlot? {
        guard let slot = calibration.adoptedSlot(for: live),
              let portNumber = slot.portNumber, let rid = slot.rid else { return nil }
        let same = livePorts.filter { $0.portNumber == portNumber && $0.rid == rid }
        return same.count == 1 ? slot : nil
    }

    func isCompleteUniqueTarget(_ live: LiveHostPort) -> Bool {
        !live.controller.isEmpty && live.portNumber >= 0 && live.rid >= 0
            && livePorts.filter { $0.controller == live.controller && $0.portNumber == live.portNumber }.count == 1
    }

    func isMapped(_ live: LiveHostPort) -> Bool {
        exactCustom(for: live) != nil
            || uniquelyMappedAdoptedSlot(for: live) != nil
            || uniquelyMappedBuiltInSlot(for: live) != nil
            || legacyRIDCustom(for: live) != nil
    }

    var matchedLivePorts: [LiveHostPort] { livePorts.filter { isMapped($0) } }
    var unmatchedLivePorts: [LiveHostPort] { livePorts.filter { !isMapped($0) } }

    /// A disabled calibration row is hidden from the list and must never
    /// remain a control target.
    func isPortEnabled(_ live: LiveHostPort) -> Bool {
        // Check every persisted row, not only the resolver's preferred record:
        // a disabled legacy row must stay hidden even when a built-in slot also
        // matches the same physical port. `syntheticDefault` 行不承担启用语义，
        // 绝不允许它们借启停状态影响真实端口。
        if let exact = calibration.ports.first(where: {
            $0.controller == live.controller && $0.portNumber == live.portNumber
                && !calibration.isSyntheticDefaultRow($0)
        }) { return exact.isEnabled }
        // R11.31.6（契约 C2）：controller == nil + portNumber != nil 且唯一行 → 采用其启用状态。
        if let unique = Self.uniqueLegacyControlEntry(for: live,
                                                     ports: calibration.ports,
                                                     livePorts: livePorts),
           !calibration.isSyntheticDefaultRow(unique) {
            return unique.isEnabled
        }
        let ridMatches = calibration.ports.filter {
            $0.rid == String(live.rid) && !calibration.isSyntheticDefaultRow($0)
        }
        let sameRIDLive = livePorts.filter { $0.rid == live.rid }
        if ridMatches.count == 1 && sameRIDLive.count == 1 {
            return ridMatches[0].isEnabled
        }
        return true
    }

    /// R11.31.6（契约 C2）：在 calibration 行中找唯一一条
    /// `controller == nil && portNumber == live.portNumber && rid == live.rid`
    /// 的行，同时要求 `livePorts` 中该 (portNumber, rid) 组合唯一。
    /// 多命中 / 无命中一律返回 nil（fail-closed）。
    private static func uniqueLegacyControlEntry(
        for live: LiveHostPort,
        ports: [PortCalibrationEntry],
        livePorts: [LiveHostPort]
    ) -> PortCalibrationEntry? {
        // 合成默认行没有 portNumber，本不该命中；这里仍显式排除，保证以后
        // 即使数据膨胀也绝不把合成默认行接进控制链。
        let matches = ports.filter {
            $0.controller == nil
                && $0.portNumber == live.portNumber
                && $0.rid == String(live.rid)
                && ($0.origin ?? .userPersisted).isControlEligible
        }
        guard matches.count == 1 else { return nil }
        let liveMatches = livePorts.filter {
            $0.portNumber == live.portNumber && $0.rid == live.rid
        }
        guard liveMatches.count == 1 else { return nil }
        return matches[0]
    }

    var unassignedDFUTargets: [UnassignedDFUTarget] {
        guard observationAvailability.isCurrent else { return [] }
        return UnassignedDFUDiagnosis.targets(
            devices: observedDevices,
            livePorts: livePorts,
            calibrationPorts: calibration.ports,
            portReadState: hostPortReadState)
    }

    var unassignedDFUObservationFailure: String? {
        if case .failed(let reason) = observationAvailability { return reason }
        return nil
    }

    /// Existing physical port rows that can receive an unassigned DFU/Recovery
    /// location. Synthetic `dfu-<location>` placeholders are not offered:
    /// binding updates a real row and preserves its original RID.
    var candidateExistingPortsForUnassignedLocation: [PortCalibrationEntry] {
        UnassignedDFULocationBinding.candidates(in: calibration.ports)
    }

    /// Binds an observed unassigned DFU/Recovery USB location to an existing
    /// physical port row (for example `left1`) by updating only that row's
    /// location. The original RID, label, side and row identity are preserved and
    /// no synthetic `dfu-<location>` row is appended. Persists through the same
    /// `CalibrationStore.save()` path as every other calibration edit.
    @discardableResult
    func bindUnassignedDFULocation(_ location: String,
                                   toExistingPhysicalPort slot: String) -> Bool {
        guard !actionInFlight else { return false }
        var updatedPorts = calibration.ports
        guard UnassignedDFULocationBinding.bind(
            location: location,
            toExistingPhysicalPort: slot,
            in: &updatedPorts) else {
            calibration.saveMessage = "绑定失败：没有可绑定的现有物理端口“\(slot)”，或该 location 已被其他物理端口占用。"
            return false
        }
        calibration.ports = updatedPorts
        calibration.save()
        let normalized = UnassignedDFULocationBinding.normalizedLocation(location)
        let targetSlot = slot.trimmingCharacters(in: .whitespacesAndNewlines)
        let rid = calibration.ports.first { $0.physicalPort == targetSlot }?.rid ?? ""
        calibration.saveMessage = "已将未归属 location \(normalized) 绑定到现有物理端口 \(targetSlot)，保留原 RID \(rid)。"
        return true
    }

    // MARK: - R11.25 未归属 DFU 绑定入口（UI 只读查询 / 绑定 / 解绑）

    /// 绑定结果：UI 需要区分「没有这一行」「该行不可绑」「location 已被其他行占用」。
    enum UnassignedDFUBindingOutcome: Equatable {
        case bound(slot: String)
        case invalidLocation
        case slotMissing(slot: String)
        case slotNotBindable(slot: String)
        case slotOccupied(bySlot: String)
    }

    /// 当前占用该 USB location 的物理端口行名（只读）。同一 location 命中多行时返回 nil。
    func unassignedDFULocationOwnerSlot(_ location: String) -> String? {
        let normalized = UnassignedDFULocationBinding.normalizedLocation(location)
        guard !normalized.isEmpty else { return nil }
        let owners = calibration.ports.filter { entry in
            !UnassignedDFULocationBinding.isSyntheticPlaceholder(entry)
                && UnassignedDFULocationBinding.normalizedLocation(entry.location) == normalized
        }
        guard owners.count == 1 else { return nil }
        return owners[0].physicalPort
    }

    private func unassignedBindingRIDIsUsable(_ entry: PortCalibrationEntry) -> Bool {
        Int(entry.rid.trimmingCharacters(in: .whitespacesAndNewlines)) != nil
    }

    /// 同 `bindUnassignedDFULocation`，但返回明确原因，供 UI 提示冲突/解绑。
    @discardableResult
    func bindUnassignedDFULocationOutcome(
        _ location: String,
        toExistingPhysicalPort slot: String
    ) -> UnassignedDFUBindingOutcome {
        let normalized = UnassignedDFULocationBinding.normalizedLocation(location)
        let targetSlot = slot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return .invalidLocation }
        guard !targetSlot.isEmpty else { return .slotMissing(slot: targetSlot) }

        let physicalRows = calibration.ports.filter {
            !UnassignedDFULocationBinding.isSyntheticPlaceholder($0)
        }
        let matches = physicalRows.filter {
            $0.physicalPort.trimmingCharacters(in: .whitespacesAndNewlines) == targetSlot
        }
        guard matches.count == 1, let target = matches.first else {
            return .slotMissing(slot: targetSlot)
        }
        guard target.isEnabled, unassignedBindingRIDIsUsable(target) else {
            return .slotNotBindable(slot: targetSlot)
        }
        // 该 location 已被另一行占用：冲突，必须由用户先解除归属。
        if let occupiedBy = physicalRows.first(where: { entry in
            entry.id != target.id
                && UnassignedDFULocationBinding.normalizedLocation(entry.location) == normalized
        }) {
            return .slotOccupied(bySlot: occupiedBy.physicalPort)
        }
        guard !actionInFlight else { return .slotNotBindable(slot: targetSlot) }
        var updatedPorts = calibration.ports
        guard UnassignedDFULocationBinding.bind(
            location: normalized,
            toExistingPhysicalPort: targetSlot,
            in: &updatedPorts) else {
            return .slotNotBindable(slot: targetSlot)
        }
        calibration.ports = updatedPorts
        calibration.save()
        calibration.saveMessage =
            "已将未归属 location \(normalized) 绑定到现有物理端口 \(targetSlot)。"
        return .bound(slot: targetSlot)
    }

    /// 解除该 USB location 的物理端口归属：清空占用行的 location（含旧合成占位行），
    /// 不删除任何物理端口行，也不改动 RID / 标签 / 侧位。
    @discardableResult
    func unbindUnassignedDFULocation(_ location: String) -> Bool {
        let normalized = UnassignedDFULocationBinding.normalizedLocation(location)
        guard !normalized.isEmpty, !actionInFlight else { return false }
        var updatedPorts = calibration.ports
        var changed = false
        for index in updatedPorts.indices {
            guard UnassignedDFULocationBinding.normalizedLocation(
                updatedPorts[index].location) == normalized else { continue }
            if UnassignedDFULocationBinding.isSyntheticPlaceholder(updatedPorts[index]) {
                continue // 合成占位行在下方统一移除
            }
            updatedPorts[index].location = ""
            changed = true
        }
        let before = updatedPorts.count
        updatedPorts.removeAll {
            UnassignedDFULocationBinding.isSyntheticPlaceholder($0)
                && UnassignedDFULocationBinding.normalizedLocation($0.location) == normalized
        }
        changed = changed || before != updatedPorts.count
        guard changed else { return false }
        calibration.ports = updatedPorts
        calibration.save()
        calibration.saveMessage = "已解除 location \(normalized) 的端口归属。"
        return true
    }

    var hiddenDFUTargets: [HiddenDFUTarget] {
        guard observationAvailability.isCurrent else { return [] }
        return observedDevices.compactMap { device in
            guard device.mode == .dfu || device.mode == .recovery,
                  let key = observedPortKey(for: device),
                  let live = livePorts.first(where: { $0.id == key }),
                  !isPortEnabled(live) else { return nil }
            return HiddenDFUTarget(
                device: device,
                portKey: key,
                portLabel: label(for: live))
        }
    }

    @discardableResult
    func setPortEnabled(entryID: UUID, enabled: Bool) -> Bool {
        guard !actionInFlight else { return false }
        let affected = livePorts.filter { calibrationEntry(for: $0)?.id == entryID }
        let ok = calibration.setPortEnabled(entryID: entryID, enabled: enabled)
        guard ok else { return false }
        if !enabled, affected.contains(where: { $0.id == selectedLiveKey }) {
            selectedLiveKey = ""
            calibration.selectedPort = ""
            calibration.save()
        }
        refreshPorts()
        return true
    }

    func enableHiddenPort(_ target: HiddenDFUTarget) {
        guard let live = livePorts.first(where: { $0.id == target.portKey }),
              let entry = calibrationEntry(for: live) else { return }
        _ = setPortEnabled(entryID: entry.id, enabled: true)
    }

    var selectedSourceText: String {
        guard let live = selectedLivePort else { return "未选择端口" }
        if exactCustom(for: live) != nil { return L10n.t("实际采用：自定义校准（controller + PortNumber）") }
        if let overlay = calibration.adoptedOverlay, overlay.source != .builtinExact {
            return "实际采用：\(overlay.sourceSummary)"
        }
        if uniquelyMappedBuiltInSlot(for: live) != nil { return "实际采用：内置主机校准" }
        if legacyRIDCustom(for: live) != nil { return "实际采用：旧式自定义（仅 RID）" }
        return "未匹配"
    }

    var builtInSlotSummary: String {
        guard let port = selectedLivePort else { return "未选择端口" }
        if let custom = calibrationEntry(for: port) {
            return L10n.customCalibrationSummary(label: custom.label, physicalPort: custom.physicalPort)
        }
        if let built = uniquelyMappedBuiltInSlot(for: port) {
            return "内置校准：\(L10n.localizedPortName(built.displayLabel)) · \(built.slot)"
        }
        return "当前端口未匹配内置/自定义校准"
    }

    var selectedCalibration: PortCalibrationEntry? {
        guard let live = selectedLivePort else { return nil }
        return calibrationEntry(for: live)
    }

    var portUsable: Bool {
        guard let live = selectedLivePort else { return false }
        return isCompleteUniqueTarget(live)
    }

    var canControl: Bool { helperAvailable && portUsable && !actionInFlight }
    var canChangePortSelection: Bool { !actionInFlight }
    var recoveryReason: String {
        "恢复模式：向点击时选定的同一主机端口发送 5 次普通重启（0/3/6/9/12 秒，15 秒窗口）；不调用 reboot serial/DVEn。"
    }

    var disabledReason: String {
        if !helperAvailable { return "设备控制调用不可用：\(helperStatusText)" }
        if livePorts.isEmpty { return "未识别到主机物理端口；请刷新端口。" }
        if selectedLivePort == nil { return "请选择唯一的主机物理端口。" }
        if !portUsable { return "端口不可操作：控制器、PortNumber 与 RID 不完整或不唯一。" }
        if actionInFlight { return "请求发送中；本次点击已锁定，不会重复发送。" }
        return ""
    }

    var deviceSummary: String {
        guard let live = selectedLivePort else { return "未识别到设备" }
        return "未识别到设备（无 ECID/DFU 不是进入 DFU 的阻断条件）· \(live.rawTitle)"
    }

    var selectedModelSummary: String {
        if let entry = selectedCalibration,
           let model = calibration.models.first(where: { $0.physicalPort == entry.physicalPort }) {
            return "\(model.model) · \(model.layout) · RID \(model.rid)"
        }
        if let layout = calibration.builtInLayout {
            return L10n.hostModelSummary(host: calibration.hostModel, layout: layout.displayName)
        }
        return "未关联模型校准"
    }

    func refreshPorts() {
        // P1-3：ioreg 读取绝不在主线程同步执行；manual refresh 采用 single-flight，
        // 热插拔风暴下也只允许一个在飞读取，后到的请求被合并。
        guard portRefreshManualTask == nil else {
            // 在飞读取之后必须再补一次，热插拔事件绝不能被吞掉。
            portRefreshAgainAfterInFlight = true
            return
        }
        let handler = hostPortReadHandler
        let persist = persistPortSelection
        portRefreshManualTask = Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .utility) {
                handler?() ?? HostPortReader.readResult()
            }.value
            guard let self else { return }
            self.portRefreshManualTask = nil
            guard !Task.isCancelled else { return }
            self.applyPortReadResult(
                result, persistCalibration: persist)
            if self.portRefreshAgainAfterInFlight {
                self.portRefreshAgainAfterInFlight = false
                self.refreshPorts()
            }
        }
    }

    private func applyPortReadResult(
        _ result: HostPortReader.Result,
        persistCalibration: Bool
    ) {
        switch result {
        case .success(let ports):
            hostPortReadState = .success(at: Date())
            applyDiscoveredPorts(ports, persistCalibration: persistCalibration)
        case .failed(let reason):
            hostPortReadState = .failed(reason: reason, at: Date())
            // A read failure means "unknown now", not an empty host. Preserve
            // the last known port state instead of clearing a usable layout.
            refreshMessage = "主机端口只读刷新失败：\(reason)；保留上次端口状态。"
        }
    }

    private func startPortRefreshLoop(intervalNanoseconds: UInt64) {
        portRefreshTask?.cancel()
        portRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNanoseconds)
                guard !Task.isCancelled, let self else { continue }
                await self.refreshPortsIfSafeForReadOnlyPolling()
            }
        }
    }

    /// Periodic state refresh is display-only. It is skipped while an action is
    /// in flight so a background process cannot retarget or overwrite action
    /// state.
    func refreshPortsIfSafeForReadOnlyPolling() async {
        guard !actionInFlight else { return }
        let handler = hostPortReadHandler
        let result = await Task.detached(priority: .utility) {
            handler?() ?? HostPortReader.readResult()
        }.value
        guard !actionInFlight, !Task.isCancelled else { return }
        applyPortReadResult(result, persistCalibration: persistPortSelection)
    }

    func applyDiscoveredPorts(_ ports: [LiveHostPort], persistCalibration: Bool) {
        if livePorts != ports {
            livePorts = ports
        }
        // R11.31.6（契约 B2）：收到本次开机的真实 livePorts 时，自愈上次开机遗留的
        // 十六进制 controller（保留 portNumber / rid / location / physicalPort / label）；
        // 歧义 / 无命中 fail-closed 不清空。
        if !ports.isEmpty {
            let reconciled = CalibrationStore.reconcileStaleControllers(
                in: calibration.ports, against: ports)
            if reconciled.clearedCount > 0 {
                calibration.ports = reconciled.ports
                if persistCalibration {
                    calibration.save()
                }
                calibration.saveMessage = "已自动修复 \(reconciled.clearedCount) 个端口的跨重启失效 controller 记录"
                    + "（清空为未指定，保留 PortNumber / RID / location）。"
            }
        }
        // R11.32A（A1-2 Wave 2 粘合）：HPM 断开必须先经过 USB/HPM 单调时钟区间仲裁。
        // 合同红线：采样重叠、逆序返回、共享端点、批次不可比时**绝不凭返回时间清卡**；
        // 只有「可归属的移除事件」或「后续完整 USB 快照」才能解冲突。仲裁为
        // `.insufficientEvidence` 时保留设备观察，只把通道灯降级为未知并标「待核对」。
        let usbEvidence: (interval: MonotonicSampleInterval?, devicePortKeys: Set<String>, complete: Bool)
        if let snapshot = lastObservationSnapshot,
           case .success = snapshot.result {
            usbEvidence = (
                snapshot.monotonicInterval,
                Set(observedDevices.compactMap { observedPortKey(for: $0) }),
                true)
        } else {
            // 观察失败/从未观察：没有可归属的 USB 出现证据，区间也未知。
            usbEvidence = (nil, [], false)
        }
        var arbitrationPendingReview = Set<String>()
        let explicitlyDisconnected = Set(
            ports.compactMap { port -> String? in
                guard let link = port.link else { return nil }
                let resolved = HostPortLinkConflictArbiter.resolve(
                    hpm: link.linkState,
                    hpmInterval: link.sampleInterval,
                    usbObservationInterval: usbEvidence.interval,
                    usbSawDevice: usbEvidence.devicePortKeys.contains(port.id),
                    // 结构化移除事件当前由后续完整 USB 快照承担；这里不伪造可归属移除。
                    explicitRemovalEvent: false,
                    usbCompleteSnapshot: usbEvidence.complete)
                switch resolved {
                case .explicitlyDisconnected:
                    return port.id
                case .insufficientEvidence:
                    if usbEvidence.devicePortKeys.contains(port.id) {
                        arbitrationPendingReview.insert(port.id)
                    }
                    return nil
                case .connected:
                    return nil
                }
            })
        if portArbitrationPendingReview != arbitrationPendingReview {
            portArbitrationPendingReview = arbitrationPendingReview
        }
        if !explicitlyDisconnected.isEmpty {
            // The host-port sample is newer than the cached USB observation.
            // Clear the current device immediately; historical cards remain
            // available as "last seen" records.
            let hasDisconnectedObservedDevice = observedDevices.contains { device in
                observedPortKey(for: device).map(explicitlyDisconnected.contains) == true
            }
            if hasDisconnectedObservedDevice {
                observedDevices.removeAll { device in
                    guard let key = observedPortKey(for: device) else { return false }
                    return explicitlyDisconnected.contains(key)
                }
            }
            for index in deviceCards.indices
            where deviceCards[index].isConnected
                && deviceCards[index].portKey.map(explicitlyDisconnected.contains) == true {
                deviceCards[index].isConnected = false
            }
        }
        let matched = livePorts.filter {
            isPortEnabled($0) && isMapped($0) && isCompleteUniqueTarget($0)
        }
        if !actionInFlight {
            let startupPreferred = calibration.selectedPort.isEmpty
                ? (PortNamingStore.startupDefaultKey().flatMap { key in
                    matched.first { $0.id == key }?.id
                } ?? "")
                : calibration.selectedPort
            let resolved = resolvePortSelection(preferred: startupPreferred, matched: matched)
            let newSelection = resolved ?? ""
            if selectedLiveKey != newSelection {
                selectedLiveKey = newSelection
            }
            if let resolved, persistCalibration, calibration.selectedPort != resolved {
                calibration.selectedPort = resolved
                calibration.save()
            }
            if selectedLiveKey.isEmpty, persistCalibration,
               let entry = calibration.ports.first(where: {
                   $0.physicalPort == calibration.selectedPort
               }), !entry.isEnabled {
                calibration.selectedPort = ""
                calibration.save()
            }
            if let resolved, !resolved.isEmpty, feedback.semantic == .idle,
               let selected = livePorts.first(where: { $0.id == resolved }),
               isCompleteUniqueTarget(selected), portUsable {
                let ready = ControlFeedback(title: "目标端口已就绪",
                                            detail: L10n.readyPortDetail(label(for: selected)),
                                            tone: .neutral)
                if feedback != ready {
                    feedback = ready
                }
            }
        }
        let newRefreshMessage: String
        if livePorts.isEmpty {
            newRefreshMessage = "未识别到主机 AppleHPM 端口。"
        } else {
            newRefreshMessage = "已读取 \(livePorts.count) 个主机物理端口；控制器+PortNumber+RID 唯一定位。"
        }
        if refreshMessage != newRefreshMessage {
            refreshMessage = newRefreshMessage
        }
        var newMappingNote = ""
        if calibration.builtInLayout == nil {
            newMappingNote = "主机 \(calibration.hostModel) 没有匹配的内置校准；可选择自定义端口校准。"
        } else if calibration.builtInLayout?.partial == true {
            newMappingNote = "内置布局为部分校准；未关联槽位不自动推断。"
        }
        let builtMatches = matched.compactMap { calibration.builtInSlot(for: $0) }
        let duplicated = Dictionary(grouping: builtMatches, by: { $0.slot }).filter { $0.value.count > 1 }
        if !duplicated.isEmpty {
            newMappingNote = "内置布局映射冲突：\(duplicated.keys.sorted().joined(separator: ", "))；请检查端口，不自动执行。"
        }
        if calibration.builtInLayout != nil {
            let legacy = calibration.ports.filter { $0.controller == nil && $0.portNumber == nil }
            if !legacy.isEmpty {
                newMappingNote += (newMappingNote.isEmpty ? "" : "\n") + L10n.legacyRIDNote(legacy.count)
            }
        }
        if !unmatchedLivePorts.isEmpty {
            newMappingNote += (newMappingNote.isEmpty ? "" : "\n") + L10n.unmatchedPortsNote(unmatchedLivePorts.map { "RID \($0.rid)" }.joined(separator: ", "))
        }
        if selectedLiveKey.isEmpty && !livePorts.isEmpty && !actionInFlight {
            newMappingNote += (newMappingNote.isEmpty ? "" : "\n") + "未自动选择端口：没有唯一可确认的端口，需要人工确认。不会按列表顺序猜测。"
        }
        // R11.32A A2-1：把「合成默认行不参与控制」的边界显式告知操作者，
        // 而不是让端口看起来可用、点击却失败。
        let hasSyntheticOnlyMatch = livePorts.contains { live in
            guard !isMapped(live) else { return false }
            return calibration.ports.contains {
                $0.rid == String(live.rid) && calibration.isSyntheticDefaultRow($0)
            }
        }
        if hasSyntheticOnlyMatch {
            newMappingNote += (newMappingNote.isEmpty ? "" : "\n")
                + "合成默认行不参与控制解析：请先完成本机端口校准或加载已验证布局。"
        }
        if mappingNote != newMappingNote {
            mappingNote = newMappingNote
        }
    }

    func resolvePortSelection(preferred: String, matched: [LiveHostPort]) -> String? {
        if let preferredLive = matched.first(where: { $0.id == preferred }),
           matched.filter({ $0.id == preferred }).count == 1 {
            return preferredLive.id
        }
        if !preferred.isEmpty {
            if let legacy = calibration.ports.first(where: { $0.physicalPort == preferred }) {
                // R11.32A A2-1：合成默认行严禁参与启动选择解析（包括只按
                // RID 命中的旧兼容分支）。未知机型首次启动必须人工确认/校准。
                if !calibration.isSyntheticDefaultRow(legacy) {
                    let exact = matched.filter {
                        $0.controller == legacy.controller && $0.portNumber == legacy.portNumber
                    }
                    if exact.count == 1 { return exact[0].id }
                    // R11.31.6（契约 C1）：controller == nil 且 portNumber != nil 的内置 /
                    // 同步行，按 (portNumber, rid) 唯一匹配；多命中仍 fail-closed。
                    if legacy.controller == nil, let portNumber = legacy.portNumber,
                       let rid = Int(legacy.rid) {
                        let byControl = matched.filter {
                            $0.portNumber == portNumber && $0.rid == rid
                        }
                        if byControl.count == 1 { return byControl[0].id }
                    }
                    if legacy.controller == nil && legacy.portNumber == nil,
                       let rid = Int(legacy.rid) {
                        let byRID = matched.filter { $0.rid == rid }
                        if byRID.count == 1 { return byRID[0].id }
                    }
                }
            }
            // Preferred was set but missed: do not replace with the first remaining port.
            return nil
        }
        if let layout = calibration.builtInLayout {
            var uniqueHits: [LiveHostPort] = []
            for slot in layout.slots {
                guard let portNumber = slot.portNumber, let rid = slot.rid else { continue }
                let hits = matched.filter { $0.portNumber == portNumber && $0.rid == rid }
                if hits.count == 1 { uniqueHits.append(hits[0]) }
            }
            let uniqueIDs = Set(uniqueHits.map(\.id))
            if uniqueIDs.count == 1, let only = uniqueHits.first { return only.id }
        }
        if matched.count == 1 { return matched[0].id }
        return nil
    }

    func selectPort(_ live: LiveHostPort) {
        if actionInFlight {
            // Fail-closed: do not retarget or overwrite in-flight feedback (C-011).
            lastActionLog += "\n[\(timeStampMillis())] ignored port selection during in-flight action; frozen target unchanged"
            return
        }
        guard isMapped(live), isPortEnabled(live), isCompleteUniqueTarget(live) else {
            feedback = ControlFeedback(title: "未选择端口",
                                       detail: "端口身份不完整或不唯一，已拒绝选择。不会按列表顺序猜测。",
                                       tone: .warning)
            return
        }
        selectedLiveKey = live.id
        calibration.selectedPort = live.id
        if persistPortSelection { calibration.save() }
        feedback = ControlFeedback(title: portSwitchFeedbackTitle(for: live),
                                   detail: "采集会话不会被清空；执行时使用当前端口/控制器/RID。")
    }

    func refreshHelper() async {
        helperStatusText = "正在查询…"
        let hadHelperWarning = feedback.title == "设备控制调用不可用"
        let response: HelperResponse
        if let requestHandler {
            response = await requestHandler(.status, "", -1, -1, UUID().uuidString)
        } else {
            response = await client.request(action: .status)
        }
        helperAvailable = response.ok && response.reason == "READY"
        helperVersion = response.helperVersion
        helperStatusText = helperAvailable
            ? "已连接 · \(response.helperVersion)"
            : "不可用 · \(humanReason(response.reason))"
        if !helperAvailable {
            feedback = ControlFeedback(
                title: "设备控制调用不可用",
                detail: helperStatusText,
                tone: .warning)
        } else if hadHelperWarning {
            // Helper management can recover the connection while the window is
            // open. Do not leave the old red "Helper unavailable" card until
            // the operator happens to click another control.
            feedback = .idle
        }
    }

    /// R11.26: adopt the persisted timing profile. This only changes the
    /// waiting window of the next「进入 DFU」; it never sends a command, never
    /// changes the target port and is a no-op while a send is in flight.
    func applyDFUTimingProfile(_ profile: DFUTimingProfile) {
        guard dfuTimingProfile != profile else { return }
        dfuTimingProfile = profile
        guard !actionInFlight else { return }
        lastActionLog += "\n[\(timeStampMillis())] dfu-timing profile=\(profile.rawValue) inter_shot_ms=\(Int((profile.interShotSeconds * 1000).rounded())) observation_ceiling_ms=\(Int((profile.observationCeilingSeconds * 1000).rounded())) max_shots=\(profile.maxShotCount)"
    }

    func performDFU() { performDFUSequence() }
    func performReboot() { performSingle(.reboot, title: "重启") }

    /// R11.31.20（B2）：自动重启的唯一发送入口（目标为**冻结绑定**的三元组）。
    ///
    /// 安全契约（plan §5.1）：
    /// - 完全 fail-closed：三元组必须在 `livePorts` 中唯一命中，`live.id` 必须等于
    ///   冻结的 `expectedLivePortID`，且 `isMapped` / `isPortEnabled` /
    ///   `isCompleteUniqueTarget` 全真，`canControl == true` 且无在飞动作；
    /// - **sender ECID 必须与本端口关联观测设备的真实 ECID 唯一匹配**：
    ///   `expectedECID` 经 `ECIDIdentity` 规范化后，冻结端口上的观测设备必须唯一
    ///   且真实 ECID 完全一致；缺失 / 空 / 不一致 / 多台一律拒发（绝不猜测）；
    /// - **只发送一次、绝不重试**；`false` 表示未发送或未确认提交；
    /// - 不读取界面当前选中端口（所有参数来自调用方冻结绑定）。
    /// - 返回 `true` 仅代表 Helper 已提交请求，**不代表目标机已开机**。
    func performReboot(
        controller: String,
        portNumber: Int,
        rid: Int,
        expectedECID: String,
        expectedLivePortID: String
    ) async -> Bool {
        // R11.31.20b（P1-3）：连点 / 自动+手动并发互斥，在飞时第二次调用直接拒发。
        guard canControl, !actionInFlight, !rebootRequestInFlight else {
            return false
        }
        guard let canonicalECID = ECIDIdentity(hex: expectedECID)?.canonicalHex
        else {
            return false
        }
        let matches = livePorts.filter {
            $0.controller == controller
                && $0.portNumber == portNumber
                && $0.rid == rid
        }
        guard matches.count == 1,
              let live = matches.first,
              live.id == expectedLivePortID,
              isMapped(live),
              isPortEnabled(live),
              isCompleteUniqueTarget(live) else {
            return false
        }
        guard senderECIDMatchesFrozenPort(
            live: live, canonicalECID: canonicalECID) else {
            return false
        }
        rebootRequestInFlight = true
        defer { rebootRequestInFlight = false }
        let requestID = UUID().uuidString
        lastActionLog += "\n[\(timeStampMillis())] auto-reboot → controller \(controller) port \(portNumber) RID \(rid) request=\(requestID)"
        let response = await sendRequest(
            action: .reboot,
            controller: controller,
            portNumber: portNumber,
            rid: rid,
            requestID: requestID)
        let dispatched = response.ok && response.dispatchTruth == "REQUEST_SENT"
        lastActionLog += "\n[\(timeStampMillis())] auto-reboot request=\(requestID) dispatch=\(response.dispatchTruth)"
        return dispatched
    }

    /// R11.31.20b（P1-3）：sender ECID 与冻结端口唯一匹配（fail-closed）。
    ///
    /// 优先使用 `PortAssociationResolver`（与本模型 UI 同一端口关联逻辑）：
    /// 该端口上必须**恰好一台**观测设备，且其可解析的真实 ECID 等于冻结 ECID。
    /// 关联无法定位时，退化为全表唯一 ECID 匹配，且同一 USB location 上不得
    /// 出现第二台设备（含 ECID 缺失）——缺失/空/不一致一律拒绝。
    private func senderECIDMatchesFrozenPort(
        live: LiveHostPort,
        canonicalECID: String
    ) -> Bool {
        let portDevices = observedDevices.filter {
            observedPortKey(for: $0) == live.id
        }
        if !portDevices.isEmpty {
            guard portDevices.count == 1, let observed = portDevices.first else {
                return false
            }
            return Self.observedECIDMatches(
                observed, canonicalECID: canonicalECID)
        }
        let matching = observedDevices.filter {
            Self.observedECIDMatches($0, canonicalECID: canonicalECID)
        }
        guard matching.count == 1, let observed = matching.first else {
            return false
        }
        let sameLocation = observedDevices.filter {
            $0.locationID == observed.locationID
        }
        return !sameLocation.isEmpty && sameLocation.allSatisfy {
            Self.observedECIDMatches($0, canonicalECID: canonicalECID)
        }
    }

    private static func observedECIDMatches(
        _ device: ObservedDevice,
        canonicalECID: String
    ) -> Bool {
        guard let raw = device.ecid, !raw.isEmpty,
              let identity = ECIDIdentity(hex: raw) else {
            return false
        }
        return identity.canonicalHex.caseInsensitiveCompare(canonicalECID)
            == .orderedSame
    }

    func performRecoveryMode() {
        // Product entry for the Owner-verified 1720 five-reboot sequence.
        // Keep the 1720 implementation unchanged: 0/3/6/9/12, same frozen
        // physical target, five attempts, stop-pending behavior.
        performTestBootOptionsTriple()
    }

    func performRecovery() { performRecoveryMode() }

    /// Test-only hypothesis: three ordinary reboot requests to the clicked
    /// physical port at 0, 1.5, and 3.0 seconds. No serial/DVEn command.
    /// Running the group again does not open a second group.
    func performTestBootOptionsTriple() {
        if bootOptionsTestActive {
            feedback = ControlFeedback(
                title: "测试组运行中",
                detail: "本次点击不会另开一组；等待五次尝试结束或停止尚未发起的请求。",
                tone: .working)
            return
        }
        guard canControl, let live = selectedLivePort, isCompleteUniqueTarget(live) else {
            feedback = ControlFeedback(
                title: "未发送",
                detail: disabledReason.isEmpty ? "主机侧无法唯一定位所选物理端口；未换口、未广播。" : disabledReason,
                tone: .warning)
            return
        }
        let target = DFUSequenceTarget(controller: live.controller,
                                       portNumber: live.portNumber, rid: live.rid)
        let groupID = UUID()
        let generation = beginActionFlight()
        activeAction = "恢复模式"
        pendingAction = nil
        pendingActionPort = live.id
        bootOptionsTestGroupID = groupID
        bootOptionsTestTarget = target
        bootOptionsTestPortKey = live.id
        bootOptionsEarlyStopConfirmed = false
        bootOptionsTestStartedAt = Date()
        bootOptionsTestAttempted = 0
        bootOptionsTestActive = true
        bootOptionsTestCanStop = true
        bootOptionsTestStopRequested = false
        bootOptionsTestStoppedForTarget = false
        bootOptionsTestStarted = [false, false, false, false, false]
        bootOptionsTestFinished = [false, false, false, false, false]
        bootOptionsTestCancelled = [false, false, false, false, false]
        bootOptionsTestStatusText = "已尝试 0/5"
        lastActionLog = "[\(timeStampMillis())] test-boot group=\(groupID) target=\(target.controller)/\(target.portNumber)/\(target.rid) schedule=0,3,6,9,12s window=15s"
        feedback = ControlFeedback(
            title: "恢复模式进行中",
            detail: "固定同一端口，0/3/6/9/12 秒各一次普通重启；15 秒窗口结束；不调用 reboot serial/DVEn，不自动宣告恢复。",
            tone: .working)
        let offsets: [TimeInterval] = [0, 3, 6, 9, 12]
        let count = bootOptionsTestStarted.count
        bootOptionsTestTasks = (0..<count).map { index in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wait = self.bootOptionsTestStartedAt.addingTimeInterval(offsets[index]).timeIntervalSinceNow
                if wait > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                }
                guard self.bootOptionsTestActive,
                      self.bootOptionsTestGroupID == groupID,
                      self.isCurrentAction(generation) else { return }
                if Task.isCancelled {
                    self.bootOptionsMarkCancelled(index, groupID: groupID)
                    return
                }
                await self.bootOptionsDispatch(index: index, groupID: groupID, generation: generation)
            }
        }
        bootOptionsTestCompletionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let deadline = self.bootOptionsTestStartedAt.addingTimeInterval(15)
            let wait = deadline.timeIntervalSinceNow
            if wait > 0 {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
            guard self.bootOptionsTestActive,
                  self.bootOptionsTestGroupID == groupID,
                  self.isCurrentAction(generation) else { return }
            self.bootOptionsFinalizeIfDone(groupID: groupID, deadlineReached: true)
        }
    }

    /// Stop only children that have not reached the backend. In-flight calls
    /// are allowed to finish; no cancellation is sent to the device.
    func stopPendingBootOptionsTest() {
        guard bootOptionsTestActive, let groupID = bootOptionsTestGroupID else { return }
        bootOptionsTestStopRequested = true
        for index in 0..<bootOptionsTestStarted.count where !bootOptionsTestStarted[index]
            && !bootOptionsTestFinished[index]
            && !bootOptionsTestCancelled[index] {
            bootOptionsTestTasks.indices.contains(index) ? bootOptionsTestTasks[index].cancel() : ()
            bootOptionsTestCancelled[index] = true
        }
        bootOptionsTestCanStop = false
        bootOptionsTestStatusText = "已停止尚未发起的请求"
        lastActionLog += "\n[\(timeStampMillis())] test-boot stop-pending group=\(groupID)"
        bootOptionsFinalizeIfDone(groupID: groupID)
    }

    private func bootOptionsTargetStillUnique(_ target: DFUSequenceTarget) -> Bool {
        livePorts.filter {
            $0.controller == target.controller
                && $0.portNumber == target.portNumber
                && $0.rid == target.rid
        }.count == 1
    }

    private func bootOptionsDispatch(index: Int, groupID: UUID, generation: UInt64) async {
        guard bootOptionsTestActive,
              bootOptionsTestGroupID == groupID,
              isCurrentAction(generation) else { return }
        if Task.isCancelled {
            bootOptionsMarkCancelled(index, groupID: groupID)
            return
        }
        guard let target = bootOptionsTestTarget else { return }
        guard bootOptionsTargetStillUnique(target) else {
            bootOptionsTestStoppedForTarget = true
            bootOptionsTestStatusText = "已停止：主机侧无法唯一定位原端口"
            lastActionLog += "\n[\(timeStampMillis())] test-boot STOP target-not-unique \(target.controller)/\(target.portNumber)/\(target.rid)"
            for i in 0..<bootOptionsTestStarted.count where !bootOptionsTestStarted[i] && !bootOptionsTestFinished[i] && !bootOptionsTestCancelled[i] {
                bootOptionsTestTasks[i].cancel()
                bootOptionsTestCancelled[i] = true
            }
            bootOptionsTestCanStop = false
            bootOptionsFinalizeIfDone(groupID: groupID)
            return
        }
        bootOptionsTestStarted[index] = true
        bootOptionsTestAttempted += 1
        bootOptionsTestStatusText = "已尝试 \(bootOptionsTestAttempted)/\(bootOptionsTestStarted.count)"
        bootOptionsTestCanStop = (0..<bootOptionsTestStarted.count).contains { !bootOptionsTestStarted[$0] && !bootOptionsTestFinished[$0] && !bootOptionsTestCancelled[$0] }
        let requestID = UUID().uuidString
        let dispatchedAt = Date()
        lastActionLog += "\n[\(timeStampMillis(dispatchedAt))] test-boot attempt=\(index + 1)/\(bootOptionsTestStarted.count) backend_start request=\(requestID) target=\(target.controller)/\(target.portNumber)/\(target.rid)"
        let response = await sendRequest(action: .reboot,
                                         controller: target.controller,
                                         portNumber: target.portNumber,
                                         rid: target.rid,
                                         requestID: requestID)
        guard bootOptionsTestActive,
              bootOptionsTestGroupID == groupID,
              isCurrentAction(generation) else { return }
        bootOptionsTestFinished[index] = true
        bootOptionsTestCanStop = (0..<bootOptionsTestStarted.count).contains { !bootOptionsTestStarted[$0] && !bootOptionsTestFinished[$0] && !bootOptionsTestCancelled[$0] }
        let receipt = BackendActionReceipt.parse(stdout: response.stdout)
        lastActionLog += "\n[\(timeStampMillis())] test-boot attempt=\(index + 1)/\(bootOptionsTestStarted.count) result request=\(requestID) dispatch=\(response.dispatchTruth) exit=\(response.exitCode.map(String.init) ?? "—") status=\(receipt?.status ?? "UNKNOWN") reason=\(response.reason) stdout=\(response.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) stderr=\(response.stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
        bootOptionsFinalizeIfDone(groupID: groupID)
    }

    private func bootOptionsMarkCancelled(_ index: Int, groupID: UUID) {
        guard bootOptionsTestActive, bootOptionsTestGroupID == groupID, !bootOptionsTestStarted[index] else { return }
        bootOptionsTestCancelled[index] = true
        bootOptionsFinalizeIfDone(groupID: groupID)
    }

    private func bootOptionsFinalizeIfDone(groupID: UUID, deadlineReached: Bool = false) {
        guard bootOptionsTestActive, bootOptionsTestGroupID == groupID else { return }
        let count = bootOptionsTestStarted.count
        let done = (0..<count).allSatisfy { bootOptionsTestFinished[$0] || bootOptionsTestCancelled[$0] }
        guard done else { return }
        if !deadlineReached && !bootOptionsTestStopRequested && !bootOptionsTestStoppedForTarget {
            let deadline = bootOptionsTestStartedAt.addingTimeInterval(15)
            if Date() < deadline { return }
        }
        bootOptionsTestActive = false
        bootOptionsTestCanStop = false
        bootOptionsTestTasks = []
        bootOptionsTestCompletionTask?.cancel()
        bootOptionsTestCompletionTask = nil
        actionInFlight = false
        activeAction = ""
        inFlightWorkTask = nil
        pendingAction = nil
        pendingActionPort = nil
        if bootOptionsTestStoppedForTarget {
            bootOptionsTestStatusText = "已停止：主机侧无法唯一定位原端口"
            feedback = ControlFeedback(
                title: "已停止：主机侧无法唯一定位原端口",
                detail: "已尝试 \(bootOptionsTestAttempted)/\(count)；未换口、未广播。",
                tone: .warning)
        } else if bootOptionsTestAttempted == count {
            bootOptionsTestStatusText = "恢复模式请求已完成"
            feedback = ControlFeedback(
                title: "恢复模式请求已完成",
                detail: "已尝试 \(count)/\(count)；15 秒窗口结束；固定原端口；不自动宣告已进入恢复模式。",
                tone: .warning)
        } else {
            bootOptionsTestStatusText = "已停止尚未发起的请求"
            feedback = ControlFeedback(
                title: "已停止尚未发起的请求",
                detail: "已尝试 \(bootOptionsTestAttempted)/\(count)；未发起的请求已取消，未换口、未广播。",
                tone: .warning)
        }
    }

    private func performDFUSequence(experimentArm: DFUExperimentArm? = nil) {
        guard canControl, let live = selectedLivePort, isCompleteUniqueTarget(live) else {
            feedback = ControlFeedback(title: "未发送", detail: disabledReason.isEmpty ? "端口身份不完整或不唯一，已拒绝发送。" : disabledReason, tone: .warning)
            return
        }
        let generation = beginActionFlight()
        activeAction = "进入 DFU"
        pendingAction = .dfu
        pendingActionPort = live.id
        let sequenceID = UUID().uuidString
        let target = DFUSequenceTarget(controller: live.controller,
                                       portNumber: live.portNumber, rid: live.rid)
        // R11.22B: a stale cached snapshot must not become the watch baseline.
        if let snapshot = lastObservationSnapshot,
           Date().timeIntervalSince(snapshot.readCompletedAt) > 1.0 {
            refreshObservedDevices()
        } else if lastObservationSnapshot == nil {
            refreshObservedDevices()
        }
        let started = Date()
        // R11.24 Arm 0: record-only context. The send path below is the
        // unchanged legacy two-send sequence; no extra command is ever sent.
        if let experimentArm {
            dfuExperimentContext = DFUExperimentContext(
                arm: experimentArm,
                targetPortKey: live.id,
                clickedAt: started.timeIntervalSinceReferenceDate)
            dfuExperimentRoundGeneration = generation
        }
        dfuWindowRecheckedECIDs = []
        beginDFUObservationWatch(for: live, startedAt: started)
        // R11.26/R11.27: the normal button follows the persisted timing profile;
        // the R11.24 experiment arms keep their locked 1.5s baseline scheduler.
        // The guided profile's window is the empirical 4.0s reboot→DFU wait.
        let guidedProfile = experimentArm == nil
            && dfuTimingProfile.sendsRebootFirst
        let interShotWindow: TimeInterval
        if experimentArm != nil {
            interShotWindow = experimentSequenceDelaySeconds
        } else if guidedProfile {
            interShotWindow = dfuTimingProfile.rebootToDFUWaitSeconds
        } else {
            interShotWindow = sequenceDelaySeconds
        }
        let plannedSecond = started.addingTimeInterval(interShotWindow)
        feedback = ControlFeedback(title: "双发序列进行中",
                                   detail: "\(label(for: live)) · RID \(live.rid)；固定两次，不换口、不重试。",
                                   tone: .working)
        lastActionLog = "[\(timeStampMillis(started))] sequence=\(sequenceID) start=\(timeStampMillis(started)) plannedSecond=\(timeStampMillis(plannedSecond)) target=\(target.controller)/\(target.portNumber)/\(target.rid)"
        inFlightWorkTask = Task { @MainActor in
            let timeoutTask = startSendTimeoutWatch(generation: generation)
            let historySlot = uniquelyMappedBuiltInSlot(for: live)?.slot
            let sendDFU: DFUSequenceRunner.Send = { requestID, frozenTarget in
                let response = await self.sendRequest(action: .dfu,
                                       controller: frozenTarget.controller,
                                       portNumber: frozenTarget.portNumber,
                                       rid: frozenTarget.rid,
                                       requestID: requestID)
                if response.ok && response.dispatchTruth == "REQUEST_SENT", let historySlot {
                    await MainActor.run {
                        self.portHistory.recordDFUSend(slotID: historySlot, operationID: sequenceID, sentAt: Date())
                    }
                }
                return response
            }
            // R11.27: the window probe is an independent read-only 100ms sampler.
            // It no longer depends on the 1.0s refresh coordinator's settled frame
            // nor on "exactly one device on the port" (the R11.26 0/9 root cause).
            let windowSampler = DFUWindowSampler(
                probe: await self.makeDFUWindowProbe(for: live))
            let result: DFUSequenceResult
            if guidedProfile {
                let runner = DFUSequenceRunner(
                    sendReboot: { requestID, frozenTarget in
                        await self.sendRequest(action: .reboot,
                                               controller: frozenTarget.controller,
                                               portNumber: frozenTarget.portNumber,
                                               rid: frozenTarget.rid,
                                               requestID: requestID)
                    },
                    delaySeconds: interShotWindow,
                    send: sendDFU)
                result = await runner.runRebootGuided(
                    sequenceID: sequenceID, target: target,
                    startedAt: started, profile: dfuTimingProfile)
            } else {
                let runner = DFUSequenceRunner(delaySeconds: interShotWindow, send: sendDFU)
                windowSampler.start(intervalSeconds: 0.1,
                                    durationSeconds: interShotWindow + 0.8)
                let earlyStop: DFUSequenceRunner.EarlyStop = {
                    windowSampler.status.confirmed
                }
                result = await runner.run(
                    sequenceID: sequenceID, target: target,
                    startedAt: started, profile: dfuTimingProfile,
                    earlyStop: earlyStop)
                windowSampler.stop()
            }
            let probeStatus = guidedProfile
                ? (confirmed: false, ticks: 0,
                   blockReason: "guided profile: the DFU shot is the second command")
                : windowSampler.status
            timeoutTask.cancel()
            guard isCurrentAction(generation) else {
                lastActionLog += "\n[\(timeStampMillis())] ignored late response req1=\(result.first.requestID) dispatch=\(result.first.response.dispatchTruth) req2=\(result.second.requestID) dispatch=\(result.second.response.dispatchTruth)"
                return
            }
            actionInFlight = false
            activeAction = ""
            let first = result.first
            let second = result.second
            noteDFUWatchDispatches(first: first, second: second)
            lastActionLog += "\n" + dfuAttemptDiagnostic("req1", event: first)
            lastActionLog += "\n" + dfuAttemptDiagnostic("req2", event: second)
            lastActionLog += "\n" + dfuTimingSummaryLine(
                result: result, startedAt: started,
                live: live,
                probeTicks: probeStatus.ticks,
                probeBlockReason: probeStatus.blockReason)
            let attempted = [first.attempted, second.attempted].filter { $0 }.count
            let backendCalls = [first.backendCalled, second.backendCalled].filter { $0 }.count
            let confirmed = [first.backendConfirmedSubmit, second.backendConfirmedSubmit].filter { $0 }.count
            let reasons = [first.response.reason, second.response.reason]
                .filter { !$0.isEmpty }.joined(separator: " / ")
            let observedDFU = observedDevice(for: live)?.mode == .dfu
            if observedDFU {
                feedback = ControlFeedback(title: "观察到 DFU",
                                           detail: "被动 USB 观察已看到 DFU；这不等于恢复/刷机成功。",
                                           tone: .success)
            } else {
                let title: String
                if attempted == 0 {
                    title = "未尝试"
                } else if confirmed > 0 {
                    title = "后端确认提交 · 结果未确认"
                } else if backendCalls > 0 && [first, second].contains(where: { $0.backendReceipt?.reason == "DFU_COMMAND_FAILED" }) {
                    title = "DFU 命令返回失败 · 设备结果未确认"
                } else if backendCalls > 0 {
                    title = "已尝试 · 后端未确认提交"
                } else {
                    title = "已尝试 · 结果未知"
                }
                feedback = ControlFeedback(
                    title: title,
                    detail: "已尝试 \(attempted)/2；后端调用 \(backendCalls)/2；后端确认提交 \(confirmed)/2；不认定设备成功。\(reasons)",
                    tone: attempted > 0 ? .warning : .failure)
            }
            pendingAction = nil
            pendingActionPort = nil
            if let watch = activeDFUWatch,
               watch.evaluation.result != .requestSent {
                reconcileDFUWatchFeedback(
                    operationID: watch.operationID,
                    evaluation: watch.evaluation)
            }
            if let experimentArm {
                let now = Date()
                let nowSeconds = now.timeIntervalSinceReferenceDate
                let sentShots = [first.attempted, second.attempted].filter { $0 }.count
                let sendStop: DFUExperimentSendStop
                if sentShots == 0 {
                    sendStop = .notStarted
                } else if second.attempted {
                    sendStop = .secondShotSent
                } else {
                    sendStop = .earlyStopConfirmed
                }
                let timeline = DFUExperimentTimeline(
                    arm: experimentArm,
                    targetPortKey: live.id,
                    clickedAt: started.timeIntervalSinceReferenceDate,
                    rebootRequestedAt: nil,
                    reconnectObservedAt: nil,
                    readyAt: nil,
                    firstShotAt: first.attempted
                        ? first.dispatchedAt.timeIntervalSinceReferenceDate : nil,
                    secondShotAt: second.attempted
                        ? second.dispatchedAt.timeIntervalSinceReferenceDate : nil,
                    confirmedAt: nil,
                    endedAt: nil,
                    outcome: .undetermined,
                    sendStop: sendStop,
                    observationEnd: .observationCeiling,
                    actualTargetPorts: sentShots > 0 ? [live.id] : [],
                    endReason: "send phase completed")
                pendingDFUExperimentTimeline = timeline
                dfuExperimentContext = nil
                dfuExperimentRoundGeneration = nil
                if let watch = activeDFUWatch {
                    if watch.evaluation.result == .confirmed {
                        flushPendingDFUExperimentTimeline(
                            outcome: .confirmed,
                            observationEnd: .confirmedThisCycle,
                            confirmAt: watch.evaluation.evidenceTime,
                            endedAt: nowSeconds,
                            endReason: "confirmed before the send phase completed")
                    }
                    // Otherwise the observation-terminal hook appends the
                    // summary when the 15.0s window confirms or expires.
                } else {
                    flushPendingDFUExperimentTimeline(
                        outcome: .undetermined,
                        observationEnd: .cancelled,
                        confirmAt: nil,
                        endedAt: nowSeconds,
                        endReason: "observation watch unavailable at send-phase end")
                }
            }
        }
    }

    /// R11.26: one millisecond summary line per「进入 DFU」send phase.
    ///
    /// `click_to_confirm_ms` prefers the passive watch's device evidence time
    /// (when this cycle is already confirmed) over the probe's detection time;
    /// an unconfirmed round stays `N/A` instead of a fabricated number.
    private func dfuTimingSummaryLine(
        result: DFUSequenceResult,
        startedAt: Date,
        live: LiveHostPort,
        probeTicks: Int,
        probeBlockReason: String
    ) -> String {
        let clickedAt = startedAt.timeIntervalSinceReferenceDate
        var evidenceConfirmMs: Double?
        if let watch = activeDFUWatch,
           watch.evaluation.result == .confirmed,
           let evidenceTime = watch.evaluation.evidenceTime {
            evidenceConfirmMs = (evidenceTime - clickedAt) * 1000
        }
        let kind = observedDevices.first {
            $0.isDFUClass && observedPortKey(for: $0) == live.id
        }?.dfuKind
            ?? observedDevices.first(where: { $0.isDFUClass })?.dfuKind
            ?? .none
        let timing = result.timing
            .withClickToConfirmMs(evidenceConfirmMs)
            .withProbeDiagnostics(ticks: probeTicks, blockReason: probeBlockReason)
        return "[\(timeStampMillis())] \(timing.summaryLine()) dfu_kind=\(kind.rawValue)"
    }

    /// R11.27: frozen-target baseline for the read-only fast window probe.
    ///
    /// R11.29: `reader` lets the caller supply a *fresh* read-only snapshot
    /// taken at click time. The method is `async` on purpose: the production
    /// default read runs in `Task.detached`, so a synchronous `ioreg` child
    /// process can never block the `@MainActor` click path again.
    func makeDFUWindowProbe(
        for live: LiveHostPort,
        reader: (() async -> ObservedDeviceReadSnapshot)? = nil
    ) async -> DFUWindowProbe {
        // R11.29 A2: the baseline must be a FRESH read-only snapshot taken at
        // click time. The cached `observedDevices` is exactly what leaked a
        // previous round's ECID into the baseline (E3).
        let snapshot = await readDFUWindowBaselineSnapshot(override: reader)
        let freshDevices: [ObservedDevice]
        let source: DFUWindowProbe.BaselineSource
        switch snapshot.result {
        case let .success(devices):
            freshDevices = devices
            source = .fresh
        case .failed:
            freshDevices = []
            source = .unavailable
        }

        // R11.29 A1: resolve the target port's locations through the RID-based
        // resolver. The legacy filter compared `controller`/`portNumber`, which
        // are nil on this machine's calibration rows, so it always yielded an
        // empty set and blocked every no-device round at "no location evidence".
        var locations = Set(
            calibration.ports
                .filter {
                    PortAssociationResolver.resolve(
                        locationID: $0.location,
                        calibratedPorts: calibration.ports,
                        livePorts: livePorts) == live.id
                }
                .map(\.location))
        // Additive: keep any location that the live snapshot itself attributes
        // to this port, so hosts without matching calibration rows don't regress.
        for device in freshDevices where observedPortKey(for: device) == live.id {
            locations.insert(device.locationID)
        }

        let onPort = freshDevices.filter { observedPortKey(for: $0) == live.id }
        // A3: only devices that were ALREADY DFU may block on identity. A merely
        // connected Mac shares its ECID with the later DFU node (E1).
        let identityKeys = Set(
            onPort.filter { $0.isDFUClass }.compactMap { $0.ecid ?? $0.registryID })
        let wasDFU = onPort.contains { $0.isDFUClass }
        // A3: ECIDs seen on the target port at click, in ANY mode, used as an
        // allowlist so a swapped target can still never early-stop.
        let targetECIDs = Set(onPort.compactMap { $0.ecid })
        return DFUWindowProbe(
            targetPortKey: live.id,
            targetLocationKeys: locations,
            baselineIdentityKeys: identityKeys,
            baselineWasDFU: wasDFU,
            baselineTargetECIDs: targetECIDs,
            baselineSource: source)
    }

    /// R11.29: resolve the click-time baseline without ever blocking the main
    /// actor on `ioreg`. Order: explicit caller override → injected seam
    /// (tests / fixtures) → detached fresh read-only snapshot (production).
    /// The real-time read-only semantics and `PortAssociationResolver` RID
    /// reverse lookup are unchanged; only the thread that waits changed.
    private func readDFUWindowBaselineSnapshot(
        override: (() async -> ObservedDeviceReadSnapshot)?
    ) async -> ObservedDeviceReadSnapshot {
        if let override { return await override() }
        if let seam = dfuWindowBaselineReader { return await seam() }
        return await Task.detached(priority: .userInitiated) {
            ObservedDeviceReader.readSnapshotWithTimeout(timeout: 1.2)
        }.value
    }

    private func dfuAttemptDiagnostic(_ label: String, event: DFUSequenceEvent) -> String {
        let receipt = event.backendReceipt
        let status = receipt?.status ?? "UNKNOWN"
        let send = receipt?.sendPerformed.map { $0 ? "true" : "false" } ?? "UNKNOWN"
        let exit = event.response.exitCode.map(String.init) ?? "—"
        return "[\(timeStampMillis(event.dispatchedAt))] \(label)=\(event.requestID) attempted=\(event.attempted) backend_called=\(event.backendCalled) confirmed_submit=\(event.backendConfirmedSubmit) dispatch=\(event.response.dispatchTruth) exit=\(exit) status=\(status) send_performed=\(send) reason=\(event.response.reason) stdout=\(event.response.stdout) stderr=\(event.response.stderr)"
    }

    private func performSingle(_ action: HelperAction, title: String) {
        guard canControl, let live = selectedLivePort, isCompleteUniqueTarget(live) else {
            feedback = ControlFeedback(title: "未发送", detail: disabledReason.isEmpty ? "端口身份不完整或不唯一，已拒绝发送。" : disabledReason, tone: .warning)
            return
        }
        let generation = beginActionFlight()
        activeAction = title
        pendingAction = action
        pendingActionPort = live.id
        let requestID = UUID().uuidString
        let frozen = DFUSequenceTarget(controller: live.controller,
                                       portNumber: live.portNumber, rid: live.rid)
        feedback = ControlFeedback(title: "请求发送中",
                                   detail: "\(label(for: live)) · RID \(live.rid)；只发送一次，不重试。",
                                   tone: .working)
        lastActionLog = "[\(timeStampMillis())] \(title) → controller \(frozen.controller) port \(frozen.portNumber) RID \(frozen.rid) request=\(requestID)"
        inFlightWorkTask = Task { @MainActor in
            let timeoutTask = startSendTimeoutWatch(generation: generation)
            let response = await sendRequest(action: action,
                                             controller: frozen.controller,
                                             portNumber: frozen.portNumber,
                                             rid: frozen.rid,
                                             requestID: requestID)
            timeoutTask.cancel()
            guard isCurrentAction(generation) else {
                lastActionLog += "\n[\(timeStampMillis())] ignored late response request=\(requestID) dispatch=\(response.dispatchTruth) reason=\(response.reason)"
                return
            }
            actionInFlight = false
            activeAction = ""
            let reason = humanReason(response.reason)
            if response.ok && response.dispatchTruth == "REQUEST_SENT" {
                feedback = ControlFeedback(title: "请求已发送 · 结果未确认",
                                           detail: "Helper 已提交请求；设备是否进入目标模式未确认。\(reason)",
                                           tone: .warning, semantic: .requestSent)
                lastActionLog += "\n[\(timeStampMillis())] request=\(requestID) dispatch=REQUEST_SENT exit=\(response.exitCode.map(String.init) ?? "—")"
            } else if action == .recovery {
                // Helper maps a non-zero backend exit with empty stderr to
                // BACKEND_FAILED. The backend's phase/reason is in stdout; use
                // it instead of treating every non-zero exit as NOT_DISPATCHED.
                let diagnosis = RecoveryFailurePresentation.make(for: response)
                feedback = ControlFeedback(title: diagnosis.title,
                                           detail: diagnosis.sentence,
                                           tone: diagnosis.isDispatched == false ? .failure : .warning)
                lastActionLog += "\n[\(timeStampMillis())] \(diagnosis.technical)"
                pendingAction = nil
                pendingActionPort = nil
            } else {
                feedback = ControlFeedback(title: "未发送/失败", detail: reason, tone: .failure)
                lastActionLog += "\n[\(timeStampMillis())] request=\(requestID) dispatch=NOT_DISPATCHED reason=\(response.reason)"
                pendingAction = nil
                pendingActionPort = nil
            }
        }
    }

    private func beginActionFlight() -> UInt64 {
        invalidateDFUObservationWatch()
        actionGeneration += 1
        actionInFlight = true
        return actionGeneration
    }

    private func isCurrentAction(_ generation: UInt64) -> Bool {
        generation == actionGeneration
    }

    private func startSendTimeoutWatch(generation: UInt64) -> Task<Void, Never> {
        let timeout = sendTimeout
        return Task { @MainActor in
            let nanos = UInt64(max(timeout, 0) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            unlockAfterSendTimeout(generation: generation)
        }
    }

    private func unlockAfterSendTimeout(generation: UInt64) {
        guard isCurrentAction(generation), actionInFlight else { return }
        terminateDFUObservationWatch()
        actionGeneration += 1
        actionInFlight = false
        activeAction = ""
        pendingAction = nil
        pendingActionPort = nil
        inFlightWorkTask?.cancel()
        inFlightWorkTask = nil
        // R11.24: a send timeout ends any unfinished experiment round without
        // any further device command.
        if let context = dfuExperimentContext {
            dfuExperimentContext = nil
            dfuExperimentRoundGeneration = nil
            let now = Date().timeIntervalSinceReferenceDate
            let timeline = DFUExperimentTimeline(
                arm: context.arm,
                targetPortKey: context.targetPortKey,
                clickedAt: context.clickedAt,
                rebootRequestedAt: context.rebootRequestedAt,
                reconnectObservedAt: context.reconnectObservedAt,
                readyAt: context.readyAt,
                firstShotAt: context.firstShotAt,
                secondShotAt: context.secondShotAt,
                confirmedAt: nil,
                endedAt: nil,
                outcome: .undetermined,
                sendStop: .notStarted,
                observationEnd: .cancelled,
                actualTargetPorts: [],
                endReason: "send timeout before the experiment round completed")
            finishDFUExperimentTimeline(
                timeline,
                outcome: .undetermined,
                sendStop: .notStarted,
                observationEnd: .cancelled,
                confirmAt: nil,
                endedAt: now,
                endReason: "send timeout before the experiment round completed",
                generation: nil)
        } else {
            flushPendingDFUExperimentTimeline(
                outcome: .undetermined,
                observationEnd: .cancelled,
                confirmAt: nil,
                endedAt: Date().timeIntervalSinceReferenceDate,
                endReason: "send timeout before the experiment round completed")
        }
        feedback = ControlFeedback(title: "请求超时，结果未确认",
                                   detail: "Helper 未在时限内返回；未认定设备成功。界面已解锁，可再次操作。迟到的响应将被忽略。尚未发出的后续发送已取消。",
                                   tone: .failure)
        lastActionLog += "\n[\(timeStampMillis())] SEND_TIMEOUT generation=\(generation) unlocked pending-second-cancelled-if-any"
    }

    private func beginDFUObservationWatch(
        for live: LiveHostPort,
        startedAt: Date
    ) {
        let baseline = currentDFUBaseline(for: live)
        dfuWatchLoggedConfirmationOperationID = nil
        dfuWatchLoggedEndOperationID = nil
        activeDFUWatch = DFUObservationWatch(
            operationID: UUID(),
            targetPortKey: live.id,
            clickedAt: startedAt.timeIntervalSinceReferenceDate,
            baseline: baseline,
            windowSeconds: dfuObservationWindowSeconds,
            maxBaselineAgeSeconds: dfuObservationMaxBaselineAgeSeconds)
    }

    private func currentDFUBaseline(
        for live: LiveHostPort
    ) -> DFUObservationBatch? {
        guard let snapshot = lastObservationSnapshot else { return nil }
        let isValid: Bool
        switch snapshot.result {
        case .success:
            isValid = true
        case .failed:
            isValid = false
        }
        let matching = observedDevices.filter {
            observedPortKey(for: $0) == live.id
        }
        let distinctECIDs = Set(
            matching.compactMap(\.ecid).map {
                $0.uppercased()
            })
        guard matching.count <= 1, distinctECIDs.count <= 1 else {
            return DFUObservationBatch(
                batchID: snapshot.batchID,
                readStartedAt: snapshot.readStartedAt.timeIntervalSinceReferenceDate,
                readCompletedAt: snapshot.readCompletedAt.timeIntervalSinceReferenceDate,
                isValid: false,
                portKey: live.id,
                mode: .unknown,
                ecid: nil,
                registryID: nil)
        }
        let device = matching.first
        return DFUObservationBatch(
            batchID: snapshot.batchID,
            readStartedAt: snapshot.readStartedAt.timeIntervalSinceReferenceDate,
            readCompletedAt: snapshot.readCompletedAt.timeIntervalSinceReferenceDate,
            isValid: isValid,
            portKey: live.id,
            mode: device.map { dfuObservationMode($0.mode) } ?? .absent,
            ecid: device?.ecid,
            registryID: device?.registryID,
            dfuKind: device?.dfuKind ?? .none)
    }

    private func consumeDFUObservation(
        devices: [ObservedDevice],
        snapshot: ObservedDeviceReadSnapshot
    ) {
        guard var watch = activeDFUWatch else { return }
        var batches = devices.map { device in
            DFUObservationBatch(
                batchID: snapshot.batchID,
                readStartedAt: snapshot.readStartedAt.timeIntervalSinceReferenceDate,
                readCompletedAt: snapshot.readCompletedAt.timeIntervalSinceReferenceDate,
                isValid: true,
                portKey: observedPortKey(for: device),
                mode: dfuObservationMode(device.mode),
                ecid: device.ecid,
                registryID: device.registryID,
                dfuKind: device.dfuKind)
        }
        if !batches.contains(where: { $0.portKey == watch.targetPortKey }) {
            batches.append(DFUObservationBatch(
                batchID: snapshot.batchID,
                readStartedAt: snapshot.readStartedAt.timeIntervalSinceReferenceDate,
                readCompletedAt: snapshot.readCompletedAt.timeIntervalSinceReferenceDate,
                isValid: true,
                portKey: watch.targetPortKey,
                mode: .absent,
                ecid: nil,
                registryID: nil,
                dfuKind: .none))
        }
        for batch in batches {
            _ = watch.observe(batch)
        }
        activeDFUWatch = watch
        bootOptionsCheckRecoveryEarlyStop()
        if let candidate = devices.first(where: {
            $0.productID == 0x1881 && !($0.ecid ?? "").isEmpty
        }),
           let ecid = candidate.ecid,
           DFU1881RecheckPolicy.shouldRecheck(
            productID: candidate.productID,
            ecid: ecid,
            alreadyRechecked: dfuWindowRecheckedECIDs.contains(ecid),
            insideWindow: DFU1881RecheckPolicy.isInsideWindow(
                now: Date().timeIntervalSinceReferenceDate,
                clickedAt: watch.clickedAt,
                windowSeconds: watch.windowSeconds)) {
            dfuWindowRecheckedECIDs.insert(ecid)
            Task { [weak self] in
                _ = await TargetModelReadOnlyResolver
                    .bootedStateForActiveWatch(ecid: ecid)
                await MainActor.run { self?.refreshObservedDevices() }
            }
        }
        if watch.evaluation.result != .requestSent {
            reconcileDFUWatchFeedback(
                operationID: watch.operationID,
                evaluation: watch.evaluation)
            logDFUWatchTerminal(
                operationID: watch.operationID,
                targetPortKey: watch.targetPortKey,
                clickedAt: watch.clickedAt,
                evaluation: watch.evaluation,
                at: Date().timeIntervalSinceReferenceDate,
                terminal: false)
        }
    }

    private func bootOptionsCheckRecoveryEarlyStop() {
        guard bootOptionsTestActive,
              !bootOptionsEarlyStopConfirmed,
              let groupID = bootOptionsTestGroupID,
              let target = bootOptionsTestTarget,
              let portKey = bootOptionsTestPortKey,
              let snapshot = lastObservationSnapshot else { return }
        let matching = observedDevices.filter { observedPortKey(for: $0) == portKey }
        guard matching.count == 1, let device = matching.first else { return }
        let submitted = Set(bootOptionsTestStarted.indices.filter {
            bootOptionsTestStarted[$0]
        })
        let observedAt = snapshot.readCompletedAt.timeIntervalSinceReferenceDate
        let clickedAt = bootOptionsTestStartedAt.timeIntervalSinceReferenceDate
        guard RecoverySequencePolicy.shouldEarlyStop(
            targetPortKey: portKey,
            targetECID: targetECIDForRecoveryBoundTarget(),
            candidatePortKey: observedPortKey(for: device),
            candidateECID: device.ecid,
            mode: device.mode,
            observedAt: observedAt,
            clickedAt: clickedAt,
            alreadySubmittedIndices: submitted) else { return }
        bootOptionsEarlyStopConfirmed = true
        for index in RecoverySequencePolicy.remainingUnsentIndices(
            confirmedIndex: 1, alreadySubmittedIndices: submitted)
        where bootOptionsTestTasks.indices.contains(index) {
            bootOptionsTestTasks[index].cancel()
            bootOptionsTestCancelled[index] = true
        }
        bootOptionsTestStatusText = RecoverySequencePolicy.recoveryConfirmation(
            sentRequests: submitted.count, earlyStop: true, matched: true)
        lastActionLog += "\n[\(timeStampMillis())] recovery early-stop group=\(groupID) requested=\(submitted.count) unsubmitted-cancelled"
        feedback = ControlFeedback(
            title: "已确认进入 Recovery",
            detail: "仅取消尚未发出的后续重启计划；已提交的重启请求保持真实记录。",
            tone: .success)
        bootOptionsFinalizeIfDone(groupID: groupID)
    }

    private func targetECIDForRecoveryBoundTarget() -> String? {
        observedDevices.first {
            observedPortKey(for: $0) == bootOptionsTestPortKey
        }?.ecid
    }

    private func consumeFailedDFUObservation(
        snapshot: ObservedDeviceReadSnapshot
    ) {
        guard var watch = activeDFUWatch else { return }
        _ = watch.observe(DFUObservationBatch(
            batchID: snapshot.batchID,
            readStartedAt: snapshot.readStartedAt.timeIntervalSinceReferenceDate,
            readCompletedAt: snapshot.readCompletedAt.timeIntervalSinceReferenceDate,
            isValid: false,
            portKey: watch.targetPortKey,
            mode: .unknown,
            ecid: nil,
            registryID: nil))
        activeDFUWatch = watch
    }

    private func noteDFUWatchDispatches(
        first: DFUSequenceEvent,
        second: DFUSequenceEvent
    ) {
        guard var watch = activeDFUWatch else { return }
        let events = [first, second].filter(\.attempted)
        guard !events.isEmpty else {
            let evaluation = watch.finalize()
            activeDFUWatch = watch
            reconcileDFUWatchFeedback(
                operationID: watch.operationID,
                evaluation: evaluation)
            logDFUWatchTerminal(
                operationID: watch.operationID,
                targetPortKey: watch.targetPortKey,
                clickedAt: watch.clickedAt,
                evaluation: evaluation,
                at: Date().timeIntervalSinceReferenceDate,
                terminal: true)
            activeDFUWatch = nil
            return
        }
        for event in events {
            _ = watch.noteDispatch(
                requestID: event.requestID,
                dispatchedAt: event.dispatchedAt.timeIntervalSinceReferenceDate,
                confirmedSubmit: event.backendConfirmedSubmit,
                responseAt: event.finishedAt.timeIntervalSinceReferenceDate)
        }
        activeDFUWatch = watch
        if watch.evaluation.result != .requestSent {
            reconcileDFUWatchFeedback(
                operationID: watch.operationID,
                evaluation: watch.evaluation)
        }
        if let earliest = events.map(\.dispatchedAt).min() {
            scheduleDFUWatchExpiry(
                operationID: watch.operationID,
                earliestDispatch: earliest)
        }
    }

    private func scheduleDFUWatchExpiry(
        operationID: UUID,
        earliestDispatch: Date
    ) {
        dfuWatchExpiryTask?.cancel()
        let deadline = earliestDispatch.addingTimeInterval(
            dfuObservationWindowSeconds)
        dfuWatchExpiryTask = Task { @MainActor [weak self] in
            let delay = max(0, deadline.timeIntervalSinceNow)
            if delay > 0 {
                try? await Task.sleep(
                    nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            self?.expireDFUObservationWatch(operationID: operationID)
        }
    }

    private func expireDFUObservationWatch(operationID: UUID) {
        guard var watch = activeDFUWatch,
              watch.operationID == operationID else { return }
        let now = Date().timeIntervalSinceReferenceDate
        let evaluation = watch.expireIfNeeded(at: now)
        activeDFUWatch = watch
        reconcileDFUWatchFeedback(
            operationID: operationID,
            evaluation: evaluation)
        logDFUWatchTerminal(
            operationID: watch.operationID,
            targetPortKey: watch.targetPortKey,
            clickedAt: watch.clickedAt,
            evaluation: evaluation,
            at: now,
            terminal: true)
        activeDFUWatch = nil
        dfuWatchExpiryTask = nil
    }

    private func invalidateDFUObservationWatch() {
        dfuWatchExpiryTask?.cancel()
        dfuWatchExpiryTask = nil
        activeDFUWatch = nil
        // R11.24: a newer action supersedes an unfinished experiment round.
        // Record the cancelled round exactly once; never send another command.
        guard dfuExperimentContext != nil || pendingDFUExperimentTimeline != nil else {
            return
        }
        let now = Date().timeIntervalSinceReferenceDate
        if let context = dfuExperimentContext {
            dfuExperimentContext = nil
            dfuExperimentRoundGeneration = nil
            let timeline = DFUExperimentTimeline(
                arm: context.arm,
                targetPortKey: context.targetPortKey,
                clickedAt: context.clickedAt,
                rebootRequestedAt: context.rebootRequestedAt,
                reconnectObservedAt: context.reconnectObservedAt,
                readyAt: context.readyAt,
                firstShotAt: context.firstShotAt,
                secondShotAt: context.secondShotAt,
                confirmedAt: nil,
                endedAt: nil,
                outcome: .undetermined,
                sendStop: .notStarted,
                observationEnd: .cancelled,
                actualTargetPorts: [],
                endReason: "cancelled by a newer action")
            finishDFUExperimentTimeline(
                timeline,
                outcome: .undetermined,
                sendStop: .notStarted,
                observationEnd: .cancelled,
                confirmAt: nil,
                endedAt: now,
                endReason: "cancelled by a newer action",
                generation: nil)
        } else {
            flushPendingDFUExperimentTimeline(
                outcome: .undetermined,
                observationEnd: .cancelled,
                confirmAt: nil,
                endedAt: now,
                endReason: "cancelled by a newer action")
        }
    }

    private func terminateDFUObservationWatch(at date: Date = Date()) {
        guard var watch = activeDFUWatch else { return }
        _ = watch.noteActionTerminal(
            at: date.timeIntervalSinceReferenceDate)
        activeDFUWatch = nil
        dfuWatchExpiryTask?.cancel()
        dfuWatchExpiryTask = nil
    }

    private func reconcileDFUWatchFeedback(
        operationID: UUID,
        evaluation: DFUEvaluation
    ) {
        guard activeDFUWatch?.operationID == operationID else { return }
        switch evaluation.result {
        case .requestSent:
            feedback = ControlFeedback(
                title: "请求已发送 · 观察中",
                detail: "只读观察进行中；尚未确认设备进入 DFU。只读确认不会解锁按钮或改变发送链。",
                tone: .working,
                semantic: .requestSent)
        case .observed:
            feedback = ControlFeedback(
                title: "观察到 DFU · 结果未确认",
                detail: "只读观察看到 DFU；本次命令因果或设备身份尚未确认。",
                tone: .warning)
        case .confirmed where evaluation.scope == .sameDevice:
            if evaluation.currentTargetState == .dfu {
                let observedECID = selectedLivePort
                    .flatMap { observedDevice(for: $0) }?.ecid
                let ecid = observedECID.map { "（ECID \($0)）" } ?? ""
                feedback = ControlFeedback(
                    title: "已确认进入 DFU · 同一设备",
                    detail: "本次请求后，同一设备已进入 DFU\(ecid)；这不代表 Restore 成功。",
                    tone: .success)
            } else {
                feedback = ControlFeedback(
                    title: "已确认进入 DFU · 同一设备",
                    detail: "本次操作已确认进入 DFU；当前端口未观察到 DFU。",
                    tone: .success)
            }
        case .confirmed:
            feedback = ControlFeedback(
                title: "已确认该端口出现 DFU · 设备身份未确认",
                detail: "本次请求后，该物理端口出现 DFU；具体设备身份未确认。",
                tone: .success)
        case .unknown:
            feedback = ControlFeedback(
                title: "结果未确认 · 观察窗口结束",
                detail: "未获得足以确认本次操作进入 DFU 的完整证据。",
                tone: .warning)
        }
    }

    // MARK: - R11.24 DFU phase-1 experiment channel (Arm 0/1/2)

    /// Independent experiment entry point. It never replaces `performDFU()`:
    /// the normal button keeps the untouched legacy two-send behaviour.
    /// - Parameters:
    ///   - arm: experiment arm
    ///   - explicitlyAuthorized: Arm 2's explicit confirmation for the single
    ///     `0x105` reboot. Ignored by Arm 0/1.
    @MainActor
    func performDFUExperiment(
        arm: DFUExperimentArm,
        explicitlyAuthorized: Bool = false
    ) {
        if arm == .arm0Baseline {
            guard canControl, let live = selectedLivePort,
                  isCompleteUniqueTarget(live) else {
                feedback = ControlFeedback(
                    title: "未发送",
                    detail: disabledReason.isEmpty
                        ? "端口身份不完整或不唯一，已拒绝发送。" : disabledReason,
                    tone: .warning)
                lastActionLog = "[\(timeStampMillis())] dfu-experiment arm=\(arm.rawValue) result=not-sent reason=target-not-ready"
                return
            }
            // Control recording only: reuse the legacy 1.5s two-shot sequence
            // exactly as the normal button does. No extra command is sent.
            performDFUSequence(experimentArm: arm)
            return
        }
        guard canControl, let live = selectedLivePort,
              isCompleteUniqueTarget(live) else {
            feedback = ControlFeedback(
                title: "未发送",
                detail: disabledReason.isEmpty
                    ? "端口身份不完整或不唯一，已拒绝发送。" : disabledReason,
                tone: .warning)
            lastActionLog = "[\(timeStampMillis())] dfu-experiment arm=\(arm.rawValue) result=not-sent reason=target-not-ready"
            return
        }
        let authorized = DFUExperimentPolicy.canRequestReboot(
            arm: arm,
            explicitlyAuthorized: explicitlyAuthorized,
            sentTimingShots: 0,
            rebootAlreadyRequested: false)
        if arm == .arm2PathARebootThenDFU && !authorized {
            feedback = ControlFeedback(
                title: "未发送",
                detail: "Arm 2 需要显式授权后才会先发送 1 次重启（0x105）；本次未发送任何请求。",
                tone: .warning)
            lastActionLog = "[\(timeStampMillis())] dfu-experiment arm=\(arm.rawValue) result=not-sent reason=explicit-authorization-required"
            return
        }
        let config = dfuExperimentConfig
        if let snapshot = lastObservationSnapshot,
           Date().timeIntervalSince(snapshot.readCompletedAt) > 1.0 {
            refreshObservedDevices()
        } else if lastObservationSnapshot == nil {
            refreshObservedDevices()
        }
        let started = Date()
        let startedAt = started.timeIntervalSinceReferenceDate
        let generation = beginActionFlight()
        activeAction = arm == .arm2PathARebootThenDFU
            ? "进入 DFU（实验 Arm 2）" : "进入 DFU（实验 Arm 1）"
        pendingAction = nil
        pendingActionPort = nil
        let target = DFUSequenceTarget(controller: live.controller,
                                       portNumber: live.portNumber, rid: live.rid)
        let baseline = dfuExperimentBaseline(for: live, clickedAt: startedAt)
        let attachment = DFUExperimentAttachment(
            targetPortKey: live.id,
            targetECID: baseline.targetECID,
            targetRID: live.rid)
        dfuWindowRecheckedECIDs = []
        if arm.sendsRebootFirst {
            // Arm 2 arms its passive watch only after a clear same-port
            // reconnect. Until then the generic watch reconcile ("结果未确认 ·
            // 观察窗口结束") must not overwrite the 等待 <端口> 重连 feedback.
        } else {
            beginDFUObservationWatch(for: live, startedAt: started)
        }
        dfuExperimentRoundGeneration = generation
        dfuExperimentContext = DFUExperimentContext(
            arm: arm,
            targetPortKey: live.id,
            clickedAt: startedAt)
        lastActionLog = "[\(timeStampMillis(started))] dfu-experiment arm=\(arm.rawValue) start target=\(target.controller)/\(target.portNumber)/\(target.rid) authorization=\(explicitlyAuthorized ? "explicit" : "none") reboot_first=\(arm.sendsRebootFirst) inter_shot_s=\(config.interShotSeconds(for: arm)) reconnect_timeout_s=\(config.arm2ReconnectTimeoutSeconds) observation_ceiling_s=\(config.sharedObservationCeilingSeconds) max_timing_shots=\(arm.maxTimingShotCount) baseline_target_in_dfu=\(baseline.targetWasAlreadyDFU)"
        lastActionLog += "\n[\(timeStampMillis())] dfu-experiment baseline port=\(live.id) ecid=\(baseline.targetECID ?? "—") known_dfu_keys=\(baseline.knownDFUIdentityKeys.sorted().joined(separator: ","))"
        feedback = ControlFeedback(
            title: arm == .arm2PathARebootThenDFU
                ? "实验 Arm 2 · 准备重启" : "实验 Arm 1 · 准备发送",
            detail: "本通道最多发送 2 次 0x106；固定目标端口，不换口、不广播、不补枪。",
            tone: .working)
        inFlightWorkTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runDFUExperiment(
                arm: arm,
                live: live,
                target: target,
                baseline: baseline,
                attachment: attachment,
                startedAt: startedAt,
                generation: generation)
        }
    }

    /// Passive baseline for the experiment attribution policy: the only legal
    /// "before the click" snapshot.
    private func dfuExperimentBaseline(
        for live: LiveHostPort,
        clickedAt: TimeInterval
    ) -> DFUExperimentBaseline {
        let matching = observedDevices.filter {
            observedPortKey(for: $0) == live.id
        }
        let targetDevice = matching.count == 1 ? matching.first : nil
        let knownKeys = Set(observedDevices.compactMap { device -> String? in
            guard device.mode == .dfu else { return nil }
            return dfuIdentityKey(device)
        })
        return DFUExperimentBaseline(
            takenAt: clickedAt,
            targetPortKey: live.id,
            targetWasAlreadyDFU: targetDevice?.mode == .dfu,
            targetECID: targetDevice?.ecid,
            knownDFUIdentityKeys: knownKeys)
    }

    private func dfuIdentityKey(_ device: ObservedDevice) -> String? {
        if let ecid = normalizedDFUECID(device.ecid) {
            return "ecid:\(ecid)"
        }
        if let registryID = device.registryID?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !registryID.isEmpty {
            return "registry:\(registryID.uppercased())"
        }
        return nil
    }

    private func normalizedDFUECID(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        return normalized.isEmpty ? nil : normalized
    }

    /// Arm 2 disconnect window feedback. The port name comes from the existing
    /// `label(for:)` path and is translated through `L10n.t`.
    private func dfuReconnectWaitTitle(for live: LiveHostPort) -> String {
        L10n.t("等待\(label(for: live))重连")
    }

    /// A different device identity showing up on the frozen target port during
    /// the Arm 2 disconnect window means the round must end before any 0x106.
    private func dfuExperimentSwapSuspected(
        matching: [ObservedDevice],
        attachment: DFUExperimentAttachment,
        baseline: DFUExperimentBaseline
    ) -> Bool {
        guard matching.count == 1, let device = matching.first else {
            return false
        }
        let targetECID = normalizedDFUECID(
            attachment.targetECID ?? baseline.targetECID)
        let observedECID = normalizedDFUECID(device.ecid)
        if let targetECID {
            guard let observedECID else { return false }
            return observedECID != targetECID
        }
        guard let key = dfuIdentityKey(device) else { return false }
        return baseline.knownDFUIdentityKeys.contains(key)
    }

    /// Reconnected on the same port but ownership cannot be proven.
    private func dfuExperimentOwnershipUnclear(
        matching: [ObservedDevice],
        attachment: DFUExperimentAttachment,
        baseline: DFUExperimentBaseline,
        sawDisconnect: Bool
    ) -> Bool {
        guard sawDisconnect else { return false }
        if matching.count > 1 { return true }
        guard let device = matching.first else { return false }
        let targetECID = normalizedDFUECID(
            attachment.targetECID ?? baseline.targetECID)
        if targetECID != nil {
            // A known baseline identity needs a matching ECID to prove the
            // same device; a reconnected node without an ECID is unclear.
            return normalizedDFUECID(device.ecid) == nil
        }
        return dfuIdentityKey(device) == nil
    }

    /// Arm 1 / Arm 2 timing-shot state machine. All device commands go through
    /// the frozen target only; the armed maximum is two 0x106 and one 0x105
    /// (Arm 2 only, after explicit authorization).
    private func runDFUExperiment(
        arm: DFUExperimentArm,
        live: LiveHostPort,
        target: DFUSequenceTarget,
        baseline: DFUExperimentBaseline,
        attachment: DFUExperimentAttachment,
        startedAt: TimeInterval,
        generation: UInt64
    ) async {
        let config = dfuExperimentConfig
        let tick = max(dfuExperimentTickSeconds, 0.001)
        var timeline = DFUExperimentTimeline(
            arm: arm,
            targetPortKey: live.id,
            clickedAt: startedAt,
            rebootRequestedAt: nil,
            reconnectObservedAt: nil,
            readyAt: nil,
            firstShotAt: nil,
            secondShotAt: nil,
            confirmedAt: nil,
            endedAt: nil,
            outcome: .undetermined,
            sendStop: .notStarted,
            observationEnd: .cancelled,
            actualTargetPorts: [],
            endReason: "started")
        var phase: DFUExperimentPhase = arm.sendsRebootFirst
            ? .awaitingRebootReconnect(portKey: live.id)
            : .timingShots
        var waitingForReconnect = arm.sendsRebootFirst
        var sentTimingShots = 0
        var sendStop: DFUExperimentSendStop?
        var rebootRequestedAt: TimeInterval?
        var reconnectObservedAt: TimeInterval?
        var readyAt: TimeInterval?
        var sawDisconnect = false
        var attemptedAnyShot = false
        var attemptedAnyCommand = false
        var submittedAnyShot = false
        var evaluation = DFUExperimentEvaluation.none(reason: "no observation yet")
        var lastLoggedAttribution: DFUExperimentAttribution?
        var tickIndex = 0

        func nowSeconds() -> TimeInterval {
            Date().timeIntervalSinceReferenceDate
        }

        func note(_ line: String) {
            lastActionLog += "\n[\(timeStampMillis())] dfu-experiment \(line)"
        }

        func targetDevices() -> [ObservedDevice] {
            observedDevices.filter { observedPortKey(for: $0) == live.id }
        }

        func targetObservation() -> DFUExperimentObservation {
            let matching = targetDevices()
            let now = nowSeconds()
            let snapshot = lastObservationSnapshot
            let readStartedAt = snapshot?.readStartedAt
                .timeIntervalSinceReferenceDate ?? now
            let readCompletedAt = snapshot?.readCompletedAt
                .timeIntervalSinceReferenceDate ?? now
            if matching.count > 1 {
                return DFUExperimentObservation(
                    portKey: live.id, mode: .unknown, ecid: nil,
                    registryID: nil, productID: nil, firstReadAt: nil,
                    readStartedAt: readStartedAt,
                    readCompletedAt: readCompletedAt)
            }
            guard let device = matching.first else {
                return DFUExperimentObservation(
                    portKey: live.id, mode: .absent, ecid: nil,
                    registryID: nil, productID: nil, firstReadAt: nil,
                    readStartedAt: readStartedAt,
                    readCompletedAt: readCompletedAt)
            }
            return DFUExperimentObservation(
                portKey: live.id,
                mode: dfuObservationMode(device.mode),
                ecid: device.ecid,
                registryID: device.registryID,
                productID: device.productID,
                firstReadAt: device.identityCapturedAt
                    .timeIntervalSinceReferenceDate,
                readStartedAt: readStartedAt,
                readCompletedAt: readCompletedAt)
        }

        func refreshEvaluation() -> DFUExperimentEvaluation {
            DFUExperimentPolicy.evaluate(
                observation: targetObservation(),
                attachment: attachment,
                baseline: baseline)
        }

        func reconnectTimedOut(at now: TimeInterval) -> Bool {
            DFUExperimentPolicy.hasReconnectTimedOut(
                config: config,
                rebootRequestedAt: rebootRequestedAt,
                now: now,
                reconnectObservedAt: reconnectObservedAt)
        }

        func ceilingReached(at now: TimeInterval) -> Bool {
            now - startedAt >= config.sharedObservationCeilingSeconds
        }

        /// Hard inter-shot guard owned by the caller: the policy gate can only
        /// ever be more restrictive, never compress the locked 2.3s interval.
        func interShotReady(at now: TimeInterval) -> Bool {
            let interval = config.interShotSeconds(for: arm)
            if sentTimingShots == 0 { return now >= startedAt }
            guard let firstShotAt = timeline.firstShotAt else { return false }
            return now >= firstShotAt + interval
        }

        func fallbackSendStop() -> DFUExperimentSendStop {
            if sentTimingShots >= arm.maxTimingShotCount {
                return .secondShotSent
            }
            if sentTimingShots > 0 { return .observationCeiling }
            return .notStarted
        }

        func outcomeFromPolicy() -> DFUExperimentOutcome {
            DFUExperimentPolicy.outcome(
                evaluation: evaluation,
                sentTimingShots: sentTimingShots,
                backendFailedAll: attemptedAnyShot && !submittedAnyShot)
        }

        func logEvaluationIfChanged() {
            if evaluation.attribution != lastLoggedAttribution {
                lastLoggedAttribution = evaluation.attribution
                note("evaluate attribution=\(evaluation.attribution.rawValue) outcome=\(evaluation.outcome.rawValue) reason=\(evaluation.reason)")
            }
        }

        func dispatchTimingShot(_ index: Int) async -> Bool {
            let requestID = UUID().uuidString
            let dispatchedAt = Date()
            let dispatchedSeconds = dispatchedAt.timeIntervalSinceReferenceDate
            if index == 1 {
                timeline.firstShotAt = dispatchedSeconds
                dfuExperimentContext?.firstShotAt = dispatchedSeconds
            } else {
                timeline.secondShotAt = dispatchedSeconds
                dfuExperimentContext?.secondShotAt = dispatchedSeconds
            }
            let plannedInterval = config.interShotSeconds(for: arm)
            note("shot=\(index)/\(arm.maxTimingShotCount) request=\(requestID) target=\(target.controller)/\(target.portNumber)/\(target.rid) dispatched=\(timeStampMillis(dispatchedAt)) planned_inter_shot_s=\(plannedInterval) phase=\(phase)")
            attemptedAnyShot = true
            attemptedAnyCommand = true
            let timeoutTask = startSendTimeoutWatch(generation: generation)
            let response = await sendRequest(
                action: .dfu,
                controller: target.controller,
                portNumber: target.portNumber,
                rid: target.rid,
                requestID: requestID)
            timeoutTask.cancel()
            sentTimingShots = index
            if response.ok && response.dispatchTruth == "REQUEST_SENT" {
                submittedAnyShot = true
            }
            let receipt = BackendActionReceipt.parse(stdout: response.stdout)
            note("shot=\(index)/\(arm.maxTimingShotCount) result request=\(requestID) dispatch=\(response.dispatchTruth) exit=\(response.exitCode.map(String.init) ?? "—") status=\(receipt?.status ?? "UNKNOWN") reason=\(response.reason)")
            return true
        }

        func finishRound(
            outcome: DFUExperimentOutcome,
            stop: DFUExperimentSendStop,
            observationEnd: DFUExperimentObservationEnd,
            confirmAt: TimeInterval?,
            endedAt: TimeInterval,
            reason: String
        ) {
            timeline.actualTargetPorts = attemptedAnyCommand ? [live.id] : []
            completeDFUExperimentRound(
                generation: generation,
                timeline: timeline,
                outcome: outcome,
                sendStop: stop,
                observationEnd: observationEnd,
                confirmAt: confirmAt,
                endedAt: endedAt,
                endReason: reason)
        }

        // MARK: Arm 2 stage 1: single 0x105 on the frozen target port

        if arm.sendsRebootFirst {
            phase = .awaitingRebootReconnect(portKey: live.id)
            let requestID = UUID().uuidString
            let dispatchedAt = Date()
            rebootRequestedAt = dispatchedAt.timeIntervalSinceReferenceDate
            timeline.rebootRequestedAt = rebootRequestedAt
            dfuExperimentContext?.rebootRequestedAt = rebootRequestedAt
            feedback = ControlFeedback(
                title: dfuReconnectWaitTitle(for: live),
                detail: "重启请求（0x105）已发送；等待同一端口断连后重新枚举。不会换口、不会重复重启、不会广播。",
                tone: .working)
            note("arm2 reboot request=\(requestID) target=\(target.controller)/\(target.portNumber)/\(target.rid) authorization=explicit")
            attemptedAnyCommand = true
            let timeoutTask = startSendTimeoutWatch(generation: generation)
            let response = await sendRequest(
                action: .reboot,
                controller: target.controller,
                portNumber: target.portNumber,
                rid: target.rid,
                requestID: requestID)
            timeoutTask.cancel()
            note("arm2 reboot result request=\(requestID) dispatch=\(response.dispatchTruth) exit=\(response.exitCode.map(String.init) ?? "—") reason=\(response.reason)")
            guard isCurrentAction(generation), !Task.isCancelled else {
                finishRound(
                    outcome: .undetermined,
                    stop: .notStarted,
                    observationEnd: .cancelled,
                    confirmAt: nil,
                    endedAt: nowSeconds(),
                    reason: "arm2 reboot send was interrupted before completion")
                return
            }
            guard response.ok && response.dispatchTruth == "REQUEST_SENT" else {
                finishRound(
                    outcome: outcomeFromPolicy(),
                    stop: .notStarted,
                    observationEnd: .cancelled,
                    confirmAt: nil,
                    endedAt: nowSeconds(),
                    reason: "arm2 reboot request was not submitted; no 0x106 was sent")
                return
            }
        }

        // MARK: Passive observation loop (both arms)

        while true {
            guard isCurrentAction(generation), !Task.isCancelled else {
                finishRound(
                    outcome: .undetermined,
                    stop: sendStop ?? .notStarted,
                    observationEnd: .cancelled,
                    confirmAt: nil,
                    endedAt: nowSeconds(),
                    reason: "experiment round was cancelled by a newer action")
                return
            }
            let now = nowSeconds()
            evaluation = refreshEvaluation()
            logEvaluationIfChanged()

            if waitingForReconnect {
                let matching = targetDevices()
                let timedOut = reconnectTimedOut(at: now)
                let swapSuspected = dfuExperimentSwapSuspected(
                    matching: matching,
                    attachment: attachment,
                    baseline: baseline)
                let ownershipUnclear = dfuExperimentOwnershipUnclear(
                    matching: matching,
                    attachment: attachment,
                    baseline: baseline,
                    sawDisconnect: sawDisconnect)
                let stop = DFUExperimentPolicy.shouldStopSending(
                    arm: arm,
                    config: config,
                    phase: phase,
                    sentTimingShots: sentTimingShots,
                    clickedAt: startedAt,
                    now: now,
                    evaluation: evaluation,
                    reconnectTimedOut: timedOut,
                    deviceSwapSuspected: swapSuspected,
                    ownershipUnclear: ownershipUnclear)
                let end = DFUExperimentPolicy.shouldEndObservation(
                    arm: arm,
                    config: config,
                    sentTimingShots: sentTimingShots,
                    clickedAt: startedAt,
                    now: now,
                    evaluation: evaluation,
                    reconnectTimedOut: timedOut,
                    deviceSwapSuspected: swapSuspected,
                    ownershipUnclear: ownershipUnclear)
                if timedOut || swapSuspected || ownershipUnclear {
                    let reason: String
                    let fallbackStop: DFUExperimentSendStop
                    let fallbackEnd: DFUExperimentObservationEnd
                    if timedOut {
                        reason = "8.0s reconnect timeout; no 0x106 was sent"
                        fallbackStop = .reconnectTimeout
                        fallbackEnd = .reconnectTimeout
                    } else if swapSuspected {
                        reason = "a different device identity appeared on the target port during the disconnect window; no 0x106 was sent"
                        fallbackStop = .swapSuspected
                        fallbackEnd = .swapSuspected
                    } else {
                        reason = "target port reconnected but ownership is unclear; no 0x106 was sent"
                        fallbackStop = .ownershipUnclear
                        fallbackEnd = .ownershipUnclear
                    }
                    note("end reason: \(reason)")
                    finishRound(
                        outcome: outcomeFromPolicy(),
                        stop: stop ?? fallbackStop,
                        observationEnd: end ?? fallbackEnd,
                        confirmAt: nil,
                        endedAt: now,
                        reason: reason)
                    return
                }
                if evaluation.outcome == .confirmed {
                    // The device arrived in DFU during the reconnect wait; the
                    // round is confirmed without ever sending 0x106.
                    finishRound(
                        outcome: .confirmed,
                        stop: .earlyStopConfirmed,
                        observationEnd: .confirmedThisCycle,
                        confirmAt: evaluation.evidenceAt ?? now,
                        endedAt: now,
                        reason: "target entered DFU during the reconnect wait; no 0x106 was sent")
                    return
                }
                if let end, end != .confirmedThisCycle {
                    finishRound(
                        outcome: outcomeFromPolicy(),
                        stop: stop ?? .notStarted,
                        observationEnd: end,
                        confirmAt: nil,
                        endedAt: now,
                        reason: "observation ended during the reconnect wait: \(end.rawValue)")
                    return
                }
                if ceilingReached(at: now) {
                    finishRound(
                        outcome: outcomeFromPolicy(),
                        stop: sendStop ?? .observationCeiling,
                        observationEnd: .observationCeiling,
                        confirmAt: nil,
                        endedAt: now,
                        reason: "shared 15.0s ceiling reached before reconnect; all pending shots cancelled")
                    return
                }
                if matching.isEmpty {
                    sawDisconnect = true
                } else if sawDisconnect {
                    reconnectObservedAt = now
                    timeline.reconnectObservedAt = now
                    readyAt = now
                    timeline.readyAt = now
                    dfuExperimentContext?.reconnectObservedAt = now
                    dfuExperimentContext?.readyAt = now
                    waitingForReconnect = false
                    phase = .timingShots
                    // Arm 2's passive watch starts here: the click baseline for
                    // post-0x106 attribution is the reconnected (pre-shot) state.
                    beginDFUObservationWatch(for: live, startedAt: Date())
                    let portName = L10n.localizedPortName(label(for: live))
                    feedback = ControlFeedback(
                        title: "已重连 · 即将发送 0x106",
                        detail: "同一端口 \(portName) 已重新枚举且归属清晰；接下来发送最多 2 次 0x106。",
                        tone: .working)
                    note("arm2 reconnect observed port=\(live.id) ecid=\(matching.first?.ecid ?? "—") ready=1")
                    continue
                }
            } else {
                let stop = DFUExperimentPolicy.shouldStopSending(
                    arm: arm,
                    config: config,
                    phase: phase,
                    sentTimingShots: sentTimingShots,
                    clickedAt: startedAt,
                    now: now,
                    evaluation: evaluation,
                    reconnectTimedOut: false,
                    deviceSwapSuspected: false,
                    ownershipUnclear: false)
                let end = DFUExperimentPolicy.shouldEndObservation(
                    arm: arm,
                    config: config,
                    sentTimingShots: sentTimingShots,
                    clickedAt: startedAt,
                    now: now,
                    evaluation: evaluation,
                    reconnectTimedOut: false,
                    deviceSwapSuspected: false,
                    ownershipUnclear: false)
                if let stop, sendStop == nil {
                    sendStop = stop
                    note("send-stop=\(stop.rawValue)")
                }
                if evaluation.outcome == .confirmed {
                    finishRound(
                        outcome: .confirmed,
                        stop: sendStop ?? .earlyStopConfirmed,
                        observationEnd: .confirmedThisCycle,
                        confirmAt: evaluation.evidenceAt ?? now,
                        endedAt: now,
                        reason: "confirmed DFU attribution on the frozen target port")
                    return
                }
                if let end {
                    finishRound(
                        outcome: outcomeFromPolicy(),
                        stop: sendStop ?? fallbackSendStop(),
                        observationEnd: end,
                        confirmAt: nil,
                        endedAt: now,
                        reason: "observation ended: \(end.rawValue)")
                    return
                }
                if ceilingReached(at: now) {
                    finishRound(
                        outcome: outcomeFromPolicy(),
                        stop: sendStop ?? .observationCeiling,
                        observationEnd: .observationCeiling,
                        confirmAt: nil,
                        endedAt: now,
                        reason: "shared 15.0s ceiling reached; all pending shots cancelled")
                    return
                }
                if sendStop == nil,
                   sentTimingShots < arm.maxTimingShotCount,
                   interShotReady(at: now),
                   DFUExperimentPolicy.canDispatchTimingShot(
                    arm: arm,
                    config: config,
                    phase: phase,
                    sentTimingShots: sentTimingShots,
                    clickedAt: startedAt,
                    now: now) {
                    if sentTimingShots + 1 >= arm.maxTimingShotCount {
                        phase = .observing
                    } else {
                        phase = .timingShots
                    }
                    _ = await dispatchTimingShot(sentTimingShots + 1)
                    guard isCurrentAction(generation), !Task.isCancelled else {
                        finishRound(
                            outcome: .undetermined,
                            stop: sendStop ?? .notStarted,
                            observationEnd: .cancelled,
                            confirmAt: nil,
                            endedAt: nowSeconds(),
                            reason: "experiment round was interrupted after a timing shot")
                        return
                    }
                    continue
                }
            }

            try? await Task.sleep(nanoseconds: UInt64(tick * 1_000_000_000))
            tickIndex += 1
            dfuExperimentTickProbe?(tickIndex)
        }
    }

    private func completeDFUExperimentRound(
        generation: UInt64,
        timeline: DFUExperimentTimeline,
        outcome: DFUExperimentOutcome,
        sendStop: DFUExperimentSendStop,
        observationEnd: DFUExperimentObservationEnd,
        confirmAt: TimeInterval?,
        endedAt: TimeInterval,
        endReason: String
    ) {
        guard dfuExperimentRoundGeneration == generation else { return }
        dfuExperimentRoundGeneration = nil
        dfuExperimentContext = nil
        finishDFUExperimentTimeline(
            timeline,
            outcome: outcome,
            sendStop: sendStop,
            observationEnd: observationEnd,
            confirmAt: confirmAt,
            endedAt: endedAt,
            endReason: endReason,
            generation: generation)
    }

    private func dfuObservationMode(
        _ mode: ObservedDeviceMode
    ) -> DFUObservationMode {
        switch mode {
        case .dfu: return .dfu
        case .recovery: return .recovery
        case .connected: return .connected
        case .unknown: return .unknown
        }
    }


    private func recordConnectionChanges(devices: [ObservedDevice], now: Date) {
        var ports: [String: LocatedPortState] = [:]
        for live in matchedLivePorts {
            let dev = devices.first { observedPortKey(for: $0) == live.id }
            // Controller-confirmed connection is present even when USB /
            // Configurator has not read a target identity yet.
            let present = (live.link?.isConnected ?? false) || dev != nil
            ports[live.id] = LocatedPortState(
                portKey: live.id,
                portLabel: label(for: live),
                present: present,
                mode: dev?.mode,
                ecid: dev?.ecid)
        }
        var unlocated: [UnlocatedDeviceState] = []
        for dev in devices where observedPortKey(for: dev) == nil {
            unlocated.append(UnlocatedDeviceState(id: dev.id, mode: dev.mode, ecid: dev.ecid))
        }
        let snapshot = PortConnectionSnapshot(isValid: true, ports: ports, unlocated: unlocated)
        let result = connectionEngine.ingest(snapshot, at: now)
        if connectionEvents != connectionEngine.events {
            connectionEvents = connectionEngine.events
        }
        let selected = selectedLiveKey
        let highlight = Set(result.changedPortKeys.filter { $0 != selected })
        if !highlight.isEmpty {
            brieflyHighlightedPortKeys = highlight
            highlightTask?.cancel()
            highlightTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { return }
                self.brieflyHighlightedPortKeys = []
            }
        }
    }

    private func updatePortHistory(devices: [ObservedDevice], now: Date) {

        let fingerprint = PortHistoryStore.fingerprint(hostModel: calibration.hostModel, layout: calibration.builtInLayout)
        portHistory.pruneAssociations(at: now)

        var boundByPort: [String: ObservedDevice] = [:]
        var unbound: [ObservedDevice] = []
        for device in devices {
            if let key = observedPortKey(for: device) {
                boundByPort[key] = device
            } else {
                unbound.append(device)
            }
        }

        var associatedBySlot: [String: ObservedDevice] = [:]
        if let pending = portHistory.singleValidAssociation(at: now) {
            let slotLive = livePorts.first { uniquelyMappedBuiltInSlot(for: $0)?.slot == pending.slotID }
            let alreadyBound = slotLive.flatMap { boundByPort[$0.id] }
            let conflictingOther = boundByPort.contains { key, device in
                uniquelyMappedBuiltInSlot(forLiveKey: key)?.slot != pending.slotID && device.mode == .dfu
            }
            let eligibleUnbound = unbound.filter {
                portHistory.isEligibleHistoryObservation(product: $0.product, mode: $0.mode) && $0.mode == .dfu
            }
            if alreadyBound == nil && !conflictingOther && eligibleUnbound.count == 1 {
                associatedBySlot[pending.slotID] = eligibleUnbound[0]
            }
        }

        for live in livePorts {
            guard let slot = uniquelyMappedBuiltInSlot(for: live)?.slot else { continue }
            let present = boundByPort[live.id] ?? associatedBySlot[slot]
            if let device = present,
               portHistory.isEligibleHistoryObservation(product: device.product, mode: device.mode) {
                _ = portHistory.updateIfEligible(
                    slotID: slot, product: device.product, mode: device.mode, ecid: device.ecid,
                    seenAt: now, controller: live.controller, portNumber: live.portNumber, rid: live.rid,
                    hostModel: calibration.hostModel, fingerprint: fingerprint)
            } else {
                portHistory.preserveOnDisconnect(slotID: slot)
            }
        }
        if historyMessage != portHistory.availabilityMessage {
            historyMessage = portHistory.availabilityMessage
        }
    }

    private func uniquelyMappedBuiltInSlot(forLiveKey key: String) -> BuiltInSlot? {
        guard let live = livePorts.first(where: { $0.id == key }) else { return nil }
        return uniquelyMappedBuiltInSlot(for: live)
    }

    private func sendRequest(action: HelperAction, controller: String, portNumber: Int,
                             rid: Int, requestID: String) async -> HelperResponse {
        if let requestHandler {
            return await requestHandler(action, controller, portNumber, rid, requestID)
        }
        return await client.request(action: action, controller: controller,
                                    portNumber: portNumber, rid: rid, requestID: requestID)
    }

    private func timeStampMillis(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f.string(from: date)
    }

    /// Fixed one-decimal millisecond delta used by the R11.24 observation logs.
    private func milliseconds(from: TimeInterval, to: TimeInterval) -> String {
        let delta = max(0, to - from) * 1000
        return String(format: "%.1f", delta)
    }

    /// R11.24: append the millisecond-level terminal evidence lines for one
    /// observation watch. This never changes feedback or the send chain; each
    /// line is emitted at most once per watch operation.
    private func logDFUWatchTerminal(
        operationID: UUID,
        targetPortKey: String,
        clickedAt: TimeInterval,
        evaluation: DFUEvaluation,
        at now: TimeInterval,
        terminal: Bool
    ) {
        switch evaluation.result {
        case .confirmed:
            if dfuWatchLoggedConfirmationOperationID != operationID {
                dfuWatchLoggedConfirmationOperationID = operationID
                let confirmedAt = evaluation.evidenceTime ?? now
                lastActionLog += "\n[\(timeStampMillis())] DFU_CONFIRMED operation=\(operationID.uuidString) port=\(targetPortKey) scope=\(evaluation.scope.rawValue) evidence_port=\(evaluation.evidencePort ?? targetPortKey) click_to_confirm_ms=\(milliseconds(from: clickedAt, to: confirmedAt)) reason=\(evaluation.reason)"
            }
            if dfuWatchLoggedEndOperationID != operationID {
                dfuWatchLoggedEndOperationID = operationID
                let confirmedAt = evaluation.evidenceTime ?? now
                lastActionLog += "\n[\(timeStampMillis())] OBSERVATION_ENDED operation=\(operationID.uuidString) result=DFU_CONFIRMED end_reason=confirmed_this_cycle click_to_confirm_ms=\(milliseconds(from: clickedAt, to: confirmedAt)) click_to_end_ms=\(milliseconds(from: clickedAt, to: now)) reason=\(evaluation.reason)"
            }
            flushPendingDFUExperimentTimeline(
                outcome: .confirmed,
                observationEnd: .confirmedThisCycle,
                confirmAt: evaluation.evidenceTime,
                endedAt: now,
                endReason: "confirmed_this_cycle")
        case .unknown:
            // `.unknown` is also produced by every in-flight snapshot before the
            // dispatch records exist; only a real terminal point may log the end
            // line or flush a pending experiment summary.
            guard terminal else { break }
            if dfuWatchLoggedEndOperationID != operationID {
                dfuWatchLoggedEndOperationID = operationID
                lastActionLog += "\n[\(timeStampMillis())] OBSERVATION_ENDED operation=\(operationID.uuidString) result=OUTCOME_UNKNOWN end_reason=observation_window_ended click_to_confirm_ms=N/A click_to_end_ms=\(milliseconds(from: clickedAt, to: now)) reason=\(evaluation.reason)"
            }
            flushPendingDFUExperimentTimeline(
                outcome: .undetermined,
                observationEnd: .observationCeiling,
                confirmAt: nil,
                endedAt: now,
                endReason: "observation_window_ended")
        case .observed, .requestSent:
            break
        }
    }

    /// R11.24: one round appends at most one `DFUExperimentTimeline` summary.
    private func flushPendingDFUExperimentTimeline(
        outcome: DFUExperimentOutcome,
        observationEnd: DFUExperimentObservationEnd,
        confirmAt: TimeInterval?,
        endedAt: TimeInterval,
        endReason: String
    ) {
        guard var timeline = pendingDFUExperimentTimeline else { return }
        pendingDFUExperimentTimeline = nil
        dfuExperimentContext = nil
        let sendStop = timeline.sendStop
        timeline.actualTargetPorts = timeline.firstShotAt == nil
            ? [] : [timeline.targetPortKey]
        finishDFUExperimentTimeline(
            timeline,
            outcome: outcome,
            sendStop: sendStop,
            observationEnd: observationEnd,
            confirmAt: confirmAt,
            endedAt: endedAt,
            endReason: endReason,
            generation: nil)
    }

    /// R11.24: append the final timeline summary once and clear round state.
    private func finishDFUExperimentTimeline(
        _ timeline: DFUExperimentTimeline,
        outcome: DFUExperimentOutcome,
        sendStop: DFUExperimentSendStop,
        observationEnd: DFUExperimentObservationEnd,
        confirmAt: TimeInterval?,
        endedAt: TimeInterval,
        endReason: String,
        generation: UInt64?
    ) {
        var final = timeline
        final.outcome = outcome
        final.sendStop = sendStop
        final.observationEnd = observationEnd
        if let confirmAt {
            final.confirmedAt = final.confirmedAt ?? confirmAt
        }
        final.endedAt = endedAt
        final.endReason = endReason
        if final.actualTargetPorts.isEmpty,
           final.firstShotAt != nil || final.rebootRequestedAt != nil {
            final.actualTargetPorts = [final.targetPortKey]
        }
        lastDFUExperimentTimeline = final
        pendingDFUExperimentTimeline = nil
        dfuExperimentRoundGeneration = nil
        dfuExperimentContext = nil
        if let generation, isCurrentAction(generation) {
            actionInFlight = false
            activeAction = ""
            inFlightWorkTask = nil
        }
        // The round is terminal: stop the passive watch so a later expiry can
        // never overwrite the round's feedback or add a second summary.
        dfuWatchExpiryTask?.cancel()
        dfuWatchExpiryTask = nil
        activeDFUWatch = nil
        let stamp = timeStampMillis()
        lastActionLog += "\n[\(stamp)] DFU_EXPERIMENT_SUMMARY arm=\(final.arm.rawValue)"
        for line in final.summaryLines() {
            lastActionLog += "\n[\(stamp)] \(line)"
        }
        let ports = final.actualTargetPorts.isEmpty
            ? "none" : final.actualTargetPorts.joined(separator: ",")
        feedback = ControlFeedback(
            title: "实验通道 · \(L10n.t(final.arm.menuTitle))",
            detail: "\(final.outcome.title)；\(final.observationEnd.title)；actual_target_ports=\(ports)；不自动认定设备成功。",
            tone: final.outcome == .confirmed ? .success : .warning)
        dfuExperimentCompletionProbe?(final)
    }

    private func humanReason(_ code: String) -> String {
        switch code {
        case "READY": return "Helper 就绪"
        case "HELPER_UNAVAILABLE": return "Helper 未安装或未运行"
        case "CALLER_NOT_AUTHORIZED": return "调用者签名未获许可"
        case "PORT_RID_MISMATCH": return "当前端口/RID 与 Helper 读取结果不一致"
        case "INVALID_TARGET": return "端口/RID 参数无效"
        case "BACKEND_MISSING": return "精确 RID 后端缺失"
        case "BACKEND_SPAWN_FAILED": return "精确 RID 后端启动失败"
        case "BACKEND_FAILED": return "精确 RID 后端执行失败"
        case "SEND_TIMEOUT": return "发送超时，结果未确认"
        default: return code.isEmpty ? "未知结果" : code
        }
    }

    private func timeStamp() -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }
}

// MARK: - Capture panel: real RLM CaptureCoordinator, offline simulated backend

enum CaptureBackendMode {
    case simulated
    case process
    var title: String {
        switch self {
        case .simulated: return "离线模拟采集"
        case .process: return "真实日志采集"
        }
    }
}

enum LogImportState: Equatable {
    case idle
    case analyzing
    case completed
    case failed

    var title: String {
        switch self {
        case .idle: return "未导入"
        case .analyzing: return "分析中"
        case .completed: return "分析完成"
        case .failed: return "分析失败"
        }
    }
}

struct CaptureSaveResult {
    var zipURL: URL?
    var logURL: URL?
    var zipError: String?
    var logError: String?
    var finalized: ExportResult?
    var message: String {
        if zipURL != nil && logURL != nil {
            return "证据包和原始日志均已保存。"
        }
        if zipURL != nil {
            return "证据包已保存；原始日志保存失败。"
        }
        if logURL != nil {
            return "原始日志已保存；证据包保存失败。"
        }
        return "保存失败；采集会话仍保留，可重试。"
    }
}

@MainActor
final class CaptureModel: ObservableObject {
    @Published var state: CaptureState = .idle
    @Published var logs: [String] = []
    @Published var byteCount = 0
    @Published var lineCount = 0
    @Published var durationText = CaptureDisplayFormat.duration(seconds: 0)
    @Published var elapsedSeconds = 0
    @Published var saveMessage = ""
    @Published var captureError = ""
    @Published var savedZipURL: URL?
    @Published var savedLogURL: URL? // retained only so older tests compile if referenced; 0.2.3 no longer writes a sidecar .log
    @Published var saveSheetRequested = false
    @Published var exportProgressText = ""
    @Published var exportFraction: Double? = nil
    @Published var previewTruncated = false
    @Published var previewNotice = "仅预览末尾，保存完整日志"
    @Published var lastExportStats: ZipIOStats?
    @Published var lastExportManifest: SessionZipManifest?
    @Published var exportBaseName: String = ""
    @Published var isExporting = false
    @Published var isDiscarding = false
    @Published var previewLines: [String] = []
    @Published var previewVisible = false
    @Published var monitorState = "OFF"
    @Published var isListening = false
    @Published var monitorError = ""
    @Published var exportProgress: LogExportProgress?
    @Published var isRawExporting = false
    @Published var isPackageExporting = false
    @Published var lastRawExportURL: URL?
    @Published var lastEvidencePackageURL: URL?
    @Published var importState: LogImportState = .idle
    @Published var importedFileName = ""
    @Published var importedFileSize = ""
    @Published var importedAnalysis: ImportedDiagnosticAnalysis?
    @Published var importStatus = "选择历史日志进行只读分析；不会修改原文件。"
    @Published var importedRawURL: URL?
    @Published var importedDiagnosticURL: URL?
    @Published var includeTimeline = true {
        didSet { UserDefaults.standard.set(includeTimeline, forKey: "MRA.log.packageIncludeTimeline") }
    }
    @Published var includeDiagnosticSummary = true {
        didSet { UserDefaults.standard.set(includeDiagnosticSummary, forKey: "MRA.log.packageIncludeSummary") }
    }
    @Published var includeUpdaterOutput = true {
        didSet { UserDefaults.standard.set(includeUpdaterOutput, forKey: "MRA.log.packageIncludeUpdaterOutput") }
    }

    var pasteboard: FilePasteboard = AppKitFilePasteboard()
    var appCDHashProvider: () -> String? = { AppCodeSignature.currentCDHash() }
    var appVersionOverride: String? = nil
    var zip64Threshold: UInt64 = ZipStoreWriter.defaultZip64Threshold
    var exportThreadProbe: (@Sendable (LogExportOperation, Bool) -> Void)?
    var restoreMonitorStartProbe: (() throws -> Void)?
    /// R11.31.20（B3）测试注入：跳过真实 `log stream` 结束 watcher（生产 nil）。
    var restoreEndWatcherStartProbe: (() throws -> Void)?
    /// R11.31.20b（B3-stop）测试注入：观察 `stopRestoreEndWatcher()` 是否被调用
    /// （生产 nil）。用于证明「用户手动停止会先停 watcher、程序化停止不会」。
    var restoreEndWatcherStopProbe: (() -> Void)?
    private var exportGeneration: UInt64 = 0
    private var discardRequested = false
    let workspacePreferences: LogWorkspacePreferences

    private let store: EvidenceStore
    private let coordinator: CaptureCoordinator
    let backendMode: CaptureBackendMode
    private var sessionID: UUID?
    private var rawURL: URL?
    private var monitorTask: Task<Void, Never>?
    private var finalized: ExportResult?
    private var finalizedSource: SessionPackageSource?
    private var saveTask: Task<Void, Never>?
    private var finalizeTask: Task<SessionPackageSource, Error>?
    private var restoreMonitor: RestoreStartMonitor?
    /// R11.31.20（B3）：独立尾部结束 watcher（与触发即停的 start monitor 严格分离）。
    private var restoreEndWatcher: RestoreEndWatcher?
    /// R11.32A4（GPT #8）：观察器 start/stop 专用串行后台生命周期执行器。
    /// 主线程只做「登记 / 解绑 / 状态提示」，TERM 后的有限等待全在后台完成。
    private let restoreObserverLifecycleQueue = DispatchQueue(
        label: "com.mra.capture.restore-observer-lifecycle",
        qos: .utility)
    /// 结束 watcher 的会话代次：start/stop 递增；迟到事件必须代次匹配才生效。
    private var restoreEndWatcherGeneration: UInt64 = 0
    /// 成对只读事实快照（主线程写、watcher 队列短锁读），绝不让 watcher `main.sync`。
    private let restoreFallbackFactsBox = RestoreFallbackFactsBox()
    /// 事实快照的周期刷新任务（仅 watcher 存活期运行）。
    private var restoreFactsRefreshTask: Task<Void, Never>?
    /// B3：手动停止最高优先；本轮不再自动拉起，直到下一轮刷机开始。
    private(set) var manualStopLatched = false
    /// B3：当前采集是否由自动监听拉起（用于区分手动停止语义）。
    private var automaticCaptureActive = false
    /// B3 注入点：MRA 自有恢复是否在跑（防重锁）；设备是否仍在 DFU/Recovery；
    /// Apple Configurator 是否仍在运行（只读信号，绝不发命令）。
    var mraRestoreActiveProvider: (@MainActor () -> Bool)?
    var deviceInDFUProvider: (@MainActor () -> Bool)?
    var configuratorRunningProvider: (@MainActor () -> Bool)?
    private var preferencesCancellable: AnyCancellable?
    private var exportCancellationToken: ExportCancellationToken?
    private var lastProgressPublish = Date.distantPast
    private var lastPublishedStage: LogExportStage?
    private let projection = IncrementalLogProjection()
    private var importTask: Task<Void, Never>?

    // Test-only seams for exercising partial-save reporting. Production leaves
    // both nil and uses the RLM builders directly.
    var packageBuildOverride: ((SessionPackageSource, URL, String) throws -> URL)?
    var rawExportOverride: ((URL, URL, String, UUID, Bool, String) async throws -> URL)?

    init(
        root suppliedRoot: URL? = nil,
        backendMode: CaptureBackendMode = .simulated,
        preferences suppliedPreferences: LogWorkspacePreferences? = nil,
        activateAutoMonitor: Bool = false
    ) {
        let root: URL
        if let suppliedRoot {
            root = suppliedRoot
        } else if let defaultRoot = try? EvidenceStore.defaultRoot() {
            root = defaultRoot
        } else {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("MRA_DeviceCapture_Prototype/Sessions", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = EvidenceStore(root: root)
        // Offline prototype: the coordinator is real; the producer is simulated.
        // The production path is ProcessLogCaptureBackend(), intentionally not used here.
        self.backendMode = backendMode
        let preferences = suppliedPreferences ?? LogWorkspacePreferences()
        workspacePreferences = preferences
        let backend: LogCaptureBackend = (backendMode == .process)
            ? ProcessLogCaptureBackend()
            : SimulatedLogCaptureBackend()
        coordinator = CaptureCoordinator(backend: backend, store: store)
        let defaults = UserDefaults.standard
        includeTimeline = defaults.object(forKey: "MRA.log.packageIncludeTimeline") as? Bool ?? true
        includeDiagnosticSummary = defaults.object(forKey: "MRA.log.packageIncludeSummary") as? Bool ?? true
        includeUpdaterOutput = defaults.object(forKey: "MRA.log.packageIncludeUpdaterOutput") as? Bool ?? true
        preferencesCancellable = preferences.$autoMonitorEnabled
            .dropFirst()
            .sink { [weak self] enabled in
                Task { @MainActor [weak self] in
                    self?.applyAutoMonitorPreference(enabled)
                }
            }
        if activateAutoMonitor && preferences.autoMonitorEnabled {
            Task { @MainActor [weak self] in
                self?.applyAutoMonitorPreference(true)
            }
        }
    }

    deinit {
        monitorTask?.cancel()
        saveTask?.cancel()
        importTask?.cancel()
        restoreMonitor?.stop()
        restoreEndWatcher?.stop()
    }

    var isCapturing: Bool {
        state == .starting || state == .recording || state == .stopping
    }

    var canSave: Bool {
        state == .finalizing || state == .savedPartial || state == .savedVerified || state == .interrupted
    }

    /// A finished, not-yet-exported session may be packed into one ZIP.
    var canExportZIP: Bool { canSave && savedZipURL == nil && !isExporting }

    var exportDisabledReason: String {
        if savedZipURL != nil { return "" }
        if isExporting { return "正在导出…" }
        if canExportZIP { return "" }
        return "停止采集后可导出"
    }

    var canCopyExportedZip: Bool { savedZipURL != nil }
    var canRevealExportedZip: Bool { savedZipURL != nil }

    var copyDisabledReason: String {
        savedZipURL == nil ? "导出后可复制" : ""
    }

    var savedZipFileName: String { savedZipURL?.lastPathComponent ?? "" }

    var captureMeterText: String {
        let sizeText = CaptureDisplayFormat.dataSize(bytes: byteCount)
        if isCapturing {
            return "\(CaptureDisplayFormat.duration(seconds: elapsedSeconds)) · \(sizeText)"
        }
        if canSave && savedZipURL == nil {
            return "已停止 · \(CaptureDisplayFormat.duration(seconds: elapsedSeconds)) · \(sizeText)"
        }
        if savedZipURL != nil {
            return "已导出 · \(CaptureDisplayFormat.duration(seconds: elapsedSeconds)) · \(sizeText)"
        }
        return "\(CaptureDisplayFormat.duration(seconds: elapsedSeconds)) · \(sizeText)"
    }

    var stateText: String {
        switch state {
        case .idle: return "空闲"
        case .starting: return "正在启动采集"
        case .recording: return backendMode == .process ? "采集中（真实日志）" : "采集中（离线模拟）"
        case .stopping: return "正在停止"
        case .finalizing: return "已停止，等待保存"
        case .savedVerified: return "已保存并校验"
        case .savedPartial: return "已保存（部分证据）"
        case .interrupted: return "采集被中断"
        case .failed: return "采集失败"
        }
    }

    var stateTone: ControlFeedbackTone {
        switch state {
        case .recording: return .success
        case .starting, .stopping, .finalizing: return .working
        case .failed, .interrupted: return .failure
        case .savedPartial, .savedVerified, .idle: return .neutral
        }
    }

    func setAutoMonitorEnabled(_ enabled: Bool) {
        workspacePreferences.autoMonitorEnabled = enabled
        applyAutoMonitorPreference(enabled)
    }

    private func applyAutoMonitorPreference(_ enabled: Bool) {
        if enabled {
            startRestoreMonitorIfNeeded()
        } else {
            stopRestoreMonitor()
            monitorState = "OFF"
        }
    }

    private func startRestoreMonitorIfNeeded() {
        // 深度诊断会话期间禁止被动自动监听，避免同一次 Restore 出现两个任务（P1-4）。
        guard !DeepRestoreSessionRegistry.isDeepSessionActive else {
            monitorState = "DEEP_SESSION_ACTIVE"
            return
        }
        guard workspacePreferences.autoMonitorEnabled,
              restoreMonitor == nil,
              state.acceptsNewSession,
              state != .finalizing else { return }
        if let restoreMonitorStartProbe {
            do {
                try restoreMonitorStartProbe()
                isListening = true
                monitorState = "WAITING_FOR_RESTORE"
                monitorError = ""
            } catch {
                isListening = false
                monitorState = "FAILED"
                monitorError = "监听启动失败：\(error.localizedDescription)。手动采集仍可用。"
            }
            return
        }
        let monitor = RestoreStartMonitor(
            onStart: { [weak self] context in
                Task { @MainActor [weak self] in
                    self?.handleRestoreStarted(preCaptureContext: context)
                }
            },
            onFailure: { [weak self] reason in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.restoreMonitor?.stop()
                    self.restoreMonitor = nil
                    self.isListening = false
                    self.monitorState = "FAILED"
                    self.monitorError = "监听失败：\(reason)。手动采集仍可用。"
                    self.workspacePreferences.autoMonitorEnabled = false
                }
            })
        do {
            try monitor.start()
            restoreMonitor = monitor
            isListening = monitor.isRunning
            monitorError = ""
            monitorState = isListening ? "WAITING_FOR_RESTORE" : "STARTING"
        } catch {
            restoreMonitor = nil
            isListening = false
            monitorState = "FAILED"
            monitorError = "监听启动失败：\(error.localizedDescription)。手动采集仍可用。"
            workspacePreferences.autoMonitorEnabled = false
        }
    }

    private func stopRestoreMonitor() {
        // R11.32A4（GPT #8）：TERM + 有限等待放到后台生命周期执行器，
        // 主线程只解绑引用并立即更新状态。
        if let monitor = restoreMonitor {
            restoreMonitor = nil
            restoreObserverLifecycleQueue.async {
                monitor.stop()
            }
        }
        isListening = false
    }

    private func restartRestoreMonitorAfterDecision() {
        guard workspacePreferences.autoMonitorEnabled else { return }
        startRestoreMonitorIfNeeded()
    }

    private func handleRestoreStarted(preCaptureContext: String) {
        guard workspacePreferences.autoMonitorEnabled else { return }
        // B3 防重锁：MRA 自有标准恢复运行期间，外部 ACU 行不得再拉起第二个采集。
        if mraRestoreActiveProvider?() == true {
            monitorState = "MRA_RESTORE_ACTIVE"
            monitorError = "MRA 自有恢复运行中：已屏蔽外部重复触发，避免重复锁定。"
            return
        }
        // B3 手动停止最高优先：本轮已手动停止的采集绝不自动拉起。
        if manualStopLatched {
            monitorState = "MANUAL_STOP_LATCHED"
            monitorError = "本轮已手动停止采集：不再自动拉起，等待下一轮刷机。"
            return
        }
        switch state {
        case .idle, .savedPartial, .savedVerified, .interrupted, .failed:
            stopRestoreMonitor()
            monitorState = "TRIGGERED"
            start(preCaptureContext: preCaptureContext, automatic: true)
            startRestoreEndWatcher()
        case .starting, .recording, .stopping, .finalizing:
            monitorError = "检测到 Restore，但当前已有采集会话；未重复启动。"
        }
    }

    // MARK: - R11.31.20（B3）测试适配器（仅测试调用；生产无调用者）

    /// 测试用：模拟「外部 ACU 恢复开始」触发（不依赖真实 log stream）。
    func simulateExternalRestoreStartForTesting(
        preCaptureContext: String = "external-restore-test"
    ) {
        handleRestoreStarted(preCaptureContext: preCaptureContext)
    }

    /// 测试用：模拟「外部恢复结束」信号（终态行 / 静默兜底）。
    func simulateExternalRestoreEndForTesting(_ reason: RestoreEndReason) {
        handleRestoreEnded(reason)
    }

    // MARK: - R11.31.20（B3）外部恢复结束检测

    /// 启动独立尾部 watcher：终态行立即停录归档；静默 ≥90s ∧
    /// （设备离 DFU/Recovery 或 Configurator 退出）兜底归档。
    /// 只读取 log stream 文本与只读进程/枚举事实，绝不发设备命令、不落盘触发。
    private func startRestoreEndWatcher() {
        guard restoreEndWatcher == nil else { return }
        if let restoreEndWatcherStartProbe {
            do {
                try restoreEndWatcherStartProbe()
                monitorState = "WATCHING_RESTORE_END"
            } catch {
                monitorError = "恢复结束检测启动失败：\(error.localizedDescription)。"
            }
            return
        }
        // R11.32A4（GPT #8）：升代次 + 采样「成对事实快照」。
        // 严禁把主线程同步派发（main.sync）机械改成 main.async：watcher 的
        // 兜底计时器需要的是**立即可得的只读事实**，因此改由主线程周期采样到
        // 带锁原子盒子，watcher 只短锁读快照；快照未知/过期 → 延后静默兜底。
        restoreEndWatcherGeneration &+= 1
        let generation = restoreEndWatcherGeneration
        let factsBox = restoreFallbackFactsBox
        refreshRestoreFallbackFacts()
        startRestoreFactsRefresh()
        let watcher = RestoreEndWatcher(
            now: Date.init,
            // 保底探针只在没有快照入口时使用；这里绝不再跳主线程。
            deviceStillInDFU: { true },
            configuratorRunning: { true },
            onEnd: { [weak self] reason in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.restoreEndWatcherGeneration == generation else { return }
                    self.handleRestoreEnded(reason)
                }
            },
            factsProvider: { factsBox.read() },
            expectedSessionToken: generation)
        restoreEndWatcher = watcher
        // 启动（fork/exec log stream）走串行后台执行器，主线程立即返回。
        restoreObserverLifecycleQueue.async { [weak self] in
            do {
                try watcher.start()
            } catch {
                let message = error.localizedDescription
                Task { @MainActor [weak self] in
                    guard let self,
                          self.restoreEndWatcherGeneration == generation else { return }
                    // 结束检测启动失败不伪造成功；自动采集仍按既有停止按钮路径收尾。
                    self.restoreEndWatcher = nil
                    self.restoreFactsRefreshTask?.cancel()
                    self.restoreFactsRefreshTask = nil
                    self.monitorError = "恢复结束检测启动失败：\(message)。"
                }
                return
            }
            Task { @MainActor [weak self] in
                guard let self,
                      self.restoreEndWatcherGeneration == generation else { return }
                self.monitorState = "WATCHING_RESTORE_END"
            }
        }
    }

    /// 主线程采样一次事实快照（只读内存 provider，无磁盘 I/O）。
    private func refreshRestoreFallbackFacts() {
        restoreFallbackFactsBox.update(RestoreEndFacts(
            deviceStillInDFU: deviceInDFUProvider?() ?? true,
            configuratorRunning: configuratorRunningProvider?() ?? true,
            sampledAt: Date(),
            sessionToken: restoreEndWatcherGeneration))
    }

    /// 观察器存活期每 2s 刷新快照；停止时立即取消，旧快照由 stop 清空。
    private func startRestoreFactsRefresh() {
        restoreFactsRefreshTask?.cancel()
        restoreFactsRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, self.restoreEndWatcher != nil else { return }
                self.refreshRestoreFallbackFacts()
            }
        }
    }

    private func stopRestoreEndWatcher() {
        restoreEndWatcherStopProbe?()
        restoreFactsRefreshTask?.cancel()
        restoreFactsRefreshTask = nil
        // 会话身份作废：迟到的终态/静默信号与旧快照一律不再生效。
        restoreEndWatcherGeneration &+= 1
        restoreFallbackFactsBox.clear()
        guard let watcher = restoreEndWatcher else { return }
        restoreEndWatcher = nil
        // 取消后绝不重复结束会话：先解绑再后台停止；迟到的 onEnd 因代次不符被丢弃。
        restoreObserverLifecycleQueue.async {
            watcher.stop()
        }
    }

    private func handleRestoreEnded(_ reason: RestoreEndReason) {
        stopRestoreEndWatcher()
        // 本轮结束：解除手动停止锁存，下一轮刷机允许再次自动拉起。
        manualStopLatched = false
        switch reason {
        case .terminalLine(let marker):
            monitorState = "RESTORE_ENDED"
            monitorError = "检测到恢复终态（\(marker)）：立即停止采集并归档。"
        case .silenceFallback:
            monitorState = "RESTORE_ENDED_SILENT"
            monitorError = "日志静默 ≥90s 且设备已离开 DFU/Configurator 已退出：已兜底停止采集并归档。"
        }
        if isCapturing {
            stopCaptureProgrammatically()
        }
        if workspacePreferences.autoMonitorEnabled {
            startRestoreMonitorIfNeeded()
        }
    }

    var needsTerminationDecision: Bool {
        isExporting || isCapturing || state == .finalizing ||
            (canSave && savedLogURL == nil)
    }

    func shutdownForTermination(save: Bool) async {
        let rawLogDirectoryPath = workspacePreferences.rawLogDirectory
        let defaultBaseName = workspacePreferences.defaultFileBaseName
        let requestedBaseName = exportBaseName
        stopRestoreMonitor()
        if isExporting {
            exportCancellationToken?.cancel()
            saveTask?.cancel()
            await saveTask?.value
        }
        if isCapturing, let id = sessionID {
            _ = try? await coordinator.stopCapture(sessionID: id)
            state = .finalizing
        }
        guard let id = sessionID else { return }
        if save {
            if savedLogURL == nil {
                do {
                    let source = try await ensureFinalized(
                        displayName: requestedBaseName.isEmpty
                            ? defaultBaseName
                            : requestedBaseName)
                    guard let raw = source.record.files.first(where: { $0.role == "raw-log" }) else {
                        throw SessionZipExportError.missingRaw
                    }
                    let destination = URL(
                        fileURLWithPath: rawLogDirectoryPath,
                        isDirectory: true)
                    let base = requestedBaseName.isEmpty
                        ? defaultBaseName
                        : requestedBaseName
                    let result = try await Task.detached(priority: .userInitiated) {
                        try RawLogExporter.export(
                            RawLogExportRequest(
                                sourceURL: source.rawURL,
                                destinationDirectory: destination,
                                baseName: base,
                                sessionID: source.record.sessionID,
                                isPartial: source.record.captureState != .savedVerified,
                                expectedSourceSHA256: raw.sha256))
                    }.value
                    savedLogURL = result.url
                    lastRawExportURL = result.url
                } catch {
                    saveMessage = "退出前保存失败：\(error.localizedDescription)"
                }
            }
        } else {
            _ = try? await coordinator.discard(sessionID: id)
            resetForNewSession()
        }
    }

    func start(preCaptureContext: String? = nil, automatic: Bool = false) {
        guard !isCapturing, state != .finalizing else { return }
        stopRestoreMonitor()
        if state == .savedPartial || state == .savedVerified || state == .interrupted {
            // A new session is allowed only after the previous one has been
            // explicitly saved and its data is no longer at risk.
            resetForNewSession()
        }
        state = .starting
        captureError = ""
        saveMessage = ""
        savedZipURL = nil
        savedLogURL = nil
        exportBaseName = defaultBaseName
        isExporting = false
        exportProgressText = ""
        exportFraction = nil
        exportProgress = nil
        logs.removeAll()
        previewLines.removeAll()
        lineCount = 0
        byteCount = 0
        durationText = CaptureDisplayFormat.duration(seconds: 0)
        elapsedSeconds = 0
        monitorTask?.cancel()
        discardRequested = false
        // P1-3：来源标记必须在开始采集时同步落定（而非等 RECORDING），否则
        // 用户在 STARTING 阶段点停止会被误判为程序化停止而不锁存。
        automaticCaptureActive = automatic
        Task { @MainActor in
            do {
                let config = CaptureConfig(
                    outputDirectory: store.root,
                    profile: .restore014APrimaryV3,
                    updaterWatchRoot: FileManager.default.temporaryDirectory,
                    additionalUpdaterWatchRoots: [
                        URL(fileURLWithPath: "/tmp", isDirectory: true),
                        FileManager.default.homeDirectoryForCurrentUser
                            .appendingPathComponent("Library/Containers/com.apple.configurator.xpc.DeviceService/Data/tmp", isDirectory: true),
                        FileManager.default.homeDirectoryForCurrentUser
                            .appendingPathComponent("Library/Containers/com.apple.configurator.xpc.DeviceService/Data/tmp/TemporaryItems", isDirectory: true)
                    ],
                    ecidHint: nil,
                    preCaptureContext: preCaptureContext,
                    limits: .standard
                )
                let handle = try await coordinator.beginCapture(config: config)
                self.sessionID = handle.sessionID
                self.rawURL = URL(fileURLWithPath: handle.rawLogPath)
                if self.discardRequested {
                    await self.completeDiscardAfterStop()
                    return
                }
                self.state = .recording
                self.monitorState = automatic ? "CAPTURING_AUTOMATIC" : "OFF"
                self.startMonitor()
            } catch {
                if self.discardRequested {
                    self.state = .idle
                    self.captureError = "停止失败：采集未能启动，未删除任何会话。\(error)"
                    self.isDiscarding = false
                    self.discardRequested = false
                    return
                }
                self.state = .failed
                self.automaticCaptureActive = false
                self.captureError = "采集启动失败：\(error)"
                if self.workspacePreferences.autoMonitorEnabled {
                    self.startRestoreMonitorIfNeeded()
                }
            }
        }
    }

    func stop() {
        requestStop(latchingManualStop: true)
    }

    /// R11.31.20（B3/P1-3）：程序化停止（协调器收尾 / 外部结束检测）。
    ///
    /// 与用户手动停止严格区分：**绝不**锁存 `manualStopLatched`，否则一次 MRA
    /// 自有 RLM 采集收尾就会让后续外部 Configurator 自动采集静默失效。
    func stopCaptureProgrammatically() {
        requestStop(latchingManualStop: false)
    }

    private func requestStop(latchingManualStop: Bool) {
        guard isCapturing, let id = sessionID else { return }
        // R11.31.20b（B3-stop）：用户手动停止时先停掉本轮恢复结束 watcher，
        // 防止旧 watcher 迟到的终态/静默信号误停后续新开的手动采集。
        // 程序化停止（协调器收尾 / 外部结束检测）不走这条路径。
        if latchingManualStop {
            stopRestoreEndWatcher()
        }
        // B3：只有**用户手动点停止录制**才锁存本轮手动停止（最高优先，不再自动拉起）。
        if latchingManualStop, automaticCaptureActive {
            manualStopLatched = true
        }
        automaticCaptureActive = false
        monitorTask?.cancel()
        monitorTask = nil
        state = .stopping
        Task { @MainActor in
            do {
                _ = try await coordinator.stopCapture(sessionID: id)
                self.state = .finalizing
                self.refreshStatusOnce()
                self.reloadVisibleLog()
                self.saveMessage = "采集已停止。请选择保存原始日志或丢弃；证据包必须另行明确导出。"
            } catch {
                self.state = .failed
                self.captureError = "停止失败：\(error)"
            }
        }
    }

    /// There is an unsaved current session that can be voided. Never true
    /// during an in-flight export, and never after a ZIP has been saved.
    var canDiscardUnsavedSession: Bool {
        if isExporting || isDiscarding { return false }
        if savedZipURL != nil || savedLogURL != nil { return false }
        if isCapturing { return true }
        if sessionID != nil && (canSave || state == .failed) { return true }
        return false
    }

    var discardButtonTitle: String {
        if isCapturing || state == .stopping { return "作废并停止" }
        return "作废本次日志"
    }

    /// Stop (if needed), wait until this session's backend has exited and the
    /// log is no longer growing, then delete only this unsaved session.
    /// One click, no confirmation. A failed stop never deletes or claims success.
    func discardUnsavedSession() {
        guard canDiscardUnsavedSession else { return }
        discardRequested = true
        isDiscarding = true
        captureError = ""
        saveMessage = ""
        monitorTask?.cancel()
        monitorTask = nil
        if isCapturing {
            state = .stopping
        }
        Task { @MainActor in
            await self.completeDiscardAfterStop()
        }
    }

    private func completeDiscardAfterStop() async {
        // Wait briefly if start() has not yet published a session.
        if sessionID == nil && discardRequested {
            for _ in 0..<50 {
                if sessionID != nil || state == .failed || state == .idle { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        guard let id = sessionID else {
            isDiscarding = false
            discardRequested = false
            if state != .idle {
                state = .idle
                captureError = "停止失败：没有可作废的采集会话，未删除任何文件。"
            }
            return
        }
        let sessionDir = rawURL?.deletingLastPathComponent()
        do {
            try await confirmBackendExitedThenDiscard(sessionID: id)
            if let sessionDir, FileManager.default.fileExists(atPath: sessionDir.path) {
                throw NSError(domain: "CaptureDiscard", code: 1, userInfo: [NSLocalizedDescriptionKey: "会话临时目录仍存在，未声明作废。"])
            }
            applySuccessfulDiscard()
        } catch {
            isDiscarding = false
            // Leave files in place. Never show the voided-success message.
            if state != .failed {
                state = .failed
            }
            captureError = "停止失败：\(error.localizedDescription) 未删除本次日志。"
            saveMessage = ""
        }
    }

    private func confirmBackendExitedThenDiscard(sessionID id: UUID) async throws {
        var status = try await coordinator.getStatus(sessionID: id)
        if status.state == .starting {
            for _ in 0..<50 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                status = try await coordinator.getStatus(sessionID: id)
                if status.state != .starting { break }
            }
        }
        if status.state == .recording {
            _ = try await coordinator.stopCapture(sessionID: id)
            self.state = .finalizing
            self.refreshStatusOnce()
            status = try await coordinator.getStatus(sessionID: id)
        }
        if status.state == .recording || status.state == .starting || status.state == .stopping {
            throw NSError(domain: "CaptureDiscard", code: 2, userInfo: [NSLocalizedDescriptionKey: "采集后端尚未退出。"])
        }
        let firstBytes = status.rawByteCount
        let firstSize = rawFileSize()
        try await Task.sleep(nanoseconds: 200_000_000)
        let later = try await coordinator.getStatus(sessionID: id)
        let laterSize = rawFileSize()
        if later.rawByteCount != firstBytes || (firstSize != nil && laterSize != firstSize) {
            throw NSError(domain: "CaptureDiscard", code: 3, userInfo: [NSLocalizedDescriptionKey: "日志仍在写入。"])
        }
        _ = try await coordinator.discard(sessionID: id)
    }

    private func rawFileSize() -> Int? {
        guard let rawURL else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: rawURL.path)[.size] as? Int)
    }

    private func applySuccessfulDiscard() {
        resetForNewSession()
        state = .idle
        byteCount = 0
        lineCount = 0
        durationText = CaptureDisplayFormat.duration(seconds: 0)
        elapsedSeconds = 0
        logs.removeAll()
        previewTruncated = false
        captureError = ""
        saveMessage = "本次日志已作废，采集已停止"
        isDiscarding = false
        discardRequested = false
        restartRestoreMonitorAfterDecision()
    }

    var currentSessionDirectory: URL? {
        rawURL?.deletingLastPathComponent()
    }

    var currentRawLogURL: URL? { rawURL }
    var hasPendingSessionDecision: Bool {
        sessionID != nil && (isCapturing || state == .finalizing || state == .stopping ||
            state == .interrupted || state == .failed)
    }

    func openSaveSheet() {
        guard canSave else { return }
        saveMessage = ""
        saveSheetRequested = true
    }

    var defaultBaseName: String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "MRA-\(f.string(from: Date()))"
    }

    var sessionFolderHint: String {
        guard let raw = rawURL else { return "尚无采集会话" }
        return raw.deletingLastPathComponent().path
    }

    var canStartRawExport: Bool {
        (canSave || finalized != nil) && !isExporting && !isDiscarding
    }

    var canExportEvidencePackage: Bool {
        (canSave || finalized != nil) && !isExporting && !isDiscarding
    }

    func setPreviewVisible(_ visible: Bool) {
        previewVisible = visible
        if visible { reloadVisibleLog() }
    }

    private func baseNameForSession() -> String {
        let trimmed = exportBaseName.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.safeBase(trimmed.isEmpty
            ? workspacePreferences.defaultFileBaseName
            : trimmed)
    }

    func saveRawLog(directory: URL? = nil, baseName: String? = nil) {
        guard canStartRawExport else { return }
        let destinationDirectory = directory
            ?? URL(fileURLWithPath: workspacePreferences.rawLogDirectory, isDirectory: true)
        let base = baseName ?? baseNameForSession()
        beginExport(operation: .rawLog)
        let token = ExportCancellationToken()
        exportCancellationToken = token
        let generation = exportGeneration
        saveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let source = try await self.ensureFinalized(displayName: base)
                guard self.exportGeneration == generation, !token.isCancelled else {
                    throw CancellationError()
                }
                let raw = try source.record.files.first(where: { $0.role == "raw-log" })
                    ?? source.record.files.first ?? {
                        throw SessionZipExportError.missingRaw
                    }()
                let request = RawLogExportRequest(
                    sourceURL: source.rawURL,
                    destinationDirectory: destinationDirectory,
                    baseName: base,
                    sessionID: source.record.sessionID,
                    isPartial: source.record.captureState != .savedVerified,
                    expectedSourceSHA256: raw.sha256)
                let threadProbe = self.exportThreadProbe
                let result: RawLogExportResult = try await Task.detached(priority: .userInitiated) {
                    threadProbe?(.rawLog, pthread_main_np() != 0)
                    return try RawLogExporter.export(
                        request,
                        shouldCancel: {
                            token.isCancelled
                        },
                        progress: { update in
                            Task { @MainActor [weak self] in
                                self?.publishExportProgress(update)
                            }
                        })
                }.value
                guard generation == self.exportGeneration, !token.isCancelled else {
                    if FileManager.default.fileExists(atPath: result.url.path) {
                        self.savedLogURL = result.url
                    }
                    return
                }
                self.savedLogURL = result.url
                self.lastRawExportURL = result.url
                self.saveMessage = "原始日志已保存并校验：\(result.url.lastPathComponent)"
                self.captureError = ""
                self.completeExport(
                    operation: .rawLog,
                    message: "已保存 \(result.url.lastPathComponent)")
                self.restartRestoreMonitorAfterDecision()
            } catch is CancellationError {
                self.failExportCancelled()
            } catch {
                self.failExport(error.localizedDescription)
            }
        }
    }

    func exportEvidencePackage(directory: URL, baseName: String) {
        guard canExportEvidencePackage else { return }
        let destination = Self.uniqueURL(
            in: directory,
            baseName: baseName.lowercased().hasSuffix(".zip") ? String(baseName.dropLast(4)) : baseName)
        let options = SessionZipExportOptions(
            includeTimeline: includeTimeline,
            includeSummary: includeDiagnosticSummary,
            includeUpdaterOutput: includeUpdaterOutput,
            includeBrief: true)
        beginExport(operation: .evidencePackage)
        let token = ExportCancellationToken()
        exportCancellationToken = token
        let generation = exportGeneration
        saveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let source = try await self.ensureFinalized(displayName: baseName)
                guard self.exportGeneration == generation, !token.isCancelled else {
                    throw CancellationError()
                }
                let cdhash = self.appCDHashProvider() ?? "UNVERIFIED"
                let version = self.appVersionOverride
                    ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
                    ?? "1.0.6"
                let zip64Threshold = self.zip64Threshold
                let threadProbe = self.exportThreadProbe
                let outcome: SessionZipExportResult = try await Task.detached(priority: .userInitiated) {
                    threadProbe?(.evidencePackage, pthread_main_np() != 0)
                    return try SessionZipExporter.export(
                        SessionZipExportRequest(
                            source: source,
                            destination: destination,
                            appVersion: version,
                            appCDHash: cdhash,
                            zip64Threshold: zip64Threshold),
                        options: options,
                        shouldCancel: {
                            token.isCancelled
                        },
                        detailedProgress: { update in
                            let mapped = LogExportProgress(
                                operation: .evidencePackage,
                                stage: update.stage,
                                processedBytes: update.stage == .generatingAttachments ||
                                    update.stage == .writingMetadata ||
                                    update.stage == .verifyingArchive ||
                                    update.stage == .publishing
                                    ? nil : update.processedBytes,
                                totalBytes: update.stage == .packagingZIP ? update.totalBytes : nil,
                                elapsedSeconds: update.elapsedSeconds,
                                bytesPerSecond: update.elapsedSeconds > 0.001 && update.totalBytes > 0
                                    ? Double(update.processedBytes) / update.elapsedSeconds : nil,
                                isIndeterminate: update.stage == .generatingAttachments ||
                                    update.stage == .writingMetadata ||
                                    update.stage == .verifyingArchive ||
                                    update.stage == .publishing)
                            Task { @MainActor [weak self] in
                                self?.publishExportProgress(mapped)
                            }
                        })
                }.value
                guard generation == self.exportGeneration, !token.isCancelled else {
                    if FileManager.default.fileExists(atPath: outcome.zipURL.path) {
                        self.savedZipURL = outcome.zipURL
                        self.lastEvidencePackageURL = outcome.zipURL
                    }
                    return
                }
                self.savedZipURL = outcome.zipURL
                self.lastEvidencePackageURL = outcome.zipURL
                self.lastExportManifest = outcome.manifest
                self.lastExportStats = outcome.stats
                self.saveMessage = "证据包已生成并校验：\(outcome.zipURL.lastPathComponent)"
                self.completeExport(
                    operation: .evidencePackage,
                    message: "已导出 \(outcome.zipURL.lastPathComponent)")
                self.restartRestoreMonitorAfterDecision()
            } catch is CancellationError {
                self.failExportCancelled()
            } catch let error as SessionZipExportError {
                self.failExport(error.localizedDescription)
            } catch {
                self.failExport(error.localizedDescription)
            }
        }
    }

    private func ensureFinalized(displayName: String) async throws -> SessionPackageSource {
        if let finalizedSource { return finalizedSource }
        if let finalizeTask { return try await finalizeTask.value }
        guard let id = sessionID else { throw CaptureError.noActiveSession }
        let operation = exportProgress?.operation ?? .evidencePackage
        let task = Task { @MainActor [weak self] () throws -> SessionPackageSource in
            guard let self else { throw CaptureError.noActiveSession }
            let result = try await self.coordinator.finalize(
                sessionID: id,
                mode: .saveOnly,
                displayName: displayName,
                progress: { progress in
                    let stage: LogExportStage
                    switch progress.stage {
                    case "HASHING_RAW": stage = .validatingRaw
                    case "WRITING_METADATA": stage = .writingMetadata
                    case "PREPARING": stage = .preparing
                    default: stage = .preparing
                    }
                    let update = LogExportProgress(
                        operation: operation,
                        stage: stage,
                        processedBytes: progress.totalBytes > 0 ? progress.processedBytes : nil,
                        totalBytes: progress.totalBytes > 0 ? progress.totalBytes : nil,
                        elapsedSeconds: progress.elapsedSeconds,
                        bytesPerSecond: progress.elapsedSeconds > 0.001 && progress.totalBytes > 0
                            ? Double(progress.processedBytes) / progress.elapsedSeconds : nil,
                        isIndeterminate: progress.totalBytes == 0)
                    Task { @MainActor [weak self] in
                        self?.publishExportProgress(update)
                    }
                })
            self.finalized = result
            self.state = result.record.captureState
            let directory = URL(fileURLWithPath: result.sessionJSONPath).deletingLastPathComponent()
            let source = SessionPackageSource(record: result.record, directory: directory)
            self.finalizedSource = source
            return source
        }
        finalizeTask = task
        do {
            let source = try await task.value
            finalizeTask = nil
            return source
        } catch {
            finalizeTask = nil
            throw error
        }
    }

    private func beginExport(operation: LogExportOperation) {
        saveTask?.cancel()
        exportGeneration += 1
        isExporting = true
        isRawExporting = operation == .rawLog
        isPackageExporting = operation == .evidencePackage
        exportProgressText = "准备导出"
        exportFraction = nil
        lastProgressPublish = .distantPast
        lastPublishedStage = nil
        exportProgress = LogExportProgress(
            operation: operation,
            stage: .preparing,
            processedBytes: nil,
            totalBytes: nil,
            elapsedSeconds: 0,
            bytesPerSecond: nil,
            isIndeterminate: true)
    }

    private func publishExportProgress(_ progress: LogExportProgress) {
        let now = Date()
        let stageChanged = progress.stage != lastPublishedStage
        let terminal = progress.stage == .complete ||
            progress.stage == .failed ||
            progress.stage == .cancelled
        guard stageChanged || terminal || now.timeIntervalSince(lastProgressPublish) >= 0.05 else {
            return
        }
        lastProgressPublish = now
        lastPublishedStage = progress.stage
        exportProgress = progress
        exportProgressText = progress.stage.displayName
        exportFraction = progress.fraction
    }

    private func completeExport(operation: LogExportOperation, message: String) {
        let elapsed = exportProgress?.elapsedSeconds ?? 0
        publishExportProgress(LogExportProgress(
            operation: operation,
            stage: .complete,
            processedBytes: exportProgress?.totalBytes,
            totalBytes: exportProgress?.totalBytes,
            elapsedSeconds: elapsed,
            bytesPerSecond: nil,
            isIndeterminate: false,
            message: message))
        isExporting = false
        isRawExporting = false
        isPackageExporting = false
        exportCancellationToken = nil
    }

    private func failExportCancelled() {
        publishExportProgress(LogExportProgress(
            operation: exportProgress?.operation ?? .evidencePackage,
            stage: .cancelled,
            processedBytes: nil,
            totalBytes: nil,
            elapsedSeconds: exportProgress?.elapsedSeconds ?? 0,
            bytesPerSecond: nil,
            isIndeterminate: true,
            message: "导出已取消；原始日志保留。"))
        isExporting = false
        isRawExporting = false
        isPackageExporting = false
        exportCancellationToken = nil
        saveMessage = "导出已取消；原始日志保留。"
    }

    private func failExport(_ reason: String) {
        publishExportProgress(LogExportProgress(
            operation: exportProgress?.operation ?? .evidencePackage,
            stage: .failed,
            processedBytes: nil,
            totalBytes: nil,
            elapsedSeconds: exportProgress?.elapsedSeconds ?? 0,
            bytesPerSecond: nil,
            isIndeterminate: true,
            message: reason))
        isExporting = false
        isRawExporting = false
        isPackageExporting = false
        exportCancellationToken = nil
        saveMessage = "导出失败：\(reason)\n原始日志保留，可重试。"
    }

    func importHistoricalLog(url: URL) {
        guard importState != .analyzing else { return }
        importTask?.cancel()
        importState = .analyzing
        importedFileName = url.lastPathComponent
        importedAnalysis = nil
        importedRawURL = url
        importedDiagnosticURL = nil
        importStatus = "正在只读分析 \(url.lastPathComponent)…"
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let bytes = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        importedFileSize = CaptureDisplayFormat.dataSize(bytes: bytes)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MRA-ImportedLog-\(UUID().uuidString)", isDirectory: true)
        let diagnosticURL = root.appendingPathComponent("diagnostic.log")
        importTask = Task { @MainActor [weak self] in
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try ImportedDiagnosticAnalyzer.analyze(
                        rawURL: url,
                        diagnosticURL: diagnosticURL)
                }.value
                self?.importedAnalysis = result
                self?.importedDiagnosticURL = diagnosticURL
                self?.importState = .completed
                self?.importStatus = "分析完成。原始日志未被修改。"
            } catch {
                self?.importState = .failed
                self?.importStatus = "分析失败：\(error.localizedDescription)"
            }
        }
    }

    func openLastRawExport() {
        guard let url = lastRawExportURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openLastEvidencePackage() {
        guard let url = lastEvidencePackageURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func copyPath(_ url: URL?) {
        guard let url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
    }

    private static func uniqueURL(in directory: URL, baseName: String) -> URL {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let safe = safeBase(baseName)
        for index in 1...999 {
            let name = index == 1 ? "\(safe).zip" : "\(safe)-\(index).zip"
            let url = directory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return directory.appendingPathComponent("\(safe)-\(UUID().uuidString.prefix(8)).zip")
    }

    func save(folder: URL, baseName: String, includeZip: Bool = true, includeLog: Bool = false) {
        guard canSave, let id = sessionID else {
            saveMessage = "当前没有可保存的已停止会话。"
            return
        }
        let base = Self.safeBase(baseName.isEmpty ? defaultBaseName : baseName)
        let zipURL = folder.appendingPathComponent(base + ".zip")
        if FileManager.default.fileExists(atPath: zipURL.path) {
            saveMessage = "目标文件已存在：请改名或选择其他文件夹；不会静默覆盖。"
            return
        }
        saveTask?.cancel()
        exportGeneration += 1
        let generation = exportGeneration
        let exportToken = ExportCancellationToken()
        exportCancellationToken = exportToken
        exportProgressText = "准备导出"
        exportFraction = nil
        saveMessage = "正在保存…"
        savedZipURL = nil
        savedLogURL = nil
        lastExportStats = nil
        lastExportManifest = nil
        isExporting = true
        saveTask = Task { @MainActor in
            defer { self.isExporting = false }
            do {
                self.exportProgressText = "正在 finalize"
                self.exportFraction = nil
                let result: ExportResult
                if let existing = self.finalized {
                    result = existing
                } else {
                    result = try await self.coordinator.finalize(
                        sessionID: id, mode: .saveOnly, displayName: base, progress: nil)
                    guard self.exportGeneration == generation else { return }
                    self.finalized = result
                    self.state = result.record.captureState
                }
                guard self.exportGeneration == generation else { return }
                let sourceDir = URL(fileURLWithPath: result.sessionJSONPath).deletingLastPathComponent()
                let source = SessionPackageSource(record: result.record, directory: sourceDir)
                let cdhash = self.appCDHashProvider() ?? "UNVERIFIED"
                let version = self.appVersionOverride
                    ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
                    ?? "0.2.3"
                self.exportProgressText = "正在封装"
                if let override = self.packageBuildOverride {
                    let built = try override(source, zipURL, base)
                    guard self.exportGeneration == generation else {
                        // Cancel after a successful commit: the file stays; UI follows the commit.
                        return
                    }
                    self.savedZipURL = built
                    self.saveMessage = "保存成功；已导出一个 ZIP，完整原始日志在包内仅保存一份。"
                    self.exportProgressText = "完成"
                    self.exportFraction = 1
                    self.exportCancellationToken = nil
                    UserDefaults.standard.set(folder.path, forKey: "MRA.lastSaveFolder")
                    self.restartRestoreMonitorAfterDecision()
                    return
                }
                let zip64Threshold = self.zip64Threshold
                let threadProbe = self.exportThreadProbe
                let outcome: SessionZipExportResult = try await Task.detached(priority: .userInitiated) {
                    threadProbe?(.evidencePackage, pthread_main_np() != 0)
                    return try SessionZipExporter.export(
                        SessionZipExportRequest(
                            source: source,
                            destination: zipURL,
                            appVersion: version,
                            appCDHash: cdhash,
                            zip64Threshold: zip64Threshold),
                        options: .rawOnly,
                        shouldCancel: { exportToken.isCancelled },
                        progress: { phase, fraction in
                            Task { @MainActor [weak self] in
                                self?.exportProgressText = phase
                                self?.exportFraction = fraction
                            }
                        })
                }.value
                if self.exportGeneration != generation {
                    // If the ZIP was already published, treat as completed.
                    if FileManager.default.fileExists(atPath: zipURL.path) {
                        self.savedZipURL = zipURL
                        self.saveMessage = "保存成功；已导出一个 ZIP，完整原始日志在包内仅保存一份。"
                        self.exportProgressText = "完成"
                        self.exportFraction = 1
                    } else {
                        self.saveMessage = "导出已取消。未留下半截成功文件。"
                        self.exportProgressText = "已取消"
                    }
                    return
                }
                self.savedZipURL = outcome.zipURL
                self.lastExportStats = outcome.stats
                self.lastExportManifest = outcome.manifest
                self.saveMessage = "保存成功；已导出一个 ZIP，完整原始日志在包内仅保存一份。"
                self.exportProgressText = "完成"
                self.exportFraction = 1
                self.exportCancellationToken = nil
                UserDefaults.standard.set(folder.path, forKey: "MRA.lastSaveFolder")
                self.restartRestoreMonitorAfterDecision()
            } catch is CancellationError {
                self.saveMessage = "导出已取消。未留下半截成功文件。"
                self.exportProgressText = "已取消"
                self.exportCancellationToken = nil
            } catch let error as SessionZipExportError {
                self.saveMessage = "保存失败：\(error.localizedDescription)\n会话保留，可重试。"
                self.exportProgressText = "失败"
                self.exportCancellationToken = nil
            } catch {
                self.saveMessage = "保存失败：\(error.localizedDescription)\n会话保留，可重试。"
                self.exportProgressText = "失败"
                self.exportCancellationToken = nil
            }
        }
    }

    func cancelExport() {
        exportGeneration += 1
        exportCancellationToken?.cancel()
        saveTask?.cancel()
        if savedZipURL == nil {
            saveMessage = "导出已取消。未留下半截成功文件。"
            exportProgressText = "已取消"
            isExporting = false
            isRawExporting = false
            isPackageExporting = false
            exportCancellationToken = nil
        }
    }

    func copySavedZip() {
        guard let url = savedZipURL else { return }
        do {
            try pasteboard.copyFileURL(url)
            saveMessage = "已复制 ZIP（原生文件 URL）。"
        } catch {
            saveMessage = "复制失败。ZIP 已成功导出，位置未改变。"
        }
    }

    func revealSavedFiles() {
        guard let zip = savedZipURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([zip])
    }

    private func resetForNewSession() {
        state = .idle
        finalized = nil
        finalizedSource = nil
        sessionID = nil
        rawURL = nil
        savedZipURL = nil
        savedLogURL = nil
        isExporting = false
        exportProgressText = ""
        exportFraction = nil
        lastExportStats = nil
        lastExportManifest = nil
    }

    private var displayTimerPaused = false

    func setDisplayTimerPaused(_ paused: Bool) {
        if paused {
            displayTimerPaused = true
            monitorTask?.cancel()
            monitorTask = nil
        } else {
            let wasPaused = displayTimerPaused
            displayTimerPaused = false
            if isCapturing {
                refreshStatusOnce()
                startMonitor()
            } else if wasPaused {
                refreshStatusOnce()
            }
        }
    }

    private func startMonitor() {
        if displayTimerPaused { return }
        monitorTask?.cancel()
        monitorTask = Task { @MainActor in
            var ticks = 0
            while !Task.isCancelled {
                if let raw = self.rawURL {
                    let snapshot = await self.projection.snapshot(
                        path: raw,
                        maxPreviewLines: self.workspacePreferences.previewLineLimit)
                    if self.byteCount != snapshot.byteCount {
                        self.byteCount = snapshot.byteCount
                    }
                    if self.lineCount != snapshot.lineCount {
                        self.lineCount = snapshot.lineCount
                    }
                    if self.previewVisible,
                       self.previewLines != snapshot.previewLines {
                        self.previewLines = snapshot.previewLines
                    }
                    self.previewTruncated = snapshot.lineCount > snapshot.previewLines.count
                }
                ticks += 1
                if ticks % 5 == 0 {
                    await self.refreshStatusNow()
                }
                try? await Task.sleep(nanoseconds: 700_000_000)
                if Task.isCancelled || self.displayTimerPaused { break }
            }
        }
    }

    private func refreshStatusOnce() {
        Task { @MainActor [weak self] in
            await self?.refreshStatusNow()
        }
    }

    private func refreshStatusNow() async {
        guard let id = sessionID else { return }
        do {
            let status = try await coordinator.getStatus(sessionID: id)
            if self.state != status.state { self.state = status.state }
            if self.byteCount != status.rawByteCount { self.byteCount = status.rawByteCount }
            if self.lineCount != status.rawLineCount { self.lineCount = status.rawLineCount }
            if let started = status.startedAtUTC {
                let end = status.endedAtUTC ?? Date()
                let seconds = max(0, Int(end.timeIntervalSince(started)))
                self.elapsedSeconds = seconds
                let text = CaptureDisplayFormat.duration(seconds: seconds)
                if self.durationText != text { self.durationText = text }
            }
        } catch {
            // Status is observational; never replace capture ownership with a view error.
        }
    }

    private func reloadVisibleLog() {
        guard previewVisible, let raw = rawURL else { return }
        let snapshot = LogPreviewReader.tail(
            url: raw, maxLines: workspacePreferences.previewLineLimit)
        previewLines = snapshot.lines
        previewTruncated = snapshot.truncated
    }

    private static func safeBase(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasSuffix(".zip") { text.removeLast(4) }
        if text.lowercased().hasSuffix(".log") { text.removeLast(4) }
        let bad = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        text = text.components(separatedBy: bad).joined(separator: "_")
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return text.isEmpty ? "MRA-Session" : String(text.prefix(80))
    }
}

/// R11.32A4（GPT #8）：成对只读事实快照的轻量原子盒子。
///
/// 主线程写入（采样注入的只读 provider）；`RestoreEndWatcher` 的兜底计时器
/// 在自有队列上短锁读取。读取永不阻塞主线程，因此主线程瞬时繁忙不会把
/// watcher 队列拖成 `waitUntilExit` 式死锁。
final class RestoreFallbackFactsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var facts: RestoreEndFacts?

    func update(_ next: RestoreEndFacts) {
        lock.lock(); facts = next; lock.unlock()
    }

    func clear() {
        lock.lock(); facts = nil; lock.unlock()
    }

    func read() -> RestoreEndFacts? {
        lock.lock(); defer { lock.unlock() }
        return facts
    }
}
