import CryptoKit
import Darwin
import Foundation

// MARK: - R10 预热缓存清单模型
//
// 预热（prewarm）把 IPSW 解包到
// `~/Library/Application Support/MRA/PrewarmBundles/<bundleKey>/`。
// 解包完成后把完整文件列表（相对路径 / 类型 / 大小 / 全量 SHA-256）写进
// 缓存目录根部的 `.mra-prewarm-manifest.json`；校验时只读地重新遍历并重算，
// 任何缺失、内容不符、类型不符或未登记条目都判为异常（false）。
//
// 清单文件本身是预留元数据：扫描时始终排除，避免“清单无法登记自己”的递归。

enum PrewarmManifestEntryKind: String, Codable, Equatable, Sendable {
    case file
    case directory
    case symbolicLink
}

struct PrewarmManifestEntry: Codable, Equatable, Sendable {
    let relativePath: String
    let kind: PrewarmManifestEntryKind
    let size: Int64
    let sha256: String?
    let symbolicLinkDestination: String?

    init(
        relativePath: String,
        kind: PrewarmManifestEntryKind,
        size: Int64 = 0,
        sha256: String? = nil,
        symbolicLinkDestination: String? = nil
    ) {
        self.relativePath = relativePath
        self.kind = kind
        self.size = size
        self.sha256 = sha256
        self.symbolicLinkDestination = symbolicLinkDestination
    }
}

/// 预热缓存的“基线”条目：BuildManifest.plist 之外的核心 `.aea` / `.dmg` 镜像。
/// 与 BuildManifest 一起参与 bundleKey 的推导，并随清单一起校验。
struct PrewarmCoreImageBaselineEntry: Codable, Equatable, Sendable {
    let relativePath: String
    let size: Int64
    let sha256: String
    /// P2-1: fast pre-restore checks use bounded head/middle/tail samples and
    /// mtime instead of re-reading 16–20 GB. Optional for older manifests.
    var sampleSHA256: String? = nil
    var modifiedAt: Date? = nil
}

struct PrewarmBundleScan: Equatable, Sendable {
    let entries: [PrewarmManifestEntry]
    let buildManifestSHA256: String
    let coreImageBaseline: [PrewarmCoreImageBaselineEntry]
    let totalAllocatedBytes: Int64

    var fileCount: Int {
        entries.reduce(0) { $0 + ($1.kind == .file ? 1 : 0) }
    }

    var directoryCount: Int {
        entries.reduce(0) { $0 + ($1.kind == .directory ? 1 : 0) }
    }
}

struct PrewarmManifest: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 2

    let schemaVersion: Int
    let bundleKey: String
    let sourceIPSWPath: String
    let sourceIPSPSize: Int64
    let sourceIPSWSHA256: String
    let sourceIPSWSampleDigest: String
    let unpackDuration: TimeInterval
    var diskBytes: Int64
    let createdAt: Date
    let buildManifestSHA256: String
    let coreImageBaseline: [PrewarmCoreImageBaselineEntry]
    let entries: [PrewarmManifestEntry]
}

struct PrewarmIntegrityResult: Equatable, Sendable {
    let isValid: Bool
    let checkedEntries: Int
    let checkedBytes: Int64
    let issues: [String]

    static func failure(_ issue: String) -> PrewarmIntegrityResult {
        PrewarmIntegrityResult(
            isValid: false,
            checkedEntries: 0,
            checkedBytes: 0,
            issues: [issue])
    }

    var summary: String {
        if isValid {
            return "缓存完整：\(checkedEntries) 个条目，共 \(checkedBytes) 字节。"
        }
        let detail = issues.prefix(3).joined(separator: "；")
        return detail.isEmpty ? "缓存校验失败。" : "缓存校验失败：\(detail)"
    }
}

enum PrewarmIntegrityError: Error, Equatable, LocalizedError {
    case bundleUnavailable(String)
    case notDirectory(String)
    case symbolicLink(String)
    case unsupportedEntry(String)
    case unreadable(String, Int32)
    case hashingFailed(String)
    case missingBuildManifest
    case missingCoreImage
    case duplicatedManifestEntry(String)
    case manifestMissing
    case manifestUnreadable(String)
    case manifestTooLarge
    case unsupportedManifestVersion(Int)
    case tooManyEntries(Int)
    case tooDeep(String)
    case invalidRelativePath(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .bundleUnavailable(let path):
            return "缓存目录不存在或不可访问：\(path)"
        case .notDirectory(let path):
            return "缓存路径不是目录：\(path)"
        case .symbolicLink(let path):
            return "缓存路径是符号链接，已拒绝：\(path)"
        case .unsupportedEntry(let path):
            return "缓存中出现不支持的文件类型：\(path)"
        case .unreadable(let path, let code):
            return "无法读取缓存内容：\(path)（errno \(code)）"
        case .hashingFailed(let path):
            return "计算缓存文件 SHA-256 失败：\(path)"
        case .missingBuildManifest:
            return "解包结果缺少 BuildManifest.plist，拒绝登记为有效预热缓存。"
        case .missingCoreImage:
            return "解包结果缺少核心 .aea/.dmg 镜像，拒绝登记为有效预热缓存。"
        case .duplicatedManifestEntry(let path):
            return "缓存清单存在重复条目：\(path)"
        case .manifestMissing:
            return "缺少缓存清单 .mra-prewarm-manifest.json。"
        case .manifestUnreadable(let reason):
            return "缓存清单无法解析：\(reason)"
        case .manifestTooLarge:
            return "缓存清单体积异常，已拒绝。"
        case .unsupportedManifestVersion(let version):
            return "缓存清单版本不受支持：\(version)"
        case .tooManyEntries(let limit):
            return "缓存条目超过上限 \(limit)，已拒绝。"
        case .tooDeep(let path):
            return "缓存目录层级过深：\(path)"
        case .invalidRelativePath(let path):
            return "缓存清单包含非法相对路径：\(path)"
        case .writeFailed(let path):
            return "写入缓存清单失败：\(path)"
        }
    }
}

