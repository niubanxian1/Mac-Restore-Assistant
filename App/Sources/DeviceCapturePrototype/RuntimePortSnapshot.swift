import Foundation
import Dispatch

// R11.32A — Wave 0 共享运行期端口契约（主智能体单写，Wave 1 两 Track 只读消费）。
//
// 设计约束（合同 Wave 0）：
// 1. 本文件只依赖 Foundation / Dispatch，**绝不**依赖校准文件、`Models.swift` 或
//    任何持久化 Schema，避免 Track A1 ↔ Track A2 反向依赖与循环耦合。
// 2. 本文件只描述「运行期观察事实」，不参与任何控制解析、目标绑定或危险动作门禁；
//    控制门禁仍在控制入口（`Models.swift` 启用/门禁检查）执行。
// 3. 全部时间为**单调时钟纳秒**（`MonotonicClock.nowNanoseconds()`）。`Date` /
//    `wallTime` 只允许用于展示或日志，**严禁**与 uptime 混用比较——两者不同源、
//    会随系统时钟调整跳变，混比会造成「先开始后返回」被误判为更旧/更新。

// MARK: - Monotonic clock

/// 单调时钟（自本次开机起算，不受墙钟调整影响）。
enum MonotonicClock {
    /// 当前单调时钟纳秒。与 `ProcessInfo.processInfo.systemUptime` 同源语义，
    /// 但直接以纳秒返回，避免浮点换算与精度丢失。
    static func nowNanoseconds() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }
}

// MARK: - Sample interval

/// 一次采样批次的单调时钟闭区间。`startNs` 为采样开始、`endNs` 为采样证据
/// 落定的时刻。两个区间是否可以比较先后，取决于它们是否来自同一次观察批次。
struct MonotonicSampleInterval: Hashable, Sendable, Comparable {
    let startNs: UInt64
    let endNs: UInt64
    /// 采样批次号（同一轮设备/端口读取的所有采样共享同一次批次号）。
    let batchID: UInt64

    init(startNs: UInt64, endNs: UInt64, batchID: UInt64) {
        self.startNs = startNs
        // 防御性规范化：结束时间早于开始时间只可能来自测量缺陷，
        // 必须收敛为「零长度区间」，绝不让区间参与倒序比较。
        self.endNs = max(startNs, endNs)
        self.batchID = batchID
    }

    /// 以「现在」为结束时刻，闭合开始于 `startNs` 的区间。
    init(startNs: UInt64, batchID: UInt64, endingNow nowNs: UInt64 = MonotonicClock.nowNanoseconds()) {
        self.init(startNs: startNs, endNs: nowNs, batchID: batchID)
    }

    var durationNanoseconds: UInt64 { endNs - startNs }
    var durationSeconds: TimeInterval { TimeInterval(durationNanoseconds) / 1_000_000_000 }
    var isZeroLength: Bool { endNs == startNs }

    /// 闭区间重叠判定（共享端点也算重叠：采样边界本身就是不确定证据）。
    func overlaps(_ other: MonotonicSampleInterval) -> Bool {
        startNs <= other.endNs && other.startNs <= endNs
    }

    /// 本区间是否完全早于另一区间（严格不重叠）。
    func isStrictlyBefore(_ other: MonotonicSampleInterval) -> Bool {
        endNs < other.startNs
    }

    /// 本区间是否完全晚于另一区间（严格不重叠）。
    func isStrictlyAfter(_ other: MonotonicSampleInterval) -> Bool {
        startNs > other.endNs
    }

    /// 两个区间的关系是否可排序。重叠、共享端点或同批次内的交错采样
    /// 一律视为「不可排序」，调用方必须走 `insufficientEvidence` 分支，
    /// 不得凭返回时间上下其手。
    func isOrdered(with other: MonotonicSampleInterval) -> Bool {
        isStrictlyBefore(other) || isStrictlyAfter(other)
    }

    static func < (lhs: MonotonicSampleInterval, rhs: MonotonicSampleInterval) -> Bool {
        if lhs.startNs != rhs.startNs { return lhs.startNs < rhs.startNs }
        if lhs.endNs != rhs.endNs { return lhs.endNs < rhs.endNs }
        return lhs.batchID < rhs.batchID
    }
}

// MARK: - Host port link state

