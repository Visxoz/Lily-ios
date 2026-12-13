import SwiftUI
import YTMCore

struct AccountSettings: View {
    @Environment(\.settingPlace) private var indexing
    @State private var crashReports: [URL] = []
    @State private var accounts: [SignedInAccount] = []

    var body: some View {
        AccountRow(accounts: $accounts)
            // On a row always shown, so the empty reports row takes no room, search skips the disk scan
            .task { if indexing == nil { crashReports = await CrashReports.files() } }
        HistorySection(accounts: accounts)
        SettingSection(title: "Scrobbling") {
            LastFMRow()
            ListenBrainzRow()
            ScrobbleOptionRows()
        }
        SettingSection(title: "Discord") {
            DiscordRow()
        }
        SettingSection(title: "Network") {
            ProxyRow()
        }
        SettingSection(title: "Backup") {
            BackupRows()
        }
        SettingSection(title: "About") {
            if let version = AppRelease.version {
                VersionRow(version: version)
            }
            SettingRow(
                label: "Is playback working?",
                detail: "Tests YouTube's streams, the Premium player and the lyrics hub from this phone, to share with a bug report.",
                keywords: "diagnostics troubleshoot not playing"
            ) {
                PillLink(title: "Test", page: .selfTest)
            }
            if !crashReports.isEmpty {
                CrashReportsRow(files: $crashReports)
            }
        }
    }
}

/// Own view, so history edits redraw only this section
private struct HistorySection: View {
    let accounts: [SignedInAccount]

    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var settings = app.settings
        let paused = settings.value.historyPaused
        SettingSection(title: "History") {
            // First, as it turns off the rows below
            ToggleRow(
                label: "Pause history",
                detail: "Songs you play aren't added to your history, here or on YouTube. Last.fm and ListenBrainz still get them.",
                keywords: "privacy incognito",
                isOn: $settings.value.historyPaused
            )
            if app.isSignedIn {
                // YouTube would file a brand channel's plays under the login's own channel, so none are sent
                let onBrandChannel = accounts.first(where: \.isActive)?.page != nil
                let detail: LocalizedStringResource = onBrandChannel
                    ? "YouTube doesn't take plays from here for a brand channel, so its history isn't changed."
                    : "Adds songs played here to your YouTube Music history, so your recommendations and Listen again reflect them."
                ToggleRow(label: "YouTube history", detail: detail, isOn: $settings.value.youtubeHistory)
                    .disabled(paused || onBrandChannel)
                SettingRow(
                    label: "Plays count after",
                    detail: "How long a song must play before it joins Home's Speed dial. Half of a shorter song is enough.",
                    stacked: true
                ) {
                    ChoicePills(choices: Self.playCountChoices, selection: $settings.value.playCountsAfter)
                }
                .disabled(paused)
            }
        }
    }

    private static let playCountChoices = SettingChoices(Settings.playCountDelays.map { ($0, LocalizedStringResource("\($0) s")) })
}

/// Its own view, so the update check's answer redraws only this row.
private struct VersionRow: View {
    let version: String

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.openURL) private var openURL
    @Environment(\.settingPlace) private var indexing
    @State private var notes: (version: String, text: String)?
    @State private var showsNotes = false

    var body: some View {
        let name = "Lily \(version)"
        SettingRow(label: "\(name)") {
            if app.hasUpdate {
                update
                    .buttonStyle(PressScale(scale: 0.95))
            }
        }
        // Settings search's hidden copy needs no release notes
        .task(id: app.hasUpdate) {
            if indexing == nil, app.hasUpdate { notes = await AppRelease.notes() }
        }
        .sheet(isPresented: $showsNotes) {
            if let notes {
                WhatsNewSheet(version: notes.version, notes: notes.text)
                    .preferredColorScheme(theme.colorScheme)
                    .cappedTypeSize()
            }
        }
    }

    /// iOS can't say which installer Lily came from, so it offers each one on the phone, or GitHub without any.
    @ViewBuilder private var update: some View {
        let installers = Installer.onPhone
        if installers.isEmpty, notes == nil {
            Button(action: openReleasePage) { label }
        } else {
            Menu {
                ForEach(installers, id: \.name) { installer in
                    Button("Update with \(installer.name)") { openURL(installer.link) }
                }
                Button("Download from GitHub", action: openReleasePage)
                if notes != nil {
                    Button("What's new") { showsNotes = true }
                }
            } label: {
                label
            }
        }
    }

    /// Inside the button, so the whole 44 pt is tappable.
    private var label: some View {
        Text("Update available")
            .scaledFont(13, weight: .semibold)
            .foregroundStyle(theme.accent)
            .frame(minHeight: 44)
            .contentShape(.rect)
    }

    private func openReleasePage() {
        if let page = AppRelease.page { openURL(page) }
    }
}

