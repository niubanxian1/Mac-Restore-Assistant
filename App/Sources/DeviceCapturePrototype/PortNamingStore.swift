import Foundation

/// Persisted custom port names and startup default port key.
struct PortNamingStore {
    static let namesKey = "ui.portCustomNames"
    static let defaultPortKey = "ui.defaultHostPortKey"

    static func name(for key: String, defaults: UserDefaults = .standard) -> String? {
        let map = defaults.dictionary(forKey: namesKey) as? [String: String]
        let value = map?[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false) ? value : nil
    }

    static func setName(
        _ name: String?, for key: String, defaults: UserDefaults = .standard
    ) {
        var map = (defaults.dictionary(forKey: namesKey) as? [String: String]) ?? [:]
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty { map.removeValue(forKey: key) } else { map[key] = trimmed }
        defaults.set(map, forKey: namesKey)
    }

    static func startupDefaultKey(defaults: UserDefaults = .standard) -> String? {
        let value = defaults.string(forKey: defaultPortKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false) ? value : nil
    }

    static func setStartupDefaultKey(
        _ key: String?, defaults: UserDefaults = .standard
    ) {
        if let key, !key.isEmpty { defaults.set(key, forKey: defaultPortKey) }
        else { defaults.removeObject(forKey: defaultPortKey) }
    }
}
