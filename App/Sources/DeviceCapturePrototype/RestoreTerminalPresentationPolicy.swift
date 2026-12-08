import Foundation

/// R11.30（P0-4）：终态展示策略（纯值）。
///
/// - `success`（无报错、未取消、非 UNKNOWN）→ 自动回到「准备就绪」界面，
///   并在顶部保留一条紧凑绿色结果横幅；
/// - `failure` / `canceled` / `unknown`（以及任何非成功终态）→ 严禁自动跳转，
///   原地停留在终态日志界面，直到用户手动点击「返回准备」。
enum RestoreTerminalPresentationPolicy {
    enum Presentation: Equatable, Sendable {
        case autoReturnToPrepare
        case stayInTerminal
    }

    static func presentation(for outcome: RestoreOutcome?) -> Presentation {
        outcome == .success ? .autoReturnToPrepare : .stayInTerminal
    }

    static func autoReturnsToPrepare(_ outcome: RestoreOutcome?) -> Bool {
        presentation(for: outcome) == .autoReturnToPrepare
    }

    static func staysInTerminal(_ outcome: RestoreOutcome?) -> Bool {
        presentation(for: outcome) == .stayInTerminal
    }
}

/// R11.30（P2-1）：左栏物理端口列表容器高度（纯计算）。
///
/// 连机行 3 行 58pt、空载行 2 行 44pt，行间距 2pt；上限 190pt 以内完整
/// 展示，超出后才进入 ScrollView 滚动。不再硬编码 `count * 46`。
enum WorkbenchPortListMetrics {
    static let connectedRowHeight: CGFloat = 58
    static let idleRowHeight: CGFloat = 44
    static let rowSpacing: CGFloat = 2
    static let maximumHeight: CGFloat = 190

    static func contentHeight(
        rowHeights: [CGFloat],
        spacing: CGFloat = rowSpacing,
        cap: CGFloat = maximumHeight
    ) -> CGFloat {
        guard !rowHeights.isEmpty else { return 0 }
        let rows = rowHeights.reduce(0, +)
        let gaps = CGFloat(max(0, rowHeights.count - 1)) * spacing
        return min(cap, rows + gaps)
    }

    static func rowHeight(connected: Bool) -> CGFloat {
        connected ? connectedRowHeight : idleRowHeight
    }
}
