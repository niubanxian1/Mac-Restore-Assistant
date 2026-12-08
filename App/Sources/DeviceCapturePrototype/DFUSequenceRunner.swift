import Foundation
import MRAHelperProtocol

struct DFUSequenceTarget: Equatable, Sendable {
    let controller: String
    let portNumber: Int
    let rid: Int
}

/// R11.28: the four selectable「进入 DFU」timing profiles.
///
/// Every profile keeps the two frozen hard limits this project never relaxes:
/// at most **2** commands per sequence (`maxShotCount`) and the shared
/// **15.0 s** passive observation ceiling (`observationCeilingSeconds`).
/// A profile decides the waiting window between the two commands; the
/// reboot-guided profile additionally makes the FIRST command `0x105`. No
/// profile adds a third command, changes the target port, or upgrades an
/// `UNKNOWN` outcome. All four profiles keep the same two limits.
///
/// Pure value type: no clock, no USB, no UI, no disk. The persisted preference
/// lives in `WorkbenchAppearancePreferences`; the UI strings are Chinese source
/// strings translated through `L10n`.
enum DFUTimingProfile: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Default: keep monitoring the frozen target port passively inside the
    /// 2.3 s window; a confirmed DFU stops the sequence before the second shot.
    case smartEarlyStop2300ms = "smartEarlyStop2300ms"
    /// The legacy two-shot rhythm shipped before R11.26.
    case classicDualShot1500ms = "classicDualShot1500ms"
    /// Longer window for slow links / long cables.
    case slowLink3500ms = "slowLink3500ms"
    /// R11.27 empirical profile: `0x105` reboot → 4.0 s → `0x106` DFU.
    case rebootGuided4000ms = "rebootGuided4000ms"

    var id: String { rawValue }

    /// The recommended default for `v2.0.0`.
    ///
    /// R11.28: promoted after M2 Air 5/5 (G1–G5, external 0x1227 evidence;
    /// G3 has no App-side millisecond log) plus R11.27's M4 Air 5/5. The smart
    /// 2.3s profile stays selectable for targets already known to be healthy.
    static let `default` = DFUTimingProfile.rebootGuided4000ms

    /// The shared passive observation ceiling. Identical for all three
    /// profiles; declared here so a profile can never widen it.
    static let sharedObservationCeilingSeconds: TimeInterval = 15.0

    /// Frozen hard limit: every profile allows exactly two `0x106` sends.
    static let sharedMaxShotCount = 2

    /// Waiting window between the click and the planned second send.
    var interShotSeconds: TimeInterval {
        switch self {
        case .smartEarlyStop2300ms: return 2.3
        case .classicDualShot1500ms: return 1.5
        case .slowLink3500ms: return 3.5
        case .rebootGuided4000ms: return rebootToDFUWaitSeconds
        }
    }

    /// Reboot-to-DFU wait for the guided profile (4.0 s measured from the
    /// KM003C capture: 0x105 at t=0, PD re-handshake at 1.288 s, 0x106 at 4.030 s).
    var rebootToDFUWaitSeconds: TimeInterval {
        self == .rebootGuided4000ms ? 4.0 : 0
    }

    /// True only for the guided profile: the first command is `0x105`.
    var sendsRebootFirst: Bool {
        self == .rebootGuided4000ms
    }

    /// Passive observation ceiling; kept per-profile so callers can assert it
    /// equals the frozen shared limit instead of assuming it.
    var observationCeilingSeconds: TimeInterval {
        Self.sharedObservationCeilingSeconds
    }

    var maxShotCount: Int { Self.sharedMaxShotCount }

    /// Chinese source string (translated by `L10n.t`). Must match the
    /// `L10n` dictionary keys verbatim.
    var title: String {
        switch self {
        case .smartEarlyStop2300ms: return "智能早停（2.3s）"
        case .classicDualShot1500ms: return "经典双发（1.5s）"
        case .slowLink3500ms: return "慢链路 / 长线（3.5s）"
        case .rebootGuided4000ms: return "重启引导（0x105→4.0s→0x106）"
        }
    }

    /// R11.30（P0-5）：左栏下拉菜单一行显示的档位简称。
    /// 完整文案（含括号与协议字节）仍由 `title` 提供，菜单项不缩写。
    var shortTitle: String {
        switch self {
        case .smartEarlyStop2300ms: return "智能早停"
        case .classicDualShot1500ms: return "经典双发"
        case .slowLink3500ms: return "慢链路 / 长线"
        case .rebootGuided4000ms: return "重启引导"
        }
    }

    /// R11.30（P0-5）：菜单展示顺序——默认档在最前，其余保持历史顺序。
    static let menuOrder: [DFUTimingProfile] = [
        .rebootGuided4000ms,
        .smartEarlyStop2300ms,
        .classicDualShot1500ms,
        .slowLink3500ms,
    ]

    var detail: String {
        switch self {
        case .smartEarlyStop2300ms:
            return "第一枪后 2.3 秒窗口内持续只读监测目标端口；确认进入 DFU 立即早停，不再发第二枪。"
        case .classicDualShot1500ms:
            return "第一枪后 1.5 秒固定窗口；到点仍未确认则补发第二枪，与旧版双发节奏一致。"
        case .slowLink3500ms:
            return "第一枪后 3.5 秒窗口，适合长线或慢链路；到点仍未确认则补发第二枪。"
        case .rebootGuided4000ms:
            return "推荐 · 默认：点一次「进入 DFU」会先重启（先发 1 次 0x105），等待 4.0 秒完成重启与 PD 重握手，再向同一冻结点发 1 次 0x106；整轮最多 2 条命令。"
        }
    }

    /// Missing / unknown persisted values fall back to the recommended profile,
    /// never to an arbitrary window.
    static func fromStoredValue(_ raw: String?) -> DFUTimingProfile {
        guard let raw,
              let profile = DFUTimingProfile(rawValue: raw) else {
            return .default
        }
        return profile
    }
}

