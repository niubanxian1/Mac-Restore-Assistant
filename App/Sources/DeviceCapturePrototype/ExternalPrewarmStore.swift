import CryptoKit
import Darwin
import Foundation

// MARK: - R11 外部卷预热根
//
// 允许用户把「预热解包缓存」放到外置卷，但只接受 APFS / HFS+：
// ExFAT、FAT32 等文件系统没有所需的权限/元数据语义，必须显式拒绝并给出原因。
// 所有失败都是 fail-closed：外部根不可用/未挂载/被卸载时退回官方 cfgutil，
// 绝不因为「配置了外部根」而阻塞 Restore。这里没有任何删除固件的入口。

/// 只读卷事实。生产实现来自 `statfs(2)`；测试可注入固定值模拟 ExFAT/FAT32。
struct ExternalPrewarmVolumeFacts: Equatable, Sendable {
    /// `statfs.f_fstypename`（小写，例如 "apfs" / "hfs" / "exfat" / "msdos" / "smbfs"）。
    let filesystemTypeName: String
    let mountPoint: String
    let isReadOnly: Bool
    let isLocal: Bool
}

enum ExternalPrewarmFilesystemClass: String, Codable, Equatable, Sendable {
    case apfs
    case hfsPlus
    case exFAT
    case fat
    case network
    case unsupported

    var isSupported: Bool {
        self == .apfs || self == .hfsPlus
    }

    var displayName: String {
        switch self {
        case .apfs: return "APFS"
        case .hfsPlus: return "HFS+"
        case .exFAT: return "ExFAT"
        case .fat: return "FAT32/FAT"
        case .network: return "网络卷"
        case .unsupported: return "未知文件系统"
        }
    }

    /// 分类只认明确白名单；未知/其他文件系统一律 fail-closed。
    static func classify(_ rawTypeName: String) -> ExternalPrewarmFilesystemClass {
        let name = rawTypeName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch name {
        case "apfs":
            return .apfs
        case "hfs", "hfsx":
            return .hfsPlus
        case "exfat":
            return .exFAT
        case "msdos", "fat", "fat32", "vfat":
            return .fat
        case "smbfs", "nfs", "afpfs", "webdav", "ftp", "cifs":
            return .network
        default:
            return .unsupported
        }
    }
}

/// 外部预热根的机器可读拒绝/回退原因。文案由 `message` 统一生成。
enum ExternalPrewarmIssue: String, Codable, Equatable, Sendable {
    case notConfigured
    case disabledByUser
    case rootPathMissing
    case volumeUnavailableOrUnmounted
    case rootIsSymlink
    case rootIsNotDirectory
    case rootCreateFailed
    case filesystemUnsupported
    case volumeReadOnly
    case volumeNotLocal
    case markerMissing
    case markerIsSymlink
    case markerUnreadable
    case markerInvalid
    case markerWriteFailed
    case buildManifestUnavailable
    case buildManifestMismatch
    case automaticFirmwareDeletionRefused

    var message: String {
        switch self {
        case .notConfigured:
            return "未配置外部预热根，使用官方 cfgutil 路径。"
        case .disabledByUser:
            return "外部预热根已关闭，使用官方 cfgutil 路径。"
        case .rootPathMissing:
            return "外部预热根目录不存在或未挂载，已回退官方 cfgutil 路径。"
        case .volumeUnavailableOrUnmounted:
            return "外部卷不可用或未挂载，已回退官方 cfgutil 路径。"
        case .rootIsSymlink:
            return "外部预热根是指向别处的符号链接，已拒绝并回退官方 cfgutil 路径。"
        case .rootIsNotDirectory:
            return "外部预热根不是普通目录，已拒绝并回退官方 cfgutil 路径。"
        case .rootCreateFailed:
            return "无法创建外部预热根目录，已回退官方 cfgutil 路径。"
        case .filesystemUnsupported:
            return "外部预热根必须位于 APFS 或 HFS+ 卷；当前卷文件系统不受支持（ExFAT/FAT32 等），已拒绝并回退官方 cfgutil 路径。"
        case .volumeReadOnly:
            return "外部卷为只读，无法写入预热标记，已回退官方 cfgutil 路径。"
        case .volumeNotLocal:
            return "外部预热根只能位于本机 APFS/HFS+ 卷，网络卷已拒绝并回退官方 cfgutil 路径。"
        case .markerMissing:
            return "外部预热标记缺失；请重新启用外部预热根以写入标记。"
        case .markerIsSymlink:
            return "外部预热标记是符号链接，已拒绝并回退官方 cfgutil 路径。"
        case .markerUnreadable:
            return "无法读取外部预热标记，已回退官方 cfgutil 路径。"
        case .markerInvalid:
            return "外部预热标记格式无效或版本不兼容，已回退官方 cfgutil 路径。"
        case .markerWriteFailed:
            return "无法写入外部预热标记，已回退官方 cfgutil 路径。"
        case .buildManifestUnavailable:
            return "无法读取该 IPSW 的 BuildManifest，外部预热绑定失败，使用官方 cfgutil 路径。"
        case .buildManifestMismatch:
            return "外部预热的 BuildManifest 绑定与当前固件不一致，已回退官方 cfgutil 路径。"
        case .automaticFirmwareDeletionRefused:
            return "外部预热根永不自动删除固件 IPSW；删除只能由用户显式操作。"
        }
    }
}

