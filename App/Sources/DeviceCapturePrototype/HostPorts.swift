import Foundation
import MRAHelperCore

enum HostPortListReadState: Equatable, Hashable {
    case notProvided
    case provided([String])

    var values: [String]? {
        if case .provided(let values) = self { return values }
        return nil
    }
}

struct HostPortActiveTransport: Equatable, Hashable {
    var name: String
    var dataRateDescription: String?
    var linkRateDescription: String?
    var superspeedSignalingDescription: String?
    var tunneled: Bool?
    var dataRoleDescription: String?
    var trmStateDescription: String?
}

/// Read-only link facts reported by the port controller (`AppleHPM` /
/// `AppleTCControllerType*`). Every field is optional because a missing
/// property is unknown, not false.
struct HostPortLink: Hashable {
    var portLocation: String? = nil
    var parentPortNumber: Int? = nil
    var parentPortTypeDescription: String? = nil
    var connectionActive: Bool? = nil
    var connectionCount: Int? = nil
    var connectType: Int? = nil
    var connectTypePublished: Int? = nil
    var superSpeedActive: Bool? = nil
    var activeCable: Bool? = nil
    var opticalCable: Bool? = nil
    var powerMode: Int? = nil
    var transportsProvisioned: [String] = []
    var transportsSupported: [String] = []
    var transportsActive: [String] = []
    var transportsProvisionedState: HostPortListReadState = .notProvided
    var transportsSupportedState: HostPortListReadState = .notProvided
    var transportsActiveState: HostPortListReadState = .notProvided
    var activeTransportDetails: [HostPortActiveTransport] = []
    var overcurrentCount: Int? = nil
    var transportsUnauthorized: HostPortListReadState = .notProvided
    var authorizationRequired: Bool? = nil
    var userAuthorizationStatusDescription: String? = nil
    var featuresSupported: HostPortListReadState = .notProvided
    var featuresEnabled: HostPortListReadState = .notProvided
    var cableSpeed: String? = nil
    var dataRateDescription: String? = nil
    var linkRateDescription: String? = nil
    var superspeedSignaling: String? = nil
    /// R11.32A（A1-2）：本链路事实所属的单调时钟采样区间。
    ///
    /// 只在真实读取路径（`HostPortReader.readResult()`）闭合；直接解析文本时为
    /// `nil`（来源批次未知），调用方必须按「不可排序」保守处理。
    var sampleInterval: MonotonicSampleInterval? = nil

    /// Controller-confirmed connection. A published/active USB connect type
    /// or a non-zero connection count is enough; transport flags alone are
    /// not treated as a speed or cable claim.
    var isConnected: Bool {
        if connectionActive == false { return false }
        if let count = connectionCount, count > 0 { return true }
        if let published = connectTypePublished, published != 0 { return true }
        if let type = connectType, type != 0 { return true }
        if !transportsProvisioned.isEmpty,
           transportsProvisioned.contains(where: { $0.caseInsensitiveCompare("CC") != .orderedSame }) {
            return true
        }
        return false
    }

    /// R11.32A（A1-2）：由字段证据推导的三态链路结论（只增不减，绝不改 `isConnected`）。
    ///
    /// - 有肯定连接证据 → `.connected`；
    /// - 明确读到「无连接 / 连接数为 0 / 发布类型为 0」→ `.explicitlyDisconnected`；
    /// - 一个链路字段都没读到（只读到能力数组/根本没读到）→ `.insufficientEvidence`：
    ///   只允许把通道灯降级为未知，绝不据此清卡。
    var linkState: HostPortLinkState {
        if isConnected { return .connected }
        let readAnyLinkField = connectionActive != nil
            || connectionCount != nil
            || connectType != nil
            || connectTypePublished != nil
            || transportsProvisionedState != .notProvided
            || transportsActiveState != .notProvided
        guard readAnyLinkField else { return .insufficientEvidence }
        if connectionActive == false { return .explicitlyDisconnected }
        if connectionCount == 0 { return .explicitlyDisconnected }
        if connectTypePublished == 0 { return .explicitlyDisconnected }
        return .insufficientEvidence
    }

    /// 是否构成「明确断开」的字段证据（可清卡）。必须与
    /// `HostPortLinkConflictArbiter` 的重叠/逆序仲裁配合，绝不只看返回时间。
    var isExplicitlyDisconnected: Bool {
        linkState == .explicitlyDisconnected
    }

    var cableIdentityText: String? {
        var parts: [String] = []
        if let activeCable { parts.append("Active Cable：\(L10n.yesNo(activeCable))") }
        if let opticalCable { parts.append("Optical Cable：\(L10n.yesNo(opticalCable))") }
        return parts.isEmpty ? nil : parts.joined(separator: "；")
    }
}

