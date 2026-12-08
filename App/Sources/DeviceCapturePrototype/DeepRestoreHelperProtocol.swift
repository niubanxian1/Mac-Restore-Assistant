import Foundation

/// 深度诊断子进程（`Contents/Helpers/mra-deep-restore-helper`）的线协议。
///
/// 子进程在 stdout 上按行输出 JSON（无缓冲），每行一个对象。App 只消费
/// 结构化字段，从不解析人类可读日志；原始证据始终是子进程写出的独立日志文件。
enum DeepRestoreHelperEvent: Equatable, Sendable {
    case hello(frameworkVersion: String, symbolsResolved: Int, symbolsMissing: Int)
    case device(fingerprint: String, cpid: UInt32, bdid: UInt32, state: UInt32)
    case coverage(deviceCount: Int, fingerprintMatched: Bool, cpidMatched: Bool, bdidMatched: Bool)
    /// 子进程已在 `g.restore()` 调用前锁存 `gRestoreInFlight=1`。
    /// 收到本事件即表示「设备侧写入已不可中止」，普通 stop() 必须拒绝。
    case restoreSubmitting
    case restoreStarted(asyncResult: Int32)
    /// 子进程已进入「等待设备终态」阶段，附带预算秒数。
    case waiting(timeoutSeconds: Int)
    case options(keys: [String])
    case keptAlive
    case optionsEffective(restoreBehavior: String)
    case callback(sequence: Int, status: String, operation: String, logType: Int, bytes: Int)
    case terminal(sequence: Int, status: String)
    case prewarmBundleMutation(reason: String)
    case logFile(path: String, bytes: Int)
    case refused(reason: String)
    case final(deviceResult: DeepRestoreDeviceResult, interrupted: Bool,
               logBytes: Int, fingerprint: String?, reason: String, lastStatus: String)
    case unknown(kind: String)
}

enum DeepRestoreDeviceResult: String, Equatable, Sendable {
    case success
    case failure
    case unknown
}

/// 子进程退出码契约。
///
/// - `0`：观察到设备终态 `Successful`
/// - `3`：观察到设备终态 `Failed`
/// - `4`：无设备终态退出（被中断/超时），设备结果未知
/// - `2`：前置校验拒绝，未发起 Restore
/// - `5`：框架/ABI 错误，未发起 Restore
/// - 其他：按未知处理，并保守视为未观察到终态
///
/// 注意：`4` 与 `143`（SIGTERM）都**不是**设备成功；而一旦已经收到
/// `Successful`，即使进程随后以 143 退出，设备成功仍然成立。
enum DeepRestoreHelperExit: Int, Equatable {
    case deviceSuccess = 0
    case deviceFailure = 3
    case noTerminal = 4
    case refused = 2
    case frameworkError = 5
    case terminated = 143
    case unknown = -1

    /// 信号分类：只有 SIGTERM/SIGINT 代表"用户停止"，崩溃类信号一律 unknown（P1-3）。
    static func fromSignal(_ signal: Int32) -> DeepRestoreHelperExit {
        (signal == SIGTERM || signal == SIGINT) ? .terminated : .unknown
    }

    init(code: Int32) {
        switch code {
        case 0: self = .deviceSuccess
        case 3: self = .deviceFailure
        case 4: self = .noTerminal
        case 2: self = .refused
        case 5: self = .frameworkError
        case 143: self = .terminated
        default: self = .unknown
        }
    }
}

/// 子进程一次运行的完整结果（JSONL 事件 + 退出码 + 原始日志事实）。
struct DeepRestoreHelperOutcome: Equatable, Sendable {
    var exit: DeepRestoreHelperExit
    var terminalDeviceResult: DeepRestoreDeviceResult?
    var interrupted: Bool
    var logFilePath: String?
    var logBytes: Int
    var callbackCount: Int
    var duplicateTerminalCount: Int
    var malformedLineCount: Int
    var events: [DeepRestoreHelperEvent]
    var stderrTail: String

    /// 设备结果优先级：**首个有效终态**锁定。退出码本身不能构成成功；
    /// 只有显式终态事件才能产生 `.success`（P0）。
    var deviceResult: DeepRestoreDeviceResult {
        if let terminalDeviceResult { return terminalDeviceResult }
        return exit == .deviceFailure ? .failure : .unknown
    }

    var stoppedBySignal: Bool { exit == .terminated }
}

