import Foundation
import IOKit
import Combine

/// Pure debounce gate used by the IOKit hotplug listener.
struct USBHotplugDebouncer {
    let interval: TimeInterval
    private(set) var lastAccepted: Date?
    init(interval: TimeInterval = 0.15) { self.interval = interval }
    mutating func accept(at date: Date) -> Bool {
        if let lastAccepted, date.timeIntervalSince(lastAccepted) < interval {
            return false
        }
        lastAccepted = date
        return true
    }
}

/// R11.31.20（C2/A18）：结构化 IOKit 移除事实（只读）。
///
/// 语义边界：这是**内核 IOUSBHostDevice terminated 通知**的结构化事实，
/// 不是「观察失败」代理信号；它只说明该 USB location 的节点已从 IORegistry
/// 移除，绝不断言设备已断开、刷机失败或成功。绝不向任何设备发送命令。
struct USBRemovalSignal: Equatable, Sendable {
    /// IORegistry `locationID`（按 8 位十六进制大写格式化；读不到为 nil）。
    let locationID: String?
    /// 观察到移除的主机时间。
    let at: Date
}

/// Millisecond USB hotplug listener. It never sends device commands and never
/// replaces the low-frequency observation fallback.
///
/// R11.31.20（A18）：在原有「刷新」回调之外，额外暴露**结构化移除信号**：
/// - `@Published private(set) var lastRemoval`：最近一次 IOUSBHostDevice 移除；
/// - `recentRemovals`：最近 16 条（只读快照，供三合取判定按 location 匹配）；
/// - `start(onEvent:onRemoval:)`：可选移除回调（主线程投递）。
final class USBHotplugMonitor: ObservableObject {
    private var notifyPort: IONotificationPortRef?
    private var addedIterator: io_iterator_t = 0
    private var removedIterator: io_iterator_t = 0
    private var debouncer = USBHotplugDebouncer()
    private let lock = NSLock()
    private(set) var onEvent: (() -> Void)?
    private var onRemoval: ((USBRemovalSignal) -> Void)?
    private var started = false
    private var recentRemovalStore: [USBRemovalSignal] = []
    private var notificationContexts: [NotificationContext] = []
    /// R11.32A5（Track 1）：原始变化追加订阅（不替换既有 onEvent / onRemoval）。
    private var rawChangeSubscribers: [UUID: () -> Void] = [:]
    /// 最近一次结构化 IOKit 移除（主线程发布）。
    @Published private(set) var lastRemoval: USBRemovalSignal?

    /// 只读快照：最近 16 条 IOUSBHostDevice 移除事实（最新在前）。
    var recentRemovals: [USBRemovalSignal] {
        lock.lock(); defer { lock.unlock() }
        return recentRemovalStore.reversed()
    }

    /// R11.32A5（Track 1）：只追加原始变化订阅，绝不替换既有回调。
    func addRawChangeSubscriber(id: UUID, _ handler: @escaping () -> Void) {
        lock.lock(); defer { lock.unlock() }
        rawChangeSubscribers[id] = handler
    }

    func removeRawChangeSubscriber(id: UUID) {
        lock.lock(); defer { lock.unlock() }
        rawChangeSubscribers[id] = nil
    }

    /// R11.32A5（Track 1）：仅当尚未启动时启动唯一一套通知注册。
    ///
    /// 绝不再创建第二个 `IONotificationPort`；后续其它调用方的 `start`
    /// 只会更新回调（见 `start` 的已启动分支），不会丢失自己的通知。
    func startIfNeeded() {
        lock.lock()
        let alreadyStarted = started
        lock.unlock()
        guard !alreadyStarted else { return }
        start(onEvent: {}, onRemoval: nil)
    }

    func start(
        onEvent: @escaping () -> Void,
        onRemoval: ((USBRemovalSignal) -> Void)? = nil
    ) {
        lock.lock()
        if started {
            // R11.32A5：已启动时只升级回调，绝不重建第二套监听。
            self.onEvent = onEvent
            if let onRemoval { self.onRemoval = onRemoval }
            lock.unlock()
            return
        }
        defer { lock.unlock() }
        self.onEvent = onEvent
        self.onRemoval = onRemoval
        let port = IONotificationPortCreate(kIOMainPortDefault)
        notifyPort = port
        let queue = DispatchQueue(label: "com.mra.usb-hotplug", qos: .utility)
        IONotificationPortSetDispatchQueue(port, queue)
        let callback: IOServiceMatchingCallback = { context, iterator in
            guard let context else { return }
            let box = Unmanaged<NotificationContext>
                .fromOpaque(context).takeUnretainedValue()
            box.monitor?.handle(iterator: iterator, isRemoval: box.isRemoval)
        }
        let addedContext = NotificationContext(
            monitor: self, isRemoval: false)
        let removedContext = NotificationContext(
            monitor: self, isRemoval: true)
        notificationContexts = [addedContext, removedContext]

        let matching = IOServiceMatching("IOUSBHostDevice")
        if IOServiceAddMatchingNotification(
            port, kIOFirstMatchNotification, matching, callback,
            Unmanaged.passUnretained(addedContext).toOpaque(),
            &addedIterator) == KERN_SUCCESS {
            drain(addedIterator, isRemoval: false)
        }
        let removedMatching = IOServiceMatching("IOUSBHostDevice")
        if IOServiceAddMatchingNotification(
            port, kIOTerminatedNotification, removedMatching, callback,
            Unmanaged.passUnretained(removedContext).toOpaque(),
            &removedIterator) == KERN_SUCCESS {
            drain(removedIterator, isRemoval: true)
        }
        started = true
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        if addedIterator != 0 { IOObjectRelease(addedIterator) }
        if removedIterator != 0 { IOObjectRelease(removedIterator) }
        if let notifyPort { IONotificationPortDestroy(notifyPort) }
        addedIterator = 0; removedIterator = 0; notifyPort = nil
        notificationContexts.removeAll()
        started = false
    }