/// 用户配置。默认关闭；只有显式开启且提供根路径才可能进入外部路径。
struct ExternalPrewarmConfiguration: Equatable, Sendable {
    var enabled: Bool
    var rootPath: String?

    init(enabled: Bool = false, rootPath: String? = nil) {
        self.enabled = enabled
        self.rootPath = rootPath
    }

    var trimmedRootPath: String? {
        let value = rootPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false) ? value : nil
    }

    var isRoutable: Bool {
        enabled && trimmedRootPath != nil
    }
}

enum ExternalPrewarmPreferences {
    static let enabledKey = "ui.externalPrewarm.enabled"
    static let rootPathKey = "ui.externalPrewarm.rootPath"
    /// R11.31.10（D-04）：新增预热的写盘策略。
    static let writePolicyKey = "ui.externalPrewarm.writePolicy"
    /// R11.31.10（D-04）：已校验过的外置卷 UUID；用来拒绝同名的另一块卷。
    static let expectedVolumeUUIDKey = "ui.externalPrewarm.expectedVolumeUUID"

    static func load(from defaults: UserDefaults = .standard) -> ExternalPrewarmConfiguration {
        ExternalPrewarmConfiguration(
            enabled: defaults.bool(forKey: enabledKey),
            rootPath: defaults.string(forKey: rootPathKey))
    }

    static func save(
        _ configuration: ExternalPrewarmConfiguration,
        to defaults: UserDefaults = .standard
    ) {
        defaults.set(configuration.enabled, forKey: enabledKey)
        if let rootPath = configuration.trimmedRootPath {
            defaults.set(rootPath, forKey: rootPathKey)
        } else {
            defaults.removeObject(forKey: rootPathKey)
        }
    }

    /// 默认 `.internalDefault`：未显式启用「仅后续新增存外置」时绝不改变写盘根。
    static func loadWritePolicy(
        from defaults: UserDefaults = .standard
    ) -> PrewarmExternalWritePolicy {
        guard let raw = defaults.string(forKey: writePolicyKey),
              let policy = PrewarmExternalWritePolicy(rawValue: raw) else {
            return .internalDefault
        }
        return policy
    }

    static func saveWritePolicy(
        _ policy: PrewarmExternalWritePolicy,
        to defaults: UserDefaults = .standard
    ) {
        defaults.set(policy.rawValue, forKey: writePolicyKey)
    }

