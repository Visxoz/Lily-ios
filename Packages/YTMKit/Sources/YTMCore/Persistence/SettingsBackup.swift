import Foundation

/// In an envelope naming Lily, as `Settings` reads any JSON object
public enum SettingsBackup {
    private static let app = "Lily"
    private static let version = 1

    private struct Envelope: Encodable, DecodableWithConfiguration {
        let app: String
        let version: Int
        /// Nil when it names no setting this version reads
        let settings: Settings?

        init(settings: Settings) {
            (app, version, self.settings) = (SettingsBackup.app, SettingsBackup.version, settings)
        }

        init(from decoder: any Decoder, configuration base: Settings) throws {
            let file = try decoder.container(keyedBy: CodingKeys.self)
            app = try file.decode(String.self, forKey: .app)
            version = try file.decode(Int.self, forKey: .version)
            let backup = try file.superDecoder(forKey: .settings)
            settings = try Settings.namesAny(backup) ? Settings(from: backup, over: base) : nil
        }
    }

    /// Call it off the main actor
    public static func data(of settings: Settings) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Restored onto the defaults, so what `restoring` keeps stays out
        return try encoder.encode(Envelope(settings: Settings().restoring(settings)))
    }

    /// Read over `current`, so a setting the backup lacks or cannot read keeps its value, throws for any other
    /// file, call it off the main actor
    public static func settings(from data: Data, over current: Settings) throws -> Settings {
        var base = current
        // Pins and folders come only with the account the backup names
        (base.account, base.pinned, base.folders, base.pinsAccount) = (nil, [], [], nil)
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data, configuration: base), envelope.app == app,
              envelope.version > 0
        else {
            throw YTMError(.parse, String(localized: "This file isn't a Lily settings backup."))
        }
        guard envelope.version <= version else {
            throw YTMError(.parse, String(localized: "This backup is from a newer version of Lily."))
        }
        guard let settings = envelope.settings else {
            throw YTMError(.parse, String(localized: "This backup has no settings this version of Lily can use."))
        }
        return settings
    }
}

extension Settings {
    /// Keeps this phone's session and player state, and its pins and folders each unless the backup has some for
    /// their owner or any owner when unowned, so neither reaches another account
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
        // Each on its own, so an older backup without folders keeps the phone's
        let owner = pinsAccount ?? backup.pinsAccount
        let (takesPins, takesFolders) = (!backup.pins(for: owner).isEmpty, !backup.folders(for: owner).isEmpty)
        if !takesPins { restored.pinned = pinned }
        if !takesFolders { restored.folders = folders }
        if !takesPins, !takesFolders { restored.pinsAccount = pinsAccount }
        return restored
    }
}
