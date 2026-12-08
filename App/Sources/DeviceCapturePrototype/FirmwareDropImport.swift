import CryptoKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import zlib

// MARK: - R11 固件拖放导入
//
// 用户把 `.ipsw` 拖到窗口时，只做离线、非破坏的包检查：
// 1. ZIP 中央目录可解析、条目数/大小有界；
// 2. 根目录存在 `BuildManifest.plist`，本地头可定位、内容可解压且是有效 plist；
// 3. 不自动执行 Restore、不自动删除/移动任何文件。
// 检查失败返回明确原因；只有用户显式点击时才提供「移到废纸篓」这一可恢复动作。

enum FirmwareDropImportRejectionReason: String, Equatable, Sendable {
    case notAFileURL
    case notAFirmwareFile
    case unsupportedExtension
    case symbolLinkRefused
    case notARegularFile
    case emptyFile
    case unreadable
    case notAZIPArchive
    case endOfCentralDirectoryMissing
    case unsupportedMultiDiskArchive
    case centralDirectoryTruncated
    case centralDirectoryTooLarge
    case tooManyEntries
    case entryNameTooLong
    case buildManifestMissing
    case duplicateBuildManifest
    case unsupportedCompressionMethod
    case localHeaderInvalid
    case buildManifestTooLarge
    case buildManifestUnreadable
    case buildManifestInvalid
    case trashRefused

    /// 面向用户的明确原因。显式包含文件名/文件系统，禁止只说「失败」。
    var message: String {
        switch self {
        case .notAFileURL:
            return "拖入的内容不是本地文件 URL，无法作为固件包导入。"
        case .notAFirmwareFile:
            return "拖入的内容不是固件文件。请拖入 .ipsw 文件。"
        case .unsupportedExtension:
            return "只接受 .ipsw 固件包；该文件扩展名不是 .ipsw。"
        case .symbolLinkRefused:
            return "固件包是符号链接，已拒绝（不跟随链接，避免检查与实际文件不一致）。"
        case .notARegularFile:
            return "固件包不是普通文件（目录/设备文件/其他类型均拒绝）。"
        case .emptyFile:
            return "固件包为空文件（0 字节），不是有效 IPSW。"
        case .unreadable:
            return "无法读取固件包（权限不足或文件不可用）。"
        case .notAZIPArchive:
            return "固件包不是 ZIP 容器（IPSW 必须是 ZIP 格式）。"
        case .endOfCentralDirectoryMissing:
            return "ZIP 结构损坏：找不到中央目录结束记录（文件可能被截断）。"
        case .unsupportedMultiDiskArchive:
            return "不支持分卷 ZIP（多磁盘归档），已拒绝。"
        case .centralDirectoryTruncated:
            return "ZIP 中央目录不完整或被截断，已拒绝。"
        case .centralDirectoryTooLarge:
            return "ZIP 中央目录超过安全检查上限，已拒绝。"
        case .tooManyEntries:
            return "ZIP 条目数超过安全检查上限，已拒绝。"
        case .entryNameTooLong:
            return "ZIP 条目名异常过长，已拒绝。"
        case .buildManifestMissing:
            return "固件包根目录缺少 BuildManifest.plist，不是有效 IPSW。"
        case .duplicateBuildManifest:
            return "固件包中存在多个根级 BuildManifest.plist，已拒绝。"
        case .unsupportedCompressionMethod:
            return "BuildManifest.plist 使用了不支持的压缩方式，无法离线校验。"
        case .localHeaderInvalid:
            return "BuildManifest.plist 的 ZIP 本地头无效或越界，已拒绝。"
        case .buildManifestTooLarge:
            return "BuildManifest.plist 超过有界读取上限，已拒绝。"
        case .buildManifestUnreadable:
            return "BuildManifest.plist 无法解压/读取，固件包已损坏。"
        case .buildManifestInvalid:
            return "BuildManifest.plist 不是有效 plist 或缺少 BuildIdentities/SupportedProductTypes。"
        case .trashRefused:
            return "该文件不满足显式移到废纸篓的安全条件（只允许真实 .ipsw 普通文件）。"
        }
    }
}

struct FirmwareDropImportRejection: Equatable, Sendable {
    let reason: FirmwareDropImportRejectionReason
    let url: URL

