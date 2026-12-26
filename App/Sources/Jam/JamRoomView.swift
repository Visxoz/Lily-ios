import SwiftUI
import YTMCore
import YTMPlayback

struct JamRoomView: View {
    let jam: Jam
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var page: Page?
    @State private var question: JamQuestion?

    private enum Page: Hashable {
        case queue, invite
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if jam.status != .connected {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(plain: jam.status.label)
                        }
                        .padding(.vertical, 14)
                    }
                    JamNowPlaying(jam: jam) { page = .queue }
                    if jam.sittingOut {
                        Text("This song can’t play here. Waiting for the next one.")
                            .foregroundStyle(theme.textSecondary)
                            .padding(.top, 12)
                    }
                    JamPeople(jam: jam) { question = $0 }
                    if jam.isHost ? jam.invite != nil : !jam.members.isEmpty {
                        JamControls(jam: jam, setLocked: setLocked)
                    }
                }
                .foregroundStyle(theme.text)
                .frame(maxWidth: 480, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(theme.elevated)
            .safeAreaInset(edge: .bottom, spacing: 0) { exitButton }
            .sheetChrome("Jam", dismiss: dismiss, theme: theme)
            .toolbar {
                if jam.shareableInvite != nil || jam.isHost && jam.locked {
                    ToolbarItem(placement: .primaryAction) {
                        Button { page = .invite } label: {
                            HStack(spacing: 4) {
                                IconView(icon: jam.locked ? .lock : .add, size: 18, colour: theme.accent)
                                Text(plain: jam.locked ? "Locked" : "Invite")
                            }
                        }
                        .tint(theme.accent)
                        .disabled(jam.locked)
                    }
                }
            }
            .navigationDestination(item: $page) { page in
                switch page {
                case .queue:
                    UpNextPanel(isShown: true, actionsBelow: false) { self.page = nil }
                        .background(theme.elevated)
                        .navigationTitle("Up next")
                        .navigationBarTitleDisplayMode(.inline)
                case .invite:
                    if let invite = jam.shareableInvite {
                        JamSharing(invite: invite)
                    }
                }
            }
        }
        .overlay { if let question { confirmation(question) } }
        .animation(Theme.normal, value: question)
        .onChange(of: jam.shareableInvite) {
            if page == .invite { page = nil }
        }
        .onChange(of: jam.pending) { old, pending in
            if page == .invite, pending.contains(where: { !old.contains($0) }) { page = nil }
        }
    }

    private func setLocked(_ locked: Bool) {
        if locked, app.player.jam?.pending.isEmpty == false {
            question = .lock
        } else {
            app.player.setJamLocked(locked)
        }
    }

    private var exitTitle: LocalizedStringResource { jam.isHost ? "End Jam" : "Leave Jam" }

    private var exitButton: some View {
        Button {
            // Nobody to warn when the host is alone
            if jam.isHost, jam.members.count < 2, jam.away.isEmpty, jam.pending.isEmpty { leave() } else { question = .exit }
        } label: {
            Text(plain: exitTitle)
                .font(.headline)
                .foregroundStyle(theme.error)
                .frame(maxWidth: 480, minHeight: 28)
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .padding(.horizontal, 22)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(theme.elevated, ignoresSafeAreaEdges: .bottom)
    }

    private func confirmation(_ question: JamQuestion) -> JamConfirmation {
        let title: LocalizedStringResource
        let note: LocalizedStringResource?
        let action: LocalizedStringResource
        // Nobody else's music stops when only the host plays
        let hostOnly = app.player.playsOnHost || jam.permissions.contains(.hostOnly)
        switch question {
        case .exit:
            title = jam.isHost ? "End this Jam?" : "Leave this Jam?"
            note = hostOnly ? nil : jam.isHost
                ? "Everyone else’s music stops.\nYours won’t change."
                : "The music stops here.\nEveryone else keeps listening."
            action = exitTitle
        case .lock:
            title = "Lock this Jam?"
            note = "Everyone waiting is turned away.\nNobody new can join."
            action = "Lock Jam"
        case .remove(let member):
            title = "Remove \(member.name) from the Jam?"
            note = hostOnly ? nil : "Their music stops.\nThey’ll need your approval to come back."
            action = "Remove"
        }
        return JamConfirmation(title: title, note: note, action: action) {
            self.question = nil
        } confirm: {
            self.question = nil
            switch question {
            case .exit: leave()
            case .lock: app.player.setJamLocked(true)
            case .remove(let member): remove(member)
            }
        }
    }

    private func remove(_ member: JamMember) {
        // They may have left, and their slot gone to someone else, while the question was up
        guard let jam = app.player.jam, jam.status == .connected,
              jam.members.contains(member) || jam.away.contains(member) else { return }
        app.player.removeJamGuest(member.slot)
    }

    private func leave() {
        app.player.leaveJam()
        dismiss()
    }
}

