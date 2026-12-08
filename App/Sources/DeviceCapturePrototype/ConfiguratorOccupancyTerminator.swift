import AppKit
import Darwin
import Foundation

/// R11.30（P1-1）：「结束相关进程并刷新」的唯一安全策略与执行器。
///
/// 严格白名单：
/// - `Apple Configurator`（`com.apple.configurator.ui`）只走
///   `NSRunningApplication.terminate()` 的温和退出；
/// - 用户态 XPC `DeviceService` / `SmartHubService` 只发 `TERM` 信号
///   （与 `ConfiguratorResetSignal.terminate` 同一语义）。
///
/// 明确禁止：`cfgutil`、`AMRestore`、`MobileDeviceUpdater`、`usbd`
/// 以及任何不在白名单内的进程。本模块不会升级为 KILL，也不会触碰系统守护进程。
struct ConfiguratorOccupancyProcess: Equatable, Sendable {
    let pid: pid_t
    let executableName: String
    let displayName: String
    /// `proc_pidpath` 复核出的完整可执行路径；空串表示调用方未提供（仅测试夹具）。
    var executablePath: String = ""
    /// R11.32A3（P2-7）：枚举时捕获的进程身份（PID + 启动时间 + UID + 路径）。
    /// 生产枚举必须填写；发 TERM 前重新核对，禁止 PID 复用 / 可执行文件替换。
    var startIdentity: ProcessStartIdentity? = nil
}

/// R11.32A3（P2-7）：进程枚举的确定/不确定结果。
///
/// `pgrep` 超时、失败、输出不完整或无法取得 `proc_pidpath` 时必须返回
/// `.unconfirmed`，调用方按「无法确认」处理，绝不能当成 0 进程放行。
enum ConfiguratorOccupancyProcessObservation: Equatable, Sendable {
    case confirmed([ConfiguratorOccupancyProcess])
    case unconfirmed(String)
}

struct ConfiguratorOccupancyTerminationReport: Equatable, Sendable {
    var quitApplications: [String] = []
    var terminatedXPC: [String] = []
    var skipped: [String] = []
    var failures: [String] = []
    /// R11.32A3（P2-7）：进程状态无法确认（pgrep 超时/失败/输出不完整）。
    /// 绝不能当成「0 个进程、可放行清理」。
    var occupancyUnconfirmed = false

    var succeeded: Bool { failures.isEmpty && !occupancyUnconfirmed }

    var summary: String {
        var pieces: [String] = []
        if !quitApplications.isEmpty {
            pieces.append("已退出 " + quitApplications.joined(separator: "、"))
        }
        if !terminatedXPC.isEmpty {
            pieces.append("已结束 " + terminatedXPC.joined(separator: "、"))
        }
        if !skipped.isEmpty {
            pieces.append("跳过 " + skipped.joined(separator: "、"))
        }
        if !failures.isEmpty {
            pieces.append("失败 " + failures.joined(separator: "、"))
        }
        return pieces.isEmpty ? "未发现需要结束的白名单进程。" : pieces.joined(separator: "；")
    }
}

@MainActor
enum ConfiguratorOccupancyTerminator {
    /// 唯一允许「退出」的 App 白名单。
    nonisolated static let allowedApplicationBundleIdentifiers: [String] = [
        "com.apple.configurator.ui",
    ]

    /// 唯一允许「TERM」的用户态 XPC 可执行文件名（小写比较）。
    nonisolated static let allowedXPCExecutableNames: Set<String> = [
        "deviceservice",
        "smarthubservice",
        "com.apple.configurator.xpc.deviceservice",
        "com.apple.configurator.xpc.smarthubservice",
    ]

    /// 绝不允许本模块结束的进程（即使它们出现在占用列表里）。
    nonisolated static let forbiddenExecutableNames: Set<String> = [
        "cfgutil",
        "amrestore",
        "mobiledeviceupdater",
        "usbd",
    ]

    /// 门禁：三项任一成立即禁止结束进程并刷新。
    nonisolated static func gateReason(
        restoreActive: Bool,
        operationBusy: Bool,
        unknownTransaction: Bool
    ) -> String? {
        if restoreActive {
            return "当前有恢复任务在执行，禁止结束相关进程。"
        }
        if operationBusy {
            return "当前有其他恢复操作占用中，禁止结束相关进程。"
        }
        if unknownTransaction {
            return "上次刷机状态未知，禁止结束相关进程；请先人工核实设备状态。"
        }
        return nil
    }

