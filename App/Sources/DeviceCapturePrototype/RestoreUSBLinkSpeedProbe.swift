import Combine
import Foundation
import IOKit
import IOKit.ps

// MARK: - R11.32A5（Track 1）实测 USB 协商速率探针与协调器
//
// 设计红线（合同 §二.3 / §二.4）：
// 1. 只用纯 IOKit C-API 读 IORegistry（严禁 `Process` / `ioreg` 子进程）；
// 2. 速率优先读 64 位 `UsbLinkSpeed`（bps），缺失才回退 `Device Speed` 枚举；
//    **绝不**读取/混用 `USBSpeed`（另一个语义完全不同的属性）；
// 3. 拓扑只沿目标设备祖先链（`IORegistryEntryGetParentEntry`）判定，
//    绝不借同级设备名推断「目标经过该 Hub」；
// 4. 身份按 Apple VID + 目标 PID/阶段 + 完整序列号语法 + 唯一非零 ECID 绑定，
//    仅有 locationID 的观察最多算「未确认端口信息」，绝不点灯/写历史/晋级；
// 5. 所有 io_service_t / 迭代器 / parent 在全部退出路径配对 `IOObjectRelease`；
// 6. 复用 `USBHotplugMonitor` 的唯一 IOKit 通知注册，不在本文件再 start 第二套；
// 7. 150ms 尾沿合并 + 全应用单飞；仅活动任务期间存在唯一 5s 兜底定时器；
//    空闲待机 0 定时器 0 查询。

// MARK: - 契约常量

enum USBLinkSpeedContract {
    /// 高速通道阈值：>= 5 Gb/s。
    static let highSpeedThresholdBps: UInt64 = 5_000_000_000

    /// Apple USB VID。
    static let appleVendorID: UInt32 = 0x05AC

    /// RestoreOS 阶段 PID（合同显式要求覆盖）。
    static let restoreOSProductID: UInt32 = 0x12AC

    /// 恢复相关阶段的 Apple PID 集合：DFU / Recovery / RestoreOS。
    ///
    /// 参考 `DeviceObserver`（0x1227 SoC DFU、0x1281 Mac DFU、0x1280/0x1282/
    /// 0x1283 Recovery、0x12ac RestoreOS）。只用于「是否属于恢复阶段」的
    /// 归属判定，绝不据此断言设备已成功。
    static let restoreStageProductIDs: Set<UInt32> = [
        0x1227, 0x1281, 0x1280, 0x1282, 0x1283, 0x12AC,
    ]

    /// 只允许读取的 IORegistry 属性键（显式排除 `USBSpeed`）。
    static let readPropertyKeys: [String] = ["UsbLinkSpeed", "Device Speed"]

    /// 尾沿防抖窗口。
    static let trailingDebounceInterval: TimeInterval = 0.15

    /// 活动任务期间的唯一兜底轮询间隔。
    static let fallbackInterval: TimeInterval = 5.0

    /// 单次查询性能目标（用于文档与测试口径；非硬断言）。
    static let queryBudgetMilliseconds: Double = 1.0
}

// MARK: - 共享展示快照（Track 2/3 消费契约）

/// 只读展示快照。`Equatable` 只比较展示字段（无采样时间戳），
/// 协调器据此判断「是否真的发生变化」才发布。
public struct USBLinkSpeedDisplaySnapshot: Equatable, Sendable {
    public var attemptID: UUID?
    public var canonicalECID: String?
    public var locationID: UInt32?
    public var linkSpeedBps: UInt64?
    /// `"480 Mb/s"` / `"5 Gb/s"` / `"10 Gb/s"` / `"20 Gb/s"`。
    public var speedText: String?
    /// `"直连主机"` / `"经外接 Hub（名称）"` / `nil`（未知）。
    public var topologyText: String?
    /// `nil` 未知；`false` 已测普通速率；`true` 已测高速（>= 5 Gb/s）。
    public var usedHighSpeedChannel: Bool?
    /// `nil` 未知；`false` 未命中实测基准；`true` 命中本机型曾实测高速。
    public var isAvailableHighSpeedModel: Bool?
    /// 如 `"本机型曾实测 10 Gb/s"`。
    public var verifiedModelText: String?
    /// 组合文案（始终非空）。
    public var displayText: String
    /// 高速/普通均为 false；只有真正的异常态才允许 true。
    public var isWarning: Bool

    public init(
        attemptID: UUID? = nil,
        canonicalECID: String? = nil,
        locationID: UInt32? = nil,
        linkSpeedBps: UInt64? = nil,
        speedText: String? = nil,
        topologyText: String? = nil,
        usedHighSpeedChannel: Bool? = nil,
        isAvailableHighSpeedModel: Bool? = nil,
        verifiedModelText: String? = nil,
        displayText: String = "USB 通道未知",
        isWarning: Bool = false
    ) {
        self.attemptID = attemptID
        self.canonicalECID = canonicalECID
        self.locationID = locationID
        self.linkSpeedBps = linkSpeedBps
        self.speedText = speedText
        self.topologyText = topologyText
        self.usedHighSpeedChannel = usedHighSpeedChannel
        self.isAvailableHighSpeedModel = isAvailableHighSpeedModel
        self.verifiedModelText = verifiedModelText
        self.displayText = displayText
        self.isWarning = isWarning
    }
}

/// 双机并行轻提示（绝不拦路）。
public struct USBDualDeviceHint: Equatable, Sendable {
    /// 同根总线轻提示。
    public var sameBusText: String?
    /// 电池供电轻提示。
    public var powerText: String?

    public init(sameBusText: String? = nil, powerText: String? = nil) {
        self.sameBusText = sameBusText
        self.powerText = powerText
    }

    public var isEmpty: Bool { sameBusText == nil && powerText == nil }
}

// MARK: - 历史/深诊落盘三字段（Track 1 与 Track 2/3 共用）

public struct USBLinkHistoryFields: Equatable, Sendable {
    public var usbLinkSpeedText: String?
    public var usbTopologyText: String?
    public var usedHighSpeedChannel: Bool?

    public static let empty = USBLinkHistoryFields(
        usbLinkSpeedText: nil,
        usbTopologyText: nil,
        usedHighSpeedChannel: nil)

    public init(
        usbLinkSpeedText: String? = nil,
        usbTopologyText: String? = nil,
        usedHighSpeedChannel: Bool? = nil
    ) {
        self.usbLinkSpeedText = usbLinkSpeedText
        self.usbTopologyText = usbTopologyText
        self.usedHighSpeedChannel = usedHighSpeedChannel
    }

    public var hasAnyValue: Bool {
        usbLinkSpeedText != nil
            || usbTopologyText != nil
            || usedHighSpeedChannel != nil
    }

    /// 合并：严禁用 nil 覆盖已知值（旧记录回写/RLM 后补共用）。
    public func merged(over existing: USBLinkHistoryFields?) -> USBLinkHistoryFields {
        let base = existing ?? .empty
        return USBLinkHistoryFields(
            usbLinkSpeedText: usbLinkSpeedText ?? base.usbLinkSpeedText,
            usbTopologyText: usbTopologyText ?? base.usbTopologyText,
            usedHighSpeedChannel: usedHighSpeedChannel
                ?? base.usedHighSpeedChannel)
    }

    /// 净化后再落盘（导出/可分享副本使用）。
    public var sanitized: USBLinkHistoryFields {
        USBLinkHistoryFields(
            usbLinkSpeedText: USBLinkPrivacy.sanitizedSpeedText(usbLinkSpeedText),
            usbTopologyText: USBLinkPrivacy.sanitizedTopologyText(
                usbTopologyText),
            usedHighSpeedChannel: usedHighSpeedChannel)
    }
}

// MARK: - 速率与拓扑展示口径

enum USBLinkSpeedFormatter {
    static let unknownDisplayText = "USB 通道未知"
    static let directHostText = "直连主机"

    /// 64 位 `UsbLinkSpeed`（bps）格式化。只用于「协商速率」，绝不冒充刷写吞吐。
    static func speedText(bps: UInt64?) -> String? {
        guard let bps, bps > 0 else { return nil }
        switch bps {
        case 1_500_000: return "1.5 Mb/s"
        case 12_000_000: return "12 Mb/s"
        case 480_000_000: return "480 Mb/s"
        case 5_000_000_000: return "5 Gb/s"
        case 10_000_000_000: return "10 Gb/s"
        case 20_000_000_000: return "20 Gb/s"
        default:
            if bps >= 1_000_000_000 {
                let gbps = Double(bps) / 1_000_000_000
                if gbps.rounded() == gbps {
                    return "\(Int(gbps)) Gb/s"
                }
                return String(format: "%.1f Gb/s", gbps)
            }
            let mbps = Double(bps) / 1_000_000
            if mbps.rounded() == mbps {
                return "\(Int(mbps)) Mb/s"
            }
            return String(format: "%.1f Mb/s", mbps)
        }
    }

    /// `Device Speed` 枚举 → 协商 bps。
    ///
    /// 对齐 `IOKit.framework/Headers/usb/USB.h`（`kUSBDeviceSpeed*`）：
    /// 0=1.5M / 1=12M / 2=480M / 3=5G / 4=10G / 5=20G。
    /// 未知枚举返回 nil（不猜）。
    static func bps(forDeviceSpeedEnum value: UInt32?) -> UInt64? {
        switch value {
        case 0: return 1_500_000
        case 1: return 12_000_000
        case 2: return 480_000_000
        case 3: return 5_000_000_000
        case 4: return 10_000_000_000
        case 5: return 20_000_000_000
        default: return nil
        }
    }

    static func isHighSpeed(bps: UInt64?) -> Bool {
        guard let bps else { return false }
        return bps >= USBLinkSpeedContract.highSpeedThresholdBps
    }

    /// 展示文本 → 是否高速（用于 timeline/历史等只持有文本的路径）。
    static func isHighSpeedText(_ text: String) -> Bool {
        text.contains("Gb/s")
    }

    /// 通道类型中文文案（历史/日志/证据包共用）。
    static func channelKindText(usedHighSpeedChannel: Bool?) -> String? {
        switch usedHighSpeedChannel {
        case .some(true): return "高速通道"
        case .some(false): return "普通通道"
        case .none: return nil
        }
    }

    /// 组合展示文案（杜绝把历史能力误读为当前已跑高速）。
    static func displayText(
        speedText: String?,
        usedHighSpeedChannel: Bool?,
        verifiedModelText: String?
    ) -> String {
        if let speedText, let usedHighSpeedChannel {
            let current = usedHighSpeedChannel
                ? "高速通道 · \(speedText)"
                : "正常刷机 · \(speedText)"
            if !usedHighSpeedChannel, let verifiedModelText {
                return "\(current) · \(verifiedModelText)"
            }
            return current
        }
        if let speedText {
            return "USB 通道 · \(speedText)"
        }
        if let verifiedModelText {
            return "\(verifiedModelText)（当前通道未确认）"
        }
        return unknownDisplayText
    }

    static func verifiedModelText(speedText: String) -> String {
        "本机型曾实测 \(speedText)"
    }

    static func availabilityDisplayText(verifiedModelText: String) -> String {
        "可用高速通道（\(verifiedModelText)）"
    }
}

// MARK: - 纯拓扑判定

struct USBLinkAncestor: Equatable, Sendable {
    var className: String
    var productName: String?
    /// R11.32A6：祖先节点自身的 USB `locationID`。只用于外设/DP 护栏的
    /// 严格端口归属（本口下游 = 自身或祖先链 locationID 精确相等），
    /// 不参与既有速率/拓扑展示判定。
    var locationID: UInt32? = nil
}

enum USBLinkTopologyKind: Equatable, Sendable {
    case directHost
    case hub(name: String?)
    case unknown

    var text: String? {
        switch self {
        case .directHost:
            return USBLinkSpeedFormatter.directHostText
        case .hub(let name):
            if let sanitized = USBLinkPrivacy.sanitizedDeviceName(name) {
                return "经外接 Hub（\(sanitized)）"
            }
            return "经外接 Hub"
        case .unknown:
            return nil
        }
    }

    /// 只有明确拓扑才算「已知」。
    var isKnown: Bool { self != .unknown }
}

enum USBLinkTopologyClassifier {
    /// 只沿祖先链判定：遇到主机控制器即停；中间出现设备节点视为经过 Hub。
    /// 名称缺失或拓扑不完整（走不到控制器）→ `.unknown`，绝不猜。
    static func classify(ancestors: [USBLinkAncestor]) -> USBLinkTopologyKind {
        guard !ancestors.isEmpty else { return .unknown }
        // 关键：必须用独立标志记录「是否经过 Hub」。Hub 名称缺失（nil）时
        // 不能把它当作「没见过 Hub」而回退成直连主机。
        var sawHub = false
        var hubName: String?
        for ancestor in ancestors {
            let lowered = ancestor.className.lowercased()
            if isHostControllerClass(lowered) {
                return sawHub ? .hub(name: hubName) : .directHost
            }
            if isHubClass(lowered) {
                sawHub = true
                if hubName == nil {
                    hubName = ancestor.productName
                }
                continue
            }
            if isUSBPassthroughClass(lowered) {
                continue
            }
            // 出现与 USB 拓扑无关的节点（如 IOResources）：拓扑不完整。
            return .unknown
        }
        // 走完上限仍未到控制器：拓扑不完整。
        return .unknown
    }

