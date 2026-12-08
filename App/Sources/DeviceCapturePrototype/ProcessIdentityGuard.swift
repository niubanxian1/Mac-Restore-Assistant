import Darwin
import Foundation

/// R11.3 anti-PID-reuse signal guard. Never signal unless pid + start time +
/// executable path + uid still match the identity captured at launch.
enum ProcessIdentityGuard {
    enum Decision: Equatable {
        case matches
        case mismatch(reason: String)
    }

    static func decision(expected: ProcessStartIdentity?) -> Decision {
        guard let expected else { return .mismatch(reason: "missing launch identity") }
        guard let current = ProcessStartIdentity.current(pid: expected.pid) else {
            return .mismatch(reason: "process no longer exists")
        }
        guard current.startSeconds == expected.startSeconds,
              current.startMicroseconds == expected.startMicroseconds else {
            return .mismatch(reason: "pid start time changed")
        }
        guard current.executablePath == expected.executablePath else {
            return .mismatch(reason: "executable path changed")
        }
        guard current.uid == expected.uid else {
            return .mismatch(reason: "uid changed")
        }
        return .matches
    }

    static func signalIfSafe(
        _ signal: Int32,
        expected: ProcessStartIdentity?,
        allowExecutableReplacement: Bool = false
    ) -> Bool {
        guard let expected else { return false }
        if allowExecutableReplacement {
            // A shebang script is exec'd by /bin/sh, so proc_pidpath may differ
            // from the path captured immediately after fork. PID reuse is still
            // rejected because start time + uid must match exactly.
            guard let current = ProcessStartIdentity.current(pid: expected.pid),
                  current.startSeconds == expected.startSeconds,
                  current.startMicroseconds == expected.startMicroseconds,
                  current.uid == expected.uid else {
                return false
            }
            return kill(expected.pid, signal) == 0
        }
        guard case .matches = decision(expected: expected) else { return false }
        return kill(expected.pid, signal) == 0
    }
}
