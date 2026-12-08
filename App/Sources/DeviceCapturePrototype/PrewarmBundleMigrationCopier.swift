import CryptoKit
import Darwin
import Foundation

/// R11.31.12：预热包高速流式迁移与边拷边全量 SHA-256 校准。
///
/// 仅由 `PrewarmBundleManager` 的默认迁移路径调用（测试注入的
/// `copyBundleTree` 仍走旧路径）。必须在后台 `Task.detached(.userInitiated)` 中执行。
enum PrewarmBundleMigrationError: Error, Equatable, LocalizedError {
    case manifestUnreadable(String)
    case manifestMismatch(String)
    case unsafeRelativePath(String)
    case sourceUnavailable(String)
    case symbolicLinkEscape(String)
    case ioFailure(String)
    case sizeMismatch(String, expected: Int64, actual: Int64)
    case sha256Mismatch(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .manifestUnreadable(let detail):
            return "无法读取源预热清单：\(detail)"
        case .manifestMismatch(let detail):
            return "源预热清单与包不一致：\(detail)"
        case .unsafeRelativePath(let path):
            return "清单包含不安全相对路径：\(path)"
        case .sourceUnavailable(let detail):
            return "源文件不可用：\(detail)"
        case .symbolicLinkEscape(let path):
            return "符号链接目标逃逸 bundle 根：\(path)"
        case .ioFailure(let detail):
            return "迁移 I/O 失败：\(detail)"
        case .sizeMismatch(let path, let expected, let actual):
            return "文件大小不符（\(path)）：期望 \(expected)，实际 \(actual)"
        case .sha256Mismatch(let path):
            return "文件 SHA-256 不符：\(path)"
        case .cancelled:
            return "迁移已取消"
        }
    }
}

enum PrewarmBundleMigrationCopier {
    static let manifestFileName = ".mra-prewarm-manifest.json"
    static let bufferSize = 8 * 1024 * 1024
    static let largeFileThreshold: Int64 = 16 * 1024 * 1024

