import Foundation

// MARK: - R11 Restore 结束后的被动端口观察
//
// 只读取 USB/IOKit 的端口状态，不进入全局操作协调器，
// 不占用刷机会话锁，也不发送任何设备命令。默认观察 60 s，可随时取消。
// 这里的结果只是「结束后端口事实」，绝不产生成功/失败判定。

enum PostRestorePortMode: String, Codable, Equatable, Hashable, Sendable {
    case dfu
    case recovery
    case connected
    case unknown

    var title: String {
        switch self {
        case .dfu: return "DFU"
        case .recovery: return "Recovery"
        case .connected: return "已连接"
        case .unknown: return "未知"
        }
    }
}

struct PostRestorePortObservation: Identifiable, Equatable, Hashable, Sendable {
    /// USB 位置 ID 或观测 ID；只用于展示与变化比较，不参与目标绑定。
    let portKey: String
    let displayName: String
    let mode: PostRestorePortMode
    let ecid: String?

    var id: String {
        "\(portKey)|\(mode.rawValue)|\(ecid ?? "-")"
    }

    init(
        portKey: String,
        displayName: String,
        mode: PostRestorePortMode,
        ecid: String? = nil
    ) {
        self.portKey = portKey
        self.displayName = displayName
        self.mode = mode
        self.ecid = ecid
    }
}

/// 单次被动读的结果。读取失败与「成功但为空」严格区分。
struct PostRestorePortReadResult: Equatable, Sendable {
    let ports: [PostRestorePortObservation]
    let failureDescription: String?
    let readAt: Date

    var isFailure: Bool { failureDescription != nil }

    static func success(
        _ ports: [PostRestorePortObservation],
        at readAt: Date
    ) -> PostRestorePortReadResult {
        PostRestorePortReadResult(
            ports: ports,
            failureDescription: nil,
            readAt: readAt)
    }

    static func failure(
        _ message: String,
        at readAt: Date
    ) -> PostRestorePortReadResult {
        PostRestorePortReadResult(
            ports: [],
            failureDescription: message,
            readAt: readAt)
    }
}

enum PostRestorePortTransitionKind: String, Equatable, Sendable {
    case appeared
    case disappeared
    case modeChanged
}

struct PostRestorePortTransition: Equatable, Sendable {
    let at: Date
    let portKey: String
    let displayName: String
    let kind: PostRestorePortTransitionKind
    let fromMode: PostRestorePortMode?
    let toMode: PostRestorePortMode?
}

enum PostRestoreObservationFinishReason: String, Equatable, Sendable {
    case windowElapsed
    case cancelled
    case sampleLimitReached
}

/// 60 s 观察的只读汇总。`transitions` 只描述「观测到的端口变化」，
/// 不解释为设备行为成功/失败。
struct PostRestoreObservationSummary: Equatable, Sendable {
    let startedAt: Date
    let finishedAt: Date
    let sampleCount: Int
    let failedReadCount: Int
    let transitions: [PostRestorePortTransition]
    let finalPorts: [PostRestorePortObservation]
    let finishReason: PostRestoreObservationFinishReason

    var wasCancelled: Bool { finishReason == .cancelled }
    var elapsedSeconds: TimeInterval {
        max(0, finishedAt.timeIntervalSince(startedAt))
    }

    /// 最后一段时间没有任何变化，说明端口状态已稳定。
    var isQuiet: Bool { transitions.isEmpty }

    var finalModes: [PostRestorePortMode] {
        Array(Set(finalPorts.map(\.mode))).sorted { $0.rawValue < $1.rawValue }
    }

    var statusText: String {
        if wasCancelled {
            return "被动端口观察已取消（\(Int(elapsedSeconds.rounded()))s，\(sampleCount) 次采样）。"
        }
        if failedReadCount > 0 && sampleCount == failedReadCount {
            return "被动端口观察读取失败，未取得端口状态。"
        }
        if finalPorts.isEmpty {
            return "被动端口观察结束：未观察到任何端口设备。"
        }
        let names = finalModes.map(\.title).joined(separator: " / ")
        return "被动端口观察结束：\(finalPorts.count) 个端口（\(names)），\(transitions.count) 次变化。"
    }
}