    static func loadExpectedVolumeUUID(
        from defaults: UserDefaults = .standard
    ) -> String? {
        let raw = defaults.string(forKey: expectedVolumeUUIDKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    static func saveExpectedVolumeUUID(
        _ volumeUUID: String?,
        to defaults: UserDefaults = .standard
    ) {
        if let volumeUUID, !volumeUUID.isEmpty {
            defaults.set(volumeUUID, forKey: expectedVolumeUUIDKey)
        } else {
            defaults.removeObject(forKey: expectedVolumeUUIDKey)
        }
    }
}

/// 标记文件内容。只记录身份，不记录任何固件/设备信息。
struct ExternalPrewarmMarker: Codable, Equatable, Sendable {
    static let schemaVersion = 1
    static let fileName = ".mra-external-prewarm.json"

    let schemaVersion: Int
    let createdAt: Date
    let filesystem: String
    let purpose: String

    init(
        createdAt: Date,
        filesystem: ExternalPrewarmFilesystemClass,
        purpose: String = "MRA external prewarm root"
    ) {
        self.schemaVersion = Self.schemaVersion
        self.createdAt = createdAt
        self.filesystem = filesystem.rawValue
        self.purpose = purpose
    }
}

struct ExternalPrewarmRoot: Equatable, Sendable {
    let url: URL
    let filesystem: ExternalPrewarmFilesystemClass
    let mountPoint: String
    let marker: ExternalPrewarmMarker
    let markerPath: String

    var path: String { url.path }
}

/// 三态决策：启用外部根 / 回退官方 cfgutil / 未启用。
/// `.fallbackOfficial` 与 `.disabled` 都不阻塞 Restore，调用方一律走官方路径。
enum ExternalPrewarmDecision: Equatable, Sendable {
    case active(ExternalPrewarmRoot)
    case fallbackOfficial(ExternalPrewarmIssue)
    case disabled(ExternalPrewarmIssue)

    var isActive: Bool {
        if case .active = self { return true }
        return false
    }

    var activeRoot: ExternalPrewarmRoot? {
        if case .active(let root) = self { return root }
        return nil
    }

    var issue: ExternalPrewarmIssue? {
        switch self {
        case .active: return nil
        case .fallbackOfficial(let issue), .disabled(let issue): return issue
        }
    }

    var usesOfficialCfgutil: Bool { !isActive }

    var statusText: String {
        switch self {
        case .active(let root):
            return "外部预热根可用：\(root.path)（\(root.filesystem.displayName)）"
        case .fallbackOfficial(let issue), .disabled(let issue):
            return issue.message
        }
    }
}

// MARK: - 可注入的生产原语

/// `lstat` 结果分类。符号链接永远不跟随。
enum ExternalPrewarmPathKind: Equatable, Sendable {
    case missing
    case directory
    case symlink
    case other
}

struct ExternalPrewarmMarkerRead: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case missing
        case symlink
        case unreadable
        case invalid
        case present(ExternalPrewarmMarker)
    }

    let outcome: Outcome
}

struct ExternalPrewarmMarkerWrite: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case written
        case alreadyExists
        case failed
    }

    let outcome: Outcome
}

struct ExternalPrewarmDirectoryCreate: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case created
        case alreadyExists
        case failed
    }

    let outcome: Outcome
}

/// 测试只需替换 `volumeFacts`；其余原语走真实 POSIX 临时目录即可。
struct ExternalPrewarmEnvironment: @unchecked Sendable {
    var volumeFacts: (URL) -> ExternalPrewarmVolumeFacts?
    var pathKind: (URL) -> ExternalPrewarmPathKind
    var readMarker: (URL) -> ExternalPrewarmMarkerRead
    var writeMarker: (URL, ExternalPrewarmMarker) -> ExternalPrewarmMarkerWrite
    var createDirectory: (URL) -> ExternalPrewarmDirectoryCreate

    static func production() -> ExternalPrewarmEnvironment {
        ExternalPrewarmEnvironment(
            volumeFacts: { url in ExternalPrewarmPosix.volumeFacts(at: url) },
            pathKind: { url in ExternalPrewarmPosix.pathKind(at: url) },
            readMarker: { url in ExternalPrewarmPosix.readMarker(at: url) },
            writeMarker: { url, marker in ExternalPrewarmPosix.writeMarker(marker, at: url) },
            createDirectory: { url in ExternalPrewarmPosix.createDirectory(at: url) })
    }
}

/// 最小 POSIX 原语集合：不跟随符号链接、有界读取、显式 0600 标记。
enum ExternalPrewarmPosix {
    static let maximumMarkerBytes = 8 * 1024

