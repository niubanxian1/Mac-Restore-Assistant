import Foundation

/// R11.31.7：非 Mac 固件的家族（只用于展示，不参与任何设备动作）。
enum NonMacFirmwareFamily: String, Equatable, Sendable {
    case iOS
    case iPadOS
    case otherApple

    var displayName: String {
        switch self {
        case .iOS: return "iOS"
        case .iPadOS: return "iPadOS"
        case .otherApple: return "其他 Apple 设备"
        }
    }
}

/// R11.31.7：固件平台分类。
///
/// 只读投影：由 `IPSWMetadata`（`productTypes` / `identities[].chipID`）与文件名提示
/// 共同判定，**不**触发任何设备动作，也不读取 IPSW 正文。固件库标题与恢复页必须
/// 共用这一份分类，避免两处标签漂移。
enum FirmwarePlatform: Equatable, Sendable {
    case appleSiliconMac
    case t2IntelMac
    case nonMacIOS(family: NonMacFirmwareFamily)
    case unknownPlatform

    /// 供 UI 直接展示的中文标签。
    var title: String {
        switch self {
        case .appleSiliconMac:
            return "Mac 固件（Apple Silicon）"
        case .t2IntelMac:
            return "Mac 固件（T2 Intel）"
        case .nonMacIOS(let family):
            return "非 Mac 固件（\(family.displayName)）"
        case .unknownPlatform:
            return "平台未知"
        }
    }

    /// 是否为可走预热/目录恢复的 Mac 固件类别（T2 永远走官方 cfgutil）。
    var isAppleSiliconMac: Bool {
        if case .appleSiliconMac = self { return true }
        return false
    }

    var isNonMac: Bool {
        if case .nonMacIOS = self { return true }
        return false
    }
}

/// 统一的平台分类器（R11.31.7，关闭两处标签漂移）。
enum FirmwarePlatformClassifier {
    /// T2 芯片 ID。
    static let t2ChipID = 0x8012
    /// Apple Silicon 芯片 ID 区间（T60xx / T61xx 系列，来自 IPSW BuildIdentity）。
    static let appleSiliconChipRange = 0x6000...0x6FFF
    /// R11.31.20b（P2-1）：DFU/恢复模式实际上报的 Apple Silicon CPID 区间
    /// （仓内 `mac-device-catalog.json`：M1 0x8103 / M2 0x8112 / M3 0x8122 /
    /// M4 0x8132）。旧判定只覆盖 0x6000…0x6FFF，导致 base M1–M4 目标被当成
    /// 平台未知而绕过平台硬过滤。T2 的 0x8012 不在此区间。
    static let appleSiliconCPIDRange = 0x8100...0x81FF

    /// 已知 Apple Silicon Mac 产品型号前缀（兜底，仅在缺少 chipID 时使用）。
    static let appleSiliconModelPrefixes: [String] = [
        "Mac13,", "Mac14,", "Mac15,", "Mac16,", "Mac17,", "Mac18,",
        "MacBookPro18,", "MacBookAir10,", "Macmini9,", "iMac21,", "MacPro8,",
    ]

    /// 已知 T2 Intel Mac 产品型号前缀（兜底，仅在缺少 chipID 时使用）。
    static let t2IntelModelPrefixes: [String] = [
        "MacBookPro15,", "MacBookPro16,", "MacBookAir8,", "MacBookAir9,",
        "iMac19,", "iMac20,", "Macmini8,", "MacPro7,", "MacBook10,",
        "MacBook9,", "MacBook8,",
    ]

    /// 主入口：`metadata` 可为 nil（仅文件名提示时按文件名判非 Mac 家族）。
    static func classify(
        metadata: IPSWMetadata?,
        fileName: String
    ) -> FirmwarePlatform {
        if let metadata {
            let productTypes = metadata.productTypes
            if let nonMac = nonMacPlatform(fromProductTypes: productTypes) {
                return nonMac
            }
            let chips = metadata.identities.compactMap { $0.chipID }
            if let platform = macPlatform(fromProductTypes: productTypes, chipIDs: chips) {
                return platform
            }
        }
        return platformFromFileName(fileName)
    }

    /// 便捷重载：直接喂固件库条目元数据与 URL。
    static func classify(
        metadata: IPSWMetadata?,
        url: URL
    ) -> FirmwarePlatform {
        classify(metadata: metadata, fileName: url.lastPathComponent)
    }

    static func nonMacPlatform(
        fromProductTypes productTypes: [String]
    ) -> FirmwarePlatform? {
        for type in productTypes {
            if type.hasPrefix("iPhone") || type.hasPrefix("iPod") {
                return .nonMacIOS(family: .iOS)
            }
            if type.hasPrefix("iPad") {
                return .nonMacIOS(family: .iPadOS)
            }
            if type.hasPrefix("Watch") || type.hasPrefix("AppleTV")
                || type.hasPrefix("Audio") {
                return .nonMacIOS(family: .otherApple)
            }
        }
        return nil
    }

    static func macPlatform(
        fromProductTypes productTypes: [String],
        chipIDs: [Int]
    ) -> FirmwarePlatform? {
        let macTypes = productTypes.filter { isMacProductType($0) }
        // R11.31.20（B1）：iBridge 是 T2 设备自身的产品型号前缀，不属于 Mac
        // 型号前缀；单独识别，不改变 `isMacProductType` 语义。
        let hasBridgePrefix = productTypes.contains { $0.hasPrefix("iBridge") }
        guard !macTypes.isEmpty || !chipIDs.isEmpty || hasBridgePrefix else {
            return nil
        }

        if chipIDs.contains(where: {
            appleSiliconChipRange.contains($0)
                || appleSiliconCPIDRange.contains($0)
        }) {
            return .appleSiliconMac
        }
        if chipIDs.contains(t2ChipID) {
            return .t2IntelMac
        }
        if hasBridgePrefix {
            return .t2IntelMac
        }
        if !chipIDs.isEmpty {
            // 有芯片信息但既不是 T60xx 也不是 T2：不猜，标未知。
            return .unknownPlatform
        }
        if macTypes.contains(where: { type in
            appleSiliconModelPrefixes.contains(where: { type.hasPrefix($0) })
        }) {
            return .appleSiliconMac
        }
        if macTypes.contains(where: { type in
            t2IntelModelPrefixes.contains(where: { type.hasPrefix($0) })
        }) {
            return .t2IntelMac
        }
        // 是 Mac 型号但资料不足以判定 ASI / T2。
        return .unknownPlatform
    }

    static func platformFromFileName(_ fileName: String) -> FirmwarePlatform {
        let stem = fileName.split(separator: "_").first.map(String.init)
            ?? fileName
        if stem.hasPrefix("iPhone") || stem.hasPrefix("iPod") {
            return .nonMacIOS(family: .iOS)
        }
        if stem.hasPrefix("iPad") {
            return .nonMacIOS(family: .iPadOS)
        }
        if stem.hasPrefix("Watch") || stem.hasPrefix("AppleTV") {
            return .nonMacIOS(family: .otherApple)
        }
        // R11.31.20（B1）：iBridge 文件名是 T2 固件的直接证据。
        if stem.hasPrefix("iBridge") {
            return .t2IntelMac
        }
        // UniversalMac 文件名只能证明是 Mac，无法区分 ASI/T2 → 平台未知。
        return .unknownPlatform
    }

    static func isMacProductType(_ type: String) -> Bool {
        type.hasPrefix("Mac") || type.hasPrefix("iMac")
    }
}
