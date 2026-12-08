import Foundation

// MARK: - R11 Restore 期间的睡眠/自动终止抑制
//
// 用 `ProcessInfo.beginActivity` 把「本次 Restore 会话」绑定到系统活动断言：
// - token 只在会话存活期间存在；begin/end 幂等，重复调用不会泄漏 token；
// - 会话结束（成功/失败/取消/对象释放）都能通过 `end` 或 `deinit` 归还；
// - 只延长本 App 的活动生命周期，不改变 Restore 进程、设备命令或结果判定。

final class RestoreSleepAssertion: @unchecked Sendable {
    /// 生产断言选项：用户发起 + 禁止空闲系统睡眠。
    /// 该组合在 macOS 15 上合法；不要拆成单独 `.idleSystemSleepDisabled`。
    static let activityOptions: ProcessInfo.ActivityOptions = [
        .userInitiated,
        .idleSystemSleepDisabled,
    ]
    static let reasonPrefix = "MRA Restore session: "

    enum BeginOutcome: Equatable, Sendable {
        case began
        case alreadyActive
        case rejectedOtherSession(activeSessionID: UUID)
        case unavailable
    }

    enum EndOutcome: Equatable, Sendable {
        case ended
        case notActive
        case sessionMismatch(activeSessionID: UUID)
    }

    struct Diagnostics: Equatable, Sendable {
        let isActive: Bool
        let activeSessionID: UUID?
        let beginCallCount: Int
        let endCallCount: Int
        let completedSessionCount: Int
        let liveTokenCount: Int
        let activityReason: String?
    }

    struct Environment: @unchecked Sendable {
        var beginActivity: (ProcessInfo.ActivityOptions, String) -> NSObjectProtocol?
        var endActivity: (NSObjectProtocol) -> Void

        static func production() -> Environment {
            Environment(
                beginActivity: { options, reason in
                    ProcessInfo.processInfo.beginActivity(
                        options: options,
                        reason: reason)
                },
                endActivity: { token in
                    ProcessInfo.processInfo.endActivity(token)
                })
        }
    }

    private let environment: Environment
    private let reasonPrefix: String
    private let lock = NSLock()
    private var token: NSObjectProtocol?
    private var activeSessionID: UUID?
    private var storedReason: String?
    private var beginCallCount = 0
    private var endCallCount = 0
    private var completedSessionCount = 0

    init(
        environment: Environment = .production(),
        reasonPrefix: String = RestoreSleepAssertion.reasonPrefix
    ) {
        self.environment = environment
        self.reasonPrefix = reasonPrefix
    }

    deinit {
        _ = end()
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return token != nil
    }

    var activeSession: UUID? {
        lock.lock()
        defer { lock.unlock() }
        return activeSessionID
    }

    var diagnostics: Diagnostics {
        lock.lock()
        defer { lock.unlock() }
        return Diagnostics(
            isActive: token != nil,
            activeSessionID: activeSessionID,
            beginCallCount: beginCallCount,
            endCallCount: endCallCount,
            completedSessionCount: completedSessionCount,
            liveTokenCount: token == nil ? 0 : 1,
            activityReason: storedReason)
    }

    /// 幂等 begin：同一会话重复 begin 返回 `.alreadyActive` 且不再申请 token；
    /// 另一个会话正在活动时拒绝，绝不复用同一 token。
    @discardableResult
    func begin(
        sessionID: UUID,
        options: ProcessInfo.ActivityOptions = RestoreSleepAssertion.activityOptions
    ) -> BeginOutcome {
        lock.lock()
        if token != nil, let activeSessionID {
            lock.unlock()
            if activeSessionID == sessionID {
                return .alreadyActive
            }
            return .rejectedOtherSession(activeSessionID: activeSessionID)
        }
        let reason = reasonPrefix + sessionID.uuidString
        beginCallCount += 1
        guard let created = environment.beginActivity(options, reason) else {
            beginCallCount -= 1
            lock.unlock()
            return .unavailable
        }
        token = created
        activeSessionID = sessionID
        storedReason = reason
        lock.unlock()
        return .began
    }

    /// 幂等 end：不传会话时结束当前会话；传入不匹配会话时拒绝结束。
    @discardableResult
    func end(sessionID: UUID? = nil) -> EndOutcome {
        lock.lock()
        guard let currentToken = token, let currentSession = activeSessionID else {
            lock.unlock()
            return .notActive
        }
        if let sessionID, sessionID != currentSession {
            lock.unlock()
            return .sessionMismatch(activeSessionID: currentSession)
        }
        token = nil
        activeSessionID = nil
        storedReason = nil
        endCallCount += 1
        completedSessionCount += 1
        lock.unlock()
        environment.endActivity(currentToken)
        return .ended
    }

    /// 结束所有活动（例如 App 退出/会话对象销毁前的保险）。
    @discardableResult
    func endAll() -> Bool {
        end() == .ended
    }
}
