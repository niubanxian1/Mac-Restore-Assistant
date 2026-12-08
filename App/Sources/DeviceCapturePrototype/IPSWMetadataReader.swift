import CryptoKit
import Darwin
import Foundation

enum IPSWFileValidity: String, Codable, Equatable, Hashable, Sendable {
    case valid = "VALID"
    case invalid = "INVALID"
    case unverified = "UNVERIFIED"
}

enum HardwareCompatibilityStatus: String, Codable, Equatable, Hashable, Sendable {
    case compatible = "COMPATIBLE"
    case incompatible = "INCOMPATIBLE"
    case unverified = "UNVERIFIED"
}

struct HardwareCompatibility: Codable, Equatable, Hashable, Sendable {
    let status: HardwareCompatibilityStatus
    let message: String
}

struct RestoreTargetIdentity: Codable, Equatable, Hashable, Sendable {
    let productType: String?
    let deviceClass: String?
    let boardID: Int?
    let chipID: Int?
}

struct IPSWBuildIdentity: Codable, Equatable, Hashable, Sendable {
    let deviceClass: String?
    let boardID: Int?
    let chipID: Int?
}

struct IPSWMetadata: Codable, Equatable, Hashable, Sendable {
    let productTypes: [String]
    let identities: [IPSWBuildIdentity]
    let productVersion: String?
    let productBuild: String?

    var deviceClasses: [String] {
        Array(Set(identities.compactMap(\.deviceClass))).sorted()
    }

    var boardChipPairs: [String] {
        identities.compactMap { identity in
            guard let board = identity.boardID, let chip = identity.chipID else { return nil }
            return String(format: "0x%X/0x%X", board, chip)
        }
    }
}

struct IPSWFileIdentity: Codable, Equatable, Hashable, Sendable {
    let canonicalRealpath: String
    let dev: UInt64
    let ino: UInt64
    let sizeBytes: UInt64
    let mtimeNs: Int64
    let ctimeNs: Int64
    let buildManifestSHA256: String
}

extension IPSWFileIdentity {
    /// 内容身份：只有「路径 / 字节数 / BuildManifest SHA-256」改变才说明用户换了
    /// 固件或文件被改写。
    ///
    /// `dev` / `ino` / `mtimeNs` / `ctimeNs` 属于**元数据**，会被复制、移动、
    /// Finder 写入扩展属性、iCloud 同步等与内容无关的动作改变；把它们当作启动门槛
    /// 会让合法固件被拒绝（真实案例：任务 7E64BDA9，PREFLIGHT，
    /// 「启动前 IPSW 文件身份与已绑定元数据不一致」而 cfgutil 从未启动）。
    func hasSameContentIdentity(as other: IPSWFileIdentity) -> Bool {
        canonicalRealpath == other.canonicalRealpath
            && sizeBytes == other.sizeBytes
            && buildManifestSHA256 == other.buildManifestSHA256
    }

    /// 元数据差异的人类可读说明（只用于日志与失败摘要，不参与判定）。
    func metadataDriftDescription(comparedTo other: IPSWFileIdentity) -> String {
        var parts: [String] = []
        if dev != other.dev { parts.append("dev \(other.dev)→\(dev)") }
        if ino != other.ino { parts.append("ino \(other.ino)→\(ino)") }
        if mtimeNs != other.mtimeNs { parts.append("mtime 变化") }
        if ctimeNs != other.ctimeNs { parts.append("ctime 变化") }
        return parts.isEmpty ? "无" : parts.joined(separator: "，")
    }

    /// 内容差异说明；返回 nil 表示内容身份一致。
    func contentDiffDescription(comparedTo other: IPSWFileIdentity) -> String? {
        var parts: [String] = []
        if canonicalRealpath != other.canonicalRealpath {
            parts.append("路径 \(other.canonicalRealpath) → \(canonicalRealpath)")
        }
        if sizeBytes != other.sizeBytes {
            parts.append("大小 \(other.sizeBytes) → \(sizeBytes) 字节")
        }
        if buildManifestSHA256 != other.buildManifestSHA256 {
            parts.append("BuildManifest SHA-256 变化")
        }
        return parts.isEmpty ? nil : parts.joined(separator: "；")
    }
}

struct IPSWMetadataReadResult: Equatable, Sendable {
    let validity: IPSWFileValidity
    let metadata: IPSWMetadata?
    let error: String?
    let fileIdentity: IPSWFileIdentity?
    let buildManifestSHA256: String
    let wholeFileSHA256: String?