    private static func isHostControllerClass(_ lowered: String) -> Bool {
        if lowered.contains("xhci") { return true }
        if lowered.contains("usbhostcontroller") { return true }
        if lowered.contains("usbcontroller") { return true }
        if lowered.contains("appleusb") && lowered.hasSuffix("port") { return true }
        if lowered.hasSuffix("usbport") { return true }
        return false
    }

    private static func isHubClass(_ lowered: String) -> Bool {
        lowered.contains("hub")
            || lowered == "iousbhostdevice"
            || lowered == "iousbdevice"
    }

    private static func isUSBPassthroughClass(_ lowered: String) -> Bool {
        lowered.contains("usbbus")
            || lowered.contains("usbhostport")
            || lowered.contains("usbport")
    }
}

// MARK: - 原始样本（探针输出，不含采样时间戳）

struct USBLinkSpeedRawSample: Equatable, Sendable {
    var locationID: UInt32?
    var usbLinkSpeedBps: UInt64?
    var deviceSpeedEnum: UInt32?
    var serialNumber: String?
    var idVendor: UInt32?
    var idProduct: UInt32?
    var productName: String?
    var ancestors: [USBLinkAncestor] = []
    var registryEntryID: UInt64? = nil
}

/// 探针协议：测试注入假探针；生产实现是纯 IOKit C-API。
protocol USBLinkSpeedProbing: AnyObject {
    func probe() throws -> [USBLinkSpeedRawSample]
}

enum USBLinkSpeedProbeError: Error, Equatable {
    case serviceEnumerationFailed(Int32)
}

// MARK: - 纯 IOKit C-API 探针

/// 读 IORegistry 的 `IOUSBHostDevice` 节点。绝不起子进程、绝不发设备命令。
final class IOKitUSBLinkSpeedProbe: USBLinkSpeedProbing {
    /// 祖先链最多向上追溯层数。
    static let maximumAncestorDepth = 8

    func probe() throws -> [USBLinkSpeedRawSample] {
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching("IOUSBHostDevice") else {
            return []
        }
        let kr = IOServiceGetMatchingServices(
            kIOMainPortDefault, matching, &iterator)
        guard kr == KERN_SUCCESS else {
            throw USBLinkSpeedProbeError.serviceEnumerationFailed(kr)
        }
        defer { IOObjectRelease(iterator) }

        var samples: [USBLinkSpeedRawSample] = []
        var service = IOIteratorNext(iterator)
        while service != 0 {
            if let sample = Self.sample(from: service) {
                samples.append(sample)
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return samples
    }

    /// 单个节点的只读快照；所有临时 io_registry_entry_t 均在本地释放。
    static func sample(from service: io_service_t) -> USBLinkSpeedRawSample? {
        let properties = Self.properties(of: service)
        guard !properties.isEmpty else { return nil }
        var sample = USBLinkSpeedRawSample(
            locationID: Self.uint32(properties["locationID"]),
            usbLinkSpeedBps: Self.uint64(properties["UsbLinkSpeed"]),
            deviceSpeedEnum: Self.uint32(properties["Device Speed"]),
            serialNumber: properties["USB Serial Number"] as? String,
            idVendor: Self.uint32(properties["idVendor"]),
            idProduct: Self.uint32(properties["idProduct"]),
            productName: (properties["USB Product Name"] as? String)
                ?? (properties["kUSBProductString"] as? String))
        var entryID: UInt64 = 0
        if IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS {
            sample.registryEntryID = entryID
        }
        sample.ancestors = Self.ancestors(of: service)
        return sample
    }

    /// 只读属性字典（Create → takeRetainedValue 接管所有权）。
    static func properties(of entry: io_registry_entry_t) -> [String: Any] {
        var reference: Unmanaged<CFMutableDictionary>?
        let kr = IORegistryEntryCreateCFProperties(
            entry, &reference, kCFAllocatorDefault, 0)
        guard kr == KERN_SUCCESS, let reference else { return [:] }
        return reference.takeRetainedValue() as? [String: Any] ?? [:]
    }

    /// 祖先链：每级成功取得的 parent 必须 `IOObjectRelease`。
    /// 只读类名与产品名，不递归兄弟节点。
    static func ancestors(of service: io_service_t) -> [USBLinkAncestor] {
        var result: [USBLinkAncestor] = []
        var cursor: io_registry_entry_t = service
        var ownedCursor = false
        defer {
            if ownedCursor { IOObjectRelease(cursor) }
        }
        for _ in 0..<maximumAncestorDepth {
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(
                cursor, "IOService", &parent) == KERN_SUCCESS,
                  parent != 0 else { break }
            if ownedCursor { IOObjectRelease(cursor) }
            cursor = parent
            ownedCursor = true
            let className = Self.className(of: cursor)
            guard !className.isEmpty else { break }
            let parentProperties = Self.properties(of: cursor)
            let productName = (parentProperties["USB Product Name"] as? String)
                ?? (parentProperties["kUSBProductString"] as? String)
            result.append(USBLinkAncestor(
                className: className,
                productName: productName,
                locationID: Self.uint32(parentProperties["locationID"])))
            if USBLinkTopologyClassifier.classify(ancestors: result) != .unknown {
                break
            }
        }
        return result
    }

    static func className(of entry: io_registry_entry_t) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        guard IOObjectGetClass(entry, &buffer) == KERN_SUCCESS else {
            return ""
        }
        return String(cString: buffer)
    }

    static func uint32(_ value: Any?) -> UInt32? {
        if let number = value as? NSNumber { return number.uint32Value }
        if let data = value as? Data, data.count >= 4 {
            return data.withUnsafeBytes { raw in
                raw.loadUnaligned(as: UInt32.self)
            }
        }
        return nil
    }

    static func uint64(_ value: Any?) -> UInt64? {
        if let number = value as? NSNumber { return number.uint64Value }
        if let data = value as? Data, data.count >= 8 {
            return data.withUnsafeBytes { raw in
                raw.loadUnaligned(as: UInt64.self)
            }
        }
        return nil
    }
}

// MARK: - 解析后的样本（纯函数，可离线断言）

struct USBLinkParsedSample: Equatable, Sendable {
    var canonicalECID: String?
    var cpid: UInt32?
    var locationID: UInt32?
    var linkSpeedBps: UInt64?
    var speedText: String?
    var topology: USBLinkTopologyKind
    var productID: UInt32?
    var isRestoreStage: Bool
    var isRestoreOSStage: Bool
    var isIdentityConfirmed: Bool
    var hasSpeedConflict: Bool
    var registryEntryID: UInt64?
}

enum USBLinkSampleParser {
    /// 属性冲突：64 位 `UsbLinkSpeed` 与 `Device Speed` 枚举映射不一致。
    static func hasConflict(
        usbLinkSpeedBps: UInt64?,
        deviceSpeedEnum: UInt32?
    ) -> Bool {
        guard let usbLinkSpeedBps,
              let deviceSpeedEnum,
              let enumBps = USBLinkSpeedFormatter.bps(
                forDeviceSpeedEnum: deviceSpeedEnum) else { return false }
        return enumBps != usbLinkSpeedBps
    }

    /// 有效协商速率：优先 64 位；缺失才回退枚举；冲突或未知一律 nil。
    static func resolveLinkSpeed(
        usbLinkSpeedBps: UInt64?,
        deviceSpeedEnum: UInt32?
    ) -> UInt64? {
        if hasConflict(
            usbLinkSpeedBps: usbLinkSpeedBps,
            deviceSpeedEnum: deviceSpeedEnum) { return nil }
        if let usbLinkSpeedBps, usbLinkSpeedBps > 0 {
            return usbLinkSpeedBps
        }
        return USBLinkSpeedFormatter.bps(forDeviceSpeedEnum: deviceSpeedEnum)
    }

    static func parse(_ sample: USBLinkSpeedRawSample) -> USBLinkParsedSample {
        let identity = ECIDIdentity.usbIdentity(
            serial: sample.serialNumber,
            idVendor: sample.idVendor)
        let speed = resolveLinkSpeed(
            usbLinkSpeedBps: sample.usbLinkSpeedBps,
            deviceSpeedEnum: sample.deviceSpeedEnum)
        let productID = sample.idProduct
        let isRestoreStage = productID.map {
            USBLinkSpeedContract.restoreStageProductIDs.contains($0)
        } ?? false
        return USBLinkParsedSample(
            canonicalECID: identity?.identity.canonicalHex,
            cpid: identity?.cpid,
            locationID: sample.locationID,
            linkSpeedBps: speed,
            speedText: USBLinkSpeedFormatter.speedText(bps: speed),
            topology: USBLinkTopologyClassifier.classify(
                ancestors: sample.ancestors),
            productID: productID,
            isRestoreStage: isRestoreStage,
            isRestoreOSStage: productID == USBLinkSpeedContract.restoreOSProductID,
            isIdentityConfirmed: identity != nil && isRestoreStage,
            hasSpeedConflict: hasConflict(
                usbLinkSpeedBps: sample.usbLinkSpeedBps,
                deviceSpeedEnum: sample.deviceSpeedEnum),
            registryEntryID: sample.registryEntryID)
    }
}

// MARK: - 身份归属（attemptID + 冻结 ECID + 会话代次）

struct USBLinkSpeedObservation: Equatable, Sendable {
    var attemptID: UUID
    var canonicalECID: String
    var locationID: UInt32?
    var linkSpeedBps: UInt64?
    var speedText: String?
    var topologyText: String?
    var usedHighSpeedChannel: Bool?
    var productID: UInt32?
    var isRestoreOSStage: Bool
    var bindingToken: UUID
    var generation: UInt64

    /// `Equatable` 语义已排除采样时间戳（本结构没有时间戳）；
    /// 展示比较额外排除 bindingToken/generation 这类非展示字段。
    func hasSameDisplayFields(as other: USBLinkSpeedObservation?) -> Bool {
        guard let other else { return false }
        return canonicalECID == other.canonicalECID
            && locationID == other.locationID
            && linkSpeedBps == other.linkSpeedBps
            && speedText == other.speedText
            && topologyText == other.topologyText
            && usedHighSpeedChannel == other.usedHighSpeedChannel
            && productID == other.productID
            && isRestoreOSStage == other.isRestoreOSStage
    }
}

/// 仅 locationID、无唯一 ECID 的观察：最多作为「未确认端口信息」。
struct USBLinkSpeedPortObservation: Equatable, Sendable {
    var locationID: UInt32?
    var linkSpeedBps: UInt64?
    var speedText: String?
    var topologyText: String?
    var productID: UInt32?
    var registryEntryID: UInt64?
}

enum USBLinkSpeedAttribution {
    struct Result {
        var observations: [USBLinkSpeedObservation] = []
        var ambiguousECIDs: Set<String> = []
        var unconfirmedPorts: [USBLinkSpeedPortObservation] = []
    }

    /// 把一次查询的原始样本归属到活动绑定上。
    ///
    /// - 只有身份确认（Apple VID + 恢复阶段 PID + 完整序列号语法 + 唯一非零
    ///   ECID）的样本才能产生 `observation`；
    /// - 同一 ECID 在一次查询里出现多个不同 locationID ⇒ 判为属性冲突，
    ///   该 ECID 本轮不发布（绝不随机挑一个）；
    /// - 无身份样本只进 `unconfirmedPorts`，绝不点灯。
    static func attribute(
        samples: [USBLinkSpeedRawSample],
        bindings: [UUID: USBLinkSpeedBinding],
        generation: UInt64
    ) -> Result {
        var result = Result()
        let parsedSamples = samples.map(USBLinkSampleParser.parse)
        // 同一 ECID 多节点且 locationID 不同 ⇒ 冲突，整组不采信。
        var locationsByECID: [String: Set<UInt32>] = [:]
        var confirmedCountByECID: [String: Int] = [:]
        for parsed in parsedSamples {
            guard parsed.isIdentityConfirmed,
                  let ecid = parsed.canonicalECID else { continue }
            confirmedCountByECID[ecid, default: 0] += 1
            if let location = parsed.locationID {
                locationsByECID[ecid, default: []].insert(location)
            }
        }
        for (ecid, locations) in locationsByECID where locations.count > 1 {
            result.ambiguousECIDs.insert(ecid)
        }
        for (ecid, count) in confirmedCountByECID
        where count > 1 && locationsByECID[ecid] == nil {
            result.ambiguousECIDs.insert(ecid)
        }
        var bindingsByECID: [String: USBLinkSpeedBinding] = [:]
        for binding in bindings.values {
            bindingsByECID[binding.canonicalECID] = binding
        }
        for parsed in parsedSamples {
            guard parsed.isIdentityConfirmed,
                  let ecid = parsed.canonicalECID,
                  !result.ambiguousECIDs.contains(ecid),
                  let binding = bindingsByECID[ecid] else {
                result.unconfirmedPorts.append(USBLinkSpeedPortObservation(
                    locationID: parsed.locationID,
                    linkSpeedBps: parsed.linkSpeedBps,
                    speedText: parsed.speedText,
                    topologyText: parsed.topology.text,
                    productID: parsed.productID,
                    registryEntryID: parsed.registryEntryID))
                continue
            }
            guard parsed.isRestoreStage else { continue }
            result.observations.append(USBLinkSpeedObservation(
                attemptID: binding.attemptID,
                canonicalECID: ecid,
                locationID: parsed.locationID,
                linkSpeedBps: parsed.linkSpeedBps,
                speedText: parsed.speedText,
                topologyText: parsed.topology.text,
                usedHighSpeedChannel: parsed.linkSpeedBps.map {
                    USBLinkSpeedFormatter.isHighSpeed(bps: $0)
                },
                productID: parsed.productID,
                isRestoreOSStage: parsed.isRestoreOSStage,
                bindingToken: binding.token,
                generation: generation))
        }
        return result
    }
}

// MARK: - 定时器抽象（便于单测注入手动调度器）

protocol USBLinkSpeedTimerToken: AnyObject {
    func cancel()
}

protocol USBLinkSpeedScheduling: AnyObject {
    var now: Date { get }
    func schedule(
        after interval: TimeInterval,
        onFire: @escaping () -> Void
    ) -> USBLinkSpeedTimerToken
}

final class DispatchUSBLinkSpeedScheduler: USBLinkSpeedScheduling {
    var now: Date { Date() }
    private let queue: DispatchQueue