/// 观察配置。默认 60 s、2 s 一次；测试可缩短到毫秒级但仍走同一逻辑。
struct PostRestoreObservationConfiguration: Equatable, Sendable {
    static let maximumWindowSeconds: TimeInterval = 300
    static let maximumSamplesDefault = 180

    let windowSeconds: TimeInterval
    let pollIntervalSeconds: TimeInterval
    let maximumSamples: Int

    init(
        windowSeconds: TimeInterval = 60,
        pollIntervalSeconds: TimeInterval = 2,
        maximumSamples: Int = PostRestoreObservationConfiguration.maximumSamplesDefault
    ) {
        self.windowSeconds = min(
            max(0, windowSeconds),
            Self.maximumWindowSeconds)
        self.pollIntervalSeconds = min(max(0.05, pollIntervalSeconds), 60)
        self.maximumSamples = min(max(1, maximumSamples), 600)
    }

    static let standard = PostRestoreObservationConfiguration()
}

/// 纯状态机：可独立测试，不启动 Task、不读进程。
struct PostRestoreObservationState: Equatable, Sendable {
    let configuration: PostRestoreObservationConfiguration
    let startedAt: Date
    private(set) var sampleCount = 0
    private(set) var failedReadCount = 0
    private(set) var transitions: [PostRestorePortTransition] = []
    private(set) var currentPorts: [PostRestorePortObservation] = []
    private(set) var lastReadAt: Date?

    init(
        configuration: PostRestoreObservationConfiguration = .standard,
        startedAt: Date
    ) {
        self.configuration = configuration
        self.startedAt = startedAt
    }

    mutating func record(_ read: PostRestorePortReadResult) {
        sampleCount += 1
        lastReadAt = read.readAt
        guard !read.isFailure else {
            failedReadCount += 1
            return
        }
        let previous = Dictionary(
            uniqueKeysWithValues: currentPorts.map { ($0.portKey, $0) })
        let next = Dictionary(
            uniqueKeysWithValues: read.ports.map { ($0.portKey, $0) })
        var detected: [PostRestorePortTransition] = []
        for (key, port) in next {
            if let old = previous[key] {
                if old.mode != port.mode {
                    detected.append(PostRestorePortTransition(
                        at: read.readAt,
                        portKey: key,
                        displayName: port.displayName,
                        kind: .modeChanged,
                        fromMode: old.mode,
                        toMode: port.mode))
                }
            } else {
                detected.append(PostRestorePortTransition(
                    at: read.readAt,
                    portKey: key,
                    displayName: port.displayName,
                    kind: .appeared,
                    fromMode: nil,
                    toMode: port.mode))
            }
        }
        for (key, port) in previous where next[key] == nil {
            detected.append(PostRestorePortTransition(
                at: read.readAt,
                portKey: key,
                displayName: port.displayName,
                kind: .disappeared,
                fromMode: port.mode,
                toMode: nil))
        }
        transitions.append(contentsOf: detected.sorted {
            $0.portKey == $1.portKey
                ? $0.kind.rawValue < $1.kind.rawValue
                : $0.portKey < $1.portKey
        })
        currentPorts = read.ports.sorted { $0.portKey < $1.portKey }
    }

    func summary(
        finishedAt: Date,
        finishReason: PostRestoreObservationFinishReason
    ) -> PostRestoreObservationSummary {
        PostRestoreObservationSummary(
            startedAt: startedAt,
            finishedAt: finishedAt,
            sampleCount: sampleCount,
            failedReadCount: failedReadCount,
            transitions: transitions,
            finalPorts: currentPorts,
            finishReason: finishReason)
    }
}

/// 默认生产读源：复用现有只读 `ioreg` 观测，不接触设备命令通道。
enum PostRestoreObservationReadSource {
    static func read(at date: Date = Date()) -> PostRestorePortReadResult {
        switch ObservedDeviceReader.readSnapshot().result {
        case .failed(let reason):
            return .failure(reason, at: date)
        case .success(let devices):
            return .success(devices.map { device in
                PostRestorePortObservation(
                    portKey: device.locationID.isEmpty
                        ? device.id
                        : device.locationID,
                    displayName: displayName(for: device),
                    mode: mode(for: device.mode),
                    ecid: device.ecid)
            }, at: date)
        }
    }

