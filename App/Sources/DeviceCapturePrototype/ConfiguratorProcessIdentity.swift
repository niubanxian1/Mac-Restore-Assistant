import Darwin
import Foundation

/// R11.32A2（Fix 2）：Configurator / DeviceService 进程口径的唯一事实来源。
///
/// 关键区分（双审计实锤）：
/// - macOS 系统常驻的
///   `/System/Library/PrivateFrameworks/MobileDevice.framework/.../MobileDeviceUpdater`
///   不是 Apple Configurator 占用，**绝不**锁死清理；
/// - `DeviceService` / `SmartHubService` / `Apple Configurator` 只有真实可执行路径
///   位于 `/Applications/Apple Configurator.app/Contents/...` 时才算占用；
/// - 任何无法用 `proc_pidpath` 复核路径的候选，一律不作为 Configurator 占用证据。
enum ConfiguratorProcessIdentity {
    static let applicationPrefix = "/Applications/Apple Configurator.app/"

    /// 允许视为 Configurator 用户态服务的完整可执行路径前缀。
    static var executablePrefix: String { applicationPrefix + "Contents/" }

    static func normalizedPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }

    /// 只有真实位于 Apple Configurator.app 内的可执行文件才算占用。
    static func isConfiguratorExecutable(_ raw: String) -> Bool {
        let path = normalizedPath(raw)
        guard path.hasPrefix(executablePrefix) else { return false }
        // 必须再有一段路径，排除仅命中 `.app/Contents/` 目录本身。
        return path.count > executablePrefix.count
    }

    /// `proc_pidpath` 复核（失败返回 nil，绝不按 comm 猜测）。
    static func executablePath(for pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let path = String(cString: buffer)
        return path.isEmpty ? nil : path
    }

    /// 通过 `ps -axo pid=,comm=` + `proc_pidpath` 构造 (pid, 绝对路径) 表。
    ///
    /// 硬超时复用 `ObservedDeviceReader.runProcessWithHardTimeout`，绝不在
    /// `/bin/ps` 上无限阻塞；任一环节失败返回 nil（调用方 fail-closed）。
    static func processPaths() -> [String]? {
        let run = ObservedDeviceReader.runProcessWithHardTimeout(
            executable: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axo", "pid=,comm="],
            timeout: 2.5)
        guard !run.timedOut, run.stdoutReaderCompleted, run.exitCode == 0 else {
            return nil
        }
        let text = String(decoding: run.stdout, as: UTF8.self)
        var paths: [String] = []
        var seen = Set<String>()
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let pieces = line.split(
                maxSplits: 1,
                whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = pieces.first, let pid = pid_t(first) else {
                continue
            }
            if let path = executablePath(for: pid) {
                if seen.insert(path).inserted { paths.append(path) }
            } else if pieces.count == 2 {
                let comm = pieces[1].trimmingCharacters(in: .whitespaces)
                if comm.hasPrefix("/"),
                   seen.insert(comm).inserted {
                    paths.append(comm)
                }
            }
        }
        return paths
    }

    /// 仅返回真实位于 Apple Configurator.app 内的可执行文件。
    static func configuratorExecutablePaths() -> [String]? {
        guard let paths = processPaths() else { return nil }
        return paths.filter(isConfiguratorExecutable)
    }
}