/// 宿主端口链路的三态结论。
///
/// 合同要求：USB 与 HPM 采样重叠/逆序返回时**绝不凭返回时间清卡**，
/// 只有「可归属的移除事件」或「后续完整 USB 快照」才能解冲突。
/// 因此判定不了「确实断开」时必须是 `.insufficientEvidence`，而不是 `.disconnected`。
enum HostPortLinkState: String, Hashable, Sendable, CaseIterable {
    /// 连接代际内已确认连接（HPM 或 USB 任一侧给出可归属的肯定证据）。
    case connected
    /// 明确断开：必须来自可归属的移除事件或一次完整、无重叠的采样。
    case explicitlyDisconnected
    /// 证据不足/重叠/不可排序/读取失败：既不能确认已连接，也不能清卡。
    case insufficientEvidence

    /// 是否只允许把通道灯降级为「未知」，不得改变设备保留卡与任务状态。
    var downgradesOnlyPresentation: Bool { self == .insufficientEvidence }

    /// 是否构成「确定断开」的证据（可清卡）。
    var isExplicitDisconnect: Bool { self == .explicitlyDisconnected }
}

// MARK: - Runtime port identity

/// 运行期端口标识：物理根 + 控制器 + 端口槽位。
///
/// - 不含校准文件里的任何字段，也不含用户标签；只用于在同一「连接代际」内
///   判断两次观察是否指向同一个物理口。
/// - `controller` 是 IORegistry `id 0x...`，**每次开机会重新分配**，
///   因此本类型只可用于本次启动的关联，绝不持久化。
/// - `physicalRoot` 由调用方按 IORegistry 祖先链推导的稳定根标识（例如
///   `arm-io/usb-drd0` 一类），同一物理根下的同号端口才允许互相比较。
///   未知时使用 `unknownPhysicalRoot`，此时只允许做保守的「同控制器 + 同端口」
///   关联，不得跨控制器合并。
struct RuntimePortIdentity: Hashable, Sendable {
    /// IORegistry 稳定物理根标识（运行期推导，非持久化指纹）。
    var physicalRoot: String
    /// 控制器 IORegistry ID（十六进制字符串，本次开机有效）。
    var controller: String
    /// 端口槽位号（`PortNumber`）。
    var portNumber: Int
    /// `RID`；缺失即未知，绝不填 0 冒充已知。
    var rid: Int?

    static let unknownPhysicalRoot = "unknown-root"
    /// 物理根未知时也必须能构造身份；此值不会与真实根字符串相等。
    static func unknownRootFingerprint(forController controller: String) -> String {
        controller.isEmpty ? unknownPhysicalRoot : "\(unknownPhysicalRoot):\(controller)"
    }

    init(physicalRoot: String, controller: String, portNumber: Int, rid: Int? = nil) {
        let trimmedRoot = physicalRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        self.physicalRoot = trimmedRoot.isEmpty ? Self.unknownPhysicalRoot : trimmedRoot
        self.controller = controller.trimmingCharacters(in: .whitespacesAndNewlines)
        self.portNumber = portNumber
        self.rid = rid
    }

    /// 物理根未知时的保守构造：只允许同控制器 + 同端口互相比较。
    init(controller: String, portNumber: Int, rid: Int? = nil) {
        self.init(
            physicalRoot: RuntimePortIdentity.unknownRootFingerprint(forController: controller),
            controller: controller,
            portNumber: portNumber,
            rid: rid)
    }

    /// 运行期唯一键：物理根 + 控制器 + 端口槽位（RID 不参与唯一性，
    /// 因为同一口的 RID 可能在模式切换时变化）。
    var key: String {
        "\(physicalRoot)|\(controller.lowercased())|\(portNumber)"
    }

    /// 是否是同一物理根（只有同根才允许跨控制器比较）。
    func sharesPhysicalRoot(with other: RuntimePortIdentity) -> Bool {
        physicalRoot == other.physicalRoot
            && physicalRoot != Self.unknownPhysicalRoot
            && !physicalRoot.hasPrefix("\(Self.unknownPhysicalRoot):")
    }

    /// 同一物理根 + 同一端口槽位（可能是不同 controller 的同号口）。
    func isSamePhysicalSlot(as other: RuntimePortIdentity) -> Bool {
        sharesPhysicalRoot(with: other) && portNumber == other.portNumber
    }
}

// MARK: - Channel display state

/// 单路通道的展示三态。合同定义：活跃 / 已读未活跃 / 未知。
///
/// 「未知」不等于「未活跃」：前者是没读到/不可归属，后者是读到了且不活跃。
/// UI 只能用本枚举渲染迷你灯，不得自行从布尔值推断。
enum PortChannelState: String, Hashable, Sendable, CaseIterable {
    case active
    case readInactive
    case unknown

