import Foundation
import IOKit
import IOKit.usb

// R9B.1: a stale coordinator must not publish into a newer model lifetime.
enum DeviceRefreshSnapshotIdentityGate {
    static func accepts(currentToken: UUID?, incomingToken: UUID) -> Bool {
        guard let currentToken else { return false }
        return currentToken == incomingToken
    }
}

// MARK: - Policy

/// Decides whether the coordinator may touch IOKit at all.
///
/// Two independent UI-assessment escape hatches exist:
///
/// * `UI_ONLY_SKIP_IOKIT` — this file is the only reader of that flag. The
///   coordinator skips `IONotificationPortCreate` and *all* matching
///   registrations but keeps the 1 Hz ioreg fallback running, so a UI-only
///   evaluation still observes real devices without entitlement/file-access
///   surprises from IOKit.
/// * `MRA_UI_FIXTURE` / `UIFixture.isActive` — the fixture owns the synthetic
///   device list, so the coordinator neither registers IOKit notifications nor
///   spawns `ioreg` at all.
struct DeviceRefreshPolicy: Equatable, Sendable {

    enum IOKitAvailability: Equatable, Sendable {
        case enabled
        case skippedByEnvironment
        case skippedByUIFixture

        var skipReason: String? {
            switch self {
            case .enabled: return nil
            case .skippedByEnvironment: return "UI_ONLY_SKIP_IOKIT"
            case .skippedByUIFixture: return "MRA_UI_FIXTURE"
            }
        }
    }

    let iOKitAvailability: IOKitAvailability

    init(iOKitAvailability: IOKitAvailability) {
        self.iOKitAvailability = iOKitAvailability
    }

    init(environment: [String: String], uiFixtureIsActive: Bool? = nil) {
        let fixtureActive = uiFixtureIsActive ?? Self.uiFixtureFlag(environment)
        if fixtureActive {
            iOKitAvailability = .skippedByUIFixture
        } else if Self.environmentFlagIsSet(environment["UI_ONLY_SKIP_IOKIT"]) {
            iOKitAvailability = .skippedByEnvironment
        } else {
            iOKitAvailability = .enabled
        }
    }

    /// Production default: also consults `UIFixture.isActive` while on the
    /// main actor so the fixture's synthetic device list can never race a real
    /// ioreg observation.
    @MainActor
    static func current(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> DeviceRefreshPolicy {
        DeviceRefreshPolicy(
            environment: environment,
            uiFixtureIsActive: UIFixture.isActive)
    }

    var usesIOKit: Bool { iOKitAvailability == .enabled }

    /// A UI fixture supplies its own observations; nothing may be polled.
    var observesDevices: Bool { iOKitAvailability != .skippedByUIFixture }

    var usesFallbackPolling: Bool { iOKitAvailability != .skippedByUIFixture }

    var skipReason: String? { iOKitAvailability.skipReason }

    // `MRA_UI_FIXTURE` follows `UIFixture.isActive` exactly: any non-empty
    // value is active, no falsy aliases.
    private static func uiFixtureFlag(_ environment: [String: String]) -> Bool {
        guard let value = environment["MRA_UI_FIXTURE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !value.isEmpty
    }

    // `UI_ONLY_SKIP_IOKIT` is a new, explicitly negatable flag so an explicit
    // `0`/`false`/`off` can keep IOKit enabled for local debugging.
    private static func environmentFlagIsSet(_ raw: String?) -> Bool {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return false
        }
        switch value.lowercased() {
        case "0", "false", "no", "off":
            return false
        default:
            return true
        }
    }
}

// MARK: - Timings

/// Timing contract for the refresh engine. The defaults are the approved
/// production values; tests inject short values so they stay deterministic.
struct DeviceRefreshTimings: Equatable, Sendable {
    /// IOKit arrival/termination coalescing window. Must stay in 80…150 ms.
    var iokitDebounce: TimeInterval
    /// Safety-net polling cadence while IOKit is available.
    var fallbackInterval: TimeInterval
    /// The 1 Hz tick is skipped when an IOKit-triggered read completed within
    /// this window; it must stay below `fallbackInterval`.
    var fallbackBackoff: TimeInterval
    /// Logical termination deadline for one ioreg read. The blocking parser is
    /// intentionally not cancellable (`ObservedDeviceReader` is preserved), so
    /// the coordinator terminates the *generation* and discards the late
    /// result instead of killing the child process behind the reader.
    var readTimeout: TimeInterval

