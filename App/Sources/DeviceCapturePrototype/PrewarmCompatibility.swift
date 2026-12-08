import Foundation

/// R11.31.7：预热资格状态。
///
/// - `.supported`：可直接建立缓存并按记录做目录恢复（15 / 26 / 27）。
/// - `.requiresStructureValidation`：允许建立缓存，但目录恢复必须先通过
///   `PrewarmDirectoryRestoreValidator` 的客观结构校验（12 / 13 / 14）。
/// - `.unsupported` / `.unknown`：明确不支持或无法判定，一律 fail-closed。
enum PrewarmCompatibilityStatus: Equatable {
    case supported
    case requiresStructureValidation(reason: String)
    case unsupported(reason: String)
    case unknown(reason: String)

    /// 既有语义：只有明确支持的版本才允许预热。保持兼容，避免旧调用点行为漂移。
    var allowsPrewarm: Bool { self == .supported }

    /// R11.31.7：缓存准备（解包）资格。12/13/14 允许建缓存但不得直接目录恢复。
    var allowsCachePreparation: Bool {
        switch self {
        case .supported, .requiresStructureValidation:
            return true
        case .unsupported, .unknown:
            return false
        }
    }

    /// R11.31.7：目录恢复资格。`.requiresStructureValidation` 仍需运行时结构校验。
    var allowsDirectoryRestore: Bool {
        switch self {
        case .supported, .requiresStructureValidation:
            return true
        case .unsupported, .unknown:
            return false
        }
    }
}

/// R11.13.1: strict dotted version parsing. Beta suffixes, empty components,
/// non-numeric components and unknown versions are not silently treated as 27.
///
/// R11.31.7：把「能不能建缓存」与「能不能走目录恢复」拆成两个显式契约：
/// 缓存准备支持 **{12, 13, 14, 15, 26, 27}**（逐项枚举，绝不写成数值区间，16–25 与 >=28
/// 明确不支持）；目录恢复只直接支持 **{15, 26, 27}**，12/13/14 必须通过客观结构校验。
enum PrewarmCompatibility {
    /// 缓存准备（解包）资格。
    static func cachePreparationStatus(
        productVersion: String?
    ) -> PrewarmCompatibilityStatus {
        switch parsedMajor(productVersion) {
        case .version(let major, _):
            if supportedCachePreparationMajorVersions.contains(major) {
                return .supported
            }
            if major >= 28 {
                return .unsupported(
                    reason: "macOS \(major) 预热通道待真机验证，本次使用官方 cfgutil")
            }
            return .unsupported(reason: "未验证的 macOS 主版本，本次使用官方 cfgutil")
        case .unknown(let reason):
            return .unknown(reason: reason)
        }
    }

    /// 目录恢复资格（R11.31.7 P0-B 契约入口）。
    static func directoryRestoreStatus(
        productVersion: String?
    ) -> PrewarmCompatibilityStatus {
        switch parsedMajor(productVersion) {
        case .version(let major, _):
            if supportedDirectoryRestoreMajorVersions.contains(major) {
                return .supported
            }
            if [12, 13, 14].contains(major) {
                return .requiresStructureValidation(
                    reason: "macOS \(major) 需通过预热包结构校验后才可目录恢复，否则使用官方 cfgutil")
            }
            return cachePreparationStatus(productVersion: productVersion)
        case .unknown(let reason):
            return .unknown(reason: reason)
        }
    }

    /// 兼容转发入口：既有调用点（`DeepRestoreSession` / `DeepRestoreSheet` /
    /// `PrewarmBundleManager`）默认按目录恢复资格判定，零编译中断。
    static func status(productVersion: String?) -> PrewarmCompatibilityStatus {
        directoryRestoreStatus(productVersion: productVersion)
    }

    static func supports(productVersion: String?) -> Bool {
        directoryRestoreStatus(productVersion: productVersion) == .supported
    }

    /// 显式列出当前被直接允许目录恢复的主版本（供 UI/测试断言，不参与模糊匹配）。
    static let supportedDirectoryRestoreMajorVersions: [Int] = [15, 26, 27]
    static let supportedCachePreparationMajorVersions: [Int] = [12, 13, 14, 15, 26, 27]

    private enum ParsedVersion {
        case version(major: Int, raw: String)
        case unknown(reason: String)
    }

    private static func parsedMajor(_ productVersion: String?) -> ParsedVersion {
        guard let raw = productVersion?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return .unknown(reason: "固件版本未知，暂不启用预热")
        }
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              let major = Int(parts[0]) else {
            return .unknown(reason: "固件版本格式无法识别，暂不启用预热")
        }
        return .version(major: major, raw: raw)
    }

    /// IPSW names look like `UniversalMac_27.2.1_26B131_Restore.ipsw`.
    static func productVersion(fromIPSWFileName name: String) -> String? {
        let parts = name.split(separator: "_")
        guard parts.count >= 2, parts[0] == "UniversalMac" else { return nil }
        return String(parts[1])
    }
}