struct LiveHostPort: Identifiable, Hashable {
    let controller: String
    let portNumber: Int
    let rid: Int
    /// Controller link facts from the same `ioreg -r -c AppleHPM -l` read.
    var link: HostPortLink?
    var id: String { "\(controller):\(portNumber)" }
    var rawTitle: String { "控制器 \(controller) · 端口 \(portNumber) · RID \(rid)" }

    init(controller: String, portNumber: Int, rid: Int, link: HostPortLink? = nil) {
        self.controller = controller
        self.portNumber = portNumber
        self.rid = rid
        self.link = link
    }

    init(_ parsed: ParsedHostPort, link: HostPortLink? = nil) {
        self.init(controller: parsed.controller, portNumber: parsed.portNumber,
                  rid: parsed.rid, link: link)
    }
}

/// R11.32A2（Fix 5）：App 侧的 USB-C 数据口过滤。
///
/// 冻结的共享解析器 `HostPortTextParser` 只抓 `RID`/`PortNumber`，会把
/// `Port-MagSafe 3@1`（`PortTypeDescription = "MagSafe 3"`）也当成数据口。
/// 共享解析器与冻结 helper 载荷本轮不得改动，因此在 App 侧对同一份
/// `ioreg` 文本做节点级二次解析/过滤：
/// - 只有 `+-o Port-USB-C@` 节点才可能是数据口；
/// - `PortTypeDescription` 必须是 `USB-C`；
/// - `ParentBuiltInPortTypeDescription` 若存在也必须是 `USB-C`。
enum HostPortDataPortFilter {
    static func parseUSBDataPorts(_ text: String) -> [ParsedHostPort] {
        var result: [ParsedHostPort] = []
        var controller = ""
        var controllerRID: Int?
        var inPortNode = false
        var portHeaderIsUSBC = false
        var portType: String?
        var parentType: String?
        var portNumber: Int?

        func flushPortNode() {
            defer {
                inPortNode = false
                portHeaderIsUSBC = false
                portType = nil
                parentType = nil
                portNumber = nil
            }
            guard inPortNode, portHeaderIsUSBC,
                  !controller.isEmpty,
                  let rid = controllerRID,
                  let number = portNumber
            else { return }
            // 显式类型必须为 USB-C；旧版 fixture 完全不写类型字段时按
            // `Port-USB-C@` 头兼容（绝不把显式 MagSafe 放进来）。
            if let portType,
               portType.caseInsensitiveCompare("USB-C") != .orderedSame {
                return
            }
            if let parentType,
               parentType.caseInsensitiveCompare("USB-C") != .orderedSame {
                return
            }
            result.append(ParsedHostPort(
                controller: controller,
                portNumber: number,
                rid: rid))
        }

        for line in text.split(separator: "\n").map(String.init) {
            if line.contains("+-o AppleHPM") {
                let isChildNode = line.contains("AppleHPMDevice")
                    || line.contains("AppleHPMUserClient")
                if isChildNode { continue }
                flushPortNode()
                controller = ""
                controllerRID = nil
                if let range = line.range(of: "id 0x") {
                    controller = String(
                        line[range.upperBound...]
                            .prefix { $0 != "," && $0 != " " })
                }
                continue
            }
            if line.contains("+-o Port-") {
                flushPortNode()
                inPortNode = true
                portHeaderIsUSBC = line.contains("Port-USB-C@")
                if let at = line.firstIndex(of: "@") {
                    portNumber = Int(
                        line[line.index(after: at)...]
                            .prefix { $0.isNumber })
                }
                continue
            }
            if line.contains("+-o ") {
                if inPortNode { flushPortNode() }
                continue
            }
            if inPortNode {
                if let value = quotedValue(line, key: "PortTypeDescription") {
                    portType = value
                } else if let value = quotedValue(
                    line, key: "ParentBuiltInPortTypeDescription") {
                    parentType = value
                } else if let value = integerValue(
                    line, key: "PortNumber") {
                    portNumber = value
                }
            } else if let value = integerValue(line, key: "RID") {
                controllerRID = value
            }
        }
        flushPortNode()
        return result.sorted {
            ($0.controller, $0.portNumber) < ($1.controller, $1.portNumber)
        }
    }

    /// 防御性二次过滤：任何显式报告非 USB-C 的链路事实都不再进入发现列表。
    static func isDisplayableUSBDataPort(_ live: LiveHostPort) -> Bool {
        guard let parent = live.link?.parentPortTypeDescription,
              !parent.isEmpty else { return true }
        return parent.caseInsensitiveCompare("USB-C") == .orderedSame
    }

    private static func quotedValue(_ line: String, key: String) -> String? {
        guard let keyRange = line.range(of: "\"\(key)\" = ") else {
            return nil
        }
        let rest = line[keyRange.upperBound...]
        guard let start = rest.firstIndex(of: "\"") else { return nil }
        let valueStart = rest.index(after: start)
        guard let end = rest[valueStart...].firstIndex(of: "\"") else {
            return nil
        }
        let value = rest[valueStart..<end]
        return value.isEmpty ? nil : String(value)
    }