    init(queue: DispatchQueue = .main) {
        self.queue = queue
    }

    func schedule(
        after interval: TimeInterval,
        onFire: @escaping () -> Void
    ) -> USBLinkSpeedTimerToken {
        DispatchUSBLinkSpeedTimerToken(
            queue: queue, interval: interval, onFire: onFire)
    }
}

final class DispatchUSBLinkSpeedTimerToken: USBLinkSpeedTimerToken,
                                            @unchecked Sendable {
    private let lock = NSLock()
    private var workItem: DispatchWorkItem?
    private var cancelled = false

    init(queue: DispatchQueue, interval: TimeInterval, onFire: @escaping () -> Void) {
        let item = DispatchWorkItem(block: onFire)
        workItem = item
        queue.asyncAfter(deadline: .now() + max(0, interval), execute: item)
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return }
        cancelled = true
        workItem?.cancel()
        workItem = nil
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }
}

/// 单测用手动调度器：记录全部定时器，测试显式触发。
final class ManualUSBLinkSpeedScheduler: USBLinkSpeedScheduling {
    var now: Date = Date()

    final class ManualToken: USBLinkSpeedTimerToken, @unchecked Sendable {
        let interval: TimeInterval
        let onFire: () -> Void
        private let lock = NSLock()
        private var cancelledState = false
        /// 已触发的 token 与已取消的 token 一样不再是「排队中的定时器」，
        /// 语义与 DispatchWorkItem 触发后失效一致。
        private var firedState = false
        init(interval: TimeInterval, onFire: @escaping () -> Void) {
            self.interval = interval
            self.onFire = onFire
        }
        func cancel() {
            lock.lock(); defer { lock.unlock() }
            cancelledState = true
        }
        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelledState
        }
        /// 标记触发并返回是否仍然有效（重复触发不重复执行）。
        func consume() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !cancelledState, !firedState else { return false }
            firedState = true
            return true
        }
        var isLive: Bool {
            lock.lock(); defer { lock.unlock() }
            return !cancelledState && !firedState
        }
    }

    private(set) var tokens: [ManualToken] = []

    /// 仍排队（未触发、未取消）的定时器数量。
    var liveTokenCount: Int { tokens.filter(\.isLive).count }

    func schedule(
        after interval: TimeInterval,
        onFire: @escaping () -> Void
    ) -> USBLinkSpeedTimerToken {
        let token = ManualToken(interval: interval, onFire: onFire)
        tokens.append(token)
        return token
    }

    /// 触发最新一个排队中的定时器（尾沿防抖的典型用法）。
    @discardableResult
    func fireLatest() -> TimeInterval? {
        guard let token = tokens.last(where: \.isLive), token.consume() else {
            return nil
        }
        token.onFire()
        return token.interval
    }

    /// 按间隔精确触发（单测区分 150ms 防抖与 5s 兜底）。
    @discardableResult
    func fireScheduled(
        interval: TimeInterval,
        tolerance: TimeInterval = 0.001
    ) -> Bool {
        guard let token = tokens.last(where: {
            $0.isLive && abs($0.interval - interval) <= tolerance
        }), token.consume() else { return false }
        token.onFire()
        return true
    }

    func fireAll() {
        let live = tokens.filter(\.isLive)
        for token in live where token.consume() { token.onFire() }
    }
}

// MARK: - 活动绑定

struct USBLinkSpeedBinding: Equatable, Sendable {
    var attemptID: UUID
    var canonicalECID: String
    var token: UUID
}

// MARK: - 查询执行器（生产在后台，测试可同步）

typealias USBLinkSpeedQueryExecutor = (
    _ work: @escaping () -> [USBLinkSpeedRawSample],
    _ completion: @escaping ([USBLinkSpeedRawSample]) -> Void
) -> Void

enum USBLinkSpeedQueryExecutors {
    static var production: USBLinkSpeedQueryExecutor {
        { work, completion in
            Task.detached(priority: .utility) {
                let samples = work()
                await MainActor.run {
                    completion(samples)
                }
            }
        }
    }

    static var synchronousForTesting: USBLinkSpeedQueryExecutor {
        { work, completion in completion(work()) }
    }
}

// MARK: - 协调引擎（@MainActor 状态机；重型 probe 在后台）

@MainActor
final class USBLinkSpeedTrackingEngine {
    struct PublishedChange {
        var observation: USBLinkSpeedObservation
        var previous: USBLinkSpeedObservation?
    }

    let probe: USBLinkSpeedProbing
    let scheduler: USBLinkSpeedScheduling
    let executor: USBLinkSpeedQueryExecutor

    /// 每次观测发布回调（仅展示字段真正变化时）。
    var onObservationChange: ((PublishedChange) -> Void)?

    private(set) var bindings: [UUID: USBLinkSpeedBinding] = [:]
    private(set) var observationsByAttempt: [UUID: USBLinkSpeedObservation] = [:]
    /// 最近一次查询里「仅 locationID、无唯一 ECID」的端口观察。
    private(set) var latestPortObservations: [USBLinkSpeedPortObservation] = []
    private(set) var queryCount = 0
    private(set) var lastAmbiguousECIDs: Set<String> = []

    private var debounceToken: USBLinkSpeedTimerToken?
    private var fallbackToken: USBLinkSpeedTimerToken?
    private var inFlight = false
    private var pendingRescan = false
    private var generation: UInt64 = 0

    init(
        probe: USBLinkSpeedProbing,
        scheduler: USBLinkSpeedScheduling,
        executor: @escaping USBLinkSpeedQueryExecutor
    ) {
        self.probe = probe
        self.scheduler = scheduler
        self.executor = executor
    }

    var activeAttemptCount: Int { bindings.count }
    var hasFallbackTimer: Bool { fallbackToken != nil }

    // MARK: 绑定生命周期

    func startTracking(attemptID: UUID, canonicalECID: String) {
        guard let normalized = ECIDIdentity(hex: canonicalECID)?.canonicalHex else {
            return
        }
        if var existing = bindings[attemptID] {
            if existing.canonicalECID == normalized {
                return
            }
            // 同一 attempt 换目标：旧代次结果必须作废。
            existing.canonicalECID = normalized
            existing.token = UUID()
            bindings[attemptID] = existing
        } else {
            bindings[attemptID] = USBLinkSpeedBinding(
                attemptID: attemptID,
                canonicalECID: normalized,
                token: UUID())
        }
        bumpGeneration()
        ensureFallbackTimer()
        // 合同：协调器首次绑定时查询一次。
        scheduleQuery()
    }

    func stopTracking(attemptID: UUID) {
        guard bindings.removeValue(forKey: attemptID) != nil else { return }
        bumpGeneration()
        if bindings.isEmpty {
            stopFallbackTimer()
            debounceToken?.cancel()
            debounceToken = nil
            inFlight = false
            pendingRescan = false
        }
    }

    func stopAll() {
        bindings.removeAll()
        bumpGeneration()
        stopFallbackTimer()
        debounceToken?.cancel()
        debounceToken = nil
        inFlight = false
        pendingRescan = false
    }

    /// 热插拔事件（来自 `USBHotplugMonitor` 的唯一通知注册）。
    func handleHotplugSignal() {
        guard !bindings.isEmpty else { return }
        scheduleQuery()
    }

    /// 5s 兜底定时器触发。
    func handleFallbackTimerFired() {
        fallbackToken = nil
        guard !bindings.isEmpty else { return }
        ensureFallbackTimer()
        scheduleQuery()
    }

    // MARK: 查询调度

    private func bumpGeneration() {
        generation &+= 1
    }

    /// 150ms 尾沿合并：每次都推迟到「最后一次事件后 150ms」。
    private func scheduleQuery() {
        debounceToken?.cancel()
        debounceToken = scheduler.schedule(
            after: USBLinkSpeedContract.trailingDebounceInterval
        ) { [weak self] in
            guard let self else { return }
            self.debounceToken = nil
            self.beginQuery()
        }
    }

    private func beginQuery() {
        guard !bindings.isEmpty else { return }
        // 全应用单飞：在飞期间再有事件 ⇒ 只置 pendingRescan。
        guard !inFlight else {
            pendingRescan = true
            return
        }
        inFlight = true
        queryCount += 1
        let queryGeneration = generation
        let probe = self.probe
        executor({ () -> [USBLinkSpeedRawSample] in
            (try? probe.probe()) ?? []
        }, { [weak self] samples in
            guard let self else { return }
            self.inFlight = false
            self.apply(samples: samples, generation: queryGeneration)
            if self.pendingRescan {
                self.pendingRescan = false
                self.scheduleQuery()
            }
        })
    }

    private func apply(
        samples: [USBLinkSpeedRawSample],
        generation queryGeneration: UInt64
    ) {
        // 代次丢弃迟到结果。
        guard queryGeneration == generation else { return }
        let attribution = USBLinkSpeedAttribution.attribute(
            samples: samples,
            bindings: bindings,
            generation: queryGeneration)
        latestPortObservations = attribution.unconfirmedPorts
        lastAmbiguousECIDs = attribution.ambiguousECIDs
        for observation in attribution.observations {
            guard let binding = bindings[observation.attemptID],
                  binding.token == observation.bindingToken,
                  binding.canonicalECID == observation.canonicalECID else {
                continue
            }
            let previous = observationsByAttempt[observation.attemptID]
            // 仅展示字段真正变化才发布。
            guard !observation.hasSameDisplayFields(as: previous) else {
                continue
            }
            observationsByAttempt[observation.attemptID] = observation
            onObservationChange?(PublishedChange(
                observation: observation, previous: previous))
        }
    }

    // MARK: 兜底定时器

    private func ensureFallbackTimer() {
        guard fallbackToken == nil, !bindings.isEmpty else { return }
        fallbackToken = scheduler.schedule(
            after: USBLinkSpeedContract.fallbackInterval
        ) { [weak self] in
            guard let self else { return }
            self.handleFallbackTimerFired()
        }
    }

    private func stopFallbackTimer() {
        fallbackToken?.cancel()
        fallbackToken = nil
    }

    // MARK: 读快照

    func observation(attemptID: UUID?) -> USBLinkSpeedObservation? {
        guard let attemptID else { return nil }
        return observationsByAttempt[attemptID]
    }

    func observation(canonicalECID: String?) -> USBLinkSpeedObservation? {
        guard let canonicalECID,
              let normalized = ECIDIdentity(hex: canonicalECID)?.canonicalHex else {
            return nil
        }
        return observationsByAttempt.values.first {
            $0.canonicalECID == normalized
        }
    }

    /// 测试/诊断用：当前是否还有排队中的定时器。
    var scheduledTimerCount: Int {
        if let manual = scheduler as? ManualUSBLinkSpeedScheduler {
            return manual.liveTokenCount
        }
        var count = 0
        if debounceToken != nil { count += 1 }
        if fallbackToken != nil { count += 1 }
        return count
    }
}

// MARK: - 绑定到 activity 的唯一监听器

/// 把 `USBHotplugMonitor` 的唯一通知注册接到协调器上。
///
/// 绝不 `start` 第二套监听器：只在 monitor 尚未启动时启动一次；
/// 已有 onEvent 回调时用「追加订阅」方式并行通知，拔出处理保持原样。
@MainActor
final class USBLinkSpeedHotplugBridge {
    private weak var engine: USBLinkSpeedTrackingEngine?
    private weak var monitor: USBHotplugMonitor?
    private var subscriptionID: UUID?

