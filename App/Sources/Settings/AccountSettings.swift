import SwiftUI
import YTMCore

struct AccountSettings: View {
    @Environment(AppModel.self) private var app
    @State private var crashReports: [URL] = []

    var body: some View {
        @Bindable var settings = app.settings
        AccountRow()
            // On a row always shown, so the empty reports row takes no room
            .task { crashReports = await CrashReports.files() }
        let paused = settings.value.historyPaused
        SettingSection(title: "History") {
            // First, as it turns off the rows below
            ToggleRow(
                label: "Pause history",
                detail: "Songs you play aren't added to your history, here or on YouTube. Last.fm and ListenBrainz still get them.",
                isOn: $settings.value.historyPaused
            )
            if app.isSignedIn {
                ToggleRow(
                    label: "YouTube history",
                    detail: "Adds songs played here to your YouTube Music history, so your recommendations and Listen again reflect them.",
                    isOn: $settings.value.youtubeHistory
                )
                .disabled(paused)
                SettingRow(
                    label: "Plays count after",
                    detail: "How long a song must play before it joins Home's Speed dial. Half of a shorter song is enough.",
                    stacked: true
                ) {
                    ChoicePills(choices: Settings.playCountDelays.map { ($0, "\($0) s") }, selection: $settings.value.playCountsAfter)
                }
                .disabled(paused)
            }
        }
        SettingSection(title: "Scrobbling") {
            LastFMRow()
            ListenBrainzRow()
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
                detail: "Tests YouTube's streams, the Premium player and the lyrics hub from this phone, to share with a bug report."
            ) {
                PillLink(title: "Test", page: .selfTest)
            }
            if !crashReports.isEmpty {
                CrashReportsRow(files: $crashReports)
            }
        }
    }
}

/// Its own view, so the update check's answer redraws only this row.
private struct VersionRow: View {
    let version: String

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.openURL) private var openURL

    var body: some View {
        let name = "Lily \(version)"
        SettingRow(label: "\(name)") {
            if app.hasUpdate {
                update
                    .buttonStyle(PressScale(scale: 0.95))
            }
        }
    }

    /// iOS can't say which installer Lily came from, so it offers each one on the phone, or GitHub without any.
    @ViewBuilder private var update: some View {
        let installers = Installer.onPhone
        if installers.isEmpty {
            Button(action: openReleasePage) { label }
        } else {
            Menu {
                ForEach(installers, id: \.name) { installer in
                    Button("Update with \(installer.name)") { openURL(installer.link) }
                }
                Button("Download from GitHub", action: openReleasePage)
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

private struct AccountRow: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        HStack(spacing: 12) {
            if app.isSignedIn {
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
                    PillButton(title: "Sign out", small: true) { Task { await app.signOut() } }
                } else {
                    PillButton(title: "Sign in", small: true) { app.sheet = .signIn }
                }
            }
        }
    }
}
