import Foundation
import Combine

// MARK: - R11.32A A2-4：两步插线校准（只读观察，不发送任何设备指令）

/// 一次宿主端口观察。`connected` 是控制器读取到的连接状态；不据此推断身份。
/// 纯 PD（只看到 CC 连接检测、没有 USB 数据证据）只能确认物理连接，
/// **严禁**据此生成 USB location 或 RID。
struct CalibrationPortObservation: Identifiable, Hashable {
    let id: String
    let controller: String
    let portNumber: Int
    let rid: Int
    let connected: Bool
    let transports: [String]
    /// 运行期物理根（不同 controller 视为不同根；未知为 nil，不猜测）。
    var physicalRoot: String? = nil
    /// USB 设备枚举读到的 location；只有存在 USB 数据证据时才允许填充。
    var usbLocation: String? = nil
    /// 该口是否已有 USB 数据证据（USB2 / USB3 / 雷雳任一被配置或激活）。
    var hasUSBDataEvidence: Bool = false

    init(id: String,
         controller: String,
         portNumber: Int,
         rid: Int,
         connected: Bool,
         transports: [String],
         physicalRoot: String? = nil,
         usbLocation: String? = nil,
         hasUSBDataEvidence: Bool = false) {
        self.id = id
        self.controller = controller
        self.portNumber = portNumber
        self.rid = rid
        self.connected = connected
        self.transports = transports
        self.physicalRoot = physicalRoot
        self.usbLocation = usbLocation
        self.hasUSBDataEvidence = hasUSBDataEvidence
    }

    var label: String {
        "控制器 \(controller) · PortNumber \(portNumber) · RID \(rid)"
    }

    var resolvedPhysicalRoot: String {
        if let physicalRoot, !physicalRoot.isEmpty { return physicalRoot }
        return controller.isEmpty ? "unknown-root" : "hpm:\(controller)"
    }

    /// USB 数据证据：显式标记，或任一已配置/激活传输不是纯 CC。
    /// 旧调用点只填 `transports`（如 ["CC","USB2"]）时仍能正确判为非纯 PD。
    var hasUSBDataEvidenceResolved: Bool {
        if hasUSBDataEvidence { return true }
        return transports.contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare("CC") != .orderedSame
        }
    }

    /// 纯 PD / 仅 CC：可以确认物理连接，但不足以生成 USB location / RID。
    var isPurePDConnection: Bool { connected && !hasUSBDataEvidenceResolved }
}

/// 一次端口读取结论。**读失败绝不等于空集合**（A2-4 明确要求）。
enum CalibrationObservationRead: Equatable {
    case success([CalibrationPortObservation])
    case failed(String)

    var observations: [CalibrationPortObservation]? {
        if case .success(let value) = self { return value }
        return nil
    }

    var failureReason: String? {
        if case .failed(let reason) = self { return reason }
        return nil
    }

    var isSuccess: Bool { observations != nil }
}

@MainActor
protocol CalibrationObservationSource {
    var isSimulated: Bool { get }
    /// P1-4：主机端口读取必须在后台执行，调用方在 MainActor 上 await。
    func snapshot() async -> CalibrationObservationRead
}

struct LiveCalibrationObservationSource: CalibrationObservationSource {
    var isSimulated: Bool { false }

    func snapshot() async -> CalibrationObservationRead {
        let result = await Task.detached(priority: .utility) {
            HostPortReader.readResult()
        }.value
        switch result {
        case .failed(let reason):
            return .failed(reason)
        case .success(let ports):
            return .success(ports.map { port in
                let link = port.link
                let evidence = Self.hasUSBDataEvidence(link: link)
                return CalibrationPortObservation(
                    id: port.id,
                    controller: port.controller,
                    portNumber: port.portNumber,
                    rid: port.rid,
                    connected: link?.isConnected ?? false,
                    transports: link?.transportsProvisioned ?? [],
                    physicalRoot: "hpm:\(port.controller)",
                    // 纯 PD 时 link 也可能报告 port-location，但那是控制器侧
                    // 位置描述，不是 USB 设备 location；只有 USB 数据证据才采信。
                    usbLocation: evidence ? Self.normalizedLocation(link?.portLocation) : nil,
                    hasUSBDataEvidence: evidence)
            })
        }
    }