    func attach(
        engine: USBLinkSpeedTrackingEngine,
        monitor: USBHotplugMonitor,
        startsMonitor: Bool = true
    ) {
        self.engine = engine
        self.monitor = monitor
        let id = UUID()
        subscriptionID = id
        monitor.addRawChangeSubscriber(id: id) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.subscriptionID == id else { return }
                self.engine?.handleHotplugSignal()
            }
        }
        // 单测可关闭真实通知注册（0 查询 0 定时器断言不受环境 IOKit 影响）。
        if startsMonitor { monitor.startIfNeeded() }
    }

    func detach() {
        if let subscriptionID {
            monitor?.removeRawChangeSubscriber(id: subscriptionID)
        }
        subscriptionID = nil
        engine = nil
        monitor = nil
    }
}

// MARK: - 中心（共享 API）

/// 全应用唯一的 USB 协商速率中心。
///
/// - 生产：绑定 `USBHotplugMonitor` 唯一通知注册 + IOKit 探针；
/// - 夹具（`UIFixture.isActive`）：只返回确定性夹具快照，0 IOKit 查询、0 定时器。
@MainActor
public final class USBLinkSpeedCenter: ObservableObject {
    public static let shared = USBLinkSpeedCenter()

    /// 展示字段真正变化时才自增。
    @Published public private(set) var revision: UInt64 = 0

    private let engine: USBLinkSpeedTrackingEngine
    private let hotplugMonitor: USBHotplugMonitor
    private let bridge = USBLinkSpeedHotplugBridge()
    private let store: VerifiedHighSpeedModelStore
    /// stop 之后仍保留的最近快照（收尾落盘/历史回写用，有界）。
    private var retainedObservations: [UUID: USBLinkSpeedObservation] = [:]
    private var retainedOrder: [UUID] = []
    private let retainedLimit = 16
    /// 供应电源缓存（只读 IOKit.ps，短 TTL；夹具模式永不查询）。
    private var acPowerCache: (value: Bool?, at: Date)?
    /// 单测关闭真实热插拔通知注册（生产恒为 true）。
    private let startsHotplugMonitor: Bool

    private let acPowerCacheTTL: TimeInterval = 5

    init(
        probe: USBLinkSpeedProbing = IOKitUSBLinkSpeedProbe(),
        scheduler: USBLinkSpeedScheduling = DispatchUSBLinkSpeedScheduler(),
        executor: @escaping USBLinkSpeedQueryExecutor
            = USBLinkSpeedQueryExecutors.production,
        hotplugMonitor: USBHotplugMonitor = USBHotplugMonitor(),
        store: VerifiedHighSpeedModelStore = VerifiedHighSpeedModelStore.shared,
        startsHotplugMonitor: Bool = true
    ) {
        self.engine = USBLinkSpeedTrackingEngine(
            probe: probe, scheduler: scheduler, executor: executor)
        self.hotplugMonitor = hotplugMonitor
        self.store = store
        self.startsHotplugMonitor = startsHotplugMonitor
        self.engine.onObservationChange = { [weak self] change in
            self?.observationDidChange(change)
        }
    }

    private func observationDidChange(
        _ change: USBLinkSpeedTrackingEngine.PublishedChange
    ) {
        revision &+= 1
        // 每个 attempt 首次取得有效 RestoreOS 协商速率时只发一条中文 info 事件。
        guard change.observation.isRestoreOSStage,
              change.observation.linkSpeedBps != nil else { return }
        if change.previous?.isRestoreOSStage == true,
           change.previous?.linkSpeedBps != nil {
            return
        }
        RestoreLiveChineseTimeline.shared.recordUSBChannelIfFirst(
            attemptID: change.observation.attemptID,
            speedText: change.observation.speedText,
            topologyText: change.observation.topologyText)
    }

    // MARK: 跟踪生命周期

    public func startTracking(attemptID: UUID, canonicalECID: String) {
        guard !UIFixture.isActive else {
            // 夹具模式：不触碰 IOKit、不建定时器。
            retainedObservations[attemptID] = USBLinkSpeedObservation(
                attemptID: attemptID,
                canonicalECID: ECIDIdentity(hex: canonicalECID)?.canonicalHex
                    ?? canonicalECID,
                locationID: nil,
                linkSpeedBps: nil,
                speedText: nil,
                topologyText: nil,
                usedHighSpeedChannel: nil,
                productID: nil,
                isRestoreOSStage: false,
                bindingToken: UUID(),
                generation: 0)
            return
        }
        bridge.attach(
            engine: engine,
            monitor: hotplugMonitor,
            startsMonitor: startsHotplugMonitor)
        engine.startTracking(
            attemptID: attemptID, canonicalECID: canonicalECID)
        revision &+= 1
    }

    public func stopTracking(attemptID: UUID) {
        if let observation = engine.observationsByAttempt[attemptID] {
            retain(observation)
        }
        engine.stopTracking(attemptID: attemptID)
        if engine.activeAttemptCount == 0 {
            bridge.detach()
        }
        revision &+= 1
    }

    private func retain(_ observation: USBLinkSpeedObservation) {
        retainedObservations[observation.attemptID] = observation
        retainedOrder.removeAll { $0 == observation.attemptID }
        retainedOrder.append(observation.attemptID)
        while retainedOrder.count > retainedLimit {
            let evicted = retainedOrder.removeFirst()
            retainedObservations[evicted] = nil
        }
    }

    // MARK: 快照读取（共享 API）

    public func displaySnapshot(
        attemptID: UUID?,
        canonicalECID: String?,
        modelIdentifier: String?
    ) -> USBLinkSpeedDisplaySnapshot {
        if UIFixture.isActive {
            return USBLinkSpeedFixtures.displaySnapshot(
                attemptID: attemptID,
                canonicalECID: canonicalECID,
                availabilityOnly: false)
        }
        let observation = resolveObservation(
            attemptID: attemptID, canonicalECID: canonicalECID)
        return composeDisplaySnapshot(
            observation: observation,
            modelIdentifier: modelIdentifier)
    }

    public func availabilitySnapshot(
        modelIdentifier: String?
    ) -> USBLinkSpeedDisplaySnapshot {
        if UIFixture.isActive {
            return USBLinkSpeedFixtures.displaySnapshot(
                attemptID: nil,
                canonicalECID: nil,
                availabilityOnly: true)
        }
        var snapshot = USBLinkSpeedDisplaySnapshot()
        guard let modelIdentifier,
              let record = store.verifiedRecord(
                modelIdentifier: modelIdentifier) else {
            snapshot.isAvailableHighSpeedModel = nil
            snapshot.verifiedModelText = nil
            snapshot.displayText = USBLinkSpeedFormatter.unknownDisplayText
            return snapshot
        }
        let verifiedText = USBLinkSpeedFormatter.verifiedModelText(
            speedText: record.peakSpeedText)
        snapshot.isAvailableHighSpeedModel = true
        snapshot.verifiedModelText = verifiedText
        snapshot.displayText = USBLinkSpeedFormatter.availabilityDisplayText(
            verifiedModelText: verifiedText)
        return snapshot
    }

    /// 收尾落盘用：本 attempt 的冻结通道值（stop 后仍可读，有界保留）。
    public func frozenSnapshot(
        attemptID: UUID
    ) -> USBLinkSpeedDisplaySnapshot? {
        if UIFixture.isActive {
            return USBLinkSpeedFixtures.displaySnapshot(
                attemptID: attemptID,
                canonicalECID: nil,
                availabilityOnly: false)
        }
        let observation = engine.observationsByAttempt[attemptID]
            ?? retainedObservations[attemptID]
        guard let observation else { return nil }
        return composeDisplaySnapshot(
            observation: observation, modelIdentifier: nil)
    }

    /// 历史/深诊/证据包落盘三字段（已净化）。
    public func historyFields(attemptID: UUID) -> USBLinkHistoryFields {
        guard let snapshot = frozenSnapshot(attemptID: attemptID) else {
            return .empty
        }
        return USBLinkHistoryFields(
            usbLinkSpeedText: USBLinkPrivacy.sanitizedSpeedText(
                snapshot.speedText),
            usbTopologyText: USBLinkPrivacy.sanitizedTopologyText(
                snapshot.topologyText),
            usedHighSpeedChannel: snapshot.usedHighSpeedChannel)
    }

    public func dualDeviceHint(
        locationA: String?,
        locationB: String?
    ) -> USBDualDeviceHint? {
        if UIFixture.isActive {
            return USBLinkSpeedFixtures.dualDeviceHint()
        }
        var hint = USBDualDeviceHint()
        if USBLinkTopologyAssist.sameRootUSBController(
            locationA: locationA, locationB: locationB) == true {
            hint.sameBusText =
                "两台设备在同一 USB 根总线，分插左右不同侧接口可避免抢带宽"
        }
        if hostIsOnACPower() == false {
            hint.powerText = "多机并行刷机建议主机接通电源适配器"
        }
        return hint.isEmpty ? nil : hint
    }

    /// 供电判定带 5s 缓存，避免每次 UI 求值都打 IOKit.ps。
    private func hostIsOnACPower() -> Bool? {
        let now = Date()
        if let cache = acPowerCache,
           now.timeIntervalSince(cache.at) < acPowerCacheTTL {
            return cache.value
        }
        let value = USBLinkTopologyAssist.isHostOnACPower()
        acPowerCache = (value, now)
        return value
    }

    // MARK: 晋级（唯一入口）

    /// 普通刷机收尾：仅真实抹盘 Restore + 明确设备成功终态 + 本 attempt
    /// 绑定 Recovery/RestoreOS ≥5 Gb/s 样本 + 唯一身份时晋级。失败静默。
    @discardableResult
    func considerRestoreHistoryPromotion(
        attemptID: UUID,
        isRevive: Bool,
        outcome: RestoreOutcome,
        confirmationSource: RestoreConfirmationSource?,
        modelIdentifier: String?,
        cpid: UInt32?,
        bdid: UInt32?,
        productVersion: String?,
        productBuild: String?,
        durationSeconds: TimeInterval?
    ) -> Bool {
        guard !UIFixture.isActive else { return false }
        let observation = engine.observationsByAttempt[attemptID]
            ?? retainedObservations[attemptID]
        let evidence = USBHighSpeedPromotionEvidence(
            attemptID: attemptID,
            operationType: isRevive ? .revive : .eraseRestore,
            terminalOutcome: Self.promotionTerminalOutcome(
                isRevive: isRevive,
                outcome: outcome,
                confirmationSource: confirmationSource),
            modelIdentifier: modelIdentifier,
            cpid: cpid,
            bdid: bdid,
            identityHasConflict: false,
            peakLinkSpeedBps: observation?.linkSpeedBps,
            topologyText: USBLinkPrivacy.sanitizedTopologyText(
                observation?.topologyText),
            boundAttemptSampleFromRestoreStage:
                observation?.isRestoreOSStage == true,
            firmwareVersion: productVersion,
            firmwareBuild: productBuild,
            durationSeconds: durationSeconds)
        return store.considerPromotion(evidence)
    }

    /// 深度诊断收尾：调用方必须在清空会话标识前冻结样本并传入。
    @discardableResult
    func considerDeepDiagnosticPromotion(
        attemptID: UUID,
        isEraseRestore: Bool,
        deviceSucceeded: Bool,
        inferredOnly: Bool,
        modelIdentifier: String?,
        cpid: UInt32?,
        bdid: UInt32?,
        firmwareVersion: String?,
        productBuild: String?,
        durationSeconds: TimeInterval?
    ) -> Bool {
        guard !UIFixture.isActive else { return false }
        let observation = engine.observationsByAttempt[attemptID]
            ?? retainedObservations[attemptID]
        let evidence = USBHighSpeedPromotionEvidence(
            attemptID: attemptID,
            operationType: isEraseRestore ? .eraseRestore : .revive,
            terminalOutcome: (deviceSucceeded && !inferredOnly)
                ? .deepDiagnosticsDeviceSuccess
                : .unknown,
            modelIdentifier: modelIdentifier,
            cpid: cpid,
            bdid: bdid,
            identityHasConflict: false,
            peakLinkSpeedBps: observation?.linkSpeedBps,
            topologyText: USBLinkPrivacy.sanitizedTopologyText(
                observation?.topologyText),
            boundAttemptSampleFromRestoreStage:
                observation?.isRestoreOSStage == true,
            firmwareVersion: firmwareVersion,
            firmwareBuild: productBuild,
            durationSeconds: durationSeconds)
        return store.considerPromotion(evidence)
    }

    nonisolated static func promotionTerminalOutcome(
        isRevive: Bool,
        outcome: RestoreOutcome,
        confirmationSource: RestoreConfirmationSource?
    ) -> USBHighSpeedTerminalOutcome {
        if isRevive { return .revive }
        guard outcome == .success else { return .unknown }
        switch confirmationSource {
        case .helperConfirmed:
            return .deviceSuccessConfirmed
        case .rsdGuardInferred:
            return .rsdGuardInferred
        case .unrecordedLegacy, .none:
            // 旧记录/来源未记录的成功绝不晋级。
            return .unrecordedSuccess
        }
    }

    // MARK: 内部