    /// R11.31.10（D-04）：卷 UUID（`URLResourceValues.volumeUUIDString`）。
    /// 便携绑定只认该 UUID + 卷内相对路径，绝不跨机沿用宿主绝对路径。
    static func volumeUUID(at url: URL) -> String? {
        let probe = url.standardizedFileURL
        guard let values = try? probe.resourceValues(
            forKeys: [.volumeUUIDStringKey]) else {
            return nil
        }
        let raw = values.volumeUUIDString?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    static func volumeFacts(at url: URL) -> ExternalPrewarmVolumeFacts? {
        var info = statfs()
        let status = url.path.withCString { statfs($0, &info) }
        guard status == 0 else { return nil }
        let typeName = withUnsafeBytes(of: &info.f_fstypename) { raw -> String in
            guard let base = raw.baseAddress else { return "" }
            return String(
                cString: base.assumingMemoryBound(to: CChar.self))
        }
        let mountPoint = withUnsafeBytes(of: &info.f_mntonname) { raw -> String in
            guard let base = raw.baseAddress else { return "" }
            return String(
                cString: base.assumingMemoryBound(to: CChar.self))
        }
        let flags = info.f_flags
        return ExternalPrewarmVolumeFacts(
            filesystemTypeName: typeName,
            mountPoint: mountPoint,
            isReadOnly: (flags & UInt32(MNT_RDONLY)) != 0,
            isLocal: (flags & UInt32(MNT_LOCAL)) != 0)
    }

    static func pathKind(at url: URL) -> ExternalPrewarmPathKind {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            return errno == ENOENT ? .missing : .other
        }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            return .directory
        case S_IFLNK:
            return .symlink
        default:
            return .other
        }
    }

    static func readMarker(at url: URL) -> ExternalPrewarmMarkerRead {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ELOOP { return ExternalPrewarmMarkerRead(outcome: .symlink) }
            if errno == ENOENT { return ExternalPrewarmMarkerRead(outcome: .missing) }
            return ExternalPrewarmMarkerRead(outcome: .unreadable)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0,
              info.st_size <= maximumMarkerBytes else {
            return ExternalPrewarmMarkerRead(outcome: .unreadable)
        }
        var buffer = [UInt8](repeating: 0, count: Int(info.st_size))
        var total = 0
        while total < buffer.count {
            let remaining = buffer.count - total
            let readCount = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return read(fd, base.advanced(by: total), remaining)
            }
            if readCount <= 0 { break }
            total += readCount
        }
        guard total == buffer.count else {
            return ExternalPrewarmMarkerRead(outcome: .unreadable)
        }
        let data = Data(buffer)
        guard let marker = try? ExternalPrewarmStore.decodeMarker(data) else {
            return ExternalPrewarmMarkerRead(outcome: .invalid)
        }
        return ExternalPrewarmMarkerRead(outcome: .present(marker))
    }

    static func writeMarker(
        _ marker: ExternalPrewarmMarker,
        at url: URL
    ) -> ExternalPrewarmMarkerWrite {
        guard let data = try? ExternalPrewarmStore.encodeMarker(marker) else {
            return ExternalPrewarmMarkerWrite(outcome: .failed)
        }
        let fd = open(
            url.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o600)
        if fd < 0 {
            return ExternalPrewarmMarkerWrite(
                outcome: errno == EEXIST ? .alreadyExists : .failed)
        }
        defer { close(fd) }
        var written = 0
        let bytes = [UInt8](data)
        while written < bytes.count {
            let count = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return write(fd, base.advanced(by: written), bytes.count - written)
            }
            if count <= 0 {
                return ExternalPrewarmMarkerWrite(outcome: .failed)
            }
            written += count
        }
        guard fsync(fd) == 0 else {
            return ExternalPrewarmMarkerWrite(outcome: .failed)
        }
        return ExternalPrewarmMarkerWrite(outcome: .written)
    }

    static func createDirectory(at url: URL) -> ExternalPrewarmDirectoryCreate {
        if mkdir(url.path, 0o700) == 0 {
            return ExternalPrewarmDirectoryCreate(outcome: .created)
        }
        if errno == EEXIST {
            return ExternalPrewarmDirectoryCreate(outcome: .alreadyExists)
        }
        return ExternalPrewarmDirectoryCreate(outcome: .failed)
    }
}

// MARK: - 核心存储校验

enum ExternalPrewarmStore {
    static let markerFileName = ExternalPrewarmMarker.fileName
    static let maximumMarkerBytes = ExternalPrewarmPosix.maximumMarkerBytes

