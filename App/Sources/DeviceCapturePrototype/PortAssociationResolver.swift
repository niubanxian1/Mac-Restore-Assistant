import Foundation

/// Resolves a read-only USB location to exactly one live AppleHPM port.
/// Matching uses the calibrated location and RID; it never falls back to list
/// order or the currently selected port.
///
/// R11.32A A2-1 责任边界（合同要求）：
/// - 本类型**只负责观察归属**：把「只读观察到的 USB location」映射到唯一一个
///   运行期主机端口，供设备卡/历史记录/日志归因使用；
/// - 它**绝不**决定端口是否启用、是否可作控制目标、是否允许发送任何指令；
///   这些门禁统一在控制入口（`DeviceControlModel` 的 `isMapped` /
///   `isPortEnabled` / `isCompleteUniqueTarget` / `selectPort` 等）执行；
/// - 因此合成默认行（`PortBindingOrigin.syntheticDefault`）在这里仍可用于
///   观察归因（否则升级用户的旧设备卡会突然失去归属），但控制入口必须把
///   它们全部排除——「观察归属成功」绝不等于「获得控制资格」；
/// - 已禁用口也不在这里被过滤：设备卡 / 未归属提示需要用归属结果解释「设备出现在已停用
///   端口」，控制入口会独立拒绝该口。
enum PortAssociationResolver {
    static func resolve(locationID: String,
                        calibratedPorts: [PortCalibrationEntry],
                        livePorts: [LiveHostPort]) -> String? {
        let normalized = normalize(locationID)
        guard !normalized.isEmpty else { return nil }
        let locations = calibratedPorts.filter { normalize($0.location) == normalized }
        guard !locations.isEmpty else { return nil }
        var candidates: [LiveHostPort] = []
        for entry in locations {
            guard let rid = Int(entry.rid) else { continue }
            let matches = livePorts.filter { live in
                live.rid == rid
                    && (entry.controller == nil || entry.controller == live.controller)
                    && (entry.portNumber == nil || entry.portNumber == live.portNumber)
            }
            candidates.append(contentsOf: matches)
        }
        let unique = Dictionary(grouping: candidates, by: \.id).compactMap { $0.value.first }
        return unique.count == 1 ? unique[0].id : nil
    }

    private static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "0X", with: "")
            .uppercased()
    }
}