// MARK: - 只读扫描 / 校验
enum PrewarmIntegrityChecker {
    static let manifestFileName = ".mra-prewarm-manifest.json"
    static let manifestSchemaVersion = PrewarmManifest.currentSchemaVersion
    static let buildManifestRelativePath = "BuildManifest.plist"
    static let coreImageExtensions: Set<String> = ["aea", "dmg"]
    static let maximumDepth = 64
    static let maximumEntries = 200_000
    static let maximumManifestBytes: Int64 = 32 * 1024 * 1024
    static let hashChunkBytes = 4 * 1024 * 1024
    static let bundleKeyPrefix = "pm-"

    // MARK: BundleKey 推导

    /// bundleKey = `pm-` + SHA-256(基线 BuildManifest + 核心 .aea/.dmg size/SHA + 源 IPSW 全量 SHA)。
    /// 同一份固件内容（即使换了路径）复用同一缓存目录；基线或源内容变化必然换键。
    static func bundleKey(
        buildManifestSHA256: String,
        coreImageBaseline: [PrewarmCoreImageBaselineEntry],
        ipswSHA256: String
    ) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("mra-prewarm-baseline-v1\n".utf8))
        hasher.update(data: Data(buildManifestSHA256.utf8))
        for entry in coreImageBaseline.sorted(by: {
            $0.relativePath < $1.relativePath
        }) {
            let line = "\n\(entry.relativePath)\u{0}\(entry.size)\u{0}\(entry.sha256)"
            hasher.update(data: Data(line.utf8))
        }
        hasher.update(data: Data("\nipsw\u{0}\(ipswSHA256)".utf8))
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return bundleKeyPrefix + hex
    }

    static func isValidBundleKey(_ key: String) -> Bool {
        guard key.hasPrefix(bundleKeyPrefix) else { return false }
        let hex = key.dropFirst(bundleKeyPrefix.count)
        guard hex.count == 64 else { return false }
        return hex.utf8.allSatisfy { byte in
            switch byte {
            case 0x30...0x39, 0x61...0x66:
                return true
            default:
                return false
            }
        }
    }

    // MARK: 全量 SHA-256

    /// 只读地计算单个普通文件的全量 SHA-256。
    /// 打开使用 `O_NOFOLLOW`：最终组件是符号链接时直接失败，绝不跟随。
    static func sha256(
        ofFileAt url: URL,
        progress: ((Double) -> Void)? = nil
    ) throws -> String {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw PrewarmIntegrityError.unreadable(url.path, errno)
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            throw PrewarmIntegrityError.unreadable(url.path, errno)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw PrewarmIntegrityError.unsupportedEntry(url.path)
        }
        return try hash(
            descriptor: descriptor,
            size: Int64(max(0, info.st_size)),
            path: url.path,
            progress: progress)
    }

    private static func hash(
        descriptor: Int32,
        size: Int64,
        path: String,
        progress: ((Double) -> Void)? = nil
    ) throws -> String {
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: hashChunkBytes)
        let total = max(0, size)
        var processed: Int64 = 0
        var lastReported = -1.0
        while true {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return read(descriptor, base, raw.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw PrewarmIntegrityError.hashingFailed(path)
            }
            if count == 0 { break }
            buffer.withUnsafeBytes { raw in
                hasher.update(
                    bufferPointer: UnsafeRawBufferPointer(
                        rebasing: raw.prefix(count)))
            }
            processed += Int64(count)
            if let progress, total > 0 {
                let fraction = min(1, Double(processed) / Double(total))
                if fraction - lastReported >= 0.01 {
                    lastReported = fraction
                    progress(fraction)
                }
            }
        }
        progress?(1)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: 缓存目录扫描（只读）

    /// 完整扫描缓存目录：返回排序后的全部条目（排除预留清单文件）、
    /// BuildManifest.plist 的 SHA-256、核心镜像基线以及实际占用字节数。
    static func scanBundle(at bundleURL: URL) throws -> PrewarmBundleScan {
        let walking = try walkBundle(at: bundleURL, hashFiles: true)
        let entries = walking.entries
        guard let buildManifest = entries.first(where: {
            $0.relativePath == buildManifestRelativePath
        }), buildManifest.kind == .file, let buildSHA = buildManifest.sha256 else {
            throw PrewarmIntegrityError.missingBuildManifest
        }
        var baseline: [PrewarmCoreImageBaselineEntry] = []
        for entry in entries where entry.kind == .file {
            guard let sha = entry.sha256 else { continue }
            let ext = URL(fileURLWithPath: entry.relativePath)
                .pathExtension
                .lowercased()
            guard coreImageExtensions.contains(ext) else { continue }
            let fileURL = bundleURL.appendingPathComponent(entry.relativePath)
            let sample = sampledSHA256(ofFileAt: fileURL, size: entry.size)
            let modified = (try? fileURL.resourceValues(
                forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            baseline.append(
                PrewarmCoreImageBaselineEntry(
                    relativePath: entry.relativePath,
                    size: entry.size,
                    sha256: sha,
                    sampleSHA256: sample,
                    modifiedAt: modified))
        }
        guard !baseline.isEmpty else {
            throw PrewarmIntegrityError.missingCoreImage
        }
        baseline.sort { $0.relativePath < $1.relativePath }
        return PrewarmBundleScan(
            entries: entries,
            buildManifestSHA256: buildSHA,
            coreImageBaseline: baseline,
            totalAllocatedBytes: walking.totalAllocatedBytes)
    }

    /// Bounded three-window digest used by the fast pre-restore verifier.
    static func sampledSHA256(ofFileAt url: URL, size: Int64) -> String? {
        guard size > 0, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let window: UInt64 = min(1_048_576, UInt64(size))
        let offsets: [UInt64] = {
            if UInt64(size) <= window * 3 { return [0] }
            return [0, (UInt64(size) - window) / 2, UInt64(size) - window]
        }()
        var hasher = SHA256()
        do {
            for offset in offsets {
                try handle.seek(toOffset: offset)
                guard let data = try handle.read(upToCount: Int(window)), !data.isEmpty else {
                    return nil
                }
                hasher.update(data: data)
            }
        } catch { return nil }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// P2-1 fast verifier: inventory (paths/kinds/sizes), full BuildManifest SHA,
    /// and core image size/mtime/head-middle-tail samples. It deliberately does
    /// not re-read every large image; full verification remains available.
    static func verifyQuick(
        bundleURL: URL,
        record: PrewarmBundleRecord
    ) -> PrewarmIntegrityResult {
        guard isValidBundleKey(record.bundleKey),
              bundleURL.lastPathComponent == record.bundleKey else {
            return .failure("缓存键不合法或与目录不一致，已拒绝校验。")
        }
        var rootInfo = stat()
        guard lstat(bundleURL.path, &rootInfo) == 0,
              (rootInfo.st_mode & S_IFMT) == S_IFDIR else {
            return .failure("缓存目录不可用。")
        }
        let manifest: PrewarmManifest
        do { manifest = try readManifest(from: bundleURL) }
        catch { return .failure(error.localizedDescription) }
        guard manifest.schemaVersion == manifestSchemaVersion else {
            return .failure(
                "缓存清单版本不受支持：\(manifest.schemaVersion)")
        }
        guard manifest.bundleKey == record.bundleKey,
              manifest.buildManifestSHA256 == record.buildManifestSHA256,
              manifest.sourceIPSWSHA256 == record.ipswSHA256,
              manifest.sourceIPSPSize == record.ipswSize,
              validateManifestEntries(manifest.entries) == nil else {
            return .failure("缓存清单与记录不一致。")
        }
        let walking: BundleWalk
        do { walking = try walkBundle(at: bundleURL, hashFiles: false) }
        catch { return .failure("缓存内容读取失败：\(error.localizedDescription)") }
        if let difference = quickInventoryDifference(
            expected: manifest.entries, actual: walking.entries) {
            return .failure(difference)
        }
        guard let manifestEntry = walking.entries.first(where: {
            $0.relativePath == buildManifestRelativePath && $0.kind == .file
        }) else { return .failure("缺少 BuildManifest.plist。") }
        let buildURL = bundleURL.appendingPathComponent(buildManifestRelativePath)
        guard let buildSHA = try? sha256(ofFileAt: buildURL),
              buildSHA == manifest.buildManifestSHA256 else {
            return .failure("BuildManifest.plist 哈希不一致。")
        }
        for baseline in manifest.coreImageBaseline {
            let fileURL = bundleURL.appendingPathComponent(baseline.relativePath)
            guard let expected = baseline.sampleSHA256,
                  let actual = sampledSHA256(ofFileAt: fileURL, size: baseline.size),
                  actual == expected else {
                return .failure("核心镜像采样不一致：\(baseline.relativePath)")
            }
            if let modifiedAt = baseline.modifiedAt,
               let current = try? fileURL.resourceValues(
                    forKeys: [.contentModificationDateKey]).contentModificationDate,
               abs(current.timeIntervalSince(modifiedAt)) > 1 {
                return .failure("核心镜像 mtime 已变化：\(baseline.relativePath)")
            }
        }
        let bytes = manifest.entries.reduce(Int64(0)) {
            $0 + ($1.kind == .file ? $1.size : 0)
        }
        return PrewarmIntegrityResult(
            isValid: true,
            checkedEntries: manifest.entries.count,
            checkedBytes: bytes,
            issues: ["quick-verified; large image bodies sampled"])
    }

    /// 不解算哈希，只统计目录树实际占用字节数（用于 diskBytes 记录）。
    static func allocatedBytesOfBundle(at bundleURL: URL) throws -> Int64 {
        try walkBundle(at: bundleURL, hashFiles: false).totalAllocatedBytes
    }

    private struct BundleWalk {
        var entries: [PrewarmManifestEntry] = []
        var totalAllocatedBytes: Int64 = 0
    }

    private static func walkBundle(
        at bundleURL: URL,
        hashFiles: Bool
    ) throws -> BundleWalk {
        var rootInfo = stat()
        guard lstat(bundleURL.path, &rootInfo) == 0 else {
            throw PrewarmIntegrityError.bundleUnavailable(bundleURL.path)
        }
        let rootType = rootInfo.st_mode & S_IFMT
        if rootType == S_IFLNK {
            throw PrewarmIntegrityError.symbolicLink(bundleURL.path)
        }
        guard rootType == S_IFDIR else {
            throw PrewarmIntegrityError.notDirectory(bundleURL.path)
        }
        let rootDescriptor = open(
            bundleURL.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard rootDescriptor >= 0 else {
            throw PrewarmIntegrityError.unreadable(bundleURL.path, errno)
        }
        var result = BundleWalk()
        try walkDirectory(
            descriptor: rootDescriptor,
            prefix: "",
            depth: 0,
            hashFiles: hashFiles,
            result: &result)
        result.entries.sort { $0.relativePath < $1.relativePath }
        return result
    }

    private static func walkDirectory(
        descriptor: Int32,
        prefix: String,
        depth: Int,
        hashFiles: Bool,
        result: inout BundleWalk
    ) throws {
        guard depth <= maximumDepth else {
            close(descriptor)
            throw PrewarmIntegrityError.tooDeep(prefix)
        }
        guard let directory = fdopendir(descriptor) else {
            let code = errno
            close(descriptor)
            throw PrewarmIntegrityError.unreadable(prefix, code)
        }
        defer { closedir(directory) }
        let directoryFD = dirfd(directory)

        while let rawEntry = readdir(directory) {
            let name = entryName(rawEntry)
            if name == "." || name == ".." { continue }
            if depth == 0 && name == manifestFileName { continue }
            guard isSafeRelativeComponent(name) else {
                throw PrewarmIntegrityError.invalidRelativePath(
                    prefix.isEmpty ? name : "\(prefix)/\(name)")
            }
            let relativePath = prefix.isEmpty ? name : "\(prefix)/\(name)"
            var info = stat()
            guard fstatat(
                directoryFD,
                name,
                &info,
                AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                throw PrewarmIntegrityError.unreadable(relativePath, errno)
            }
            result.totalAllocatedBytes += Int64(max(0, info.st_blocks)) * 512
            let type = info.st_mode & S_IFMT
            switch type {
            case S_IFDIR:
                result.entries.append(
                    PrewarmManifestEntry(
                        relativePath: relativePath,
                        kind: .directory))
                guard result.entries.count <= maximumEntries else {
                    throw PrewarmIntegrityError.tooManyEntries(maximumEntries)
                }
                let childDescriptor = openat(
                    directoryFD,
                    name,
                    O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW,
                    0)
                guard childDescriptor >= 0 else {
                    throw PrewarmIntegrityError.unreadable(relativePath, errno)
                }
                try walkDirectory(
                    descriptor: childDescriptor,
                    prefix: relativePath,
                    depth: depth + 1,
                    hashFiles: hashFiles,
                    result: &result)
            case S_IFREG:
                let size = Int64(max(0, info.st_size))
                var sha: String?
                if hashFiles {
                    let fileDescriptor = openat(
                        directoryFD,
                        name,
                        O_RDONLY | O_CLOEXEC | O_NOFOLLOW,
                        0)
                    guard fileDescriptor >= 0 else {
                        throw PrewarmIntegrityError.unreadable(
                            relativePath,
                            errno)
                    }
                    var openedInfo = stat()
                    let opened = fstat(fileDescriptor, &openedInfo) == 0
                        && (openedInfo.st_mode & S_IFMT) == S_IFREG
                        && Int64(openedInfo.st_size) == size
                    guard opened else {
                        close(fileDescriptor)
                        throw PrewarmIntegrityError.unreadable(
                            relativePath,
                            EAGAIN)
                    }
                    do {
                        sha = try hash(
                            descriptor: fileDescriptor,
                            size: size,
                            path: relativePath)
                    } catch {
                        close(fileDescriptor)
                        throw error
                    }
                    close(fileDescriptor)
                }
                result.entries.append(
                    PrewarmManifestEntry(
                        relativePath: relativePath,
                        kind: .file,
                        size: size,
                        sha256: sha))
                guard result.entries.count <= maximumEntries else {
                    throw PrewarmIntegrityError.tooManyEntries(maximumEntries)
                }
            case S_IFLNK:
                var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
                let length = name.withCString { pointer in
                    readlinkat(
                        directoryFD,
                        pointer,
                        &buffer,
                        buffer.count - 1)
                }
                guard length >= 0 else {
                    throw PrewarmIntegrityError.unreadable(relativePath, errno)
                }
                guard length < buffer.count - 1 else {
                    throw PrewarmIntegrityError.unsupportedEntry(relativePath)
                }
                result.entries.append(
                    PrewarmManifestEntry(
                        relativePath: relativePath,
                        kind: .symbolicLink,
                        symbolicLinkDestination: String(cString: buffer)))
                guard result.entries.count <= maximumEntries else {
                    throw PrewarmIntegrityError.tooManyEntries(maximumEntries)
                }
            default:
                throw PrewarmIntegrityError.unsupportedEntry(relativePath)
            }
        }
    }

    // MARK: 清单读写

    static func readManifest(from bundleURL: URL) throws -> PrewarmManifest {
        let url = bundleURL.appendingPathComponent(manifestFileName)
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw PrewarmIntegrityError.manifestMissing
        }
        let type = info.st_mode & S_IFMT
        if type == S_IFLNK {
            throw PrewarmIntegrityError.manifestUnreadable("清单是符号链接")
        }
        guard type == S_IFREG else {
            throw PrewarmIntegrityError.manifestUnreadable("清单不是普通文件")
        }
        guard Int64(info.st_size) <= maximumManifestBytes else {
            throw PrewarmIntegrityError.manifestTooLarge
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw PrewarmIntegrityError.manifestUnreadable(
                error.localizedDescription)
        }
        do {
            return try JSONDecoder().decode(PrewarmManifest.self, from: data)
        } catch {
            throw PrewarmIntegrityError.manifestUnreadable("JSON 解析失败")
        }
    }

    /// 缓存命中探测使用：任何缺失 / 无法解析都返回 nil，由调用方重建。
    static func loadManifest(from bundleURL: URL) -> PrewarmManifest? {
        try? readManifest(from: bundleURL)
    }

    static func writeManifest(
        _ manifest: PrewarmManifest,
        to bundleURL: URL
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(manifest)
        } catch {
            throw PrewarmIntegrityError.writeFailed(bundleURL.path)
        }
        let url = bundleURL.appendingPathComponent(manifestFileName)
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw PrewarmIntegrityError.writeFailed(url.path)
        }
    }

    // MARK: 只读完整性校验

    /// 全量只读校验：缓存目录 + 清单 + 记录三方必须一致，且磁盘内容与清单完全一致。
    /// 只读：不写清单、不改索引、不修改缓存内任何文件。
    static func verify(
        bundleURL: URL,
        record: PrewarmBundleRecord
    ) -> PrewarmIntegrityResult {
        guard isValidBundleKey(record.bundleKey),
              bundleURL.lastPathComponent == record.bundleKey else {
            return .failure("缓存键不合法或与目录不一致，已拒绝校验。")
        }
        var rootInfo = stat()
        guard lstat(bundleURL.path, &rootInfo) == 0 else {
            return .failure("缓存目录不存在：\(bundleURL.path)")
        }
        let rootType = rootInfo.st_mode & S_IFMT
        if rootType == S_IFLNK {
            return .failure("缓存目录是符号链接，已拒绝。")
        }
        guard rootType == S_IFDIR else {
            return .failure("缓存路径不是目录：\(bundleURL.path)")
        }

        let manifest: PrewarmManifest
        do {
            manifest = try readManifest(from: bundleURL)
        } catch {
            return .failure(error.localizedDescription)
        }
        guard manifest.schemaVersion == manifestSchemaVersion else {
            return .failure(
                "缓存清单版本不受支持：\(manifest.schemaVersion)")
        }
        guard manifest.bundleKey == record.bundleKey else {
            return .failure("缓存清单 bundleKey 与记录不一致。")
        }
        guard manifest.buildManifestSHA256 == record.buildManifestSHA256 else {
            return .failure("BuildManifest.plist 基线哈希与记录不一致。")
        }
        guard manifest.sourceIPSWSHA256 == record.ipswSHA256 else {
            return .failure("源 IPSW 全量 SHA-256 与记录不一致。")
        }
        guard manifest.sourceIPSPSize == record.ipswSize else {
            return .failure("源 IPSW 大小与记录不一致。")
        }

        if let issue = validateManifestEntries(manifest.entries) {
            return .failure(issue)
        }

        let scan: PrewarmBundleScan
        do {
            scan = try scanBundle(at: bundleURL)
        } catch {
            return .failure("缓存内容读取失败：\(error.localizedDescription)")
        }
        guard scan.buildManifestSHA256 == manifest.buildManifestSHA256 else {
            return .failure("BuildManifest.plist 哈希不一致。")
        }
        guard scan.coreImageBaseline == manifest.coreImageBaseline else {
            return .failure("核心 .aea/.dmg 基线不一致。")
        }
        if let difference = inventoryDifference(
            expected: manifest.entries,
            actual: scan.entries) {
            return .failure(difference)
        }
        let bytes = scan.entries.reduce(Int64(0)) { total, entry in
            total + (entry.kind == .file ? entry.size : 0)
        }
        return PrewarmIntegrityResult(
            isValid: true,
            checkedEntries: scan.entries.count,
            checkedBytes: bytes,
            issues: [])
    }

    private static func validateManifestEntries(
        _ entries: [PrewarmManifestEntry]
    ) -> String? {
        guard entries.count <= maximumEntries else {
            return "缓存清单条目超过上限 \(maximumEntries)。"
        }
        var seen = Set<String>()
        for entry in entries {
            guard isSafeRelativePath(entry.relativePath) else {
                return "缓存清单包含非法相对路径：\(entry.relativePath)"
            }
            guard seen.insert(entry.relativePath).inserted else {
                return "缓存清单存在重复条目：\(entry.relativePath)"
            }
            switch entry.kind {
            case .file:
                guard entry.sha256?.count == 64 else {
                    return "缓存清单中的文件缺少有效 SHA-256：\(entry.relativePath)"
                }
            case .directory, .symbolicLink:
                continue
            }
        }
        return nil
    }

    private static func quickInventoryDifference(
        expected: [PrewarmManifestEntry],
        actual: [PrewarmManifestEntry]
    ) -> String? {
        var actualByPath: [String: PrewarmManifestEntry] = [:]
        for entry in actual { actualByPath[entry.relativePath] = entry }
        var seen = Set<String>()
        for entry in expected {
            seen.insert(entry.relativePath)
            guard let observed = actualByPath[entry.relativePath] else {
                return "缓存缺少条目：\(entry.relativePath)"
            }
            guard observed.kind == entry.kind,
                  observed.size == entry.size,
                  observed.symbolicLinkDestination == entry.symbolicLinkDestination else {
                return "缓存条目结构异常：\(entry.relativePath)"
            }
        }
        for entry in actual where !seen.contains(entry.relativePath) {
            return "缓存出现未登记条目：\(entry.relativePath)"
        }
        return nil
    }

    private static func inventoryDifference(
        expected: [PrewarmManifestEntry],
        actual: [PrewarmManifestEntry]
    ) -> String? {
        var actualByPath: [String: PrewarmManifestEntry] = [:]
        for entry in actual {
            actualByPath[entry.relativePath] = entry
        }
        var seen = Set<String>()
        for entry in expected {
            seen.insert(entry.relativePath)
            guard let observed = actualByPath[entry.relativePath] else {
                return "缓存缺少条目：\(entry.relativePath)"
            }
            if observed != entry {
                if observed.kind != entry.kind {
                    return "缓存条目类型异常：\(entry.relativePath)"
                }
                if observed.size != entry.size {
                    return "缓存条目大小异常：\(entry.relativePath)"
                }
                if observed.sha256 != entry.sha256 {
                    return "缓存条目内容异常：\(entry.relativePath)"
                }
                return "缓存条目异常：\(entry.relativePath)"
            }
        }
        for entry in actual where !seen.contains(entry.relativePath) {
            return "缓存出现未登记条目：\(entry.relativePath)"
        }
        return nil
    }

    // MARK: 路径规则

    static func isSafeRelativeComponent(_ name: String) -> Bool {
        !name.isEmpty
            && name != "."
            && name != ".."
            && !name.contains("/")
            && !name.contains("\0")
    }

    static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty else { return false }
        return components.allSatisfy { isSafeRelativeComponent(String($0)) }
    }

    private static func entryName(_ entry: UnsafeMutablePointer<dirent>) -> String {
        withUnsafePointer(to: entry.pointee.d_name) { pointer in
            pointer.withMemoryRebound(
                to: CChar.self,
                capacity: Int(MAXNAMLEN) + 1
            ) { String(cString: $0) }
        }
    }
}