    static func mode(for mode: ObservedDeviceMode) -> PostRestorePortMode {
        switch mode {
        case .dfu: return .dfu
        case .recovery: return .recovery
        case .connected: return .connected
        case .unknown: return .unknown
        }
    }

    private static func displayName(for device: ObservedDevice) -> String {
        let product = device.product.trimmingCharacters(in: .whitespacesAndNewlines)
        return product.isEmpty ? "USB 设备" : product
    }
}

/// 独立运行的被动观察器。无共享锁、无全局操作协调器、无设备命令。
///
/// 默认 60 s；调用方可以 `start()` 后在任意时刻 `cancel()`。取消只停止观察，
/// 不会影响 Restore 终态或任何底层任务。
final class PostRestoreObservation: @unchecked Sendable {
    static let defaultWindowSeconds: TimeInterval = 60
    /// 该观察器是纯被动：只读端口，不发送任何设备命令。
    static let isPassiveObservationOnly = true
    static let sendsDeviceCommands = false

    struct Environment: @unchecked Sendable {
        var readPorts: (Date) -> PostRestorePortReadResult
        var nap: (TimeInterval) async throws -> Void
        var now: () -> Date

        static func production() -> Environment {
            Environment(
                readPorts: { date in PostRestoreObservationReadSource.read(at: date) },
                nap: { seconds in
                    try await Task.sleep(
                        nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                },
                now: { Date() })
        }
    }

    private let configuration: PostRestoreObservationConfiguration
    private let environment: Environment
    private let lock = NSLock()
    private var cancelled = false
    private var running = false
    private var latestSummary: PostRestoreObservationSummary?
    private var task: Task<PostRestoreObservationSummary, Never>?

    init(
        configuration: PostRestoreObservationConfiguration = .standard,
        environment: Environment = .production()
    ) {
        self.configuration = configuration
        self.environment = environment
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    var configurationValue: PostRestoreObservationConfiguration { configuration }

    func currentSummary() -> PostRestoreObservationSummary? {
        lock.lock()
        defer { lock.unlock() }
        return latestSummary
    }

    /// 后台启动；返回的 Task 可以等待结果。重复调用返回同一个 Task。
    func start() -> Task<PostRestoreObservationSummary, Never> {
        lock.lock()
        if let task {
            lock.unlock()
            return task
        }
        cancelled = false
        let created = Task { [weak self] in
            guard let self else {
                return PostRestoreObservationSummary(
                    startedAt: Date(),
                    finishedAt: Date(),
                    sampleCount: 0,
                    failedReadCount: 0,
                    transitions: [],
                    finalPorts: [],
                    finishReason: .cancelled)
            }
            return await self.run()
        }
        task = created
        lock.unlock()
        return created
    }

    /// 取消观察。不会取消 Restore，也不会向设备发送任何命令。
    func cancel() {
        lock.lock()
        cancelled = true
        let runningTask = task
        lock.unlock()
        runningTask?.cancel()
    }

    /// 同步/异步等待观察完成（可直接在测试里 `await`）。
    func run() async -> PostRestoreObservationSummary {
        lock.lock()
        running = true
        lock.unlock()
        defer {
            lock.lock()
            running = false
            lock.unlock()
        }

        let startedAt = environment.now()
        var state = PostRestoreObservationState(
            configuration: configuration,
            startedAt: startedAt)
        var finishReason: PostRestoreObservationFinishReason = .windowElapsed

        while true {
            if isCancelled {
                finishReason = .cancelled
                break
            }
            state.record(environment.readPorts(environment.now()))
            let now = environment.now()
            if state.sampleCount >= configuration.maximumSamples {
                finishReason = .sampleLimitReached
                break
            }
            if now.timeIntervalSince(startedAt) >= configuration.windowSeconds {
                finishReason = .windowElapsed
                break
            }
            if isCancelled {
                finishReason = .cancelled
                break
            }
            do {
                try await environment.nap(configuration.pollIntervalSeconds)
            } catch {
                finishReason = .cancelled
                break
            }
        }

        let summary = state.summary(
            finishedAt: environment.now(),
            finishReason: finishReason)
        lock.lock()
        latestSummary = summary
        lock.unlock()
        return summary
    }
}
