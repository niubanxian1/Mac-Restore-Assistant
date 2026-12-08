import AppKit
import Foundation

/// Read-only identity enrichment for normal USB Macs.
///
/// The USB node for a booted Mac exposes only `USB Product Name = Mac`; it
/// does not expose `Mac16,13`. Apple Configurator's `cfgutil list` does expose
/// `Type` plus ECID/Location. The query is optional display enrichment: it runs
/// off the main actor, at most once per 30 seconds per unknown ECID/location, and never blocks
/// port observation or a send path.
enum TargetModelReadOnlyResolver {
    static let source = "cfgutil list（只读枚举）"

    struct Hint: Equatable {
        let modelIdentifier: String
        let ecid: String?
        let locationID: String?
        var bootedState: String? = nil
    }

    private static let lock = NSLock()
    private static var cachedHints: [Hint] = []
    private static var queriedIdentities: [String: Date] = [:]
    private static var unresolvedAttempts: [String: Int] = [:]
    /// 稳态退避：首次失败 120s，之后指数退避封顶 300s（不再 30s 打扰 Configurator）。
    static let firstRetryInterval: TimeInterval = 120
    static let maximumRetryInterval: TimeInterval = 300
    private static var queryInFlight = false
    /// 退出清理：置位后在飞结果丢弃，后续空闲枚举一律拒绝。
    private static var shutdownRequested = false
    /// 测试缝合：只读 cfgutil 路径与超时；生产 nil。
    static var cfgutilPathOverride: String?
    static var processTimeoutOverride: TimeInterval?
    /// 测试缝合：默认 nil → 读真实 NSRunningApplication；resetForTesting 注入 false。
    static var configuratorRunningProviderForTesting: (() -> Bool)?

    /// Synchronous display-only merge with hints already in hand. This is what
    /// observation uses; it never spawns `cfgutil`.
    static func enrich(_ devices: [ObservedDevice], hints providedHints: [Hint]? = nil) -> [ObservedDevice] {
        guard devices.contains(where: { $0.modelIdentifier == nil }) else { return devices }
        let hints = providedHints ?? currentHints()
        guard !hints.isEmpty else { return devices }
        return devices.map { device in
            var device = device
            if device.productID == 0x1881 {
                let matches: [Hint]
                if let deviceECID = device.ecid, !deviceECID.isEmpty {
                    matches = hints.filter {
                        $0.ecid?.caseInsensitiveCompare(deviceECID) == .orderedSame
                    }
                } else {
                    matches = hints.filter {
                        $0.locationID?.caseInsensitiveCompare(device.locationID) == .orderedSame
                    }
                }
                if matches.count == 1, let hint = matches.first {
                    if device.ecid == nil || device.ecid?.isEmpty == true,
                       let hintECID = hint.ecid, !hintECID.isEmpty {
                        device.ecid = hintECID
                    }
                    // Apply the probed cache state regardless of whether the
                    // observation already carried its own ECID.
                    if let state = hint.bootedState?.uppercased() {
                        if state == "DFU" { device.mode = .dfu }
                        else if state == "RECOVERY" { device.mode = .recovery }
                    }
                    device.cfgutilModelIdentifier = hint.modelIdentifier
                }
            }
            guard device.modelIdentifier == nil else { return device }
            // If the observation has an ECID, only an ECID match may supply a
            // model. A stale location hint must never follow a different ECID.
            let hint: Hint?
            let locationOnly: Bool
            if let deviceECID = device.ecid, !deviceECID.isEmpty {
                hint = hints.first { hint in
                    guard let hintECID = hint.ecid, !hintECID.isEmpty else { return false }
                    return hintECID.caseInsensitiveCompare(deviceECID) == .orderedSame
                }
                locationOnly = false
            } else {
                // Normal-boot Mac USB nodes often omit ECID while cfgutil
                // reports it. Accept a location match only when it is unique;
                // ambiguous or stale-looking locations remain unresolved.
                let locationMatches = hints.filter { hint in
                    hint.locationID?.caseInsensitiveCompare(device.locationID) == .orderedSame
                }
                hint = locationMatches.count == 1 ? locationMatches[0] : nil
                locationOnly = hint != nil
            }
            guard let hint else { return device }
            var copy = device
            let resolved = MacIdentityResolver.resolve(
                observation: MacIdentityObservation(
                    observationID: device.observationID,
                    connectionGeneration: device.connectionGeneration,
                    capturedAt: Date(),
                    mode: device.mode.title,
                    currentECID: device.ecid,
                    explicitMachineIdentifier: device.explicitMachineIdentifierRaw,
                    productType: device.productType,
                    hardwareCode: device.hardwareCode,
                    cpid: device.chipID,
                    bdid: device.boardID,
                    cfgutilModelIdentifier: hint.modelIdentifier,
                    cfgutilECID: hint.ecid,
                    cfgutilLocationMatched: locationOnly,
                    historicalHint: device.identityResolution?.historicalHint))
            copy.identityResolution = resolved
            copy.identityCapturedAt = Date()
            copy.cfgutilModelIdentifier = hint.modelIdentifier
            copy.cfgutilECID = hint.ecid
            copy.cfgutilLocationMatched = locationOnly
            copy.modelIdentifier = resolved.primaryModelIdentifier
            copy.modelSource = resolved.sourceSummary.isEmpty
                ? nil : resolved.sourceSummary.joined(separator: "\n")
            copy.modelIsCandidate = resolved.state == .candidates
            copy.modelCandidates = (
                resolved.state == .candidates || resolved.state == .conflict
            ) ? resolved.modelIdentifiers : []
            copy.modelFieldsConflict = resolved.state == .conflict
            if copy.chipID == nil && copy.boardID == nil,
               let model = copy.modelIdentifier,
               MacIdentityCatalog.builtIn.hardware(forModelIdentifier: model).count == 1,
               let hardware = MacIdentityCatalog.builtIn.hardware(forModelIdentifier: model).first {
                copy.chipID = hardware.cpid
                copy.boardID = hardware.bdid
                copy.hardwareCode = hardware.hardwareCode
                copy.productType = copy.productType ?? hardware.productType
            }
            return copy
        }
    }

