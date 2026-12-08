import SwiftUI

/// R11.7: dedicated Settings page for sound reminders.
struct SoundReminderSettingsView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(L10n.t("声音提醒"))
                    .font(.system(size: 22, weight: .semibold))
                Text(L10n.t("三种事件独立设置音色与音量；音量范围 0–100%。"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                R11SoundSettingsView()
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