    private static func integerValue(_ line: String, key: String) -> Int? {
        guard let range = line.range(of: "\"\(key)\" = ") else { return nil }
        return Int(line[range.upperBound...].prefix { $0.isNumber })
    }
}

enum HostPortReader {
    enum Result {
        case success([LiveHostPort])
        case failed(String)
    }

    static func read() -> [LiveHostPort] {
        if case .success(let ports) = readResult() { return ports }
        return []
    }

    static func readResult() -> Result {
        readResultObservingInterval().result
    }

    /// R11.32A（A1-2）：读取 HPM 事实，同时在**单调时钟**上闭合本次采样区间，
    /// 并把同一区间挂到每条 `HostPortLink.sampleInterval` 上。
    ///
    /// 这是「所有 USB 与 HPM 采样都记录单调时钟起止 + 批次号」的 HPM 侧落地；
    /// 批次号只用于区分采样轮次，绝不参与「谁更新」的猜测。
    static func readResultObservingInterval() -> HostPortReadObservation {
        let startNs = MonotonicClock.nowNanoseconds()
        let batchID = nextSampleBatchID()
        let result = readResultLockingInterval(startNs: startNs, batchID: batchID)
        return result
    }

    private static func readResultLockingInterval(
        startNs: UInt64,
        batchID: UInt64
    ) -> HostPortReadObservation {
        let finish: (Result) -> HostPortReadObservation = { result in
            let interval = MonotonicSampleInterval(
                startNs: startNs,
                endNs: MonotonicClock.nowNanoseconds(),
                batchID: batchID)
            if case .success(var ports) = result {
                for index in ports.indices {
                    ports[index].link?.sampleInterval = interval
                }
                return HostPortReadObservation(
                    result: .success(ports), interval: interval)
            }
            return HostPortReadObservation(result: result, interval: interval)
        }
        // R11.31.17：与 ObservedDeviceReader 共用硬超时 + SIGTERM→SIGKILL
        // 兜底，禁止 readDataToEndOfFile + waitUntilExit 永久阻塞线程。
        let run = ObservedDeviceReader.runProcessWithHardTimeout(
            executable: URL(fileURLWithPath: "/usr/sbin/ioreg"),
            arguments: ["-r", "-c", "AppleHPM", "-l"],
            timeout: 2.5)
        if run.timedOut {
            return finish(.failed(run.stdoutReaderCompleted
                ? "timeout" : "timeout: stdout incomplete"))
        }
        guard run.stdoutReaderCompleted else {
            return finish(.failed("timeout: stdout incomplete"))
        }
        guard run.exitCode == 0 else {
            return finish(.failed(
                "exit \(run.exitCode.map(String.init) ?? "unknown")"))
        }
        let text = String(data: run.stdout, encoding: .utf8) ?? ""
        return finish(.success(parse(text)))
    }

    // MARK: - 采样批次号（进程内单调递增）

    private static let sampleBatchLock = NSLock()
    private static var sampleBatchCounter: UInt64 = 0

    static func nextSampleBatchID() -> UInt64 {
        sampleBatchLock.lock()
        defer { sampleBatchLock.unlock() }
        sampleBatchCounter &+= 1
        return sampleBatchCounter
    }

    /// Parse `ioreg -r -c AppleHPM -l` text. The triplet still comes from the
    /// shared parser; link facts are attached from the same text (no extra
    /// process, no extra polling source).
    static func parse(_ text: String) -> [LiveHostPort] {
        let links = HostPortLinkTextParser.parse(text)
        // R11.32A2（Fix 5.1）：MagSafe / 非 USB-C 供电口不得进入发现列表。
        return HostPortDataPortFilter.parseUSBDataPorts(text).map { parsed in
            let key = HostPortLinkTextParser.key(controller: parsed.controller,
                                                 portNumber: parsed.portNumber)
            return LiveHostPort(parsed, link: links[key])
        }
    }
}

/// Parses the controller-level link properties for each `Port-USB-C@N`.
/// Only reads properties; it never opens a user client or sends a VDM.
enum HostPortLinkTextParser {
    static func key(controller: String, portNumber: Int) -> String {
        "\(controller.lowercased()):\(portNumber)"
    }