    /// 只读校验：不创建目录、不写标记。设置页/路由每次都需要可重复调用。
    static func evaluate(
        configuration: ExternalPrewarmConfiguration,
        environment: ExternalPrewarmEnvironment = .production()
    ) -> ExternalPrewarmDecision {
        guard configuration.enabled else {
            return .disabled(.disabledByUser)
        }
        guard let rawPath = configuration.trimmedRootPath else {
            return .disabled(.notConfigured)
        }
        let rootURL = URL(fileURLWithPath: rawPath, isDirectory: true)
        switch environment.pathKind(rootURL) {
        case .missing:
            return .fallbackOfficial(.rootPathMissing)
        case .symlink:
            return .fallbackOfficial(.rootIsSymlink)
        case .other:
            return .fallbackOfficial(.rootIsNotDirectory)
        case .directory:
            break
        }
        guard let facts = environment.volumeFacts(rootURL) else {
            return .fallbackOfficial(.volumeUnavailableOrUnmounted)
        }
        if let issue = rejectionForVolume(facts) {
            return .fallbackOfficial(issue)
        }
        switch environment.readMarker(markerURL(rootURL)).outcome {
        case .missing:
            return .fallbackOfficial(.markerMissing)
        case .symlink:
            return .fallbackOfficial(.markerIsSymlink)
        case .unreadable:
            return .fallbackOfficial(.markerUnreadable)
        case .invalid:
            return .fallbackOfficial(.markerInvalid)
        case .present(let marker):
            guard marker.schemaVersion == ExternalPrewarmMarker.schemaVersion,
                  ExternalPrewarmFilesystemClass(rawValue: marker.filesystem) != nil else {
                return .fallbackOfficial(.markerInvalid)
            }
            return .active(ExternalPrewarmRoot(
                url: rootURL,
                filesystem: ExternalPrewarmFilesystemClass.classify(
                    facts.filesystemTypeName),
                mountPoint: facts.mountPoint,
                marker: marker,
                markerPath: markerURL(rootURL).path))
        }
    }

    /// 主动准备：校验卷，创建根目录与标记（幂等），成功后返回 `.active`。
    /// 任何失败都返回 `.fallbackOfficial`，绝不抛错阻塞 Restore。
    static func prepare(
        configuration: ExternalPrewarmConfiguration,
        markerCreatedAt: Date = Date(),
        environment: ExternalPrewarmEnvironment = .production()
    ) -> ExternalPrewarmDecision {
        guard configuration.enabled else {
            return .disabled(.disabledByUser)
        }
        guard let rawPath = configuration.trimmedRootPath else {
            return .disabled(.notConfigured)
        }
        let rootURL = URL(fileURLWithPath: rawPath, isDirectory: true)
        let rootKind = environment.pathKind(rootURL)
        switch rootKind {
        case .symlink:
            return .fallbackOfficial(.rootIsSymlink)
        case .other:
            return .fallbackOfficial(.rootIsNotDirectory)
        case .missing, .directory:
            break
        }
        let probeURL = rootKind == .directory
            ? rootURL
            : rootURL.deletingLastPathComponent()
        guard let facts = environment.volumeFacts(probeURL) else {
            return .fallbackOfficial(.volumeUnavailableOrUnmounted)
        }
        if let rejection = rejectionForVolume(facts) {
            return .fallbackOfficial(rejection)
        }
        let filesystem = ExternalPrewarmFilesystemClass.classify(facts.filesystemTypeName)

        if rootKind == .missing {
            switch environment.createDirectory(rootURL).outcome {
            case .created, .alreadyExists:
                break
            case .failed:
                return .fallbackOfficial(.rootCreateFailed)
            }
            guard environment.pathKind(rootURL) == .directory else {
                return .fallbackOfficial(.rootCreateFailed)
            }
        }

        switch environment.readMarker(markerURL(rootURL)).outcome {
        case .present(let marker):
            guard marker.schemaVersion == ExternalPrewarmMarker.schemaVersion,
                  ExternalPrewarmFilesystemClass(rawValue: marker.filesystem) != nil else {
                return .fallbackOfficial(.markerInvalid)
            }
            return .active(ExternalPrewarmRoot(
                url: rootURL,
                filesystem: filesystem,
                mountPoint: facts.mountPoint,
                marker: marker,
                markerPath: markerURL(rootURL).path))
        case .symlink:
            return .fallbackOfficial(.markerIsSymlink)
        case .unreadable:
            return .fallbackOfficial(.markerUnreadable)
        case .invalid:
            return .fallbackOfficial(.markerInvalid)
        case .missing:
            let marker = ExternalPrewarmMarker(
                createdAt: markerCreatedAt,
                filesystem: filesystem)
            switch environment.writeMarker(markerURL(rootURL), marker).outcome {
            case .written, .alreadyExists:
                break
            case .failed:
                return .fallbackOfficial(.markerWriteFailed)
            }
            guard case .present(let readBack) = environment
                .readMarker(markerURL(rootURL)).outcome else {
                return .fallbackOfficial(.markerWriteFailed)
            }
            return .active(ExternalPrewarmRoot(
                url: rootURL,
                filesystem: filesystem,
                mountPoint: facts.mountPoint,
                marker: readBack,
                markerPath: markerURL(rootURL).path))
        }
    }

