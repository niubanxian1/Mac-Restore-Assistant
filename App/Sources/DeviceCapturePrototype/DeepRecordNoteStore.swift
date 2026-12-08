import Darwin
import Foundation

// MARK: - Session ID 安全规则
//
// 备注侧车（Module 3）与安全删除共用同一套会话 ID 规则。破坏性操作只接受
// `^[A-Za-z0-9_-]+$`：不含路径分隔符、不含 "." / ".."，因此目标永远是证据根
// 目录的**直接子目录名**。这里的逐字节实现与上面的正则完全等价，同时避免在
// 热路径上构造 NSRegularExpression。
enum DeepRestoreRecordIdentifier {
    /// 规范中声明的正则（供测试/证据引用；实现与之等价）。
    static let sessionIDPattern = "^[A-Za-z0-9_-]+$"

    /// 证据目录名是时间戳前缀 + UUID/哈希，远短于该上限。
    static let maximumSessionIDLength = 128

    static func isValidSessionID(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= maximumSessionIDLength else { return false }
        // ASCII-only：拒绝非 ASCII 同形字符，确保它不可能被路径解析改变。
        return raw.utf8.allSatisfy { byte in
            switch byte {
            case 0x30...0x39, // 0-9
                 0x41...0x5A, // A-Z
                 0x61...0x7A, // a-z
                 0x5F,       // _
                 0x2D:       // -
                return true
            default:
                return false
            }
        }
    }
}

// MARK: - 备注读取/写入错误
enum DeepRecordNoteError: Error, Equatable, LocalizedError {
    case invalidSessionID(String)
    case rootMissing(String)
    case rootPermissionDenied(String)
    case rootIsSymbolicLink(String)
    case rootNotDirectory(String)
    case sessionDirectoryMissing(String)
    case sessionDirectoryPermissionDenied(String)
    case sessionDirectoryIsSymbolicLink(String)
    case sessionDirectoryNotDirectory(String)
    case sessionDirectoryEscapedRoot(String)
    case textTooLarge(bytes: Int, limit: Int)
    case noteIsSymbolicLink(String)
    case noteNotRegularFile(String)
    case noteTooLarge(bytes: Int, limit: Int)
    case noteNotUTF8(String)
    case ioFailed(path: String, code: Int32)

    var errorDescription: String? {
        switch self {
        case .invalidSessionID:
            return "会话 ID 不合法；备注写入已拒绝。"
        case .rootMissing:
            return "找不到深度诊断记录目录。"
        case .rootPermissionDenied:
            return "系统拒绝访问深度诊断记录目录。"
        case .rootIsSymbolicLink, .sessionDirectoryIsSymbolicLink:
            return "记录目录是符号链接；安全策略拒绝跟随。"
        case .rootNotDirectory, .sessionDirectoryNotDirectory:
            return "记录路径不是目录。"
        case .sessionDirectoryMissing:
            return "找不到该会话目录。"
        case .sessionDirectoryPermissionDenied:
            return "系统拒绝访问该会话目录。"
        case .sessionDirectoryEscapedRoot:
            return "会话目录解析后落在记录根目录之外；已拒绝。"
        case .textTooLarge(let bytes, let limit):
            return "备注过长（\(bytes) 字节，上限 \(limit) 字节）。"
        case .noteIsSymbolicLink:
            return "备注文件是符号链接；安全策略拒绝跟随。"
        case .noteNotRegularFile:
            return "备注路径不是常规文件。"
        case .noteTooLarge(let bytes, let limit):
            return "备注文件异常偏大（\(bytes) 字节，上限 \(limit) 字节）。"
        case .noteNotUTF8:
            return "备注文件不是有效的 UTF-8 文本。"
        case .ioFailed:
            return "备注文件操作失败；原始证据未被修改。"
        }
    }
}

// MARK: - 备注侧车
//
// 每个深度诊断会话目录可以有一份 `user-note.json` 用户备注：
// - 内容：≤ 4 KiB 的 UTF-8 纯文本（文件名沿用 json 以保持命名空间稳定，内容不是 JSON）；
// - 权限：固定 0600；
// - 写入：同目录隐藏临时文件 + fsync + rename 原子替换，绝不就地改写；
// - 只触碰备注侧车本身，**绝不修改任何证据文件**；
// - 备注不是证据：R6/R9A 的清单与完整性校验按「已声明文件清单」逐项核对，
//   分享/导出允许清单同样按精确文件名排除它（见 `DeepRecordShareExportPolicy`）。
struct DeepRecordNoteStore {
    static let fileName = "user-note.json"
    static let maximumBytes = 4 * 1024
    static let filePermissions: mode_t = 0o600