    static func parse(_ text: String) -> [String: HostPortLink] {
        var result: [String: HostPortLink] = [:]
        var controller = ""
        var rid: Int?
        var portNumber: Int?
        var portProperties: [String: String] = [:]
        var transportProperties: [[String: String]] = []
        var currentTransportIndex: Int?
        var inPort = false
        var inPortProperties = false

        func finishTransport() {
            currentTransportIndex = nil
        }
        func flush() {
            defer {
                portProperties = [:]
                transportProperties = []
                currentTransportIndex = nil
                portNumber = nil
                inPort = false
                inPortProperties = false
            }
            guard inPort, !controller.isEmpty, let portNumber else { return }
            result[key(controller: controller, portNumber: portNumber)] = makeLink(
                properties: portProperties,
                activeTransports: transportProperties.compactMap {
                    makeActiveTransport(properties: $0, portNumber: portNumber)
                },
                rid: rid)
        }

        for line in text.split(separator: "\n").map(String.init) {
            if line.contains("+-o AppleHPM") {
                let isChild = line.contains("AppleHPMDevice") || line.contains("AppleHPMUserClient")
                if isChild { continue }
                flush()
                if let range = line.range(of: "id 0x") {
                    controller = String(line[range.upperBound...].prefix { $0 != "," && $0 != " " })
                }
                rid = nil
                continue
            }
            if line.contains("+-o Port-USB-C@") {
                flush()
                inPort = true
                inPortProperties = true
                portNumber = parsePortNumberFromHeader(line)
                continue
            }
            if line.contains("+-o ") {
                guard inPort else { continue }
                finishTransport()
                inPortProperties = false
                if line.contains("IOPortTransportState") {
                    transportProperties.append([:])
                    currentTransportIndex = transportProperties.indices.last
                }
                continue
            }
            guard inPort else {
                if let range = line.range(of: "\"RID\" = ") {
                    rid = Int(line[range.upperBound...].prefix { $0.isNumber })
                }
                continue
            }
            guard let (key, value) = property(line) else { continue }
            if inPortProperties {
                portProperties[key] = value
                if key == "PortNumber", let number = Int(value) {
                    portNumber = number
                }
            } else if let currentTransportIndex {
                transportProperties[currentTransportIndex][key] = value
            }
        }
        flush()
        return result
    }

    private static func makeLink(
        properties: [String: String],
        activeTransports: [HostPortActiveTransport],
        rid: Int?
    ) -> HostPortLink {
        _ = rid
        let provisionedState = arrayState(properties["TransportsProvisioned"])
        let supportedState = arrayState(properties["TransportsSupported"])
        let activeState = arrayState(properties["TransportsActive"])
        return HostPortLink(
            portLocation: text(properties["port-location"]),
            parentPortNumber: int(properties["ParentBuiltInPortNumber"]),
            parentPortTypeDescription: text(properties["ParentBuiltInPortTypeDescription"]),
            connectionActive: bool(properties["ConnectionActive"]),
            connectionCount: int(properties["ConnectionCount"]),
            connectType: int(properties["IOAccessoryUSBConnectType"]),
            connectTypePublished: int(properties["IOAccessoryUSBConnectTypePublished"]),
            superSpeedActive: bool(properties["IOAccessoryUSBSuperSpeedActive"]),
            activeCable: bool(properties["ActiveCable"]),
            opticalCable: bool(properties["OpticalCable"]),
            powerMode: int(properties["IOAccessoryPowerMode"]),
            transportsProvisioned: provisionedState.values ?? [],
            transportsSupported: supportedState.values ?? [],
            transportsActive: activeState.values ?? [],
            transportsProvisionedState: provisionedState,
            transportsSupportedState: supportedState,
            transportsActiveState: activeState,
            activeTransportDetails: activeTransports,
            overcurrentCount: int(properties["Overcurrent Count"]),
            transportsUnauthorized: arrayState(properties["TransportsUnauthorized"]),
            authorizationRequired: bool(properties["AuthorizationRequired"]),
            userAuthorizationStatusDescription:
                text(properties["UserAuthorizationStatusDescription"]),
            featuresSupported: arrayState(properties["FeaturesSupported"]),
            featuresEnabled: arrayState(properties["FeaturesEnabled"]),
            cableSpeed: text(properties["CableSpeed"]),
            dataRateDescription: text(properties["DataRateDescription"]),
            linkRateDescription: text(properties["LinkRateDescription"]),
            superspeedSignaling: text(properties["SuperSpeedSignalingDescription"]))
    }

    private static func makeActiveTransport(
        properties: [String: String],
        portNumber: Int
    ) -> HostPortActiveTransport? {
        guard bool(properties["Active"]) == true,
              int(properties["ParentBuiltInPortNumber"]) == portNumber,
              let parentType = text(properties["ParentBuiltInPortTypeDescription"]),
              parentType.caseInsensitiveCompare("USB-C") == .orderedSame,
              let name = text(properties["TransportTypeDescription"]) else {
            return nil
        }
        return HostPortActiveTransport(
            name: name,
            dataRateDescription: text(properties["DataRateDescription"]),
            linkRateDescription: text(properties["LinkRateDescription"]),
            superspeedSignalingDescription:
                text(properties["SuperSpeedSignalingDescription"]),
            tunneled: bool(properties["Tunneled"]),
            dataRoleDescription: text(properties["DataRoleDescription"]),
            trmStateDescription: text(properties["TRMStateDescription"]))
    }

    private static func parsePortNumberFromHeader(_ line: String) -> Int? {
        guard let at = line.range(of: "@") else { return nil }
        return Int(line[at.upperBound...].prefix { $0.isNumber })
    }

