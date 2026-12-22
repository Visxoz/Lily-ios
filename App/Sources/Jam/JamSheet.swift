import SwiftUI
import YTMCore
import YTMPlayback

struct JamSheet: View {
    var invite: JamInvite?
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var submitted = false

    var body: some View {
        let jam = app.player.jam
        let conflict = jam != nil && invite != nil && !submitted
        let waiting = !conflict && jam?.awaitingApproval == true
        Group {
            if let jam, !conflict {
                if waiting {
                    JamWaiting(status: jam.status, name: app.settings.value.jamName)
                } else {
                    JamRoomView(jam: jam)
                }
            } else {
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            if conflict {
                                Text("Leave your current Jam first")
                            } else {
                                let name = app.settings.value.jamName
                                JamSetup(invite: invite, submitted: $submitted, name: name == JamMember.unnamed ? "" : name)
                            }
                        }
                        .scaledFont(16)
                        .foregroundStyle(theme.text)
                        .frame(maxWidth: 480, alignment: .leading)
                        .padding(24)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .sheetChrome("Jam", dismiss: dismiss, theme: theme)
                }
            }
        }
        .presentationDetents(waiting && typeSize <= .xLarge ? [.fraction(0.705)] : [.large])
        .presentationDragIndicator(.visible)
    }
}

extension Jam.Status {
    var label: LocalizedStringResource {
        switch self {
        case .connecting: "Connecting…"
        case .waiting: "Waiting for approval"
        case .reconnecting: "Reconnecting…"
        case .hostAway: "Waiting for the host"
        case .connected: "Listening together"
        }
    }
}

private struct JamSetup: View {
    let invite: JamInvite?
    @Binding var submitted: Bool
    @State var name: String
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var pasted = ""

    private var target: JamInvite? {
        if let invite { return invite }
        guard pasted.utf8.count <= 340, case .jam(let parsed) = LinkDestination(pasted) else { return nil }
        return parsed
    }

    var body: some View {
        VStack(spacing: 12) {
            IconView(icon: .group, size: 38, colour: theme.accent)
                .padding(16).background(theme.accent.opacity(0.14), in: Circle())
            Text(plain: invite == nil ? "Listen together" : "Join Jam")
                .scaledFont(24, weight: .bold)
            if !JamConfiguration.enabled {
                Text("Jam is unavailable in this build.")
                    .foregroundStyle(theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.center)
        VStack(alignment: .leading, spacing: 8) {
            Text("Your Jam name").scaledFont(14, weight: .semibold)
            TextField("Guest", text: $name)
                .padding(14).background(theme.hover, in: .rect(cornerRadius: 12))
                .autocorrectionDisabled()
                .onChange(of: name) {
                    if JamInvite.isPrivateText(name) { name = "" }
                    if name.utf8.count > 64 { name = JamMember(slot: 0, name: name).name }
                }
            if invite == nil {
                HStack(spacing: 8) {
                    SecureField("Paste an invite link", text: $pasted)
                        .padding(14).background(theme.hover, in: .rect(cornerRadius: 12))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .privacySensitive()
                    PasteButton(payloadType: String.self) { links in
                        // A failed paste mustn't leave Start or an earlier invite ready to tap
                        pasted = links.count == 1 && links.first?.isEmpty == false ? links[0] : "…"
                    }
                    .tint(theme.accent)
                }
                .onChange(of: pasted) {
                    if pasted.utf8.count > 340 { pasted = "…" }
                }
                Text("Paste the full link here to avoid opening a website or another app.")
                    .scaledFont(14).foregroundStyle(theme.textSecondary)
            }
        }
        Text("The relay sees your IP address. Your name and songs are encrypted. Each phone streams its own music.")
            .scaledFont(14).foregroundStyle(theme.textSecondary)
        Text("Nearby phones may echo. A paused Jam can disconnect when your phone sleeps.")
            .scaledFont(14).foregroundStyle(theme.textSecondary)
        let joining = invite != nil || !pasted.isEmpty
        JamActions(
            secondary: "Cancel", primary: joining ? "Join Jam" : "Start a Jam",
            enabled: JamConfiguration.enabled && (!joining || target != nil)
        ) {
            dismiss()
        } perform: {
            if let target {
                submitted = true
                app.player.joinJam(target, name: name)
            } else if !joining {
                app.player.startJam(name: name)
            }
        }
    }
}

struct JamActions: View {
    let secondary: LocalizedStringResource
    let primary: LocalizedStringResource
    var enabled = true
    var tint: Color?
    let alternative: () -> Void
    let perform: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { buttons }
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                VStack(spacing: 12) { buttons }
            }
            .font(.headline)
            .controlSize(.large)
        }
    }

    @ViewBuilder private var buttons: some View {
        Button(action: alternative) {
            Text(plain: secondary).frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        Button(action: perform) {
            Text(plain: primary).frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .tint(tint ?? theme.accent)
        .disabled(!enabled)
    }
}