    private static func hasUSBDataEvidence(link: HostPortLink?) -> Bool {
        guard let link else { return false }
        let values = (link.transportsActiveState.values ?? [])
            + (link.transportsProvisionedState.values ?? [])
        return values.contains {
            let lowered = $0.lowercased()
            return lowered.contains("usb2") || lowered.contains("usb3")
                || lowered.contains("superspeed") || lowered.contains("thunderbolt")
                || lowered.contains("usb4")
        }
    }

    static func normalizedLocation(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
            .uppercased()
        return value.isEmpty ? nil : value
    }
}

/// Acceptance-only source. A button in the wizard toggles a port's
/// connection state; this is never used by the live send path.
@MainActor
final class SimulatedCalibrationObservationSource: ObservableObject, CalibrationObservationSource {
    @Published private(set) var connected: Set<String>
    let ports: [CalibrationPortObservation]

    init(ports: [CalibrationPortObservation], connected: Set<String> = []) {
        self.ports = ports
        self.connected = connected
    }

    var isSimulated: Bool { true }

    func snapshot() async -> CalibrationObservationRead {
        .success(ports.map { port in
            CalibrationPortObservation(
                id: port.id,
                controller: port.controller,
                portNumber: port.portNumber,
                rid: port.rid,
                connected: connected.contains(port.id),
                transports: port.transports,
                physicalRoot: port.physicalRoot,
                usbLocation: port.usbLocation,
                hasUSBDataEvidence: port.hasUSBDataEvidence)
        })
    }

    func setConnected(_ id: String, _ value: Bool) {
        if value { connected.insert(id) } else { connected.remove(id) }
    }
}

/// 可注入「读失败」的测试源：用来证明读失败 ≠ 空集合。
@MainActor
final class FailingCalibrationObservationSource: ObservableObject, CalibrationObservationSource {
    @Published var failureReason: String?
    @Published var ports: [CalibrationPortObservation]
    @Published var connected: Set<String>

    init(ports: [CalibrationPortObservation] = [],
         connected: Set<String> = [],
         failureReason: String? = "read failed") {
        self.ports = ports
        self.connected = connected
        self.failureReason = failureReason
    }

    var isSimulated: Bool { true }

    func snapshot() async -> CalibrationObservationRead {
        if let failureReason { return .failed(failureReason) }
        return .success(ports.map { port in
            CalibrationPortObservation(
                id: port.id,
                controller: port.controller,
                portNumber: port.portNumber,
                rid: port.rid,
                connected: connected.contains(port.id),
                transports: port.transports,
                physicalRoot: port.physicalRoot,
                usbLocation: port.usbLocation,
                hasUSBDataEvidence: port.hasUSBDataEvidence)
        })
    }
}

// MARK: - 形态模板（A2-4 第 1 步）

/// 两步校准的第 1 步：选择形态模板。
///
/// 合同要求的 5 套正式模板族群（各自含变体）：
/// 1. MacBook 左右；
/// 2. Mac mini 仅背面 / 前 + 后；
/// 3. Mac Studio 前 + 后；
/// 4. iMac 背面单侧（含「面对屏幕 / 面对背面」坐标镜像）；
/// 5. Mac Pro 塔式顶 + 后 / 机架前 + 后。
/// 另有「自定义」。槽位数按**实测对外口数**动态生成。
enum CalibrationFormTemplate: String, CaseIterable, Identifiable {
    case macBookLeftRight
    case macMiniRearOnly
    case macMiniFrontRear
    case macStudioFrontRear
    case iMacRearSingle
    case macProTowerTopRear
    case macProRackFrontRear
    case custom

    var id: String { rawValue }

    /// 5 套正式模板族群（用于界面分组/自检）。
    static let formalFamilies: [String] = [
        "MacBook 左右",
        "Mac mini 仅背面 / 前+后",
        "Mac Studio 前+后",
        "iMac 背面单侧（含坐标镜像）",
        "Mac Pro 塔式顶+后 / 机架前+后",
    ]

    /// 除「自定义」外的全部正式模板变体。
    static var formalTemplates: [CalibrationFormTemplate] {
        allCases.filter { $0 != .custom }
    }