    static func markerURL(_ rootURL: URL) -> URL {
        rootURL.appendingPathComponent(markerFileName)
    }

    static func encodeMarker(_ marker: ExternalPrewarmMarker) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(marker)
    }

    static func decodeMarker(_ data: Data) throws -> ExternalPrewarmMarker {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ExternalPrewarmMarker.self, from: data)
    }

    private static func rejectionForVolume(
        _ facts: ExternalPrewarmVolumeFacts
    ) -> ExternalPrewarmIssue? {
        switch ExternalPrewarmFilesystemClass.classify(facts.filesystemTypeName) {
        case .apfs, .hfsPlus:
            break
        case .network:
            return .volumeNotLocal
        case .exFAT, .fat, .unsupported:
            return .filesystemUnsupported
        }
        guard facts.isLocal else { return .volumeNotLocal }
        guard !facts.isReadOnly else { return .volumeReadOnly }
        return nil
    }
}

// MARK: - BuildManifest 绑定钩子

/// 外部预热副本必须与 IPSW 的 BuildManifest 绑定；绑定不匹配就回退官方路径。
struct ExternalPrewarmBuildManifestBinding: Codable, Equatable, Sendable {
    let buildManifestSHA256: String
    let boundAt: Date

    static func isValidSHA256(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 64 else { return false }
        return trimmed.allSatisfy(\.isHexDigit)
    }
}

enum ExternalPrewarmBuildManifestBindingDecision: Equatable, Sendable {
    case bound(ExternalPrewarmBuildManifestBinding)
    case fallbackOfficial(ExternalPrewarmIssue)

    var binding: ExternalPrewarmBuildManifestBinding? {
        if case .bound(let binding) = self { return binding }
        return nil
    }

    var usesExternalPrewarm: Bool { binding != nil }
}

/// 路由结果：给 `PrewarmEngineRouting` / 固件列表 / 设置页共用的只读判断。
struct ExternalPrewarmRouting: Equatable, Sendable {
    let decision: ExternalPrewarmDecision
    let binding: ExternalPrewarmBuildManifestBinding?
    /// BuildManifest 绑定失败的具体原因；nil 表示绑定成功或尚未尝试。
    let bindingIssue: ExternalPrewarmIssue?

    var usesExternalPrewarm: Bool {
        decision.isActive && binding != nil && bindingIssue == nil
    }

    /// 非 nil 即表示本次 Restore 必须沿用官方 cfgutil，并展示该原因。
    var officialFallbackReason: String? {
        if !decision.isActive { return decision.statusText }
        if let bindingIssue { return bindingIssue.message }
        if binding == nil { return ExternalPrewarmIssue.buildManifestUnavailable.message }
        return nil
    }
}

extension ExternalPrewarmStore {
    /// 生产默认 BuildManifest 读取：复用 `IPSWMetadataReader` 的有界读取。
    static func defaultBuildManifestProvider(_ ipswURL: URL) throws -> Data? {
        try IPSWMetadataReader.readBuildManifestData(url: ipswURL)
    }

