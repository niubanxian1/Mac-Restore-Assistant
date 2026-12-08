import Foundation

struct PortIdentitySummary: Equatable {
    let modelAndANumber: String
    let ecid: String
    let cpidBDID: String
    let mode: String

    static func make(
        modelIdentifier: String?, chipID: Int?, boardID: Int?,
        ecid: String?, mode: String
    ) -> PortIdentitySummary {
        let aNumber = RepairCodeCatalog.aNumber(cpid: chipID, bdid: boardID)
        return PortIdentitySummary(
            modelAndANumber: PortCardFormatter.modelAndANumber(
                model: modelIdentifier, aNumber: aNumber),
            ecid: ecid ?? "未获取",
            cpidBDID: "\(chipID.map { String(format: "0x%04X", $0) } ?? "—")/\(boardID.map { String(format: "0x%04X", $0) } ?? "—")",
            mode: mode)
    }
}

enum PortDeviceOverviewLogic {
    static func matchedFirmware(
        entries: [FirmwareLibraryEntry], modelIdentifier: String?
    ) -> [FirmwareLibraryEntry] {
        guard let modelIdentifier, !modelIdentifier.isEmpty else { return [] }
        return entries.filter { entry in
            entry.metadata?.productTypes.contains(modelIdentifier) == true
        }
    }

    static func recentHistory(
        records: [RestoreHistoryRecord], ecid: String?, limit: Int = 5
    ) -> [RestoreHistoryRecord] {
        guard let ecid, !ecid.isEmpty else { return [] }
        return Array(records
            .filter {
                $0.deviceECID?.caseInsensitiveCompare(ecid) == .orderedSame
            }
            .sorted {
                $0.lifecycle.userConfirmed.wallTime
                    > $1.lifecycle.userConfirmed.wallTime
            }
            .prefix(limit))
    }
}