    /// 证据根目录（与 `DeepRestoreHistoryStore` 读取的位置一致）。
    let root: URL

    init(root: URL) {
        self.root = root
    }

    init() {
        self.root = DeepRestoreHistoryStore.defaultRoot()
    }

    // MARK: 查询

    func noteExists(sessionID: String) -> Bool {
        (try? readNote(sessionID: sessionID)) != nil
    }

    /// 备注侧车的期望路径（同样先做根目录/会话目录校验）。
    func noteFileURL(sessionID: String) throws -> URL {
        try validatedSessionDirectoryURL(sessionID)
            .appendingPathComponent(Self.fileName)
    }

    /// 读取备注；没有备注返回 nil。读取失败（符号链接/过大/非 UTF-8）抛错，
    /// 由调用方决定是否只做展示降级。
    func readNote(sessionID: String) throws -> String? {
        let descriptor: Int32
        do {
            descriptor = try openValidatedSessionDirectory(sessionID)
        } catch let error as DeepRecordNoteError {
            switch error {
            case .rootMissing, .sessionDirectoryMissing:
                return nil
            default:
                throw error
            }
        }
        defer { close(descriptor) }
        return try readNoteContents(directoryDescriptor: descriptor)
    }

    // MARK: 写入/删除

    /// 原子写入备注，返回写入的 UTF-8 字节数。只创建/替备注侧车，不触碰证据。
    @discardableResult
    func writeNote(_ text: String, sessionID: String) throws -> Int {
        let data = Data(text.utf8)
        guard data.count <= Self.maximumBytes else {
            throw DeepRecordNoteError.textTooLarge(
                bytes: data.count,
                limit: Self.maximumBytes)
        }
        let descriptor = try openValidatedSessionDirectory(sessionID)
        defer { close(descriptor) }

        let temporaryName = ".\(Self.fileName).\(UUID().uuidString).tmp"
        let temporaryDescriptor = openat(
            descriptor,
            temporaryName,
            O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW,
            Self.filePermissions)
        guard temporaryDescriptor >= 0 else {
            throw DeepRecordNoteError.ioFailed(path: temporaryName, code: errno)
        }
        var temporaryDescriptorOpen = true
        func closeTemporary() {
            if temporaryDescriptorOpen {
                close(temporaryDescriptor)
                temporaryDescriptorOpen = false
            }
        }
        defer {
            closeTemporary()
            // 失败路径尽力清理临时文件；rename 成功后名字已不存在，ENOENT 无害。
            _ = unlinkat(descriptor, temporaryName, 0)
        }

        // 权限必须精确为 0600，不受调用方 umask 影响。
        guard fchmod(temporaryDescriptor, Self.filePermissions) == 0 else {
            throw DeepRecordNoteError.ioFailed(path: temporaryName, code: errno)
        }
        try writeAll(data, to: temporaryDescriptor, path: temporaryName)
        guard fsync(temporaryDescriptor) == 0 else {
            throw DeepRecordNoteError.ioFailed(path: temporaryName, code: errno)
        }
        closeTemporary()

        // renameat 原子替换备注槽位：只替换目录项，绝不跟随既有符号链接。
        guard renameat(descriptor, temporaryName, descriptor, Self.fileName) == 0 else {
            throw DeepRecordNoteError.ioFailed(path: Self.fileName, code: errno)
        }
        // 目录项持久化尽力而为；失败不影响本次原子替换的可见性。
        _ = fsync(descriptor)
        return data.count
    }