/// Why the send phase stopped. This answers only「为什么不再发下一枪」; it is
/// not an observation outcome and never claims the device entered DFU.
enum DFUSequenceSendStop: String, Equatable, Sendable {
    /// The planned second shot was actually dispatched; no third shot exists.
    case secondShotSent = "SECOND_SHOT_SENT"
    /// A confirmed in-window DFU suppressed the second shot.
    case earlyStopConfirmed = "EARLY_STOP_CONFIRMED"
    /// No shot left the host (pre-dispatch authorization failed).
    case notStarted = "NOT_STARTED"
    /// The sequence was cancelled before the second shot could be authorized.
    case cancelled = "CANCELLED"
}

/// R11.26 millisecond summary of one「进入 DFU」send phase.
///
/// `click_to_confirm_ms` is filled only from real evidence: the caller may
/// replace the probe time with the passive watch's device evidence time via
/// `withClickToConfirmMs(_:)`. A round that is still unconfirmed at send-phase
/// end reports `PENDING`, never a fabricated number.
struct DFUSequenceTiming: Equatable, Sendable {
    let profile: DFUTimingProfile
    /// The window actually scheduled (equals `profile.interShotSeconds` in
    /// production; an injected test window is reported truthfully here).
    let windowSeconds: TimeInterval
    let shotsSent: Int
    let clickToFirstShotMs: Double?
    let interShotMs: Double?
    let clickToConfirmMs: Double?
    let sendStop: DFUSequenceSendStop
    /// R11.27: real window-probe sample count and the last fail-closed reason.
    var probeTicks: Int = 0
    var probeBlockReason: String = "none"

    /// Milliseconds with one decimal; `nil` → `N/A`.
    static func milliString(_ value: Double?) -> String {
        guard let value else { return "N/A" }
        return String(format: "%.1f", value)
    }

    /// R11.27: attach the real window-probe sample count and last block reason.
    func withProbeDiagnostics(ticks: Int, blockReason: String) -> DFUSequenceTiming {
        DFUSequenceTiming(
            profile: profile,
            windowSeconds: windowSeconds,
            shotsSent: shotsSent,
            clickToFirstShotMs: clickToFirstShotMs,
            interShotMs: interShotMs,
            clickToConfirmMs: clickToConfirmMs,
            sendStop: sendStop,
            probeTicks: ticks,
            probeBlockReason: blockReason)
    }

    /// Same timing with the caller's evidence-based confirmation delta.
    func withClickToConfirmMs(_ value: Double?) -> DFUSequenceTiming {
        DFUSequenceTiming(
            profile: profile,
            windowSeconds: windowSeconds,
            shotsSent: shotsSent,
            clickToFirstShotMs: clickToFirstShotMs,
            interShotMs: interShotMs,
            clickToConfirmMs: value ?? clickToConfirmMs,
            sendStop: sendStop,
            probeTicks: probeTicks,
            probeBlockReason: probeBlockReason)
    }