    var message: String { reason.message }
}

struct FirmwareDropImportCandidate: Equatable, Sendable {
    let url: URL
    let fileName: String
    let fileSize: Int64
    let zipEntryCount: Int
    let isZIP64: Bool
    let buildManifestByteCount: Int
    let buildManifestSHA256: String

    var displayName: String { fileName }
}

enum FirmwareDropImportResult: Equatable, Sendable {
    case accepted(FirmwareDropImportCandidate)
    case rejected(FirmwareDropImportRejection)

    var candidate: FirmwareDropImportCandidate? {
        if case .accepted(let candidate) = self { return candidate }
        return nil
    }

    var rejection: FirmwareDropImportRejection? {
        if case .rejected(let rejection) = self { return rejection }
        return nil
    }

    var isAccepted: Bool { candidate != nil }
}

// MARK: - 有界 ZIP 中央目录读取

private enum FirmwareDropZIPError: Error, Equatable {
    case unreadable
    case notAZIPArchive
    case endOfCentralDirectoryMissing
    case unsupportedMultiDiskArchive
    case centralDirectoryTruncated
    case centralDirectoryTooLarge
    case tooManyEntries
    case entryNameTooLong
    case buildManifestMissing
    case duplicateBuildManifest
    case unsupportedCompressionMethod
    case localHeaderInvalid
    case buildManifestTooLarge
    case buildManifestUnreadable
    case buildManifestInvalid
}

private enum FirmwareDropZIPLimits {
    static let maximumEOCDSearchBytes = 1_048_576
    static let maximumCentralDirectoryBytes = 64 * 1024 * 1024
    static let maximumEntries = 100_000
    static let maximumEntryNameBytes = 4096
    static let maximumManifestBytes = 32 * 1024 * 1024
    static let maximumBuildManifestName = "BuildManifest.plist"
}

private struct FirmwareDropZIPEntry: Equatable {
    let name: String
    let compressionMethod: UInt16
    let compressedSize: UInt64
    let uncompressedSize: UInt64
    let localHeaderOffset: UInt64
}

private struct FirmwareDropZIPDirectory: Equatable {
    let entries: [FirmwareDropZIPEntry]
    let isZIP64: Bool
}

private struct FirmwareDropZIPReader {
    let handle: FileHandle
    let fileSize: UInt64

