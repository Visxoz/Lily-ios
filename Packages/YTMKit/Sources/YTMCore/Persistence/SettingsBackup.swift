import Foundation

/// In an envelope naming Lily, as `Settings` reads any JSON object
public enum SettingsBackup {
    private static let app = "Lily"
    private static let version = 1

    private struct Envelope: Codable {
        let app: String
        let version: Int
        let settings: Settings
    }

    /// Call it off the main actor
    public static func data(of settings: Settings) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Restored onto the defaults, so what `restoring` keeps stays out
        return try encoder.encode(Envelope(app: app, version: version, settings: Settings().restoring(settings)))
    }

    /// Throws for any other file, call it off the main actor
    public static func settings(from data: Data) throws -> Settings {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data), envelope.app == app, envelope.version > 0 else {
            throw YTMError(.parse, String(localized: "This file isn't a Lily settings backup."))
        }
        guard envelope.version <= version else {
            throw YTMError(.parse, String(localized: "This backup is from a newer version of Lily."))
        }
        return envelope.settings
    }
}

extension Settings {
    /// Keeps this phone's session and player state, and its pins unless the backup has some for their owner
    /// or any owner when unowned, so pins never reach another account
    public func restoring(_ backup: Settings) -> Settings {
        var restored = backup
        restored.account = account
        restored.premiumAccount = premiumAccount
        restored.noPremium = noPremium
        restored.muted = muted
        restored.shuffle = shuffle
        restored.repeatMode = repeatMode
        // Keyed by this phone's devices
        restored.headphoneProfiles = headphoneProfiles
        if backup.pins(for: pinsAccount ?? backup.pinsAccount).isEmpty {
            restored.pinned = pinned
            restored.pinsAccount = pinsAccount
        }
        return restored
    }
}