    var familyIndex: Int? {
        switch self {
        case .macBookLeftRight: return 1
        case .macMiniRearOnly, .macMiniFrontRear: return 2
        case .macStudioFrontRear: return 3
        case .iMacRearSingle: return 4
        case .macProTowerTopRear, .macProRackFrontRear: return 5
        case .custom: return nil
        }
    }

    var displayName: String {
        switch self {
        case .macBookLeftRight: return "MacBook · 左右两侧"
        case .macMiniRearOnly: return "Mac mini · 仅背面"
        case .macMiniFrontRear: return "Mac mini · 前 + 后"
        case .macStudioFrontRear: return "Mac Studio · 前 + 后"
        case .iMacRearSingle: return "iMac · 背面单侧（坐标镜像）"
        case .macProTowerTopRear: return "Mac Pro 塔式 · 顶部 + 背面"
        case .macProRackFrontRear: return "Mac Pro 机架 · 正面 + 背面"
        case .custom: return "自定义"
        }
    }

    /// 槽位数按实测对外口数动态生成。`externalPortCount` 为 0 时返回空数组
    ///（界面显示「先测量对外口数」），绝不凭模板猜数量。
    func slots(externalPortCount count: Int) -> [CalibrationSlotDraft] {
        let total = max(0, count)
        guard total > 0 else { return [] }
        switch self {
        case .macBookLeftRight:
            let left = (total + 1) / 2
            let right = total - left
            var slots: [CalibrationSlotDraft] = []
            for index in 0..<left {
                slots.append(CalibrationSlotDraft(
                    id: "left\(index + 1)", face: "LEFT",
                    label: "左侧接口 \(index + 1)", zone: .left, order: index))
            }
            for index in 0..<right {
                slots.append(CalibrationSlotDraft(
                    id: "right\(index + 1)", face: "RIGHT",
                    label: "右侧接口 \(index + 1)", zone: .right, order: left + index))
            }
            return slots
        case .macMiniRearOnly:
            return (0..<total).map { index in
                CalibrationSlotDraft(
                    id: "R\(index + 1)", face: "REAR",
                    label: "背面接口 \(index + 1)", zone: .back, order: index)
            }
        case .macMiniFrontRear:
            // Mac mini M4：3 个背面 + 2 个正面。超过 3 个的对外口计入正面。
            let front = total > 3 ? min(2, total - 3) : 0
            let rear = total - front
            var slots: [CalibrationSlotDraft] = (0..<rear).map { index in
                CalibrationSlotDraft(
                    id: "R\(index + 1)", face: "REAR",
                    label: "背面接口 \(index + 1)", zone: .back, order: index)
            }
            for index in 0..<front {
                slots.append(CalibrationSlotDraft(
                    id: "F\(index + 1)", face: "FRONT",
                    label: "正面接口 \(index + 1)", zone: .front, order: rear + index))
            }
            return slots
        case .macStudioFrontRear:
            let front = min(2, total)
            let rear = total - front
            var slots: [CalibrationSlotDraft] = (0..<front).map { index in
                CalibrationSlotDraft(
                    id: "F\(index + 1)", face: "FRONT",
                    label: "正面接口 \(index + 1)", zone: .front, order: index)
            }
            for index in 0..<rear {
                slots.append(CalibrationSlotDraft(
                    id: "R\(index + 1)", face: "REAR",
                    label: "背面接口 \(index + 1)", zone: .back, order: front + index))
            }
            return slots
        case .iMacRearSingle:
            // 背面单侧：物理顺序按「面对背面」从左到右；面对屏幕时坐标镜像。
            return (0..<total).map { index in
                CalibrationSlotDraft(
                    id: "B\(index + 1)", face: "REAR",
                    label: "背面接口 \(index + 1)",
                    zone: .back, order: index,
                    coordinateNote: "面对屏幕左 = 面对背面右（坐标镜像）；当前序号按面对背面从左到右")
            }
        case .macProTowerTopRear:
            let top = min(2, total)
            let rear = total - top
            var slots: [CalibrationSlotDraft] = (0..<top).map { index in
                CalibrationSlotDraft(
                    id: "T\(index + 1)", face: "TOP",
                    label: "顶部接口 \(index + 1)", zone: .top, order: index)
            }
            for index in 0..<rear {
                slots.append(CalibrationSlotDraft(
                    id: "R\(index + 1)", face: "REAR",
                    label: "背面接口 \(index + 1)", zone: .back, order: top + index))
            }
            return slots
        case .macProRackFrontRear:
            let front = min(2, total)
            let rear = total - front
            var slots: [CalibrationSlotDraft] = (0..<front).map { index in
                CalibrationSlotDraft(
                    id: "F\(index + 1)", face: "FRONT",
                    label: "正面接口 \(index + 1)", zone: .front, order: index)
            }
            for index in 0..<rear {
                slots.append(CalibrationSlotDraft(
                    id: "R\(index + 1)", face: "REAR",
                    label: "背面接口 \(index + 1)", zone: .back, order: front + index))
            }
            return slots
        case .custom:
            return []
        }
    }
}

