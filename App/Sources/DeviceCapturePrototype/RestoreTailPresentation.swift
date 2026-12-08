import Foundation

/// R11.11.1: presentation-only tail window. The production model keeps a larger
/// bounded tail; UI/result display exposes exactly the last 200 lines.
enum RestoreTailPresentation {
    static let displayLimit = 200
    static func displayed(_ lines: [String]) -> [String] {
        Array(lines.suffix(displayLimit))
    }
}