    private func resolveObservation(
        attemptID: UUID?,
        canonicalECID: String?
    ) -> USBLinkSpeedObservation? {
        if let observation = engine.observation(attemptID: attemptID) {
            return observation
        }
        if let attemptID, let retained = retainedObservations[attemptID] {
            return retained
        }
        return engine.observation(canonicalECID: canonicalECID)
    }

    private func composeDisplaySnapshot(
        observation: USBLinkSpeedObservation?,
        modelIdentifier: String?
    ) -> USBLinkSpeedDisplaySnapshot {
        var snapshot = USBLinkSpeedDisplaySnapshot()
        snapshot.attemptID = observation?.attemptID
        snapshot.canonicalECID = observation?.canonicalECID
        snapshot.locationID = observation?.locationID
        snapshot.linkSpeedBps = observation?.linkSpeedBps
        snapshot.speedText = USBLinkPrivacy.sanitizedSpeedText(
            observation?.speedText)
        snapshot.topologyText = USBLinkPrivacy.sanitizedTopologyText(
            observation?.topologyText)
        snapshot.usedHighSpeedChannel = observation?.usedHighSpeedChannel
        let record = modelIdentifier.flatMap {
            store.verifiedRecord(modelIdentifier: $0)
        }
        if modelIdentifier != nil {
            snapshot.isAvailableHighSpeedModel = record != nil
        }
        if let record {
            snapshot.verifiedModelText = USBLinkSpeedFormatter.verifiedModelText(
                speedText: record.peakSpeedText)
        }
        snapshot.displayText = USBLinkSpeedFormatter.displayText(
            speedText: snapshot.speedText,
            usedHighSpeedChannel: snapshot.usedHighSpeedChannel,
            verifiedModelText: snapshot.verifiedModelText)
        snapshot.isWarning = false
        return snapshot
    }

    // 供测试读取/注入：不进入公开 API 面。
    var testingEngine: USBLinkSpeedTrackingEngine { engine }
    var testingStore: VerifiedHighSpeedModelStore { store }
    var testingUnconfirmedPorts: [USBLinkSpeedPortObservation] {
        engine.latestPortObservations
    }
    var testingHotplugMonitor: USBHotplugMonitor { hotplugMonitor }
    func testingResetACPowerCache() { acPowerCache = nil }
}

// MARK: - 夹具（仅 UIFixture.isActive 时生效）

enum USBLinkSpeedFixtures {
    enum LinkFixture: String {
        case high10g
        case normal480
        case verified480
        case unknown
        case ab
    }

    static var linkFixture: LinkFixture? {
        // 非隔离上下文读取夹具开关（等价 UIFixture.isActive，仅读环境变量）。
        guard ProcessInfo.processInfo.environment["MRA_UI_FIXTURE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return nil
        }
        let raw = ProcessInfo.processInfo.environment[
            "MRA_UI_USB_LINK_SPEED_FIXTURE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let raw, !raw.isEmpty else { return nil }
        return LinkFixture(rawValue: raw)
    }

    static func displaySnapshot(
        attemptID: UUID?,
        canonicalECID: String?,
        availabilityOnly: Bool
    ) -> USBLinkSpeedDisplaySnapshot {
        displaySnapshot(
            fixture: linkFixture,
            attemptID: attemptID,
            canonicalECID: canonicalECID,
            availabilityOnly: availabilityOnly)
    }

    /// 纯映射（单测直接断言 5 种夹具；不依赖进程环境是否可变更）。
    static func displaySnapshot(
        fixture: LinkFixture?,
        attemptID: UUID?,
        canonicalECID: String?,
        availabilityOnly: Bool
    ) -> USBLinkSpeedDisplaySnapshot {
        if availabilityOnly {
            switch fixture {
            case .high10g, .verified480, .ab:
                let verified = USBLinkSpeedFormatter.verifiedModelText(
                    speedText: "10 Gb/s")
                return USBLinkSpeedDisplaySnapshot(
                    attemptID: attemptID,
                    canonicalECID: canonicalECID,
                    isAvailableHighSpeedModel: true,
                    verifiedModelText: verified,
                    displayText: USBLinkSpeedFormatter.availabilityDisplayText(
                        verifiedModelText: verified))
            case .normal480, .unknown, .none:
                return USBLinkSpeedDisplaySnapshot()
            }
        }
        guard let fixture else { return USBLinkSpeedDisplaySnapshot() }
        switch fixture {
        case .high10g:
            return highSpeedSnapshot(attemptID: attemptID, ecid: canonicalECID)
        case .normal480:
            return normalSnapshot(attemptID: attemptID, ecid: canonicalECID)
        case .verified480:
            var snapshot = normalSnapshot(
                attemptID: attemptID, ecid: canonicalECID)
            let verified = USBLinkSpeedFormatter.verifiedModelText(
                speedText: "10 Gb/s")
            snapshot.isAvailableHighSpeedModel = true
            snapshot.verifiedModelText = verified
            snapshot.displayText = USBLinkSpeedFormatter.displayText(
                speedText: snapshot.speedText,
                usedHighSpeedChannel: snapshot.usedHighSpeedChannel,
                verifiedModelText: verified)
            return snapshot
        case .unknown:
            return USBLinkSpeedDisplaySnapshot(
                attemptID: attemptID,
                canonicalECID: canonicalECID,
                displayText: USBLinkSpeedFormatter.unknownDisplayText)
        case .ab:
            return isSecondFixtureDevice(
                attemptID: attemptID, canonicalECID: canonicalECID)
                ? normalSnapshot(attemptID: attemptID, ecid: canonicalECID)
                : highSpeedSnapshot(attemptID: attemptID, ecid: canonicalECID)
        }
    }

    /// A/B 夹具的确定性区分：优先 ECID 末位十六进制（奇数=B），
    /// 无 ECID 时退化为 attemptID 末位。
    static func isSecondFixtureDevice(
        attemptID: UUID?,
        canonicalECID: String?
    ) -> Bool {
        if let canonicalECID,
           let last = canonicalECID.uppercased().last,
           let value = UInt32(String(last), radix: 16) {
            return value % 2 == 1
        }
        if let attemptID,
           let last = attemptID.uuidString.last,
           let value = UInt32(String(last), radix: 16) {
            return value % 2 == 1
        }
        return false
    }

    private static func highSpeedSnapshot(
        attemptID: UUID?,
        ecid: String?
    ) -> USBLinkSpeedDisplaySnapshot {
        let speedText = "10 Gb/s"
        let verified = USBLinkSpeedFormatter.verifiedModelText(
            speedText: speedText)
        return USBLinkSpeedDisplaySnapshot(
            attemptID: attemptID,
            canonicalECID: ecid,
            locationID: 0x0123_0000,
            linkSpeedBps: 10_000_000_000,
            speedText: speedText,
            topologyText: "经外接 Hub（Anker USB 3.1 Hub）",
            usedHighSpeedChannel: true,
            isAvailableHighSpeedModel: true,
            verifiedModelText: verified,
            displayText: "高速通道 · \(speedText)",
            isWarning: false)
    }

    private static func normalSnapshot(
        attemptID: UUID?,
        ecid: String?
    ) -> USBLinkSpeedDisplaySnapshot {
        USBLinkSpeedDisplaySnapshot(
            attemptID: attemptID,
            canonicalECID: ecid,
            locationID: 0x0113_0000,
            linkSpeedBps: 480_000_000,
            speedText: "480 Mb/s",
            topologyText: nil,
            usedHighSpeedChannel: false,
            isAvailableHighSpeedModel: nil,
            verifiedModelText: nil,
            displayText: "正常刷机 · 480 Mb/s",
            isWarning: false)
    }

    static func dualDeviceHint() -> USBDualDeviceHint? {
        dualDeviceHint(raw: ProcessInfo.processInfo.environment[
            "MRA_UI_USB_DUAL_HINT_FIXTURE"])
    }

    /// 纯映射（单测直接断言 same_bus / battery / none）。
    static func dualDeviceHint(raw: String?) -> USBDualDeviceHint? {
        let normalized = raw?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch normalized {
        case "same_bus":
            return USBDualDeviceHint(
                sameBusText: "两台设备在同一 USB 根总线，分插左右不同侧接口可避免抢带宽")
        case "battery":
            return USBDualDeviceHint(
                powerText: "多机并行刷机建议主机接通电源适配器")
        default:
            return nil
        }
    }
}

// MARK: - 只读工具函数（同根控制器 / 主机供电）

public enum USBLinkTopologyAssist {
    /// 两台均有合法 32 位 locationID 时比较高 8 位根控制器编号；缺失返回 nil。
    public static func sameRootUSBController(
        locationA: String?,
        locationB: String?
    ) -> Bool? {
        guard let a = parseLocationID(locationA),
              let b = parseLocationID(locationB) else { return nil }
        return (a >> 24) == (b >> 24)
    }

    /// 是否外接电源适配器（IOKit.ps 一次性只读）。台式机/无法判定返回 nil。
    public static func isHostOnACPower() -> Bool? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return nil
        }
        guard let typeRef = IOPSGetProvidingPowerSourceType(snapshot) else {
            return nil
        }
        let type = typeRef.takeUnretainedValue() as String
        if type == (kIOPMACPowerKey as String) { return true }
        if type == (kIOPMBatteryPowerKey as String) { return false }
        return nil
    }

    /// 复用 `USBTimelineLocationNormalizer` 的唯一归一化契约，再转 32 位。
    public static func parseLocationID(_ raw: String?) -> UInt32? {
        guard let normalized = USBTimelineLocationNormalizer.normalize(raw),
              normalized.count == 8,
              let value = UInt32(normalized, radix: 16) else { return nil }
        return value
    }
}

// MARK: - 隐私净化（历史/日志/证据包共用）

enum USBLinkPrivacy {
    static let redactedPlaceholder = "USB 设备"

    /// 去序列号 / ECID / 控制字符 / 换行，保留可读的 Hub/产品名。
    static func sanitizedDeviceName(_ raw: String?) -> String? {
        guard var text = raw else { return nil }
        text = sanitizeControlCharacters(text)
        let patterns = [
            #"(?i)\bECID\s*[:=]?\s*[0-9A-F]{6,20}\b"#,
            #"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}\b"#,
            #"\b[0-9A-Fa-f]{16,}\b"#,
            #"(?i)\b(?:SERIAL|SN|SERIALNUMBER)\s*[:=]?\s*[A-Za-z0-9]{6,}\b"#,
        ]
        for pattern in patterns {
            text = text.replacingOccurrences(
                of: pattern, with: " ",
                options: .regularExpression)
        }
        text = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.count > 64 {
            text = String(text.prefix(64))
        }
        return text
    }

    /// 拓扑文案净化：去除 Hub 名称中的敏感标识，保留结构中文。
    static func sanitizedTopologyText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let text = sanitizeControlCharacters(raw)
        if let open = text.firstIndex(of: "（"),
           let close = text.lastIndex(of: "）"),
           open < close {
            let head = String(text[text.startIndex...open])
            let tail = String(text[close...])
            let name = String(text[text.index(after: open)..<close])
            let safeName = sanitizedDeviceName(name) ?? redactedPlaceholder
            return head + safeName + tail
        }
        return sanitizedDeviceName(text)
    }

    static func sanitizedSpeedText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let text = sanitizeControlCharacters(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 24 else { return nil }
        return text
    }

    private static func sanitizeControlCharacters(_ raw: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F
                || scalar.properties.generalCategory == .control {
                scalars.append(" ")
            } else {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }
}

// MARK: - 实测高速机型基准库

enum USBHighSpeedOperationType: String, Codable, Equatable, Sendable {
    case eraseRestore
    case revive

    var displayName: String {
        switch self {
        case .eraseRestore: return "抹盘 Restore"
        case .revive: return "Revive"
        }
    }
}

enum USBHighSpeedTerminalOutcome: String, Codable, Equatable, Sendable {
    /// 明确设备成功终态（helper/官方明确确认）。
    case deviceSuccessConfirmed
    /// 深诊首个有效设备成功终态（清空会话标识前冻结样本）。
    case deepDiagnosticsDeviceSuccess
    /// RSD 守卫推定完成：绝不晋级。
    case rsdGuardInferred
    /// 仅退出码 0 / 仅进度 100% / 来源未记录：绝不晋级。
    case unrecordedSuccess
    /// Revive：可记日志/历史，绝不写抹盘基准。
    case revive
    case cancelled
    case unknown

    var isEligibleForPromotion: Bool {
        switch self {
        case .deviceSuccessConfirmed, .deepDiagnosticsDeviceSuccess:
            return true
        case .rsdGuardInferred, .unrecordedSuccess, .revive,
             .cancelled, .unknown:
            return false
        }
    }
}

struct USBHighSpeedPromotionEvidence: Equatable, Sendable {
    var attemptID: UUID
    var operationType: USBHighSpeedOperationType
    var terminalOutcome: USBHighSpeedTerminalOutcome
    /// `MacIdentityResolver` 可信解析结果（回退时为 nil）。
    var modelIdentifier: String?
    /// 回退身份：完整无冲突 CPID+BDID。
    var cpid: UInt32?
    var bdid: UInt32?
    var identityHasConflict: Bool = false
    var peakLinkSpeedBps: UInt64?
    var topologyText: String?
    /// 该样本必须绑定本次 attemptID + 冻结 ECID 且处于 Recovery/RestoreOS 阶段。
    var boundAttemptSampleFromRestoreStage: Bool = false
    var firmwareVersion: String?
    var firmwareBuild: String?
    var durationSeconds: TimeInterval?
}