// MARK: - 槽位草稿

/// Editable layout row. `portNumber` / `rid` / `controller` are filled by the
/// per-slot calibration, not guessed from the host calibration library.
struct CalibrationSlotDraft: Identifiable, Hashable {
    var id: String
    var face: String
    var label: String
    var portNumber: Int?
    var rid: Int?
    var controller: String?
    var binding: String?
    /// R11.32A A2-2：分区与顺序（由形态模板生成，可在编辑器里改 face 后重算）。
    var zone: PortZone? = nil
    var order: Int? = nil
    /// 坐标/镜像说明（iMac「面对屏幕 / 面对背面」等）。
    var coordinateNote: String? = nil

    init(id: String = "custom_\(UUID().uuidString.prefix(8))",
         face: String = "LEFT",
         label: String = "",
         portNumber: Int? = nil,
         rid: Int? = nil,
         controller: String? = nil,
         binding: String? = nil,
         zone: PortZone? = nil,
         order: Int? = nil,
         coordinateNote: String? = nil) {
        self.id = id
        self.face = face
        self.label = label
        self.portNumber = portNumber
        self.rid = rid
        self.controller = controller
        self.binding = binding
        self.zone = zone
        self.order = order
        self.coordinateNote = coordinateNote
    }

    static func from(_ layout: BuiltInLayout?) -> [CalibrationSlotDraft] {
        guard let layout else { return [] }
        return layout.slots.enumerated().map { index, slot in
            CalibrationSlotDraft(
                id: slot.slot,
                face: slot.face,
                label: slot.physicalName ?? slot.displayLabel,
                portNumber: slot.portNumber,
                rid: slot.rid,
                controller: slot.binding.split(separator: "|").dropFirst().first.map(String.init),
                binding: slot.binding,
                zone: PortZone.from(side: slot.faceText),
                order: index)
        }
    }

    var faceText: String {
        switch face {
        case "LEFT": return "左侧"
        case "RIGHT": return "右侧"
        case "FRONT": return "正面"
        case "REAR": return "背面"
        case "TOP": return "顶部"
        default: return face
        }
    }

    var resolvedZone: PortZone { zone ?? PortZone.from(side: faceText) }

    var displayName: String {
        label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "\(faceText)槽位" : label
    }

    func toBuiltInSlot(hostModel: String) -> BuiltInSlot {
        let bindingText: String
        if let controller, let portNumber, let rid {
            bindingText = "\(hostModel)|\(controller)|\(portNumber)|\(rid)"
        } else {
            bindingText = self.binding ?? ""
        }
        return BuiltInSlot(slot: id,
                           face: face,
                           portNumber: portNumber,
                           rid: rid,
                           binding: bindingText,
                           physicalName: label.isEmpty ? nil : label)
    }
}

// MARK: - 会话

/// Slot-by-slot in-App calibration. The state machine is UI-independent;
/// it only compares read-only connection snapshots and records a user
/// association. A unique change is not physical proof and is never a send
/// authorization.
@MainActor
final class InAppCalibrationSession: ObservableObject {
    enum Step: Equatable {
        case idle
        case waitingForInsert
        case waitingForRemoval
        case readyToConfirm
        case complete
    }