    /// Mark an unknown device for one background cfgutil query. Returns false
    /// when a query is already in flight, when this identity was already
    /// queried, or when no unknown device exists. No polling is introduced.
    ///
    /// P1-7：Apple Configurator 正在运行时不发起任何空闲枚举；稳态失败按
    /// 120→240→300s 退避，绝不 30s 一次干扰原版 Configurator。
    static func shouldStartQuery(for devices: [ObservedDevice], now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !shutdownRequested, !queryInFlight else { return false }
        guard !appleConfiguratorIsRunning(now: now) else { return false }
        let unknown = devices.filter { $0.modelIdentifier == nil }
        let due = unknown.filter { device in
            let key = identityKey(device)
            guard let last = queriedIdentities[key] else { return true }
            let attempts = unresolvedAttempts[key, default: 0]
            let exponent = Double(max(0, attempts - 1))
            let interval = min(
                firstRetryInterval * pow(2, exponent),
                maximumRetryInterval)
            return now.timeIntervalSince(last) >= interval
        }
        guard !due.isEmpty else { return false }
        let keys = Set(due.map(identityKey))
        for key in keys { queriedIdentities[key] = now }
        pendingQueryIdentities = keys
        queryInFlight = true
        return true
    }

    private static var pendingQueryIdentities: Set<String> = []
    private static var configuratorRunningCache: (checkedAt: Date, running: Bool)?

    /// 只读进程检测；2s 缓存，避免每次心跳都启动 AppKit 查询。
    private static func appleConfiguratorIsRunning(now: Date) -> Bool {
        if configuratorRunningProviderForTesting == nil,
           let cache = configuratorRunningCache,
           now.timeIntervalSince(cache.checkedAt) < 2 {
            return cache.running
        }
        let running = configuratorRunningProviderForTesting?()
            ?? !NSRunningApplication.runningApplications(
                withBundleIdentifier: ConfiguratorKnownLocations.bundleIdentifier).isEmpty
        configuratorRunningCache = (now, running)
        return running
    }