    init(
        validity: IPSWFileValidity,
        metadata: IPSWMetadata?,
        error: String?,
        fileIdentity: IPSWFileIdentity? = nil,
        buildManifestSHA256: String = "",
        wholeFileSHA256: String? = nil
    ) {
        self.validity = validity
        self.metadata = metadata
        self.error = error
        self.fileIdentity = fileIdentity
        self.buildManifestSHA256 = buildManifestSHA256
        self.wholeFileSHA256 = wholeFileSHA256
    }
}

enum IPSWIdentityVerification: Equatable, Sendable {
    case valid(identity: IPSWFileIdentity, metadata: IPSWMetadata)
    case changed(actual: IPSWFileIdentity)
    case invalid(reason: String)
}

enum IPSWMetadataError: Error, LocalizedError {
    case cannotRead(String)
    case metadataTooLarge
    case invalidManifest

    var errorDescription: String? {
        switch self {
        case .cannotRead(let reason): return reason
        case .metadataTooLarge: return "BuildManifest.plist exceeds the bounded read limit."
        case .invalidManifest: return "BuildManifest.plist has no usable supported products or identities."
        }
    }
}

enum IPSWMetadataReader {
    static let maximumManifestBytes = 32 * 1024 * 1024
    static let metadataReadTimeout: TimeInterval = 25

    static func read(url: URL) throws -> IPSWMetadataReadResult {
        let before = try statFingerprint(url)
        let manifestData = try boundedMember(
            archive: url,
            member: "BuildManifest.plist",
            limit: maximumManifestBytes)
        guard let manifestData,
              let manifestPlist = try? PropertyListSerialization.propertyList(
                from: manifestData,
                options: [],
                format: nil),
              let manifest = manifestPlist as? [String: Any] else {
            return IPSWMetadataReadResult(
                validity: .invalid,
                metadata: nil,
                error: "BuildManifest.plist is missing or invalid.",
                buildManifestSHA256: manifestData.map(sha256Hex) ?? "")
        }
        let manifestSHA256 = sha256Hex(manifestData)

        let products = stringArray(manifest["SupportedProductTypes"])
        let identities = buildIdentities(manifest["BuildIdentities"])
        guard !products.isEmpty || !identities.isEmpty else {
            return IPSWMetadataReadResult(
                validity: .invalid,
                metadata: nil,
                error: IPSWMetadataError.invalidManifest.localizedDescription,
                buildManifestSHA256: manifestSHA256)
        }

        let systemData = try? boundedMember(
            archive: url,
            member: "SystemVersion.plist",
            limit: 1024 * 1024)
        let system = systemData.flatMap { data -> [String: Any]? in
            guard let plist = try? PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil) else { return nil }
            return plist as? [String: Any]
        }

        let after = try statFingerprint(url)
        guard before == after else {
            return IPSWMetadataReadResult(
                validity: .invalid,
                metadata: nil,
                error: "IPSW changed while metadata was being read.",
                buildManifestSHA256: manifestSHA256)
        }
        let identity = after.withBuildManifestSHA256(manifestSHA256)

