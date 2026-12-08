import Foundation

enum PortCardFormatter {
    static func modelAndANumber(model: String?, aNumber: String?) -> String {
        [model ?? "", aNumber ?? ""]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    static func identityLine(
        ecid: String?, chipID: Int?, boardID: Int?
    ) -> String {
        let tail = ecid.map { "ECID …" + String($0.suffix(4)) }
        let cpid = chipID.map { String(format: "0x%04X", $0) } ?? "—"
        let bdid = boardID.map { String(format: "0x%04X", $0) } ?? "—"
        return [tail, "\(cpid)/\(bdid)"].compactMap { $0 }.joined(separator: " · ")
    }
}
