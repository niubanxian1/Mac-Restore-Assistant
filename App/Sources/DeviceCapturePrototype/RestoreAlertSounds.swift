import AppKit
import Combine
import Foundation

// MARK: - R11 Restore 提示音
//
// 三类事件：DFU 到达（去抖）、Restore 成功、错误/叶子步骤卡顿（每个会话最多一次）。
// 每个事件都有独立开关、音量与系统声音；总静音优先；设置页可预览。
// 提示音只是 UI 反馈：不参与成功判定，也不读取或改变设备状态。

enum RestoreAlertEvent: String, Codable, CaseIterable, Hashable, Sendable {
    case dfuArrival
    case success
    case failure

    var title: String {
        switch self {
        case .dfuArrival: return "DFU 到达"
        case .success: return "Restore 成功"
        case .failure: return "错误或步骤卡顿"
        }
    }

    var detail: String {
        switch self {
        case .dfuArrival:
            return "同一端口短时间重复进入 DFU 时只响一次（去抖）。"
        case .success:
            return "只在权威成功终态出现时响一次。"
        case .failure:
            return "错误或叶子步骤卡顿时提示，每个会话最多一次。"
        }
    }

    var defaultSoundName: String {
        switch self {
        case .dfuArrival: return "Glass"
        case .success: return "Hero"
        case .failure: return "Basso"
        }
    }

    var defaultVolume: Double {
        switch self {
        case .dfuArrival: return 0.55
        case .success: return 0.7
        case .failure: return 0.75
        }
    }

    var storageKey: String { "event.\(rawValue)" }
    var accessibilityIdentifier: String { "r11-alert-\(rawValue)" }
}

// MARK: - 设置

struct RestoreAlertSoundSetting: Codable, Equatable, Sendable {
    var isEnabled: Bool
    var volume: Double
    var soundName: String

    init(
        isEnabled: Bool = true,
        volume: Double,
        soundName: String
    ) {
        self.isEnabled = isEnabled
        self.volume = Self.clampVolume(volume)
        self.soundName = soundName
    }

    /// 0...1；非有限值按静音处理，绝不写入 NaN/∞。
    static func clampVolume(_ volume: Double) -> Double {
        guard volume.isFinite else { return 0 }
        // R11.14.3: NSSound.volume is 0...1; old >1 persisted values clamp here.
        return min(1, max(0, volume))
    }

    var clampedVolume: Double { Self.clampVolume(volume) }

    var effectiveSoundName: String {
        let trimmed = soundName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Glass" : trimmed
    }

    mutating func clampVolumeInPlace() {
        volume = Self.clampVolume(volume)
    }
}

struct RestoreAlertSoundSettings: Codable, Equatable, Sendable {
    static let schemaVersion = 1

    var isMuted: Bool
    var dfuArrival: RestoreAlertSoundSetting
    var success: RestoreAlertSoundSetting
    var failure: RestoreAlertSoundSetting

    init(
        isMuted: Bool = false,
        dfuArrival: RestoreAlertSoundSetting = RestoreAlertSoundSetting(
            volume: RestoreAlertEvent.dfuArrival.defaultVolume,
            soundName: RestoreAlertEvent.dfuArrival.defaultSoundName),
        success: RestoreAlertSoundSetting = RestoreAlertSoundSetting(
            volume: RestoreAlertEvent.success.defaultVolume,
            soundName: RestoreAlertEvent.success.defaultSoundName),
        failure: RestoreAlertSoundSetting = RestoreAlertSoundSetting(
            volume: RestoreAlertEvent.failure.defaultVolume,
            soundName: RestoreAlertEvent.failure.defaultSoundName)
    ) {
        self.isMuted = isMuted
        self.dfuArrival = dfuArrival
        self.success = success
        self.failure = failure
        clampVolumes()
    }

    static let `default` = RestoreAlertSoundSettings()

    subscript(event: RestoreAlertEvent) -> RestoreAlertSoundSetting {
        get {
            switch event {
            case .dfuArrival: return dfuArrival
            case .success: return success
            case .failure: return failure
            }
        }
        set {
            switch event {
            case .dfuArrival: dfuArrival = newValue
            case .success: success = newValue
            case .failure: failure = newValue
            }
            clampVolumes()
        }
    }

    mutating func clampVolumes() {
        dfuArrival.clampVolumeInPlace()
        success.clampVolumeInPlace()
        failure.clampVolumeInPlace()
    }

    var anyEventEnabled: Bool {
        RestoreAlertEvent.allCases.contains { self[$0].isEnabled }
    }

