import SwiftUI
import YTMCore

/// The user's proxy choice. Every session takes the one saved as it is made, so a change applies from Lily's next start.
struct ProxyRow: View {
    private enum Pick { case system, direct, custom }

    @Environment(\.theme) private var theme
    @Environment(\.settingPlace) private var indexing
    /// Nil while the Keychain is read.
    @State private var saved: (choice: Proxy.Choice, pending: Bool)?
    /// The pill tapped, held while it saves, Custom saves nothing until an address is entered
    @State private var picking: Pick?
    @State private var text = ""
    /// Why the address typed won't do, kept until it is edited.
    @State private var failure = ""
    /// Plain reference box so queuing saves never invalidates the row body
    @State private var saveQueue = SaveQueue()

    var body: some View {
        let shown: LocalizedStringResource = failure.isEmpty ? detail : "\(failure)"
        SettingRow(label: "Proxy", detail: shown, detailRoom: detail, stacked: true, keywords: "VPN SOCKS network") {
            VStack(alignment: .leading, spacing: 10) {
                ChoicePills(choices: Self.pickChoices, selection: pick)
                if pick.wrappedValue == .custom {
                    TextField("Proxy address", text: $text, prompt: Text(address ?? "http://host:port").foregroundStyle(theme.textDim))
                        .keyboardType(.URL)
                        .settingField()
                        // A mistyped address stays to be corrected, and Done on an empty field only puts the keyboard away
                        .onSubmit {
                            let submitted = text
                            guard !submitted.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                            enqueueSave(.custom(submitted)) { ok in
                                if ok, text == submitted { text = "" }
                            }
                        }
                }
            }
        }
        // Settings search's hidden copy needs no address, so skips the Keychain
        .task { if indexing == nil { saved = await Proxy.saved() } }
        .onChange(of: text) { failure = "" }
    }

    private static let pickChoices = SettingChoices<Pick>([(.system, "iOS"), (.direct, "Off"), (.custom, "Custom")])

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
            enqueueSave(pick == .direct ? .direct : .system) { _ in
                // A failed save falls back to what's saved, a newer tap keeps its own pick
                if picking == pick { picking = nil }
            }
        }
    }

    /// Chained so rapid taps never write to the Keychain out of order
    private func enqueueSave(_ choice: Proxy.Choice, finish: @escaping @MainActor (Bool) -> Void) {
        saveQueue.generation &+= 1
        let generation = saveQueue.generation
        let previous = saveQueue.task
        saveQueue.task = Task {
            await previous?.value
            guard generation == saveQueue.generation else { return }
            let result = await Self.persist(choice)
            guard generation == saveQueue.generation else { return }
            switch result {
            case .success(let value):
                saved = value
                failure = ""
                finish(true)
            case .failure(let error):
                failure = error.message
                finish(false)
            }
        }
    }

    private static func persist(_ choice: Proxy.Choice) async -> Result<(choice: Proxy.Choice, pending: Bool), YTMError> {
        do {
            return .success(try await Proxy.save(choice))
        } catch {
            return .failure(error)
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

    private final class SaveQueue {
        var task: Task<Void, Never>?
        var generation = 0
    }
}