    private static func property(_ line: String) -> (String, String)? {
        guard let first = line.firstIndex(of: "\""),
              let second = line[line.index(after: first)...].firstIndex(of: "\"") else {
            return nil
        }
        let key = String(line[line.index(after: first)..<second])
        let after = line[line.index(after: second)...]
        guard let equals = after.range(of: "=") else { return nil }
        let value = after[equals.upperBound...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (key, value)
    }

    private static func text(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        if let first = value.firstIndex(of: "\""),
           let end = value[value.index(after: first)...].firstIndex(of: "\"") {
            value = String(value[value.index(after: first)..<end])
        } else {
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "<>()"))
        }
        return value.isEmpty ? nil : value
    }

    private static func bool(_ raw: String?) -> Bool? {
        guard let value = text(raw)?.lowercased() else { return nil }
        if value == "yes" || value == "true" { return true }
        if value == "no" || value == "false" { return false }
        return nil
    }

    private static func int(_ raw: String?) -> Int? {
        guard let value = text(raw) else { return nil }
        if value.lowercased().hasPrefix("0x") { return Int(value.dropFirst(2), radix: 16) }
        return Int(value)
    }

    private static func array(_ raw: String?) -> [String] {
        guard let raw else { return [] }
        let range = raw.range(of: "(")?.upperBound
        let content = range.map { String(raw[$0...]) } ?? raw
        return content
            .replacingOccurrences(of: ")", with: "")
            .split(separator: ",")
            .compactMap { token -> String? in
                let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                return value.isEmpty ? nil : value
            }
    }

    private static func arrayState(_ raw: String?) -> HostPortListReadState {
        raw == nil ? .notProvided : .provided(array(raw))
    }
}


// MARK: - R11.32A Track A1-2：单调采样区间、三态链路与重叠/逆序冲突仲裁
//
// 合同硬约束：
// - 所有 USB 与 HPM 采样都记录 `MonotonicSampleInterval`（单调时钟起止 + 批次号），
//   严禁 `Date` 与 uptime 混比；
// - 「HPM 先开始 → USB 后读到设备 → HPM 最后逆序返回断开」或两区间重叠/不可排序/
//   同批次交错时，**绝不凭返回时间清卡**：保留 USB 观察并标「待核对」；
// - `insufficientEvidence` 只把通道灯降级为「未知」，绝不改变保留卡、绝不续期心跳。

/// HPM 读取结果 + 本次采样的单调时钟区间。
struct HostPortReadObservation {
    var result: HostPortReader.Result
    var interval: MonotonicSampleInterval
}

/// HPM（`AppleHPM`）读取与 USB 观察的重叠/逆序冲突仲裁（纯函数，零副作用）。
///
/// 这是 A1-2「误清根治」的唯一判定入口：`Models.swift` 的清除点（Wave 2 粘合）
/// 必须只在返回 `.explicitlyDisconnected` 时清卡；其余状态一律保留展示并
/// 按需标「待核对」。
enum HostPortLinkConflictArbiter {
    /// 归并一次 HPM 判定与一次 USB 观察，返回**唯一可信**的链路结论。
    ///
    /// - Parameters:
    ///   - hpm: HPM 字段证据推导出的三态结论（`HostPortLink.linkState`）。
    ///   - hpmInterval: HPM 采样区间；`nil` 表示来源批次未知 → 不可排序。
    ///   - usbObservationInterval: USB 观察区间；`nil` → 不可排序。
    ///   - usbSawDevice: 本轮 USB 观察是否读到设备（含单点出现证据）。
    ///   - explicitRemovalEvent: 是否存在**可归属的移除事件**（同代际、同端口、
    ///     同 location 的 USB 移除）。这是唯一能直接清卡的事件证据。
    ///   - usbCompleteSnapshot: USB 观察是否为一次**完整枚举快照**（可判定「确实没有设备」）。
    static func resolve(
        hpm: HostPortLinkState,
        hpmInterval: MonotonicSampleInterval?,
        usbObservationInterval: MonotonicSampleInterval?,
        usbSawDevice: Bool,
        explicitRemovalEvent: Bool = false,
        usbCompleteSnapshot: Bool = false
    ) -> HostPortLinkState {
        // 1) 可归属移除事件：唯一能直接判「明确断开」的事件证据。
        if explicitRemovalEvent && !usbSawDevice {
            return .explicitlyDisconnected
        }

        // 2) 没有 USB 出现证据、也没有 HPM 断开矛盾：HPM 的肯定证据直接采信。
        if hpm == .connected { return .connected }

        // 3) HPM 读取失败/不完整：USB 出现证据是唯一肯定证据。
        if hpm == .insufficientEvidence {
            return usbSawDevice ? .connected : .insufficientEvidence
        }

        // 4) HPM 判「明确断开」，但 USB 读到了设备：必须做区间仲裁。
        guard hpm == .explicitlyDisconnected, usbSawDevice else {
            // 无 USB 出现证据的明确断开：不存在需要解的冲突。
            return hpm == .explicitlyDisconnected
                ? .explicitlyDisconnected
                : .insufficientEvidence
        }
        guard let hpmInterval, let usbInterval = usbObservationInterval else {
            return .insufficientEvidence
        }
        // 同批次内的两点交错属于同一批采样，不可排序（禁止按返回时间猜）。
        if hpmInterval.batchID == usbInterval.batchID {
            return .insufficientEvidence
        }
        // 重叠 / 共享端点 / 不可排序 → 证据不足，仅灯降级，保留卡。
        guard hpmInterval.isOrdered(with: usbInterval) else {
            return .insufficientEvidence
        }
        if usbInterval.isStrictlyAfter(hpmInterval) {
            // USB 观察严格晚于 HPM 采样：以更新的 USB 出现证据为准。
            return .connected
        }
        // HPM 采样严格晚于 USB 出现观察：只有「后续完整 USB 快照」才能解冲突；
        // 否则保留设备并待核对，绝不据 HPM 的返回顺序清卡。
        return .insufficientEvidence
    }

