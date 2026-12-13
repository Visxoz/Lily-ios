import SwiftUI
import YTMCore

/// Separate view so Account settings redraws only this row when Discord changes
struct DiscordRow: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let buttonTitle: LocalizedStringResource = app.discordUser != nil ? "Manage" : "Set up"
        SettingRow(label: "Rich Presence", detail: detail, keywords: "Discord status") {
            PillLink(title: buttonTitle, page: .discord)
        }
    }

    private var detail: LocalizedStringResource {
        guard let user = app.discordUser else {
            return "Shows what you're listening to on your Discord profile."
        }
        if !app.discordPreferences.enabled {
            return "Connected as \(user.displayName), off."
        }
        return switch app.discordState {
        case .connected: "Showing as \(user.displayName)."
        case .connecting: "Connecting as \(user.displayName)…"
        case .idle: "Connected as \(user.displayName)."
        case .failed(let reason): "\(reason)"
        case .signedOut: "Shows what you're listening to on your Discord profile."
        }
    }
}

struct DiscordScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.settingPlace) private var indexing

    var body: some View {
        @Bindable var settings = app.settings
        let signedOut = app.discordUser == nil
        let off = signedOut || !settings.value.discordEnabled
        SettingScreen(title: "Discord") {
            // Settings search's hidden copy skips the live preview
            if indexing == nil {
                DiscordPreviewCard()
            }
            DiscordAccountSection()
            SettingSection(title: "Presence") {
                ToggleRow(
                    label: "Show what I'm listening to",
                    detail: "Updates your Discord profile while music is playing.",
                    isOn: $settings.value.discordEnabled
                )
                .disabled(signedOut)
                SettingRow(label: "Show in status", detail: displayDetail(settings.value.discordDisplay), stacked: true) {
                    ChoicePills(choices: Self.displayChoices, selection: $settings.value.discordDisplay)
                }
                .disabled(off)
                ToggleRow(
                    label: "Show while paused",
                    detail: "Keeps your track visible while paused for up to 10 minutes.",
                    isOn: $settings.value.discordShowWhenPaused
                )
                .disabled(off)
                ToggleRow(
                    label: "YouTube Music button",
                    detail: "Adds a link to open the song on YouTube Music.",
                    isOn: $settings.value.discordShowButton
                )
                .disabled(off)
                ToggleRow(
                    label: "Hide podcasts",
                    detail: "Keeps podcast episodes off your Discord status.",
                    isOn: $settings.value.discordHideEpisodes
                )
                .disabled(off)
            }
            SettingSection(title: "Customise") {
                SettingRow(label: "Status", detail: "Your Discord availability while Lily is connected.", stacked: true) {
                    ChoicePills(choices: Self.statusChoices, selection: $settings.value.discordStatus)
                }
                .disabled(off)
                DiscordAppNameRow(name: $settings.value.discordAppName)
                    .disabled(off || settings.value.discordDisplay == .youtubeMusic)
                Text("Local files and private uploads are never shared.")
                    .settingNote()
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .onAppear { if indexing == nil { app.setDiscordSettingsVisible(true) } }
        .onDisappear { if indexing == nil { app.setDiscordSettingsVisible(false) } }
    }

    private static let displayChoices = SettingChoices<DiscordDisplayStyle>([
        (.song, "Song"),
        (.artist, "Artist"),
        (.app, "Lily"),
        (.youtubeMusic, "YouTube Music")
    ])
    private static let statusChoices = SettingChoices<DiscordStatus>([(.online, "Online"), (.idle, "Idle"), (.dnd, "Do Not Disturb")])

    private func displayDetail(_ style: DiscordDisplayStyle) -> LocalizedStringResource {
        switch style {
        case .song: "Shows “Listening to” followed by the song title."
        case .artist: "Shows “Listening to” followed by the artist."
        case .app: "Shows “Listening to” followed by Lily or your activity name."
        case .youtubeMusic: "Shows “Listening to YouTube Music”."
        }
    }
}

private struct DiscordAppNameRow: View {
    @Binding var name: String
    @Environment(\.theme) private var theme
    /// Buffered so typing doesn't save to disk or sync Discord on every keystroke
    @State private var draft = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        SettingRow(
            label: "Activity name",
            detail: "Shown when status is set to Lily, and as the activity header.",
            stacked: true
        ) {
            TextField("Activity name", text: $draft, prompt: Text(verbatim: "Lily").foregroundStyle(theme.textDim))
                .settingField(autocapitalization: .words)
                .focused($isFocused)
                .onAppear { draft = name }
                .onChange(of: name) { _, updated in
                    if !isFocused, draft != updated { draft = updated }
                }
                .onSubmit { commit() }
                .onChange(of: isFocused) { _, focused in
                    if !focused { commit() }
                }
                .onDisappear { commit() }
        }
    }

    private func commit() {
        let cleaned = DiscordActivity.normaliseAppName(draft)
        if draft != cleaned { draft = cleaned }
        if name != cleaned { name = cleaned }
    }
}

