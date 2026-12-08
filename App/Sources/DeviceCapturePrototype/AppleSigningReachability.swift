import Foundation

/// R11.31.20（C2）：Apple 签名连通指示的**纯指示**状态。
///
/// 语义边界（任务书 §2-C2）：只表示「主机能否连通 Apple 签名网络」，不代表
/// 固件签名有效，更不代表刷机成功。文案固定为「仅作连通指示，非刷机成功保证」。
enum AppleSigningReachabilityState: Equatable, Sendable {
    case unknown
    case checking
    case reachable
    case unreachable(reason: String)
    case skipped
}

/// 一次探测的底层结果（transport 契约）。
enum AppleSigningProbeOutcome: Equatable, Sendable {
    case reachable
    case failed(String)
    case timedOut
}

/// 可注入的探测传输：生产用 ephemeral `URLSession`，测试 100% 注入桩、绝不联网。
protocol AppleSigningReachabilityTransport: Sendable {
    func probe(timeout: TimeInterval) async -> AppleSigningProbeOutcome
}

/// 生产 transport：ephemeral `URLSession`（无磁盘缓存 / 无 Cookie / 无凭据存储）。
/// R11.32A2 补充（修补 3）：单次请求超时 5s；重试由 `AppleSigningReachability`
/// 统一编排（最多 2 次，总上限 ≤10s），transport 自身不重试。
struct AppleSigningHTTPTransport: AppleSigningReachabilityTransport {
    var url: URL = URL(string: "https://gs.apple.com")!
    var timeout: TimeInterval = 5

    func probe(timeout: TimeInterval) async -> AppleSigningProbeOutcome {
        let effective = min(max(0.1, timeout), max(0.1, self.timeout))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = effective
        configuration.timeoutIntervalForResource = effective + 1
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: effective)
        request.httpMethod = "HEAD"
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failed("no-http-response")
            }
            // 任何 HTTP 响应都证明主机到 Apple 边缘的 TCP/TLS 连通。
            return .reachable
        } catch let error as URLError where error.code == .timedOut {
            return .timedOut
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

/// R11.31.20（C2）：Apple 签名连通指示。
///
/// - 启动不阻塞主线程：`refreshIfNeeded()` 只在需要时发起一次异步探测；
/// - 60s TTL：TTL 内重复调用不发新请求；
/// - `MRA_UI_FIXTURE` / 测试夹具模式直接 `.skipped`，绝不发起任何网络请求；
/// - 只读：不写入 entitlements / 不携带凭据 / 不改变签名校验结论。
@MainActor
final class AppleSigningReachability: ObservableObject {
    @Published private(set) var state: AppleSigningReachabilityState = .unknown
    @Published private(set) var lastCheckedAt: Date?

    let timeout: TimeInterval
    let ttl: TimeInterval
    private let transport: any AppleSigningReachabilityTransport
    private let now: () -> Date
    private let fixtureMode: Bool
    /// R11.32A2 补充（修补 3）：防重入；点按/自动刷新共用同一闸门。
    private var isRefreshing = false

    init(
        transport: any AppleSigningReachabilityTransport = AppleSigningHTTPTransport(),
        timeout: TimeInterval = 5,
        ttl: TimeInterval = 60,
        isFixture: Bool? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.transport = transport
        self.timeout = max(0.1, timeout)
        self.ttl = max(0, ttl)
        self.fixtureMode = isFixture ?? UIFixture.isActive
        self.now = now
        if fixtureMode {
            state = .skipped
        }
    }

    /// 固定文案：连通指示 ≠ 刷机成功保证（四语由 L10n 提供）。
    var annotationText: String { L10n.t("仅作连通指示，非刷机成功保证") }

    var isFixtureSkipped: Bool { state == .skipped }

    /// 是否已到刷新时间（TTL 到期；夹具模式永不需要刷新）。
    func needsRefresh() -> Bool {
        guard !fixtureMode, state != .skipped else { return false }
        guard let lastCheckedAt else { return true }
        return now().timeIntervalSince(lastCheckedAt) >= ttl
    }

    /// 非阻塞入口：只有到期才发起探测；绝不在主线程做网络 I/O。
    func refreshIfNeeded() async {
        guard needsRefresh() else { return }
        await refresh()
    }

    /// R11.32A2 补充（修补 3）：单次 5s，失败/超时后自动重试 1 次
    /// （总上限 ≤10s）；防重入；异步执行，绝不阻塞主线程。
    func refresh() async {
        guard !fixtureMode else {
            state = .skipped
            return
        }
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        state = .checking
        var lastOutcome = AppleSigningProbeOutcome.failed("no-attempt")
        for _ in 0..<2 {
            let outcome = await transport.probe(timeout: timeout)
            lastOutcome = outcome
            if case .reachable = outcome {
                lastCheckedAt = now()
                state = .reachable
                return
            }
        }
        lastCheckedAt = now()
        switch lastOutcome {
        case .reachable:
            state = .reachable
        case .failed(let reason):
            state = .unreachable(
                reason: L10n.t("暂不可达") + "：" + reason)
        case .timedOut:
            state = .unreachable(reason: L10n.t("签名网络超时"))
        }
    }

    /// 就绪卡 tooltip：明确「不锁死刷机按钮」与点按重测。
    var helpText: String {
        L10n.t("仅测试本机到 gs.apple.com 的网络连通性，不锁死刷机按钮；点击可立即重新探测")
    }

    /// 界面用短标签（只读指示；失败不回落到「正常」）。
    var shortStatusText: String {
        switch state {
        case .unknown: return L10n.t("未获取")
        case .checking: return L10n.t("检查中…")
        case .reachable: return L10n.t("Apple 签名连通")
        case .unreachable(let reason):
            return reason.contains(L10n.t("超时"))
                ? L10n.t("签名网络超时")
                : L10n.t("暂不可达")
        case .skipped: return L10n.t("已跳过（夹具）")
        }
    }
}