struct VerifiedHighSpeedModelRecord: Codable, Equatable, Sendable {
    var modelKey: String
    var modelIdentifier: String?
    var cpid: UInt32?
    var bdid: UInt32?
    var peakLinkSpeedBps: UInt64
    var peakSpeedText: String
    var peakTopologyText: String?
    var firstVerifiedAt: Date
    var lastVerifiedAt: Date
    var verificationCount: Int
    /// 最高速率对应固件版本/耗时（必须来自同一次任务）。
    var peakFirmwareVersion: String?
    var peakFirmwareBuild: String?
    var peakDurationSeconds: TimeInterval?
    /// 幂等账本（有界）。
    var promotedAttemptIDs: [String]
}

/// 串行队列读改写 + 原子替换；写盘失败绝不改判刷机结果。
///
/// 线程模型：内存态由 `lock` 保护（主线程只做内存读，绝不同步读盘）；
/// 落盘在 `writeQueue` 串行执行，每次写「写时快照」，A/B 并发不丢记录。
final class VerifiedHighSpeedModelStore: @unchecked Sendable {
    static let shared = VerifiedHighSpeedModelStore()

    private struct Document: Codable {
        var schemaVersion: Int
        var models: [VerifiedHighSpeedModelRecord]
    }

    static let schemaVersion = 1
    private static let maximumAttemptLedger = 200

    private let fileURL: URL
    private let writeQueue = DispatchQueue(
        label: "com.mra.verified-high-speed-models", qos: .utility)
    private let lock = NSLock()
    private var cached: [String: VerifiedHighSpeedModelRecord] = [:]
    private var promotedAttemptIDs: Set<String> = []
    private var loadScheduled = false
    private var loadedFromDisk = false

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? AppSupportLocations.directory()
            .appendingPathComponent("verified-high-speed-models.json")
    }

    /// 只读查询：纯内存（首次读盘异步预载，主线程零磁盘 I/O）。
    func verifiedRecord(modelIdentifier: String?) -> VerifiedHighSpeedModelRecord? {
        guard let modelIdentifier else { return nil }
        let key = Self.normalizedKey(modelIdentifier)
        guard !key.isEmpty else { return nil }
        scheduleLoadIfNeeded()
        lock.lock(); defer { lock.unlock() }
        return cached[key]
    }

    /// 唯一晋级入口。返回是否被接受（含幂等命中）。
    ///
    /// 准入 fail-closed；写盘异步且失败不抛出（绝不改判刷机结果）。
    @discardableResult
    func considerPromotion(_ evidence: USBHighSpeedPromotionEvidence) -> Bool {
        guard Self.isEligible(evidence) else { return false }
        guard let key = Self.modelKey(for: evidence), !key.isEmpty else {
            return false
        }
        guard let peak = evidence.peakLinkSpeedBps,
              peak >= USBLinkSpeedContract.highSpeedThresholdBps else {
            return false
        }
        scheduleLoadIfNeeded()
        let attemptToken = evidence.attemptID.uuidString
        lock.lock()
        if promotedAttemptIDs.contains(attemptToken) {
            lock.unlock()
            return true // 幂等：同一 attempt 不重复写。
        }
        var models = cached
        let now = Date()
        if var existing = models[key] {
            existing.verificationCount += 1
            existing.lastVerifiedAt = now
            // 只有更高峰值才替换「峰值及其同任务固件/耗时」。
            if peak > existing.peakLinkSpeedBps {
                existing.peakLinkSpeedBps = peak
                existing.peakSpeedText = Self.speedText(peak)
                existing.peakTopologyText = evidence.topologyText
                existing.peakFirmwareVersion = evidence.firmwareVersion
                existing.peakFirmwareBuild = evidence.firmwareBuild
                existing.peakDurationSeconds = evidence.durationSeconds
            }
            existing.promotedAttemptIDs = Self.boundedLedger(
                existing.promotedAttemptIDs + [attemptToken])
            models[key] = existing
        } else {
            models[key] = VerifiedHighSpeedModelRecord(
                modelKey: key,
                modelIdentifier: evidence.modelIdentifier,
                cpid: evidence.cpid,
                bdid: evidence.bdid,
                peakLinkSpeedBps: peak,
                peakSpeedText: Self.speedText(peak),
                peakTopologyText: evidence.topologyText,
                firstVerifiedAt: now,
                lastVerifiedAt: now,
                verificationCount: 1,
                peakFirmwareVersion: evidence.firmwareVersion,
                peakFirmwareBuild: evidence.firmwareBuild,
                peakDurationSeconds: evidence.durationSeconds,
                promotedAttemptIDs: [attemptToken])
        }
        cached = models
        promotedAttemptIDs.insert(attemptToken)
        let snapshot = models
        lock.unlock()
        enqueueWrite(models: snapshot)
        return true
    }

    /// 测试注入：重置内存与磁盘状态。
    func resetForTesting() {
        writeQueue.sync {}
        lock.lock()
        cached = [:]
        promotedAttemptIDs = []
        loadedFromDisk = true
        loadScheduled = false
        lock.unlock()
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// 测试注入：直接写入基线（模拟历史已验证机型）。
    func seedForTesting(_ record: VerifiedHighSpeedModelRecord) {
        // 先同步落定磁盘状态，再写内存基线（避免异步预载晚到覆盖）。
        preloadForTesting()
        lock.lock()
        cached[record.modelKey] = record
        let snapshot = cached
        lock.unlock()
        enqueueWrite(models: snapshot)
        flushForTesting()
    }

    /// 测试/收尾：等待所有排队写盘完成。
    func flushForTesting() {
        writeQueue.sync {}
    }

    /// 测试：同步预载磁盘状态（生产恒为异步预载，主线程零磁盘 I/O）。
    func preloadForTesting() {
        flushForTesting()
        let loaded = Self.read(url: fileURL)
        lock.lock()
        cached = loaded
        promotedAttemptIDs = Set(loaded.values.flatMap(\.promotedAttemptIDs))
        loadedFromDisk = true
        loadScheduled = false
        lock.unlock()
    }

    var filePath: String { fileURL.path }

    // MARK: 准入规则（fail-closed）

    nonisolated static func isEligible(
        _ evidence: USBHighSpeedPromotionEvidence
    ) -> Bool {
        guard evidence.operationType == .eraseRestore else { return false }
        guard evidence.terminalOutcome.isEligibleForPromotion else { return false }
        guard evidence.boundAttemptSampleFromRestoreStage else { return false }
        guard let peak = evidence.peakLinkSpeedBps,
              peak >= USBLinkSpeedContract.highSpeedThresholdBps else {
            return false
        }
        guard !evidence.identityHasConflict else { return false }
        let hasTrustedModel = evidence.modelIdentifier?.isEmpty == false
        let hasCPIDBDID = evidence.cpid != nil && evidence.bdid != nil
        if hasTrustedModel { return true }
        // 回退要求完整无冲突 CPID+BDID。
        return hasCPIDBDID
    }

    nonisolated static func modelKey(
        for evidence: USBHighSpeedPromotionEvidence
    ) -> String? {
        if let identifier = evidence.modelIdentifier,
           !identifier.isEmpty {
            let normalized = normalizedKey(identifier)
            return normalized.isEmpty ? nil : normalized
        }
        guard let cpid = evidence.cpid, let bdid = evidence.bdid else {
            return nil
        }
        return String(format: "CPID-0x%04X/BDID-0x%04X", cpid, bdid)
    }

    nonisolated static func normalizedKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    nonisolated static func speedText(_ bps: UInt64) -> String {
        USBLinkSpeedFormatter.speedText(bps: bps) ?? "\(bps) bps"
    }

    private static func boundedLedger(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for value in values where seen.insert(value).inserted {
            result.append(value)
        }
        if result.count > maximumAttemptLedger {
            result.removeFirst(result.count - maximumAttemptLedger)
        }
        return result
    }

    // MARK: 读盘 / 写盘

    /// 首次访问时异步预载一次（主线程零同步读盘）。
    private func scheduleLoadIfNeeded() {
        lock.lock()
        if loadedFromDisk || loadScheduled {
            lock.unlock()
            return
        }
        loadScheduled = true
        lock.unlock()
        let url = fileURL
        writeQueue.async { [weak self] in
            guard let self else { return }
            let loaded = Self.read(url: url)
            self.lock.lock()
            if !self.loadedFromDisk {
                // 合并而非覆盖：异步预载可能晚于 seedForTesting / considerPromotion，
                // 内存里已写入的机型记录优先，绝不被「读盘瞬间的旧状态」抹掉。
                var merged = loaded
                for (key, record) in self.cached {
                    merged[key] = record
                }
                self.cached = merged
                self.promotedAttemptIDs.formUnion(
                    loaded.values.flatMap(\.promotedAttemptIDs))
                self.loadedFromDisk = true
            }
            self.loadScheduled = false
            self.lock.unlock()
        }
    }

    private func enqueueWrite(
        models: [String: VerifiedHighSpeedModelRecord]
    ) {
        let document = Document(
            schemaVersion: Self.schemaVersion,
            models: models.values.sorted { $0.modelKey < $1.modelKey })
        let url = fileURL
        writeQueue.async {
            _ = Self.writeAtomically(document, to: url)
        }
    }

    private static func read(
        url: URL
    ) -> [String: VerifiedHighSpeedModelRecord] {
        guard let data = try? Data(contentsOf: url),
              let document = try? Self.decoder().decode(
                Document.self, from: data),
              document.schemaVersion == Self.schemaVersion else {
            return [:]
        }
        var models: [String: VerifiedHighSpeedModelRecord] = [:]
        for record in document.models {
            models[record.modelKey] = record
        }
        return models
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// 写临时文件 + 原子替换（同卷 rename），失败返回 false。
    private static func writeAtomically(
        _ document: Document,
        to url: URL
    ) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(document) else { return false }
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let tempURL = directory.appendingPathComponent(
            ".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        do {
            try data.write(to: tempURL, options: .atomic)
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: tempURL, to: url)
            return true
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }
    }
}

// MARK: - R11.32A6（Track 1）非 Apple 外设 / DP 显示器软确认护栏
//
// 跨轨冻结接口（合同 §1.3）：Track 2 直接消费，严禁自建第二实现。
//
// 设计红线（合同 §二.2）：
// 1. 严格端口归属：只允许 (a) `calibratedLocationHex` 或 (b) 纯 IOKit 读取该
//    `controller + portNumber` 的 HPM `port-location`，归一化（8 位大写十六进制）
//    后与 `IOUSBHostDevice.locationID` 或祖先链 `locationID` **精确相等**；
//    绝不做前缀/顺序/全宿主枚举猜测；无法唯一确定 → `mappingUnknown` fail-open；
// 2. DP 侧禁止 `HostPortReader` / `ioreg` / `Process`：纯 IOKit 枚举
//    `AppleHPM` → 端口节点 → `IOPortTransportStateDisplayPort`，严格匹配
//    `controller + portNumber`，字段不一致按 unknown；
// 3. 500ms 墙钟超时、`mappingUnknown`、探测异常、夹具一律 fail-open 放行；
// 4. 命中本口下游非 Apple USB 外设或本口 DP Alt Mode 活跃视频输出
//    （含 Apple Studio Display / Pro Display XDR）→ 软确认（UI 默认「取消」）。

/// 非 Apple 外设危险类型。
public enum NonAppleHazardKind: String, Equatable, Sendable {
    case nonAppleUSBPeripheral
    case displayPortSink
}

/// 发送 DFU / 重启 / 恢复命令前的软确认结论。
public enum PortCommandSafetyCheckResult: Equatable, Sendable {
    case clearToSend(reason: String)
    case confirmNonAppleOrDisplay(
        deviceName: String,
        kind: NonAppleHazardKind,
        reason: String
    )
}

/// 被点击的物理端口冻结三元组（点击瞬间冻结，禁止使用可变当前选中态）。
public struct PortCommandSafetyTarget: Equatable, Sendable {
    public let livePortID: String
    public let controller: String
    public let portNumber: Int
    public let rid: Int
    /// 校准记录里的 USB location（如 `0x01130000`）；未校准为 nil。
    public let calibratedLocationHex: String?

    public init(
        livePortID: String,
        controller: String,
        portNumber: Int,
        rid: Int,
        calibratedLocationHex: String? = nil
    ) {
        self.livePortID = livePortID
        self.controller = controller
        self.portNumber = portNumber
        self.rid = rid
        self.calibratedLocationHex = calibratedLocationHex
    }
}

/// 本口 DP Alt Mode 探测三态。`.unknown` 必须 fail-open，绝不冒充「无显示器」。
enum PortCommandSafetyDisplayPortProbe: Equatable, Sendable {
    case noActiveOutput
    case activeOutput(deviceName: String)
    case unknown
}