    /// One-line millisecond summary for the detail log.
    ///
    /// The locked keys come first, in the contract order; `window_ms` is an
    /// additive fact appended last so the window actually used is auditable.
    ///
    /// `click_to_confirm_ms` stays `PENDING` (never a fabricated number) when
    /// the send phase ended before the passive watch confirmed; the terminal
    /// `DFU_CONFIRMED … click_to_confirm_ms=` line records the real delta once
    /// the 15.0 s observation confirms this cycle.
    func summaryLine() -> String {
        [
            "timing_profile=\(profile.rawValue)",
            "shots_sent=\(shotsSent)",
            "click_to_first_shot_ms=\(Self.milliString(clickToFirstShotMs))",
            "inter_shot_ms=\(Self.milliString(interShotMs))",
            "click_to_confirm_ms=\(clickToConfirmMs.map { Self.milliString($0) } ?? "PENDING")",
            "send_stop=\(sendStop.rawValue)",
            "window_ms=\(Self.milliString(windowSeconds * 1000))",
            "early_stop_probe_ticks=\(probeTicks)",
            "early_stop_block_reason=\(probeBlockReason)",
        ].joined(separator: " ")
    }
}

struct DFUSequenceEvent: Sendable {
    let requestID: String
    let plannedAt: Date
    let dispatchedAt: Date
    let finishedAt: Date
    let response: HelperResponse
    /// True only if the send closure was actually invoked. A cancelled timer
    /// is not an attempt.
    let attempted: Bool

    var backendReceipt: BackendActionReceipt? {
        BackendActionReceipt.parse(stdout: response.stdout)
    }

    /// The Helper returned an exit code, which means the backend process was
    /// actually invoked. A Helper-unavailable/caller-rejected response has no
    /// exit code.
    var backendCalled: Bool { response.exitCode != nil }

    /// Backend JSON says the VDM boundary was crossed, or the Helper's legacy
    /// success receipt says the request was submitted.
    var backendConfirmedSubmit: Bool {
        (backendReceipt?.sendPerformed == true && backendReceipt?.status == "REQUEST_SUBMITTED")
            || (response.ok && response.dispatchTruth == "REQUEST_SENT")
    }
}

struct DFUSequenceResult: Sendable {
    let sequenceID: String
    let target: DFUSequenceTarget
    let startedAt: Date
    let plannedSecond: Date
    let first: DFUSequenceEvent
    let second: DFUSequenceEvent
    /// R11.26 millisecond summary of the send phase.
    let timing: DFUSequenceTiming
}

/// Fixed legacy-compatible two-send sequence. The second send is scheduled from
/// the absolute `startedAt + delaySeconds` deadline and is not gated on the
/// first response.
///
/// R11.23: an optional `earlyStop` probe is consulted immediately before the
/// planned second send would be dispatched.
///
/// R11.26: while the profile window is open the probe is polled continuously
/// (~120 ms) instead of once at the boundary. Any confirmed hit stops the
/// sequence immediately and suppresses the not-yet-dispatched second send; an
/// expired window without a confirmation sends the second shot exactly as
/// before. The probe is read-only: it can never send, cancel an already
/// dispatched shot, authorize a resend, or add a third shot.
struct DFUSequenceRunner {
    typealias Send = @Sendable (String, DFUSequenceTarget) async -> HelperResponse
    /// Polled repeatedly inside the timing window. Returning `true` means
    /// "do not dispatch the second shot": the second event is reported with
    /// `attempted == false` and `SEND_CANCELLED`. The probe can never cancel,
    /// repeat or authorize a send on its own.
    typealias EarlyStop = @Sendable () async -> Bool

    /// Passive read-only polling cadence inside the window.
    static let defaultPollIntervalSeconds: TimeInterval = 0.12

    let send: Send
    /// R11.27: only the reboot-guided profile uses this closure (`0x105`).
    let sendReboot: Send?
    let delaySeconds: TimeInterval
    let pollIntervalSeconds: TimeInterval

