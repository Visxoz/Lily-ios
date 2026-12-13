import SwiftUI
import YTMCore

/// The user's proxy choice. Every session takes the one saved as it is made, so a change applies from Lily's next start.
struct ProxyRow: View {
    private enum Pick { case system, direct, custom }

    @Environment(\.theme) private var theme
    @Environment(\.settingPlace) private var indexing
    /// Nil while the Keychain is read.
    @State private var saved: (choice: Proxy.Choice, pending: Bool)?
    /// The pill tapped, held while it saves; Custom saves nothing until an address is entered.
    @State private var picking: Pick?
    @State private var text = ""
    /// Why the address typed won't do, kept until it is edited.
    @State private var failure = ""

    var body: some View {
        let shown: LocalizedStringResource = failure.isEmpty ? detail : "\(failure)"
        SettingRow(label: "Proxy", detail: shown, detailRoom: detail, stacked: true, keywords: "VPN SOCKS network") {
            VStack(alignment: .leading, spacing: 10) {
                ChoicePills(choices: [(Pick.system, "iOS"), (.direct, "Off"), (.custom, "Custom")], selection: pick)
                if pick.wrappedValue == .custom {
                    TextField("Proxy address", text: $text, prompt: Text(address ?? "http://host:port").foregroundStyle(theme.textDim))
                        .keyboardType(.URL)
                        .settingField()
                        // A mistyped address stays to be corrected, and Done on an empty field only puts the keyboard away
                        .onSubmit {
                            guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                            Task { if await save(.custom(text)) { text = "" } }
                        }
                }
            }
        }
        // Settings search's hidden copy needs no address, so skips the Keychain
        .task { if indexing == nil { saved = await Proxy.saved() } }
        .onChange(of: text) { failure = "" }
    }

    private var address: String? {
        if case .custom(let address) = saved?.choice { address } else { nil }
    }

    private var pick: Binding<Pick> {
        Binding {
            if let picking { return picking }
            if address != nil { return .custom }
            return saved?.choice == .direct ? .direct : .system
        } set: { pick in
            picking = pick
            failure = ""
            guard pick != .custom else { return }
            Task {
                _ = await save(pick == .direct ? .direct : .system)
                // A failed save falls back to what's saved; a newer tap keeps its own pick
                if picking == pick { picking = nil }
            }
        }
    }

    private var detail: LocalizedStringResource {
        switch (saved?.choice, saved?.pending ?? false) {
        // Web views can't skip iOS's proxy
        case (.direct, false): "Connects directly, without any proxy. Web pages, like sign-in, still follow the proxy set in iOS."
        case (.direct, true): "Connects directly from Lily's next start."
        case (.custom, false): "Connects through this proxy."
        case (.custom, true): "Connects through this proxy from Lily's next start."
        case (_, false): "Follows the proxy set in iOS."
        case (_, true): "Follows the proxy set in iOS from Lily's next start."
        }
    }

    private func save(_ choice: Proxy.Choice) async -> Bool {
        do {
            saved = try await Proxy.save(choice)
            failure = ""
            return true
        } catch {
            failure = error.message
            return false
        }
    }
}