    var isEffectivelyAudible: Bool {
        !isMuted && anyEventEnabled
    }

    func sanitized() -> RestoreAlertSoundSettings {
        var copy = self
        copy.clampVolumes()
        return copy
    }
}

// MARK: - 纯决策策略

enum RestoreAlertSuppressionReason: String, Equatable, Sendable {
    case totalMute
    case eventDisabled
    case debounced
    case alreadyPlayedThisSession

    var text: String {
        switch self {
        case .totalMute: return "总静音"
        case .eventDisabled: return "该事件提示音已关闭"
        case .debounced: return "去抖窗口内重复触发"
        case .alreadyPlayedThisSession: return "本次会话已提示过"
        }
    }
}

enum RestoreAlertSoundDecision: Equatable, Sendable {
    case play(event: RestoreAlertEvent, soundName: String, volume: Double)
    case suppressed(event: RestoreAlertEvent, reason: RestoreAlertSuppressionReason)

    var isPlay: Bool {
        if case .play = self { return true }
        return false
    }

    var event: RestoreAlertEvent {
        switch self {
        case .play(let event, _, _), .suppressed(let event, _): return event
        }
    }

    var playedVolume: Double? {
        if case .play(_, _, let volume) = self { return volume }
        return nil
    }

    var playedSoundName: String? {
        if case .play(_, let name, _) = self { return name }
        return nil
    }
}

/// 无 UI、无 NSSound 的纯策略：音量 clamp、总静音、去抖、每会话一次。
struct RestoreAlertSoundPolicy: Equatable, Sendable {
    static let dfuArrivalDebounceSeconds: TimeInterval = 3.0
    static let terminalDebounceSeconds: TimeInterval = 1.5
    /// 错误/叶子卡顿共享「每会话一次」。
    static let oncePerSessionEvents: Set<RestoreAlertEvent> = [.failure]

    var settings: RestoreAlertSoundSettings
    private var lastPlayedAt: [RestoreAlertEvent: Date] = [:]
    private var playedThisSession: Set<RestoreAlertEvent> = []

    init(settings: RestoreAlertSoundSettings = .default) {
        self.settings = settings.sanitized()
    }

    static func debounceInterval(for event: RestoreAlertEvent) -> TimeInterval {
        event == .dfuArrival
            ? dfuArrivalDebounceSeconds
            : terminalDebounceSeconds
    }

    /// Restore 会话开始时调用：清除「每会话一次」与去抖状态。
    mutating func beginSession() {
        playedThisSession.removeAll()
        lastPlayedAt.removeAll()
    }

    mutating func decide(
        event: RestoreAlertEvent,
        now: Date
    ) -> RestoreAlertSoundDecision {
        if settings.isMuted {
            return .suppressed(event: event, reason: .totalMute)
        }
        let setting = settings[event]
        guard setting.isEnabled else {
            return .suppressed(event: event, reason: .eventDisabled)
        }
        if Self.oncePerSessionEvents.contains(event),
           playedThisSession.contains(event) {
            return .suppressed(
                event: event,
                reason: .alreadyPlayedThisSession)
        }
        if let last = lastPlayedAt[event] {
            let elapsed = now.timeIntervalSince(last)
            if elapsed >= 0,
               elapsed < Self.debounceInterval(for: event) {
                return .suppressed(event: event, reason: .debounced)
            }
        }
        lastPlayedAt[event] = now
        if Self.oncePerSessionEvents.contains(event) {
            playedThisSession.insert(event)
        }
        return .play(
            event: event,
            soundName: setting.effectiveSoundName,
            volume: setting.clampedVolume)
    }

    /// 设置页预览：绕过总静音/开关/去抖/每会话一次，但复用当前音量与声音。
    func preview(event: RestoreAlertEvent) -> RestoreAlertSoundDecision {
        let setting = settings[event]
        return .play(
            event: event,
            soundName: setting.effectiveSoundName,
            volume: setting.clampedVolume)
    }

    var hasPlayedThisSession: Bool { !playedThisSession.isEmpty }
}

// MARK: - 播放与持久化

/// 主 App 里的提示音控制器。`settings` 变化会立即写回 UserDefaults。
@MainActor
final class RestoreAlertSounds: ObservableObject {
    static let settingsDefaultsKey = "ui.restoreAlertSounds.v1"
    static let shared = RestoreAlertSounds()

