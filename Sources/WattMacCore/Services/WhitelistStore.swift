import Foundation

/// Persists the user's "Always Keep" (pinned/whitelisted) app identifiers.
public struct WhitelistStore: Sendable {
    private let storageKey: String
    private let suiteName: String?

    public init(storageKey: String = "wattmac.pinned.ids.v1", suiteName: String? = nil) {
        self.storageKey = storageKey
        self.suiteName = suiteName
    }

    private var defaults: UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }

    public func load() -> Set<String> {
        let array = defaults.stringArray(forKey: storageKey) ?? []
        return Set(array)
    }

    public func save(_ ids: Set<String>) {
        defaults.set(Array(ids).sorted(), forKey: storageKey)
    }

    @discardableResult
    public func toggle(_ id: String) -> Set<String> {
        var current = load()
        if current.contains(id) {
            current.remove(id)
        } else {
            current.insert(id)
        }
        save(current)
        return current
    }
}