        let version = text(manifest["ProductVersion"])
            ?? text(system?["ProductVersion"])
        let build = text(manifest["ProductBuildVersion"])
            ?? text(system?["ProductBuildVersion"])
        return IPSWMetadataReadResult(
            validity: .valid,
            metadata: IPSWMetadata(
                productTypes: products,
                identities: identities,
                productVersion: version,
                productBuild: build),
            error: nil,
            fileIdentity: identity,
            buildManifestSHA256: manifestSHA256,
            wholeFileSHA256: nil)
    }

    /// Layer 2 only needs one bounded member. Reuse the existing
    /// central-directory reader; never expand the IPSW with `ditto -x`.
    static func readBuildManifestData(
        url: URL,
        limit: Int = maximumManifestBytes
    ) throws -> Data? {
        try boundedMember(
            archive: url,
            member: "BuildManifest.plist",
            limit: limit)
    }

    static func fileIdentity(
        url: URL,
        buildManifestSHA256: String
    ) throws -> IPSWFileIdentity {
        try statFingerprint(url)
            .withBuildManifestSHA256(buildManifestSHA256)
    }

    static func verifyIdentity(
        url: URL,
        expected: IPSWFileIdentity
    ) throws -> IPSWIdentityVerification {
        let result = try read(url: url)
        guard result.validity == .valid,
              let metadata = result.metadata,
              let actual = result.fileIdentity else {
            return .invalid(
                reason: result.error
                    ?? "IPSW metadata could not be revalidated.")
        }
        guard actual == expected else {
            return .changed(actual: actual)
        }
        return .valid(identity: actual, metadata: metadata)
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private struct StatFingerprint: Equatable {
        let canonicalRealpath: String
        let dev: UInt64
        let ino: UInt64
        let sizeBytes: UInt64
        let mtimeNs: Int64
        let ctimeNs: Int64

        func withBuildManifestSHA256(_ digest: String) -> IPSWFileIdentity {
            IPSWFileIdentity(
                canonicalRealpath: canonicalRealpath,
                dev: dev,
                ino: ino,
                sizeBytes: sizeBytes,
                mtimeNs: mtimeNs,
                ctimeNs: ctimeNs,
                buildManifestSHA256: digest)
        }
    }

    private static func statFingerprint(_ url: URL) throws -> StatFingerprint {
        let canonicalPath = try canonicalRealpath(url)
        var fileStat = stat()
        let status = canonicalPath.withCString {
            Darwin.lstat($0, &fileStat)
        }
        guard status == 0 else {
            throw POSIXError(
                POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (fileStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw IPSWMetadataError.cannotRead(
                "Selected IPSW is not a regular file.")
        }
        return StatFingerprint(
            canonicalRealpath: canonicalPath,
            dev: UInt64(fileStat.st_dev),
            ino: UInt64(fileStat.st_ino),
            sizeBytes: UInt64(fileStat.st_size),
            mtimeNs: nanoseconds(
                seconds: fileStat.st_mtimespec.tv_sec,
                nanoseconds: fileStat.st_mtimespec.tv_nsec),
            ctimeNs: nanoseconds(
                seconds: fileStat.st_ctimespec.tv_sec,
                nanoseconds: fileStat.st_ctimespec.tv_nsec))
    }

    private static func canonicalRealpath(_ url: URL) throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let resolved = buffer.withUnsafeMutableBufferPointer { pointer in
            guard let base = pointer.baseAddress else { return false }
            return url.withUnsafeFileSystemRepresentation { source in
                guard let source else { return false }
                return Darwin.realpath(source, base) != nil
            }
        }
        guard resolved else {
            throw POSIXError(
                POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        return String(cString: buffer)
    }

    private static func nanoseconds(
        seconds: Int,
        nanoseconds: Int
    ) -> Int64 {
        Int64(seconds) * 1_000_000_000 + Int64(nanoseconds)
    }

    private static func boundedMember(
        archive: URL,
        member: String,
        limit: Int
    ) throws -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-p", archive.path, member]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()

        let finished = DispatchSemaphore(value: 0)
        let stateLock = NSLock()
        var outputData = Data()
        var exceededLimit = false
        DispatchQueue.global(qos: .utility).async {
            defer { finished.signal() }
            while true {
                let chunk = try? output.fileHandleForReading.read(upToCount: 65_536)
                guard let chunk, !chunk.isEmpty else { break }
                stateLock.lock()
                if outputData.count + chunk.count > limit {
                    exceededLimit = true
                    stateLock.unlock()
                    process.terminate()
                    break
                }
                outputData.append(chunk)
                stateLock.unlock()
            }
        }
        if finished.wait(timeout: .now() + metadataReadTimeout) == .timedOut {
            process.terminate()
            _ = finished.wait(timeout: .now() + 1)
            try? output.fileHandleForReading.close()
            throw IPSWMetadataError.cannotRead(
                "Timed out while reading \(member) from the IPSW.")
        }
        // R11.32A4：排空完成后进程可能仍卡在退出（unzip 半死），
        // 这里改为**有限等待**；超时先 TERM、再有限宽限，最后 KILL，
        // 绝不再无界 `waitUntilExit()`。读取结果已拿到，退出等待不影响返回值。
        waitForExit(process, timeout: 5, terminateGrace: 1)
        stateLock.lock()
        let data = outputData
        let tooLarge = exceededLimit
        stateLock.unlock()
        if tooLarge {
            throw IPSWMetadataError.metadataTooLarge
        }
        return process.terminationStatus == 0 ? data : nil
    }

    /// R11.32A4：有限退出等待（TERM → 宽限 → KILL），返回是否已确认退出。
    @discardableResult
    private static func waitForExit(
        _ process: Process,
        timeout: TimeInterval,
        terminateGrace: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while process.isRunning {
            if Date() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning {
            process.terminate()
            let killDeadline = Date().addingTimeInterval(max(0.05, terminateGrace))
            while process.isRunning, Date() < killDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            let hardDeadline = Date().addingTimeInterval(max(0.05, terminateGrace))
            while process.isRunning, Date() < hardDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        return !process.isRunning
    }

    private static func buildIdentities(_ value: Any?) -> [IPSWBuildIdentity] {
        guard let rows = value as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            let info = row["Info"] as? [String: Any] ?? [:]
            let deviceClass = text(info["DeviceClass"])?.lowercased()
            let board = int(row["ApBoardID"]) ?? int(info["ApBoardID"])
            let chip = int(row["ApChipID"]) ?? int(info["ApChipID"])
            guard deviceClass != nil || board != nil || chip != nil else { return nil }
            return IPSWBuildIdentity(
                deviceClass: deviceClass,
                boardID: board,
                chipID: chip)
        }
    }

    private static func stringArray(_ value: Any?) -> [String] {
        guard let values = value as? [Any] else { return [] }
        return Array(Set(values.compactMap(text))).sorted()
    }

    private static func text(_ value: Any?) -> String? {
        guard let value else { return nil }
        let text = String(describing: value).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        guard let text = text(value) else { return nil }
        if text.lowercased().hasPrefix("0x") {
            return Int(text.dropFirst(2), radix: 16)
        }
        return Int(text, radix: 10)
    }
}

enum IPSWCompatibilityEvaluator {
    /// R11.31.20（B1）：目标设备平台（仅由目标身份字段判定，nil = 无法判定）。
    ///
    /// 不使用任何机型映射表；只复用分类器的结构性前缀/芯片区间判定。
    static func targetPlatform(
        for target: RestoreTargetIdentity
    ) -> FirmwarePlatform? {
        if let productType = normalized(target.productType),
           productType.hasPrefix("ibridge") {
            return .t2IntelMac
        }
        let platform = FirmwarePlatformClassifier.macPlatform(
            fromProductTypes: target.productType.map { [$0] } ?? [],
            chipIDs: target.chipID.map { [$0] } ?? [])
        guard let platform, platform != .unknownPlatform else { return nil }
        return platform
    }

    /// R11.31.20（B1）：deviceClass 同族谓词（可判定，不使用机型表）。
    ///
    /// 同族 = 规范化后完全相等，或同属 `iBridge*` 家族，或同属一个 Mac 机型族
    /// （`, ` 之前的型号前缀相同，例如 Mac14,2 / Mac14,7）。
    static func isSameDeviceClassFamily(
        _ lhs: String?,
        _ rhs: String?
    ) -> Bool {
        guard let lhs = normalized(lhs), let rhs = normalized(rhs) else {
            return false
        }
        if lhs == rhs { return true }
        guard let lhsFamily = deviceClassFamily(lhs),
              let rhsFamily = deviceClassFamily(rhs) else { return false }
        return lhsFamily == rhsFamily
    }

    static func deviceClassFamily(_ normalizedClass: String) -> String? {
        if normalizedClass.hasPrefix("ibridge") { return "ibridge" }
        guard normalizedClass.hasPrefix("mac") else { return nil }
        return normalizedClass.split(separator: ",").first.map(String.init)
    }

    /// R11.31.20（B1）：T2 同族容差（plan §5.2 的全部前置条件逐条实现）。
    ///
    /// 只在 `productType` 不命中时放宽到既有 board+chip 精确匹配分支；
    /// **绝不**在此新增 `.compatible` 产出点。
    static func allowsT2FamilyTolerance(
        metadata: IPSWMetadata,
        target: RestoreTargetIdentity,
        firmwarePlatform: FirmwarePlatform
    ) -> Bool {
        guard firmwarePlatform == .t2IntelMac,
              target.chipID == FirmwarePlatformClassifier.t2ChipID,
              let board = target.boardID, board > 0,
              let chip = target.chipID, chip > 0 else {
            return false
        }
        let matches = metadata.identities.filter {
            $0.boardID == board && $0.chipID == chip
        }
        guard matches.count == 1, let identity = matches.first else {
            return false
        }
        // deviceClass 必须可判定：固件侧给出唯一 deviceClass，目标侧要么未读取，
        // 要么与固件侧同族；跨族一律不放宽。
        guard let firmwareClass = normalized(identity.deviceClass) else {
            return false
        }
        guard let targetClass = normalized(target.deviceClass) else { return true }
        return isSameDeviceClassFamily(targetClass, firmwareClass)
    }

    static func evaluate(
        metadata: IPSWMetadata,
        target: RestoreTargetIdentity
    ) -> HardwareCompatibility {
        // ---------- R11.31.20（B1）：平台一致性只做过滤器 ----------
        // 本分支只允许产出 `.incompatible` / `.unverified`，绝不产出 `.compatible`。
        let firmwarePlatform = FirmwarePlatformClassifier.classify(
            metadata: metadata, fileName: "")
        if let targetPlatform = targetPlatform(for: target),
           firmwarePlatform != .unknownPlatform,
           targetPlatform != firmwarePlatform {
            switch (targetPlatform, firmwarePlatform) {
            case (.t2IntelMac, .appleSiliconMac):
                return HardwareCompatibility(
                    status: .incompatible,
                    message: "T2 Intel 设备不能使用 Apple Silicon（UniversalMac）固件。")
            case (.appleSiliconMac, .t2IntelMac):
                return HardwareCompatibility(
                    status: .incompatible,
                    message: "Apple Silicon 设备不能使用 T2（iBridge）固件。")
            default:
                return HardwareCompatibility(
                    status: .incompatible,
                    message: "固件平台与目标设备平台不一致，已禁止启动。")
            }
        }

        let product = target.productType?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // R11.32A2 补充（修补 2.3）：硬件 CPID/BDID 精确命中优先于静态表
        // ProductType。静态表误映射/旧版 IPSW 不含该 ProductType 时，绝不
        // 据此把真实硬件可刷的目标误判为 `.incompatible`。
        let hardwareExactMatch: Bool = {
            guard let board = target.boardID, let chip = target.chipID,
                  board > 0, chip > 0 else { return false }
            return metadata.identities.contains {
                $0.boardID == board && $0.chipID == chip
            }
        }()
        if let product, !product.isEmpty,
           !metadata.productTypes.contains(product),
           !hardwareExactMatch,
           !allowsT2FamilyTolerance(
            metadata: metadata,
            target: target,
            firmwarePlatform: firmwarePlatform) {
            return HardwareCompatibility(
                status: .incompatible,
                message: "目标 ProductType 不在固件支持列表中，且 CPID/BDID 未精确命中。")
        }

        if let board = target.boardID, let chip = target.chipID {
            guard !metadata.identities.isEmpty else {
                return HardwareCompatibility(
                    status: .unverified,
                    message: "固件缺少 BuildIdentity；不能判定精确硬件兼容性，需人工确认。")
            }
            let matching = metadata.identities.filter {
                $0.boardID == board && $0.chipID == chip
            }
            guard !matching.isEmpty else {
                return HardwareCompatibility(
                    status: .incompatible,
                    message: "同一 BuildIdentity 中没有目标 BoardID/ChipID。")
            }
            if let targetClass = normalized(target.deviceClass) {
                let classMatches = matching.contains {
                    normalized($0.deviceClass) == targetClass
                }
                guard classMatches else {
                    return HardwareCompatibility(
                        status: .incompatible,
                        message: "目标 DeviceClass 与同一 BuildIdentity 不一致。")
                }
                return HardwareCompatibility(
                    status: .compatible,
                    message: "ProductType、DeviceClass 与 BoardID/ChipID 均精确匹配。")
            }
            let targetClassUnread = normalized(target.deviceClass) == nil
            let classes = Set(matching.compactMap {
                normalized($0.deviceClass)
            })
            // R11.32A2 补充（修补 2.1）：目标 DeviceClass 未读取（DFU / 新机型）
            // 时，只要 CPID+BDID 精确命中 BuildManifest 就允许刷机；多个
            // DeviceClass 变体或缺失都不再退回 `.unverified`。
            if targetClassUnread
                || (matching.allSatisfy { normalized($0.deviceClass) != nil }
                    && classes.count == 1) {
                return HardwareCompatibility(
                    status: .compatible,
                    message: "按硬件 CPID/BDID 精确命中固件 BuildManifest；静态机型表未收录不影响刷机。")
            }
            return HardwareCompatibility(
                status: .unverified,
                message: classes.count > 1
                    ? "硬件配对命中，但固件存在多个 DeviceClass；需人工确认。"
                    : "硬件配对命中，但目标 DeviceClass 未读取；需人工确认。")
        }

        guard product != nil else {
            return HardwareCompatibility(
                status: .unverified,
                message: "目标硬件身份不足，无法检查精确 BuildIdentity。")
        }
        return HardwareCompatibility(
            status: .unverified,
            message: "固件支持该 ProductType，但缺少 BoardID/ChipID；需人工确认。")
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? nil : normalized
    }
}