    /// 把外部预热副本绑定到指定 IPSW 的 BuildManifest 摘要。
    /// 期望摘要必须是合法 SHA-256；读取失败/不一致一律回退官方路径。
    static func bindBuildManifest(
        ipswURL: URL,
        expectedBuildManifestSHA256: String,
        activeRoot: ExternalPrewarmRoot?,
        provider: (URL) throws -> Data? = defaultBuildManifestProvider,
        now: Date = Date()
    ) -> ExternalPrewarmBuildManifestBindingDecision {
        guard activeRoot != nil else {
            return .fallbackOfficial(.disabledByUser)
        }
        guard ExternalPrewarmBuildManifestBinding.isValidSHA256(
            expectedBuildManifestSHA256) else {
            return .fallbackOfficial(.buildManifestUnavailable)
        }
        guard let data = try? provider(ipswURL), !data.isEmpty else {
            return .fallbackOfficial(.buildManifestUnavailable)
        }
        let digest = SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
        let expected = expectedBuildManifestSHA256
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard digest == expected else {
            return .fallbackOfficial(.buildManifestMismatch)
        }
        return .bound(ExternalPrewarmBuildManifestBinding(
            buildManifestSHA256: digest,
            boundAt: now))
    }

    /// 供引擎路由调用的单一入口：先校验外部根，再做 BuildManifest 绑定。
    static func routingDecision(
        configuration: ExternalPrewarmConfiguration,
        ipswURL: URL,
        expectedBuildManifestSHA256: String,
        markerCreatedAt: Date = Date(),
        environment: ExternalPrewarmEnvironment = .production(),
        provider: (URL) throws -> Data? = defaultBuildManifestProvider
    ) -> ExternalPrewarmRouting {
        let decision = prepare(
            configuration: configuration,
            markerCreatedAt: markerCreatedAt,
            environment: environment)
        guard let root = decision.activeRoot else {
            return ExternalPrewarmRouting(
                decision: decision,
                binding: nil,
                bindingIssue: nil)
        }
        let bindingDecision = bindBuildManifest(
            ipswURL: ipswURL,
            expectedBuildManifestSHA256: expectedBuildManifestSHA256,
            activeRoot: root,
            provider: provider)
        switch bindingDecision {
        case .bound(let binding):
            return ExternalPrewarmRouting(
                decision: decision,
                binding: binding,
                bindingIssue: nil)
        case .fallbackOfficial(let issue):
            return ExternalPrewarmRouting(
                decision: decision,
                binding: nil,
                bindingIssue: issue)
        }
    }
}

// MARK: - 固件保留策略（永不自动删除）

/// 外部预热根只持有自己的解包副本；固件 IPSW 的所有权永远属于用户。
/// 这里不提供删除 API，只提供可断言的策略常量与显式拒绝。
enum ExternalPrewarmRetentionPolicy {
    static let allowsAutomaticFirmwareDeletion = false
    static let deletesFirmwareOnDisable = false
    static let deletesFirmwareOnVolumeChange = false

    static func firmwareDeletionDecision(
        for url: URL
    ) -> ExternalPrewarmFirmwareDeletionDecision {
        _ = url
        return .refused(.automaticFirmwareDeletionRefused)
    }
}

enum ExternalPrewarmFirmwareDeletionDecision: Equatable, Sendable {
    case allowed
    case refused(ExternalPrewarmIssue)

    var isAllowed: Bool {
        if case .allowed = self { return true }
        return false
    }

    var reason: String? {
        if case .refused(let issue) = self { return issue.message }
        return nil
    }
}

// MARK: - R11.31.10（D-04）外置受管根状态与便携描述符

/// 外置受管根的三态事实：没有配置 / 配置了但当前不可用 / 在线可用。
///
/// 「不可用」覆盖拔盘、未挂载、只读、网络卷、同名的另一块卷（卷 UUID 不一致）
/// 等所有 fail-closed 情况；调用方绝不允许在不可用时触碰外置盘。
enum ExternalPrewarmManagedRootState: Equatable, Sendable {
    case notConfigured
    case unavailable(reason: String)
    case active(
        root: ExternalPrewarmRoot,
        descriptor: PrewarmManagedRootDescriptor)

    var activeRoot: ExternalPrewarmRoot? {
        if case .active(let root, _) = self { return root }
        return nil
    }

    var descriptor: PrewarmManagedRootDescriptor? {
        if case .active(_, let descriptor) = self { return descriptor }
        return nil
    }

    var isActive: Bool {
        if case .active = self { return true }
        return false
    }

    var isConfigured: Bool {
        if case .notConfigured = self { return false }
        return true
    }