    /// 删除备注；没有备注是 no-op。只会 unlink 备注槽位本身。
    func removeNote(sessionID: String) throws {
        let descriptor: Int32
        do {
            descriptor = try openValidatedSessionDirectory(sessionID)
        } catch let error as DeepRecordNoteError {
            switch error {
            case .rootMissing, .sessionDirectoryMissing:
                return
            default:
                throw error
            }
        }
        defer { close(descriptor) }

        var noteStat = stat()
        guard fstatat(descriptor, Self.fileName, &noteStat, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw DeepRecordNoteError.ioFailed(path: Self.fileName, code: errno)
        }
        let type = noteStat.st_mode & S_IFMT
        if type == S_IFLNK {
            throw DeepRecordNoteError.noteIsSymbolicLink(Self.fileName)
        }
        guard type == S_IFREG else {
            throw DeepRecordNoteError.noteNotRegularFile(Self.fileName)
        }
        guard unlinkat(descriptor, Self.fileName, 0) == 0 else {
            throw DeepRecordNoteError.ioFailed(path: Self.fileName, code: errno)
        }
        _ = fsync(descriptor)
    }

    // MARK: - 内部实现

    private func readNoteContents(
        directoryDescriptor: Int32
    ) throws -> String? {
        let descriptor = openat(
            directoryDescriptor,
            Self.fileName,
            O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            if errno == ELOOP {
                throw DeepRecordNoteError.noteIsSymbolicLink(Self.fileName)
            }
            throw DeepRecordNoteError.ioFailed(path: Self.fileName, code: errno)
        }
        defer { close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            throw DeepRecordNoteError.ioFailed(path: Self.fileName, code: errno)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw DeepRecordNoteError.noteNotRegularFile(Self.fileName)
        }
        if info.st_size > off_t(Self.maximumBytes) {
            throw DeepRecordNoteError.noteTooLarge(
                bytes: Int(info.st_size),
                limit: Self.maximumBytes)
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(Int(info.st_size))
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let readCount = Darwin.read(descriptor, &buffer, buffer.count)
            if readCount < 0 {
                if errno == EINTR { continue }
                throw DeepRecordNoteError.ioFailed(path: Self.fileName, code: errno)
            }
            if readCount == 0 { break }
            bytes.append(contentsOf: buffer[0..<readCount])
            if bytes.count > Self.maximumBytes {
                throw DeepRecordNoteError.noteTooLarge(
                    bytes: bytes.count,
                    limit: Self.maximumBytes)
            }
        }
        guard let text = String(bytes: bytes, encoding: .utf8) else {
            throw DeepRecordNoteError.noteNotUTF8(Self.fileName)
        }
        return text
    }

