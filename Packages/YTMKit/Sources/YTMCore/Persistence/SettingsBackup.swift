import Foundation

/// In an envelope naming Lily, as `Settings` reads any JSON object
public enum SettingsBackup {
    private static let app = "Lily"
    private static let version = 1

    private struct Envelope<Extra: Codable>: Encodable, DecodableWithConfiguration {
        let app: String
        let version: Int
        /// Nil when it names no setting this version reads
        let settings: Settings?
        /// Whatever else was ticked, nil in older files
        let extra: Extra?

        private enum CodingKeys: String, CodingKey {
            case app, version, settings
            case extra = "data"
        }

        init(settings: Settings, extra: Extra?) {
            (app, version, self.settings, self.extra) = (SettingsBackup.app, SettingsBackup.version, settings, extra)
        }

        init(from decoder: any Decoder, configuration base: Settings) throws {
            let file = try decoder.container(keyedBy: CodingKeys.self)
            app = try file.decode(String.self, forKey: .app)
            version = try file.decode(Int.self, forKey: .version)
            let backup = try file.superDecoder(forKey: .settings)
            settings = try Settings.namesAny(backup) ? Settings(from: backup, over: base) : nil
            // Extra that won't read fails the whole file, so nothing is half restored
            extra = try file.decodeIfPresent(Extra.self, forKey: .extra)
        }
    }

    /// With `extra` alongside the settings, call it off the main actor
    public static func data<Extra: Codable>(of settings: Settings, with extra: Extra?) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Restored onto the defaults, so what `restoring` keeps stays out
        return try encoder.encode(Envelope(settings: Settings().restoring(settings), extra: extra))
    }

    /// Read over `current`, so a setting the backup lacks or cannot read keeps its value, throws for any other file,
    /// with the extra `data(of:with:)` put in, nil for a file without any, call it off the main actor
    public static func read<Extra: Codable>(_ data: Data, over current: Settings, with _: Extra.Type) throws -> (settings: Settings, extra: Extra?) {
        var base = current
        // Pins and folders come only with the account the backup names
        (base.account, base.pinned, base.folders, base.pinsAccount, base.parkedPins) = (nil, [], [], nil, [])
        guard let envelope = try? JSONDecoder().decode(Envelope<Extra>.self, from: data, configuration: base), envelope.app == app,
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
        return (settings, envelope.extra)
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
        // Consent given on this phone, so a backup can't turn Lossless on
        restored.lossless = lossless
        restored.shuffle = shuffle
        restored.repeatMode = repeatMode
        // Keyed by this phone's devices
        restored.headphoneProfiles = headphoneProfiles
        // A backup carries only the active account's, leaving the others' on the phone
        restored.parkedPins = parkedPins
        // Each on its own, so an older backup without folders keeps the phone's
        let owner = pinsAccount ?? backup.pinsAccount
        let (takesPins, takesFolders) = (!backup.pins(for: owner).isEmpty, !backup.folders(for: owner).isEmpty)
        if !takesPins { restored.pinned = pinned }
        if !takesFolders { restored.folders = folders }
        if !takesPins, !takesFolders { restored.pinsAccount = pinsAccount }
        return restored
    }
}
