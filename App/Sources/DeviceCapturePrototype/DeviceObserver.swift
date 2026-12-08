import Foundation

enum ObservedDeviceMode: String, Hashable {
    case dfu
    case recovery
    /// A normal, booted Apple host enumerated over USB. It is not DFU.
    case connected
    case unknown
    var title: String {
        switch self {
        case .dfu: return "DFU"
        case .recovery: return "Recovery"
        case .connected: return "已连接"
        case .unknown: return "未知模式"
        }
    }
}

/// R11.27: the DFU-class identities this project can observe.
///
/// `socDFU` (0x1227) is the classic Apple silicon SoC DFU. `portDFU` (0xF014)
/// is the ACE3 port-controller DFU used by M4/M5-class machines. `debugUSB`
/// (0x1881) is the M4 "Debug USB" descriptor: a normal booted Mac can also
/// present it (R11.21G), so it stays `.connected` in the static classification
/// and only counts as DFU evidence through the window probe's post-click
/// transition gate.
enum DFUKind: String, Equatable, Hashable, Sendable {
    case socDFU = "SOC_DFU"
    case portDFU = "PORT_DFU"
    case debugUSB = "DEBUG_USB"
    case none = "NONE"

    static let socDFUProductID = 0x1227
    static let portDFUProductID = 0xF014
    static let debugUSBProductID = 0x1881

    /// Chinese source string (translated by `L10n.t`).
    var title: String {
        switch self {
        case .socDFU: return "SoC DFU（0x1227）"
        case .portDFU: return "Port DFU（0xF014）"
        case .debugUSB: return "M4 Debug/DFU（0x1881）"
        case .none: return "无"
        }
    }

    /// Gentle operator hint shown next to a Port DFU observation.
    var hint: String {
        switch self {
        case .portDFU:
            return "若仅停在 Port DFU，请确认线缆插在 M4 靠近掌托的 DFU 专属口。"
        case .debugUSB:
            return "Debug USB 只有在本次点击后新出现时才算进入 DFU。"
        case .socDFU:
            return "已观察到 SoC DFU 枚举。"
        case .none:
            return ""
        }
    }
}

struct ObservedDevice: Identifiable, Hashable {
    var id: String            // ECID when trustworthy, else USB location
    var ecid: String?
    var mode: ObservedDeviceMode
    let locationID: String
    let product: String
    let serial: String
    /// Only a real machine identifier from an explicit descriptor field or a
    /// matched read-only identity source. Never the USB product name and never
    /// the host calibration record.
    var modelIdentifier: String? = nil
    /// Display-only fallback from the full hardware catalog. It is not a
    /// target-binding identity and never changes `identityProvenance`.
    var catalogDisplayName: String? = nil
    /// Where a resolved model came from, for the detail view.
    var modelSource: String? = nil
    var vendorID: Int? = nil
    var productID: Int? = nil
    /// Raw negotiated-link field (`UsbLinkSpeed`, bits per second), if read.
    var linkSpeedBps: Int? = nil
    /// Raw descriptor enums; kept as read, never translated into a speed claim.
    var deviceSpeed: Int? = nil
    var usbSpeed: Int? = nil
    var usbPortType: Int? = nil
    /// Nearest IOUSBHostDevice ancestor whose name contains "Hub".
    var hubName: String? = nil
    /// Read-only USB topology path (hub chain → this node).
    var topologyPath: String? = nil
    /// A fixed-version public-table match is a candidate, not hardware evidence
    /// produced by this application.
    var modelIsCandidate: Bool = false
    /// Conflicting or incomplete identity fields are retained for the detail
    /// view without promoting any one candidate to a confirmed model.
    var modelCandidates: [String] = []
    var modelFieldsConflict: Bool = false
    var chipID: Int? = nil
    var boardID: Int? = nil
    var hardwareCode: String? = nil
    /// Identity isolation fields are display-only. Control continues to use
    /// the existing `id` and host controller/PortNumber/RID path.
    var observationID: String = ""
    var connectionGeneration: UInt64 = 0
    var identityCapturedAt: Date = Date()
    var productType: String? = nil
    var explicitMachineIdentifierRaw: String? = nil
    var registryID: String? = nil
    var cfgutilModelIdentifier: String? = nil
    var cfgutilECID: String? = nil
    var cfgutilLocationMatched: Bool = false
    var identityResolution: ResolvedMacIdentity? = nil