    /// Run one read-only enumeration off the main actor. A missing binary,
    /// a timeout, or an empty result simply leaves models unresolved.
    ///
    /// P1-7：只对「当前展示且未知」的单一 ECID 探测 bootedState，绝不再对
    /// 全部 hints 串行 `get bootedState`。
    static func refreshHints(probeECID: String? = nil) async -> [Hint] {
        let fresh = await Task.detached(priority: .utility) {
            readCfgutil(probeECID: probeECID)
        }.value
        lock.lock()
        if shutdownRequested {
            queryInFlight = false
            lock.unlock()
            return []
        }
        cachedHints = fresh
        // 仍未解析的身份记录一次失败，用于 120→300s 退避。
        let resolvedECIDs = Set(fresh.compactMap { $0.ecid?.uppercased() })
        let resolvedLocations = Set(fresh.compactMap { $0.locationID?.uppercased() })
        for key in pendingQueryIdentities {
            let resolved = key.hasPrefix("ecid:")
                ? resolvedECIDs.contains(String(key.dropFirst(5)))
                : resolvedLocations.contains(String(key.dropFirst(4)))
            if resolved {
                unresolvedAttempts.removeValue(forKey: key)
            } else {
                unresolvedAttempts[key, default: 0] += 1
            }
        }
        pendingQueryIdentities = []
        queryInFlight = false
        lock.unlock()
        return fresh
    }

    static func finishQueryForTesting(hints: [Hint]) {
        lock.lock()
        cachedHints = hints
        queryInFlight = false
        pendingQueryIdentities = []
        configuratorRunningCache = nil
        lock.unlock()
    }

    static func resetForTesting() {
        lock.lock()
        cachedHints = []
        queriedIdentities = [:]
        unresolvedAttempts = [:]
        pendingQueryIdentities = []
        configuratorRunningCache = nil
        queryInFlight = false
        shutdownRequested = false
        cfgutilPathOverride = nil
        processTimeoutOverride = nil
        configuratorRunningProviderForTesting = { false }
        lock.unlock()
    }

    /// P1-6：App 退出清理。置位后拒绝新的空闲枚举，在飞结果直接丢弃。
    static func shutdown() {
        lock.lock()
        shutdownRequested = true
        queryInFlight = false
        pendingQueryIdentities = []
        configuratorRunningCache = nil
        lock.unlock()
    }

    static func currentHints() -> [Hint] {
        lock.lock()
        defer { lock.unlock() }
        return cachedHints
    }

    /// Record a one-shot `bootedState` probe result into the hint cache so the
    /// synchronous `enrich` merge sees it on the next observation refresh.
    ///
    /// The probe only runs inside an active DFU observation window. When the
    /// ECID already has a cached hint, only that field is updated. When it does
    /// not, the complete list is re-read outside the lock (a failed read never
    /// wipes hints that already resolved models), then merged under the lock.
    static func updateCachedBootedState(ecid: String, state: String?) {
        let wantedECID = ecid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wantedECID.isEmpty else { return }
        guard let newState = state?.trimmingCharacters(in: .whitespacesAndNewlines),
              !newState.isEmpty else { return }

        lock.lock()
        if let index = cachedHints.firstIndex(where: {
            guard let hintECID = $0.ecid, !hintECID.isEmpty else { return false }
            return ecidMatches(hintECID, wantedECID)
        }) {
            cachedHints[index].bootedState = newState
            lock.unlock()
            return
        }
        lock.unlock()

        // No cached hint for this ECID yet. `readCfgutil` spawns processes and
        // must never run under `lock`, or every other cache reader waits on an
        // external tool.
        let fresh = readCfgutil()
        lock.lock()
        if fresh.isEmpty {
            // A missing binary, a timeout, or an empty list must not erase
            // hints that are still the best display-only identity available.
            lock.unlock()
            return
        }
        var merged = fresh
        for index in merged.indices {
            guard let hintECID = merged[index].ecid, !hintECID.isEmpty,
                  ecidMatches(hintECID, wantedECID) else { continue }
            merged[index].bootedState = newState
        }
        cachedHints = merged
        lock.unlock()
    }

    /// Compare ECIDs in their canonical 16-hex form so `0x…` and bare forms of
    /// the same ECID are one identity.
    private static func ecidMatches(_ lhs: String, _ rhs: String) -> Bool {
        if let left = ECIDIdentity(hex: lhs)?.canonicalHex,
           let right = ECIDIdentity(hex: rhs)?.canonicalHex {
            return left == right
        }
        return lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }

    static func parse(_ text: String) -> [Hint] {
        let pattern = #"Type:\s*([^\t\r\n]+).*?ECID:\s*(0x[0-9A-Fa-f]+|[0-9A-Fa-f]+).*?Location:\s*(0x[0-9A-Fa-f]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        var hints: [Hint] = []
        for line in text.split(separator: "\n") {
            let string = String(line)
            let range = NSRange(string.startIndex..<string.endIndex, in: string)
            guard let match = regex.firstMatch(in: string, options: [], range: range),
                  let typeRange = Range(match.range(at: 1), in: string),
                  let ecidRange = Range(match.range(at: 2), in: string),
                  let locationRange = Range(match.range(at: 3), in: string) else { continue }
            let type = String(string[typeRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let model = TargetModelCatalog.identifier(from: type) else { continue }
            let ecid = ECIDIdentity(hex: String(string[ecidRange]))?.canonicalHex
            let locationRaw = String(string[locationRange])
            let hex = locationRaw.lowercased().hasPrefix("0x") ? String(locationRaw.dropFirst(2)) : locationRaw
            let location = Int(hex, radix: 16).map { String(format: "%08X", $0) }
            hints.append(Hint(modelIdentifier: model, ecid: ecid, locationID: location))
        }
        return hints
    }

    nonisolated static func cfgutilECIDArgument(_ ecid: String) -> String {
        if ecid.lowercased().hasPrefix("0x") { return ecid }
        return "0x" + ecid
    }

    private static func identityKey(_ device: ObservedDevice) -> String {
        if let ecid = device.ecid, !ecid.isEmpty { return "ecid:\(ecid.uppercased())" }
        return "loc:\(device.locationID)"
    }

    /// P1-7：只做一次 `cfgutil list`；只有显式传入的单一未知 ECID 才补一次
    /// `get bootedState`，绝不遍历全部 hints。
    @discardableResult
    static func readCfgutil(probeECID: String? = nil) -> [Hint] {
        let candidates = [
            "/usr/local/bin/cfgutil",
            "/Applications/Apple Configurator.app/Contents/MacOS/cfgutil",
        ]
        guard let path = cfgutilPathOverride
            ?? candidates.first(where: {
                FileManager.default.isExecutableFile(atPath: $0) }) else { return [] }
        // R11.31.18：与 DeviceObserver 共用硬超时进程入口；超时/退出均
        // SIGKILL 回收且不阻塞线程，避免退出 MRA 时残留 cfgutil 子进程。
        let run = ObservedDeviceReader.runProcessWithHardTimeout(
            executable: URL(fileURLWithPath: path),
            arguments: ["list"],
            timeout: processTimeoutOverride ?? 4)
        guard !run.timedOut, run.exitCode == 0,
              let text = String(data: run.stdout, encoding: .utf8) else { return [] }
        var hints = parse(text)
        if let probeECID, !probeECID.isEmpty,
           let index = hints.firstIndex(where: {
               guard let hintECID = $0.ecid else { return false }
               return ecidMatches(hintECID, probeECID)
           }),
           let hintECID = hints[index].ecid {
            hints[index].bootedState = bootedState(
                ecid: hintECID, cfgutilPath: path)
        }
        return hints
    }

    /// One-shot recheck used only inside an active DFU observation window.
    static func bootedStateForActiveWatch(ecid: String) async -> String? {
        lock.lock()
        let already = queryInFlight
        if !already { queryInFlight = true }
        lock.unlock()
        guard !already else { return nil }
        defer {
            lock.lock(); queryInFlight = false; lock.unlock()
        }
        let candidates = [
            "/usr/local/bin/cfgutil",
            "/Applications/Apple Configurator.app/Contents/MacOS/cfgutil",
        ]
        guard let path = candidates.first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        }) else { return nil }
        let state = await Task.detached(priority: .utility) {
            bootedState(ecid: ecid, cfgutilPath: path)
        }.value
        // P1: the probe only helps if the next `enrich` merge can see it. Without
        // this write-back a DFU device stayed `.connected` until a full refresh.
        if let state, !state.isEmpty {
            updateCachedBootedState(ecid: ecid, state: state)
        }
        return state
    }

    private static func bootedState(ecid: String, cfgutilPath: String) -> String? {
        let run = ObservedDeviceReader.runProcessWithHardTimeout(
            executable: URL(fileURLWithPath: cfgutilPath),
            arguments: ["-e", cfgutilECIDArgument(ecid), "get", "bootedState"],
            timeout: processTimeoutOverride ?? 2)
        guard !run.timedOut, run.exitCode == 0,
              let text = String(data: run.stdout, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