private struct DiscordAccountSection: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        SettingSection(title: "Account") {
            if let user = app.discordUser {
                DiscordConnectedRow(user: user)
            } else {
                // An if expression, since a ternary's second string is never extracted for translation
                let detail: LocalizedStringResource =
                    if app.discordConnecting {
                        "Finish signing in to Discord."
                    } else {
                        "Sign in to show what you're listening to on your Discord profile."
                    }
                SettingRow(label: "Discord account", detail: detail) {
                    if app.discordConnecting {
                        PillButton(title: "Cancel", small: true) { app.cancelDiscordSignIn() }
                    } else {
                        PillButton(title: "Sign in", primary: true, small: true) { app.startDiscordSignIn() }
                    }
                }
                Text("Uses Discord's official sign-in. Your session stays in this device's Keychain and is never included in backups.")
                    .settingNote()
                Text("Discord's sign-in screen also lists your friends list and game invites, because Discord bundles them with activity status and apps can't remove them. Lily only sets your activity status and nothing else: it never reads or changes your friends and never sends invites.")
                    .settingNote()
            }
        }
    }
}

private struct DiscordConnectedRow: View {
    let user: DiscordUser

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.settingPlace) private var indexing

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                identity
                actions
            }
            VStack(alignment: .leading, spacing: 12) {
                identity
                actions
            }
        }
    }

    private var identity: some View {
        HStack(spacing: 12) {
            // Settings search's hidden copy loads no avatar
            if indexing == nil {
                DiscordAvatar(url: user.avatarURL?.absoluteString, size: 44)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(user.displayName)
                    .scaledFont(15, weight: .semibold)
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                Text(verbatim: "@\(user.username)")
                    .scaledFont(13)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                DiscordStatusLabel(state: app.discordState, enabled: app.discordPreferences.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if app.discordPreferences.enabled {
                if app.discordState == .connected {
                    PillButton(title: "Refresh", small: true) { app.retryDiscord() }
                } else if case .failed = app.discordState {
                    PillButton(title: "Try again", small: true) { app.retryDiscord() }
                }
            }
            PillButton(title: "Disconnect", small: true) { app.disconnectDiscord() }
                .disabled(app.discordSigningOut)
        }
    }
}

private struct DiscordAvatar: View {
    let url: String?
    let size: CGFloat

    @Environment(\.theme) private var theme

    var body: some View {
        ArtworkImage(
            url: url,
            edge: size,
            placeholderIcon: .account,
            placeholderScale: 0.64,
            placeholderColour: theme.textSecondary
        )
        .frame(width: size, height: size)
        .background(theme.highlight)
        .clipShape(Circle())
        .overlay(alignment: .bottomTrailing) {
            DiscordStatusDot()
        }
    }
}

/// Own view, so status or unrelated settings edits redraw only this dot
private struct DiscordStatusDot: View {
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        Circle()
            .fill(theme.discordStatus(app.settings.value.discordStatus))
            .stroke(theme.menu, lineWidth: 2)
            .frame(width: 12, height: 12)
    }
}

private struct DiscordStatusLabel: View {
    let state: DiscordConnectionState
    let enabled: Bool

    @Environment(\.theme) private var theme

    var body: some View {
        let isError: Bool = if enabled, case .failed = state { true } else { false }
        Text(plain: text)
            .scaledFont(12, weight: .medium)
            .foregroundStyle(isError ? theme.error : theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var text: LocalizedStringResource {
        if !enabled { return "Off" }
        return switch state {
        case .connected: "Connected"
        case .connecting: "Connecting…"
        case .idle: "Idle"
        case .failed(let reason): "\(reason)"
        case .signedOut: "Signed out"
        }
    }
}