    static func open(_ url: URL) throws -> FirmwareDropZIPReader {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            throw FirmwareDropZIPError.unreadable
        }
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw FirmwareDropZIPError.unreadable
        }
        return FirmwareDropZIPReader(handle: handle, fileSize: size)
    }

    func read(offset: UInt64, length: Int) throws -> Data {
        guard length >= 0,
              offset <= fileSize,
              UInt64(length) <= fileSize - offset else {
            throw FirmwareDropZIPError.centralDirectoryTruncated
        }
        try handle.seek(toOffset: offset)
        guard let data = try handle.read(upToCount: length),
              data.count == length else {
            throw FirmwareDropZIPError.centralDirectoryTruncated
        }
        return data
    }

    func readDirectory() throws -> FirmwareDropZIPDirectory {
        guard fileSize >= 22 else {
            throw FirmwareDropZIPError.endOfCentralDirectoryMissing
        }
        let searchBytes = Int(min(fileSize, UInt64(FirmwareDropZIPLimits.maximumEOCDSearchBytes + 22)))
        let searchStart = fileSize - UInt64(searchBytes)
        let tail = try read(offset: searchStart, length: searchBytes)
        guard let eocdIndexInTail = Self.findEOCD(in: tail) else {
            throw FirmwareDropZIPError.endOfCentralDirectoryMissing
        }
        let eocdOffset = searchStart + UInt64(eocdIndexInTail)
        let eocd = try read(offset: eocdOffset, length: 22)

        let diskNumber = eocd.leUInt16(4)
        let directoryStartDisk = eocd.leUInt16(6)
        guard diskNumber == 0, directoryStartDisk == 0 else {
            throw FirmwareDropZIPError.unsupportedMultiDiskArchive
        }

        var entryCount = UInt64(eocd.leUInt16(10))
        var directorySize = UInt64(eocd.leUInt32(12))
        var directoryOffset = UInt64(eocd.leUInt32(16))
        var isZIP64 = false
        let needsZIP64 = eocd.leUInt16(8) == 0xFFFF
            || entryCount == 0xFFFF
            || directorySize == 0xFFFF_FFFF
            || directoryOffset == 0xFFFF_FFFF
        if needsZIP64 {
            guard eocdOffset >= 20 else {
                throw FirmwareDropZIPError.centralDirectoryTruncated
            }
            let locator = try read(offset: eocdOffset - 20, length: 20)
            guard locator.leUInt32(0) == 0x07064b50 else {
                throw FirmwareDropZIPError.endOfCentralDirectoryMissing
            }
            let zip64EOCDOffset = locator.leUInt64(8)
            guard zip64EOCDOffset + 56 <= fileSize else {
                throw FirmwareDropZIPError.centralDirectoryTruncated
            }
            let zip64 = try read(offset: zip64EOCDOffset, length: 56)
            guard zip64.leUInt32(0) == 0x06064b50 else {
                throw FirmwareDropZIPError.endOfCentralDirectoryMissing
            }
            entryCount = zip64.leUInt64(32)
            directorySize = zip64.leUInt64(40)
            directoryOffset = zip64.leUInt64(48)
            isZIP64 = true
        }

        guard entryCount <= UInt64(FirmwareDropZIPLimits.maximumEntries) else {
            throw FirmwareDropZIPError.tooManyEntries
        }
        guard directorySize <= UInt64(FirmwareDropZIPLimits.maximumCentralDirectoryBytes) else {
            throw FirmwareDropZIPError.centralDirectoryTooLarge
        }
        guard directoryOffset <= fileSize,
              directorySize <= fileSize - directoryOffset else {
            throw FirmwareDropZIPError.centralDirectoryTruncated
        }
        let directory = try read(
            offset: directoryOffset,
            length: Int(directorySize))
        var entries: [FirmwareDropZIPEntry] = []
        var cursor = 0
        var parsed = 0
        while parsed < Int(entryCount) {
            guard cursor + 46 <= directory.count,
                  directory.leUInt32(cursor) == 0x02014b50 else {
                throw FirmwareDropZIPError.centralDirectoryTruncated
            }
            let flags = directory.leUInt16(cursor + 8)
            let method = directory.leUInt16(cursor + 10)
            var compressedSize = UInt64(directory.leUInt32(cursor + 20))
            var uncompressedSize = UInt64(directory.leUInt32(cursor + 24))
            let nameLength = Int(directory.leUInt16(cursor + 28))
            let extraLength = Int(directory.leUInt16(cursor + 30))
            let commentLength = Int(directory.leUInt16(cursor + 32))
            var localOffset = UInt64(directory.leUInt32(cursor + 42))
            guard nameLength <= FirmwareDropZIPLimits.maximumEntryNameBytes else {
                throw FirmwareDropZIPError.entryNameTooLong
            }
            let headerEnd = cursor + 46 + nameLength + extraLength + commentLength
            guard headerEnd <= directory.count else {
                throw FirmwareDropZIPError.centralDirectoryTruncated
            }
            let nameData = directory.subdata(
                in: (cursor + 46)..<(cursor + 46 + nameLength))
            let extraData = directory.subdata(
                in: (cursor + 46 + nameLength)..<(cursor + 46 + nameLength + extraLength))
            let name = Self.decodeName(nameData, utf8Flag: (flags & 0x0800) != 0)
            Self.applyZIP64Extra(
                extraData,
                compressedSize: &compressedSize,
                uncompressedSize: &uncompressedSize,
                localOffset: &localOffset)
            if !name.hasSuffix("/") {
                entries.append(FirmwareDropZIPEntry(
                    name: name,
                    compressionMethod: method,
                    compressedSize: compressedSize,
                    uncompressedSize: uncompressedSize,
                    localHeaderOffset: localOffset))
            }
            cursor = headerEnd
            parsed += 1
        }
        return FirmwareDropZIPDirectory(entries: entries, isZIP64: isZIP64)
    }

    func readBuildManifest(
        entry: FirmwareDropZIPEntry
    ) throws -> Data {
        guard entry.compressedSize <= UInt64(FirmwareDropZIPLimits.maximumManifestBytes),
              entry.uncompressedSize <= UInt64(FirmwareDropZIPLimits.maximumManifestBytes) else {
            throw FirmwareDropZIPError.buildManifestTooLarge
        }
        guard entry.localHeaderOffset + 30 <= fileSize else {
            throw FirmwareDropZIPError.localHeaderInvalid
        }
        let local = try read(offset: entry.localHeaderOffset, length: 30)
        guard local.leUInt32(0) == 0x04034b50 else {
            throw FirmwareDropZIPError.localHeaderInvalid
        }
        let nameLength = UInt64(local.leUInt16(26))
        let extraLength = UInt64(local.leUInt16(28))
        let dataStart = entry.localHeaderOffset + 30 + nameLength + extraLength
        guard dataStart <= fileSize,
              entry.compressedSize <= fileSize - dataStart else {
            throw FirmwareDropZIPError.localHeaderInvalid
        }
        let compressed = try read(
            offset: dataStart,
            length: Int(entry.compressedSize))
        let manifest: Data
        switch entry.compressionMethod {
        case 0:
            guard entry.uncompressedSize == 0
                    || entry.uncompressedSize == entry.compressedSize else {
                throw FirmwareDropZIPError.buildManifestUnreadable
            }
            manifest = compressed
        case 8:
            guard let inflated = Self.inflateRawDeflate(
                compressed,
                maximumOutput: FirmwareDropZIPLimits.maximumManifestBytes) else {
                throw FirmwareDropZIPError.buildManifestUnreadable
            }
            if entry.uncompressedSize > 0,
               UInt64(inflated.count) != entry.uncompressedSize {
                throw FirmwareDropZIPError.buildManifestUnreadable
            }
            manifest = inflated
        default:
            throw FirmwareDropZIPError.unsupportedCompressionMethod
        }
        guard !manifest.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(
                from: manifest,
                options: [],
                format: nil),
              let dictionary = plist as? [String: Any] else {
            throw FirmwareDropZIPError.buildManifestInvalid
        }
        let identities = dictionary["BuildIdentities"] as? [[String: Any]] ?? []
        let products = dictionary["SupportedProductTypes"] as? [Any] ?? []
        guard !identities.isEmpty || !products.isEmpty else {
            throw FirmwareDropZIPError.buildManifestInvalid
        }
        return manifest
    }

    private static func findEOCD(in data: Data) -> Int? {
        guard data.count >= 22 else { return nil }
        var index = data.count - 22
        while index >= 0 {
            if data.leUInt32(index) == 0x06054b50,
               index + 22 + Int(data.leUInt16(index + 20)) == data.count {
                return index
            }
            if index == 0 { break }
            index -= 1
        }
        return nil
    }

    private static func decodeName(_ data: Data, utf8Flag: Bool) -> String {
        if let text = String(data: data, encoding: .utf8) {
            return text
        }
        if !utf8Flag,
           let latin = String(data: data, encoding: .isoLatin1) {
            return latin
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func applyZIP64Extra(
        _ extra: Data,
        compressedSize: inout UInt64,
        uncompressedSize: inout UInt64,
        localOffset: inout UInt64
    ) {
        let needsUncompressed = uncompressedSize == 0xFFFF_FFFF
        let needsCompressed = compressedSize == 0xFFFF_FFFF
        let needsOffset = localOffset == 0xFFFF_FFFF
        guard needsUncompressed || needsCompressed || needsOffset else { return }
        var cursor = 0
        while cursor + 4 <= extra.count {
            let headerID = extra.leUInt16(cursor)
            let size = Int(extra.leUInt16(cursor + 2))
            let bodyStart = cursor + 4
            guard bodyStart + size <= extra.count else { return }
            if headerID == 0x0001 {
                var body = bodyStart
                if needsUncompressed {
                    guard body + 8 <= bodyStart + size else { return }
                    uncompressedSize = extra.leUInt64(body)
                    body += 8
                }
                if needsCompressed {
                    guard body + 8 <= bodyStart + size else { return }
                    compressedSize = extra.leUInt64(body)
                    body += 8
                }
                if needsOffset {
                    guard body + 8 <= bodyStart + size else { return }
                    localOffset = extra.leUInt64(body)
                }
                return
            }
            cursor = bodyStart + size
        }
    }

    private static func inflateRawDeflate(
        _ compressed: Data,
        maximumOutput: Int
    ) -> Data? {
        var stream = z_stream()
        let initResult = inflateInit2_(
            &stream,
            -15,
            zlibVersion(),
            Int32(MemoryLayout<z_stream>.size))
        guard initResult == Z_OK else { return nil }
        defer { _ = inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 64 * 1024
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        var status: Int32 = Z_OK
        compressed.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?
                .assumingMemoryBound(to: Bytef.self) else {
                status = Z_DATA_ERROR
                return
            }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(compressed.count)
            while true {
                let produced: Int = chunk.withUnsafeMutableBytes { out -> Int in
                    guard let outBase = out.baseAddress?
                        .assumingMemoryBound(to: Bytef.self) else {
                        return 0
                    }
                    stream.next_out = outBase
                    stream.avail_out = uInt(chunkSize)
                    status = inflate(&stream, Z_NO_FLUSH)
                    return chunkSize - Int(stream.avail_out)
                }
                if produced > 0 {
                    output.append(contentsOf: chunk[0..<produced])
                }
                if status == Z_STREAM_END { break }
                if status != Z_OK { break }
                if produced == 0 && stream.avail_in == 0 { break }
                if output.count > maximumOutput { break }
            }
        }
        guard status == Z_STREAM_END,
              output.count <= maximumOutput else {
            return nil
        }
        return output
    }
}

private extension Data {
    func leUInt16(_ offset: Int) -> UInt16 {
        guard offset + 2 <= count else { return 0 }
        return UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }

    func leUInt32(_ offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return UInt32(self[offset])
            | UInt32(self[offset + 1]) << 8
            | UInt32(self[offset + 2]) << 16
            | UInt32(self[offset + 3]) << 24
    }

    func leUInt64(_ offset: Int) -> UInt64 {
        UInt64(leUInt32(offset)) | UInt64(leUInt32(offset + 4)) << 32
    }
}

// MARK: - 导入入口

enum FirmwareDropImport {
    static let acceptedFileExtension = "ipsw"
    static let maximumManifestBytes = FirmwareDropZIPLimits.maximumManifestBytes
    /// 拖放导入绝不自动启动 Restore。
    static let automaticallyExecutesRestore = false
    /// 拖放导入绝不删除文件；废弃包只能由用户显式移到废纸篓。
    static let automaticallyDeletesPackages = false

    static func isDropCandidate(_ url: URL) -> Bool {
        url.isFileURL
            && url.pathExtension.lowercased() == acceptedFileExtension
    }

    /// 只做离线检查，不启动任何进程、不移动/删除文件。
    static func inspect(url: URL) -> FirmwareDropImportResult {
        guard url.isFileURL, !url.path.isEmpty else {
            return .rejected(FirmwareDropImportRejection(
                reason: .notAFileURL,
                url: url))
        }
        let path = url.path
        var info = stat()
        guard lstat(path, &info) == 0 else {
            let reason: FirmwareDropImportRejectionReason =
                errno == ENOENT ? .notAFirmwareFile : .unreadable
            return .rejected(FirmwareDropImportRejection(reason: reason, url: url))
        }
        let fileType = info.st_mode & S_IFMT
        if fileType == S_IFLNK {
            return .rejected(FirmwareDropImportRejection(
                reason: .symbolLinkRefused,
                url: url))
        }
        guard fileType == S_IFREG else {
            return .rejected(FirmwareDropImportRejection(
                reason: .notARegularFile,
                url: url))
        }
        guard url.pathExtension.lowercased() == acceptedFileExtension else {
            return .rejected(FirmwareDropImportRejection(
                reason: .unsupportedExtension,
                url: url))
        }
        let fileSize = Int64(info.st_size)
        guard fileSize > 0 else {
            return .rejected(FirmwareDropImportRejection(
                reason: .emptyFile,
                url: url))
        }
        guard fileSize >= 22 else {
            return .rejected(FirmwareDropImportRejection(
                reason: .notAZIPArchive,
                url: url))
        }
        do {
            let reader = try FirmwareDropZIPReader.open(url)
            let directory = try reader.readDirectory()
            let manifests = directory.entries.filter {
                $0.name == FirmwareDropZIPLimits.maximumBuildManifestName
            }
            guard !manifests.isEmpty else {
                throw FirmwareDropZIPError.buildManifestMissing
            }
            guard manifests.count == 1 else {
                throw FirmwareDropZIPError.duplicateBuildManifest
            }
            let manifest = try reader.readBuildManifest(entry: manifests[0])
            let digest = SHA256.hash(data: manifest)
                .map { String(format: "%02x", $0) }
                .joined()
            return .accepted(FirmwareDropImportCandidate(
                url: url,
                fileName: url.lastPathComponent,
                fileSize: fileSize,
                zipEntryCount: directory.entries.count,
                isZIP64: directory.isZIP64,
                buildManifestByteCount: manifest.count,
                buildManifestSHA256: digest))
        } catch let error as FirmwareDropZIPError {
            return .rejected(FirmwareDropImportRejection(
                reason: Self.reason(for: error),
                url: url))
        } catch {
            return .rejected(FirmwareDropImportRejection(
                reason: .unreadable,
                url: url))
        }
    }

    static func inspect(urls: [URL]) -> [FirmwareDropImportResult] {
        urls.map(inspect(url:))
    }

    private static func reason(
        for error: FirmwareDropZIPError
    ) -> FirmwareDropImportRejectionReason {
        switch error {
        case .unreadable: return .unreadable
        case .notAZIPArchive: return .notAZIPArchive
        case .endOfCentralDirectoryMissing: return .endOfCentralDirectoryMissing
        case .unsupportedMultiDiskArchive: return .unsupportedMultiDiskArchive
        case .centralDirectoryTruncated: return .centralDirectoryTruncated
        case .centralDirectoryTooLarge: return .centralDirectoryTooLarge
        case .tooManyEntries: return .tooManyEntries
        case .entryNameTooLong: return .entryNameTooLong
        case .buildManifestMissing: return .buildManifestMissing
        case .duplicateBuildManifest: return .duplicateBuildManifest
        case .unsupportedCompressionMethod: return .unsupportedCompressionMethod
        case .localHeaderInvalid: return .localHeaderInvalid
        case .buildManifestTooLarge: return .buildManifestTooLarge
        case .buildManifestUnreadable: return .buildManifestUnreadable
        case .buildManifestInvalid: return .buildManifestInvalid
        }
    }

    // MARK: 非破坏的「移到废纸篓」

    static func trashDecision(for url: URL) -> FirmwareDropTrashDecision {
        guard url.isFileURL, !url.path.isEmpty else {
            return .refused(.notAFileURL, message: FirmwareDropImportRejectionReason.notAFileURL.message)
        }
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            return .refused(.notAFirmwareFile, message: FirmwareDropImportRejectionReason.notAFirmwareFile.message)
        }
        switch info.st_mode & S_IFMT {
        case S_IFLNK:
            return .refused(.symbolLinkRefused, message: FirmwareDropImportRejectionReason.symbolLinkRefused.message)
        case S_IFREG:
            break
        default:
            return .refused(.notARegularFile, message: FirmwareDropImportRejectionReason.notARegularFile.message)
        }
        guard url.pathExtension.lowercased() == acceptedFileExtension else {
            return .refused(.trashRefused, message: FirmwareDropImportRejectionReason.trashRefused.message)
        }
        return .allowed
    }

    /// 只有用户显式操作才调用。使用系统废纸篓（可恢复），不直接删除。
    /// 注入的回收闭包仅供测试使用，生产默认走系统废纸篓。
    static func moveRejectedPackageToTrash(
        _ url: URL,
        injectedTrash: ((URL) throws -> URL?)? = nil
    ) -> FirmwareDropTrashResult {
        switch trashDecision(for: url) {
        case .refused(let reason, let message):
            return FirmwareDropTrashResult(
                outcome: .refused,
                reason: reason,
                message: message)
        case .allowed:
            break
        }
        do {
            if let injectedTrash {
                let resulting = try injectedTrash(url)
                return FirmwareDropTrashResult(
                    outcome: .moved,
                    reason: nil,
                    message: resulting.map { "已移到废纸篓：\($0.path)" }
                        ?? "已移到废纸篓。")
            }
            var resultingURL: NSURL?
            try FileManager.default.trashItem(
                at: url,
                resultingItemURL: &resultingURL)
            let suffix = resultingURL.map { "：\($0.path)" } ?? "。"
            return FirmwareDropTrashResult(
                outcome: .moved,
                reason: nil,
                message: "已移到废纸篓" + suffix)
        } catch {
            return FirmwareDropTrashResult(
                outcome: .failed,
                reason: nil,
                message: "移到废纸篓失败：\(error.localizedDescription)")
        }
    }
}