    init(
        iokitDebounce: TimeInterval = 0.12,
        fallbackInterval: TimeInterval = 1.0,
        fallbackBackoff: TimeInterval = 0.8,
        readTimeout: TimeInterval = 2.5
    ) {
        self.iokitDebounce = iokitDebounce
        self.fallbackInterval = fallbackInterval
        self.fallbackBackoff = fallbackBackoff
        self.readTimeout = readTimeout
    }

    static let production = DeviceRefreshTimings()
}

// MARK: - Snapshot types

enum DeviceRefreshTrigger: String, Equatable, Sendable {
    case manual
    case iokitFirstMatch
    case iokitTerminated
    case fallbackTimer
    case followUp

    var isIOKit: Bool {
        self == .iokitFirstMatch || self == .iokitTerminated
    }
}

enum DeviceRefreshReadSource: Equatable, Sendable {
    /// The coordinator's reads go through the preserved
    /// `ObservedDeviceReader.readSnapshot()` parser. This file never parses
    /// ioreg text itself and never replaces the reader.
    case observedDeviceReader
    /// A caller (tests) injected a read closure.
    case injected
}

/// Key-level diff between two successful observations.
///
/// The diff is computed from the stable device key (`ObservedDevice.id`, i.e.
/// ECID when trustworthy, otherwise USB location + mode) and never from array
/// position. `updatedKeys` ignores volatile read metadata such as
/// `observationID` and `identityCapturedAt`.
struct DeviceRefreshDiff: Equatable, Sendable {
    let previousDeviceKeys: [String]
    let addedKeys: [String]
    let removedKeys: [String]
    let retainedKeys: [String]
    let updatedKeys: [String]

    /// A consumer can use this to prove a selected device key survived a
    /// refresh without relying on the array index.
    func keepsSelection(_ key: String?) -> Bool {
        guard let key, !key.isEmpty else { return false }
        return retainedKeys.contains(key)
    }
}

/// One immutable observation handed to the main actor.
struct DeviceRefreshSnapshot: Equatable {
    /// Monotonic coordinator generation. Older snapshots always compare lower.
    let generation: UInt64
    let trigger: DeviceRefreshTrigger
    /// The unchanged `ObservedDeviceReader` snapshot (same type the existing
    /// model's `applyObservationResult` consumes).
    let read: ObservedDeviceReadSnapshot
    /// Successful devices in *stable* order: previously known keys keep their
    /// earlier relative order, new keys append in read order.
    let devices: [ObservedDevice]
    let deviceKeys: [String]
    let diff: DeviceRefreshDiff

    var result: ObservedDeviceReadResult { read.result }
    var batchID: UInt64 { read.batchID }
    var readStartedAt: Date { read.readStartedAt }
    var readCompletedAt: Date { read.readCompletedAt }

    var didFail: Bool {
        if case .failed = read.result { return true }
        return false
    }
}

enum DeviceRefreshIOKitState: Equatable, Sendable {
    case notStarted
    case active
    case degraded(String)
    case unavailable(String)
    case skipped(String)
}

enum DeviceRefreshEvent: Equatable, Sendable {
    case started(ioKit: DeviceRefreshIOKitState)
    case skipped(reason: String)
    case stopped
    case readTimedOut(generation: UInt64)
}

// MARK: - Testable fallback policy

/// Pure policy used by the 1 Hz fallback tick. Kept free of IOKit and clock
/// state so the 800 ms backoff can be asserted without waiting on a timer.
enum DeviceRefreshFallbackPolicy {
    static func suppressesFallbackTick(
        nowUptimeNanoseconds: UInt64,
        lastIOKitRefreshCompletedUptimeNanoseconds: UInt64?,
        backoff: TimeInterval
    ) -> Bool {
        guard let last = lastIOKitRefreshCompletedUptimeNanoseconds else {
            return false
        }
        guard nowUptimeNanoseconds >= last else { return false }
        return nowUptimeNanoseconds - last < backoffNanoseconds(backoff)
    }

    static func backoffNanoseconds(_ backoff: TimeInterval) -> UInt64 {
        guard backoff > 0, backoff.isFinite else { return 0 }
        let nanoseconds = backoff * 1_000_000_000
        guard nanoseconds < Double(UInt64.max) else { return UInt64.max }
        return UInt64(nanoseconds.rounded(.down))
    }
}

// MARK: - IOKit notification abstraction

enum DeviceRefreshNotificationKind: String, CaseIterable, Equatable, Sendable {
    case firstMatch
    case terminated

    /// `kIOFirstMatchNotification` and `kIOTerminatedNotification` are two
    /// distinct registration types with two distinct matching dictionaries.
    var iokitNotificationName: String {
        switch self {
        case .firstMatch: return kIOFirstMatchNotification
        case .terminated: return kIOTerminatedNotification
        }
    }