    /// 第 2 步 10 秒窗口的结论（只影响文案与是否继续等待）。
    enum WindowOutcome: Equatable {
        case idle
        case listening
        case candidateFound
        case pending(reason: String)
        case readFailed(reason: String)
        case timedOut
        case cancelled
    }

    @Published private(set) var step: Step = .idle
    @Published private(set) var currentIndex = 0
    @Published private(set) var associations: [String: CalibrationPortObservation] = [:]
    @Published private(set) var skipped: Set<String> = []
    @Published private(set) var baseline: Set<String> = []
    @Published private(set) var candidate: CalibrationPortObservation?
    @Published var statusMessage = ""
    @Published private(set) var lastReadSucceeded = true
    @Published private(set) var lastReadFailureReason: String?
    @Published private(set) var windowOutcome: WindowOutcome = .idle
    @Published private(set) var listeningRemainingSeconds: TimeInterval = 0
    /// 同一次插线只记一次：当前正在处理的那一次插线的端口 ID。
    @Published private(set) var activeInsertionID: String?
    /// 同一次插线被重复事件唤醒的次数（只用于自检，不重复记录映射）。
    @Published private(set) var duplicateInsertionWakeCount = 0
    /// 最近一次唤醒重采样的宿主事件（CC / USB），仅供界面与自检。
    @Published private(set) var lastHostEvent: CalibrationHostEvent?
    /// 事件唤醒重采样的次数（只读自检；同一次插线不会因此重复记录映射）。
    @Published private(set) var hostEventWakeCount = 0
    /// 纯 PD（仅 CC）确认过物理连接、但缺少 USB 数据证据的槽位：
    /// 绝不生成 USB location / RID，保存后保持部分布局（琥珀灯）。
    @Published private(set) var purePDOnlySlotIDs: Set<String> = []

    let slots: [CalibrationSlotDraft]
    let source: CalibrationObservationSource
    let form: CalibrationFormTemplate?

