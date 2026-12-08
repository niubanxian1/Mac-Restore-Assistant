import Darwin
import Foundation

/// R11.3 unified persistent restore transaction. One marker is written before
/// every standard/prewarm/deep attempt and only an explicit terminal cleanup or
/// operator acknowledgement may remove it. Absence of a PID is never recovery.
struct RestoreTransactionRecord: Codable, Equatable, Sendable {
    static let schemaVersion = 2
    enum Backend: String, Codable, Sendable { case cfgutil, prewarm, deepHelper }
    enum Operation: String, Codable, Sendable { case restore, revive, t2 }

    var v: Int = schemaVersion
    var sessionID: String
    var attemptID: String
    var backend: Backend
    var operation: Operation
    var portKey: String?
    var ecidIdentity: String?
    var processStartIdentity: ProcessStartIdentity?
    var startedAt: String
    var lastTrustedState: String
}

/// pid + start time + executable path + uid. Signals are sent only when all four
/// still match the process observed at launch.
struct ProcessStartIdentity: Codable, Equatable, Sendable {
    let pid: Int32
    let startSeconds: Int64
    let startMicroseconds: Int64
    let executablePath: String
    let uid: UInt32

    static func current(pid: Int32 = getpid()) -> ProcessStartIdentity? {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size))
        guard got == Int32(size) else { return nil }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &path, UInt32(MAXPATHLEN))
        guard length > 0 else { return nil }
        return ProcessStartIdentity(
            pid: pid,
            startSeconds: Int64(info.pbi_start_tvsec),
            startMicroseconds: Int64(info.pbi_start_tvusec),
            executablePath: String(cString: path),
            uid: info.pbi_uid)
    }

    func stillMatches() -> Bool {
        guard let now = Self.current(pid: pid) else { return false }
        return now.startSeconds == startSeconds
            && now.startMicroseconds == startMicroseconds
            && now.executablePath == executablePath
            && now.uid == uid
    }
}

/// R11.31.3B（P1-3）：事务目录探测结果三态（目录不存在 / 确认空 / 有内容 /
/// 读取或枚举失败）。
///
/// 旧实现在枚举失败时把 `try?` 折叠成空数组，导致「目录存在但读不了」被误判为
/// 「没有未知事务」而放行新刷机。这里显式区分，读取失败必须 fail-closed。
enum RestoreTransactionDirectoryInspection: Equatable, Sendable {
    case absent
    case empty
    case present([URL])
    case unreadable(String)

    /// 事务文件列表（仅 `.present` 有值）。
    var files: [URL] {
        if case .present(let files) = self { return files }
        return []
    }

    /// true = 存在未决事务或无法确认状态，必须阻断新刷机。
    var isBlocking: Bool {
        switch self {
        case .absent, .empty: return false
        case .present, .unreadable: return true
        }
    }

    /// 读取失败时给用户的中文原因（其他状态为 nil）。
    var failureReason: String? {
        if case .unreadable(let reason) = self { return reason }
        return nil
    }
}

enum RestoreTransactionStore {
    /// fail-closed 原因文案：目录在、但无法枚举内容。
    static let unreadableTransactionsDirectoryMessage =
        "事务目录存在但无法读取，为避免覆盖未知状态已阻止新任务；请恢复权限/磁盘后重试。"

    static func markerURL(for lockURL: URL) -> URL {
        URL(fileURLWithPath: lockURL.path + ".inprogress")
    }

    static func transactionsDirectory(for lockURL: URL) -> URL {
        URL(fileURLWithPath: lockURL.path + ".transactions", isDirectory: true)
    }

    static func transactionURL(for lockURL: URL, attemptID: UUID) -> URL {
        transactionsDirectory(for: lockURL)
            .appendingPathComponent(attemptID.uuidString + ".json")
    }

    /// 三态探测事务目录。`directoryLister` / `fileExists` 可注入，便于在
    /// 不破坏真实目录权限的前提下复现枚举失败。
    static func inspectTransactionDirectory(
        for lockURL: URL,
        fileManager: FileManager = .default,
        directoryLister: ((String) throws -> [String])? = nil,
        fileExists: ((String) -> Bool)? = nil
    ) -> RestoreTransactionDirectoryInspection {
        let directory = transactionsDirectory(for: lockURL)
        let legacyMarker = markerURL(for: lockURL)
        let exists = fileExists ?? { fileManager.fileExists(atPath: $0) }
        let list = directoryLister
            ?? { try fileManager.contentsOfDirectory(atPath: $0) }
        let names: [String]
        do {
            names = try list(directory.path)
        } catch {
            // 确认不存在：允许；其余错误（权限、I/O）必须 fail-closed。
            if isMissingDirectoryError(error) {
                return exists(legacyMarker.path)
                    ? .present([legacyMarker]) : .absent
            }
            return .unreadable(unreadableTransactionsDirectoryMessage)
        }
        let perAttempt = names
            .filter { $0.hasSuffix(".json") }
            .sorted()
            .map { directory.appendingPathComponent($0) }
        var files = perAttempt
        if exists(legacyMarker.path) { files.append(legacyMarker) }
        return files.isEmpty ? .empty : .present(files)
    }

    /// 是否为「目录/文件不存在」类错误（ENOENT），而非读取失败。
    static func isMissingDirectoryError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == NSFileNoSuchFileError
            || nsError.code == NSFileReadNoSuchFileError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain,
           nsError.code == Int(ENOENT) {
            return true
        }
        return false
    }

    /// All per-attempt transaction files plus the legacy single marker.
    static func transactionFiles(for lockURL: URL) -> [URL] {
        inspectTransactionDirectory(for: lockURL).files
    }

    static func write(_ record: RestoreTransactionRecord, to url: URL) -> Bool {
        guard let data = try? JSONEncoder().encode(record) else { return false }
        let directory = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            do {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            } catch { return false }
        }
        let temp = URL(fileURLWithPath: url.path + ".tmp.\(getpid())")
        var fd: Int32 = -1
        repeat { fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600) }
        while fd < 0 && errno == EINTR
        guard fd >= 0 else { return false }
        let wrote = data.withUnsafeBytes { raw -> Int in
            guard let p = raw.baseAddress else { return -1 }
            return Darwin.write(fd, p, raw.count)
        }
        guard wrote == data.count, fsync(fd) == 0 else { close(fd); unlink(temp.path); return false }
        close(fd)
        guard rename(temp.path, url.path) == 0 else { unlink(temp.path); return false }
        let parentFD = open(url.deletingLastPathComponent().path,
                            O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parentFD >= 0 else { return false }
        let parentSynced = fsync(parentFD) == 0
        let parentErrno = errno
        close(parentFD)
        if !parentSynced {
            errno = parentErrno
            return false
        }
        return true
    }

    static func read(from url: URL) -> (record: RestoreTransactionRecord?, error: String?) {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 { return (nil, errno == ENOENT ? nil : "unreadable errno \(errno)") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0, st.st_size <= 16_384 else {
            return (nil, "invalid transaction file")
        }
        var data = Data(count: Int(st.st_size))
        let n = data.withUnsafeMutableBytes { raw -> Int in
            guard let p = raw.baseAddress else { return -1 }
            return Darwin.read(fd, p, raw.count)
        }
        guard n == data.count,
              let record = try? JSONDecoder().decode(RestoreTransactionRecord.self, from: data),
              record.v == RestoreTransactionRecord.schemaVersion else {
            return (nil, "corrupt or unsupported transaction record")
        }
        return (record, nil)
    }
}