    var trigger: DeviceRefreshTrigger {
        switch self {
        case .firstMatch: return .iokitFirstMatch
        case .terminated: return .iokitTerminated
        }
    }
}

enum DeviceRefreshNotificationError: Error, Equatable, CustomStringConvertible {
    case portUnavailable
    case unsupportedPort
    case matchingDictionaryUnavailable(kind: DeviceRefreshNotificationKind)
    case registrationFailed(kind: DeviceRefreshNotificationKind, code: Int32)

    var description: String {
        switch self {
        case .portUnavailable:
            return "IONotificationPortCreate returned nil"
        case .unsupportedPort:
            return "notification port is not an IOKitNotificationPort"
        case .matchingDictionaryUnavailable(let kind):
            return "IOServiceMatching returned nil for \(kind.iokitNotificationName)"
        case .registrationFailed(let kind, let code):
            return "IOServiceAddMatchingNotification(\(kind.iokitNotificationName)) failed with \(code)"
        }
    }
}

/// Minimal IOKit surface used by the coordinator. Production uses
/// `IOKitDeviceRefreshNotificationFactory`; tests inject a recording fake to
/// prove the UI-only skip path never creates a port or registers anything.
///
/// All calls happen on the coordinator's dedicated state queue. The
/// coordinator owns the teardown order, so the port/iterator protocols expose
/// the individual primitives instead of one opaque close.
protocol DeviceRefreshNotificationFactory: AnyObject {
    func makeNotificationPort() throws -> any DeviceRefreshNotificationPort

    /// `onNotification` is invoked on `queue` (IOKit delivers its callback
    /// there; a fake must honour the same contract). Implementations must not
    /// share the matching dictionary between the two kinds.
    func makeMatchingIterator(
        port: any DeviceRefreshNotificationPort,
        kind: DeviceRefreshNotificationKind,
        queue: DispatchQueue,
        onNotification: @escaping () -> Void
    ) throws -> any DeviceRefreshNotificationIterator
}

protocol DeviceRefreshNotificationPort: AnyObject {
    func setDispatchQueue(_ queue: DispatchQueue?)
    func destroy()
}

protocol DeviceRefreshNotificationIterator: AnyObject {
    /// Drains every object already queued by the registration and releases it
    /// (`IOIteratorNext` + `IOObjectRelease`). Must be called once right after
    /// registration to arm the notification.
    @discardableResult func drainInitialObjects() -> Int
    /// Releases the iterator (`IOObjectRelease`) exactly once.
    func release()
}

// MARK: - Production IOKit implementation

private final class IOKitNotificationCallbackBox {
    let onNotification: () -> Void

    init(onNotification: @escaping () -> Void) {
        self.onNotification = onNotification
    }

    func drain(_ iterator: io_iterator_t) {
        while true {
            let object = IOIteratorNext(iterator)
            guard object != 0 else { break }
            IOObjectRelease(object)
        }
    }
}

private func deviceRefreshMatchingCallback(
    refCon: UnsafeMutableRawPointer?,
    iterator: io_iterator_t
) {
    guard let refCon else { return }
    let box = Unmanaged<IOKitNotificationCallbackBox>
        .fromOpaque(refCon)
        .takeUnretainedValue()
    // The callback iterator must be drained on every delivery, otherwise the
    // notification stops firing.
    box.drain(iterator)
    box.onNotification()
}

private final class IOKitDeviceRefreshNotificationPort: DeviceRefreshNotificationPort {
    private var rawPort: IONotificationPortRef?

    init(rawPort: IONotificationPortRef) {
        self.rawPort = rawPort
    }

    var handle: IONotificationPortRef? { rawPort }

    func setDispatchQueue(_ queue: DispatchQueue?) {
        guard let rawPort else { return }
        IONotificationPortSetDispatchQueue(rawPort, queue)
    }

    func destroy() {
        guard let rawPort else { return }
        IONotificationPortDestroy(rawPort)
        self.rawPort = nil
    }

    deinit {
        // Safety net only: the coordinator performs the strict explicit order
        // (iterators, then unbind queue, then destroy).
        if let rawPort {
            IONotificationPortSetDispatchQueue(rawPort, nil)
            IONotificationPortDestroy(rawPort)
        }
    }
}

private final class IOKitDeviceRefreshNotificationIterator: DeviceRefreshNotificationIterator {
    private var iterator: io_iterator_t
    /// Keeps the C callback's `refCon` box alive for the lifetime of the
    /// iterator (the box is passed unretained to IOKit).
    private let callbackBox: IOKitNotificationCallbackBox

