import Foundation
import Darwin
import MRAHelperProtocol

/// Testable Helper policy and backend invocation helpers.
/// The listen loop stays in HelperMain.swift so this file can be compiled
/// into a library for Tests/MRAHelperTests without starting a socket server.
public enum MRAHelperCore {
    /// Owner+group read/write, no "other" access. Never world-writable.
    public static let desiredSocketPOSIXMode: mode_t = 0o660
    public static let staffGroupID: gid_t = 20

    public static func backendArguments(
        action: String,
        controller: String,
        portNumber: Int,
        rid: Int
    ) -> [String] {
        [
            action,
            mraBackendControllerFlag, controller,
            mraBackendPortNumberFlag, String(portNumber),
            mraBackendRIDFlag, String(rid),
        ]
    }

    /// Unsigned-test bypass is unreachable in a production build, and is also
    /// rejected when the Helper is bound to the production socket path.
    public static func allowsUnsignedTestBypass(
        environment: [String: String],
        socketPath: String,
        productionSocketPath: String = mraHelperSocketPath,
        testingBuild: Bool = false
    ) -> Bool {
        guard testingBuild else { return false }
        guard environment["MRA_HELPER_ALLOW_UNSIGNED_TEST"] == "1" else { return false }
        guard socketPath != productionSocketPath else { return false }
        return true
    }

    /// The daemon may start before a console user exists. Never inherit
    /// wheel/root from `/dev/console` in that window: ordinary local macOS
    /// accounts use the staff group (gid 20), and the client signature check
    /// remains the authorization boundary.
    public static func resolvedSocketGID(consoleGID: gid_t?) -> gid_t {
        if let consoleGID, consoleGID != 0 {
            if let group = getgrgid(consoleGID),
               String(cString: group.pointee.gr_name) == "staff" {
                return consoleGID
            }
        }
        return staffGroupID
    }

    public static func applySocketPermissions(path: String) throws {
        guard chmod(path, desiredSocketPOSIXMode) == 0 else {
            throw posixError("chmod")
        }
        let gid = resolvedSocketGID(consoleGID: consoleUserGid())
        let uid: uid_t
        if geteuid() == 0 {
            uid = 0
        } else {
            var st = stat()
            uid = lstat(path, &st) == 0 ? st.st_uid : geteuid()
        }
        if chown(path, uid, gid) != 0, geteuid() == 0 {
            throw posixError("chown")
        }
    }