    private func writeAll(_ data: Data, to descriptor: Int32, path: String) throws {
        var offset = 0
        let bytes = [UInt8](data)
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(
                    descriptor,
                    base.advanced(by: offset),
                    bytes.count - offset)
            }
            if written < 0 {
                if errno == EINTR { continue }
                throw DeepRecordNoteError.ioFailed(path: path, code: errno)
            }
            if written == 0 {
                throw DeepRecordNoteError.ioFailed(path: path, code: EIO)
            }
            offset += written
        }
    }

    // MARK: 路径校验

    /// 校验根目录与会话目录：两者都必须是真实目录、非符号链接，且会话目录在
    /// realpath 之后仍是根目录的直接子目录。返回打开该会话目录的只读 fd。
    private func openValidatedSessionDirectory(_ sessionID: String) throws -> Int32 {
        guard DeepRestoreRecordIdentifier.isValidSessionID(sessionID) else {
            throw DeepRecordNoteError.invalidSessionID(sessionID)
        }
        let sessionURL = try validatedSessionDirectoryURL(sessionID)
        let descriptor = open(
            sessionURL.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            switch errno {
            case ENOENT: throw DeepRecordNoteError.sessionDirectoryMissing(sessionID)
            case EPERM, EACCES:
                throw DeepRecordNoteError.sessionDirectoryPermissionDenied(sessionID)
            case ELOOP: throw DeepRecordNoteError.sessionDirectoryIsSymbolicLink(sessionID)
            case ENOTDIR: throw DeepRecordNoteError.sessionDirectoryNotDirectory(sessionID)
            default: throw DeepRecordNoteError.ioFailed(path: sessionURL.path, code: errno)
            }
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            let code = errno
            close(descriptor)
            throw DeepRecordNoteError.ioFailed(path: sessionURL.path, code: code)
        }
        return descriptor
    }

    private func validatedSessionDirectoryURL(_ sessionID: String) throws -> URL {
        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0 else {
            switch errno {
            case EINVAL, ENOENT: throw DeepRecordNoteError.rootMissing(root.path)
            case EPERM, EACCES: throw DeepRecordNoteError.rootPermissionDenied(root.path)
            default: throw DeepRecordNoteError.ioFailed(path: root.path, code: errno)
            }
        }
        let rootType = rootInfo.st_mode & S_IFMT
        if rootType == S_IFLNK {
            throw DeepRecordNoteError.rootIsSymbolicLink(root.path)
        }
        guard rootType == S_IFDIR else {
            throw DeepRecordNoteError.rootNotDirectory(root.path)
        }
        guard let canonicalRoot = Self.canonicalPath(of: root) else {
            throw DeepRecordNoteError.rootMissing(root.path)
        }

        let sessionURL = root.appendingPathComponent(sessionID, isDirectory: true)
        var sessionInfo = stat()
        guard lstat(sessionURL.path, &sessionInfo) == 0 else {
            switch errno {
            case ENOENT: throw DeepRecordNoteError.sessionDirectoryMissing(sessionID)
            case EPERM, EACCES:
                throw DeepRecordNoteError.sessionDirectoryPermissionDenied(sessionID)
            default: throw DeepRecordNoteError.ioFailed(path: sessionURL.path, code: errno)
            }
        }
        let sessionType = sessionInfo.st_mode & S_IFMT
        if sessionType == S_IFLNK {
            throw DeepRecordNoteError.sessionDirectoryIsSymbolicLink(sessionID)
        }
        guard sessionType == S_IFDIR else {
            throw DeepRecordNoteError.sessionDirectoryNotDirectory(sessionID)
        }
        guard let canonicalSession = Self.canonicalPath(of: sessionURL),
              canonicalSession == canonicalRoot + "/" + sessionID else {
            throw DeepRecordNoteError.sessionDirectoryEscapedRoot(sessionID)
        }
        return sessionURL
    }

    /// realpath(3)：解析全部符号链接，得到可与根目录做前缀比较的绝对路径。
    static func canonicalPath(of url: URL) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let resolved = url.path.withCString { realpath($0, &buffer) }
        guard resolved != nil else { return nil }
        return String(cString: buffer)
    }
}

// MARK: - 分享/导出排除策略
//
// R6/R9A 的导出允许清单是**精确相对路径白名单**，不是目录快照；`user-note.json`
// 永远不在白名单里。这里的策略把「备注不是证据、不参与分享」写成可测试的谓词，
// 供 UI 在文件选择层做纵深防御（导出实现本身仍只遍历已声明文件）。
enum DeepRecordShareExportPolicy {
    static let sidecarFileName = DeepRecordNoteStore.fileName

    /// 是否为备注侧车（含任何子路径形态）。分享/导出必须排除。
    static func isExcludedFromShareExport(_ relativePath: String) -> Bool {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return false }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        return components.last.map(String.init) == sidecarFileName
    }

    /// 从已声明文件清单中剔除备注侧车；其余顺序不变（清单是精确白名单）。
    static func shareExportEligibleFiles(_ declared: [String]) -> [String] {
        declared.filter { !isExcludedFromShareExport($0) }
    }
}

// MARK: - 会话运行态（删除前的最终门禁）
//
// 主事实来源是 `DeepRestoreSessionRegistry.activeSessionID`（真正持有运行中深度
// 会话的登记表），`ActiveOperationCoordinator` 只作为额外的纵深检查：即使登记表
// 暂时为空，只要协调器仍持有 deepDiagnosis 快照，也按运行中处理并跳过删除。
struct DeepRestoreRecordRunState: Equatable, Sendable {
    var activeSessionID: String?
    var coordinatorKind: ActiveOperationCoordinator.OperationKind?

    static let idle = DeepRestoreRecordRunState(
        activeSessionID: nil,
        coordinatorKind: nil)

    func isRunning(sessionID: String) -> Bool {
        if activeSessionID == sessionID { return true }
        if coordinatorKind == .deepDiagnosis { return true }
        return false
    }
}

// MARK: - 安全删除结果
enum DeepRestoreRecordDeleteFailureReason: Error, Equatable, Sendable {
    case invalidSessionID
    case rootMissing
    case rootPermissionDenied
    case rootIsSymbolicLink
    case rootNotDirectory
    case notFound
    case permissionDenied
    case notDirectory
    case symbolicLink
    case pathEscapedRoot
    case notASessionDirectory
    case changedBeforeDeletion
    case disposalFailed(String)