    init(iterator: io_iterator_t, callbackBox: IOKitNotificationCallbackBox) {
        self.iterator = iterator
        self.callbackBox = callbackBox
    }

    func drainInitialObjects() -> Int {
        guard iterator != 0 else { return 0 }
        var count = 0
        while true {
            let object = IOIteratorNext(iterator)
            guard object != 0 else { break }
            IOObjectRelease(object)
            count += 1
        }
        return count
    }

    func release() {
        guard iterator != 0 else { return }
        IOObjectRelease(iterator)
        iterator = 0
    }

    deinit { release() }
}

/// The only production code path that calls IOKit. Each registration creates a
/// fresh matching dictionary because `IOServiceAddMatchingNotification` takes
/// ownership of it; the first-match and terminated notifications therefore
/// never share state.
final class IOKitDeviceRefreshNotificationFactory: DeviceRefreshNotificationFactory {
    /// Provider class for IOUSBHostDevice notifications.
    static let serviceClass = "IOUSBHostDevice"
    /// `kUSBVendorID` Apple value, i.e. 0x05AC.
    static let appleVendorID = 0x05AC

    func makeNotificationPort() throws -> any DeviceRefreshNotificationPort {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            throw DeviceRefreshNotificationError.portUnavailable
        }
        return IOKitDeviceRefreshNotificationPort(rawPort: port)
    }

    func makeMatchingIterator(
        port: any DeviceRefreshNotificationPort,
        kind: DeviceRefreshNotificationKind,
        queue: DispatchQueue,
        onNotification: @escaping () -> Void
    ) throws -> any DeviceRefreshNotificationIterator {
        guard let iokitPort = port as? IOKitDeviceRefreshNotificationPort,
              let rawPort = iokitPort.handle else {
            throw DeviceRefreshNotificationError.unsupportedPort
        }
        guard let dictionary = Self.makeMatchingDictionary() else {
            throw DeviceRefreshNotificationError.matchingDictionaryUnavailable(kind: kind)
        }
        let box = IOKitNotificationCallbackBox(onNotification: onNotification)
        var iterator: io_iterator_t = 0
        let status = IOServiceAddMatchingNotification(
            rawPort,
            kind.iokitNotificationName,
            dictionary,
            deviceRefreshMatchingCallback,
            Unmanaged.passUnretained(box).toOpaque(),
            &iterator)
        guard status == KERN_SUCCESS, iterator != 0 else {
            if iterator != 0 { IOObjectRelease(iterator) }
            throw DeviceRefreshNotificationError.registrationFailed(
                kind: kind,
                code: Int32(status))
        }
        return IOKitDeviceRefreshNotificationIterator(
            iterator: iterator,
            callbackBox: box)
    }

    private static func makeMatchingDictionary() -> NSMutableDictionary? {
        guard let matching = IOServiceMatching(serviceClass) else { return nil }
        let dictionary = matching as NSMutableDictionary
        dictionary[kUSBVendorID] = NSNumber(value: appleVendorID)
        return dictionary
    }
}

// MARK: - Coordinator

/// Background USB observation coordinator.
///
/// Behaviour contract:
///
/// * IOKit `kIOFirstMatchNotification` and `kIOTerminatedNotification` are
///   registered separately (two matching dictionaries, both filtered to
///   `kUSBVendorID == 0x05AC`) on a dedicated serial `DispatchQueue`. The main
///   run loop is never touched.
/// * Both `io_iterator_t` values stay alive until `stop()`, where the strict
///   teardown order is: release both iterators, `IONotificationPortSetDispatchQueue(port, nil)`,
///   `IONotificationPortDestroy(port)`.
/// * Exactly one `ObservedDeviceReader.readSnapshot()` may run at a time. A
///   request that arrives mid-read raises a follow-up flag instead of starting
///   a second `ioreg`.
/// * IOKit wakeups are coalesced for 80…150 ms. A 1 Hz fallback tick covers
///   missed notifications and is suppressed when an IOKit-triggered read
///   completed within the last 800 ms.
/// * Every read runs off the main thread and is protected by a 2…3 s logical
///   timeout. The blocking parser is preserved (see `ObservedDeviceReader`), so
///   the timeout invalidates the read generation; a late result is discarded
///   and a follow-up read is scheduled.
/// * Every published snapshot is an immutable value delivered on the main
///   queue, carries a monotonic generation, and is ordered by stable device key
///   so a UI selection never drifts because of a transient read-order change.
final class DeviceRefreshCoordinator {