/// 一次只读探测的纯值快照（离线单测直接注入，生产由纯 IOKit 探针产出）。
struct PortCommandSafetyProbeFacts: Equatable, Sendable {
    /// HPM 端口节点 `port-location` 的原始值；nil = 读不到。
    var hpmPortLocationHex: String?
    var displayPort: PortCommandSafetyDisplayPortProbe
    var usbSamples: [USBLinkSpeedRawSample]

    init(
        hpmPortLocationHex: String? = nil,
        displayPort: PortCommandSafetyDisplayPortProbe = .unknown,
        usbSamples: [USBLinkSpeedRawSample] = []
    ) {
        self.hpmPortLocationHex = hpmPortLocationHex
        self.displayPort = displayPort
        self.usbSamples = usbSamples
    }
}

/// 探测接缝：单测注入假探针，断言走与生产完全相同的竞速/裁决路径。
protocol PortCommandSafetyProbing: Sendable {
    func facts(for target: PortCommandSafetyTarget) throws
        -> PortCommandSafetyProbeFacts
}

/// 严格端口归属纯函数（绝不按前缀 / 端口顺序猜归属）。
enum PortCommandSafetyAttribution {
    /// 归一化为 8 位大写十六进制；非法 / 0 一律 nil（未知，绝不猜）。
    static func normalizeLocationHex(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("0x") {
            value.removeFirst(2)
        }
        value = value.uppercased()
        guard !value.isEmpty, value.count <= 8,
              value.allSatisfy({ $0.isHexDigit }),
              let number = UInt32(value, radix: 16), number != 0
        else { return nil }
        return String(format: "%08X", number)
    }

    static func locationHex(_ value: UInt32?) -> String? {
        guard let value, value != 0 else { return nil }
        return String(format: "%08X", value)
    }

    /// 本口下游设备：自身 `locationID` 或**任一祖先** `locationID`
    /// 与端口 location 精确相等（经外接 Hub 的设备只有祖先链能命中）。
    static func downstreamUSBDevices(
        portLocationHex: String?,
        samples: [USBLinkSpeedRawSample]
    ) -> [USBLinkSpeedRawSample] {
        guard let normalized = normalizeLocationHex(portLocationHex) else {
            return []
        }
        return samples.filter { sample in
            if locationHex(sample.locationID) == normalized { return true }
            return sample.ancestors.contains {
                locationHex($0.locationID) == normalized
            }
        }
    }
}

/// 非 Apple 外设 / DP 显示器软确认护栏。
public enum PortCommandSafetyGuard {
    /// 墙钟超时（合同 §1.3：500ms fail-open）。
    static let wallClockTimeout: TimeInterval = 0.5

    // 稳定 reason token（跨轨展示/测试共用；不是本地化文案）。
    static let reasonFixture = "fixture"
    static let reasonTimeout = "timeout"
    static let reasonMappingUnknown = "mappingUnknown"
    static let reasonProbeFailed = "probeFailed"
    static let reasonEmptyPort = "emptyPort"
    static let reasonAppleOnly = "appleOnly"
    static let reasonNonAppleUSBPeripheral = "nonAppleUSBPeripheral"
    static let reasonDisplayPortSink = "displayPortSink"

    /// 生产入口：后台纯 IOKit 探测，500ms 墙钟超时 fail-open。
    ///
    /// `UIFixtureRuntimePolicy.isActive`（等价 `UIFixture.isActive`）时零 IOKit
    /// 直接返回 `.clearToSend(reason: "fixture")`，夹具演示零弹窗。
    public static func evaluate(
        target: PortCommandSafetyTarget
    ) async -> PortCommandSafetyCheckResult {
        let fixtureActive = UIFixtureRuntimePolicy(
            environment: ProcessInfo.processInfo.environment).isActive
        if fixtureActive {
            return .clearToSend(reason: reasonFixture)
        }
        return await evaluate(
            target: target,
            probe: IOKitPortCommandSafetyProbe())
    }

    /// 离线注入接缝（internal）：假探针走与生产一致的竞速/裁决路径。
    static func evaluate(
        target: PortCommandSafetyTarget,
        probe: PortCommandSafetyProbing
    ) async -> PortCommandSafetyCheckResult {
        switch await raceProbe(target: target, probe: probe) {
        case .timeout:
            return .clearToSend(reason: reasonTimeout)
        case .probeFailed:
            return .clearToSend(reason: reasonProbeFailed)
        case .facts(let facts):
            return evaluate(target: target, facts: facts)
        }
    }

    /// 纯裁决（单测直接触达）：归属唯一性 → 非 Apple 外设 → DP 视频输出 → 放行。
    static func evaluate(
        target: PortCommandSafetyTarget,
        facts: PortCommandSafetyProbeFacts
    ) -> PortCommandSafetyCheckResult {
        let calibrated = PortCommandSafetyAttribution.normalizeLocationHex(
            target.calibratedLocationHex)
        let hpm = PortCommandSafetyAttribution.normalizeLocationHex(
            facts.hpmPortLocationHex)
        // 两路独立来源必须一致；不一致即无法唯一确定归属。
        if let calibrated, let hpm, calibrated != hpm {
            return .clearToSend(reason: reasonMappingUnknown)
        }
        guard let portLocationHex = calibrated ?? hpm else {
            return .clearToSend(reason: reasonMappingUnknown)
        }
        let downstream = PortCommandSafetyAttribution.downstreamUSBDevices(
            portLocationHex: portLocationHex,
            samples: facts.usbSamples)
        if let hazard = downstream.first(where: {
            ($0.idVendor ?? 0) != USBLinkSpeedContract.appleVendorID
        }) {
            return .confirmNonAppleOrDisplay(
                deviceName: displayName(for: hazard),
                kind: .nonAppleUSBPeripheral,
                reason: reasonNonAppleUSBPeripheral)
        }
        switch facts.displayPort {
        case .unknown:
            return .clearToSend(reason: reasonMappingUnknown)
        case .activeOutput(let name):
            return .confirmNonAppleOrDisplay(
                deviceName: name,
                kind: .displayPortSink,
                reason: reasonDisplayPortSink)
        case .noActiveOutput:
            return .clearToSend(
                reason: downstream.isEmpty ? reasonEmptyPort : reasonAppleOnly)
        }
    }

    static func displayName(for sample: USBLinkSpeedRawSample) -> String {
        let trimmed = sample.productName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty { return trimmed }
        return "非 Apple USB 外设"
    }

    /// 探测与墙钟超时双通道竞速：谁先到用谁；超时后晚到的 IOKit 结果被丢弃。
    static func raceProbe(
        target: PortCommandSafetyTarget,
        probe: PortCommandSafetyProbing
    ) async -> PortCommandSafetyProbeOutcome {
        let box = PortCommandSafetyRaceBox()
        return await withCheckedContinuation { continuation in
            box.install(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    box.finish(.facts(try probe.facts(for: target)))
                } catch {
                    box.finish(.probeFailed)
                }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + wallClockTimeout
            ) {
                box.finish(.timeout)
            }
        }
    }
}

enum PortCommandSafetyProbeOutcome: Sendable {
    case facts(PortCommandSafetyProbeFacts)
    case probeFailed
    case timeout
}

/// 一次性竞速盒：`checkedContinuation` 只允许恢复一次，晚到结果直接丢弃。
private final class PortCommandSafetyRaceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation:
        CheckedContinuation<PortCommandSafetyProbeOutcome, Never>?
    private var finished = false

    func install(
        _ continuation: CheckedContinuation<PortCommandSafetyProbeOutcome, Never>
    ) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func finish(_ outcome: PortCommandSafetyProbeOutcome) {
        lock.lock()
        guard !finished, let continuation else {
            lock.unlock()
            return
        }
        finished = true
        self.continuation = nil
        lock.unlock()
        continuation.resume(returning: outcome)
    }
}

/// 护栏专用 IORegistry 属性键（独立常量，绝不并入
/// `USBLinkSpeedContract.readPropertyKeys`，以免打红 R11.32A5 冻结断言）。
enum PortCommandSafetyIOKitPropertyKeys {
    static let portLocation = "port-location"
    static let portNumber = "PortNumber"
    static let active = "Active"
    static let parentBuiltInPortNumber = "ParentBuiltInPortNumber"
    static let parentBuiltInPortTypeDescription =
        "ParentBuiltInPortTypeDescription"
    static let productName = "ProductName"
    static let deviceProductName = "DeviceProductName"
    static let locationID = "locationID"
    static let rid = "RID"
    static let description = "Description"
    static let portDescription = "PortDescription"
}

/// 生产探针：USB 侧复用既有纯 IOKit 探针，DP 侧自建 AppleHPM 枚举。
struct IOKitPortCommandSafetyProbe: PortCommandSafetyProbing {
    func facts(for target: PortCommandSafetyTarget) throws
        -> PortCommandSafetyProbeFacts {
        let samples = try IOKitUSBLinkSpeedProbe().probe()
        let displayPort = PortCommandSafetyIOKitDisplayPortProbe.probe(
            target: target)
        return PortCommandSafetyProbeFacts(
            hpmPortLocationHex: displayPort.portLocationHex,
            displayPort: displayPort.state,
            usbSamples: samples)
    }
}

/// 纯 IOKit DP 枚举：`AppleHPM` → `Port-USB-*@N` → `IOPortTransportStateDisplayPort`。
///
/// 绝不调用 `HostPortReader` / `ioreg` / `Process`；所有 `io_service_t` 与
/// 迭代器在全部退出路径配对 `IOObjectRelease`。
enum PortCommandSafetyIOKitDisplayPortProbe {
    struct Result: Equatable {
        var state: PortCommandSafetyDisplayPortProbe
        var portLocationHex: String?

        static let unknown = Result(state: .unknown, portLocationHex: nil)
    }