    struct PlaybackEnvironment: @unchecked Sendable {
        /// 返回是否成功播放；测试注入记录器即可，不真正发声。
        var playSound: (String, Double) -> Bool

        static func production() -> PlaybackEnvironment {
            PlaybackEnvironment { name, volume in
                guard let sound = Self.loadSystemSound(named: name) else {
                    return false
                }
                // NSSound accepts 0...1; >100% is UI gain only and is limited.
                sound.volume = Float(min(1, RestoreAlertSoundSetting.clampVolume(volume)))
                return sound.play()
            }
        }

        static func loadSystemSound(named name: String) -> NSSound? {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let url = URL(
                fileURLWithPath: "/System/Library/Sounds/\(trimmed).aiff")
            if FileManager.default.fileExists(atPath: url.path) {
                return NSSound(contentsOf: url, byReference: true)
            }
            return NSSound(named: NSSound.Name(trimmed))
        }
    }

    @Published private(set) var settings: RestoreAlertSoundSettings
    @Published private(set) var lastDecision: RestoreAlertSoundDecision?

    private var policy: RestoreAlertSoundPolicy
    private let defaults: UserDefaults
    private let environment: PlaybackEnvironment

    init(
        defaults: UserDefaults = .standard,
        environment: PlaybackEnvironment = .production()
    ) {
        self.defaults = defaults
        self.environment = environment
        let loaded = Self.loadSettings(from: defaults)
        self.settings = loaded
        self.policy = RestoreAlertSoundPolicy(settings: loaded)
    }

    var isMuted: Bool { settings.isMuted }

    func beginSession() {
        policy.beginSession()
    }

    /// 事件入口：去抖/每会话一次/静音全部在这里裁决，命中 `.play` 才真正发声。
    @discardableResult
    func play(
        _ event: RestoreAlertEvent,
        now: Date = Date()
    ) -> RestoreAlertSoundDecision {
        policy.settings = settings
        let decision = policy.decide(event: event, now: now)
        lastDecision = decision
        if case .play(_, let soundName, let volume) = decision {
            _ = environment.playSound(soundName, volume)
        }
        return decision
    }

    /// 设置页预览：不受静音/开关限制，方便用户试听音量与声音。
    @discardableResult
    func preview(_ event: RestoreAlertEvent) -> RestoreAlertSoundDecision {
        policy.settings = settings
        let decision = policy.preview(event: event)
        lastDecision = decision
        if case .play(_, let soundName, let volume) = decision {
            _ = environment.playSound(soundName, volume)
        }
        return decision
    }

    func setMuted(_ muted: Bool) {
        settings.isMuted = muted
        commit()
    }

    func setEnabled(_ enabled: Bool, for event: RestoreAlertEvent) {
        settings[event].isEnabled = enabled
        commit()
    }

    func setVolume(_ volume: Double, for event: RestoreAlertEvent) {
        settings[event].volume = RestoreAlertSoundSetting.clampVolume(volume)
        commit()
    }

    func setSoundName(_ name: String, for event: RestoreAlertEvent) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        settings[event].soundName = trimmed.isEmpty
            ? event.defaultSoundName
            : trimmed
        commit()
    }

    func resetToDefaults() {
        settings = .default
        commit()
    }

    /// 系统声音候选（用于设置页下拉）。
    static func systemSoundNames() -> [String] {
        let directory = "/System/Library/Sounds"
        let fallback = [
            "Basso", "Blow", "Bottle", "Frog", "Funk", "Glass",
            "Hero", "Morse", "Ping", "Pop", "Purr", "Sosumi",
            "Submarine", "Tink",
        ]
        guard let names = try? FileManager.default.contentsOfDirectory(
            atPath: directory) else {
            return fallback
        }
        let system = names
            .filter { $0.lowercased().hasSuffix(".aiff") }
            .map { String($0.dropLast(5)) }
            .sorted()
        return system.isEmpty ? fallback : system
    }

    static func isSystemSoundAvailable(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return FileManager.default.fileExists(
            atPath: "/System/Library/Sounds/\(trimmed).aiff")
    }

    private func commit() {
        settings = settings.sanitized()
        policy.settings = settings
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: Self.settingsDefaultsKey)
    }

    static func loadSettings(
        from defaults: UserDefaults
    ) -> RestoreAlertSoundSettings {
        guard let data = defaults.data(forKey: settingsDefaultsKey),
              let decoded = try? JSONDecoder().decode(
                RestoreAlertSoundSettings.self,
                from: data) else {
            return .default
        }
        return decoded.sanitized()
    }
}