    /// 是否需要给用户可见的「待核对」标记。
    static func needsReview(_ state: HostPortLinkState, hadConflictingEvidence: Bool) -> Bool {
        state == .insufficientEvidence && hadConflictingEvidence
    }

    /// 展示文案；无需标记时返回 nil。
    static func reviewBadgeText(for state: HostPortLinkState,
                                hadConflictingEvidence: Bool) -> String? {
        needsReview(state, hadConflictingEvidence: hadConflictingEvidence) ? "待核对" : nil
    }
}

/// 展示层保留卡模式：门禁未通过时只能「保留但标过期」，绝不冒充当前连接。
enum RetainedCardDisplayMode: String, Equatable, Sendable {
    /// 门禁全部通过，且链路结论为已连接。
    case current
    /// 有设备保留，但 USB/HPM 证据重叠/逆序，需要标「待核对」。
    case retainedPendingReview
    /// 心跳不新鲜 / ECID / 端口 / 连接代际不匹配：保留仅作历史，绝不续期。
    case retainedStale
    /// 明确断开：可以清卡。
    case cleared
}

struct RetainedCardDisplayDecision: Equatable, Sendable {
    var mode: RetainedCardDisplayMode
    var keepsCard: Bool
    var showsReviewBadge: Bool
    var reason: String

    var badgeText: String? {
        switch mode {
        case .current: return nil
        case .retainedPendingReview: return "待核对"
        case .retainedStale: return "已过期"
        case .cleared: return nil
        }
    }
}

/// 展示层保留门禁：**绝不**自行续期心跳、ECID、端口或连接代际。
///
/// 纯函数口径：调用方必须传入真实的（未被展示层改写的）门禁事实；
/// 本函数只决定展示模式，绝不修改任何状态或时间戳。
enum RetainedCardDisplayGate {
    static func decide(
        heartbeatFresh: Bool,
        ecidMatches: Bool,
        portKeyMatches: Bool,
        generationMatches: Bool,
        arbitration: HostPortLinkState,
        hadConflictingEvidence: Bool = false
    ) -> RetainedCardDisplayDecision {
        if arbitration.isExplicitDisconnect {
            return RetainedCardDisplayDecision(
                mode: .cleared,
                keepsCard: false,
                showsReviewBadge: false,
                reason: "可归属移除事件/后续完整 USB 快照确认断开")
        }
        let gatesPass = heartbeatFresh && ecidMatches
            && portKeyMatches && generationMatches
        guard gatesPass else {
            return RetainedCardDisplayDecision(
                mode: .retainedStale,
                keepsCard: true,
                showsReviewBadge: false,
                reason: "心跳/ECID/端口/连接代际门禁未通过，保留仅作历史")
        }
        if arbitration == .insufficientEvidence {
            return RetainedCardDisplayDecision(
                mode: .retainedPendingReview,
                keepsCard: true,
                showsReviewBadge: hadConflictingEvidence,
                reason: hadConflictingEvidence
                    ? "USB/HPM 采样重叠或逆序，保留设备并待核对"
                    : "采样不可排序，通道灯降级为未知")
        }
        return RetainedCardDisplayDecision(
            mode: .current,
            keepsCard: true,
            showsReviewBadge: false,
            reason: "门禁与链路证据一致")
    }
}

extension LiveHostPort {
    /// 运行期身份。`physicalRoot` 缺省时用「控制器」保守根，绝不跨控制器合并。
    func runtimeIdentity(physicalRoot: String? = nil) -> RuntimePortIdentity {
        let root = physicalRoot ?? RuntimePortIdentity.unknownRootFingerprint(
            forController: controller)
        return RuntimePortIdentity(
            physicalRoot: root,
            controller: controller,
            portNumber: portNumber,
            rid: (rid == 0) ? nil : rid)
    }
}