// MARK: - R11.31.7（P0-B）12/13/14 客观结构校验

/// 一次目录恢复结构校验的结论。只有 5 项全部通过才是 `.verified`；
/// 任何一项失败都必须带**不可混淆的错误码**，供记录与 UI 直接展示。
enum PrewarmDirectoryRestoreValidation: Equatable, Sendable {
    case verified
    case rejected(code: String, detail: String)

    var isValid: Bool {
        if case .verified = self { return true }
        return false
    }

    var rejectionCode: String? {
        if case .rejected(let code, _) = self { return code }
        return nil
    }

    var rejectionDetail: String? {
        if case .rejected(_, let detail) = self { return detail }
        return nil
    }

    var summary: String {
        switch self {
        case .verified:
            return "目录恢复结构校验通过"
        case .rejected(let code, let detail):
            return "目录恢复结构校验失败（\(code)）：\(detail)"
        }
    }
}

/// R11.31.7：目录恢复前的**客观结构校验**（不读整包 SHA-256）。
///
/// 5 项检查必须全部通过：
/// ① `BuildManifest.plist` 普通文件、可解析为非空 plist 字典且含非空 `BuildIdentities` 数组；
/// ② `BootabilityBundle/Restore/Bootability/BootabilityBrain.framework` 为真实目录（非符号链接）；
/// ③ `BootabilityBundle/Restore/Restore.plist` 普通文件且可解析非空字典；
/// ④ `BuildManifest.plist` 引用的至少一个核心 `.aea`/`.dmg` 镜像在 bundle 相对路径下真实存在；
/// ⑤ `BootabilityBundle/` 内所有符号链接目标不得逃逸出 bundle 根。
enum PrewarmDirectoryRestoreValidator {
    static let codeVersionNotEligible = "VERSION_NOT_ELIGIBLE"
    static let codeBuildManifestInvalid = "BUILD_MANIFEST_INVALID"
    static let codeBootabilityBrainInvalid = "BOOTABILITY_BRAIN_INVALID"
    static let codeRestorePlistInvalid = "RESTORE_PLIST_INVALID"
    static let codeCoreImageMissing = "CORE_IMAGE_MISSING"
    static let codeSymlinkEscapesBundle = "SYMLINK_ESCAPES_BUNDLE"