    var isSafetyRejection: Bool {
        switch self {
        case .invalidSessionID, .rootIsSymbolicLink, .notDirectory,
             .symbolicLink, .pathEscapedRoot, .notASessionDirectory:
            return true
        default:
            return false
        }
    }
}

enum DeepRestoreRecordDeleteOutcome: Equatable, Sendable {
    case deleted
    case skippedRunning
    case failed(DeepRestoreRecordDeleteFailureReason)

    var failureReason: DeepRestoreRecordDeleteFailureReason? {
        if case .failed(let reason) = self { return reason }
        return nil
    }
}

struct DeepRestoreRecordDeleteItemResult: Equatable, Sendable {
    let sessionID: String
    let outcome: DeepRestoreRecordDeleteOutcome

    var isDeleted: Bool { outcome == .deleted }
    var isSkippedRunning: Bool { outcome == .skippedRunning }
}

struct DeepRestoreRecordDeleteReport: Equatable, Sendable {
    let items: [DeepRestoreRecordDeleteItemResult]
    /// `deleteAll()` 在枚举阶段就失败时的根因（例如根目录不可读）；逐条结果为空。
    let rootFailure: DeepRestoreRecordDeleteFailureReason?

    init(
        items: [DeepRestoreRecordDeleteItemResult],
        rootFailure: DeepRestoreRecordDeleteFailureReason? = nil
    ) {
        self.items = items
        self.rootFailure = rootFailure
    }

    var deletedSessionIDs: [String] {
        items.filter(\.isDeleted).map(\.sessionID)
    }

    var skippedRunningSessionIDs: [String] {
        items.filter(\.isSkippedRunning).map(\.sessionID)
    }

    var failures: [DeepRestoreRecordDeleteItemResult] {
        items.filter { $0.outcome.failureReason != nil }
    }

    /// 全选删除时运行中记录的统一提示（需求指定文案）。
    var runningSkipMessage: String? {
        let skipped = skippedRunningSessionIDs.count
        guard skipped > 0 else { return nil }
        return "已跳过 \(skipped) 条运行中记录"
    }

    var summaryText: String {
        if let rootFailure {
            switch rootFailure {
            case .rootMissing:
                return "找不到深度诊断记录目录；未删除任何记录。"
            case .rootPermissionDenied:
                return "系统拒绝访问深度诊断记录目录；未删除任何记录。"
            case .rootIsSymbolicLink, .rootNotDirectory, .pathEscapedRoot:
                return "深度诊断记录目录不安全；未删除任何记录。"
            default:
                return "无法枚举深度诊断记录；未删除任何记录。"
            }
        }
        if items.isEmpty { return "没有可删除的会话记录。" }
        var parts: [String] = []
        if !deletedSessionIDs.isEmpty {
            parts.append("已删除 \(deletedSessionIDs.count) 条")
        }
        if let message = runningSkipMessage {
            parts.append(message)
        }
        if !failures.isEmpty {
            parts.append("失败 \(failures.count) 条")
        }
        if parts.isEmpty { return "没有可删除的会话记录。" }
        return parts.joined(separator: "，") + "。"
    }
}

// MARK: - 会话安全删除
//
// 单一/多选/全选删除共用同一条 fail-closed 路径：
// 1. 会话 ID 必须匹配 `^[A-Za-z0-9_-]+$`；
// 2. lstat 根目录与会话目录：必须是真实目录、非符号链接；
// 3. realpath 前缀必须仍等于「根目录/会话 ID」；
// 4. 目标必须带 RLM 会话标记（session.json 或 session-result.json），否则拒绝；
// 5. 删除**紧接之前**重读 `DeepRestoreSessionRegistry.activeSessionID`，运行中跳过；
// 6. 删除动作可注入：生产默认 `FileManager.trashItem`（可恢复），测试注入桩。
// 单条失败不终止其它条目；返回值总是逐条结果。
@MainActor
final class DeepRestoreRecordDeleter {
    typealias Disposal = @MainActor (URL) throws -> Void
    typealias RunStateProvider = @MainActor () -> DeepRestoreRecordRunState

