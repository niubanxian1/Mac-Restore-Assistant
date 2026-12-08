import SwiftUI

/// R11 diagnostic knowledge card: additive, read-only match preview. It never
/// changes restore qualification; it only exposes rule hits/recommendations.
struct R11DiagnosticKnowledgeCard: View {
    let model: DeepRestoreSessionModel
    @State private var engine = DiagnosticRuleEngine.defaultEngine()

    private var matches: [DiagnosticMatchResult] {
        let line = model.detailText.isEmpty ? model.lastCallbackStatus : model.detailText
        guard !line.isEmpty else { return [] }
        return engine.match(line: line, lineNumber: 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(L10n.t("主板排查规则"))
                    .font(.system(size: 10, weight: .semibold))
                Spacer()
                Text("\(engine.allRules.count) " + L10n.t("条规则"))
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
            if let first = matches.first {
                Text(first.module + " · " + first.anchor)
                    .font(.system(size: 9.5, design: .monospaced))
                    .lineLimit(2)
                ForEach(first.recommendations.prefix(3)) { item in
                    Text("\(item.order + 1). [\(item.category)] \(item.text)")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(L10n.t("暂无命中规则；完整诊断结束后可查看排查建议。"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
            }
            if let issue = engine.loadIssues.first {
                Text(String(describing: issue))
                    .font(.system(size: 9))
                    .foregroundStyle(.orange)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("r11-diagnostic-knowledge-card")
    }
}