/// Sideloading apps whose links install an IPA from its address.
private struct Installer {
    let name: String
    let link: URL

    /// Checked once, on first use, as each check asks the system; only schemes listed in Info.plist's
    /// LSApplicationQueriesSchemes can be checked.
    static let onPhone = [
        ("SideStore", "sidestore://install?url="),
        ("AltStore", "altstore://install?url="),
        // Feather takes the address as its path.
        ("Feather", "feather://install/"),
    ]
    .compactMap { name, prefix in URL(string: prefix + AppRelease.ipa).map { Installer(name: name, link: $0) } }
    .filter { UIApplication.shared.canOpenURL($0.link) }
}

/// The active account, its channels, the other signed-in logins and adding one.
private struct AccountRow: View {
    @Environment(AppModel.self) private var app
    /// Kept by Settings, whose YouTube history row reads it too
    @Binding var accounts: [SignedInAccount]
    @Environment(\.settingPlace) private var indexing

    var body: some View {
        let current = accounts.first(where: \.isActive)
        // Another login's count as none, so a switch clears them at once
        let channels = app.channels.flatMap { $0.login == current?.id ? $0.list : nil } ?? []
        VStack(alignment: .leading, spacing: 18) {
            active
            if app.isSignedIn {
                if channels.count > 1, let current { channelRow(channels, page: current.page) }
                ForEach(accounts) { other in
                    if !other.isActive {
                        otherRow(other)
                    }
                }
                SettingRow(label: "Add account", detail: "Sign in to another Google account to switch between them here.") {
                    PillButton(title: "Add", small: true) { app.sheet = .signIn }
                }
            }
        }
        // Again once the account loads, so the list has its name, search skips auth and channel fetches
        .task(id: app.account) { if indexing == nil { accounts = await app.api.auth.accounts } }
        .onChange(of: current?.id, initial: true) { _, login in
            if indexing == nil, let login { app.loadChannels(for: login) }
        }
    }

    private func channelRow(_ channels: [AccountChannel], page: String?) -> some View {
        let name = channels.first { $0.page == page }?.account.name ?? ""
        return SettingRow(label: "Channel", detail: "Your library, playlists and likes are this channel's.") {
            Menu {
                Picker(
                    "Channel",
                    selection: Binding(get: { page }, set: { picked in Task { await app.chooseChannel(picked) } })
                ) {
                    ForEach(channels) { Text(verbatim: $0.account.name).tag($0.page) }
                }
            } label: {
                PillLabel(title: "\(name)", small: true)
            }
            .accessibilityLabel("Channel")
            .accessibilityValue(name)
        }
    }

    private func otherRow(_ other: SignedInAccount) -> some View {
        HStack(spacing: 12) {
            // Settings search's hidden copy loads no photos
            if indexing == nil {
                AccountPhoto(size: 40, other: other)
                    .accessibilityHidden(true)
            }
            let name = other.account?.name ?? String(localized: "another account")
            SettingRow(label: "\(name)") {
                HStack(spacing: 8) {
                    PillButton(title: "Switch", small: true) { Task { await app.switchAccount(to: other.id) } }
                        .accessibilityLabel("Switch to \(name)")
                    PillButton(title: "Remove", small: true) {
                        Task {
                            await app.removeAccount(other.id)
                            accounts = await app.api.auth.accounts
                        }
                    }
                    .accessibilityLabel("Remove \(name)")
                }
            }
        }
    }

    private var active: some View {
        HStack(spacing: 12) {
            if app.isSignedIn, indexing == nil {
                AccountPhoto(size: 40)
                    .accessibilityHidden(true)
            }
            // Typed, an optional ternary extracts only its first string
            let detail: LocalizedStringResource = app.isSignedIn
                ? "Your library and history come from your YouTube account."
                : "Sign in to see your library and history."
            SettingRow(
                label: app.isSignedIn ? app.account.map { "\($0.name)" } ?? "Signed in" : "Not signed in",
                detail: detail
            ) {
                if app.isSignedIn {
                    PillButton(title: "Sign out", small: true) { Task { await app.removeAccount() } }
                } else {
                    PillButton(title: "Sign in", small: true) { app.sheet = .signIn }
                }
            }
        }
    }
}