    /// 按源 manifest 流式复制并逐文件校准；成功后才写目标 manifest。
    /// - Parameters:
    ///   - source: 源 bundle 目录
    ///   - destination: 目标 bundle 目录（调用方保证为独立临时目录下的子目录）
    ///   - totalBytes: 用于上层进度，不在本函数内校验
    ///   - progress: 每块/每 ≤150ms 的增量回调（纯计数，不触碰 UI）
    static func copyAndVerify(
        source: URL,
        destination: URL,
        totalBytes: Int64,
        progress: @Sendable (Int64) -> Void
    ) throws {
        let manifestURL = source.appendingPathComponent(manifestFileName)
        guard let manifestData = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(
                  PrewarmManifest.self, from: manifestData) else {
            throw PrewarmBundleMigrationError.manifestUnreadable("清单缺失或无法解析")
        }
        guard manifest.schemaVersion == PrewarmManifest.currentSchemaVersion,
              manifest.bundleKey == source.lastPathComponent else {
            throw PrewarmBundleMigrationError.manifestMismatch("版本或 bundleKey 不一致")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        try fm.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: destination.path)

        let fileManager = fm
        let files = manifest.entries.filter { $0.kind == .file }
        let directories = manifest.entries.filter { $0.kind == .directory }
        let links = manifest.entries.filter { $0.kind == .symbolicLink }

        for entry in directories.sorted(by: { $0.relativePath < $1.relativePath }) {
            try Task.checkCancellation()
            let relative = try safeRelativePath(entry.relativePath)
            let target = destination.appendingPathComponent(relative, isDirectory: true)
            try fileManager.createDirectory(
                at: target, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }

        for entry in links {
            try Task.checkCancellation()
            let relative = try safeRelativePath(entry.relativePath)
            let src = source.appendingPathComponent(relative)
            let dst = destination.appendingPathComponent(relative)
            guard let declared = entry.symbolicLinkDestination,
                  !declared.isEmpty else {
                throw PrewarmBundleMigrationError.manifestMismatch(
                    "符号链接缺少目标：\(entry.relativePath)")
            }
            guard !declared.hasPrefix("/"),
                  !declared.split(separator: "/").contains("..") else {
                throw PrewarmBundleMigrationError.symbolicLinkEscape(entry.relativePath)
            }
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            let count = readlink(src.path, &buffer, buffer.count - 1)
            guard count >= 0 else {
                throw PrewarmBundleMigrationError.ioFailure(
                    "readlink \(entry.relativePath) errno \(errno)")
            }
            let actual = String(cString: buffer)
            guard actual == declared else {
                throw PrewarmBundleMigrationError.manifestMismatch(
                    "符号链接目标不符：\(entry.relativePath)")
            }
            try? fileManager.createDirectory(
                at: dst.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            if symlink(actual, dst.path) != 0 {
                throw PrewarmBundleMigrationError.ioFailure(
                    "symlink \(entry.relativePath) errno \(errno)")
            }
        }

        for entry in files {
            try Task.checkCancellation()
            let relative = try safeRelativePath(entry.relativePath)
            let src = source.appendingPathComponent(relative)
            let dst = destination.appendingPathComponent(relative)
            try copyFileAndVerify(
                source: src,
                destination: dst,
                expectedSize: entry.size,
                expectedSHA256: entry.sha256,
                relativePath: entry.relativePath,
                progress: progress)
        }

        // 最后写 manifest 自身，并逐字节校验。
        let dstManifest = destination.appendingPathComponent(manifestFileName)
        try manifestData.write(to: dstManifest, options: [.atomic])
        let readBack = try Data(contentsOf: dstManifest)
        guard readBack == manifestData,
              SHA256.hash(data: readBack) == SHA256.hash(data: manifestData) else {
            throw PrewarmBundleMigrationError.manifestMismatch("目标 manifest 字节不一致")
        }
        if let handle = try? FileHandle(forWritingTo: dstManifest) {
            try? handle.synchronize()
            try? handle.close()
        }
        try? fileManager.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: dstManifest.path)
    }

    private static func copyFileAndVerify(
        source: URL,
        destination: URL,
        expectedSize: Int64,
        expectedSHA256: String?,
        relativePath: String,
        progress: @Sendable (Int64) -> Void
    ) throws {
        var srcInfo = stat()
        guard lstat(source.path, &srcInfo) == 0,
              (srcInfo.st_mode & S_IFMT) == S_IFREG else {
            throw PrewarmBundleMigrationError.sourceUnavailable(relativePath)
        }
        let srcFD = open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard srcFD >= 0 else {
            throw PrewarmBundleMigrationError.ioFailure(
                "open \(relativePath) errno \(errno)")
        }
        defer { close(srcFD) }
        try? FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        let dstFD = open(
            destination.path,
            O_CREAT | O_WRONLY | O_TRUNC | O_CLOEXEC | O_NOFOLLOW,
            0o600)
        guard dstFD >= 0 else {
            throw PrewarmBundleMigrationError.ioFailure(
                "create \(relativePath) errno \(errno)")
        }
        defer { close(dstFD) }
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: destination.path)

        if expectedSize >= largeFileThreshold {
            _ = fcntl(srcFD, F_RDAHEAD, 1)
            _ = fcntl(dstFD, F_NOCACHE, 1)
        }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        var totalRead: Int64 = 0
        while true {
            try Task.checkCancellation()
            let readCount = buffer.withUnsafeMutableBytes { raw -> Int in
                let base = raw.baseAddress!
                while true {
                    let n = read(srcFD, base, bufferSize)
                    if n < 0, errno == EINTR { continue }
                    return n
                }
            }
            if readCount < 0 {
                throw PrewarmBundleMigrationError.ioFailure(
                    "read \(relativePath) errno \(errno)")
            }
            if readCount == 0 { break }
            let chunk = buffer.withUnsafeBytes {
                Data($0.prefix(readCount))
            }
            hasher.update(data: chunk)
            var written = 0
            while written < readCount {
                let n = chunk.withUnsafeBytes { raw -> Int in
                    let base = raw.baseAddress!.advanced(by: written)
                    return write(dstFD, base, readCount - written)
                }
                if n < 0, errno == EINTR { continue }
                guard n > 0 else {
                    throw PrewarmBundleMigrationError.ioFailure(
                        "write \(relativePath) errno \(errno)")
                }
                written += n
            }
            totalRead += Int64(readCount)
            progress(Int64(readCount))
        }
        guard totalRead == expectedSize else {
            throw PrewarmBundleMigrationError.sizeMismatch(
                relativePath, expected: expectedSize, actual: totalRead)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        if let expectedSHA256, !expectedSHA256.isEmpty,
           digest.caseInsensitiveCompare(expectedSHA256) != .orderedSame {
            throw PrewarmBundleMigrationError.sha256Mismatch(relativePath)
        }
        _ = fchmod(dstFD, srcInfo.st_mode & 0o7777)
        var times = [
            srcInfo.st_atimespec,
            srcInfo.st_mtimespec,
        ]
        _ = futimens(dstFD, &times)
        _ = fsync(dstFD)
    }

    private static func safeRelativePath(_ path: String) throws -> String {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.split(separator: "/").contains("..") else {
            throw PrewarmBundleMigrationError.unsafeRelativePath(path)
        }
        return path
    }
}