// MARK: - R11.32A Track A1-3：四路通道展示快照

/// 把 HPM 链路事实转换成**纯展示**的四路通道快照。
///
/// 约束：
/// - 四路严格三态（活跃 / 已读未活跃 / 未知），绝不承诺 CC1/CC2 极性与电气测量；
/// - 槽位能力从 `TransportsSupported` 另存，空闲或只插 USB2 时**不降级**；
/// - 证据不足时只把通道灯降级为未知，槽位能力与 PD 归属保持独立计算。
enum PortChannelSnapshotBuilder {
    static func snapshot(
        identity: RuntimePortIdentity,
        link: HostPortLink?,
        sampledInterval: MonotonicSampleInterval?,
        powerDelivery: PortPowerDeliveryAttribution = .unknown
    ) -> PortChannelDisplaySnapshot {
        let capability = slotCapability(from: link)
        guard let link else {
            return PortChannelDisplaySnapshot.unknown(
                identity: identity,
                sampledInterval: sampledInterval)
        }
        let linkState = link.linkState
        let connected = link.isConnected
        let explicitInactiveRead = link.connectionActive == false
            || link.connectionCount == 0
        let provisioned = link.transportsProvisioned.map { $0.lowercased() }
        let activeTransports = link.transportsActive.map { $0.lowercased() }
        let supportedTransportTokens = link.transportsSupported.map { $0.lowercased() }
        let details = link.activeTransportDetails.map {
            ($0.name + " " + ($0.dataRateDescription ?? "")
                + " " + ($0.linkRateDescription ?? "")).lowercased()
        }

        // CC 连接检测：只回答「有连接 / 无连接」，不承诺概率或极性。
        let cc: PortChannelState
        if connected {
            cc = .active
        } else if explicitInactiveRead {
            cc = .readInactive
        } else if provisioned.contains(where: { $0.contains("cc") }) {
            cc = .readInactive
        } else {
            cc = .unknown
        }

        // USB2 / USB3：R11.32A7 真值修复。
        // - `TransportsActive` 已提供时，严格只认真值数组，绝不跨分支用
        //   `superSpeedActive` 反推：否则纯 CC（未拉起 USB2）会虚亮 USB2 灯，
        //   且 superSpeed=true 时也不能据此点亮 USB3。
        // - 仅当 `TransportsActive` 未提供（`.notProvided`）时，保留既有
        //   `superSpeedActive` 兜底推断与旧分支，保证既有 fixture/单测兼容。
        let usb2: PortChannelState
        let usb3: PortChannelState
        if link.transportsActiveState != .notProvided {
            usb2 = connected && activeTransports.contains(where: {
                $0.contains("usb2")
            }) ? .active : .readInactive
            usb3 = connected && activeTransports.contains(where: {
                $0.contains("usb3") || $0.contains("superspeed")
            }) ? .active : .readInactive
        } else if let superSpeed = link.superSpeedActive {
            if connected {
                if superSpeed {
                    usb2 = .readInactive
                    usb3 = .active
                } else {
                    usb2 = .active
                    usb3 = .readInactive
                }
            } else if explicitInactiveRead {
                usb2 = .readInactive
                usb3 = .readInactive
            } else {
                usb2 = .unknown
                usb3 = .unknown
            }
        } else if connected, activeTransports.contains(where: {
            $0.contains("usb3") || $0.contains("superspeed")
        }) {
            usb2 = .readInactive
            usb3 = .active
        } else if connected, activeTransports.contains(where: { $0.contains("usb2") }) {
            usb2 = .active
            usb3 = .readInactive
        } else if explicitInactiveRead {
            usb2 = .readInactive
            usb3 = .readInactive
        } else {
            usb2 = .unknown
            usb3 = .unknown
        }

        // 雷雳 / USB4：只认真实活跃传输，绝不把「支持」当成「活跃」。
        // R11.32A7：`CIO`（雷雳控制器）与 `slotCapability` 口径一致，双源均认。
        let thunderboltActive = details.contains {
            $0.contains("thunderbolt") || $0.contains("usb4") || $0.contains("cio")
        } || activeTransports.contains {
            $0.contains("thunderbolt") || $0.contains("usb4") || $0.contains("cio")
        }
        let thunderbolt: PortChannelState
        if thunderboltActive {
            thunderbolt = .active
        } else if link.transportsActiveState != .notProvided {
            thunderbolt = .readInactive
        } else if supportedTransportTokens.contains(where: {
            $0.contains("thunderbolt") || $0.contains("usb4")
        }), explicitInactiveRead {
            thunderbolt = .readInactive
        } else {
            thunderbolt = .unknown
        }

        var snapshot = PortChannelDisplaySnapshot(
            identity: identity,
            linkState: linkState,
            ccConnectionDetection: cc,
            usb2: usb2,
            usb3: usb3,
            thunderbolt: thunderbolt,
            slotCapability: capability,
            powerDelivery: powerDelivery,
            sampledInterval: sampledInterval)
        if linkState == .insufficientEvidence {
            snapshot = snapshot.downgradedToInsufficientEvidence()
        }
        return snapshot
    }