    var displayIdentity: String {
        if let ecid, !ecid.isEmpty { return "Mac · \(mode.title) · ECID \(ecid)" }
        return "Mac · \(mode.title)"
    }

    /// R11.27: which DFU-class identity this descriptor represents. Pure
    /// label/matching logic; it never promotes a booted Mac to DFU by itself.
    var dfuKind: DFUKind {
        let name = product.lowercased()
        if productID == DFUKind.portDFUProductID
            || (name.contains("port") && name.contains("dfu")) {
            return .portDFU
        }
        if productID == DFUKind.debugUSBProductID || name == "debug usb" {
            return .debugUSB
        }
        if productID == DFUKind.socDFUProductID
            || (name.contains("dfu") && name.contains("mode")) {
            return .socDFU
        }
        return .none
    }

    /// DFU-class evidence for the window probe: a `.dfu` mode device, an ACE3
    /// port-controller DFU, or the M4 Debug USB descriptor (which still needs
    /// the post-click transition gate enforced by `DFUWindowProbe`).
    var isDFUClass: Bool {
        mode == .dfu || dfuKind == .portDFU || dfuKind == .debugUSB
    }
}

struct ObservedDeviceReadSnapshot: Equatable {
    let result: ObservedDeviceReadResult
    let batchID: UInt64
    let readStartedAt: Date
    let readCompletedAt: Date
    /// R11.32A Wave 2 仲裁用：本次只读读数的**单调时钟**起止区间与批次号。
    /// 生产路径在发起读数前后用 `MonotonicClock.nowNanoseconds()` 采样；
    /// 由注入 reader 构造、或由 DeviceRefreshCoordinator 复用的快照可以为
    /// `nil`（表示「区间未知」，只能展示，绝不参与先后比较）。
    var monotonicInterval: MonotonicSampleInterval? = nil
}

/// Read-only parser for labelled fields in the Apple DFU USB serial.
/// The serial is the only place current Mac DFU nodes expose CPID/BDID.
enum DFUUSBIdentityParser {
    /// Top-level IORegistry fields win when present. A present-but-invalid
    /// top-level value stays invalid; it must not silently fall back to serial.
    static func field(topLevelRaw: String?, serial: String, label: String) -> Int? {
        if let raw = topLevelRaw, let parsed = parseTopLevel(raw) {
            if let boundedValue = bounded(parsed, label: label) {
                return boundedValue
            }
            // R11.21G: a suspiciously small top-level value (e.g. 0x22) is not
            // a CPID; fall back to a valid serial CPID instead of preferring it.
            if label.uppercased() == "CPID", parsed < 0x1000,
               let serialValue = labelledHex(label, in: serial) {
                return serialValue
            }
            return nil
        }
        return topLevelRaw == nil ? labelledHex(label, in: serial) : nil
    }

    /// Parses exactly one whitespace-delimited `LABEL:HEX` token.
    /// Missing, empty, non-hex, or overflowing values return nil.
    static func labelledHex(_ label: String, in serial: String) -> Int? {
        let wanted = label.uppercased()
        for token in serial.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }) {
            let parts = token.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  parts[0].uppercased() == wanted else { continue }
            return bounded(parseBareHex(String(parts[1])), label: label)
        }
        return nil
    }

    private static func parseBareHex(_ raw: String) -> Int? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.allSatisfy({ $0.isHexDigit }) else { return nil }
        return Int(value, radix: 16)
    }

    /// IORegistry top-level numeric properties are decimal; preserve the
    /// previous `node.intValue` semantics. `0x`-prefixed values stay hex.
    private static func bounded(_ value: Int?, label: String) -> Int? {
        guard let value else { return nil }
        switch label.uppercased() {
        case "CPID": return (0x1000...0xFFFF).contains(value) ? value : nil
        case "BDID": return value <= 0xFF ? value : nil
        default: return value
        }
    }

    private static func parseTopLevel(_ raw: String) -> Int? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.hasPrefix("0x") || value.hasPrefix("0X") {
            return parseBareHex(String(value.dropFirst(2)))
        }
        guard value.allSatisfy({ $0.isNumber }) else { return nil }
        return Int(value)
    }
}