    init(sendReboot: Send? = nil,
         delaySeconds: TimeInterval = 1.5,
         pollIntervalSeconds: TimeInterval = DFUSequenceRunner.defaultPollIntervalSeconds,
         send: @escaping Send) {
        self.sendReboot = sendReboot
        self.delaySeconds = delaySeconds
        self.pollIntervalSeconds = max(0.01, pollIntervalSeconds)
        self.send = send
    }

    func run(sequenceID: String, target: DFUSequenceTarget,
             startedAt: Date = Date(),
             profile: DFUTimingProfile = .default,
             earlyStop: EarlyStop? = nil) async -> DFUSequenceResult {
        let plannedSecond = startedAt.addingTimeInterval(delaySeconds)
        let firstID = sequenceID + "-1"
        let secondID = sequenceID + "-2"
        let send = self.send
        let pollInterval = pollIntervalSeconds
        let firstStart = Date()
        // Structured tasks so cancelling the parent (timeout / terminal state)
        // cancels a second send that has not been dispatched yet.
        async let first = Self.dispatch(requestID: firstID, target: target,
                                        plannedAt: startedAt, dispatchedAt: firstStart,
                                        send: send)
        async let second = Self.plannedSecond(
            requestID: secondID, target: target, plannedAt: plannedSecond,
            pollIntervalSeconds: pollInterval, earlyStop: earlyStop, send: send)
        let firstEvent = await first
        let (secondEvent, confirmedAt) = await second
        let timing = Self.timing(
            profile: profile,
            windowSeconds: delaySeconds,
            startedAt: startedAt,
            first: firstEvent,
            second: secondEvent,
            confirmedAt: confirmedAt)
        return DFUSequenceResult(sequenceID: sequenceID, target: target,
                                 startedAt: startedAt, plannedSecond: plannedSecond,
                                 first: firstEvent, second: secondEvent,
                                 timing: timing)
    }