    // MARK: Public configuration

    let policy: DeviceRefreshPolicy
    let timings: DeviceRefreshTimings
    /// Where `readHandler` comes from. Production must stay
    /// `.observedDeviceReader`.
    let readSource: DeviceRefreshReadSource

    /// Immutable successful/failed observation delivered on the main actor.
    /// Assign before `start()`.
    var onSnapshot: (@MainActor (DeviceRefreshSnapshot) -> Void)?
    /// Lifecycle/diagnostic events delivered on the main actor.
    var onEvent: (@MainActor (DeviceRefreshEvent) -> Void)?

    // MARK: Concurrency

    /// Per-instance queue key; a shared static key would make one
    /// coordinator's queue look like another coordinator's state queue.
    private let stateQueueSpecific = DispatchSpecificKey<UInt8>()

    /// Dedicated serial queue: all coordinator state and every IOKit callback.
    private let stateQueue: DispatchQueue
    /// Dedicated serial read queue: only one blocking `ioreg` snapshot at a
    /// time, and never on the main thread.
    private let readQueue: DispatchQueue

    private let factory: any DeviceRefreshNotificationFactory
    private let readHandler: () -> ObservedDeviceReadSnapshot
    private let nowUptimeNanoseconds: () -> UInt64

    // MARK: State (stateQueue-confined unless noted)

    private var started = false
    private var iokitRuntimeState: DeviceRefreshIOKitState = .notStarted

    /// Monotonic generation. Incremented when a read starts and whenever a
    /// read is logically invalidated (timeout/stop/restart).
    private var generation: UInt64 = 0

    private var readInFlight = false
    private var activeReadGeneration: UInt64?
    private var activeReadTrigger: DeviceRefreshTrigger?
    private var followUpRequested = false

    private var notificationPort: (any DeviceRefreshNotificationPort)?
    private var firstMatchIterator: (any DeviceRefreshNotificationIterator)?
    private var terminatedIterator: (any DeviceRefreshNotificationIterator)?

    private var fallbackTimer: DispatchSourceTimer?
    private var debounceWorkItem: DispatchWorkItem?
    private var readTimeoutWorkItem: DispatchWorkItem?

    private var lastIOKitRefreshCompletedUptime: UInt64?
    private var lastDeviceKeys: [String] = []
    private var lastDeviceByKey: [String: ObservedDevice] = [:]

    // MARK: Init

    init(
        policy: DeviceRefreshPolicy,
        factory: any DeviceRefreshNotificationFactory = IOKitDeviceRefreshNotificationFactory(),
        readHandler: (() -> ObservedDeviceReadSnapshot)? = nil,
        timings: DeviceRefreshTimings = .production,
        nowUptimeNanoseconds: @escaping () -> UInt64 = {
            DispatchTime.now().uptimeNanoseconds
        }
    ) {
        self.policy = policy
        self.factory = factory
        self.timings = timings
        self.nowUptimeNanoseconds = nowUptimeNanoseconds
        if let readHandler {
            self.readHandler = readHandler
            self.readSource = .injected
        } else {
            // Same call the existing DeviceControlModel loop used; the parser
            // itself is untouched.
            self.readHandler = { ObservedDeviceReader.readSnapshot() }
            self.readSource = .observedDeviceReader
        }
        self.stateQueue = DispatchQueue(
            label: "com.mra.devicerefresh.state",
            qos: .utility)
        self.readQueue = DispatchQueue(
            label: "com.mra.devicerefresh.ioreg",
            qos: .utility)
        stateQueue.setSpecific(key: stateQueueSpecific, value: 1)
    }

    /// Production default: reads `UI_ONLY_SKIP_IOKIT` and `UIFixture.isActive`
    /// through `DeviceRefreshPolicy.current()`.
    @MainActor
    convenience init() {
        self.init(policy: DeviceRefreshPolicy.current())
    }

    deinit {
        if DispatchQueue.getSpecific(key: stateQueueSpecific) != nil {
            teardownLocked()
        } else if started {
            stateQueue.sync { teardownLocked() }
        }
    }

    // MARK: Thread-safe public surface

    var isRunning: Bool {
        onStateQueue { started }
    }

    var ioKitState: DeviceRefreshIOKitState {
        onStateQueue { iokitRuntimeState }
    }

