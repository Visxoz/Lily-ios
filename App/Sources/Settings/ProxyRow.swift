import SwiftUI
import YTMCore

/// The user's own proxy. Every session takes the one saved as it is made, so a change applies from Lily's next start.
struct ProxyRow: View {
    @Environment(\.theme) private var theme
    @Environment(\.settingPlace) private var indexing
    /// Nil while the Keychain is read.
    @State private var saved: (address: String?, pending: Bool)?
    @State private var text = ""
    /// Why the address typed won't do, kept until it is edited.
    @State private var failure = ""

    var body: some View {
        let shown: LocalizedStringResource = failure.isEmpty ? detail : "\(failure)"
        SettingRow(label: "Proxy", detail: shown, detailRoom: detail, stacked: true, keywords: "VPN SOCKS network") {
            HStack(spacing: 12) {
                TextField("Proxy address", text: $text, prompt: Text(saved?.address ?? "http://host:port").foregroundStyle(theme.textDim))
                    .keyboardType(.URL)
                    .settingField()
                    // A mistyped address stays to be corrected. Done on an empty field only puts the keyboard
                    // away, as the field looks filled in by the saved address: clearing is the Clear button's.
                    .onSubmit {
                        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                        Task { if await save(text) { text = "" } }
                    }
                if saved?.address != nil {
                    PillButton(title: "Clear", small: true) { Task { await save("") } }
                }
            }
        }
        // Settings search's hidden copy needs no address, so skips the Keychain
        .task { if indexing == nil { saved = await Proxy.saved() } }
        .onChange(of: text) { failure = "" }
    }

    private var detail: LocalizedStringResource {
        switch (saved?.address != nil, saved?.pending ?? false) {
        case (true, false): "Connects through this proxy."
        case (true, true): "Connects through this proxy from Lily's next start."
        case (false, false): "Follows the proxy set in iOS. Enter an http:// or socks5:// address to use another."
        case (false, true): "Follows the proxy set in iOS from Lily's next start."
        }
    }

    private func save(_ address: String) async -> Bool {
        do {
            saved = try await Proxy.save(address)
            failure = ""
            return true
        } catch {
            failure = error.message
            return false
        }
    }
}