    var isActive: Bool { self == .active }
    var isKnown: Bool { self != .unknown }

    /// 未知优先：任一来源未知且无肯定证据时必须保持未知。
    static func combine(_ states: [PortChannelState]) -> PortChannelState {
        if states.contains(where: { $0 == .active }) { return .active }
        if states.contains(where: { $0 == .unknown }) || states.isEmpty { return .unknown }
        return .readInactive
    }
}

/// 四路通道种类（展示顺序即定义顺序）。
enum PortChannelKind: String, Hashable, Sendable, CaseIterable {
    /// CC 连接检测（只表示「有连接/无连接」，不承诺 CC1/CC2 极性或电气测量）。
    case ccConnectionDetection
    case usb2
    case usb3
    case thunderbolt
}

// MARK: - Slot capability

/// 端口槽位的**硬件能力**，与当前活跃通道分开保存：
/// 空闲或只插 USB2 时不得把槽位能力降级为「不支持 USB3/雷雳」。
struct PortSlotCapability: Hashable, Sendable {
    /// `nil` = 未知（未读到），不等于不支持。
    var supportsUSB2: Bool?
    var supportsUSB3: Bool?
    var supportsThunderbolt: Bool?
    /// 能力来源说明（只用于展示/审计，例如 "TransportsSupported"）。
    var sourceDescription: String?

    init(supportsUSB2: Bool? = nil,
         supportsUSB3: Bool? = nil,
         supportsThunderbolt: Bool? = nil,
         sourceDescription: String? = nil) {
        self.supportsUSB2 = supportsUSB2
        self.supportsUSB3 = supportsUSB3
        self.supportsThunderbolt = supportsThunderbolt
        self.sourceDescription = sourceDescription
    }

    static let unknown = PortSlotCapability()

    var isEntirelyUnknown: Bool {
        supportsUSB2 == nil && supportsUSB3 == nil && supportsThunderbolt == nil
    }

    func supports(_ channel: PortChannelKind) -> Bool? {
        switch channel {
        case .ccConnectionDetection: return nil
        case .usb2: return supportsUSB2
        case .usb3: return supportsUSB3
        case .thunderbolt: return supportsThunderbolt
        }
    }
}

// MARK: - Power delivery attribution

/// PD 供电读数（全部可选：缺数据即未知，绝不补 0 或推算）。
struct PortPowerDeliveryFacts: Hashable, Sendable {
    var voltageMillivolts: Int?
    var maxCurrentMilliamps: Int?
    var maxPowerMilliwatts: Int?
    /// 供电来源描述（例如电源适配器名称）。可能包含用户可见文本。
    var sourceName: String?

    init(voltageMillivolts: Int? = nil,
         maxCurrentMilliamps: Int? = nil,
         maxPowerMilliwatts: Int? = nil,
         sourceName: String? = nil) {
        self.voltageMillivolts = voltageMillivolts
        self.maxCurrentMilliamps = maxCurrentMilliamps
        self.maxPowerMilliwatts = maxPowerMilliwatts
        self.sourceName = sourceName
    }

    /// 是否有任何一项读数（用于「检测到 PD 供电」判定）。
    var hasAnyMeasurement: Bool {
        voltageMillivolts != nil || maxCurrentMilliamps != nil || maxPowerMilliwatts != nil
    }

    /// 读数是完整、可直接展示的（电压 + 电流或功率至少其一）。
    var isDisplayComplete: Bool {
        voltageMillivolts != nil && (maxCurrentMilliamps != nil || maxPowerMilliwatts != nil)
    }
}

/// PD 供电归属结果。唯一性必须绑定「当前物理根 + 端口」：
/// 只按 `PortNumber` 查到一份合同绝不挂到两个同号口中的某一个。
enum PortPowerDeliveryAttribution: Hashable, Sendable {
    /// 已唯一归属到本口。
    case unique(PortPowerDeliveryFacts)
    /// 同号口/同根下出现多份互相矛盾的合同：宁可未知，也不挑一个。
    case conflicting
    /// 已完整读取，本口没有 PD 供电合同。
    case notDetected
    /// 数据缺失/采样不完整/不可归属：展示「数据状态未知」。
    case unknown
    /// 系统级外接电源（不属于任何一个口），只允许放全局提示。
    case systemLevelExternalPower