    /// R11.27: the empirical reboot-guided sequence (`0x105` → wait → `0x106`).
    ///
    /// Exactly two commands leave the host, both to the frozen target: one
    /// `0x105` reboot, then after `delaySeconds` (the guided profile's 4.0 s) one
    /// `0x106`. There is no early stop and no third command.
    func runRebootGuided(
        sequenceID: String,
        target: DFUSequenceTarget,
        startedAt: Date = Date(),
        profile: DFUTimingProfile = .rebootGuided4000ms
    ) async -> DFUSequenceResult {
        let plannedSecond = startedAt.addingTimeInterval(delaySeconds)
        let rebootID = sequenceID + "-1"
        let dfuID = sequenceID + "-2"
        guard let sendReboot else {
            let now = Date()
            let first = Self.cancelledEvent(requestID: rebootID, plannedAt: startedAt)
            let second = Self.cancelledEvent(requestID: dfuID, plannedAt: plannedSecond)
            return DFUSequenceResult(
                sequenceID: sequenceID, target: target, startedAt: startedAt,
                plannedSecond: plannedSecond, first: first, second: second,
                timing: Self.timing(profile: profile, windowSeconds: delaySeconds,
                                    startedAt: startedAt, first: first, second: second,
                                    confirmedAt: nil))
        }
        let rebootAt = Date()
        let rebootEvent = await Self.dispatch(
            requestID: rebootID, target: target,
            plannedAt: startedAt, dispatchedAt: rebootAt, send: sendReboot)
        let wait = plannedSecond.timeIntervalSinceNow
        if wait > 0 {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
        if Task.isCancelled {
            let second = Self.cancelledEvent(requestID: dfuID, plannedAt: plannedSecond)
            return DFUSequenceResult(
                sequenceID: sequenceID, target: target, startedAt: startedAt,
                plannedSecond: plannedSecond, first: rebootEvent, second: second,
                timing: Self.timing(profile: profile, windowSeconds: delaySeconds,
                                    startedAt: startedAt, first: rebootEvent,
                                    second: second, confirmedAt: nil))
        }
        let dfuEvent = await Self.dispatch(
            requestID: dfuID, target: target,
            plannedAt: plannedSecond, dispatchedAt: Date(), send: send)
        return DFUSequenceResult(
            sequenceID: sequenceID, target: target, startedAt: startedAt,
            plannedSecond: plannedSecond, first: rebootEvent, second: dfuEvent,
            timing: Self.timing(profile: profile, windowSeconds: delaySeconds,
                                startedAt: startedAt, first: rebootEvent,
                                second: dfuEvent, confirmedAt: nil))
    }

    private static func timing(
        profile: DFUTimingProfile,
        windowSeconds: TimeInterval,
        startedAt: Date,
        first: DFUSequenceEvent,
        second: DFUSequenceEvent,
        confirmedAt: Date?
    ) -> DFUSequenceTiming {
        let shots = [first.attempted, second.attempted].filter { $0 }.count
        let clickToFirst = first.attempted
            ? first.dispatchedAt.timeIntervalSince(startedAt) * 1000 : nil
        let interShot = second.attempted
            ? second.dispatchedAt.timeIntervalSince(first.dispatchedAt) * 1000 : nil
        let clickToConfirm = confirmedAt.map {
            $0.timeIntervalSince(startedAt) * 1000
        }
        let sendStop: DFUSequenceSendStop
        if shots == 0 {
            sendStop = .notStarted
        } else if confirmedAt != nil {
            sendStop = .earlyStopConfirmed
        } else if second.attempted {
            sendStop = .secondShotSent
        } else {
            sendStop = .cancelled
        }
        return DFUSequenceTiming(
            profile: profile,
            windowSeconds: windowSeconds,
            shotsSent: shots,
            clickToFirstShotMs: clickToFirst,
            interShotMs: interShot,
            clickToConfirmMs: clickToConfirm,
            sendStop: sendStop)
    }

    private static func dispatch(requestID: String, target: DFUSequenceTarget,
                                 plannedAt: Date, dispatchedAt: Date,
                                 send: Send) async -> DFUSequenceEvent {
        let response = await send(requestID, target)
        return DFUSequenceEvent(requestID: requestID, plannedAt: plannedAt,
                                dispatchedAt: dispatchedAt, finishedAt: Date(),
                                response: response, attempted: true)
    }

    /// Waits for the profile window while polling the passive probe.
    ///
    /// Returns the event for the second shot (dispatched, or cancelled) plus the
    /// moment an in-window confirmation stopped the sequence (`nil` when the
    /// second shot was dispatched or the sequence was cancelled).
    private static func plannedSecond(
        requestID: String,
        target: DFUSequenceTarget,
        plannedAt: Date,
        pollIntervalSeconds: TimeInterval,
        earlyStop: EarlyStop?,
        send: Send
    ) async -> (DFUSequenceEvent, Date?) {
        if let earlyStop {
            while true {
                if Task.isCancelled {
                    return (cancelledEvent(requestID: requestID, plannedAt: plannedAt), nil)
                }
                // R11.26: continuous passive monitoring. A `true` answer means
                // the caller's watch confirmed this cycle's target inside the
                // window; stop before the second shot. The probe is fail-closed
                // by construction (a fresh watch starts at OUTCOME_UNKNOWN), so
                // a pre-dispatch poll can never stop the sequence.
                if await earlyStop() {
                    return (cancelledEvent(requestID: requestID, plannedAt: plannedAt),
                            Date())
                }
                let remaining = plannedAt.timeIntervalSinceNow
                if remaining <= 0 { break }
                do {
                    try await Task.sleep(
                        nanoseconds: UInt64(
                            min(pollIntervalSeconds, remaining) * 1_000_000_000))
                } catch {
                    return (cancelledEvent(requestID: requestID, plannedAt: plannedAt), nil)
                }
            }
        } else {
            let wait = plannedAt.timeIntervalSinceNow
            if wait > 0 {
                do {
                    try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                } catch {
                    return (cancelledEvent(requestID: requestID, plannedAt: plannedAt), nil)
                }
            }
            if Task.isCancelled {
                return (cancelledEvent(requestID: requestID, plannedAt: plannedAt), nil)
            }
        }
        let dispatched = Date()
        let event = await dispatch(requestID: requestID, target: target,
                                   plannedAt: plannedAt, dispatchedAt: dispatched,
                                   send: send)
        return (event, nil)
    }

    private static func cancelledEvent(requestID: String, plannedAt: Date) -> DFUSequenceEvent {
        let now = Date()
        return DFUSequenceEvent(
            requestID: requestID, plannedAt: plannedAt,
            dispatchedAt: now, finishedAt: now,
            response: HelperResponse(requestID: requestID, ok: false,
                                     dispatchTruth: "NOT_DISPATCHED",
                                     exitCode: nil, reason: "SEND_CANCELLED"),
            attempted: false)
    }
}
