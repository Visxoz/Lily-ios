import Foundation

/// Settings as a file to keep or carry to another phone, in an envelope naming Lily so no other JSON is taken for one,
/// as `Settings` reads any object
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

    /// Read whole, throwing for any other file, so call it off the main actor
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
    /// `backup` in place of these, keeping this phone's session and player state so the song playing isn't upset, and
    /// its pins unless the backup's belong to the account owning this phone's, or to any when none does, so pins never
    /// reach another account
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