    var unavailableReason: String? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }

    /// 设置页/预热引擎页共用文案（必须明确「外置离线」）。
    var statusText: String {
        switch self {
        case .notConfigured:
            return "未启用外置预热盘：新增预热与读取都使用内置缓存。"
        case .unavailable(let reason):
            return "外置离线：\(reason)"
        case .active(let root, let descriptor):
            return "外置预热盘在线：\(root.path)（\(root.filesystem.displayName) · 卷 \(descriptor.volumeUUID)）"
        }
    }
}

/// 外置受管根解析：只接受「已显式启用 + 目录 + APFS/HFS+ + 所有权标记 +
/// 卷 UUID 与已保存值一致」的组合；任一不满足都 fail-closed。
enum ExternalPrewarmManagedRootResolver {
    static func resolve(
        configuration: ExternalPrewarmConfiguration =
            ExternalPrewarmPreferences.load(),
        expectedVolumeUUID: String? =
            ExternalPrewarmPreferences.loadExpectedVolumeUUID(),
        environment: ExternalPrewarmEnvironment = .production(),
        volumeUUID: (URL) -> String? = { url in
            ExternalPrewarmPosix.volumeUUID(at: url)
        }
    ) -> ExternalPrewarmManagedRootState {
        guard configuration.enabled else { return .notConfigured }
        guard configuration.isRoutable else {
            return .unavailable(reason: "外部预热根未选择目录。")
        }
        let decision = ExternalPrewarmStore.evaluate(
            configuration: configuration,
            environment: environment)
        switch decision {
        case .disabled:
            return .notConfigured
        case .fallbackOfficial(let issue):
            return .unavailable(reason: issue.message)
        case .active(let root):
            guard let currentUUID = volumeUUID(root.url),
                  !currentUUID.isEmpty else {
                return .unavailable(
                    reason: "无法读取外置卷 UUID，已拒绝使用。")
            }
            if let expectedVolumeUUID, !expectedVolumeUUID.isEmpty,
               expectedVolumeUUID != currentUUID {
                return .unavailable(
                    reason: "外置卷身份与已保存配置不一致（同名卷已拒绝）。")
            }
            return .active(
                root: root,
                descriptor: descriptor(
                    for: root,
                    volumeUUID: currentUUID))
        }
    }

    /// 便携描述符：卷 UUID + 卷内相对路径 + 展示名，绝不保存宿主绝对路径。
    static func descriptor(
        for root: ExternalPrewarmRoot,
        volumeUUID: String
    ) -> PrewarmManagedRootDescriptor {
        PrewarmManagedRootDescriptor(
            volumeUUID: volumeUUID,
            relativePath: relativePath(
                for: root.url,
                mountPoint: root.mountPoint),
            displayName: root.url.lastPathComponent.isEmpty
                ? "外置预热盘"
                : root.url.lastPathComponent)
    }

    /// 卷内相对路径（不带前导 `/`；根即卷挂载点时返回 `.`）。
    static func relativePath(
        for url: URL,
        mountPoint: String
    ) -> String {
        let normalizedRoot = url.standardizedFileURL.path
        let normalizedMount = URL(fileURLWithPath: mountPoint)
            .standardizedFileURL.path
        guard !normalizedMount.isEmpty,
              normalizedRoot.hasPrefix(normalizedMount) else {
            return url.lastPathComponent.isEmpty ? "." : url.lastPathComponent
        }
        var relative = String(normalizedRoot.dropFirst(normalizedMount.count))
        while relative.hasPrefix("/") { relative.removeFirst() }
        while relative.hasSuffix("/") { relative.removeLast() }
        return relative.isEmpty ? "." : relative
    }

    /// 便携描述符 → 当前挂载点下的真实目录（仅用于同一卷的重新挂载）。
    static func portableRootURL(
        descriptor: PrewarmManagedRootDescriptor,
        volumeMountPoint: String
    ) -> URL {
        let mount = URL(fileURLWithPath: volumeMountPoint, isDirectory: true)
        let relative = descriptor.relativePath
        guard relative != ".", !relative.isEmpty else { return mount }
        return relative.split(separator: "/").reduce(mount) { url, component in
            url.appendingPathComponent(String(component), isDirectory: true)
        }
    }
}
