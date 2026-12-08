import Foundation

enum DiskSpaceThreshold {
    static let lowWatermarkBytes: Int64 = 30 * 1_000_000_000

    static func isLow(availableBytes: Int64?) -> Bool {
        guard let availableBytes else { return false }
        return availableBytes < lowWatermarkBytes
    }
}