    /// Starts IOKit observation and the 1 Hz fallback. Synchronous setup runs
    /// on the dedicated state queue, never on the main run loop. Calling it
    /// twice is a no-op.
    func start(initialRefresh: Bool = true) {
        onStateQueue {
            guard !self.started else { return }
            guard self.policy.observesDevices else {
                let reason = self.policy.skipReason ?? "observation disabled"
                self.iokitRuntimeState = .skipped(reason)
                self.publishEvent(.skipped(reason: reason))
                return
            }
            self.started = true
            self.generation &+= 1
            if self.policy.usesIOKit {
                self.iokitRuntimeState = self.installIOKitLocked()
            } else {
                self.iokitRuntimeState = .skipped(
                    self.policy.skipReason ?? "IOKit disabled")
            }
            self.startFallbackTimerLocked()
            self.publishEvent(.started(ioKit: self.iokitRuntimeState))
            if initialRefresh {
                self.requestReadLocked(trigger: .manual)
            }
        }
    }

    /// Stops timers and releases IOKit resources in the strict approved order.
    func stop() {
        onStateQueue { self.teardownLocked() }
    }

    /// Requests an observation. IOKit-triggered requests are debounced;
    /// manual/fallback requests run immediately (subject to single flight).
    func requestRefresh(trigger: DeviceRefreshTrigger = .manual) {
        onStateQueue {
            guard self.started else { return }
            if trigger.isIOKit {
                self.scheduleDebouncedIOKitRefreshLocked(trigger: trigger)
            } else {
                self.requestReadLocked(trigger: trigger)
            }
        }
    }

    // MARK: IOKit installation

    private func installIOKitLocked() -> DeviceRefreshIOKitState {
        let port: any DeviceRefreshNotificationPort
        do {
            port = try factory.makeNotificationPort()
        } catch {
            return .unavailable(describe(error))
        }
        notificationPort = port
        // Register on the dedicated queue, never the main run loop.
        port.setDispatchQueue(stateQueue)

        var failures: [String] = []
        for kind in DeviceRefreshNotificationKind.allCases {
            do {
                let iterator = try factory.makeMatchingIterator(
                    port: port,
                    kind: kind,
                    queue: stateQueue,
                    onNotification: { [weak self] in
                        self?.notificationArrived(kind)
                    })
                // Drain the initial population so the notification is armed
                // and every returned object is released.
                iterator.drainInitialObjects()
                switch kind {
                case .firstMatch: firstMatchIterator = iterator
                case .terminated: terminatedIterator = iterator
                }
            } catch {
                failures.append(describe(error))
            }
        }

        if failures.isEmpty { return .active }
        if firstMatchIterator == nil && terminatedIterator == nil {
            return .unavailable(failures.joined(separator: "; "))
        }
        return .degraded(failures.joined(separator: "; "))
    }

    private func notificationArrived(_ kind: DeviceRefreshNotificationKind) {
        // IOKit already delivers on stateQueue; async keeps a fake factory that
        // fires from an arbitrary thread serialized as well.
        stateQueue.async { [weak self] in
            guard let self, self.started else { return }
            self.scheduleDebouncedIOKitRefreshLocked(trigger: kind.trigger)
        }
    }