    /// 只读：最近一次移除是否命中指定 USB location（Track B 三合取判定用）。
    func lastRemovalMatches(locationID: String) -> Bool {
        let normalized = Self.normalizedLocation(locationID)
        guard !normalized.isEmpty else { return false }
        return recentRemovals.contains {
            guard let removed = $0.locationID else { return false }
            return removed == normalized
        }
    }

    private func handle(iterator: io_iterator_t, isRemoval: Bool) {
        let removals = drain(iterator, isRemoval: isRemoval)
        lock.lock()
        let accepted = debouncer.accept(at: Date())
        let callback = onEvent
        let removalCallback = onRemoval
        let rawHandlers = Array(rawChangeSubscribers.values)
        lock.unlock()
        if isRemoval, !removals.isEmpty {
            publish(removals: removals, onRemoval: removalCallback)
        }
        if !rawHandlers.isEmpty {
            // R11.32A5（Track 1）：原始变化追加订阅（插入/移除都通知），
            // 由订阅方（USBLinkSpeedCenter）自己做 150ms 尾沿合并。
            DispatchQueue.main.async {
                rawHandlers.forEach { $0() }
            }
        }
        if accepted { DispatchQueue.main.async { callback?() } }
    }

    /// 消费迭代器。移除路径同时读取结构化 locationID（只读属性）。
    @discardableResult
    private func drain(
        _ iterator: io_iterator_t,
        isRemoval: Bool
    ) -> [USBRemovalSignal] {
        var signals: [USBRemovalSignal] = []
        var service = IOIteratorNext(iterator)
        while service != 0 {
            if isRemoval {
                let location = readLocationID(service)
                signals.append(USBRemovalSignal(
                    locationID: location, at: Date()))
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return signals
    }

    private func publish(
        removals: [USBRemovalSignal],
        onRemoval: ((USBRemovalSignal) -> Void)?
    ) {
        lock.lock()
        recentRemovalStore.append(contentsOf: removals)
        if recentRemovalStore.count > 16 {
            recentRemovalStore.removeFirst(recentRemovalStore.count - 16)
        }
        let latest = removals.last
        lock.unlock()
        guard let latest else { return }
        DispatchQueue.main.async { [weak self] in
            self?.lastRemoval = latest
            onRemoval?(latest)
        }
    }

    /// 读取 IORegistry 的 `locationID`（NSNumber 或 4 字节 OSData）。
    private func readLocationID(_ service: io_object_t) -> String? {
        guard let property = IORegistryEntryCreateCFProperty(
            service, "locationID" as CFString,
            kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        if let number = property as? NSNumber {
            return Self.formattedLocation(UInt32(truncating: number))
        }
        if let data = property as? Data, data.count >= 4 {
            let value = data.withUnsafeBytes { raw -> UInt32 in
                raw.loadUnaligned(as: UInt32.self)
            }
            return Self.formattedLocation(value)
        }
        return nil
    }

    static func formattedLocation(_ value: UInt32) -> String {
        String(format: "%08X", value)
    }

    /// USB location 归一化**唯一契约**：委托 `USBTimelineLocationNormalizer`
    ///（`App/Sources/DeviceCapturePrototype/USBConnectionTimeline.swift:41`），
    /// 与 USB 时间线/全景/控制展示共用同一实现，绝不另写一套口径。
    ///
    /// 既有断言（`USBConnectionTimelineTests:228-244`）：
    /// `"01100000"→"01100000"`、`"17825792"→"01100000"`、
    /// `"0x01100000"→"01100000"`、`"0110000A"→"0110000A"`。
    static func normalizedLocation(_ raw: String) -> String {
        USBTimelineLocationNormalizer.normalize(raw) ?? ""
    }

    private final class NotificationContext {
        weak var monitor: USBHotplugMonitor?
        let isRemoval: Bool
        init(monitor: USBHotplugMonitor, isRemoval: Bool) {
            self.monitor = monitor
            self.isRemoval = isRemoval
        }
    }
}