    public static func posixMode(at path: String) throws -> mode_t {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            throw posixError("lstat")
        }
        return st.st_mode & 0o777
    }

    public static func posixGroupID(at path: String) throws -> gid_t {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            throw posixError("lstat")
        }
        return st.st_gid
    }

    public static func runBackend(
        action: String,
        controller: String,
        portNumber: Int,
        rid: Int,
        backendPath: String,
        timeout: TimeInterval? = nil
    ) -> (Int32, String, String) {
        guard FileManager.default.isExecutableFile(atPath: backendPath) else {
            return (-1, "", "BACKEND_MISSING")
        }
        let drained = runProcessDrainingOutput(
            executable: backendPath,
            arguments: backendArguments(
                action: action, controller: controller, portNumber: portNumber, rid: rid),
            stdoutLimit: 8 * 1024 * 1024,
            stderrLimit: 64 * 1024,
            timeout: timeout)
        return (drained.exitCode, drained.stdout, drained.stderr)
    }

    /// 有界、并发排空的子进程执行入口。
    ///
    /// P1-5：`waitUntilExit()` 之前必须已经在读 stdout/stderr；否则子进程写满
    /// 管道缓冲后会永久阻塞（root helper 也会被拖死）。这里用 readabilityHandler
    /// 在等待期间持续排空，退出后再收尾残余字节，彻底消除管道死锁。
    public struct DrainedProcessOutput: Sendable {
        public let exitCode: Int32
        public let stdout: String
        public let stderr: String
        public let timedOut: Bool
    }

    final class BoundedBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()
        private let limit: Int
        init(limit: Int) { self.limit = limit }
        func append(_ data: Data) {
            guard !data.isEmpty else { return }
            lock.lock()
            if storage.count < limit {
                storage.append(data.prefix(limit - storage.count))
            }
            lock.unlock()
        }
        func text() -> String {
            lock.lock(); defer { lock.unlock() }
            return String(decoding: storage, as: UTF8.self)
        }
    }

    public static func runProcessDrainingOutput(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        stdoutLimit: Int = 8 * 1024 * 1024,
        stderrLimit: Int = 64 * 1024,
        timeout: TimeInterval? = nil,
        onLaunched: ((Process) -> Void)? = nil,
        onTerminated: ((Process) -> Void)? = nil
    ) -> DrainedProcessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let outBuffer = BoundedBuffer(limit: stdoutLimit)
        let errBuffer = BoundedBuffer(limit: stderrLimit)
        let outHandle = out.fileHandleForReading
        let errHandle = err.fileHandleForReading
        outHandle.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                outBuffer.append(data)
            }
        }
        errHandle.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                errBuffer.append(data)
            }
        }
        do {
            try process.run()
        } catch {
            outHandle.readabilityHandler = nil
            errHandle.readabilityHandler = nil
            onTerminated?(process)
            return DrainedProcessOutput(
                exitCode: -1, stdout: "", stderr: "SPAWN_FAILED",
                timedOut: false)
        }
        onLaunched?(process)
        var timedOut = false
        if let timeout {
            let deadline = Date().addingTimeInterval(max(0.05, timeout))
            while process.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if process.isRunning {
                timedOut = true
                process.terminate()
                let killDeadline = Date().addingTimeInterval(0.5)
                while process.isRunning && Date() < killDeadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
        }
        process.waitUntilExit()
        onTerminated?(process)
        // 退出后清掉 handler，再把管道里剩下的字节读干净（此时写端已关闭，不会阻塞）。
        outHandle.readabilityHandler = nil
        errHandle.readabilityHandler = nil
        if let rest = try? outHandle.readToEnd(), !rest.isEmpty {
            outBuffer.append(rest)
        }
        if let rest = try? errHandle.readToEnd(), !rest.isEmpty {
            errBuffer.append(rest)
        }
        return DrainedProcessOutput(
            exitCode: process.terminationStatus,
            stdout: outBuffer.text(),
            stderr: errBuffer.text(),
            timedOut: timedOut)
    }

    public static func consoleUserGid() -> gid_t? {
        var st = stat()
        guard stat("/dev/console", &st) == 0 else { return nil }
        guard let pw = getpwuid(st.st_uid) else { return nil }
        return pw.pointee.pw_gid
    }


    /// Upper bound for a single newline-delimited request on the Helper socket.
    public static let maxRequestBytes = 64 * 1024
    /// In-flight accepted connections the Helper will handle at once.
    public static let maxConcurrentConnections = 8
    /// Read deadline for a single client connection.
    public static let connectionReadTimeout: TimeInterval = 5

    public enum RequestAccumulation: Equatable {
        case needMore
        case complete(Data)
        case tooLarge
    }

    /// Accumulate one newline-delimited request. Fail closed when the first
    /// line would exceed `maxBytes`. Bytes past the first newline are ignored.
    public static func accumulateRequest(
        buffer: inout Data,
        incoming: Data,
        maxBytes: Int = maxRequestBytes
    ) -> RequestAccumulation {
        if let newline = incoming.firstIndex(of: 0x0A) {
            let lineByteCount = buffer.count + incoming.distance(from: incoming.startIndex, to: newline)
            if lineByteCount > maxBytes {
                return .tooLarge
            }
            buffer.append(incoming)
            if let idx = buffer.firstIndex(of: 0x0A) {
                return .complete(Data(buffer[..<idx]))
            }
            return .needMore
        }
        if buffer.count + incoming.count > maxBytes {
            return .tooLarge
        }
        buffer.append(incoming)
        return .needMore
    }

    public static func readHasTimedOut(
        startedAt: Date,
        now: Date = Date(),
        timeout: TimeInterval = connectionReadTimeout
    ) -> Bool {
        return now.timeIntervalSince(startedAt) >= timeout
    }

    public final class ConnectionLimiter: @unchecked Sendable {
        public let maxConcurrent: Int
        private let lock = NSLock()
        private var active = 0

        public init(maxConcurrent: Int = MRAHelperCore.maxConcurrentConnections) {
            self.maxConcurrent = maxConcurrent
        }

        /// Returns false when the Helper is already at capacity. The caller
        /// must invoke `end()` exactly once after a successful `tryBegin()`.
        public func tryBegin() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard active < maxConcurrent else { return false }
            active += 1
            return true
        }

        public func end() {
            lock.lock()
            defer { lock.unlock() }
            if active > 0 { active -= 1 }
        }
    }

    private static func posixError(_ op: String) -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(errno),
            userInfo: [NSLocalizedDescriptionKey: "\(op) failed: \(String(cString: strerror(errno)))"])
    }
}