    static let bootabilityRelativePath = "BootabilityBundle"
    static let bootabilityBrainRelativePath =
        "BootabilityBundle/Restore/Bootability/BootabilityBrain.framework"
    static let restorePlistRelativePath = "BootabilityBundle/Restore/Restore.plist"
    static let maximumSymlinkDepth = 64

    /// 生产唯一入口。`productVersion` 用于版本资格门禁（12/13/14 允许建缓存，
    /// 但必须通过本校验才允许目录恢复）。
    static func validate(
        bundleURL: URL,
        productVersion: String?
    ) -> PrewarmDirectoryRestoreValidation {
        switch PrewarmCompatibility.directoryRestoreStatus(
            productVersion: productVersion) {
        case .supported, .requiresStructureValidation:
            break
        case .unsupported(let reason), .unknown(let reason):
            return .rejected(code: codeVersionNotEligible, detail: reason)
        }
        var bundleInfo = stat()
        guard lstat(bundleURL.path, &bundleInfo) == 0,
              (bundleInfo.st_mode & S_IFMT) == S_IFDIR else {
            return .rejected(
                code: codeBuildManifestInvalid,
                detail: "缓存目录不存在或不是真实目录：\(bundleURL.path)")
        }
        guard PrewarmPaths.isRealDirectory(bundleURL) else {
            return .rejected(
                code: codeBuildManifestInvalid,
                detail: "缓存目录是符号链接：\(bundleURL.path)")
        }
        // ① BuildManifest.plist 普通文件 + 非空 plist 字典 + 非空 BuildIdentities。
        let buildManifestURL = bundleURL.appendingPathComponent(
            PrewarmIntegrityChecker.buildManifestRelativePath)
        guard let buildManifestData = regularFileData(at: buildManifestURL) else {
            return .rejected(
                code: codeBuildManifestInvalid,
                detail: "BuildManifest.plist 缺失或不是普通文件")
        }
        guard let buildManifest = (try? PropertyListSerialization
            .propertyList(from: buildManifestData,
                          options: [],
                          format: nil)) as? [String: Any] else {
            return .rejected(
                code: codeBuildManifestInvalid,
                detail: "BuildManifest.plist 无法解析为 plist 字典")
        }
        guard let identities = buildManifest["BuildIdentities"] as? [[String: Any]],
              !identities.isEmpty else {
            return .rejected(
                code: codeBuildManifestInvalid,
                detail: "BuildManifest.plist 缺少非空 BuildIdentities 数组")
        }
        // ② BootabilityBrain.framework 必须是真实目录（非符号链接）。
        let brainURL = bundleURL.appendingPathComponent(
            bootabilityBrainRelativePath, isDirectory: true)
        var brainInfo = stat()
        guard lstat(brainURL.path, &brainInfo) == 0 else {
            return .rejected(
                code: codeBootabilityBrainInvalid,
                detail: "缺少 BootabilityBrain.framework")
        }
        let brainType = brainInfo.st_mode & S_IFMT
        if brainType == S_IFLNK {
            return .rejected(
                code: codeBootabilityBrainInvalid,
                detail: "BootabilityBrain.framework 是符号链接")
        }
        guard brainType == S_IFDIR else {
            return .rejected(
                code: codeBootabilityBrainInvalid,
                detail: "BootabilityBrain.framework 不是目录")
        }
        // ③ Restore.plist 普通文件 + 非空 plist 字典。
        let restorePlistURL = bundleURL.appendingPathComponent(
            restorePlistRelativePath)
        guard let restoreData = regularFileData(at: restorePlistURL) else {
            return .rejected(
                code: codeRestorePlistInvalid,
                detail: "BootabilityBundle/Restore/Restore.plist 缺失或不是普通文件")
        }
        guard let restoreDict = (try? PropertyListSerialization
            .propertyList(from: restoreData, options: [], format: nil))
                as? [String: Any],
              !restoreDict.isEmpty else {
            return .rejected(
                code: codeRestorePlistInvalid,
                detail: "Restore.plist 无法解析为非空 plist 字典")
        }
        // ④ BuildManifest 引用的至少一个核心 .aea/.dmg 镜像真实存在。
        let referenced = coreImageReferences(in: identities)
        guard !referenced.isEmpty else {
            return .rejected(
                code: codeCoreImageMissing,
                detail: "BuildManifest 未引用任何核心 .aea/.dmg 镜像")
        }
        var foundCoreImage = false
        for relativePath in referenced {
            guard PrewarmIntegrityChecker.isSafeRelativePath(relativePath) else {
                continue
            }
            let candidate = bundleURL.appendingPathComponent(relativePath)
            var info = stat()
            guard lstat(candidate.path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_size > 0 else { continue }
            foundCoreImage = true
            break
        }
        guard foundCoreImage else {
            return .rejected(
                code: codeCoreImageMissing,
                detail: "BuildManifest 引用的核心镜像在 bundle 内均不存在")
        }
        // ⑤ BootabilityBundle 内符号链接目标不得逃逸出 bundle 根。
        if let escape = firstEscapingSymlink(
            in: bundleURL.appendingPathComponent(
                bootabilityRelativePath, isDirectory: true),
            bundleRoot: bundleURL) {
            return .rejected(
                code: codeSymlinkEscapesBundle,
                detail: "符号链接逃逸 bundle 根：\(escape)")
        }
        return .verified
    }

    // MARK: 结构校验辅助（只读，不哈希整包）

    private static func regularFileData(at url: URL) -> Data? {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0,
              Int64(info.st_size)
                <= PrewarmIntegrityChecker.maximumManifestBytes else {
            return nil
        }
        return try? Data(contentsOf: url)
    }

    /// 从 BuildIdentities[].Manifest[*].Info.Path 中收集 .aea/.dmg 相对路径。
    private static func coreImageReferences(
        in identities: [[String: Any]]
    ) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for identity in identities {
            guard let manifest = identity["Manifest"] as? [String: Any] else {
                continue
            }
            for value in manifest.values {
                guard let entry = value as? [String: Any] else { continue }
                let info = entry["Info"] as? [String: Any]
                if let path = info?["Path"] as? String,
                   isCoreImagePath(path) {
                    if seen.insert(path).inserted { result.append(path) }
                }
                if let path = info?["Path"] as? String,
                   let trusted = entry["Trusted"] as? [String: Any],
                   let trustedPath = trusted["Path"] as? String,
                   isCoreImagePath(trustedPath) {
                    _ = path
                    if seen.insert(trustedPath).inserted {
                        result.append(trustedPath)
                    }
                }
            }
        }
        return result
    }

    private static func isCoreImagePath(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return PrewarmIntegrityChecker.coreImageExtensions.contains(ext)
    }

    /// 只检查 BootabilityBundle 内符号链接的静态目标；绝不跟随链接递归。
    private static func firstEscapingSymlink(
        in directory: URL,
        bundleRoot: URL
    ) -> String? {
        let rootPath = bundleRoot.standardizedFileURL.path
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []) else { return nil }
        var visited = 0
        for case let url as URL in enumerator {
            visited += 1
            if visited > PrewarmIntegrityChecker.maximumEntries { break }
            let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard values?.isSymbolicLink == true else { continue }
            guard let destination = try? FileManager.default
                .destinationOfSymbolicLink(atPath: url.path) else {
                return url.path
            }
            let resolved: String
            if destination.hasPrefix("/") {
                resolved = URL(fileURLWithPath: destination)
                    .standardizedFileURL.path
            } else {
                resolved = url.deletingLastPathComponent()
                    .appendingPathComponent(destination)
                    .standardizedFileURL.path
            }
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            if resolved != rootPath && !resolved.hasPrefix(prefix) {
                return url.path
            }
        }
        return nil
    }
}
