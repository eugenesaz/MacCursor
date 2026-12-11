import AppKit
import MacCursorCore
import MacCursorRender

/// In-memory write-through cache over `UserDefaults`, avoiding CFPreferences locks and plist
/// lookups on 120 Hz render frames, click handlers and event-tap callbacks.
/// Owned and accessed exclusively through `@MainActor Settings`.
private final class CachedDefaultsStore: SettingsStore {
    private enum Missing { case sentinel }
    private let defaults: UserDefaults
    private var cache: [String: Any] = [:]

    init(_ defaults: UserDefaults) { self.defaults = defaults }

    func object(forKey key: String) -> Any? {
        if let cached = cache[key] {
            return cached is Missing ? nil : cached
        }
        let value = defaults.object(forKey: key)
        cache[key] = value ?? Missing.sentinel
        return value
    }

    func set(_ value: Any?, forKey key: String) {
        cache[key] = value ?? Missing.sentinel
        defaults.set(value, forKey: key)
    }
}

/// UserDefaults-backed preferences.
@MainActor
final class Settings {
    static let shared = Settings()
    private let d = UserDefaults.standard
    private let store: CachedDefaultsStore
    private var cachedMood: Mood

    private init() {
        let store = CachedDefaultsStore(UserDefaults.standard)
        self.store = store
        self.cachedMood =
            Mood(rawValue: UserDefaults.standard.string(forKey: "mood") ?? "") ?? .normal
        self.sound = SoundSettings(store: store)
        self.draw = DrawSettings(store: store)
        self.pointer = PointerSettings(store: store)
    }

    var mood: Mood {
        get { cachedMood }
        set {
            cachedMood = newValue
            d.set(newValue.rawValue, forKey: "mood")
        }
    }
    let sound: SoundSettings
    let draw: DrawSettings
    let pointer: PointerSettings

    func resolvedPalette() -> Palette {
        .of(pointer.paletteKind(systemIsDark: Self.systemIsDark()))
    }

    static func systemIsDark() -> Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
}

extension UserDefaults: SettingsStore {}