enum DeepRestoreHelperJSONL {
    static let maximumLineBytes = 256 * 1024

    /// 单行解析。任何结构不符/半行都返回 nil，由调用方计入 malformed。
    static func decode(line: String) -> DeepRestoreHelperEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = object["event"] as? String else { return nil }
        switch kind {
        case "hello":
            return .hello(
                frameworkVersion: object["frameworkVersion"] as? String ?? "",
                symbolsResolved: intValue(object["symbolsResolved"]),
                symbolsMissing: intValue(object["symbolsMissing"]))
        case "device":
            guard let fingerprint = object["fingerprint"] as? String else { return nil }
            return .device(
                fingerprint: fingerprint,
                cpid: uint32(object["cpid"]),
                bdid: uint32(object["bdid"]),
                state: uint32(object["state"]))
        case "coverage":
            return .coverage(
                deviceCount: intValue(object["deviceCount"]),
                fingerprintMatched: boolValue(object["fingerprintMatched"]),
                cpidMatched: boolValue(object["cpidMatched"]),
                bdidMatched: boolValue(object["bdidMatched"]))
        case "restore_submitting":
            return .restoreSubmitting
        case "restore_started":
            return .restoreStarted(asyncResult: Int32(intValue(object["asyncResult"])))
        case "waiting":
            return .waiting(timeoutSeconds: intValue(object["timeoutSeconds"]))
        case "options":
            return .options(keys: arrayOfStrings(object["keys"]))
        case "kept_alive":
            return .keptAlive
        case "options_effective":
            return .optionsEffective(restoreBehavior: object["restoreBehavior"] as? String ?? "-")
        case "callback":
            return .callback(
                sequence: intValue(object["seq"]),
                status: object["status"] as? String ?? "",
                operation: object["operation"] as? String ?? "",
                logType: intValue(object["logType"]),
                bytes: intValue(object["bytes"]))
        case "prewarm_bundle_mutation":
            return .prewarmBundleMutation(
                reason: object["reason"] as? String ?? "BUNDLE_CHANGED")
        case "terminal":
            // P0: an event without an explicit terminal=true is not a terminal.
            guard boolValue(object["terminal"]) == true else {
                return .unknown(kind: "terminal_without_true")
            }
            return .terminal(
                sequence: intValue(object["seq"]),
                status: object["status"] as? String ?? "")
        case "log_file":
            return .logFile(
                path: object["path"] as? String ?? "",
                bytes: intValue(object["bytes"]))
        case "refused":
            return .refused(reason: object["reason"] as? String ?? "UNKNOWN")
        case "final":
            let raw = (object["deviceResult"] as? String ?? "unknown").lowercased()
            return .final(
                deviceResult: DeepRestoreDeviceResult(rawValue: raw) ?? .unknown,
                interrupted: boolValue(object["interrupted"]),
                logBytes: intValue(object["logBytes"]),
                fingerprint: object["fingerprint"] as? String,
                reason: (object["reason"] as? String ?? "UNKNOWN").uppercased(),
                lastStatus: object["lastStatus"] as? String ?? "-")
        default:
            return .unknown(kind: kind)
        }
    }

    private static func intValue(_ any: Any?) -> Int {
        if let value = any as? NSNumber { return value.intValue }
        if let value = any as? String, let parsed = Int(value) { return parsed }
        return 0
    }

    private static func uint32(_ any: Any?) -> UInt32 {
        if let value = any as? NSNumber { return value.uint32Value }
        if let value = any as? String, let parsed = UInt32(value) { return parsed }
        return 0
    }

    private static func arrayOfStrings(_ any: Any?) -> [String] {
        (any as? [Any])?.compactMap { $0 as? String } ?? []
    }

    private static func boolValue(_ any: Any?) -> Bool {
        if let value = any as? NSNumber { return value.boolValue }
        if let value = any as? String { return value.lowercased() == "yes" || value.lowercased() == "true" }
        return false
    }

    /// 把子进程输出按行切分；超长行（半行/损坏）计入 malformed 并丢弃。
    static func decodeStream(
        _ text: String,
        outcome: inout DeepRestoreHelperOutcome
    ) {
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            guard line.utf8.count <= maximumLineBytes else {
                outcome.malformedLineCount += 1
                continue
            }
            guard let event = decode(line: line) else {
                outcome.malformedLineCount += 1
                continue
            }
            outcome.events.append(event)
        }
    }
}