    let root: URL
    private let disposal: Disposal
    private let runStateProvider: RunStateProvider

    init(
        root: URL,
        disposal: @escaping Disposal,
        runState: @escaping RunStateProvider
    ) {
        self.root = root
        self.disposal = disposal
        self.runStateProvider = runState
    }

    /// 生产入口：删除走系统废纸篓；运行态来自深度会话登记表 + 操作协调器。
    convenience init(root: URL = DeepRestoreHistoryStore.defaultRoot()) {
        self.init(
            root: root,
            disposal: { url in
                try FileManager.default.trashItem(
                    at: url,
                    resultingItemURL: nil)
            },
            runState: {
                DeepRestoreRecordRunState(
                    activeSessionID: DeepRestoreSessionRegistry.activeSessionID,
                    coordinatorKind: ActiveOperationCoordinator.shared.snapshot?.kind)
            })
    }

    // MARK: 单条/多选/全选

    @discardableResult
    func delete(sessionID: String) -> DeepRestoreRecordDeleteReport {
        delete(sessionIDs: [sessionID])
    }

    /// 多选删除：按传入顺序逐条处理，单条失败不影响后续条目。
    @discardableResult
    func delete(sessionIDs: [String]) -> DeepRestoreRecordDeleteReport {
        let items = sessionIDs.map(deleteOne)
        return DeepRestoreRecordDeleteReport(items: items)
    }

    /// 全选删除：只枚举根目录下「名字合法 + 带 RLM 会话标记」的直接子目录。
    @discardableResult
    func deleteAll() -> DeepRestoreRecordDeleteReport {
        do {
            let sessionIDs = try enumeratedSessionIDs()
            let items = sessionIDs.map(deleteOne)
            return DeepRestoreRecordDeleteReport(items: items)
        } catch let reason as DeepRestoreRecordDeleteFailureReason {
            return DeepRestoreRecordDeleteReport(items: [], rootFailure: reason)
        } catch {
            return DeepRestoreRecordDeleteReport(
                items: [],
                rootFailure: .disposalFailed(error.localizedDescription))
        }
    }

    // MARK: 单条删除

    private struct ValidatedTarget {
        let url: URL
        let canonicalPath: String
        let device: UInt64
        let inode: UInt64
    }

    private func deleteOne(_ sessionID: String) -> DeepRestoreRecordDeleteItemResult {
        guard DeepRestoreRecordIdentifier.isValidSessionID(sessionID) else {
            return DeepRestoreRecordDeleteItemResult(
                sessionID: sessionID,
                outcome: .failed(.invalidSessionID))
        }
        let target: ValidatedTarget
        do {
            target = try validateTarget(sessionID)
        } catch let reason as DeepRestoreRecordDeleteFailureReason {
            return DeepRestoreRecordDeleteItemResult(
                sessionID: sessionID,
                outcome: .failed(reason))
        } catch {
            return DeepRestoreRecordDeleteItemResult(
                sessionID: sessionID,
                outcome: .failed(.disposalFailed(error.localizedDescription)))
        }

        // 紧接删除之前的最终核验：目标未被替换成符号链接/其它 inode，且仍在根内。
        guard revalidate(target: target, sessionID: sessionID) else {
            return DeepRestoreRecordDeleteItemResult(
                sessionID: sessionID,
                outcome: .failed(.changedBeforeDeletion))
        }

        // 紧接删除之前的运行态检查（主登记表；协调器仅作额外纵深）。
        let runState = runStateProvider()
        guard !runState.isRunning(sessionID: sessionID) else {
            return DeepRestoreRecordDeleteItemResult(
                sessionID: sessionID,
                outcome: .skippedRunning)
        }

        do {
            try disposal(target.url)
            return DeepRestoreRecordDeleteItemResult(
                sessionID: sessionID,
                outcome: .deleted)
        } catch {
            return DeepRestoreRecordDeleteItemResult(
                sessionID: sessionID,
                outcome: .failed(.disposalFailed(error.localizedDescription)))
        }
    }

    // MARK: 校验