    nonisolated static func normalizedExecutable(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    nonisolated static func isForbiddenExecutable(_ name: String) -> Bool {
        forbiddenExecutableNames.contains(normalizedExecutable(name))
    }

    nonisolated static func isWhitelistedXPCExecutable(_ name: String) -> Bool {
        allowedXPCExecutableNames.contains(normalizedExecutable(name))
    }

    nonisolated static func isWhitelistedApplicationBundle(
        _ bundleIdentifier: String
    ) -> Bool {
        allowedApplicationBundleIdentifiers.contains(bundleIdentifier)
    }

    /// 白名单候选是否值得提供「结束相关进程并刷新」入口。
    /// 只有占用名里**至少包含一个**白名单目标时才显示；含 cfgutil / AMRestore
    /// 等禁止项时不会被本模块处理（它们保持占用，清理继续置灰）。
    nonisolated static func hasWhitelistedTarget(in processNames: [String]) -> Bool {
        processNames.contains { raw in
            let name = URL(fileURLWithPath: raw).lastPathComponent
            guard !isForbiddenExecutable(name),
                  isWhitelistedXPCExecutable(name) else { return false }
            // R11.32A2（Fix 2.3）：真实路径必须位于 Apple Configurator.app 内。
            return ConfiguratorProcessIdentity.isConfiguratorExecutable(raw)
        }
    }

    /// 完整 `proc_pidpath` 白名单：只有 Apple Configurator.app 内的
    /// DeviceService / SmartHubService 才允许接收 TERM。
    nonisolated static func isApprovedXPCProcessPath(_ raw: String) -> Bool {
        ConfiguratorProcessIdentity.isConfiguratorExecutable(raw)
    }

    // MARK: - 执行

    /// 温和退出 Apple Configurator，并只对白名单用户态 XPC 发 TERM。
    /// 所有副作用都通过可注入闭包完成，单测不会真的结束任何进程。
    ///
    /// R11.32A3（P2-7）：
    /// - 发 TERM 前必须用 `ProcessIdentityGuard` 复核 PID + 启动时间 + UID +
    ///   规范路径全部一致（禁止可执行文件替换 / PID 复用），并复核路径与
    ///   目标服务名一致；
    /// - GUI `terminate()` 也先核实实际应用位于 `/Applications/Apple Configurator.app`；
    /// - `pgrep` 超时/失败/输出不完整 → 「无法确认」，绝不当作 0 进程放行；
    /// - 发 TERM 后重新扫描，占用未消失不得宣称成功。
    static func terminateWhitelistedProcesses(
        appLister: (String) -> [NSRunningApplication] = {
            NSRunningApplication.runningApplications(
                withBundleIdentifier: $0)
        },
        processLister: (() -> [ConfiguratorOccupancyProcess])? = nil,
        termSender: ((pid_t) -> Bool)? = nil,
        restoreGate: () -> RestoreBundleRestoreGate = { .clear },
        rescanLister: (() -> [ConfiguratorOccupancyProcess])? = nil,
        processObservation:
            (() -> ConfiguratorOccupancyProcessObservation)? = nil,
        rescanObservation:
            (() -> ConfiguratorOccupancyProcessObservation)? = nil
    ) async -> ConfiguratorOccupancyTerminationReport {
        var report = ConfiguratorOccupancyTerminationReport()
        // R11.32A2（Fix 2.3）：跨进程租约/在制事务/UNKNOWN 门禁。
        // 生产调用方传入 `RestoreBundleRestoreGateEvaluator.live()`；
        // 单测默认 `.clear`，绝不探测真实租约。
        let gate = restoreGate()
        if !gate.isClear {
            report.failures.append(
                "恢复门禁阻断：" + (gate.blockingReason ?? "状态未知"))
            return report
        }

        for bundleIdentifier in allowedApplicationBundleIdentifiers {
            for application in appLister(bundleIdentifier) {
                guard isWhitelistedApplicationBundle(
                    application.bundleIdentifier ?? "") else {
                    report.skipped.append(
                        application.localizedName ?? "未知应用")
                    continue
                }
                let name = application.localizedName
                    ?? application.bundleIdentifier
                    ?? "Apple Configurator"
                // R11.32A3（P2-7）：GUI 终止前核实实际应用路径，禁止替换 App。
                guard isApprovedApplicationInstance(
                    bundleURL: application.bundleURL,
                    bundleIdentifier: application.bundleIdentifier) else {
                    report.failures.append("路径未通过核实，拒绝退出：\(name)")
                    continue
                }
                if application.terminate() {
                    report.quitApplications.append(name)
                } else {
                    report.failures.append("退出失败：\(name)")
                }
            }
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let liveObservation: ConfiguratorOccupancyProcessObservation
        if let processObservation {
            liveObservation = processObservation()
        } else if let processLister {
            liveObservation = .confirmed(processLister())
        } else {
            liveObservation = liveWhitelistedXPCProcessObservation()
        }
        switch liveObservation {
        case .unconfirmed(let reason):
            // 无法确认 → 绝不继续发信号，也绝不当成「0 个进程」。
            report.occupancyUnconfirmed = true
            report.failures.append("无法确认相关进程状态：" + reason)
        case .confirmed(let processes):
            for process in processes {
                guard process.pid != ownPID,
                      !isForbiddenExecutable(process.executableName),
                      isWhitelistedXPCExecutable(process.executableName) else {
                    report.skipped.append(process.displayName)
                    continue
                }
                // 空路径只可能来自测试夹具；生产 lister 永远填完整路径。
                if !process.executablePath.isEmpty {
                    guard isApprovedXPCProcessPath(process.executablePath),
                          serviceBasenameMatchesTarget(
                            process.executableName,
                            path: process.executablePath) else {
                        report.skipped.append(process.displayName)
                        continue
                    }
                }
                // R11.32A3（P2-7）：PID + 启动时间 + UID + 路径全部一致才允许发 TERM。
                if let identity = process.startIdentity {
                    guard case .matches = ProcessIdentityGuard.decision(
                        expected: identity) else {
                        report.skipped.append(
                            process.displayName + "（进程身份已变化）")
                        continue
                    }
                }
                let sent = signalTermination(
                    pid: process.pid,
                    identity: process.startIdentity,
                    termSender: termSender)
                if sent {
                    report.terminatedXPC.append(process.displayName)
                } else {
                    report.failures.append("结束失败：\(process.displayName)")
                }
            }
        }

        // 给系统一小段时间完成退出。
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        // R11.32A3（P2-7）：重新扫描；只有确认占用消失才允许后续清理放行。
        let rescan: ConfiguratorOccupancyProcessObservation?
        if let rescanObservation {
            rescan = rescanObservation()
        } else if let rescanLister {
            rescan = .confirmed(rescanLister())
        } else if processLister == nil, processObservation == nil {
            rescan = liveWhitelistedXPCProcessObservation()
        } else {
            // 注入夹具路径：调用方未提供 rescan 时不探测真实系统进程。
            rescan = nil
        }
        if let rescan {
            switch rescan {
            case .unconfirmed(let reason):
                report.occupancyUnconfirmed = true
                report.failures.append("终止后无法确认相关进程状态：" + reason)
            case .confirmed(let remaining):
                let stillOccupied = remaining
                    .filter { $0.pid != ownPID }
                    .filter {
                        !isForbiddenExecutable($0.executableName)
                            && isWhitelistedXPCExecutable($0.executableName)
                    }
                if !stillOccupied.isEmpty {
                    report.failures.append(
                        "占用未消失："
                            + stillOccupied.map(\.displayName).joined(separator: "、"))
                }
            }
        }
        return report
    }

    /// R11.32A3（P2-7）：TERM 的唯一出口。
    ///
    /// - 有捕获身份时：先 `ProcessIdentityGuard` 复核，再用
    ///   `signalIfSafe` 发 TERM（禁止可执行文件替换）；
    /// - 无身份（仅测试夹具注入 `termSender`）：沿用注入闭包。
    nonisolated static func signalTermination(
        pid: pid_t,
        identity: ProcessStartIdentity?,
        termSender: ((pid_t) -> Bool)?
    ) -> Bool {
        if let identity {
            return ProcessIdentityGuard.signalIfSafe(
                SIGTERM, expected: identity)
        }
        return termSender?(pid) ?? false
    }

    /// R11.32A3（P2-7）：路径 basename 必须与目标服务名一致。
    nonisolated static func serviceBasenameMatchesTarget(
        _ executableName: String,
        path: String
    ) -> Bool {
        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else { return true }
        let pathName = URL(fileURLWithPath: trimmedPath)
            .lastPathComponent
            .lowercased()
        let target = normalizedExecutable(executableName)
        if target.contains("deviceservice") {
            return pathName.contains("deviceservice")
        }
        if target.contains("smarthubservice") {
            return pathName.contains("smarthubservice")
        }
        return false
    }

    /// R11.32A3（P2-7）：GUI 终止前的实际应用路径核实。
    nonisolated static func isApprovedApplicationInstance(
        bundleURL: URL?,
        bundleIdentifier: String?
    ) -> Bool {
        guard isWhitelistedApplicationBundle(bundleIdentifier ?? ""),
              let bundleURL else { return false }
        let expected = String(
            ConfiguratorProcessIdentity.applicationPrefix.dropLast())
        return ConfiguratorProcessIdentity.normalizedPath(bundleURL.path)
            == expected
    }

    /// 枚举当前用户下精确匹配白名单可执行名的进程。
    ///
    /// R11.32A3（P2-7）：`pgrep` 超时、失败、输出不完整，或 `pgrep` 命中但
    /// 无法取得 `proc_pidpath`，一律返回 `.unconfirmed`（fail-closed）。
    nonisolated static func liveWhitelistedXPCProcessObservation()
        -> ConfiguratorOccupancyProcessObservation {
        var result: [ConfiguratorOccupancyProcess] = []
        var seen = Set<pid_t>()
        for executable in [
            "DeviceService", "SmartHubService",
        ] {
            let pids: [pid_t]
            switch pidsMatchingExecutable(executable) {
            case .unconfirmed(let reason):
                return .unconfirmed(reason)
            case .confirmed(let values):
                pids = values
            }
            for pid in pids where !seen.contains(pid) {
                guard let path = ConfiguratorProcessIdentity.executablePath(
                    for: pid) else {
                    // pgrep 已命中却读不到路径 = 输出不完整，不能当作没有占用。
                    return .unconfirmed(
                        "无法读取进程 \(pid) 的可执行路径")
                }
                let name = URL(fileURLWithPath: path)
                    .lastPathComponent
                    .lowercased()
                guard isWhitelistedXPCExecutable(name),
                      !isForbiddenExecutable(name),
                      isApprovedXPCProcessPath(path) else {
                    // 系统同名服务 / MobileDeviceUpdater 绝不进入终止路径。
                    continue
                }
                guard let identity = ProcessStartIdentity.current(pid: pid) else {
                    return .unconfirmed(
                        "无法捕获进程 \(pid) 的启动身份")
                }
                seen.insert(pid)
                result.append(ConfiguratorOccupancyProcess(
                    pid: pid,
                    executableName: name,
                    displayName: executable,
                    executablePath: path,
                    startIdentity: identity))
            }
        }
        return .confirmed(result)
    }

    /// `pgrep -x`：硬超时 + 完整输出判定。
    private enum ConfiguratorPIDObservation {
        case confirmed([pid_t])
        case unconfirmed(String)
    }

    nonisolated private static func pidsMatchingExecutable(
        _ name: String
    ) -> ConfiguratorPIDObservation {
        let run = ObservedDeviceReader.runProcessWithHardTimeout(
            executable: URL(fileURLWithPath: "/usr/bin/pgrep"),
            arguments: ["-x", name],
            timeout: 2.5)
        guard !run.timedOut, run.stdoutReaderCompleted else {
            return .unconfirmed("pgrep 超时或输出读取未完成（\(name)）")
        }
        if run.exitCode == 1 {
            // pgrep(1)：无匹配进程属于确定结果（0 个）。
            return .confirmed([])
        }
        guard run.exitCode == 0 else {
            return .unconfirmed("pgrep 失败（\(name)，exit=\(run.exitCode ?? -1)）")
        }
        let text = String(decoding: run.stdout, as: UTF8.self)
        var pids: [pid_t] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            guard let pid = pid_t(line), pid > 0 else {
                return .unconfirmed("pgrep 输出不完整（\(name)）")
            }
            pids.append(pid)
        }
        return .confirmed(pids)
    }

    nonisolated private static func executableName(for pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * 1024)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let path = String(
            bytes: buffer.prefix(Int(length)), encoding: .utf8) ?? ""
        return URL(fileURLWithPath: path).lastPathComponent.lowercased()
    }
}