    var facts: PortPowerDeliveryFacts? {
        if case .unique(let facts) = self { return facts }
        return nil
    }

    var isUnique: Bool { facts != nil }
}

// MARK: - Port channel display snapshot

/// 端口卡消费的**纯展示**快照：四路迷你灯 + 槽位能力 + 独立 PD 归属。
///
/// 合同约束：
/// - 不引入轮询/订阅器；快照由既有采样在同一读取周期内计算。
/// - 四路严格三态，不承诺 CC1/CC2 极性或电气测量。
/// - 槽位能力另存，不因空闲或插 USB2 降级。
/// - PD 归属与本快照一起独立于「无 USB 设备/Hub 提前返回」的计算分支。
struct PortChannelDisplaySnapshot: Hashable, Sendable {
    var identity: RuntimePortIdentity
    var linkState: HostPortLinkState
    var ccConnectionDetection: PortChannelState
    var usb2: PortChannelState
    var usb3: PortChannelState
    var thunderbolt: PortChannelState
    var slotCapability: PortSlotCapability
    var powerDelivery: PortPowerDeliveryAttribution
    /// 本快照取自哪一次采样区间；`nil` 表示来源批次未知（只展示，不用于仲裁）。
    var sampledInterval: MonotonicSampleInterval?

    init(identity: RuntimePortIdentity,
         linkState: HostPortLinkState = .insufficientEvidence,
         ccConnectionDetection: PortChannelState = .unknown,
         usb2: PortChannelState = .unknown,
         usb3: PortChannelState = .unknown,
         thunderbolt: PortChannelState = .unknown,
         slotCapability: PortSlotCapability = .unknown,
         powerDelivery: PortPowerDeliveryAttribution = .unknown,
         sampledInterval: MonotonicSampleInterval? = nil) {
        self.identity = identity
        self.linkState = linkState
        self.ccConnectionDetection = ccConnectionDetection
        self.usb2 = usb2
        self.usb3 = usb3
        self.thunderbolt = thunderbolt
        self.slotCapability = slotCapability
        self.powerDelivery = powerDelivery
        self.sampledInterval = sampledInterval
    }

    /// 证据不足/未采样的端口只能得到全未知快照：不得凭空点亮任何通道。
    static func unknown(identity: RuntimePortIdentity,
                        sampledInterval: MonotonicSampleInterval? = nil) -> PortChannelDisplaySnapshot {
        PortChannelDisplaySnapshot(identity: identity, sampledInterval: sampledInterval)
    }

    subscript(channel: PortChannelKind) -> PortChannelState {
        get {
            switch channel {
            case .ccConnectionDetection: return ccConnectionDetection
            case .usb2: return usb2
            case .usb3: return usb3
            case .thunderbolt: return thunderbolt
            }
        }
        set {
            switch channel {
            case .ccConnectionDetection: ccConnectionDetection = newValue
            case .usb2: usb2 = newValue
            case .usb3: usb3 = newValue
            case .thunderbolt: thunderbolt = newValue
            }
        }
    }

    var channels: [(kind: PortChannelKind, state: PortChannelState)] {
        PortChannelKind.allCases.map { ($0, self[$0]) }
    }

    var hasAnyActiveChannel: Bool {
        PortChannelKind.allCases.contains { self[$0].isActive }
    }

    /// 证据不足时把全部通道降级为未知（保留槽位能力与 PD 独立计算）。
    func downgradedToInsufficientEvidence() -> PortChannelDisplaySnapshot {
        var copy = self
        copy.linkState = .insufficientEvidence
        for channel in PortChannelKind.allCases { copy[channel] = .unknown }
        return copy
    }

    /// 展示用 PD 文案口径（UI 层仍需自行加自己的样式；本方法只决定语义）：
    /// 唯一 → 检测到 PD 供电；有归属但读数不全 → 数据状态未知；冲突/不可归属 → 未知。
    var powerDeliverySummary: String {
        switch powerDelivery {
        case .unique(let facts):
            return facts.isDisplayComplete ? "此口检测到 PD 供电" : "此口检测到 PD 供电（数据状态未知）"
        case .conflicting:
            return "PD 供电归属冲突（数据状态未知）"
        case .notDetected:
            return "此口未检测到 PD 供电"
        case .unknown:
            return "PD 供电（数据状态未知）"
        case .systemLevelExternalPower:
            return "系统级外接电源"
        }
    }
}