private struct JamNowPlaying: View {
    let jam: Jam
    let openQueue: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        let entry = jam.entry
        let current = app.player.current
        let track = jam.isHost || current?.id == entry?.videoID ? current : nil
        // Until the host's playhead arrives, or again after a drop, there's nothing true to show
        let onHost = app.player.playsOnHost && jam.hostState != nil
        if track != nil || entry != nil || !jam.queue.isEmpty {
            VStack(spacing: 0) {
                Button(action: openQueue) {
                    VStack(alignment: .leading, spacing: 8) {
                        if app.player.playsOnHost, entry != nil {
                            ZStack(alignment: .bottomLeading) {
                                // The tallest it gets, so the controls stay put as it changes
                                status("Playing on the host’s phone", playing: true).hidden()
                                playbackLabel(loaded: onHost)
                            }
                        }
                        HStack(spacing: 14) {
                            if track != nil || entry != nil {
                                ArtworkView(url: track?.thumbnail ?? entry.flatMap(jam.thumbnail), size: 72, radius: 11)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 3) {
                                    if !app.player.playsOnHost { playbackLabel(loaded: track != nil) }
                                    Text(verbatim: track?.title ?? entry?.displayTitle ?? "")
                                        .font(.title3.weight(.semibold))
                                    Text(verbatim: track?.artistNames ?? entry?.artist ?? "")
                                        .foregroundStyle(theme.textSecondary)
                                        .font(.subheadline)
                                }
                                .lineLimit(2)
                            } else {
                                Text("Queue").font(.headline)
                            }
                            Spacer(minLength: 0)
                            IconView(icon: .queue, size: 24, colour: theme.text)
                                .frame(width: 40, height: 44)
                        }
                    }
                    .padding(12)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Up next")
                if app.player.playsOnHost, entry != nil { hostControls.disabled(!onHost) }
            }
            .background(theme.highlight, in: .rect(cornerRadius: 20))
        }
    }

    private var hostControls: some View {
        VStack(spacing: 6) {
            if app.player.shownLength > 0 {
                Scrubber(inScrollView: true).disabled(!jam.permissions.contains(.control))
            }
            HStack(spacing: 28) {
                SkipButton(forward: false, size: 48, iconSize: 28, feedback: .skip)
                PlayPauseButton(size: 56)
                SkipButton(forward: true, size: 48, iconSize: 28, feedback: .skip)
            }
        }
        .padding(.horizontal, 15)
        .padding(.bottom, 14)
    }

    private func playbackLabel(loaded: Bool) -> some View {
        let playing = app.player.shownPlaying
        let label: LocalizedStringResource
        if app.player.playsOnHost {
            label = !loaded ? "Loading" : playing ? "Playing on the host’s phone" : "Paused"
        } else if jam.pausedHere {
            label = "Paused on this phone"
        } else if jam.sittingOut {
            label = "Not available"
        } else if !loaded || app.player.isBuffering {
            label = "Loading"
        } else {
            label = playing ? "Now Playing" : "Paused"
        }
        return status(label, playing: playing && loaded)
    }

    private func status(_ label: LocalizedStringResource, playing: Bool) -> some View {
        HStack(spacing: 5) {
            if playing {
                IconView(icon: .chart, size: 16, colour: theme.accent)
            }
            Text(plain: label).lineLimit(nil)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(theme.accent)
    }
}

private struct JamControls: View {
    let jam: Jam
    let setLocked: @MainActor @Sendable (Bool) -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        JamHeading(title: jam.isHost ? "Jam controls" : "Your permissions")
            .padding(.top, 24)
            .padding(.bottom, 13)
        VStack(spacing: 0) {
            if jam.isHost {
                setting(.lock) {
                    Toggle("Lock Jam", isOn: Binding(get: { jam.locked }, set: setLocked))
                }
                Divider()
                permission(.hostOnly, icon: .volume, title: "Play only on this phone")
                Divider()
            }
            permission(.add, icon: .addToQueue, title: jam.isHost ? "Guests can add songs" : "Add songs")
            Divider()
            permission(.edit, icon: .queue, title: jam.isHost ? "Guests can edit the queue" : "Edit queue")
            Divider()
            permission(.control, icon: .tune, title: jam.isHost ? "Guests can control playback" : "Control playback")
        }
        .disabled(jam.status != .connected)
        .tint(theme.accent)
        .padding(.horizontal, 15)
        .background(theme.highlight, in: .rect(cornerRadius: 20))
        if !jam.isHost, !app.player.playsOnHost {
            Button {
                app.player.setJamPausedHere(!jam.pausedHere)
            } label: {
                HStack {
                    IconView(icon: jam.pausedHere ? .play : .pause, size: 22, colour: theme.text)
                    Text(plain: jam.pausedHere ? "Resume on this phone" : "Pause on this phone")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .disabled(jam.pausedHere && jam.status != .connected)
            .padding(.top, 18)
        }
    }

    private func setting(_ icon: Icon, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 12) {
            IconView(icon: icon, size: 22, colour: theme.textSecondary)
            content()
        }
        .padding(.vertical, 8)
        .frame(minHeight: 56)
    }

    private func permission(_ permission: JamPermissions, icon: Icon, title: LocalizedStringResource) -> some View {
        let allowed = jam.permissions.contains(permission)
        return setting(icon) {
            if jam.isHost {
                Toggle(isOn: Binding(
                    get: { allowed },
                    set: { app.player.setJamPermission(permission, allowed: $0) }
                )) { Text(plain: title) }
            } else {
                LabeledContent {
                    Text(plain: allowed ? "Allowed" : "Host only")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(allowed ? theme.accent : theme.textSecondary)
                } label: { Text(plain: title) }
                .accessibilityElement(children: .combine)
            }
        }
    }
}