    private func validateRoot() throws -> (url: URL, canonicalPath: String) {
        var info = stat()
        guard lstat(root.path, &info) == 0 else {
            switch errno {
            case ENOENT, ENOTDIR: throw DeepRestoreRecordDeleteFailureReason.rootMissing
            case EPERM, EACCES:
                throw DeepRestoreRecordDeleteFailureReason.rootPermissionDenied
            default:
                throw DeepRestoreRecordDeleteFailureReason.disposalFailed(
                    "lstat(\(root.path)) errno \(errno)")
            }
        }
        let type = info.st_mode & S_IFMT
        if type == S_IFLNK {
            throw DeepRestoreRecordDeleteFailureReason.rootIsSymbolicLink
        }
        guard type == S_IFDIR else {
            throw DeepRestoreRecordDeleteFailureReason.rootNotDirectory
        }
        guard let canonical = DeepRecordNoteStore.canonicalPath(of: root) else {
            throw DeepRestoreRecordDeleteFailureReason.rootMissing
        }
        return (root, canonical)
    }

    private func validateTarget(_ sessionID: String) throws -> ValidatedTarget {
        let rootValue = try validateRoot()
        let target = rootValue.url.appendingPathComponent(
            sessionID,
            isDirectory: true)
        var info = stat()
        guard lstat(target.path, &info) == 0 else {
            switch errno {
            case ENOENT: throw DeepRestoreRecordDeleteFailureReason.notFound
            case EPERM, EACCES:
                throw DeepRestoreRecordDeleteFailureReason.permissionDenied
            default:
                throw DeepRestoreRecordDeleteFailureReason.disposalFailed(
                    "lstat(\(target.path)) errno \(errno)")
            }
        }
        let type = info.st_mode & S_IFMT
        if type == S_IFLNK {
            throw DeepRestoreRecordDeleteFailureReason.symbolicLink
        }
        guard type == S_IFDIR else {
            throw DeepRestoreRecordDeleteFailureReason.notDirectory
        }
        guard let canonical = DeepRecordNoteStore.canonicalPath(of: target),
              canonical == rootValue.canonicalPath + "/" + sessionID else {
            throw DeepRestoreRecordDeleteFailureReason.pathEscapedRoot
        }
        guard hasSessionMarker(target) else {
            throw DeepRestoreRecordDeleteFailureReason.notASessionDirectory
        }
        return ValidatedTarget(
            url: target,
            canonicalPath: canonical,
            device: UInt64(info.st_dev),
            inode: UInt64(info.st_ino))
    }

    /// TOCTOU 复核：路径仍是同一 inode、仍是非符号链接目录、realpath 未逃逸。
    private func revalidate(target: ValidatedTarget, sessionID: String) -> Bool {
        var info = stat()
        guard lstat(target.url.path, &info) == 0 else { return false }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return false }
        guard UInt64(info.st_dev) == target.device,
              UInt64(info.st_ino) == target.inode else { return false }
        guard let canonical = DeepRecordNoteStore.canonicalPath(of: target.url),
              canonical == target.canonicalPath,
              canonical.hasSuffix("/" + sessionID) else { return false }
        return hasSessionMarker(target.url)
    }

    /// RLM 会话标记：session.json 或 session-result.json 必须是常规文件（非符号链接）。
    private func hasSessionMarker(_ directory: URL) -> Bool {
        for name in ["session.json", "session-result.json"] {
            var info = stat()
            guard lstat(directory.appendingPathComponent(name).path, &info) == 0 else {
                continue
            }
            if (info.st_mode & S_IFMT) == S_IFREG { return true }
        }
        return false
    }

    private func enumeratedSessionIDs() throws -> [String] {
        let rootValue = try validateRoot()
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: rootValue.url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles])
        } catch let error as NSError {
            if error.domain == NSPOSIXErrorDomain,
               error.code == Int(EPERM) || error.code == Int(EACCES) {
                throw DeepRestoreRecordDeleteFailureReason.rootPermissionDenied
            }
            if error.domain == NSPOSIXErrorDomain,
               error.code == Int(ENOENT) {
                throw DeepRestoreRecordDeleteFailureReason.rootMissing
            }
            throw DeepRestoreRecordDeleteFailureReason.disposalFailed(
                error.localizedDescription)
        }
        return entries
            .map(\.lastPathComponent)
            .filter(DeepRestoreRecordIdentifier.isValidSessionID)
            .filter { name in
                hasSessionMarker(rootValue.url.appendingPathComponent(name, isDirectory: true))
            }
            .sorted()
    }
}