    /// 槽位硬件能力（未知 ≠ 不支持）。只读取已读到的 supported 数组。
    static func slotCapability(from link: HostPortLink?) -> PortSlotCapability {
        guard let link, link.transportsSupportedState != .notProvided else {
            return .unknown
        }
        let supported = link.transportsSupported.map { $0.lowercased() }
        return PortSlotCapability(
            supportsUSB2: supported.contains(where: {
                $0.contains("usb2") || $0.contains("usb 2")
            }),
            supportsUSB3: supported.contains(where: {
                $0.contains("usb3") || $0.contains("usb 3")
                    || $0.contains("superspeed")
            }),
            supportsThunderbolt: supported.contains(where: {
                $0.contains("thunderbolt") || $0.contains("usb4")
                    || $0.contains("tbt") || $0.contains("cio")
            }),
            sourceDescription: "TransportsSupported")
    }
}

// MARK: - R11.32A7：纯 CC 线缆引导与主动线标注

/// 纯 CC 未拉起 USB2 的线缆提示类型（纯展示投影，不触发任何设备动作）。
enum PortCableTransportHintKind: Equatable, Sendable {
    case none
    case ccOnlyNoUSB2(isActiveCable: Bool)
}

/// R11.32A7：由 HPM 链路事实推导的线缆提示（Track 2 直接消费）。
///
/// 判定只综合 `TransportsActive ∪ ActiveTransportDetails` 双源并集（小写化、
/// 过滤空串）：仅当「已连接、未观察到 USB 设备、`TransportsActive` 已提供、
/// 含 `CC` 且不含任何 `usb2`/`usb3`/`superspeed`/`cio`/`thunderbolt`/`usb4`/
/// `displayport`/`dp` 令牌」时才提示「仅激活 CC、未拉起 USB2」，避免在 CIO
/// 雷雳或 DP Alt Mode 外接显示器下自相矛盾误报；其余场景一律静默。
struct PortCableTransportHint: Equatable, Sendable {
    let kind: PortCableTransportHintKind
    /// 冻结原文："主动线"（仅 `link.isConnected == true && link.activeCable == true`
    /// 时返回；UI 显示前经 `L10n.t` 包裹）。
    let cableBadgeText: String?
    /// 冻结原文（UI 显示前统一经 `L10n.t` 包裹）：
    /// - activeCable == true:
    ///   "当前主动雷雳线仅激活 CC、未拉起 USB2，若已触发 DFU 请拔插一次或换用普通被动 USB-C 数据线。"
    /// - activeCable != true:
    ///   "当前线缆仅激活 CC、未拉起 USB2（常见于雷雳 3/4/5 线或纯充电线），若已触发 DFU 请拔插一次或换用普通被动 USB-C 数据线。"
    let hintText: String?

    static func evaluate(
        link: HostPortLink?,
        hasObservedUSBDevice: Bool
    ) -> PortCableTransportHint {
        let isConnected = link?.isConnected == true
        let isActiveCable = link?.activeCable == true
        let cableBadgeText = isConnected && isActiveCable ? "主动线" : nil

        // 双源并集：TransportsActive ∪ ActiveTransportDetails（小写化、过滤空串）。
        let activeTokens = (link?.transportsActive ?? [])
            .map { $0.lowercased() }
            .filter { !$0.isEmpty }
        let detailTokens = (link?.activeTransportDetails ?? [])
            .map { $0.name.lowercased() }
            .filter { !$0.isEmpty }
        let allActiveTokens = activeTokens + detailTokens

        // 任一「非纯 CC 数据通道」令牌出现即静默（与冻结契约逐字一致）。
        let nonCCOnlyTokens = [
            "usb2", "usb3", "superspeed", "cio", "thunderbolt",
            "usb4", "displayport", "dp",
        ]
        let isCCOnlyNoUSB2 = isConnected
            && !hasObservedUSBDevice
            && link?.transportsActiveState != .notProvided
            && allActiveTokens.contains(where: { $0.contains("cc") })
            && !allActiveTokens.contains(where: { token in
                nonCCOnlyTokens.contains(where: { token.contains($0) })
            })
        guard isCCOnlyNoUSB2 else {
            return PortCableTransportHint(
                kind: .none,
                cableBadgeText: cableBadgeText,
                hintText: nil)
        }
        return PortCableTransportHint(
            kind: .ccOnlyNoUSB2(isActiveCable: isActiveCable),
            cableBadgeText: cableBadgeText,
            hintText: isActiveCable
                ? "主动雷雳线仅激活 CC、未拉起 USB2 · 若已触发 DFU 请拔插一次或换用普通 USB-C 线"
                : "仅激活 CC、未拉起 USB2 · 若已触发 DFU 请拔插一次或换用普通 USB-C 线")
    }
}