    private func scheduleDebouncedIOKitRefreshLocked(trigger: DeviceRefreshTrigger) {
        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.started else { return }
            self.debounceWorkItem = nil
            self.requestReadLocked(trigger: trigger)
        }
        debounceWorkItem = work
        stateQueue.asyncAfter(
            deadline: .now() + timings.iokitDebounce,
            execute: work)
    }

    // MARK: Fallback timer

    private func startFallbackTimerLocked() {
        guard policy.usesFallbackPolling, fallbackTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: stateQueue)
        timer.schedule(
            deadline: .now() + timings.fallbackInterval,
            repeating: timings.fallbackInterval,
            leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.handleFallbackTickLocked(
                nowUptimeNanoseconds: self.nowUptimeNanoseconds())
        }
        timer.resume()
        fallbackTimer = timer
    }

    private func handleFallbackTickLocked(nowUptimeNanoseconds now: UInt64) {
        guard started else { return }
        guard !DeviceRefreshFallbackPolicy.suppressesFallbackTick(
            nowUptimeNanoseconds: now,
            lastIOKitRefreshCompletedUptimeNanoseconds: lastIOKitRefreshCompletedUptime,
            backoff: timings.fallbackBackoff) else {
            return
        }
        requestReadLocked(trigger: .fallbackTimer)
    }

    // MARK: Read engine

    private func requestReadLocked(trigger: DeviceRefreshTrigger) {
        guard started else { return }
        guard !readInFlight else {
            // Single flight: never start a second ioreg; remember the request.
            followUpRequested = true
            return
        }
        generation &+= 1
        let readGeneration = generation
        readInFlight = true
        activeReadGeneration = readGeneration
        activeReadTrigger = trigger
        scheduleReadTimeoutLocked(generation: readGeneration)

        let handler = readHandler
        readQueue.async { [weak self] in
            // R11.32A：记录本次读数的单调时钟起止区间（Wave 2 冲突仲裁只认这个，
            // 不看墙钟；BatchID 与读数快照同源）。读取失败同样有区间。
            let readStartNs = MonotonicClock.nowNanoseconds()
            var snapshot = handler()
            let readEndNs = MonotonicClock.nowNanoseconds()
            if snapshot.monotonicInterval == nil {
                snapshot.monotonicInterval = MonotonicSampleInterval(
                    startNs: readStartNs,
                    endNs: readEndNs,
                    batchID: snapshot.batchID)
            }
            guard let self else { return }
            self.enqueueOnStateQueue { [weak self] in
                self?.completeReadLocked(snapshot, generation: readGeneration)
            }
        }
    }

    private func scheduleReadTimeoutLocked(generation readGeneration: UInt64) {
        readTimeoutWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.handleReadTimeoutLocked(generation: readGeneration)
        }
        readTimeoutWorkItem = work
        stateQueue.asyncAfter(
            deadline: .now() + timings.readTimeout,
            execute: work)
    }

    private func handleReadTimeoutLocked(generation readGeneration: UInt64) {
        guard started,
              readInFlight,
              activeReadGeneration == readGeneration else { return }
        // Logically terminate the read. The blocking ObservedDeviceReader call
        // cannot be cancelled without changing the reader, so its eventual
        // output is discarded by the generation check and a follow-up is
        // queued. Physical single-flight is preserved: no second ioreg starts
        // until the first call returns.
        generation &+= 1
        followUpRequested = true
        publishEvent(.readTimedOut(generation: readGeneration))
    }

    private func completeReadLocked(
        _ snapshot: ObservedDeviceReadSnapshot,
        generation readGeneration: UInt64
    ) {
        guard readInFlight, activeReadGeneration == readGeneration else { return }
        readInFlight = false
        activeReadGeneration = nil
        readTimeoutWorkItem?.cancel()
        readTimeoutWorkItem = nil

        guard started else { return }

        let trigger = activeReadTrigger ?? .manual
        activeReadTrigger = nil

        if readGeneration != generation {
            // Timed out or invalidated while in flight.
            startFollowUpIfNeededLocked()
            return
        }

        if trigger.isIOKit {
            lastIOKitRefreshCompletedUptime = nowUptimeNanoseconds()
        }
        publishReadResultLocked(
            snapshot,
            trigger: trigger,
            generation: readGeneration)
        startFollowUpIfNeededLocked()
    }

    private func startFollowUpIfNeededLocked() {
        guard followUpRequested, started else { return }
        followUpRequested = false
        // The follow-up reflects the newest state, so a pending debounce for
        // the same window is redundant.
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        requestReadLocked(trigger: .followUp)
    }

    // MARK: Stable ordering and publishing

    private func publishReadResultLocked(
        _ read: ObservedDeviceReadSnapshot,
        trigger: DeviceRefreshTrigger,
        generation: UInt64
    ) {
        switch read.result {
        case .success(let devices):
            let (orderedDevices, keys, diff) = stableOrderLocked(devices)
            lastDeviceKeys = keys
            lastDeviceByKey = Self.deviceMap(orderedDevices)
            publishSnapshot(DeviceRefreshSnapshot(
                generation: generation,
                trigger: trigger,
                read: read,
                devices: orderedDevices,
                deviceKeys: keys,
                diff: diff))
        case .failed:
            // A failed read must not clear the stable order or report
            // removals; the `.failed` result tells the consumer that the
            // observation itself failed. This is what keeps a selection from
            // drifting on a transient ioreg error.
            let diff = DeviceRefreshDiff(
                previousDeviceKeys: lastDeviceKeys,
                addedKeys: [],
                removedKeys: [],
                retainedKeys: lastDeviceKeys,
                updatedKeys: [])
            publishSnapshot(DeviceRefreshSnapshot(
                generation: generation,
                trigger: trigger,
                read: read,
                devices: [],
                deviceKeys: [],
                diff: diff))
        }
    }

    private func stableOrderLocked(
        _ devices: [ObservedDevice]
    ) -> ([ObservedDevice], [String], DeviceRefreshDiff) {
        var devicesByKey: [String: [ObservedDevice]] = [:]
        var readOrderKeys: [String] = []
        for device in devices {
            if devicesByKey[device.id] == nil { readOrderKeys.append(device.id) }
            devicesByKey[device.id, default: []].append(device)
        }

        var orderedKeys: [String] = []
        var seen = Set<String>()
        // Known keys keep their previous relative order regardless of how the
        // ioreg tree happened to enumerate them this time.
        for key in lastDeviceKeys where devicesByKey[key] != nil && !seen.contains(key) {
            orderedKeys.append(key)
            seen.insert(key)
        }
        for key in readOrderKeys where !seen.contains(key) {
            orderedKeys.append(key)
            seen.insert(key)
        }

        let orderedDevices = orderedKeys.flatMap { devicesByKey[$0] ?? [] }
        let previousSet = Set(lastDeviceKeys)
        let currentSet = Set(orderedKeys)
        let added = orderedKeys.filter { !previousSet.contains($0) }
        let removed = lastDeviceKeys.filter { !currentSet.contains($0) }
        let retained = lastDeviceKeys.filter { currentSet.contains($0) }
        let updated = orderedKeys.filter { key in
            guard let previous = lastDeviceByKey[key],
                  let current = devicesByKey[key]?.first else { return false }
            return previous.deviceRefreshStableFingerprint
                != current.deviceRefreshStableFingerprint
        }
        let diff = DeviceRefreshDiff(
            previousDeviceKeys: lastDeviceKeys,
            addedKeys: added,
            removedKeys: removed,
            retainedKeys: retained,
            updatedKeys: updated)
        return (orderedDevices, orderedKeys, diff)
    }

    private static func deviceMap(_ devices: [ObservedDevice]) -> [String: ObservedDevice] {
        var map: [String: ObservedDevice] = [:]
        for device in devices where map[device.id] == nil {
            map[device.id] = device
        }
        return map
    }

    private func publishSnapshot(_ snapshot: DeviceRefreshSnapshot) {
        guard let handler = onSnapshot else { return }
        // Main queue is the MainActor executor; FIFO keeps generation order.
        DispatchQueue.main.async {
            MainActor.assumeIsolated { handler(snapshot) }
        }
    }

    private func publishEvent(_ event: DeviceRefreshEvent) {
        guard let handler = onEvent else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { handler(event) }
        }
    }

    // MARK: Teardown

    private func teardownLocked() {
        let wasStarted = started
        started = false
        generation &+= 1
        fallbackTimer?.cancel()
        fallbackTimer = nil
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        readTimeoutWorkItem?.cancel()
        readTimeoutWorkItem = nil
        followUpRequested = false

        // R9B.1 strict teardown order: unbind the callback queue first so no
        // refcon callback can be delivered after release, then release both
        // iterators, then destroy the notification port.
        notificationPort?.setDispatchQueue(nil)
        firstMatchIterator?.release()
        firstMatchIterator = nil
        terminatedIterator?.release()
        terminatedIterator = nil
        notificationPort?.destroy()
        notificationPort = nil

        iokitRuntimeState = .notStarted
        if wasStarted {
            publishEvent(.stopped)
        }
    }

    // MARK: Queue helpers

    @discardableResult
    private func onStateQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: stateQueueSpecific) != nil {
            return body()
        }
        return stateQueue.sync(execute: body)
    }

    private func enqueueOnStateQueue(_ body: @escaping () -> Void) {
        stateQueue.async(execute: body)
    }

    private func describe(_ error: Error) -> String {
        if let notificationError = error as? DeviceRefreshNotificationError {
            return notificationError.description
        }
        return String(describing: error)
    }
}

// MARK: - Stable fingerprint

fileprivate extension ObservedDevice {
    /// Fields that describe the device observation itself. Volatile read
    /// metadata (`observationID`, `identityCapturedAt`) is deliberately
    /// excluded so an unchanged device does not look "updated" on every read.
    var deviceRefreshStableFingerprint: String {
        [
            id,
            ecid ?? "",
            mode.rawValue,
            locationID,
            product,
            serial,
            modelIdentifier ?? "",
            modelIsCandidate ? "candidate" : "confirmed",
            modelCandidates.joined(separator: ","),
            modelFieldsConflict ? "conflict" : "consistent",
            chipID.map(String.init) ?? "",
            boardID.map(String.init) ?? "",
            hardwareCode ?? "",
            vendorID.map(String.init) ?? "",
            productID.map(String.init) ?? "",
            hubName ?? "",
            topologyPath ?? "",
            productType ?? "",
            explicitMachineIdentifierRaw ?? "",
            registryID ?? ""
        ].joined(separator: "\u{1F}")
    }
}