enum ObservedDeviceReader {
    private static func makeNonBlocking(_ fd: Int32) {
        guard fd >= 0 else { return }
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static let appleVendorID = 1452
    private static let iOSDFUProductID = 0x1227
    private static let macDFUProductID = 0x1281
    private static let macDebugUSBProductID = 0x1881
    private static let macRecoveryProductIDs: Set<Int> = [0x1280, 0x1282, 0x1283]

    /// Read-only USB observation. No device commands, no capture start.
    static func read() -> [ObservedDevice] {
        if case .success(let devices) = readResult() { return devices }
        return []
    }

    /// Distinguishes a failed ioreg spawn/exit from a successful empty observation.
    static func readResult() -> ObservedDeviceReadResult {
        readSnapshot().result
    }

    /// The timeout predicate is intentionally unchanged. Timing metadata is
    /// attached around the same single IOUSB read.
    ///
    /// P2-5：这条遗留的无超时入口已收口到 `readSnapshotWithTimeout()`，
    /// 调用方（DFUObservationWatch / PostRestoreObservation / 刷新协调器）
    /// 不再可能被 `readDataToEndOfFile + waitUntilExit` 永久阻塞。
    static func readSnapshot() -> ObservedDeviceReadSnapshot {
        readSnapshotWithTimeout()
    }

    struct ProcessHardTimeoutResult: Equatable, Sendable {
        let stdout: Data
        let exitCode: Int32?
        let timedOut: Bool
        let stdoutReaderCompleted: Bool
        let sigkillSent: Bool
        let stderrWasDrained: Bool
    }

    /// R9B.1: run a child with a strict timeout. stdout is drained on a
    /// background reader; stderr is redirected to nullDevice so a noisy child
    /// can never fill a pipe and deadlock. Timeout sequence is SIGTERM ->
    /// short wait -> SIGKILL. If stdout has not reached EOF after the kill
    /// window, the caller must fail rather than parse truncated data.
    static func runProcessWithHardTimeout(
        executable: URL,
        arguments: [String],
        timeout: TimeInterval,
        stderrDrain: Bool = false
    ) -> ProcessHardTimeoutResult {
        final class State: @unchecked Sendable {
            let lock = NSLock()
            let semaphore = DispatchSemaphore(value: 0)
            var completed = false
            var exitCode: Int32 = -1
            var stdout = Data()
            var stderr = Data()
            var stdoutEOF = false
            var stderrEOF = false
            var stopReading = false
            func finish(code: Int32) {
                lock.lock()
                guard !completed else { lock.unlock(); return }
                completed = true
                exitCode = code
                lock.unlock()
                semaphore.signal()
            }
            func append(_ data: Data, stderr: Bool) {
                guard !data.isEmpty else { return }
                lock.lock()
                if stderr { self.stderr.append(data) } else { stdout.append(data) }
                lock.unlock()
            }
            func markEOF(stderr: Bool) {
                lock.lock()
                if stderr { stderrEOF = true } else { stdoutEOF = true }
                lock.unlock()
            }
            func requestStopReading() {
                lock.lock(); stopReading = true; lock.unlock()
            }
            func shouldStopReading() -> Bool {
                lock.lock(); defer { lock.unlock() }
                return stopReading
            }
            func snapshot() -> (stdout: Data, stderr: Data, stdoutEOF: Bool,
                                stderrEOF: Bool, exitCode: Int32?) {
                lock.lock(); defer { lock.unlock() }
                return (stdout, stderr, stdoutEOF, stderrEOF,
                        completed ? exitCode : nil)
            }
        }
        let state = State()
        // P1-2：每个 fd 一个专用串行读者，阻塞等待用 poll(50ms) 而不是 availableData：
        // 只有读者自己会碰 fd；teardown 先落 stop 标志再 sync 等读者退出，最后才 close。
        let outQueue = DispatchQueue(label: "com.mra.observed-device.stdout-reader")
        let errQueue = DispatchQueue(label: "com.mra.observed-device.stderr-reader")
        let p = Process()
        p.executableURL = executable
        p.arguments = arguments
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        p.standardOutput = stdoutPipe
        p.standardError = stderrDrain ? stderrPipe : FileHandle.nullDevice
        p.terminationHandler = { process in
            state.finish(code: process.terminationStatus)
        }
        do {
            try p.run()
        } catch {
            p.terminationHandler = nil
            return ProcessHardTimeoutResult(
                stdout: Data(), exitCode: nil, timedOut: false,
                stdoutReaderCompleted: true, sigkillSent: false,
                stderrWasDrained: stderrDrain)
        }
        let launchIdentity = ProcessStartIdentity.current(
            pid: p.processIdentifier)
        let outHandle = stdoutPipe.fileHandleForReading
        let errHandle = stderrPipe.fileHandleForReading
        makeNonBlocking(outHandle.fileDescriptor)
        if stderrDrain { makeNonBlocking(errHandle.fileDescriptor) }

        func readLoop(_ handle: FileHandle, stderr: Bool) {
            let fd = handle.fileDescriptor
            guard fd >= 0 else { return }
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while !state.shouldStopReading() {
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&descriptor, 1, 50)
                if ready < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if ready == 0 { continue }
                while true {
                    let count = buffer.withUnsafeMutableBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return 0 }
                        return Darwin.read(fd, base, raw.count)
                    }
                    if count > 0 {
                        state.append(Data(buffer[0..<count]), stderr: stderr)
                        continue
                    }
                    if count == 0 {
                        state.markEOF(stderr: stderr)
                        return
                    }
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    return
                }
            }
        }
        outQueue.async { readLoop(outHandle, stderr: false) }
        if stderrDrain {
            errQueue.async { readLoop(errHandle, stderr: true) }
        }

        func drainAvailableBytes(
            from handle: FileHandle,
            stderr: Bool
        ) -> Bool {
            let fd = handle.fileDescriptor
            guard fd >= 0 else { return false }
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let count = buffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.read(fd, base, raw.count)
                }
                if count > 0 {
                    state.append(Data(buffer[0..<count]), stderr: stderr)
                    continue
                }
                if count == 0 { return true }        // 真实 EOF
                if errno == EINTR { continue }
                return false                         // EAGAIN 等：暂无 EOF
            }
        }

        var timedOut = false
        var sigkillSent = false
        let safeTimeout = max(0.05, timeout)
        if state.semaphore.wait(timeout: .now() + safeTimeout) == .timedOut {
            timedOut = true
            if p.isRunning {
                _ = ProcessIdentityGuard.signalIfSafe(
                    SIGTERM, expected: launchIdentity,
                    allowExecutableReplacement: true)
            }
            if state.semaphore.wait(timeout: .now() + 0.3) == .timedOut {
                if p.isRunning {
                    sigkillSent = ProcessIdentityGuard.signalIfSafe(
                        SIGKILL, expected: launchIdentity,
                        allowExecutableReplacement: true)
                }
                // 有界回收确认（≤1s）：不无限等待一个不响应 SIGKILL 的子进程。
                _ = state.semaphore.wait(timeout: .now() + 1.0)
            }
        }

        // P1-2：先请求读者停止，再 sync 等读者真正退出（最多一个 50ms poll），
        // 之后才做最终排空与 close；任何读者都不可能再触碰已关闭 fd。
        state.requestStopReading()
        outQueue.sync {}
        if stderrDrain { errQueue.sync {} }
        let outEOF = drainAvailableBytes(from: outHandle, stderr: false)
        let errEOF = stderrDrain
            ? drainAvailableBytes(from: errHandle, stderr: true)
            : false
        try? outHandle.close()
        try? errHandle.close()
        let sawEOF = (stdout: outEOF, stderr: errEOF)
        let snap = state.snapshot()
        p.terminationHandler = nil
        // 只有真实 EOF（读回调观察到或最终排空命中 read()==0）才算读端完成；
        // 超时/被杀但没有 EOF 时调用方必须 fail-closed，绝不解析截断数据。
        let stdoutReaderCompleted = snap.stdoutEOF || sawEOF.stdout
        return ProcessHardTimeoutResult(
            stdout: snap.stdout,
            exitCode: snap.exitCode,
            timedOut: timedOut,
            stdoutReaderCompleted: stdoutReaderCompleted,
            sigkillSent: sigkillSent,
            stderrWasDrained: stderrDrain && (snap.stderrEOF || sawEOF.stderr))
    }


    /// R9B：与 `readSnapshot()` 完全相同的解析器/参数，但为 `ioreg` 子进程增加
    /// 2–3 秒硬超时。超时后先 `terminate()`，仍存活再 `SIGKILL`，并在返回的
    /// snapshot 中标记 failed；调用方（DeviceRefreshCoordinator）丢弃迟到结果。
    /// 只新增进程生命周期控制，不改变 `parse` 或任何身份/目标语义。
    static func readSnapshotWithTimeout(
        timeout: TimeInterval = 2.5
    ) -> ObservedDeviceReadSnapshot {
        let batchID = DispatchTime.now().uptimeNanoseconds
        let startedAt = Date()
        let run = runProcessWithHardTimeout(
            executable: URL(fileURLWithPath: "/usr/sbin/ioreg"),
            arguments: ["-p", "IOUSB", "-l", "-w0"],
            timeout: timeout)
        let completedAt = Date()
        if run.timedOut {
            return ObservedDeviceReadSnapshot(
                result: .failed(run.stdoutReaderCompleted
                    ? "timeout"
                    : "timeout: stdout incomplete"),
                batchID: batchID,
                readStartedAt: startedAt,
                readCompletedAt: completedAt)
        }
        guard run.stdoutReaderCompleted else {
            return ObservedDeviceReadSnapshot(
                result: .failed("timeout: stdout incomplete"),
                batchID: batchID,
                readStartedAt: startedAt,
                readCompletedAt: completedAt)
        }
        guard run.exitCode == 0 else {
            return ObservedDeviceReadSnapshot(
                result: .failed("exit \(run.exitCode.map(String.init) ?? "unknown")"),
                batchID: batchID,
                readStartedAt: startedAt,
                readCompletedAt: completedAt)
        }
        let text = String(data: run.stdout, encoding: .utf8) ?? ""
        return ObservedDeviceReadSnapshot(
            result: .success(parse(text)),
            batchID: batchID,
            readStartedAt: startedAt,
            readCompletedAt: completedAt)
    }

    /// Parse `ioreg -p IOUSB -l -w0` text.
    ///
    /// T545 only started a block at `Apple Mobile Device`, so a normal Mac
    /// node whose product name is `Mac` disappeared before mode/identity were
    /// read. Every IOUSBHostDevice node is now considered, then filtered by
    /// Apple vendor plus DFU/Recovery/Mac evidence. A generic Mac node is
    /// `connected`, never `dfu`.
    static func parse(_ text: String) -> [ObservedDevice] {
        let nodes = parseNodes(text)
        var result: [ObservedDevice] = []
        for (index, node) in nodes.enumerated() {
            let product = node.value("kUSBProductString")
                ?? node.value("USB Product Name") ?? ""
            let vendor = node.intValue("idVendor")
            let productID = node.intValue("idProduct")
            let deviceType = node.value("deviceType")
                ?? node.value("ProductType")
                ?? node.value("model")
            let explicitModel = TargetModelCatalog.identifier(from: deviceType)
                ?? TargetModelCatalog.identifier(from: product)
            let serial = node.value("USB Serial Number")
                ?? node.value("kUSBSerialNumberString") ?? ""
            let chipTopLevel = node.value("CPID")
                ?? node.value("ChipID")
                ?? node.value("ApChipID")
            let chipID = DFUUSBIdentityParser.field(
                topLevelRaw: chipTopLevel,
                serial: serial,
                label: "CPID")
            let boardTopLevel = node.value("BDID")
                ?? node.value("BoardID")
                ?? node.value("ApBoardID")
            let boardID = DFUUSBIdentityParser.field(
                topLevelRaw: boardTopLevel,
                serial: serial,
                label: "BDID")
            let hardwareCode = node.value("HardwareModel")
                ?? node.value("hardwareModel")
                ?? node.value("boardType")
                ?? node.value("HardwareCode")
            let ecidIdentity = ECIDIdentity.fromUSB(
                serial: serial,
                numericProperty: node.value("UsbAppleDeviceECID"))
            let ecid = ecidIdentity?.canonicalHex
            let location = node.value("locationID").flatMap(locationText) ?? ""
            let looksLikeMac = isMacDescriptor(product: product,
                                               deviceType: deviceType,
                                               modelIdentifier: explicitModel)
                || explicitModel?.hasPrefix("iBridge") == true
                || hardwareCode != nil
                || chipID != nil
            guard let mode = classify(vendor: vendor,
                                      productID: productID,
                                      product: product,
                                      looksLikeMac: looksLikeMac) else { continue }
            let explicitMachineIdentifier = explicitModel?.hasPrefix("iBridge") == true
                ? nil : explicitModel
            let productType = deviceType
                ?? (explicitModel?.hasPrefix("iBridge") == true ? explicitModel : nil)
            let observationID = "usb:\(location):\(mode.rawValue):\(UUID().uuidString)"
            let resolvedIdentity = MacIdentityResolver.resolve(
                observation: MacIdentityObservation(
                    observationID: observationID,
                    connectionGeneration: 0,
                    capturedAt: Date(),
                    mode: mode.title,
                    currentECID: ecid,
                    explicitMachineIdentifier: explicitMachineIdentifier,
                    productType: productType,
                    hardwareCode: hardwareCode,
                    cpid: chipID,
                    bdid: boardID))
            let modelIdentifier = resolvedIdentity.primaryModelIdentifier
            let modelSource = resolvedIdentity.sourceSummary.isEmpty
                ? nil : resolvedIdentity.sourceSummary.joined(separator: "\n")
            let modelIsCandidate = resolvedIdentity.state == .candidates
            let modelCandidates = (
                resolvedIdentity.state == .candidates
                    || resolvedIdentity.state == .conflict
            ) ? resolvedIdentity.modelIdentifiers : []
            let modelFieldsConflict = resolvedIdentity.state == .conflict
            let deviceID = ecid.map { "ecid:\($0)" } ?? "usb:\(location):\(mode.rawValue)"
            let hub = hubName(nodes: nodes, index: index)
            let path = topologyPath(nodes: nodes, index: index)
            result.append(ObservedDevice(
                id: deviceID,
                ecid: ecid,
                mode: mode,
                locationID: location,
                product: product,
                serial: serial,
                modelIdentifier: modelIdentifier,
                modelSource: modelSource,
                vendorID: vendor,
                productID: productID,
                linkSpeedBps: node.intValue("UsbLinkSpeed"),
                deviceSpeed: node.intValue("Device Speed"),
                usbSpeed: node.intValue("USBSpeed"),
                usbPortType: node.intValue("USBPortType"),
                hubName: hub,
                topologyPath: path,
                modelIsCandidate: modelIsCandidate,
                modelCandidates: modelCandidates,
                modelFieldsConflict: modelFieldsConflict,
                chipID: chipID,
                boardID: boardID,
                hardwareCode: hardwareCode,
                observationID: observationID,
                connectionGeneration: 0,
                identityCapturedAt: resolvedIdentity.evidence.first?.capturedAt ?? Date(),
                productType: productType,
                explicitMachineIdentifierRaw: explicitMachineIdentifier,
                registryID: node.registryID,
                identityResolution: resolvedIdentity))
        }
        return result
    }

    // MARK: - IOUSB tree

    private struct USBNode {
        var header: String
        var name: String
        var indent: Int
        var className: String
        var properties: [String: String] = [:]
        var parent: Int?

        func value(_ key: String) -> String? {
            guard var value = properties[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return nil }
            if value.hasPrefix("\"") {
                value.removeFirst()
                if let end = value.firstIndex(of: "\"") { value = String(value[..<end]) }
            }
            return value.isEmpty ? nil : value
        }

        func intValue(_ key: String) -> Int? {
            guard let value = value(key) else { return nil }
            if value.lowercased().hasPrefix("0x") {
                return Int(value.dropFirst(2), radix: 16)
            }
            return Int(value)
        }

        var registryID: String? {
            guard let range = header.range(
                of: #"\bid 0x([0-9A-Fa-f]+)"#,
                options: .regularExpression) else { return nil }
            let match = String(header[range])
            return match.split(separator: " ").last.map(String.init)
        }
    }

    private static func parseNodes(_ text: String) -> [USBNode] {
        var nodes: [USBNode] = []
        var stack: [Int] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.drop(while: { $0 == " " || $0 == "|" })
            if trimmed.hasPrefix("+-o ") {
                let indent = line.prefix(while: { $0 != "+" }).count
                while let last = stack.last, nodes[last].indent >= indent {
                    stack.removeLast()
                }
                let parent = stack.last
                let header = String(trimmed)
                let node = USBNode(header: header,
                                   name: nodeName(header),
                                   indent: indent,
                                   className: nodeClass(header),
                                   parent: parent)
                nodes.append(node)
                stack.append(nodes.count - 1)
            } else if !nodes.isEmpty, let pair = propertyPair(line) {
                nodes[nodes.count - 1].properties[pair.0] = pair.1
            }
        }
        return nodes
    }

    private static func nodeName(_ header: String) -> String {
        var name = header
        if name.hasPrefix("+-o ") { name.removeFirst(4) }
        if let at = name.firstIndex(of: "@") { name = String(name[..<at]) }
        if let range = name.range(of: "  <class") { name = String(name[..<range.lowerBound]) }
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func nodeClass(_ header: String) -> String {
        guard let range = header.range(of: "<class "),
              let end = header[range.upperBound...].firstIndex(where: { $0 == "," || $0 == ">" }) else {
            return ""
        }
        return String(header[range.upperBound..<end]).trimmingCharacters(in: .whitespaces)
    }

    private static func propertyPair(_ line: String) -> (String, String)? {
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

    private static func hubName(nodes: [USBNode], index: Int) -> String? {
        var current = nodes[index].parent
        while let i = current {
            if nodes[i].name.localizedCaseInsensitiveContains("hub")
                || nodes[i].className.localizedCaseInsensitiveContains("Hub") {
                return nodes[i].name
            }
            current = nodes[i].parent
        }
        return nil
    }

    private static func topologyPath(nodes: [USBNode], index: Int) -> String? {
        var names: [String] = []
        var current = nodes[index].parent
        while let i = current {
            if nodes[i].className.contains("IOUSBHostDevice") || !nodes[i].name.isEmpty {
                names.append(nodes[i].name)
            }
            current = nodes[i].parent
        }
        names.reverse()
        names.append(nodes[index].name)
        let path = names.filter { !$0.isEmpty }.joined(separator: " → ")
        return path.isEmpty ? nil : path
    }

    /// Old-project `strict_usb_mode` semantics, extended with `connected`
    /// for a normal Mac. Returns nil when the node is not a target-class
    /// Apple device this app should surface.
    private static func classify(vendor: Int?,
                                 productID: Int?,
                                 product: String,
                                 looksLikeMac: Bool) -> ObservedDeviceMode? {
        if let vendor, vendor != appleVendorID { return nil }
        let name = product.lowercased()
        if name.contains("dfu") && name.contains("mode") { return .dfu }
        if name.contains("recovery") && name.contains("mode") { return .recovery }
        if let productID {
            if productID == iOSDFUProductID { return .dfu }
            // R11.27: ACE3 port-controller DFU (M4/M5) is a DFU-class state even
            // if a future descriptor renames its product string.
            if productID == DFUKind.portDFUProductID { return .dfu }
            if productID == macDFUProductID { return looksLikeMac ? .dfu : .unknown }
            // A normal-boot Apple Silicon Mac can enumerate as "Debug USB"
            // instead of "Mac" on some host ports. Its model still comes only
            // from a unique cfgutil location hint, never from this product name.
            if productID == macDebugUSBProductID { return .connected }
            if macRecoveryProductIDs.contains(productID) { return .recovery }
        }
        if vendor == appleVendorID, name.contains("mac") { return .connected }
        if name.contains("apple mobile device") { return .unknown }
        return nil
    }

    private static func isMacDescriptor(product: String,
                                        deviceType: String?,
                                        modelIdentifier: String?) -> Bool {
        if modelIdentifier != nil { return true }
        let text = [product, deviceType ?? ""].joined(separator: " ").lowercased()
        return ["macbook", "imac", "mac mini", "mac studio", "mac pro", "mac"]
            .contains { text.contains($0) }
    }

    private static func locationText(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if let number = Int(value) {
            return String(format: "%08X", number)
        }
        if value.lowercased().hasPrefix("0x"),
           let number = Int(value.dropFirst(2), radix: 16) {
            return String(format: "%08X", number)
        }
        return nil
    }
}


struct ObservedDeviceCard: Identifiable, Hashable {
    let id: String
    var device: ObservedDevice
    var portKey: String?
    var portLabel: String?
    var lastSeen: Date
    var isConnected: Bool
    var isSample: Bool = false
}

/// R11.31.20（P2-8）：观察超时的语义判定（纯函数）。
///
/// 观察超时只说明主机侧读取窗口结束，**不等于**设备断开：设备可能仍在 DFU /
/// Recovery 中。两条既有原因串在数据源头**原样保留**，本类型只补充中文标注，
/// 绝不改写原因串本身。
enum ObservationTimeoutSemantics {
    static func chineseAnnotation(for reason: String) -> String? {
        switch reason {
        case "timeout", "timeout: stdout incomplete":
            return L10n.t("观察超时 ≠ 设备断开")
        default:
            return nil
        }
    }

    /// 是否为观察超时类原因（含 stdout 不完整）。
    static func isObservationTimeout(_ reason: String) -> Bool {
        chineseAnnotation(for: reason) != nil
    }
}
