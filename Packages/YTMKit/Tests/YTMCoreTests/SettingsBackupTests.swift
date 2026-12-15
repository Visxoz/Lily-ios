import Foundation
import Testing
@testable import YTMCore

@Suite struct SettingsBackupTests {
    private let account = Account(name: "Kevin Parker", handle: "@tameimpala")
    private let other = Account(name: "Someone Else", handle: "@someone")

    private func roundTrip(_ settings: Settings) throws -> Settings {
        try SettingsBackup.settings(from: SettingsBackup.data(of: settings), over: Settings())
    }

    private func file(_ settings: String) -> Data {
        Data(#"{"app": "Lily", "version": 1, "settings": \#(settings)}"#.utf8)
    }

    @Test func carriesThePreferences() throws {
        var settings = Settings()
        settings.look = .dark
        settings.speed = 1.2
        settings.equaliserGains[0] = 6
        settings.blockedArtists = [ArtistRef(id: "UC1", name: "Currents")]
        settings.meteredQuality = .low
        settings.pauseAtZeroVolume = true
        settings.radioMaxMinutes = 8
        settings.radioSongsOnly = true
        settings.avoidQueueDuplicates = true
        settings.tapKeepsQueue = true
        settings.historyPaused = true
        settings.playCountsAfter = 60
        settings.scrobblePercent = 75
        settings.lastFMLove = true
        settings.equaliserPresets = [EqualiserPreset(name: "Mine", gains: Array(repeating: 2, count: 10))]
        let preferences = settings
        settings.muted = true
        settings.shuffle = .smart
        settings.repeatMode = .one
        #expect(try roundTrip(settings) == preferences, "the player's state stays behind")
    }

    @Test func leavesThisPhonesSessionOut() throws {
        var settings = Settings()
        settings.account = account
        // As every signed-in phone has, pins or none
        settings.keepPins(for: account)
        settings.premiumAccount = true
        settings.noPremium = true
        let buds = HeadphoneProfile(device: "buds", name: "Buds", gains: Array(repeating: 1, count: 10))
        settings.saveHeadphoneProfile(buds)
        let data = try SettingsBackup.data(of: settings)
        #expect(!String(decoding: data, as: UTF8.self).contains(account.name))
        let backup = try SettingsBackup.settings(from: data, over: Settings())
        #expect(backup.account == nil && !backup.premiumAccount && !backup.noPremium && backup.pinsAccount == nil)
        #expect(backup.headphoneProfiles.isEmpty, "keyed by this phone's devices")

        var phone = Settings()
        phone.account = other
        phone.premiumAccount = true
        phone.muted = true
        phone.saveHeadphoneProfile(buds)
        var file = backup
        file.account = account
        file.noPremium = true
        file.shuffle = .on
        let restored = phone.restoring(file)
        #expect(restored.account == other && restored.premiumAccount && !restored.noPremium, "the file's are ignored")
        #expect(restored.muted && restored.shuffle == .off)
        #expect(restored.headphoneProfiles == [buds], "this phone's corrections, the file having none")
    }

    @Test func pinsStayWithTheirAccount() throws {
        let card = Card(kind: .album, id: "MPRE1", title: "Currents")
        var settings = Settings()
        _ = settings.togglePin(card, for: account)
        let backup = try roundTrip(settings)

        var fresh = Settings().restoring(backup)
        #expect(fresh.pins(for: account) == [card], "a new phone takes them")
        fresh.keepPins(for: other)
        #expect(fresh.pins(for: other).isEmpty, "and never shows them to another account")

        var same = Settings()
        _ = same.togglePin(Card(kind: .playlist, id: "PL2", title: "Older"), for: account)
        #expect(same.restoring(backup).pins(for: account) == [card], "the same account takes the backup's")

        let mine = Card(kind: .playlist, id: "PL1", title: "Mine")
        var phone = Settings()
        _ = phone.togglePin(mine, for: other)
        var restored = phone.restoring(backup)
        restored.keepPins(for: other)
        #expect(restored.pins(for: other) == [mine], "another account's stay")

        var switched = phone
        switched.keepPins(for: account)
        #expect(try roundTrip(switched).parkedPins.isEmpty, "only the active account's go in a backup")
        var back = switched.restoring(backup)
        back.keepPins(for: other)
        #expect(back.pins(for: other) == [mine], "a restore leaves parked ones on the phone")

        var unclaimed = backup
        unclaimed.pinsAccount = nil
        var signedOut = Settings().restoring(unclaimed)
        signedOut.keepPins(for: other)
        #expect(signedOut.pins(for: other).isEmpty, "unclaimed pins aren't taken")
        #expect(try roundTrip(unclaimed).pinned.isEmpty)

        // A backup's pins without an owner never go to the phone's
        var signedIn = Settings()
        signedIn.account = account
        _ = signedIn.togglePin(mine, for: account)
        var unowned = Settings()
        unowned.pinned = [card]
        let backupOfUnowned = file(String(decoding: try JSONEncoder().encode(unowned), as: UTF8.self))
        #expect(signedIn.restoring(try SettingsBackup.settings(from: backupOfUnowned, over: signedIn)).pins(for: account) == [mine])
    }

    @Test func foldersTravelWithThePins() throws {
        let mix = Card(kind: .playlist, id: "PL1", title: "Mix")
        var settings = Settings()
        _ = settings.addFolder(named: "Chill", filing: mix, for: account)
        #expect(settings.folders.count == 1)
        let backup = try roundTrip(settings)
        #expect(Settings().restoring(backup).folders(for: account) == settings.folders, "folders without pins still come")

        var phone = Settings()
        _ = phone.addFolder(named: "Gym", filing: mix, for: other)
        var restored = phone.restoring(backup)
        restored.keepPins(for: other)
        #expect(restored.folders(for: other).map(\.name) == ["Gym"], "another account's stay")
        #expect(settings.restoring(try roundTrip(Settings())).folders == settings.folders, "a backup with none keeps the phone's")

        var pinnedPhone = Settings()
        _ = pinnedPhone.togglePin(mix, for: account)
        let both = pinnedPhone.restoring(backup)
        #expect(both.pins(for: account) == [mix] && both.folders(for: account) == settings.folders, "a backup of folders alone keeps the phone's pins")

        var older = Settings()
        _ = older.togglePin(mix, for: account)
        let kept = settings.restoring(try roundTrip(older))
        #expect(kept.folders == settings.folders && kept.pins(for: account) == [mix], "an older backup's pins leave the folders")
    }

    @Test func keepsWhatTheBackupLacksOrCannotRead() throws {
        var phone = Settings()
        phone.speed = 1.2
        phone.meteredQuality = .low
        phone.radioMaxMinutes = 8
        phone.blockedArtists = [ArtistRef(id: "UC1", name: "Currents")]
        phone.equaliserPresets = [EqualiserPreset(name: "Mine", gains: Array(repeating: 2, count: 10))]
        // As Lily for Windows writes it, most keys in its own spelling
        let windows = file(#"{"look": "dark", "quality": "normal", "speed": 7, "radio_max_minutes": 5, "blocked_artists": [], "block_ai": true}"#)
        var expected = phone
        expected.look = .dark
        expected.quality = .normal
        #expect(phone.restoring(try SettingsBackup.settings(from: windows, over: phone)) == expected)
    }

    @Test func hugeNumbersCantBreakTheApp() throws {
        let huge = file(#"{"smartDownloadCount": \#(Int.max), "equaliserGains": [-3e38, 3e38, 0, 0, 0, 0]}"#)
        let read = try SettingsBackup.settings(from: huge, over: Settings())
        #expect(read.smartDownloadCount == Settings().smartDownloadCount)
        #expect(read.equaliserGains.first == -12 && read.equaliserGains.allSatisfy { abs($0) <= 12 })
    }

    @Test func refusesAnyOtherFile() throws {
        let data = try SettingsBackup.data(of: Settings())
        #expect(throws: YTMError.self) { try SettingsBackup.settings(from: data.prefix(data.count / 2), over: Settings()) }
        let others = [
            #"{"look": "dark"}"#,
            #"{"app": "Other", "version": 1, "settings": {}}"#,
            #"{"app": "Lily", "version": 1}"#,
            #"{"app": "Lily", "version": 1, "settings": [1]}"#,
            #"{"app": "Lily", "version": 0, "settings": {}}"#,
            "[]",
        ]
        for json in others {
            #expect(throws: YTMError(.parse, String(localized: "This file isn't a Lily settings backup."))) {
                try SettingsBackup.settings(from: Data(json.utf8), over: Settings())
            }
        }
        #expect(throws: YTMError(.parse, String(localized: "This backup is from a newer version of Lily."))) {
            try SettingsBackup.settings(from: Data(#"{"app": "Lily", "version": 2, "settings": {}}"#.utf8), over: Settings())
        }
        // Nothing this version reads, so nothing would change
        for settings in ["{}", #"{"radio_max_minutes": 5, "block_ai": true}"#] {
            #expect(throws: YTMError(.parse, String(localized: "This backup has no settings this version of Lily can use."))) {
                try SettingsBackup.settings(from: file(settings), over: Settings())
            }
        }
    }

    @Test func carriesContentLocaleThroughBackup() throws {
        var settings = Settings()
        settings.contentLanguage = "ja"
        settings.contentRegion = "JP"
        let exported = try roundTrip(settings)
        #expect(exported.contentLanguage == "ja" && exported.contentRegion == "JP")
        let restored = Settings().restoring(exported)
        #expect(restored.contentLanguage == "ja" && restored.contentRegion == "JP")

        let older = try SettingsBackup.settings(from: SettingsBackup.data(of: Settings()), over: settings)
        #expect(older.contentLanguage == "ja" && older.contentRegion == "JP", "a backup without them keeps the phone's")
        let invalid = try SettingsBackup.settings(from: file(#"{"contentLanguage": "zz", "contentRegion": "AD"}"#), over: settings)
        #expect(invalid.contentLanguage == "ja" && invalid.contentRegion == "JP", "codes YouTube refuses are skipped")
    }
}

/// The app's own generic path with nothing ticked, these tests being about the settings alone
extension SettingsBackup {
    static func data(of settings: Settings) throws -> Data {
        try data(of: settings, with: Bool?.none)
    }

    static func settings(from data: Data, over current: Settings) throws -> Settings {
        try read(data, over: current, with: Bool.self).settings
    }
}