enum FirmwareDropTrashDecision: Equatable, Sendable {
    case allowed
    case refused(FirmwareDropImportRejectionReason, message: String)

    var isAllowed: Bool {
        if case .allowed = self { return true }
        return false
    }
}

struct FirmwareDropTrashResult: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case moved
        case refused
        case failed
    }

    let outcome: Outcome
    let reason: FirmwareDropImportRejectionReason?
    let message: String

    var didMove: Bool { outcome == .moved }
}

// MARK: - 拖放区（增量视图，由 Lead 接入现有工作台）

/// 最简 .ipsw 拖放区：显示检查结果；对坏包只提供显式「移到废纸篓」。
/// 该视图不启动 Restore、不读取设备、不触碰任何已有任务状态。
struct FirmwareDropZoneView: View {
    var compact: Bool = false
    var onAccepted: (FirmwareDropImportCandidate) -> Void = { _ in }

    @State private var results: [FirmwareDropImportResult] = []
    @State private var isTargeted = false
    @State private var pendingTrash: URL?
    @State private var trashFeedback = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.doc")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("拖入 .ipsw 固件包"))
                        .font(.system(size: 12, weight: .semibold))
                    if !compact {
                        Text(L10n.t("只做离线检查：不自动刷机、不自动删除文件。"))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            if !results.isEmpty {
                ForEach(Array(results.enumerated()), id: \.offset) { _, result in
                    resultRow(result)
                }
            }
            if !trashFeedback.isEmpty {
                Text(trashFeedback)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(compact ? 8 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor)))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isTargeted ? Color.accentColor : Color.secondary.opacity(0.25),
                    lineWidth: isTargeted ? 1.6 : 0.8)
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $isTargeted) { providers in
            handleDrop(providers)
        }
        .alert(
            L10n.t("将损坏的固件包移到废纸篓？"),
            isPresented: Binding(
                get: { pendingTrash != nil },
                set: { if !$0 { pendingTrash = nil } })
        ) {
            Button(L10n.t("取消"), role: .cancel) { pendingTrash = nil }
            Button(L10n.t("移到废纸篓"), role: .destructive) {
                guard let url = pendingTrash else { return }
                pendingTrash = nil
                let result = FirmwareDropImport.moveRejectedPackageToTrash(url)
                trashFeedback = result.message
            }
        } message: {
            Text(L10n.t("该操作使用系统废纸篓，可恢复；不会直接永久删除。"))
        }
        .accessibilityIdentifier("r11-firmware-drop-zone")
    }

    @ViewBuilder
    private func resultRow(_ result: FirmwareDropImportResult) -> some View {
        switch result {
        case .accepted(let candidate):
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 1) {
                    Text(candidate.fileName)
                        .font(.system(size: 11, weight: .medium))
                    Text(L10n.t("固件包可读")
                        + " · BuildManifest " + shortDigest(candidate.buildManifestSHA256))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button(L10n.t("使用")) { onAccepted(candidate) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        case .rejected(let rejection):
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 1) {
                    Text(rejection.url.lastPathComponent)
                        .font(.system(size: 11, weight: .medium))
                    Text(L10n.t(rejection.message))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button(L10n.t("移到废纸篓")) {
                    pendingTrash = rejection.url
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(!FirmwareDropImport.trashDecision(
                    for: rejection.url).isAllowed)
            }
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers {
            guard provider.canLoadObject(ofClass: URL.self) else { continue }
            handled = true
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in
                    inspectOnMain(url)
                }
            }
        }
        return handled
    }

    @MainActor
    private func inspectOnMain(_ url: URL) {
        results.append(FirmwareDropImport.inspect(url: url))
    }

    private func shortDigest(_ digest: String) -> String {
        String(digest.prefix(12))
    }
}