    /// 每次插线的监听窗口（生产 10 秒；单测注入 0.1–0.2 秒）。
    var listeningWindowSeconds: TimeInterval = 10
    /// 窗口内轮询间隔（事件唤醒在此基础上最快生效）。
    var pollIntervalSeconds: TimeInterval = 0.1
    /// 注入时钟（单测可控制「超时」判定，不真实等待 10 秒）。
    var nowProvider: () -> Date = Date.init
    /// 注入睡眠（单测可立即返回，避免真实等待）。
    var sleeper: (TimeInterval) async -> Void = { seconds in
        guard seconds > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private var listeningTask: Task<Void, Never>?
    private var pendingHostEvent = false
    /// R11.32A2（Fix 7.3）：监听窗口代次，杜绝旧窗口在 await 返回后写状态。
    private var listeningGeneration: UInt64 = 0

    init(slots: [CalibrationSlotDraft],
         source: CalibrationObservationSource,
         form: CalibrationFormTemplate? = nil) {
        self.slots = slots
        self.source = source
        self.form = form
    }

    deinit {
        listeningTask?.cancel()
    }

    var currentSlot: CalibrationSlotDraft? {
        guard currentIndex < slots.count else { return nil }
        return slots[currentIndex]
    }

    var isComplete: Bool { currentIndex >= slots.count }

    var progressText: String {
        "\(min(currentIndex, slots.count)) / \(slots.count)"
    }

    /// 精确校准必须：全部槽位完成、无跳过、无「仅 PD 物理连接」的待核对槽位。
    var canSaveExact: Bool {
        !slots.isEmpty && isComplete && skipped.isEmpty
            && associations.count == slots.count
            && purePDOnlySlotIDs.isEmpty
    }

    var isListening: Bool { listeningTask != nil }

    // MARK: 基线

    func startSlot() async {
        guard currentSlot != nil else {
            step = .complete
            return
        }
        let read = await source.snapshot()
        switch read {
        case .failed(let reason):
            // 读失败 ≠ 空集合：绝不把空基线当成「当前一个都没插」。
            baseline = []
            lastReadSucceeded = false
            lastReadFailureReason = reason
            candidate = nil
            activeInsertionID = nil
            step = .idle
            windowOutcome = .readFailed(reason: reason)
            statusMessage = "主机端口读取失败（\(reason)）：读取失败不等于空集合，未采基线。请重试。"
        case .success(let observations):
            lastReadSucceeded = true
            lastReadFailureReason = nil
            baseline = Set(observations.filter(\.connected).map(\.id))
            candidate = nil
            activeInsertionID = nil
            step = .waitingForInsert
            windowOutcome = .idle
            statusMessage = "已采基线：\(baseline.count) 个端口当前有连接。请将探针插入「\(currentSlot?.displayName ?? "当前槽位")」。"
        }
    }

    // MARK: 单次采样（旧按钮路径 & 窗口内复用同一判定）

    func detectChange() async {
        guard step == .waitingForInsert, let slot = currentSlot else { return }
        _ = slot
        let read = await source.snapshot()
        let outcome = evaluateInsertion(read)
        applyInsertionOutcome(outcome)
    }

    /// 唯一变化判定（纯函数，供窗口复用与单测直接覆盖）：
    /// - 读失败 → `.readFailed`（绝不当作空集合）；
    /// - 同时出现移除 → `.pending`（重新插拔/未拔出，保持待确认）；
    /// - 新增 > 1 或同号跨根 → `.pending`；
    /// - 唯一新增 → `.candidate`。
    func evaluateInsertion(_ read: CalibrationObservationRead) -> InsertionOutcome {
        switch read {
        case .failed(let reason):
            return .readFailed(reason: reason)
        case .success(let observations):
            let connected = Set(observations.filter(\.connected).map(\.id))
            let added = connected.subtracting(baseline)
            let removed = baseline.subtracting(connected)
            if !removed.isEmpty {
                return .pending(reason: "检测到 \(removed.count) 个端口同时移除/重新插拔，无法唯一确定；请拔出探针后重新采基线再试。")
            }
            if added.isEmpty {
                return .noChange
            }
            if added.count > 1 {
                let samePortNumber = Dictionary(
                    grouping: observations.filter { added.contains($0.id) },
                    by: \.portNumber)
                    .filter { $0.value.count > 1 }
                if !samePortNumber.isEmpty {
                    return .pending(reason: "检测到同端口号跨控制器/物理根同时变化（\(samePortNumber.keys.sorted())），无法唯一确定；请只插一个探针后重试。")
                }
                return .pending(reason: "检测到多个端口变化（\(added.count) 个），无法唯一确定；请只插入一个探针后重试。")
            }
            guard let id = added.first,
                  let observation = observations.first(where: { $0.id == id }) else {
                return .pending(reason: "检测到变化，但读不到对应端口；请重试。")
            }
            // 同号跨根：该 PortNumber 已在其它 controller/物理根下确认过，
            // 视为同一个号的不同根，保持待确认，绝不静默覆盖已有映射。
            if let confirmedSameNumber = associations.values.first(where: {
                $0.portNumber == observation.portNumber
                    && $0.resolvedPhysicalRoot != observation.resolvedPhysicalRoot
            }) {
                return .pending(reason: "端口号 \(observation.portNumber) 已在另一物理根（\(confirmedSameNumber.resolvedPhysicalRoot)）确认过；跨根同号保持待确认，请核对后再映射。")
            }
            if activeInsertionID == observation.id {
                return .duplicateInsertion(observation)
            }
            return .candidate(observation)
        }
    }

    enum InsertionOutcome: Equatable {
        case noChange
        case readFailed(reason: String)
        case pending(reason: String)
        case candidate(CalibrationPortObservation)
        case duplicateInsertion(CalibrationPortObservation)
    }

    private func applyInsertionOutcome(_ outcome: InsertionOutcome) {
        switch outcome {
        case .noChange:
            lastReadSucceeded = true
            lastReadFailureReason = nil
            windowOutcome = .pending(reason: "未检测到唯一变化")
            statusMessage = "未检测到唯一变化（0 个）。请确认探针已插入目标槽位，再重试。"
        case .readFailed(let reason):
            lastReadSucceeded = false
            lastReadFailureReason = reason
            windowOutcome = .readFailed(reason: reason)
            // 保持当前步骤不变：读失败既不算「没插」，也不算「已插入」。
            statusMessage = "主机端口读取失败（\(reason)）：读取失败不等于空集合，保持待确认。"
        case .pending(let reason):
            lastReadSucceeded = true
            lastReadFailureReason = nil
            windowOutcome = .pending(reason: reason)
            statusMessage = reason
        case .candidate(let observation):
            lastReadSucceeded = true
            lastReadFailureReason = nil
            candidate = observation
            activeInsertionID = observation.id
            step = .waitingForRemoval
            windowOutcome = .candidateFound
            let purePDNote = observation.isPurePDConnection
                ? "（纯 PD/CC：只能确认物理连接，不会生成 USB location 或 RID）" : ""
            statusMessage = "检测到唯一变化：\(observation.label)\(purePDNote)。请移除探针。"
        case .duplicateInsertion(let observation):
            duplicateInsertionWakeCount += 1
            windowOutcome = .candidateFound
            statusMessage = "同一次插线已记录（\(observation.label)）；请移除探针后再确认。"
        }
    }

    // MARK: 10 秒监听窗口（第 2 步）

    /// 采基线并开始一次监听窗口；窗口结束仍未得到唯一变化时保持待确认。
    func beginListeningForCurrentSlot() async {
        await startSlot()
        guard step == .waitingForInsert else { return }
        await runListeningWindow()
    }

    func runListeningWindow() async {
        listeningTask?.cancel()
        listeningGeneration &+= 1
        let generation = listeningGeneration
        guard step == .waitingForInsert || step == .waitingForRemoval else { return }
        let windowStart = nowProvider()
        let deadline = windowStart.addingTimeInterval(listeningWindowSeconds)
        pendingHostEvent = false
        windowOutcome = .listening
        listeningTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                guard self.listeningGeneration == generation else { return }
                if self.step == .waitingForRemoval { return }
                if self.step != .waitingForInsert { return }
                let read = await self.source.snapshot()
                // R11.32A2（Fix 7.3）：await 返回后旧代次不得写状态。
                guard self.listeningGeneration == generation,
                      !Task.isCancelled else { return }
                self.applyInsertionOutcome(self.evaluateInsertion(read))
                if self.step == .waitingForRemoval {
                    self.windowOutcome = .candidateFound
                    return
                }
                if self.pendingHostEvent {
                    // CC / USB 事件已到达：跳过本 tick 的睡眠，立即重采样。
                    self.pendingHostEvent = false
                    continue
                }
                let remaining = deadline.timeIntervalSince(self.nowProvider())
                self.listeningRemainingSeconds = max(0, remaining)
                if remaining <= 0 {
                    self.windowOutcome = .timedOut
                    self.statusMessage = "监听窗口结束（\(Int(self.listeningWindowSeconds)) 秒）：未完成唯一配对，保持待确认。可重试或跳过此槽位。"
                    return
                }
                let tick = min(max(self.pollIntervalSeconds, 0.01), remaining)
                await self.sleeper(tick)
            }
        }
        await listeningTask?.value
        if listeningGeneration == generation {
            listeningTask = nil
            listeningRemainingSeconds = 0
        }
    }

    /// CC 或 USB 事件均可唤醒重采样：立即在窗口内补一次只读采样
    ///（同一插线只记录一次候选，重复唤醒不会产生第二份映射）。
    func notifyHostEvent(_ event: CalibrationHostEvent) {
        guard listeningTask != nil else { return }
        pendingHostEvent = true
        lastHostEvent = event
        hostEventWakeCount += 1
        let generation = listeningGeneration
        Task { @MainActor [weak self] in
            guard let self, self.listeningTask != nil,
                  self.listeningGeneration == generation,
                  self.step == .waitingForInsert else { return }
            let read = await self.source.snapshot()
            guard self.listeningTask != nil,
                  self.listeningGeneration == generation,
                  self.step == .waitingForInsert else { return }
            self.applyInsertionOutcome(self.evaluateInsertion(read))
        }
    }

    enum CalibrationHostEvent: String, Equatable {
        case ccConnection
        case usbDevice
    }

    func cancelListening() {
        listeningGeneration &+= 1
        listeningTask?.cancel()
        listeningTask = nil
        listeningRemainingSeconds = 0
        if windowOutcome == .listening { windowOutcome = .cancelled }
    }

    // MARK: 移除与确认

    func confirmRemoved() async {
        guard step == .waitingForRemoval, let candidate else { return }
        let read = await source.snapshot()
        switch read {
        case .failed(let reason):
            // 读失败不能当作「已拔出」，保持等待移除。
            lastReadSucceeded = false
            lastReadFailureReason = reason
            windowOutcome = .readFailed(reason: reason)
            statusMessage = "主机端口读取失败（\(reason)）：读取失败不等于已拔出，保持待确认。"
        case .success(let observations):
            lastReadSucceeded = true
            lastReadFailureReason = nil
            if observations.contains(where: { $0.id == candidate.id && $0.connected }) {
                statusMessage = "仍检测到「\(candidate.label)」有连接；请先移除探针，再确认。"
                return
            }
            step = .readyToConfirm
            windowOutcome = .idle
            statusMessage = "已确认探针移除。确认后将把「\(currentSlot?.displayName ?? "当前槽位")」映射到 \(candidate.label)。"
        }
    }

    func confirmMapping() async {
        guard step == .readyToConfirm, let slot = currentSlot, let candidate else { return }
        associations[slot.id] = candidate
        if candidate.isPurePDConnection {
            // 纯 PD：只确认物理连接；不生成 USB location / RID（记录本身
            // 由 makeLayout 按「无 RID」落盘，保存后为部分布局）。
            purePDOnlySlotIDs.insert(slot.id)
        }
        await advance()
    }

    func skipSlot() async {
        guard let slot = currentSlot else { return }
        skipped.insert(slot.id)
        await advance()
    }

    private func advance() async {
        cancelListening()
        currentIndex += 1
        candidate = nil
        activeInsertionID = nil
        windowOutcome = .idle
        if currentIndex >= slots.count {
            step = .complete
            if skipped.isEmpty && purePDOnlySlotIDs.isEmpty {
                statusMessage = "全部槽位已完成。可以保存并立即应用。"
            } else {
                var parts: [String] = []
                if !skipped.isEmpty { parts.append("跳过 \(skipped.count) 个槽位") }
                if !purePDOnlySlotIDs.isEmpty {
                    parts.append("\(purePDOnlySlotIDs.count) 个槽位仅有 PD 物理连接、待 USB 核实")
                }
                statusMessage = "已" + parts.joined(separator: "；")
                    + "；保存后不会标记本机型精确校准（保持待核对）。"
            }
            return
        }
        await startSlot()
    }

    // MARK: 落盘布局

    func makeLayout(hostModel: String, displayName: String) -> BuiltInLayout {
        let builtSlots = slots.map { slot -> BuiltInSlot in
            guard let observation = associations[slot.id] else {
                return slot.toBuiltInSlot(hostModel: hostModel)
            }
            if observation.isPurePDConnection {
                // A2-4：纯 PD 仅可确认物理连接。绝不生成 USB location 或 RID：
                // 只保留 controller / PortNumber 作为「物理连接已确认」的证据。
                return BuiltInSlot(
                    slot: slot.id,
                    face: slot.face,
                    portNumber: observation.portNumber,
                    rid: nil,
                    binding: "",
                    physicalName: slot.label.isEmpty ? nil : slot.label)
            }
            var copy = slot
            copy.controller = observation.controller
            copy.portNumber = observation.portNumber
            copy.rid = observation.rid
            copy.binding = "\(hostModel)|\(observation.controller)|\(observation.portNumber)|\(observation.rid)"
            return copy.toBuiltInSlot(hostModel: hostModel)
        }
        var skippedNames = slots.filter { skipped.contains($0.id) }.map(\.displayName)
        skippedNames += slots.filter { purePDOnlySlotIDs.contains($0.id) }.map(\.displayName)
        let partial = !skipped.isEmpty || associations.count != slots.count
            || !purePDOnlySlotIDs.isEmpty
        return BuiltInLayout(
            displayName: displayName,
            sourceFile: "",
            slots: builtSlots,
            partial: partial,
            skippedSlots: skippedNames,
            generatedAt: ISO8601DateFormatter().string(from: Date()))
    }
}