    static func probe(target: PortCommandSafetyTarget) -> Result {
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching("AppleHPM"),
              IOServiceGetMatchingServices(
                kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
        else { return .unknown }
        defer { if iterator != 0 { IOObjectRelease(iterator) } }

        var candidates: [(result: Result, rid: Int?)] = []
        var service = IOIteratorNext(iterator)
        while service != 0 {
            if controllerMatches(service, target: target) {
                let controllerRID = integerValue(
                    IOKitUSBLinkSpeedProbe.properties(of: service)[
                        PortCommandSafetyIOKitPropertyKeys.rid])
                if let candidate = inspectController(
                    service, target: target) {
                    candidates.append((candidate, controllerRID))
                }
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        guard !candidates.isEmpty else { return .unknown }
        if candidates.count == 1 { return candidates[0].result }
        // 多 controller 命中时只允许 RID 唯一消歧；仍不唯一 → unknown。
        let ridMatches = candidates.filter { $0.rid == target.rid }
        return ridMatches.count == 1 ? ridMatches[0].result : .unknown
    }

    /// `controller` 来自 `ioreg` 的 `id 0x…`：AppleHPM 匹配服务的注册表 ID
    /// 十六进制串（如 `100000761`），不是类名。兼容类名写法，全部大小写
    /// 不敏感的精确比较，绝不做前缀匹配。
    static func controllerMatches(
        _ service: io_service_t,
        target: PortCommandSafetyTarget
    ) -> Bool {
        var token = target.controller.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if token.lowercased().hasPrefix("0x") { token.removeFirst(2) }
        token = token.lowercased()
        guard !token.isEmpty else { return false }
        if let registryID = registryIdentifierHex(service),
           registryID == token {
            return true
        }
        return IOKitUSBLinkSpeedProbe.className(of: service).lowercased()
            == token
    }

    static func registryIdentifierHex(_ service: io_service_t) -> String? {
        var entryID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(service, &entryID)
                == KERN_SUCCESS, entryID != 0 else { return nil }
        return String(entryID, radix: 16)
    }

    /// 返回 nil 表示该 controller 下没有唯一匹配端口（按 unknown 处理）。
    private static func inspectController(
        _ controller: io_service_t,
        target: PortCommandSafetyTarget
    ) -> Result? {
        var matchedPorts: [(service: io_service_t, location: String?)] = []
        defer {
            for matched in matchedPorts { IOObjectRelease(matched.service) }
        }
        collectPortNodes(
            under: controller, target: target, into: &matchedPorts)
        guard matchedPorts.count == 1, let matched = matchedPorts.first else {
            return nil
        }
        let state = displayPortState(
            inPort: matched.service, portNumber: target.portNumber)
        return Result(state: state, portLocationHex: matched.location)
    }

    /// 向下最多两层：controller(`AppleHPM*`) → `AppleHPMDevice@*` →
    /// `Port-USB-C@N`（真实 ioreg 里端口节点挂在 AppleHPMDevice 之下）。
    private static func collectPortNodes(
        under controller: io_service_t,
        target: PortCommandSafetyTarget,
        into matchedPorts: inout [(service: io_service_t, location: String?)]
    ) {
        var levelIterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(
            controller, "IOService", &levelIterator) == KERN_SUCCESS
        else { return }
        defer { IOObjectRelease(levelIterator) }
        var child = IOIteratorNext(levelIterator)
        while child != 0 {
            if isPortNode(child, target: target) {
                appendMatchedPort(child, into: &matchedPorts)
            } else {
                descendInto(child, target: target, into: &matchedPorts)
                IOObjectRelease(child)
            }
            child = IOIteratorNext(levelIterator)
        }
    }

    private static func descendInto(
        _ node: io_service_t,
        target: PortCommandSafetyTarget,
        into matchedPorts: inout [(service: io_service_t, location: String?)]
    ) {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(
            node, "IOService", &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        var child = IOIteratorNext(iterator)
        while child != 0 {
            if isPortNode(child, target: target) {
                appendMatchedPort(child, into: &matchedPorts)
            } else {
                IOObjectRelease(child)
            }
            child = IOIteratorNext(iterator)
        }
    }

    /// 端口节点判定：名字 `Port-USB…` 或带 `PortNumber` 属性，且端口号精确相等。
    private static func isPortNode(
        _ entry: io_service_t,
        target: PortCommandSafetyTarget
    ) -> Bool {
        let properties = IOKitUSBLinkSpeedProbe.properties(of: entry)
        let rawPortNumber = IOKitUSBLinkSpeedProbe.uint32(
            properties[PortCommandSafetyIOKitPropertyKeys.portNumber])
        let name = portNodeName(entry, properties: properties)
        let looksLikePort = name.hasPrefix("Port-USB")
            || rawPortNumber != nil
            || properties[PortCommandSafetyIOKitPropertyKeys.portLocation] != nil
        guard looksLikePort else { return false }
        let portNumber = rawPortNumber.map { Int($0) }
            ?? parsePortNumber(fromEntryName: name)
        return portNumber == target.portNumber
    }

    /// 所有权移交 `matchedPorts`（由调用方 defer 统一释放），不再单独释放。
    private static func appendMatchedPort(
        _ entry: io_service_t,
        into matchedPorts: inout [(service: io_service_t, location: String?)]
    ) {
        let properties = IOKitUSBLinkSpeedProbe.properties(of: entry)
        matchedPorts.append((
            service: entry,
            location: properties[
                PortCommandSafetyIOKitPropertyKeys.portLocation] as? String))
    }

    /// 优先 IO 节点名；退化为 `Description` / `PortDescription` 属性。
    private static func portNodeName(
        _ entry: io_service_t,
        properties: [String: Any]
    ) -> String {
        let named = entryName(of: entry)
        if !named.isEmpty { return named }
        return (properties[PortCommandSafetyIOKitPropertyKeys.portDescription]
            as? String)
            ?? (properties[PortCommandSafetyIOKitPropertyKeys.description]
                as? String)
            ?? ""
    }

    /// 读端口节点下 `IOPortTransportStateDisplayPort` 的 `Active` 与父端口一致性。
    private static func displayPortState(
        inPort port: io_service_t,
        portNumber: Int
    ) -> PortCommandSafetyDisplayPortProbe {
        var childIterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(
            port, "IOService", &childIterator) == KERN_SUCCESS
        else { return .unknown }
        defer { IOObjectRelease(childIterator) }

        var sawDisplayPortTransport = false
        var isActive = false
        var sawActiveField = false
        var fieldsInconsistent = false
        var sinkName: String?
        var child = IOIteratorNext(childIterator)
        while child != 0 {
            let className = IOKitUSBLinkSpeedProbe.className(of: child)
            if className.contains("IOPortTransportStateDisplayPort") {
                sawDisplayPortTransport = true
                let properties = IOKitUSBLinkSpeedProbe.properties(of: child)
                // 严格字段一致性：父端口号或父端口类型对不上即 unknown。
                if let parentNumber = integerValue(
                    properties[PortCommandSafetyIOKitPropertyKeys.parentBuiltInPortNumber]),
                   parentNumber != portNumber {
                    fieldsInconsistent = true
                }
                if let typeDescription = properties[
                    PortCommandSafetyIOKitPropertyKeys
                        .parentBuiltInPortTypeDescription] as? String,
                   !typeDescription.uppercased().contains("USB") {
                    fieldsInconsistent = true
                }
                if let value = boolValue(properties[PortCommandSafetyIOKitPropertyKeys.active]) {
                    sawActiveField = true
                    isActive = isActive || value
                }
                if sinkName == nil {
                    sinkName = (properties[PortCommandSafetyIOKitPropertyKeys.productName] as? String)
                        ?? (properties[PortCommandSafetyIOKitPropertyKeys.deviceProductName] as? String)
                }
            }
            IOObjectRelease(child)
            child = IOIteratorNext(childIterator)
        }
        if fieldsInconsistent { return .unknown }
        guard sawDisplayPortTransport else { return .noActiveOutput }
        guard sawActiveField else { return .unknown }
        guard isActive else { return .noActiveOutput }
        let trimmed = sinkName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (trimmed?.isEmpty == false ? trimmed! : "外接显示器（DP Alt Mode）")
        return .activeOutput(deviceName: name)
    }

    static func entryName(of entry: io_registry_entry_t) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        guard IORegistryEntryGetName(entry, &buffer) == KERN_SUCCESS else {
            return ""
        }
        return String(cString: buffer)
    }

    /// 端口节点名形如 `Port-USB-C@1`；解析 `@` 后端口号。
    static func parsePortNumber(fromEntryName name: String) -> Int? {
        guard let range = name.range(of: "@") else { return nil }
        return Int(name[range.upperBound...].prefix { $0.isNumber })
    }

    private static func integerValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }

    private static func boolValue(_ value: Any?) -> Bool? {
        if let number = value as? NSNumber { return number.boolValue }
        if let value = value as? Bool { return value }
        return nil
    }
}

// MARK: - R11.32A6（Track 1）RLM 就绪自检

/// RLM 就绪三态：`.ready` 才亮绿灯，`.warning` 明确失败原因。
public enum RLMReadinessStatus: Equatable, Sendable {
    case ready(summary: String)
    case warning(reason: String)
}

/// 后台一次性只读自检：`/usr/bin/log` 可执行 + 原始日志目录可写。
/// 零 `body` 同步 I/O（Track 3 只在 `.task` 里异步调用）。
public enum RLMReadinessProbe {
    static let logExecutablePath = "/usr/bin/log"

    public static func run(
        rawLogDirectory: String,
        autoMonitorEnabled: Bool
    ) async -> RLMReadinessStatus {
        let directory = rawLogDirectory
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(
                    returning: evaluateSynchronously(
                        rawLogDirectory: directory,
                        autoMonitorEnabled: autoMonitorEnabled))
            }
        }
    }

    /// 同步实现（internal，单测可直接断言；不触碰任何 UI/采集状态）。
    static func evaluateSynchronously(
        rawLogDirectory: String,
        autoMonitorEnabled: Bool
    ) -> RLMReadinessStatus {
        guard FileManager.default.isExecutableFile(
            atPath: logExecutablePath) else {
            return .warning(reason: "logUnavailable")
        }
        // 纯空白路径不得冒充「就绪」：先 trim，再按空路径告警。
        let directory = rawLogDirectory.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !directory.isEmpty else {
            return .warning(reason: "rawLogDirectoryEmpty")
        }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(
            atPath: directory, isDirectory: &isDirectory)
        if exists {
            guard isDirectory.boolValue else {
                return .warning(reason: "rawLogDirectoryNotDirectory")
            }
            guard FileManager.default.isWritableFile(
                atPath: directory) else {
                return .warning(reason: "rawLogDirectoryNotWritable")
            }
        } else {
            guard isCreatableDirectory(atPath: directory) else {
                return .warning(reason: "rawLogDirectoryNotWritable")
            }
        }
        let monitorText = autoMonitorEnabled
            ? "自动采集已开启"
            : "自动采集已关闭"
        return .ready(
            summary: "日志工具可用 · 日志目录可写 · \(monitorText)")
    }

    /// 目录不存在时，向上找最近存在的祖先并检查可写（不创建任何目录）。
    private static func isCreatableDirectory(atPath path: String) -> Bool {
        var current = URL(fileURLWithPath: path).standardizedFileURL
        while current.path != "/" {
            current = current.deletingLastPathComponent()
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(
                atPath: current.path, isDirectory: &isDirectory) {
                guard isDirectory.boolValue else { return false }
                return FileManager.default.isWritableFile(
                    atPath: current.path)
            }
        }
        return FileManager.default.isWritableFile(atPath: "/")
    }
}

// MARK: - R11.32A6（Track 1）外接 Hub 下游只读子行投影

/// 一台设备本次被枚举到时所处的 USB 支路。
/// 同一台设备在 USB 2.0 / 3.1 两条支路先后或同时枚举都是同一物理设备，
/// 行身份必须按 ECID 保持稳定。
public enum HubDownstreamUSBBranch: Int, Equatable, Sendable {
    case unknown = 0
    case usb2 = 1
    case usb31 = 2
}

/// 一条 Hub 下游原始观测（Track 2 从只读设备观测投影时构造）。
public struct HubDownstreamDeviceObservation: Equatable, Sendable {
    public let parentPortKey: String
    public let hubName: String?
    public let hubPortNumber: Int
    public let canonicalECID: String
    public let deviceName: String
    public let isActiveRestore: Bool
    public let branch: HubDownstreamUSBBranch

    public init(
        parentPortKey: String,
        hubName: String? = nil,
        hubPortNumber: Int,
        canonicalECID: String,
        deviceName: String,
        isActiveRestore: Bool = false,
        branch: HubDownstreamUSBBranch = .unknown
    ) {
        self.parentPortKey = parentPortKey
        self.hubName = hubName
        self.hubPortNumber = hubPortNumber
        self.canonicalECID = canonicalECID
        self.deviceName = deviceName
        self.isActiveRestore = isActiveRestore
        self.branch = branch
    }
}

/// 同一主机口下经外接 Hub 的一台设备（纯展示投影，只读、绝不写校准）。
///
/// `id = parentPortKey|canonicalECID`：同一物理设备跨 USB 2.0 / 3.1 支路切换
/// 仍是同一行（Track 2 据此做 1 台无切换条 / 2 台+横切胶囊、拔掉自动消失）。
public struct HubDownstreamDeviceItem: Identifiable, Equatable, Sendable {
    public let parentPortKey: String
    public let hubName: String?
    public let hubPortNumber: Int
    public let canonicalECID: String
    public let deviceName: String
    public let isActiveRestore: Bool
    public let branch: HubDownstreamUSBBranch

    public var id: String { "\(parentPortKey)|\(canonicalECID)" }

    public init(
        parentPortKey: String,
        hubName: String? = nil,
        hubPortNumber: Int,
        canonicalECID: String,
        deviceName: String,
        isActiveRestore: Bool = false,
        branch: HubDownstreamUSBBranch = .unknown
    ) {
        self.parentPortKey = parentPortKey
        self.hubName = hubName
        self.hubPortNumber = hubPortNumber
        self.canonicalECID = canonicalECID
        self.deviceName = deviceName
        self.isActiveRestore = isActiveRestore
        self.branch = branch
    }
}

/// 纯投影：把原始观测去重成 1..N 行，按 ECID 稳态跟踪。
public enum HubDownstreamDeviceItemProjection {
    /// - 同一 `parentPortKey|canonicalECID` 只保留一行（两条支路同时枚举也去重）；
    /// - 两条支路同时存在时取高速支路（3.1 > 2.0）的端口号与名称；
    /// - 非法 ECID / 空 parentPortKey / 非正端口号直接丢弃（绝不猜）；
    /// - 输出顺序稳定：parentPortKey → hubPortNumber → canonicalECID。
    public static func items(
        from observations: [HubDownstreamDeviceObservation]
    ) -> [HubDownstreamDeviceItem] {
        var chosen: [String: HubDownstreamDeviceObservation] = [:]
        for observation in observations {
            let parentPortKey = observation.parentPortKey
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !parentPortKey.isEmpty,
                  observation.hubPortNumber > 0,
                  let ecid = ECIDIdentity(hex: observation.canonicalECID)?
                    .canonicalHex
            else { continue }
            let key = "\(parentPortKey)|\(ecid)"
            if let existing = chosen[key] {
                // 稳态取值：只允许更高等级支路覆盖（3.1 > 2.0 > unknown）。
                if observation.branch.rawValue > existing.branch.rawValue {
                    chosen[key] = observation
                }
            } else {
                chosen[key] = observation
            }
        }
        return chosen.values.map { observation in
            HubDownstreamDeviceItem(
                parentPortKey: observation.parentPortKey
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                hubName: observation.hubName,
                hubPortNumber: observation.hubPortNumber,
                canonicalECID: ECIDIdentity(
                    hex: observation.canonicalECID)?.canonicalHex
                    ?? observation.canonicalECID.uppercased(),
                deviceName: observation.deviceName,
                isActiveRestore: observation.isActiveRestore,
                branch: observation.branch)
        }.sorted { lhs, rhs in
            if lhs.parentPortKey != rhs.parentPortKey {
                return lhs.parentPortKey < rhs.parentPortKey
            }
            if lhs.hubPortNumber != rhs.hubPortNumber {
                return lhs.hubPortNumber < rhs.hubPortNumber
            }
            return lhs.canonicalECID < rhs.canonicalECID
        }
    }
}
